// SPDX-License-Identifier: GPL-3.0-only
// OpenRemote original portions only. Copyright (c) 2026 pepedd864.
// See LICENSE and NOTICE (GPLv3 section 7(b) attribution). No warranty.
// Third-party materials retain their own licenses. See THIRD_PARTY.md.

#ifndef OPENREMOTE_NATIVE_REMOTE_DESK_POLICY_H_
#define OPENREMOTE_NATIVE_REMOTE_DESK_POLICY_H_

#include <string_view>

namespace openremote_native {

// A new helper command must explicitly opt in to view-only sessions.
constexpr bool AllowsDeskCommand(bool control, std::string_view kind) {
  return control || kind == "start" || kind == "stop" || kind == "capture-drain" ||
         kind == "switch-display" || kind == "keyframe" || kind == "video-pause" ||
         kind == "video-resume" || kind == "video-cadence" || kind == "bitrate" ||
         kind == "cursor" || kind == "multiscreen-start" || kind == "multiscreen-stop" ||
         kind == "multiscreen-cursor" || kind == "multiscreen-rate" ||
         kind == "multiscreen-keyframe" || kind == "multiscreen-format";
}

static_assert(AllowsDeskCommand(false, "start") && AllowsDeskCommand(true, "input"));
static_assert(!AllowsDeskCommand(false, "input") && !AllowsDeskCommand(false, "unlock-request"));
static_assert(!AllowsDeskCommand(false, "window-resize") && !AllowsDeskCommand(false, "window-focus"));
static_assert(!AllowsDeskCommand(false, "sas") && !AllowsDeskCommand(false, "unknown"));

}  // namespace openremote_native
#endif
