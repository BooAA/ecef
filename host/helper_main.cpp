// SPDX-License-Identifier: GPL-3.0-or-later
#include "include/cef_app.h"
#include "include/cef_parser.h"
#include "include/cef_render_process_handler.h"
#include "include/cef_v8.h"

#include <cmath>
#include <cstdio>
#include <memory>
#include <string>
#include <unistd.h>
#include <unordered_map>
#include <utility>
#include <vector>

namespace {

struct UserScript {
    std::string source;
    int world = 0;
    std::string point;  // "document_start" or "document_ready"
    bool subframes = false;
};

struct PickerBinding {
    CefRefPtr<CefV8Context> context;
    CefRefPtr<CefV8Value> applyFn;
};

constexpr int kMaxJsonDepth = 64;

std::string jsonEscapeString(const std::string &s)
{
    std::string out;
    out.reserve(s.size() + 2);
    out.push_back('"');
    for (char ch : s) {
        const auto c = static_cast<unsigned char>(ch);
        switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        default:
            if (c < 0x20) {
                char buf[8];
                std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned int>(c));
                out += buf;
            } else {
                out.push_back(static_cast<char>(c));
            }
            break;
        }
    }
    out.push_back('"');
    return out;
}

bool isAncestor(const std::vector<CefRefPtr<CefV8Value>> &ancestors,
                const CefRefPtr<CefV8Value> &val)
{
    for (const auto &a : ancestors) {
        if (a && a->IsSame(val)) {
            return true;
        }
    }
    return false;
}

std::string v8ValueToJsonImpl(CefRefPtr<CefV8Value> val,
                              std::vector<CefRefPtr<CefV8Value>> &ancestors,
                              int depth)
{
    if (!val || val->IsUndefined() || val->IsNull() || val->IsFunction()) {
        return "null";
    }
    if (val->IsBool()) {
        return val->GetBoolValue() ? "true" : "false";
    }
    if (val->IsInt()) {
        return std::to_string(val->GetIntValue());
    }
    if (val->IsUInt()) {
        return std::to_string(val->GetUIntValue());
    }
    if (val->IsDouble()) {
        const double d = val->GetDoubleValue();
        if (!std::isfinite(d)) {
            return "null";
        }
        if (d == 0.0) {
            return "0";
        }
        char buf[64];
        std::snprintf(buf, sizeof(buf), "%.17g", d);
        return std::string(buf);
    }
    if (val->IsString()) {
        return jsonEscapeString(val->GetStringValue().ToString());
    }
    if (val->IsArray()) {
        if (depth >= kMaxJsonDepth || isAncestor(ancestors, val)) {
            return "null";
        }
        ancestors.push_back(val);
        std::string out = "[";
        const int len = val->GetArrayLength();
        for (int i = 0; i < len; ++i) {
            if (i > 0) out.push_back(',');
            out += v8ValueToJsonImpl(val->GetValue(i), ancestors, depth + 1);
        }
        out.push_back(']');
        ancestors.pop_back();
        return out;
    }
    if (val->IsObject()) {
        if (depth >= kMaxJsonDepth || isAncestor(ancestors, val)) {
            return "null";
        }
        ancestors.push_back(val);
        std::vector<CefString> keys;
        val->GetKeys(keys);
        std::string out = "{";
        bool first = true;
        for (const auto &k : keys) {
            CefRefPtr<CefV8Value> prop = val->GetValue(k);
            if (!prop || prop->IsUndefined() || prop->IsFunction()) {
                continue;
            }
            if (!first) out.push_back(',');
            first = false;
            out += jsonEscapeString(k.ToString());
            out.push_back(':');
            out += v8ValueToJsonImpl(prop, ancestors, depth + 1);
        }
        out.push_back('}');
        ancestors.pop_back();
        return out;
    }
    return "null";
}

