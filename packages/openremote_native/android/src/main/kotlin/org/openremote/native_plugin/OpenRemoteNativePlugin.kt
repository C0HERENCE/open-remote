// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

package org.openremote.native_plugin

import android.app.Activity
import android.app.ActivityManager
import android.content.Context
import android.os.Build
import android.net.ConnectivityManager
import android.net.Network
import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.EventChannel
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Android side of `openremote_native`: OS info and `openremote_native/remote` viewer sessions.
 */
class OpenRemoteNativePlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware {
    private var networkChannel: EventChannel? = null
    private var stopNetwork: (() -> Unit)? = null
    private var activity: Activity? = null
    private var channel: MethodChannel? = null
    private var remote: RemoteChannel? = null
    private var activityManager: ActivityManager? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        MainThreadWatchdog.start(binding.applicationContext)
        activityManager = binding.applicationContext.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        channel = MethodChannel(binding.binaryMessenger, "openremote_native").also {
            it.setMethodCallHandler(this)
        }
        val manager = binding.applicationContext.getSystemService(ConnectivityManager::class.java)
        networkChannel = EventChannel(binding.binaryMessenger, "openremote_native/network").also {
            it.setStreamHandler(object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink) {
                    if (manager == null || Build.VERSION.SDK_INT < 24) {
                        events.error("unavailable", null, null)
                        return
                    }
                    val main = Handler(Looper.getMainLooper())
                    var current = manager.activeNetwork
                    val callback = object : ConnectivityManager.NetworkCallback() {
                        override fun onLost(network: Network) {
                            if (network != current) return
                            current = null
                            main.post { events.success(false) }
                        }
                        override fun onAvailable(network: Network) {
                            if (network == current) return
                            current = network
                            val capabilities = manager.getNetworkCapabilities(network)
                            MainThreadWatchdog.network(capabilities?.hasTransport(android.net.NetworkCapabilities.TRANSPORT_WIFI) == true)
                            main.post { events.success(true) }
                        }
                    }
                    try {
                        manager.registerDefaultNetworkCallback(callback)
                        stopNetwork = { manager.unregisterNetworkCallback(callback) }
                    } catch (_: RuntimeException) {
                        events.error("unavailable", null, null)
                    }
                }
                override fun onCancel(arguments: Any?) {
                    stopNetwork?.invoke()
                    stopNetwork = null
                }
            })
        }
        remote = RemoteChannel(binding.binaryMessenger, binding.textureRegistry, binding.applicationContext.filesDir, binding.applicationContext)
            .also { binding.platformViewRegistry.registerViewFactory("openremote_native/hdr", it.hdrFactory()) }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "diagnosticMic" -> result.success(when (activity?.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO)) {
                android.content.pm.PackageManager.PERMISSION_GRANTED -> "granted"
                android.content.pm.PackageManager.PERMISSION_DENIED -> "denied"
                else -> "unknown"
            })
            "logDirectory" -> result.success(MainThreadWatchdog.directory.path)
            "terminalFonts" -> {
                // Android exposes Font objects but no public family-name getter.
                // Query system aliases and measure the resolved faces, including OEM fonts.
                Thread {
                    val families = sortedSetOf("monospace")
                    for (path in listOf("/system/etc/fonts.xml", "/product/etc/fonts_customization.xml", "/system/etc/system_fonts.xml")) {
                        runCatching {
                            java.io.FileInputStream(path).use { stream ->
                                val parser = android.util.Xml.newPullParser()
                                parser.setInput(stream, null)
                                while (parser.next() != org.xmlpull.v1.XmlPullParser.END_DOCUMENT) {
                                    if (parser.eventType != org.xmlpull.v1.XmlPullParser.START_TAG) continue
                                    if (parser.name == "family" || parser.name == "alias") {
                                        parser.getAttributeValue(null, "name")?.let { families.add(it) }
                                    } else if (parser.name == "name") {
                                        families.add(parser.nextText())
                                    }
                                }
                            }
                        }
                    }
                    val paint = android.graphics.Paint().apply { textSize = 64f }
                    val fixed = families.filter { family ->
                        paint.typeface = android.graphics.Typeface.create(family, android.graphics.Typeface.NORMAL)
                        val width = paint.measureText("W")
                        width > 0 && listOf("i", "0", " ", "@").all {
                            kotlin.math.abs(paint.measureText(it) - width) < 0.1f
                        }
                    }
                    Handler(Looper.getMainLooper()).post { result.success(fixed) }
                }.start()
            }
            "info" -> result.success(
                mapOf(
                    "os" to "android",
                    "major" to Build.VERSION.SDK_INT,
                    "minor" to 0,
                    "build" to 0,
                )
            )
            "computerName" -> result.success(Build.MODEL.takeIf { it.isNotBlank() && it != Build.UNKNOWN })
            "deviceDetails" -> result.success(deviceDetails())
            "enableBackdrop" -> result.success("none")
            "setDark", "startDrag" -> result.success(null)
            "preferRefreshRate" -> {
                // 0: the system's choice. Otherwise the display mode with the
                // highest rate ≤ hz at the current resolution. Kept and asked
                // again when the activity is recreated (rotation), which drops
                // the window's request.
                requestedHz = (call.argument<Number>("hz") ?: 0).toFloat()
                result.success(applyRefreshRate().toDouble())
            }
            "maxRefreshRate" -> {
                val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) activity?.display else null
                val current = display?.mode
                result.success((display?.supportedModes
                    ?.filter { it.physicalWidth == current?.physicalWidth && it.physicalHeight == current?.physicalHeight }
                    ?.maxOfOrNull { it.refreshRate } ?: 0f).toDouble())
            }
            else -> result.notImplemented()
        }
    }

    /** Rate wanted by `preferRefreshRate` (0: the system's choice). */
    private var requestedHz = 0f

    /**
     * Asks for the display mode with the highest rate ≤ [requestedHz] at the
     * current resolution; returns that rate (0 when none). ColorOS drops a
     * window with a full-screen SurfaceView / TextureView to 60 Hz unless the
     * window itself asks for a mode (docs: coloros-60hz research).
     */
    private fun applyRefreshRate(): Float {
        // strategy: S8
        val hz = requestedHz
        val window = activity?.window
        val display = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) activity?.display else null
        if (window == null || display == null) return 0f
        val current = display.mode
        val mode = if (hz <= 0f) null else display.supportedModes
            .filter { it.physicalWidth == current.physicalWidth && it.physicalHeight == current.physicalHeight && it.refreshRate <= hz + 0.5f }
            .maxByOrNull { it.refreshRate }
        val attrs = window.attributes
        val modeId = mode?.modeId ?: 0
        val rate = mode?.refreshRate ?: 0f
        if (attrs.preferredDisplayModeId != modeId || attrs.preferredRefreshRate != rate) {
            attrs.preferredDisplayModeId = modeId
            attrs.preferredRefreshRate = rate
            window.attributes = attrs
        }
        // The mode alone is not enough where the system picks the rate from
        // what layers draw (OPPO ADFR): vote on Flutter's SurfaceView layers too.
        fun visit(view: android.view.View) {
            if (view is android.view.SurfaceView) {
                val surface = view.holder.surface
                if (surface.isValid) try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                        surface.setFrameRate(rate, android.view.Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE,
                            android.view.Surface.CHANGE_FRAME_RATE_ALWAYS)
                    } else {
                        surface.setFrameRate(rate, android.view.Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE)
                    }
                } catch (_: Throwable) {}
            }
            // Android 15+: per-view votes.
            if (Build.VERSION.SDK_INT >= 35) try {
                view.setRequestedFrameRate(if (rate > 0f) rate else android.view.View.REQUESTED_FRAME_RATE_CATEGORY_DEFAULT)
            } catch (_: Throwable) {}
            if (view is android.view.ViewGroup) for (i in 0 until view.childCount) visit(view.getChildAt(i))
        }
        visit(window.decorView)
        return rate
    }

    /** A recreated activity has a new window (and new surfaces): ask again once they exist. */
    private fun reapplyRefreshRate() {
        if (requestedHz <= 0f) return
        val decor = activity?.window?.decorView ?: return
        decor.post { applyRefreshRate() }
        decor.postDelayed({ applyRefreshRate() }, 600)
    }

    private fun deviceDetails(): Map<String, Any> = buildMap {
        val version = Build.VERSION.RELEASE
        if (version.isNotBlank() && version != Build.UNKNOWN) put("osVersion", "Android $version")
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val cpu = Build.SOC_MODEL
            if (cpu.isNotBlank() && cpu != Build.UNKNOWN) put("cpu", cpu)
        }
        activityManager?.let { manager ->
            val memory = ActivityManager.MemoryInfo()
            manager.getMemoryInfo(memory)
            if (memory.totalMem > 0) put("memoryBytes", memory.totalMem)
        }
    }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) { activity = binding.activity; reapplyRefreshRate() }
    override fun onDetachedFromActivityForConfigChanges() { activity = null }
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) { activity = binding.activity; reapplyRefreshRate() }
    override fun onDetachedFromActivity() { activity = null }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stopNetwork?.invoke()
        stopNetwork = null
        networkChannel?.setStreamHandler(null)
        networkChannel = null
        activityManager = null
        remote?.dispose()
        remote = null
        channel?.setMethodCallHandler(null)
        channel = null
    }
}
