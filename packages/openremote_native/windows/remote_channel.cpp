// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#include "remote_channel.h"

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <flutter/standard_method_codec.h>
#include <shellapi.h>

#include <cmath>
#include <memory>
#include <string>
#include <thread>
#include <vector>

#include "remote_channel_internal.h"
#include "remote_clipboard.h"
#include "remote_display.h"
#include "remote_host_session.h"
#include "remote_audio.h"
#include "remote_json.h"
#include "remote_viewer_session.h"
#include "remote_unlock_vault.h"

namespace openremote_native {

using channel_internal::EventSink;
using channel_internal::HelperPath;
using channel_internal::InitMainThread;
using channel_internal::NewId;
using channel_internal::OnMain;
using channel_internal::V;
using flutter::EncodableMap;
using flutter::EncodableValue;

// MARK: - Channel

RemoteChannel::RemoteChannel(flutter::PluginRegistrarWindows* registrar)
    : textures_(registrar->texture_registrar()), registrar_(registrar), alive_(std::make_shared<bool>(true)) {
  InitMainThread();
  // Clean startup; virtual displays are managed per session.
  channel_ = std::make_unique<flutter::MethodChannel<EncodableValue>>(
      registrar->messenger(), "openremote_native/remote", &flutter::StandardMethodCodec::GetInstance());
  channel_->SetMethodCallHandler([this](const auto& call, auto result) { Handle(call, std::move(result)); });
}

IDXGIAdapter* RemoteChannel::Adapter() {
  if (!adapter_asked_) {
    adapter_asked_ = true;
    registrar_->GetGraphicsAdapter(&adapter_);
  }
  return adapter_;
}

RemoteChannel::~RemoteChannel() {
  *alive_ = false;
  for (auto& [id, session] : viewers_) session->Stop();
  for (auto& [id, session] : hosts_) session->Stop(true);
  // Owned by the engine registrar. Its messenger is already shutting down
  // here, so calling FlutterDesktopMessengerSetCallback is unsafe.
}

void RemoteChannel::Handle(const flutter::MethodCall<EncodableValue>& call,
                           std::unique_ptr<flutter::MethodResult<EncodableValue>> result) {
  static const EncodableMap kEmpty;
  const auto* args_ptr = std::get_if<EncodableMap>(call.arguments());
  const EncodableMap& args = args_ptr ? *args_ptr : kEmpty;
  const std::string& method = call.method_name();
  const std::string id = json::Str(args, "id");

  if (method == "unlockVaultBiometrics" || method == "unlockVaultWrite" ||
      method == "unlockVaultRead" || method == "unlockVaultDelete") {
    result->Success(UnlockVault(method, args));
    return;
  }
  if (method == "localClipboardRevision") {
    result->Success(EncodableValue(remote_clipboard::Revision()));
    return;
  }
  if (method == "localClipboardRead") {
    const auto item = remote_clipboard::Read();
    result->Success(item ? EncodableValue(*item) : EncodableValue());
    return;
  }
  if (method == "localClipboardWrite") {
    const auto revision = remote_clipboard::Write(args);
    result->Success(revision ? EncodableValue(*revision) : EncodableValue());
    return;
  }

  // Sends an event for session [sid] on [name] while this channel lives.
  auto sink = [this](const char* name, std::string sid, bool viewer) -> EventSink {
    std::weak_ptr<bool> alive = alive_;
    return [this, alive, name, sid, viewer](EncodableMap event) {
      auto token = alive.lock();
      if (!token || !*token) return;
      const bool ended = json::Str(event, "kind") == "ended";
      channel_->InvokeMethod(name, std::make_unique<EncodableValue>(EncodableMap{
                                       {V("id"), EncodableValue(sid)}, {V("event"), EncodableValue(event)}}));
      if (ended) {
        // Drop the session after this call returns.
        OnMain([this, alive, sid, viewer] {
          auto t = alive.lock();
          if (!t || !*t) return;
          if (viewer) {
            viewers_.erase(sid);
          } else {
            hosts_.erase(sid);
          }
        });
      }
    };
  };

  if (method == "hostService") {
    // The OpenRemote service (lock screen, sign-in screen, UAC prompts).
    bool installed = false, running = false, needs_update = false, path_changed = false;
    if (SC_HANDLE manager = ::OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT)) {
      if (SC_HANDLE service = ::OpenServiceW(manager, L"OpenRemote", SERVICE_QUERY_STATUS)) {
        installed = true;
        SERVICE_STATUS status{};
        running = ::QueryServiceStatus(service, &status) && status.dwCurrentState == SERVICE_RUNNING;
        ::CloseServiceHandle(service);
      }
      needs_update = installed;
      if (installed) {
        if (SC_HANDLE service = ::OpenServiceW(manager, L"OpenRemote", SERVICE_QUERY_CONFIG)) {
          DWORD bytes = 0;
          ::QueryServiceConfigW(service, nullptr, 0, &bytes);
          std::vector<BYTE> storage(bytes);
          auto* config = reinterpret_cast<QUERY_SERVICE_CONFIGW*>(storage.data());
          if (bytes && ::QueryServiceConfigW(service, config, bytes, &bytes)) {
            int count = 0;
            LPWSTR* service_args = ::CommandLineToArgvW(config->lpBinaryPathName, &count);
            const auto helper = HelperPath();
            const bool display_name_matches = config->lpDisplayName &&
                ::CompareStringOrdinal(config->lpDisplayName, -1, L"OpenRemoteService v2", -1, FALSE) == CSTR_EQUAL;
            // A protected copy carries the original helper path as its last
            // argument. It is only an identity, never a command to execute.
            const bool valid = service_args && (count == 3 || count == 4) &&
                wcscmp(service_args[1], L"service") == 0 && wcscmp(service_args[2], L"run") == 0;
            const bool matches = valid && !helper.empty() &&
                ::CompareStringOrdinal(service_args[count == 4 ? 3 : 0], -1,
                                       helper.c_str(), -1, TRUE) == CSTR_EQUAL;
            path_changed = valid && !helper.empty() && !matches;
            needs_update = !display_name_matches || !matches;
            if (!needs_update && count == 4) {
              WIN32_FILE_ATTRIBUTE_DATA installed_file{}, local{};
              needs_update = !::GetFileAttributesExW(service_args[0], GetFileExInfoStandard, &installed_file) ||
                  !::GetFileAttributesExW(helper.c_str(), GetFileExInfoStandard, &local) ||
                  installed_file.nFileSizeLow != local.nFileSizeLow ||
                  installed_file.nFileSizeHigh != local.nFileSizeHigh ||
                  ::CompareFileTime(&installed_file.ftLastWriteTime, &local.ftLastWriteTime) < 0;
            }
            if (service_args) ::LocalFree(service_args);
          }
          ::CloseServiceHandle(service);
        }
      }
      ::CloseServiceHandle(manager);
    }
    result->Success(EncodableValue(EncodableMap{{V("supported"), EncodableValue(true)},
                                                {V("installed"), EncodableValue(installed)},
                                                {V("running"), EncodableValue(running)},
                                                {V("needsUpdate"), EncodableValue(needs_update)},
                                                {V("pathChanged"), EncodableValue(path_changed)},
                                                {V("virtualDisplay"), EncodableValue(virtual_display::Installed())}}));
    return;
  }
  if (method == "installHostService") {
    // `open-remote service install` elevated (Windows asks for approval).
    const std::wstring helper = HelperPath();
    if (helper.empty()) {
      result->Error("helper_missing");
      return;
    }
    SHELLEXECUTEINFOW info{sizeof(info)};
    info.fMask = SEE_MASK_NOCLOSEPROCESS;
    info.lpVerb = L"runas";
    info.lpFile = helper.c_str();
    const bool vdd = json::Bool(args, "virtualDisplay"), uninstall = json::Bool(args, "uninstall");
    info.lpParameters = vdd ? (uninstall ? L"service vdd-uninstall" : L"service vdd-install")
                            : (uninstall ? L"service uninstall" : L"service install");
    info.nShow = SW_HIDE;
    if (!::ShellExecuteExW(&info) || !info.hProcess) {
      const DWORD error = ::GetLastError();
      result->Error(error == ERROR_CANCELLED ? "cancelled" :
                    error == ERROR_ACCESS_DENIED ? "access_denied" : "launch_failed",
                    std::to_string(error));
      return;
    }
    auto shared = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
    HANDLE process = info.hProcess;
    std::thread([process, shared] {
      const DWORD wait = ::WaitForSingleObject(process, 300000);
      DWORD code = 1;
      const bool finished = wait == WAIT_OBJECT_0 && ::GetExitCodeProcess(process, &code);
      ::CloseHandle(process);
      OnMain([shared, wait, finished, code] {
        if (!finished) {
          shared->Error(wait == WAIT_TIMEOUT ? "timeout" : "status_failed");
          return;
        }
        // See winsvc.InstallExitCode.
        switch (code) {
          case 0: shared->Success(EncodableValue(true)); break;
          case 10: shared->Error("vdd_conflict"); break;
          case 11: shared->Error("cancelled"); break;
          case 12: shared->Error("access_denied"); break;
          case 13: shared->Error("files_missing"); break;
          default: shared->Error("install_failed", std::to_string(code)); break;
        }
      });
    }).detach();
    return;
  }
  if (method == "hostMicrophoneSetupIssue") {
    if (HasVirtualMicrophone()) result->Success();
    else result->Success(V("windows-virtual-device-missing"));
    return;
  }
  if (method == "installHostMicrophone") {
    auto shared = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
    channel_internal::InstallVirtualMicrophone([shared](const char* error) {
      if (error) shared->Error(error);
      else shared->Success();
    });
    return;
  }
  if (method == "available") {
    result->Success(EncodableValue(EncodableMap{{V("helper"), EncodableValue(!HelperPath().empty())},
                                                {V("host"), EncodableValue(true)}}));
  } else if (method == "viewerStart") {
    const std::string server = json::Str(args, "server"), token = json::Str(args, "token");
    const std::string source = json::Str(args, "source"), target = json::Str(args, "target");
    const std::string assist_target = json::Str(args, "assistTarget");
    const std::string verify_code = json::Str(args, "verifyCode");
    const bool use_favorite_code = json::Bool(args, "useFavoriteCode");
    const bool save_favorite_code = json::Bool(args, "saveFavoriteCode");
    if (server.empty() || token.empty() || source.empty() || (target.empty() && assist_target.empty())) {
      result->Error("invalid_request");
      return;
    }
    if (HelperPath().empty()) {
      result->Error("helper_missing");
      return;
    }
    // Windows' decoder stops at 4K: "high" becomes "uhd".
    std::string profile = json::Str(args, "profile", "high");
    if (profile == "high") profile = "uhd";
    const std::string sid = NewId();
    auto* view = registrar_->GetView();
    auto session = std::make_shared<ViewerSession>(textures_, Adapter(), view ? view->GetNativeWindow() : nullptr,
                                                   sink("viewerEvent", sid, true));
    EncodableMap connect{{V("kind"), V("connect")},
                         {V("token"), EncodableValue(token)},
                         {V("source"), EncodableValue(source)},
                         {V("mode"), EncodableValue(json::Str(args, "mode", "control"))},
                         {V("profile"), EncodableValue(profile)}};
    if (json::Bool(args, "observeStreamHealth")) connect[V("observeStreamHealth")] = EncodableValue(true);
    if (!assist_target.empty()) {
      connect[V("assistTarget")] = EncodableValue(assist_target);
      if (!verify_code.empty()) connect[V("verifyCode")] = EncodableValue(verify_code);
      if (use_favorite_code) connect[V("useFavoriteCode")] = EncodableValue(true);
      if (save_favorite_code) connect[V("saveFavoriteCode")] = EncodableValue(true);
    } else {
      connect[V("target")] = EncodableValue(target);
    }
    if (!session->Start(server, connect)) {
      result->Error("start_failed");
      return;
    }
    viewers_[sid] = session;
    result->Success(EncodableValue(
        EncodableMap{{V("id"), EncodableValue(sid)}, {V("textureId"), EncodableValue(session->texture_id())},
                     {V("nativeVideo"), EncodableValue(session->native_video())}}));
  } else if (method == "viewerHdrViewport") {
    if (auto it = viewers_.find(id); it != viewers_.end()) {
      const auto rect = [](const EncodableMap& map) -> RECT {
        const auto read = [&](const char* key) -> LONG {
          const double n = json::Num(map, key);
          return std::isfinite(n) && n >= -32768 && n <= 32768 ? static_cast<LONG>(n) : 0;
        };
        return {read("left"), read("top"), read("right"), read("bottom")};
      };
      std::vector<RECT> exclusions;
      if (const auto* field = json::Field(args, "exclude")) {
        if (const auto* boxes = std::get_if<flutter::EncodableList>(field); boxes && boxes->size() <= 64) {
          for (const auto& box : *boxes) {
            if (const auto* map = std::get_if<EncodableMap>(&box)) exclusions.push_back(rect(*map));
          }
        }
      }
      it->second->PictureViewport(rect(args), exclusions);
    }
    result->Success();
  } else if (method == "viewerSmooth") {
    auto it = viewers_.find(id);
    if (it != viewers_.end()) it->second->SetSmooth(json::Bool(args, "on"));
    result->Success();
  } else if (method == "viewerInput") {
    auto it = viewers_.find(id);
    if (const auto* input = json::Map(args, "input"); input && it != viewers_.end()) it->second->Input(*input);
    result->Success();
  } else if (method == "viewerClipboard") {
    auto it = viewers_.find(id);
    if (const auto* clip = json::Map(args, "clip"); clip && it != viewers_.end()) it->second->Clipboard(*clip);
    result->Success();
  } else if (method == "viewerLaunch") {
    auto it = viewers_.find(id);
    if (it != viewers_.end()) {
      it->second->LaunchApp(json::Str(args, "requestId"), json::Str(args, "appId"));
    }
    result->Success();
  } else if (method == "viewerQuality") {
    auto it = viewers_.find(id);
    if (const auto* command = json::Map(args, "command"); command && it != viewers_.end()) {
      it->second->Quality(*command);
    }
    result->Success();
  } else if (method == "viewerMute") {
    if (auto it = viewers_.find(id); it != viewers_.end()) it->second->SetMuted(json::Bool(args, "muted"));
    result->Success();
  } else if (method == "viewerMicrophone") {
    auto it = viewers_.find(id);
    if (it == viewers_.end()) {
      result->Error("invalid_request");
      return;
    }
    it->second->SetMicrophone(json::Bool(args, "enabled"), json::Str(args, "inputUid"),
                              json::Bool(args, "installDriver"));
    result->Success();
  } else if (method == "microphoneInputs") {
    flutter::EncodableList devices;
    for (const auto& device : ListMicrophoneInputs()) {
      devices.push_back(EncodableValue(
          EncodableMap{{V("uid"), EncodableValue(device.uid)}, {V("name"), EncodableValue(device.name)}}));
    }
    result->Success(EncodableValue(std::move(devices)));
  } else if (method == "viewerScreenshot") {
    auto it = viewers_.find(id);
    if (it == viewers_.end()) {
      result->Error("no_session", "Session not found");
      return;
    }
    auto shared_result = std::shared_ptr<flutter::MethodResult<EncodableValue>>(std::move(result));
    auto reply = [shared_result](std::vector<uint8_t> png, int width, int height) {
      if (png.empty() || width <= 0 || height <= 0) {
        shared_result->Error("no_frame", "No decoded frame yet");
        return;
      }
      shared_result->Success(EncodableValue(EncodableMap{
          {V("png"), EncodableValue(std::move(png))},
          {V("width"), EncodableValue(width)},
          {V("height"), EncodableValue(height)},
      }));
    };
    const int slot = static_cast<int>(json::Num(args, "slot"));
    if (slot > 0) {
      it->second->WindowScreenshot(slot, std::move(reply));
    } else {
      it->second->Screenshot(std::move(reply));
    }
  } else if (method == "viewerWindowFrames") {
    auto it = viewers_.find(id);
    result->Success(EncodableValue(it == viewers_.end() ? flutter::EncodableList{} : it->second->WindowFrames()));
  } else if (method == "viewerStop") {
    if (auto it = viewers_.find(id); it != viewers_.end()) it->second->Stop();
    result->Success();
  } else if (method == "hostStart") {
    const std::string server = json::Str(args, "server"), token = json::Str(args, "token");
    const std::string device = json::Str(args, "device"), name = json::Str(args, "name");
    if (server.empty() || token.empty() || device.empty()) {
      result->Error("invalid_request");
      return;
    }
    if (HelperPath().empty()) {
      result->Error("helper_missing");
      return;
    }
    const auto* display = json::Map(args, "secondDisplay");
    if (display) {
      const auto width = json::Num(*display, "width"), height = json::Num(*display, "height");
      if (json::Str(*display, "target").empty() || json::Str(*display, "profile").empty() ||
          width < 640 || width > 1920 || height < 640 || height > 1920) {
        result->Error("invalid_request");
        return;
      }
      if (!virtual_display::Installed()) {
        result->Error("second-display-driver");
        return;
      }
    }
    const std::string sid = NewId();
    auto session = std::make_shared<HostSession>(sink("hostEvent", sid, false), json::Bool(args, "privacy"),
                                                 json::Bool(args, "lockOnEnd"));
    if (!session->Start(server, token, device, name, display)) {
      result->Error("start_failed");
      return;
    }
    std::weak_ptr<bool> alive = alive_;
    session->replace = [this, alive, sid](std::shared_ptr<HostSession> next) {
      if (auto token = alive.lock(); token && *token) hosts_[sid] = std::move(next);
    };
    hosts_[sid] = session;
    result->Success(EncodableValue(sid));
  } else if (method == "hostAnswer") {
    auto it = hosts_.find(id);
    result->Success(EncodableValue(it == hosts_.end() ? std::string("deny")
                                                      : it->second->Answer(args)));
  } else if (method == "hostSecondDisplayViewOnly") {
    const auto it = hosts_.find(id);
    const auto* value = json::Field(args, "viewOnly");
    const auto* enabled = value ? std::get_if<bool>(value) : nullptr;
    result->Success(EncodableValue(it != hosts_.end() && enabled &&
                                  it->second->SetSecondDisplayViewOnly(*enabled)));
  } else if (method == "openDisplaySettings") {
    const auto opened = ::ShellExecuteW(nullptr, L"open", L"ms-settings:display", nullptr, nullptr, SW_SHOWNORMAL);
    result->Success(EncodableValue(reinterpret_cast<INT_PTR>(opened) > 32));
  } else if (method == "hostEndSession") {
    if (auto it = hosts_.find(id); it != hosts_.end()) it->second->EndSession(json::Str(args, "requestId"));
    result->Success();
  } else if (method == "hostStop") {
    if (auto it = hosts_.find(id); it != hosts_.end()) it->second->Stop();
    result->Success();
  } else if (method == "hostPermissions") {
    // Windows asks for nothing to capture the screen or send input.
    result->Success(EncodableValue(EncodableMap{{V("screen"), EncodableValue(true)},
                                                {V("input"), EncodableValue(true)},
                                                {V("fullDisk"), EncodableValue(true)},
                                                {V("screenPending"), EncodableValue(false)}}));
  } else if (method == "openPermissionSettings" || method == "relaunch") {
    result->Success();
  } else {
    result->NotImplemented();
  }
}

}  // namespace openremote_native