std::string v8ValueToJson(CefRefPtr<CefV8Value> val)
{
    std::vector<CefRefPtr<CefV8Value>> ancestors;
    return v8ValueToJsonImpl(val, ancestors, 0);
}

CefRefPtr<CefV8Value> cefValueToV8(CefRefPtr<CefValue> val, int depth = 0)
{
    if (!val || depth >= kMaxJsonDepth) {
        return CefV8Value::CreateNull();
    }
    switch (val->GetType()) {
    case VTYPE_NULL:
    case VTYPE_INVALID:
        return CefV8Value::CreateNull();
    case VTYPE_BOOL:
        return CefV8Value::CreateBool(val->GetBool());
    case VTYPE_INT:
        return CefV8Value::CreateInt(val->GetInt());
    case VTYPE_DOUBLE:
        return CefV8Value::CreateDouble(val->GetDouble());
    case VTYPE_STRING:
        return CefV8Value::CreateString(val->GetString());
    case VTYPE_LIST: {
        CefRefPtr<CefListValue> list = val->GetList();
        const size_t n = list ? list->GetSize() : 0;
        CefRefPtr<CefV8Value> arr = CefV8Value::CreateArray(static_cast<int>(n));
        for (size_t i = 0; i < n; ++i) {
            arr->SetValue(static_cast<int>(i), cefValueToV8(list->GetValue(i), depth + 1));
        }
        return arr;
    }
    case VTYPE_DICTIONARY: {
        CefRefPtr<CefDictionaryValue> dict = val->GetDictionary();
        CefRefPtr<CefV8Value> obj = CefV8Value::CreateObject(nullptr, nullptr);
        if (dict) {
            CefDictionaryValue::KeyList keys;
            dict->GetKeys(keys);
            for (const auto &k : keys) {
                obj->SetValue(k, cefValueToV8(dict->GetValue(k), depth + 1),
                              V8_PROPERTY_ATTRIBUTE_NONE);
            }
        }
        return obj;
    }
    default:
        return CefV8Value::CreateNull();
    }
}

std::string readSelfPidNamespace()
{
    char buf[128];
    ssize_t n = readlink("/proc/self/ns/pid", buf, sizeof(buf) - 1);
    if (n <= 0) return {};
    buf[n] = '\0';
    return std::string(buf);
}

class ScriptMsgV8Handler : public CefV8Handler {
public:
    explicit ScriptMsgV8Handler(std::shared_ptr<std::string> token)
        : token_(std::move(token)) {}

    bool Execute(const CefString & /*name*/,
                 CefRefPtr<CefV8Value> /*object*/,
                 const CefV8ValueList &arguments,
                 CefRefPtr<CefV8Value> &retval,
                 CefString & /*exception*/) override
    {
        if (arguments.size() >= 1 && arguments[0] && arguments[0]->IsString()) {
            CefRefPtr<CefV8Context> ctx = CefV8Context::GetCurrentContext();
            CefRefPtr<CefFrame> frame = ctx ? ctx->GetFrame() : nullptr;
            if (frame && token_ && !token_->empty()) {
                CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("ecef_script_msg");
                auto args = msg->GetArgumentList();
                args->SetString(0, arguments[0]->GetStringValue());
                if (arguments.size() >= 2) {
                    args->SetString(1, v8ValueToJson(arguments[1]));
                } else {
                    args->SetString(1, "null");
                }
                args->SetString(2, *token_);
                frame->SendProcessMessage(PID_BROWSER, msg);
            } else {
                std::fprintf(stderr, "ecef-helper: dropped script msg '%s' (frame=%d token_len=%zu)\n",
                             arguments[0]->GetStringValue().ToString().c_str(),
                             frame ? 1 : 0,
                             token_ ? token_->size() : 0);
            }
            retval = CefV8Value::CreateBool(true);
            return true;
        }
        return false;
    }

private:
    std::shared_ptr<std::string> token_;
    IMPLEMENT_REFCOUNTING(ScriptMsgV8Handler);
};

