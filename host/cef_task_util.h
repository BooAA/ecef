// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include "include/cef_task.h"

#include <cstdint>
#include <functional>
#include <utility>

namespace ecef {

class FnCefTask : public CefTask {
public:
    explicit FnCefTask(std::function<void()> fn) : fn_(std::move(fn)) {}

    void Execute() override {
        if (fn_) fn_();
    }

private:
    std::function<void()> fn_;
    IMPLEMENT_REFCOUNTING(FnCefTask);
};

inline void postUiTask(std::function<void()> fn)
{
    CefPostTask(TID_UI, new FnCefTask(std::move(fn)));
}

inline void postUiDelayedTask(int64_t delayMs, std::function<void()> fn)
{
    CefPostDelayedTask(TID_UI, new FnCefTask(std::move(fn)), delayMs);
}

} // namespace ecef
