// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_SERVICE_H_
#define OPENREMOTE_NATIVE_REMOTE_SERVICE_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#include <atomic>
#include <string>
#include <thread>

#pragma comment(lib, "advapi32.lib")

namespace openremote_native::service_pipe {

inline DWORD RunningPID() {
  DWORD pid = 0;
  if (SC_HANDLE scm = ::OpenSCManagerW(nullptr, nullptr, SC_MANAGER_CONNECT)) {
    if (SC_HANDLE service = ::OpenServiceW(scm, L"OpenRemote", SERVICE_QUERY_STATUS)) {
      SERVICE_STATUS_PROCESS status{};
      DWORD needed = 0;
      if (::QueryServiceStatusEx(service, SC_STATUS_PROCESS_INFO, reinterpret_cast<BYTE*>(&status),
                                 sizeof(status), &needed) && status.dwCurrentState == SERVICE_RUNNING) {
        pid = status.dwProcessId;
      }
      ::CloseServiceHandle(service);
    }
    ::CloseServiceHandle(scm);
  }
  return pid;
}

inline void WarnIncompatible() {
  static std::atomic<bool> warned{false};
  if (warned.exchange(true)) return;
  std::thread([] {
    const bool chinese = PRIMARYLANGID(::GetUserDefaultUILanguage()) == LANG_CHINESE;
    ::MessageBoxW(nullptr, chinese
        ? L"无法验证系统助手或当前登录身份。请用当前桌面账号正常打开应用，勿右键以管理员身份运行。如仍失败，请同时更新应用和系统助手。"
        : L"Open OpenRemote normally as the current desktop user, without Run as administrator. If verification still fails, update the app and system helper together.",
        L"OpenRemote", MB_OK | MB_ICONWARNING | MB_SETFOREGROUND);
  }).detach();
}

// Never send legacy top-level commands, even when an old service is running.
// Limit the client end to data access. FILE_GENERIC_WRITE includes the right
// to create additional pipe instances.
inline std::string Call(const std::string& operation) {
  const DWORD pid = RunningPID();
  if (!pid) return {};
  constexpr auto name = L"\\\\.\\pipe\\openremote-service-v2";
  HANDLE pipe = INVALID_HANDLE_VALUE;
  for (int i = 0; i < 3; ++i) {
    pipe = ::CreateFileW(name, FILE_READ_DATA | FILE_WRITE_DATA | FILE_READ_ATTRIBUTES | SYNCHRONIZE, 0, nullptr,
                         OPEN_EXISTING, SECURITY_SQOS_PRESENT | SECURITY_ANONYMOUS, nullptr);
    if (pipe != INVALID_HANDLE_VALUE || ::GetLastError() != ERROR_PIPE_BUSY) break;
    ::WaitNamedPipeW(name, 500);
  }
  ULONG server = 0;
  std::string reply;
  if (pipe != INVALID_HANDLE_VALUE) {
    if (::GetNamedPipeServerProcessId(pipe, &server) && server == pid && RunningPID() == pid) {
      const auto request = "{\"version\":2,\"request\":" + operation + "}\n";
      DWORD wrote = 0;
      if (::WriteFile(pipe, request.data(), static_cast<DWORD>(request.size()), &wrote, nullptr) &&
          wrote == request.size()) {
        char buffer[512];
        DWORD got = 0;
        while (reply.size() < 4096 && reply.find('\n') == std::string::npos &&
               ::ReadFile(pipe, buffer, sizeof(buffer), &got, nullptr) && got) {
          reply.append(buffer, got);
        }
      }
    }
    ::CloseHandle(pipe);
  }
  if (reply.find("\"version\":2") == std::string::npos || reply.find("Update OpenRemote") != std::string::npos) {
    WarnIncompatible();
    return {};
  }
  return reply;
}

}  // namespace openremote_native::service_pipe
#endif
