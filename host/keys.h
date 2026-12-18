// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "include/internal/cef_types_wrappers.h"

#include <cstdint>
#include <string>
#include <vector>

namespace ecef {

struct KeySpec {
    int vkey = 0;           // Windows virtual key code (matches CefKeyEvent::windows_key_code)
    uint32_t mods = 0;      // Bitmask of EVENTFLAG_{CONTROL,ALT,SHIFT,COMMAND}_DOWN
    std::string spec;       // Original Emacs key spec string (e.g. "C-g", "<escape>", "M-x")
};

bool parseEmacsKeySpec(const std::string &specStr, KeySpec &out);

class KeyMatcher {
public:
    void setKeys(std::vector<KeySpec> unfocus, std::vector<KeySpec> forward);

    // Returns true if the event matches an unfocus or forward key.
    // Sets *isUnfocus and *specOut when matched.
    bool match(const CefKeyEvent &ev, bool *isUnfocus, std::string *specOut) const;
    bool matchKey(int vkey, uint32_t modifiers, bool *isUnfocus, std::string *specOut) const;

private:
    std::vector<KeySpec> unfocus_;
    std::vector<KeySpec> forward_;
};

} // namespace ecef