class HelperApp : public CefApp, public CefRenderProcessHandler {
public:
    CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override { return this; }

    void OnBrowserCreated(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefDictionaryValue> extra_info) override
    {
        if (!browser || !extra_info) return;
        const int bid = browser->GetIdentifier();
        if (extra_info->HasKey("bridge_token") &&
            extra_info->GetType("bridge_token") == VTYPE_STRING) {
            *getOrCreateTokenSlot(bid) = extra_info->GetString("bridge_token").ToString();
        }
        if (extra_info->HasKey("user_scripts") &&
            extra_info->GetType("user_scripts") == VTYPE_LIST) {
            loadScriptsFromList(bid, extra_info->GetList("user_scripts"));
        }
    }

    void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override
    {
        if (browser) {
            const int bid = browser->GetIdentifier();
            scripts_.erase(bid);
            bridgeTokens_.erase(bid);
        }
    }

    void OnContextCreated(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefV8Context> context) override
    {
        if (!browser || !frame || !context) return;

        // Isolated worlds (e.g. ecef_internal via Page.createIsolatedWorld) share
        // the same DOM Document, so DOM listeners are installed once in the
        // main-world closure below without polluting page window globals.
        CefRefPtr<CefV8Context> mainCtx = frame->GetV8Context();
        if (mainCtx && !context->IsSame(mainCtx)) {
            if (context->Enter()) {
                CefRefPtr<CefV8Value> rv;
                CefRefPtr<CefV8Exception> ex;
                context->Eval("window.__ecefPickerInstalled=true;", frame->GetURL(), 1, rv, ex);
                context->Exit();
            }
            return;
        }

        if (frame->IsMain()) {
            CefRefPtr<CefProcessMessage> msg = CefProcessMessage::Create("ecef_renderer_pid");
            auto pargs = msg->GetArgumentList();
            pargs->SetInt(0, static_cast<int>(getpid()));
            pargs->SetString(1, readSelfPidNamespace());
            frame->SendProcessMessage(PID_BROWSER, msg);
        }

        if (context->Enter()) {
            std::shared_ptr<std::string> tokenSlot = getOrCreateTokenSlot(browser->GetIdentifier());
            CefRefPtr<CefV8Handler> handler = new ScriptMsgV8Handler(tokenSlot);
            CefRefPtr<CefV8Value> postFn = CefV8Value::CreateFunction("post", handler);

            // Install click-to-focus tracker and lazy <select>/<input type=date|time>
            // picker inside a private closure receiving postFn as an argument.
            // ZERO properties are attached to page world 0 window; picker state
            // (Map) is allocated lazily only when a picker is actually opened.
            static const char kDomBridgeFactoryJs[] = R"JS(
(function(post){
  function isEditable(el) {
    while (el && el.nodeType === 1) {
      var tag = el.tagName;
      if (tag === 'TEXTAREA') {
        return !el.readOnly && !el.disabled && el.getAttribute('aria-readonly') !== 'true';
      }
      if (tag === 'INPUT') {
        var t = (el.type || 'text').toLowerCase();
        if (t === 'button' || t === 'submit' || t === 'reset' || t === 'checkbox' ||
            t === 'radio' || t === 'file' || t === 'image' || t === 'range' || t === 'color')
          return false;
        return !el.readOnly && !el.disabled && el.getAttribute('aria-readonly') !== 'true';
      }
      if (el.isContentEditable) return true;
      el = el.parentElement;
    }
    return false;
  }

  window.addEventListener('pointerdown', function(e) {
    if (e.button === 0) post('__ecef_focus_click', {editable: isEditable(e.target)});
  }, true);

  var pending = null;
  var nextId = 1;

  function isDatetimeType(t) {
    return t === 'date' || t === 'time' || t === 'datetime-local' || t === 'month' || t === 'week';
  }

  function findSelect(t) {
    if (!t || !t.closest) return null;
    var el = t.closest('select');
    return (el && !el.disabled && !(el.size && el.size > 1)) ? el : null;
  }

  function findDatetime(t) {
    if (!t || !t.closest) return null;
    var el = t.closest('input');
    return (el && !el.disabled && !el.readOnly && isDatetimeType((el.type || '').toLowerCase())) ? el : null;
  }

  function openSelect(el) {
    if (!pending) pending = new Map();
    var id = nextId++;
    pending.set(id, {kind: 'select', el: el});
    var opts = [];
    for (var i = 0; i < el.options.length; i++) {
      var o = el.options[i];
      var grp = (o.parentElement && o.parentElement.tagName === 'OPTGROUP')
        ? (o.parentElement.label || '') : '';
      opts.push({
        index: i,
        label: o.label || o.text || '',
        value: o.value || '',
        disabled: !!o.disabled || (o.parentElement && !!o.parentElement.disabled),
        selected: !!o.selected,
        group: grp
      });
    }
    var rect = el.getBoundingClientRect();
    post('__ecef_picker', {
      pick_id: id,
      kind: 'select',
      multiple: !!el.multiple,
      selected: el.selectedIndex,
      options: opts,
      x: Math.round(rect.left),
      y: Math.round(rect.bottom)
    });
  }

  function openDatetime(el) {
    if (!pending) pending = new Map();
    var id = nextId++;
    pending.set(id, {kind: 'datetime', el: el});
    var rect = el.getBoundingClientRect();
    post('__ecef_picker', {
      pick_id: id,
      kind: 'datetime',
      input_type: el.type,
      value: el.value || '',
      min: el.min || '',
      max: el.max || '',
      step: el.step || '',
      x: Math.round(rect.left),
      y: Math.round(rect.bottom)
    });
  }

  document.addEventListener('mousedown', function(e) {
    if (e.button !== 0) return;
    var sel = findSelect(e.target);
    if (sel) {
      e.preventDefault();
      e.stopPropagation();
      sel.focus();
      openSelect(sel);
      return;
    }
    var dt = findDatetime(e.target);
    if (dt) {
      e.preventDefault();
      e.stopPropagation();
      dt.focus();
      openDatetime(dt);
    }
  }, true);

  document.addEventListener('mousedown', function(e) {
    if (e.isTrusted && !e.defaultPrevented && (e.button === 3 || e.button === 4)) {
      post('__ecef_mouse_nav', {action: e.button === 3 ? 'back' : 'forward'});
    }
  }, false);

  document.addEventListener('click', function(e) {
    if (e.button !== 0) return;
    if (findSelect(e.target) || findDatetime(e.target)) {
      e.preventDefault();
      e.stopPropagation();
    }
  }, true);

  document.addEventListener('keydown', function(e) {
    if (e.key !== ' ' && e.key !== 'Enter' && e.key !== 'ArrowDown') return;
    var sel = findSelect(e.target);
    if (sel) {
      e.preventDefault();
      e.stopPropagation();
      openSelect(sel);
    }
  }, true);

  return function applyPicker(pickId, accepted, val) {
    if (!pending) return;
    var entry = pending.get(pickId);
    pending.delete(pickId);
    if (!entry || !accepted || !entry.el) return;
    var el = entry.el;
    if (entry.kind === 'select') {
      var idx = -1;
      if (typeof val === 'number') idx = val;
      else if (val && typeof val === 'object' && typeof val.index === 'number') idx = val.index;
      else if (typeof val === 'string') {
        for (var i = 0; i < el.options.length; i++) {
          if (el.options[i].value === val) { idx = i; break; }
        }
      }
      if (idx >= 0 && idx < el.options.length) {
        if (el.multiple) {
          el.options[idx].selected = !el.options[idx].selected;
        } else {
          el.selectedIndex = idx;
        }
        el.dispatchEvent(new Event('input', {bubbles: true}));
        el.dispatchEvent(new Event('change', {bubbles: true}));
      }
    } else if (entry.kind === 'datetime') {
      var s = (typeof val === 'string') ? val : (val && val.value ? String(val.value) : '');
      el.value = s;
      el.dispatchEvent(new Event('input', {bubbles: true}));
      el.dispatchEvent(new Event('change', {bubbles: true}));
    }
  };
})
)JS";
            const std::string fid = frame->GetIdentifier().ToString();
            pickerBindings_.erase(fid);
            CefRefPtr<CefV8Value> factoryFn;
            CefRefPtr<CefV8Exception> ex;
            const bool evalOk = context->Eval(kDomBridgeFactoryJs, frame->GetURL(), 1, factoryFn, ex);
            if (evalOk && factoryFn && factoryFn->IsFunction()) {
                CefV8ValueList fnArgs;
                fnArgs.push_back(postFn);
                CefRefPtr<CefV8Value> applyFn = factoryFn->ExecuteFunction(context->GetGlobal(), fnArgs);
                if (applyFn && applyFn->IsFunction()) {
                    pickerBindings_[fid] = PickerBinding{context, applyFn};
                } else if (factoryFn->HasException()) {
                    CefRefPtr<CefV8Exception> fnEx = factoryFn->GetException();
                    std::fprintf(stderr, "ecef-helper: dom bridge factory exception at %s: %s\n",
                                 frame->GetURL().ToString().c_str(),
                                 fnEx ? fnEx->GetMessage().ToString().c_str() : "unknown");
                    factoryFn->ClearException();
                } else if (std::getenv("ECEF_DEBUG_HELPER")) {
                    // WHY: CSP sandbox iframes without allow-scripts block V8 execution in world 0,
                    // causing ExecuteFunction to return nullptr on every sandboxed ad/embed iframe.
                    std::fprintf(stderr, "ecef-helper: dom bridge factory returned non-function (applyFn=%d) at %s\n",
                                 applyFn ? 1 : 0, frame->GetURL().ToString().c_str());
                }
            } else if (std::getenv("ECEF_DEBUG_HELPER")) {
                std::fprintf(stderr, "ecef-helper: dom bridge eval failed ok=%d isFn=%d ex=%s\n",
                             evalOk ? 1 : 0,
                             (factoryFn && factoryFn->IsFunction()) ? 1 : 0,
                             ex ? ex->GetMessage().ToString().c_str() : "none");
            }

            auto it = scripts_.find(browser->GetIdentifier());
            if (it != scripts_.end()) {
                for (const auto &sc : it->second) {
                    if (sc.world != 0) continue;
                    if (!sc.subframes && !frame->IsMain()) continue;
                    CefRefPtr<CefV8Value> rv;
                    CefRefPtr<CefV8Exception> sex;
                    if (sc.point == "document_start") {
                        context->Eval(sc.source, frame->GetURL(), 1, rv, sex);
                    } else {
                        // document_ready: run on DOMContentLoaded (or immediately if already ready).
                        std::string wrapped =
                            "(function(){ var __fn = function(){\n" + sc.source +
                            "\n}; if (document.readyState === 'loading') "
                            "document.addEventListener('DOMContentLoaded', __fn, {once:true}); "
                            "else __fn(); })();";
                        context->Eval(wrapped, frame->GetURL(), 1, rv, sex);
                    }
                }
            }
            context->Exit();
        }
    }

    void OnContextReleased(CefRefPtr<CefBrowser> /*browser*/,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefV8Context> context) override
    {
        if (!frame || !context) return;
        const std::string fid = frame->GetIdentifier().ToString();
        auto it = pickerBindings_.find(fid);
        if (it != pickerBindings_.end() &&
            (!it->second.context || it->second.context->IsSame(context))) {
            pickerBindings_.erase(it);
        }
    }

    bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                  CefRefPtr<CefFrame> frame,
                                  CefProcessId /*source_process*/,
                                  CefRefPtr<CefProcessMessage> message) override
    {
        const std::string name = message->GetName().ToString();
        if (name == "ecef_set_bridge_token") {
            if (browser && message->GetArgumentList()->GetSize() >= 1) {
                *getOrCreateTokenSlot(browser->GetIdentifier()) =
                    message->GetArgumentList()->GetString(0).ToString();
            }
            return true;
        }
        if (name == "ecef_ping") {
            CefRefPtr<CefProcessMessage> pong = CefProcessMessage::Create("ecef_pong");
            pong->GetArgumentList()->SetInt(0, message->GetArgumentList()->GetInt(0));
            if (frame) frame->SendProcessMessage(PID_BROWSER, pong);
            return true;
        }
        if (name == "ecef_set_user_scripts") {
            if (browser && message->GetArgumentList()->GetSize() >= 1 &&
                message->GetArgumentList()->GetType(0) == VTYPE_LIST) {
                int bid = browser->GetIdentifier();
                loadScriptsFromList(bid, message->GetArgumentList()->GetList(0));
                if (frame && frame->IsMain()) {
                    std::string url = frame->GetURL().ToString();
                    if (!url.empty() && url != "about:blank") {
                        CefRefPtr<CefV8Context> ctx = frame->GetV8Context();
                        auto it = scripts_.find(bid);
                        if (ctx && it != scripts_.end() && ctx->Enter()) {
                            for (const auto &sc : it->second) {
                                if (sc.world != 0 || sc.source.empty()) continue;
                                CefRefPtr<CefV8Value> rv;
                                CefRefPtr<CefV8Exception> ex;
                                ctx->Eval(sc.source, url, 1, rv, ex);
                            }
                            ctx->Exit();
                        }
                    }
                }
            }
            return true;
        }
        if (name == "ecef_picker_apply") {
            if (!frame) return true;
            CefRefPtr<CefListValue> args = message->GetArgumentList();
            if (args->GetSize() < 2) return true;
            const int pickId = args->GetInt(0);
            const bool accepted = args->GetBool(1);
            CefRefPtr<CefValue> val;
            if (args->GetSize() >= 3) {
                if (args->GetType(2) == VTYPE_STRING) {
                    val = CefParseJSON(args->GetString(2), JSON_PARSER_RFC);
                } else {
                    val = args->GetValue(2);
                }
            }
            const std::string fid = frame->GetIdentifier().ToString();
            auto it = pickerBindings_.find(fid);
            if (it != pickerBindings_.end() && it->second.context && it->second.applyFn) {
                CefRefPtr<CefV8Context> ctx = it->second.context;
                CefRefPtr<CefV8Value> fn = it->second.applyFn;
                if (ctx->Enter()) {
                    CefV8ValueList fnArgs;
                    fnArgs.push_back(CefV8Value::CreateInt(pickId));
                    fnArgs.push_back(CefV8Value::CreateBool(accepted));
                    fnArgs.push_back(cefValueToV8(val));
                    fn->ExecuteFunction(nullptr, fnArgs);
                    ctx->Exit();
                }
            }
            return true;
        }
        if (name == "ecef_exec_js") {
            CefRefPtr<CefListValue> args = message->GetArgumentList();
            const int serial = args->GetInt(0);
            const CefString code = args->GetString(1);
            const bool jsEnabled = (args->GetSize() < 4 || args->GetType(3) != VTYPE_BOOL)
                ? true
                : args->GetBool(3);

            CefRefPtr<CefProcessMessage> reply = CefProcessMessage::Create("ecef_js_result");
            CefRefPtr<CefListValue> rargs = reply->GetArgumentList();
            rargs->SetInt(0, serial);

            if (!jsEnabled) {
                rargs->SetBool(1, false);
                rargs->SetString(2, "script execution disabled");
                if (frame) frame->SendProcessMessage(PID_BROWSER, reply);
                return true;
            }

            CefRefPtr<CefV8Context> ctx = frame ? frame->GetV8Context() : nullptr;
            if (!ctx || !ctx->Enter()) {
                rargs->SetBool(1, false);
                rargs->SetString(2, "no V8 context");
                if (frame) frame->SendProcessMessage(PID_BROWSER, reply);
                return true;
            }

            // Skip the redundant Eval/ExecuteFunction script-ability probe when
            // OnContextCreated already verified ExecuteFunction on this exact V8Context.
            const std::string fid = frame->GetIdentifier().ToString();
            auto pit = pickerBindings_.find(fid);
            const bool contextVerified =
                (pit != pickerBindings_.end() && pit->second.context &&
                 pit->second.context->IsSame(ctx));
            if (!contextVerified) {
                CefRefPtr<CefV8Value> probe;
                CefRefPtr<CefV8Exception> probeEx;
                bool canRunScripts = false;
                if (ctx->Eval("(function(){return 1;})", frame->GetURL(), 1, probe, probeEx) &&
                    probe && probe->IsFunction()) {
                    CefV8ValueList noArgs;
                    CefRefPtr<CefV8Value> probeRet = probe->ExecuteFunction(nullptr, noArgs);
                    canRunScripts = (probeRet && probeRet->IsInt() && probeRet->GetIntValue() == 1);
                }
                if (!canRunScripts) {
                    rargs->SetBool(1, false);
                    rargs->SetString(2, "script execution disabled");
                    ctx->Exit();
                    frame->SendProcessMessage(PID_BROWSER, reply);
                    return true;
                }
            }

            CefRefPtr<CefV8Value> retval;
            CefRefPtr<CefV8Exception> exception;
            bool ok = ctx->Eval(code, frame->GetURL(), 1, retval, exception);
            if (ok) {
                rargs->SetBool(1, true);
                rargs->SetString(2, v8ValueToJson(retval));
            } else {
                rargs->SetBool(1, false);
                std::string err = exception ? exception->GetMessage().ToString() : "JS evaluation failed";
                rargs->SetString(2, err);
            }
            ctx->Exit();
            frame->SendProcessMessage(PID_BROWSER, reply);
            return true;
        }
        return false;
    }

