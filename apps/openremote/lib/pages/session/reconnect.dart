// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:openremote_native/openremote_native.dart';
import 'package:openremote_ui/openremote_ui.dart';

import '../../strings.dart';
import 'session_hint.dart';
import 'session_multiscreen.dart';

/// One deadline spans ICE recovery, DNS failures and replacement viewers.
/// Receiving waiting/accepted must not renew the connection budget.
class ReconnectWindow {
  Timer? _deadline;
  int _attempt = 0;
  String? detail;

  bool get active => _deadline != null;

  /// The app came back from the background during this outage.
  bool _renewed = false;

  /// Time spent in the background does not count towards the deadline.
  void renew(void Function() expired) {
    end();
    begin(expired);
    _renewed = true;
  }

  void begin(void Function() expired) {
    _deadline ??= Timer(const Duration(seconds: 60), () {
      end();
      expired();
    });
  }

  Duration next({bool immediate = false}) {
    // A validated handoff gets one immediate attempt. DNS failures still
    // back off, and a short host registration race need not cost a second.
    if (immediate && _attempt == 0) {
      _attempt++;
      return Duration.zero;
    }
    const delays = [250, 250, 500, 1000, 2000, 4000];
    return Duration(
      milliseconds: delays[(_attempt++).clamp(0, delays.length - 1)],
    );
  }

  void end() {
    _deadline?.cancel();
    _deadline = null;
    _attempt = 0;
    _renewed = false;
  }

  static bool transient(Map<String, Object?> event) {
    final message = event['error'] as String? ?? '';
    if (event['errorCode'] case final String code when code.isNotEmpty) {
      return const {
        'session_rejoin',
        'network_unavailable',
        'account_host_unavailable',
        'session_timeout',
        'no_ice_path',
        'signal_disconnected',
      }.contains(code);
    }
    return message == '连接已结束或等待超时' ||
        message == '没有找到可用的直连或中继路径' ||
        message == '信令连接中断，请重新连接' ||
        RegExp(
          r'no such host|network is unreachable|connection reset|i/o timeout|connection refused|no route to host|context deadline exceeded',
          caseSensitive: false,
        ).hasMatch(message);
  }

  static bool timedOut(Map<String, Object?> event) =>
      event['errorCode'] == 'recovery_failed' || event['error'] == timeout;

  bool retry(Map<String, Object?> event, {bool background = false}) {
    if (transient(event)) return true;
    // The native deadline also ran out while the app was away.
    if (timedOut(event)) return background || _renewed;
    if (!active) return false;
    if (event['errorCode'] case final String code when code.isNotEmpty) {
      return const {'device_offline', 'server_full', 'server_unavailable', 'relay_disabled'}.contains(code);
    }
    return event['error'] == '设备不存在或已离线';
  }

  static const timeout = '网络中断，60 秒内未能恢复连接';
}

const _hostError = '被控端出错：';

/// A failure on the controlled computer, in words. The raw text stays under
/// "details".
String _hostFailure(String raw) {
  bool has(String pattern) => RegExp(pattern, caseSensitive: false).hasMatch(raw);
  if (has('No interactive desktop')) return '被控端没有可用的桌面，请先在电脑上登录';
  if (has('still closing')) return '被控端的上一次远程连接还没有完全结束，请稍后重试';
  if (has('snapshot or restore')) return '被控端无法读取显示器布局';
  if (has('desktop helper')) return '被控端的系统助手已断开，请重试';
  if (has('permission-screen')) return '被控端没有录屏权限，请在电脑上允许';
  if (has('encoder|编码')) return '被控端无法启动视频编码器';
  if (has('capture|采集|desktop|display|output|0x[0-9a-f]{8}')) return '被控端无法采集屏幕画面';
  if (has('直连或中继')) return '没有找到可用的直连或中继路径';
  return RegExp(r'[\u4e00-\u9fff]').hasMatch(raw) ? '$_hostError$raw' : '被控端出错，连接已断开';
}

