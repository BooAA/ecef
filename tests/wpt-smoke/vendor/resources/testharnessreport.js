// SPDX-License-Identifier: GPL-3.0-or-later
// ecef WPT smoke test reporter bridge.
// Loaded automatically by WPT tests after /resources/testharness.js.
(function () {
  "use strict";

  var STATUS_MAP = {
    0: "PASS",
    1: "FAIL",
    2: "TIMEOUT",
    3: "NOTRUN",
    4: "PRECONDITION_FAILED",
  };
  var HARNESS_STATUS_MAP = {
    0: "OK",
    1: "ERROR",
    2: "TIMEOUT",
    3: "PRECONDITION_FAILED",
  };

  function postReport(payload) {
    window.__ecefWptResult = payload;
    try {
      var xhr = new XMLHttpRequest();
      xhr.open("POST", "/__wpt_report", true);
      xhr.setRequestHeader("Content-Type", "application/json");
      xhr.send(JSON.stringify(payload));
    } catch (_e) {
      // Fallback: runner also reads window.__ecefWptResult via CDP if needed.
    }
  }

  if (typeof add_completion_callback === "function") {
    add_completion_callback(function (tests, harnessStatus) {
      var subtests = [];
      for (var i = 0; i < tests.length; i++) {
        var t = tests[i];
        subtests.push({
          name: String(t.name || ""),
          status: STATUS_MAP[t.status] || String(t.status),
          message: t.message ? String(t.message).slice(0, 500) : null,
        });
      }
      var status = HARNESS_STATUS_MAP[harnessStatus.status] || String(harnessStatus.status);
      postReport({
        test: location.pathname.replace(/^\//, ""),
        status: status,
        message: harnessStatus.message ? String(harnessStatus.message).slice(0, 500) : null,
        subtests: subtests,
      });
    });
  }
})();
