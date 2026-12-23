// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

// Ctrl+Alt+Del for a viewer (input kind "sas"): only a service may raise
// the secure attention sequence, so the OpenRemote service (internal/winsvc)
// calls SendSAS when asked on its pipe. Sessions offer it ("sas" in their
// session-state `supports`) while that service is running.
#ifndef OPENREMOTE_NATIVE_REMOTE_SAS_H_
#define OPENREMOTE_NATIVE_REMOTE_SAS_H_

#ifndef NOMINMAX
#define NOMINMAX
#endif
#include <windows.h>

#pragma comment(lib, "advapi32.lib")

#include <string>
#include <thread>

#include "remote_service.h"

namespace openremote_native::sas {

inline void Send(DWORD helper) {
  std::thread([helper] {
    service_pipe::Call("{\"sas\":true,\"helper\":" + std::to_string(helper) + "}");
  }).detach();
}

}  // namespace openremote_native::sas
#endif
