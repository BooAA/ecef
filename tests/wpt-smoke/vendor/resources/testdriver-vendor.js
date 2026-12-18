// SPDX-License-Identifier: GPL-3.0-or-later
// ecef WPT testdriver-vendor.js bridge.
// Implements WPT test_driver_internal hooks via POST /__wpt_action on the
// local WPT smoke server, which dispatches trusted input, permissions, and
// WebAuthn virtual authenticator commands over Chromium DevTools Protocol.
(function () {
  "use strict";

  if (typeof window.test_driver_internal === "undefined") {
    return;
  }

  function callAction(action, params) {
    return fetch("/__wpt_action", {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({
        action: action,
        params: params || {},
        origin: location.origin,
      }),
    })
      .then(function (resp) {
        return resp.json().then(function (data) {
          if (!resp.ok || data.error) {
            throw new Error(data.error || "wpt_action failed: " + action);
          }
          return data.result;
        });
      });
  }

  function elementCenter(el) {
    if (!el || typeof el.getBoundingClientRect !== "function") {
      return { x: 20, y: 20 };
    }
    try {
      el.scrollIntoView({ block: "center", inline: "center" });
    } catch (_e) {}
    var r = el.getBoundingClientRect();
    var x = Math.round(r.left + Math.max(1, r.width / 2));
    var y = Math.round(r.top + Math.max(1, r.height / 2));
    return { x: Math.max(1, x), y: Math.max(1, y) };
  }

  function waitRendererFlush(val) {
    // CDP Input.dispatchKeyEvent can ack from the browser process before the
    // renderer drains the queued Mojo input event; yield one frame so DOM
    // event listeners run before the test_driver promise resolves.
    return new Promise(function (resolve) {
      requestAnimationFrame(function () {
        resolve(val);
      });
    });
  }

  window.test_driver_internal.click = function (element) {
    var pt = elementCenter(element);
    return callAction("click", { x: pt.x, y: pt.y }).then(waitRendererFlush);
  };

  window.test_driver_internal.send_keys = function (element, keys) {
    return waitRendererFlush(null)
      .then(function () {
        var pt = elementCenter(element);
        if (element && typeof element.focus === "function") {
          try {
            element.focus();
          } catch (_e) {}
        }
        return callAction("send_keys", { x: pt.x, y: pt.y, keys: String(keys) });
      })
      .then(waitRendererFlush);
  };

  window.test_driver_internal.set_permission = function (permission_params) {
    return callAction("set_permission", permission_params);
  };

  window.test_driver_internal.action_sequence = function (actions) {
    // Convert any element origins in pointerMove actions to viewport coordinates.
    var serialized = (actions || []).map(function (source) {
      var copy = Object.assign({}, source);
      if (Array.isArray(source.actions)) {
        copy.actions = source.actions.map(function (a) {
          var ac = Object.assign({}, a);
          if (ac.origin && typeof ac.origin === "object" && typeof ac.origin.getBoundingClientRect === "function") {
            var pt = elementCenter(ac.origin);
            ac.origin = "viewport";
            ac.x = pt.x + (ac.x || 0);
            ac.y = pt.y + (ac.y || 0);
          }
          return ac;
        });
      }
      return copy;
    });
    return waitRendererFlush(null)
      .then(function () {
        return callAction("action_sequence", { actions: serialized });
      })
      .then(waitRendererFlush);
  };

  // WebAuthn virtual authenticator hooks (WPT webauthn/helpers.js).
  window.test_driver_internal.add_virtual_authenticator = function (config) {
    return callAction("add_virtual_authenticator", config);
  };
  window.test_driver_internal.remove_virtual_authenticator = function (authenticator_id) {
    return callAction("remove_virtual_authenticator", { authenticatorId: authenticator_id });
  };
  window.test_driver_internal.add_credential = function (authenticator_id, credential) {
    return callAction("add_credential", {
      authenticatorId: authenticator_id,
      credential: credential,
    });
  };
  window.test_driver_internal.get_credentials = function (authenticator_id) {
    return callAction("get_credentials", { authenticatorId: authenticator_id });
  };
  window.test_driver_internal.remove_credential = function (authenticator_id, credential_id) {
    return callAction("remove_credential", {
      authenticatorId: authenticator_id,
      credentialId: credential_id,
    });
  };
  window.test_driver_internal.remove_all_credentials = function (authenticator_id) {
    return callAction("remove_all_credentials", { authenticatorId: authenticator_id });
  };
  window.test_driver_internal.set_user_verified = function (authenticator_id, uv) {
    return callAction("set_user_verified", {
      authenticatorId: authenticator_id,
      isUserVerified: Boolean(uv),
    });
  };
})();
