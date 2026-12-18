// SPDX-License-Identifier: GPL-3.0-or-later
#include "keys.h"

#include <algorithm>
#include <cctype>

namespace ecef {

namespace {

constexpr uint32_t kRelevantMods =
    EVENTFLAG_CONTROL_DOWN | EVENTFLAG_ALT_DOWN | EVENTFLAG_SHIFT_DOWN | EVENTFLAG_COMMAND_DOWN;

int parseKeyName(const std::string &name, uint32_t &mods)
{
    std::string s = name;
    if (s.size() > 2 && s.front() == '<' && s.back() == '>') {
        s = s.substr(1, s.size() - 2);
    }
    std::string lower = s;
    std::transform(lower.begin(), lower.end(), lower.begin(),
                   [](unsigned char c) { return static_cast<char>(std::tolower(c)); });

    if (lower == "esc" || lower == "escape") return 0x1B;  // VKEY_ESCAPE
    if (lower == "ret" || lower == "return") return 0x0D;  // VKEY_RETURN
    if (lower == "tab") return 0x09;                       // VKEY_TAB
    if (lower == "spc" || lower == "space") return 0x20;   // VKEY_SPACE
    if (lower == "del" || lower == "backspace" || lower == "bs") return 0x08;  // VKEY_BACK
    if (lower == "delete" || lower == "deletechar") return 0x2E;  // VKEY_DELETE
    if (lower == "left") return 0x25;
    if (lower == "up") return 0x26;
    if (lower == "right") return 0x27;
    if (lower == "down") return 0x28;
    if (lower == "home") return 0x24;
    if (lower == "end") return 0x23;
    if (lower == "prior" || lower == "pageup") return 0x21;
    if (lower == "next" || lower == "pagedown") return 0x22;
    if (lower.size() >= 2 && lower.size() <= 3 && lower[0] == 'f') {
        int n = 0;
        bool allDigits = true;
        for (size_t i = 1; i < lower.size(); ++i) {
            if (lower[i] < '0' || lower[i] > '9') {
                allDigits = false;
                break;
            }
            n = n * 10 + (lower[i] - '0');
        }
        if (allDigits && n >= 1 && n <= 12) return 0x70 + (n - 1);  // VKEY_F1..F12
    }

    if (s.size() == 1) {
        unsigned char c = static_cast<unsigned char>(s[0]);
        if (c >= 'a' && c <= 'z') {
            return 'A' + (c - 'a');
        }
        if (c >= 'A' && c <= 'Z') {
            mods |= EVENTFLAG_SHIFT_DOWN;
            return c;
        }
        if (c >= '0' && c <= '9') {
            return c;
        }
    }
    return 0;
}

} // namespace

bool parseEmacsKeySpec(const std::string &specStr, KeySpec &out)
{
    std::string rest = specStr;
    while (!rest.empty() && std::isspace(static_cast<unsigned char>(rest.front())))
        rest.erase(rest.begin());
    while (!rest.empty() && std::isspace(static_cast<unsigned char>(rest.back())))
        rest.pop_back();
    if (rest.empty()) return false;

    uint32_t mods = 0;
    while (rest.size() >= 2 && rest[1] == '-') {
        char m = rest[0];
        if (m == 'C') {
            mods |= EVENTFLAG_CONTROL_DOWN;
        } else if (m == 'M') {
            mods |= EVENTFLAG_ALT_DOWN;
        } else if (m == 'S') {
            mods |= EVENTFLAG_SHIFT_DOWN;
        } else if (m == 's') {
            mods |= EVENTFLAG_COMMAND_DOWN;
        } else {
            break;
        }
        rest.erase(0, 2);
    }

    int vk = parseKeyName(rest, mods);
    if (vk == 0) return false;

    out.vkey = vk;
    out.mods = mods & kRelevantMods;
    out.spec = specStr;
    return true;
}

void KeyMatcher::setKeys(std::vector<KeySpec> unfocus, std::vector<KeySpec> forward)
{
    unfocus_ = std::move(unfocus);
    forward_ = std::move(forward);
}

bool KeyMatcher::match(const CefKeyEvent &ev, bool *isUnfocus, std::string *specOut) const
{
    if (ev.type != KEYEVENT_RAWKEYDOWN && ev.type != KEYEVENT_KEYDOWN)
        return false;
    return matchKey(ev.windows_key_code, ev.modifiers, isUnfocus, specOut);
}

bool KeyMatcher::matchKey(int vkey, uint32_t modifiers, bool *isUnfocus, std::string *specOut) const
{
    const uint32_t mods = modifiers & kRelevantMods;
    for (const auto &k : unfocus_) {
        if (k.vkey == vkey && k.mods == mods) {
            if (isUnfocus) *isUnfocus = true;
            if (specOut) *specOut = k.spec;
            return true;
        }
    }
    for (const auto &k : forward_) {
        if (k.vkey == vkey && k.mods == mods) {
            if (isUnfocus) *isUnfocus = false;
            if (specOut) *specOut = k.spec;
            return true;
        }
    }
    return false;
}

} // namespace ecef