private:
    void loadScriptsFromList(int browserId, CefRefPtr<CefListValue> list)
    {
        std::vector<UserScript> out;
        if (list) {
            out.reserve(list->GetSize());
            for (size_t i = 0; i < list->GetSize(); ++i) {
                if (list->GetType(i) != VTYPE_DICTIONARY) continue;
                auto d = list->GetDictionary(i);
                UserScript sc;
                sc.source = d->GetString("source").ToString();
                sc.world = d->HasKey("world") ? d->GetInt("world") : 0;
                sc.point = d->HasKey("point") ? d->GetString("point").ToString() : "document_ready";
                sc.subframes = d->HasKey("subframes") && d->GetBool("subframes");
                out.push_back(std::move(sc));
            }
        }
        scripts_[browserId] = std::move(out);
    }

    std::shared_ptr<std::string> getOrCreateTokenSlot(int browserId)
    {
        auto &slot = bridgeTokens_[browserId];
        if (!slot) slot = std::make_shared<std::string>();
        return slot;
    }

    std::unordered_map<int, std::vector<UserScript>> scripts_;
    std::unordered_map<int, std::shared_ptr<std::string>> bridgeTokens_;
    std::unordered_map<std::string, PickerBinding> pickerBindings_;
    IMPLEMENT_REFCOUNTING(HelperApp);
};

} // namespace

int main(int argc, char **argv)
{
    CefMainArgs mainArgs(argc, argv);
    CefRefPtr<HelperApp> app = new HelperApp();
    return CefExecuteProcess(mainArgs, app, nullptr);
}
