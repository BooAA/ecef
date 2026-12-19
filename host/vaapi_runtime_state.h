// SPDX-License-Identifier: GPL-3.0-or-later
//
// Runtime VA-API decode state parsed from the current session's host log
// (emitted by Chromium's VA-API patch in the GPU process).
#pragma once

#include <string>
#include <sys/types.h>

namespace ecef {

struct VaapiRuntimeState {
    std::string decodePath;      // "hw + LINEAR", "hw + implicit", "hw + 0x<hex>", "sw-fallback", or ""
    std::string vppModifier;     // e.g. "0x0", "0xffffffffffffff", "0x100000000000009", or ""
    std::string disabledReason;  // e.g. "hw decode disabled: non-linear modifier 0x...", or ""
};

// Parse the current host session's VA-API runtime state from LOG_FILE (or
// $ECEF_HOST_LOG_FILE when LOG_FILE is empty).
VaapiRuntimeState probeVaapiRuntimeState(const std::string &logFile, pid_t hostPid);

} // namespace ecef