String connectionMessage(String detail) {
  if (detail.startsWith(_hostError)) {
    return _hostFailure(detail.substring(_hostError.length));
  }
  if (detail == 'No interactive desktop is available') {
    return '被控端没有可用的桌面，请先在电脑上登录';
  }
  if (detail.contains('TURN 中转')) return '服务器没有开启中转，请关闭“优先使用中转线路”后重试';
  if (detail.contains('账号登录已失效')) return '登录已失效，请重新登录';
  if (detail.contains('证书')) return '无法验证服务器证书，请检查服务器地址和系统时间';
  if (detail.contains('传入会话')) return '其他设备正在控制这台电脑';
  if (detail.contains('服务器连接数已满')) return '服务器连接数已满，请稍后再试';
  if (detail.contains('服务器暂时不可用')) return '服务器暂时不可用，请稍后再试';
  if (detail.contains('no such host')) return '无法解析服务器地址，请检查网络连接';
  if (RegExp(r'[a-zA-Z]{4,}').hasMatch(detail) &&
      (!RegExp(r'[\u4e00-\u9fff]').hasMatch(detail) ||
          detail.contains('WebSocket') ||
          detail.contains('dial tcp') ||
          detail.contains('context deadline'))) {
    return '连接失败，请检查网络和服务器地址';
  }
  return detail;
}

Future<void> showConnectionDetail(BuildContext context, String detail) =>
    showOUDialog<void>(
      context,
      builder: (ctx) => ORDialog(
        title: '连接详情',
        width: 420,
        actions: [
          ORButton(
            label: '关闭',
            variant: ORButtonVariant.primary,
            onPressed: () => Navigator.pop(ctx),
          ),
        ],
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 280),
          child: SingleChildScrollView(
            child: SelectableText(
              detail,
              style: ctx.or.text.body.copyWith(color: ctx.or.colors.textSecondary),
            ),
          ),
        ),
      ),
    );

/// Display-only ownership. Never send input to a retiring viewer, or use
/// its size to decide whether the replacement has produced its first frame.
///
/// Keeps everything that placed the last picture, so freezing it moves nothing.
class RetainedPicture {
  RetainedPicture(
    this.viewer,
    this.size,
    this.hdr, {
    this.colorTexture,
    this.nativeVideo = false,
    SessionMultiScreen? multiScreen,
  }) : screens = multiScreen?.merged,
       tile = multiScreen?.mainTile;

  final ORRemoteViewer viewer;
  final Size size;
  final bool hdr;
  final bool nativeVideo;
  final int? colorTexture;
  final MultiScreenLayout? screens;
  final MultiScreenTile? tile;

  Size get pictureSize => screens?.bounds.size ?? tile?.bounds.size ?? size;

  void release() => unawaited(viewer.stop());
}

/// Marks the frozen picture while the connection comes back. The picture
/// itself stays untouched, without a scrim, so nothing changes colour or
/// place. Kept outside the normal connection switcher so a completed recovery
/// removes it in the very same frame.
class ReconnectOverlay extends StatefulWidget {
  const ReconnectOverlay({
    super.key,
    this.badgeKey,
    this.label,
    this.delay = const Duration(milliseconds: 1500),
  });

  final Key? badgeKey;
  final String? label;
  final Duration delay;

  @override
  State<ReconnectOverlay> createState() => _ReconnectOverlayState();
}

class _ReconnectOverlayState extends State<ReconnectOverlay> {
  late bool _shown = widget.delay == Duration.zero;
  bool _long = false;
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    if (!_shown) {
      _timer = Timer(widget.delay, () {
        setState(() => _shown = true);
        _waitLong();
      });
    } else {
      _waitLong();
    }
  }

  void _waitLong() {
    if (widget.label != null) return;
    _timer = Timer(const Duration(seconds: 8), () => setState(() => _long = true));
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_shown) return const AbsorbPointer(child: SizedBox.expand());
    final s = S.of(context);
    return AbsorbPointer(
      child: SizedBox.expand(
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: 0, end: 1),
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
          builder: (_, opacity, child) => Opacity(opacity: opacity, child: child),
          child: Center(
            child: Semantics(
              liveRegion: true,
              child: SessionHintCard(
                key: widget.badgeKey,
                leading: const ORLoading(size: 14, strokeWidth: 2, color: Colors.white),
                text: widget.label ?? s.reconnectingSession,
                tip: _long ? s.reconnectingTip : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
