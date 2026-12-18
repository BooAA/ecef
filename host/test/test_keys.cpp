// SPDX-License-Identifier: GPL-3.0-or-later
#include "keys.h"

#include <cstdio>
#include <cstdlib>

#define CHECK(cond) do { \
    if (!(cond)) { \
        std::fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #cond); \
        std::exit(1); \
    } \
} while (0)

int main()
{
    ecef::KeySpec ks;
    CHECK(ecef::parseEmacsKeySpec("C-g", ks));
    CHECK(ks.vkey == 'G');
    CHECK(ks.mods == EVENTFLAG_CONTROL_DOWN);

    CHECK(ecef::parseEmacsKeySpec("<escape>", ks));
    CHECK(ks.vkey == 0x1B);
    CHECK(ks.mods == 0);

    CHECK(ecef::parseEmacsKeySpec("M-x", ks));
    CHECK(ks.vkey == 'X');
    CHECK(ks.mods == EVENTFLAG_ALT_DOWN);

    CHECK(ecef::parseEmacsKeySpec("C-x", ks));
    CHECK(ks.vkey == 'X');
    CHECK(ks.mods == EVENTFLAG_CONTROL_DOWN);

    CHECK(!ecef::parseEmacsKeySpec("", ks));
    CHECK(ecef::parseEmacsKeySpec("<f1>", ks) && ks.vkey == 0x70);
    CHECK(ecef::parseEmacsKeySpec("C-F12", ks) && ks.vkey == 0x7B && ks.mods == EVENTFLAG_CONTROL_DOWN);
    CHECK(!ecef::parseEmacsKeySpec("f1a", ks));
    CHECK(!ecef::parseEmacsKeySpec("<F1!>", ks));
    CHECK(!ecef::parseEmacsKeySpec("f+1", ks));
    CHECK(!ecef::parseEmacsKeySpec("C-f2x", ks));
    CHECK(!ecef::parseEmacsKeySpec("f0", ks));
    CHECK(!ecef::parseEmacsKeySpec("f13", ks));

    ecef::KeyMatcher matcher;
    ecef::KeySpec u1, u2, f1, f2;
    CHECK(ecef::parseEmacsKeySpec("C-g", u1));
    CHECK(ecef::parseEmacsKeySpec("<escape>", u2));
    CHECK(ecef::parseEmacsKeySpec("M-x", f1));
    CHECK(ecef::parseEmacsKeySpec("C-x", f2));
    matcher.setKeys({u1, u2}, {f1, f2});

    CefKeyEvent ev{};
    ev.type = KEYEVENT_RAWKEYDOWN;
    ev.windows_key_code = 'G';
    ev.modifiers = EVENTFLAG_CONTROL_DOWN;
    bool isUnfocus = false;
    std::string spec;
    CHECK(matcher.match(ev, &isUnfocus, &spec));
    CHECK(isUnfocus);
    CHECK(spec == "C-g");

    ev.windows_key_code = 'X';
    ev.modifiers = EVENTFLAG_ALT_DOWN;
    CHECK(matcher.match(ev, &isUnfocus, &spec));
    CHECK(!isUnfocus);
    CHECK(spec == "M-x");

    ev.type = KEYEVENT_KEYUP;
    CHECK(!matcher.match(ev, &isUnfocus, &spec));

    CHECK(matcher.matchKey('X', EVENTFLAG_CONTROL_DOWN, &isUnfocus, &spec));
    CHECK(!isUnfocus);
    CHECK(spec == "C-x");
    CHECK(matcher.matchKey(0x1B, 0, &isUnfocus, &spec));
    CHECK(isUnfocus);
    CHECK(spec == "<escape>");
    CHECK(!matcher.matchKey('A', 0, &isUnfocus, &spec));

    std::printf("ecef-keys-test: PASS\n");
    return 0;
}
