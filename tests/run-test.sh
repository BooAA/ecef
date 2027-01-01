#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Run one ecef end-to-end test inside a GUI Emacs on a GPU X display (default :150).
#
#   tests/run-test.sh NAME            # runs tests/NAME.el
#
# Env knobs:
#   ECEF_TEST_TIMEOUT=120       hard timeout in seconds (Emacs is killed after that)
#   ECEF_TEST_DISPLAY=:150      X display (must be in allowed ranges; NEVER :0, :20, or $DISPLAY)
#   ECEF_TEST_EMACS=path        Emacs binary (default: pinned ~/.cache/ecef-test-emacs/notk, else build-notk next to the checkout)
#   ECEF_TEST_OUT_DIR=path      output directory (default: /tmp/ecef-test-<pid>)
#   ECEF_TEST_REPEAT=N          run the test N times in a row (default 1)
#   ECEF_TEST_PRELOAD=path      LD_PRELOAD for Emacs (e.g. libasan.so / libtsan.so)
#   ECEF_TEST_SAN=san           sanitizer mode (address,undefined | thread); scans logs
#   ECEF_TEST_ELPA=path         private ELPA cache for xelb/exwm (default: $XDG_CACHE_HOME/ecef-test-elpa)
#
# Outputs (all under $OUT):
#   NAME.result  PASS/FAIL/SKIP lines
#   NAME.stderr  Emacs stderr (incl. ecef-test-log)
#   NAME*.png    screenshots on timeout/request
#   NAME-backtrace-PID.txt  gdb backtrace on crash (when gdb & core available)
# Exit status: 0 if at least one PASS or SKIP and no FAIL, 1 otherwise.
set -u

NAME="${1:?usage: run-test.sh NAME}"

REPEAT="${ECEF_TEST_REPEAT:-1}"
if [ "$REPEAT" -gt 1 ] 2>/dev/null; then
  for _iter in $(seq 1 "$REPEAT"); do
    echo "[run-test] $NAME: iteration $_iter/$REPEAT" >&2
    ECEF_TEST_REPEAT=1 "$0" "$@" || { echo "[run-test] $NAME: FAILED on iteration $_iter/$REPEAT" >&2; exit 1; }
  done
  exit 0
fi

NAME="${NAME%.el}"
NAME="$(basename "$NAME")"
TEST_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJ="$(dirname "$TEST_DIR")"
ROOT_DIR="$(dirname "$PROJ")"
DEFAULT_EMACS="${ECEF_EWM_EMACS_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-emacs}/notk/bin/emacs"
# WHY: prefer the pinned test Emacs (make test-emacs-notk), like run-suite.py;
# falling straight back to PATH would run tests with the developer's own Emacs.
[ -x "$DEFAULT_EMACS" ] || DEFAULT_EMACS="$ROOT_DIR/build-notk/src/emacs"
[ -x "$DEFAULT_EMACS" ] || DEFAULT_EMACS="$(command -v emacs 2>/dev/null || echo "$DEFAULT_EMACS")"
EMACS="${ECEF_TEST_EMACS:-${EMACS:-$DEFAULT_EMACS}}"
DISP="${ECEF_TEST_DISPLAY:-:190}"
if [ -z "${ECEF_TIMEOUT_SET:-}${ECEF_TEST_TIMEOUT:-}" ] && [ "$NAME" = "soak" ]; then
  TIMEOUT=$(( ${ECEF_TEST_SOAK_MIN:-10} * 60 + 180 ))
elif [ -z "${ECEF_TEST_TIMEOUT:-}" ] && [ "$NAME" = "focus-fuzz" ]; then
  TIMEOUT=700
else
  TIMEOUT="${ECEF_TEST_TIMEOUT:-$([ -n "${ECEF_TEST_SAN:-}" ] && echo 300 || echo 120)}"
fi
OUT="${ECEF_TEST_OUT_DIR:-/tmp/ecef-test-$$}"
RESULT="$OUT/$NAME.result"
STDERR="$OUT/$NAME.stderr"
TAG="ecef-test-$NAME-$$-$(date +%s)"

# Validate display range (:61-:63, :120-:145, :150-:174, :183-:199) and never touch :0, :20, or $DISPLAY.
DISP_NUM="${DISP#:}"
DISP_NUM="${DISP_NUM%%.*}"
if ! [[ "$DISP_NUM" =~ ^[0-9]+$ ]] || [ "$DISP_NUM" -eq 0 ] || [ "$DISP_NUM" -eq 20 ] || \
   ! { [ "$DISP_NUM" -ge 61 -a "$DISP_NUM" -le 63 ] || \
       [ "$DISP_NUM" -ge 120 -a "$DISP_NUM" -le 145 ] || \
       [ "$DISP_NUM" -ge 150 -a "$DISP_NUM" -le 174 ] || \
       [ "$DISP_NUM" -ge 183 -a "$DISP_NUM" -le 199 ]; }; then
  echo "refusing display $DISP: must be in :61-:63, :120-:145, :150-:174, or :183-:199" >&2
  exit 2
fi
if [ -n "${DISPLAY:-}" ] && [ "$DISP" = "$DISPLAY" ]; then
  echo "refusing to run on your current display $DISP" >&2
  exit 2
fi
TEST_FILE=""
if [ -f "$TEST_DIR/$NAME.el" ]; then
  TEST_FILE="$TEST_DIR/$NAME.el"
elif [ -f "$PROJ/lisp/test/test-ecef-$NAME.el" ]; then
  TEST_FILE="$PROJ/lisp/test/test-ecef-$NAME.el"
else
  echo "no such test: $TEST_DIR/$NAME.el" >&2; exit 2
fi
[ -x "$EMACS" ] || { echo "emacs not found: $EMACS" >&2; exit 2; }

mkdir -p "$OUT"
: > "$RESULT"
: > "$STDERR"

# Resolve persistent private test ELPA dir before scrubbing/redirecting HOME.
_elpa_has_exwm() {
  local d
  [ -d "$1" ] || return 1
  for d in "$1"/exwm-*; do
    [ -d "$d" ] && return 0
  done
  return 1
}
if [ -z "${ECEF_TEST_ELPA:-}" ] || ! _elpa_has_exwm "$ECEF_TEST_ELPA"; then
  _elpa_def="${XDG_CACHE_HOME:-$HOME/.cache}/ecef-test-elpa"
  _elpa_home="$HOME/.cache/ecef-test-elpa"
  if _elpa_has_exwm "$_elpa_def"; then
    export ECEF_TEST_ELPA="$_elpa_def"
  elif _elpa_has_exwm "$_elpa_home"; then
    export ECEF_TEST_ELPA="$_elpa_home"
  elif [ -z "${ECEF_TEST_ELPA:-}" ]; then
    export ECEF_TEST_ELPA="$_elpa_def"
  fi
fi

# Scrub ambient desktop/session/toolkit/audio env vars via allowlist so tests
# never inherit GDK_BACKEND, XDG_SESSION_TYPE, PULSE_*, PIPEWIRE_*, etc.
_SCRUB_ARGS=(--preserve-xauth)
[ -n "${ECEF_TEST_KEEP_HOME:-}" ] && _SCRUB_ARGS+=(--keep-home)
if [ -n "${ECEF_TEST_KEEP_WAYLAND:-}" ]; then
  _SCRUB_ARGS+=(
    --allow WAYLAND_DISPLAY --allow XDG_SESSION_TYPE --allow XDG_CURRENT_DESKTOP
    --allow XDG_RUNTIME_DIR --allow DBUS_SESSION_BUS_ADDRESS --allow DBUS_SYSTEM_BUS_ADDRESS
    --allow PIPEWIRE_RUNTIME_DIR --allow PIPEWIRE_REMOTE
  )
fi
if [ -n "${ECEF_TEST_IME_HOME:-}" ]; then
  _SCRUB_ARGS+=(--allow DBUS_SESSION_BUS_ADDRESS --allow XMODIFIERS --allow GTK_IM_MODULE --allow QT_IM_MODULE)
fi
eval "$(python3 "$TEST_DIR/test_isolation.py" scrub-shell "${_SCRUB_ARGS[@]}")"

# Start (or reuse) a private PipeWire+WirePlumber+pipewire-pulse rig unless
# already inside a private Wayland session with its own PipeWire daemon.
_AUDIO_OWNED=0
_AUDIO_ROOT=""
if [ -z "${ECEF_TEST_KEEP_WAYLAND:-}" ]; then
  if _AUDIO_EXPORTS="$(python3 "$TEST_DIR/test_isolation.py" audio-start --reuse 2>/dev/null)"; then
    eval "$_AUDIO_EXPORTS"
    _AUDIO_OWNED="${ECEF_PRIVATE_AUDIO_OWNED:-0}"
    _AUDIO_ROOT="${ECEF_PRIVATE_AUDIO_ROOT:-}"
  fi
fi
_stop_private_audio() {
  if [ "$_AUDIO_OWNED" = "1" ] && [ -n "$_AUDIO_ROOT" ]; then
    python3 "$TEST_DIR/test_isolation.py" audio-stop "$_AUDIO_ROOT" >/dev/null 2>&1 || true
    _AUDIO_OWNED=0
  fi
}
trap _stop_private_audio EXIT
trap '_stop_private_audio; exit 130' INT
trap '_stop_private_audio; exit 143' TERM

export DISPLAY="$DISP"
export ECEF_TEST_NAME="$NAME"
export ECEF_TEST_RESULT="$RESULT"
export ECEF_TEST_OUT="$OUT"
export ECEF_TEST_PROJ="$PROJ"
export ECEF_TEST_TIMEOUT="$TIMEOUT"

# Isolate HOME and XDG paths so tests never touch ~/.pki/nssdb or user state.
if [ -z "${ECEF_TEST_KEEP_HOME:-}" ]; then
  export HOME="$OUT/home"
  mkdir -p "$HOME"
fi
export XDG_DATA_HOME="$OUT/xdg/data"
export XDG_CACHE_HOME="$OUT/xdg/cache"
export XDG_CONFIG_HOME="$OUT/xdg/config"
export XDG_STATE_HOME="$OUT/xdg/state"
mkdir -p "$XDG_DATA_HOME" "$XDG_CACHE_HOME" "$XDG_CONFIG_HOME" "$XDG_STATE_HOME"

# For permissions.el, expose fake media devices (NOT fake UI) so camera+mic
# permissionRequested prompts fire even on headless machines with no mic.
if [ "$NAME" = "permissions" ]; then
  export ECEF_CHROMIUM_FLAGS="${ECEF_CHROMIUM_FLAGS:+$ECEF_CHROMIUM_FLAGS }--use-fake-device-for-media-stream"
fi

# Start a private GPU X server if none is running on $DISP.
GPUX_PID=""
if ! xdpyinfo >/dev/null 2>&1; then
  echo "[run-test] no X server on $DISP, starting GPU X server" >&2
  env -u DISPLAY python3 "$TEST_DIR/gpu_x.py" serve "$DISP" >/dev/null 2>&1 &
  GPUX_PID=$!
  for _ in $(seq 600); do
    kill -0 "$GPUX_PID" 2>/dev/null || break
    python3 "$TEST_DIR/gpu_x.py" check "$DISP" && break
    sleep 0.1
  done
  if ! python3 "$TEST_DIR/gpu_x.py" check "$DISP"; then
    echo "FAIL harness-display failed to start GPU X on $DISP" >> "$RESULT"
    [ -n "$GPUX_PID" ] && { kill "$GPUX_PID" 2>/dev/null; wait "$GPUX_PID" 2>/dev/null; }
    exit 1
  fi
fi

# Optional Window Manager for real-WM testing: none | xfwm4 | mutter-like | exwm.
WM_MODE="${ECEF_TEST_WM:-none}"
WM_PID=""
if [ "$WM_MODE" = "xfwm4" ] || [ "$WM_MODE" = "mutter-like" ]; then
  if ! command -v xfwm4 >/dev/null 2>&1; then
    echo "FAIL harness-wm xfwm4 not installed (apt install xfwm4)" >> "$RESULT"
    [ -n "$GPUX_PID" ] && { kill "$GPUX_PID" 2>/dev/null; wait "$GPUX_PID" 2>/dev/null; }
    exit 1
  fi
  XFCONF_DIR="$XDG_CONFIG_HOME/xfce4/xfconf/xfce-perchannel-xml"
  mkdir -p "$XFCONF_DIR"
  if [ "$WM_MODE" = "mutter-like" ]; then
    # Replicate GNOME/Mutter click-to-focus + raise-on-click + focus-new policy.
    cat > "$XFCONF_DIR/xfwm4.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="click_to_focus" type="bool" value="true"/>
    <property name="raise_on_click" type="bool" value="true"/>
    <property name="raise_on_focus" type="bool" value="true"/>
    <property name="raise_with_any_button" type="bool" value="true"/>
    <property name="focus_new" type="bool" value="true"/>
    <property name="activate_action" type="string" value="bring"/>
    <property name="prevent_focus_stealing" type="bool" value="false"/>
    <property name="use_compositing" type="bool" value="false"/>
  </property>
</channel>
XML
  else
    # Standard xfwm4 click-to-focus policy.
    cat > "$XFCONF_DIR/xfwm4.xml" <<'XML'
<?xml version="1.0" encoding="UTF-8"?>
<channel name="xfwm4" version="1.0">
  <property name="general" type="empty">
    <property name="click_to_focus" type="bool" value="true"/>
    <property name="focus_new" type="bool" value="true"/>
    <property name="raise_on_click" type="bool" value="true"/>
    <property name="use_compositing" type="bool" value="false"/>
  </property>
</channel>
XML
  fi
  xfwm4 --compositor=off --replace --sm-client-disable >/dev/null 2>&1 &
  WM_PID=$!
  for _ in $(seq 50); do
    xprop -root _NET_SUPPORTING_WM_CHECK 2>/dev/null | grep -q 'window id #' && break
    sleep 0.1
  done
  echo "[run-test] WM $WM_MODE (xfwm4 pid $WM_PID) active on $DISP" >&2
elif [ "$WM_MODE" = "exwm" ]; then
  export ECEF_TEST_EXWM=1
  echo "[run-test] WM exwm enabled for $NAME on $DISP" >&2
fi

# Park pointer somewhere neutral.
xdotool mousemove 5 5 >/dev/null 2>&1 || true

ulimit -c unlimited 2>/dev/null || true
START=$(date +%s)
LOAD_FORM="(condition-case err
  (progn (load \"$TEST_DIR/ecef-test-lib.el\" nil t) (load \"$TEST_FILE\" nil t))
  (error (let ((msg (format \"FAIL harness-load %S\\n\" err)))
           (princ msg #'external-debugging-output)
           (write-region msg nil \"$RESULT\" t 'silent)
           (kill-emacs 3))))"

# Sanitizer reports go to files: every process (Emacs with the module,
# ecef-host, which may exit via _exit or SIGKILL, and render helpers) appends
# NAME.san.PID, scanned below.  A later log_path overrides any earlier one.
SAN_LOG="$OUT/$NAME.san"
rm -f "$SAN_LOG".*
if [ -n "${ECEF_TEST_SAN:-}" ]; then
  case ",$ECEF_TEST_SAN," in
    *,address,*)
      export ASAN_OPTIONS="${ASAN_OPTIONS:-detect_leaks=0:verify_asan_link_order=0:new_delete_type_mismatch=0:halt_on_error=1:exitcode=77}:log_path='$SAN_LOG'"
      ;;
  esac
  case ",$ECEF_TEST_SAN," in
    *,undefined,*)
      export UBSAN_OPTIONS="${UBSAN_OPTIONS:-print_stacktrace=1:halt_on_error=1}:log_path='$SAN_LOG'"
      ;;
  esac
  case ",$ECEF_TEST_SAN," in
    *,thread,*)
      # Qt Quick's threaded render loop destroys/recreates uninstrumented
      # Mesa Gallium GLX threads per window, hitting TSan's thread-registry
      # CHECK (sanitizer_thread_registry.cpp:186) on pthread_t reuse.
      export QSG_RENDER_LOOP="${QSG_RENDER_LOOP:-basic}"
      _tsan_opts="${TSAN_OPTIONS:-halt_on_error=1:exitcode=77:second_deadlock_stack=1}"
      if [ -f "$TEST_DIR/tsan.supp" ] && ! printf '%s' "$_tsan_opts" | grep -q 'suppressions='; then
        _tsan_opts="${_tsan_opts}:suppressions='$TEST_DIR/tsan.supp'"
      fi
      export TSAN_OPTIONS="${_tsan_opts}:log_path='$SAN_LOG'"
      ;;
  esac
  for v in ASAN_OPTIONS UBSAN_OPTIONS TSAN_OPTIONS; do
    if [ -n "${!v:-}" ] && ! printf '%s' "${!v}" | grep -q 'log_path='; then
      export "$v=${!v}:log_path='$SAN_LOG'"
    fi
  done
fi

env ${ECEF_TEST_PRELOAD:+LD_PRELOAD="$ECEF_TEST_PRELOAD"} ECEF_TEST_TAG="$TAG" setsid \
  python3 "$TEST_DIR/crash_hang.py" exec-ptraceable -- \
  "$EMACS" -Q -l "$TEST_DIR/test-init.el" -L "$PROJ/lisp" -L "$TEST_DIR" \
  --eval "$LOAD_FORM" >>"$STDERR" 2>&1 &
EPID=$!
echo "[run-test] $NAME: emacs pid $EPID tag $TAG timeout ${TIMEOUT}s disp $DISP" >&2

descendants() {
  local p
  for p in $(pgrep -P "$1" 2>/dev/null); do
    echo "$p"
    descendants "$p"
  done
}

tagged() {
  local f p
  for f in /proc/[0-9]*/environ; do
    p="${f#/proc/}"; p="${p%/environ}"
    [ "$p" = "$$" ] && continue
    [ -r "$f" ] || continue
    if { tr '\0' '\n' < "$f"; } 2>/dev/null | grep -qx "ECEF_TEST_TAG=$TAG"; then
      echo "$p"
    fi
  done 2>/dev/null
}

KIDS=""
TIMED_OUT=0
POLL_N=0
while kill -0 "$EPID" 2>/dev/null; do
  if [ $((POLL_N % 5)) -eq 0 ]; then
    KIDS="$KIDS $(descendants "$EPID")"
  fi
  if [ $((POLL_N % 15)) -eq 0 ]; then
    KIDS="$KIDS $(tagged)"
  fi
  POLL_N=$((POLL_N + 1))
  if [ $(( $(date +%s) - START )) -ge "$TIMEOUT" ]; then
    TIMED_OUT=1
    break
  fi
  sleep 0.1
done

if [ "$TIMED_OUT" = 1 ]; then
  echo "[run-test] TIMEOUT after ${TIMEOUT}s, capturing hang stacks before killing emacs $EPID" >&2
  echo "FAIL harness-timeout emacs still running after ${TIMEOUT}s" >> "$RESULT"
  import -window root "$OUT/$NAME-timeout.png" >/dev/null 2>&1 || true
  KIDS="$KIDS $(descendants "$EPID") $(tagged)"
  python3 "$TEST_DIR/crash_hang.py" dump-stacks --out "$OUT" --name "$NAME" --pids "$EPID" $KIDS || true
  kill -TERM "$EPID" 2>/dev/null
  sleep 1
  kill -KILL "$EPID" 2>/dev/null
fi
wait "$EPID" 2>/dev/null
ECODE=$?

# Clean up ecef-host, ecef-helper, ffmpeg, python helpers, etc. (own PIDs only).
sleep 0.1
LEFT="$( { echo $KIDS | tr ' ' '\n' | sort -u | while read -r p; do
            [ -n "$p" ] || continue
            grep -qE 'ecef-host|ecef-helper|dummy-host|ffmpeg|python3|emacs|xdotool|import' "/proc/$p/comm" 2>/dev/null && echo "$p"
          done; tagged; } | sort -u)"
if [ -n "$LEFT" ]; then
  echo "[run-test] killing leftovers:" $(for p in $LEFT; do echo "$p:$(cat /proc/$p/comm 2>/dev/null)"; done) >&2
  kill -TERM $LEFT 2>/dev/null || true
  for _ in $(seq 10); do
    STILL=""
    for p in $LEFT; do kill -0 "$p" 2>/dev/null && STILL="$STILL $p"; done
    [ -z "$STILL" ] && break
    sleep 0.1
  done
  kill -KILL $LEFT 2>/dev/null || true
fi
# Kill the session process group of EPID (never pkill -f).
kill -KILL -"$EPID" 2>/dev/null || true
if [ -n "$WM_PID" ]; then
  kill -TERM "$WM_PID" 2>/dev/null || true
  for _ in $(seq 20); do
    kill -0 "$WM_PID" 2>/dev/null || break
    sleep 0.05
  done
  kill -KILL "$WM_PID" 2>/dev/null || true
  wait "$WM_PID" 2>/dev/null || true
fi
[ -n "$GPUX_PID" ] && { kill -TERM "$GPUX_PID" 2>/dev/null; wait "$GPUX_PID" 2>/dev/null; }

# Capture gdb backtraces for any crashed test process (Emacs or helper)
# when gdb is available and a core dump or fatal signal occurred.
BT_FILES=""
EMACS_SIG=0
if [ "$TIMED_OUT" != 1 ] && [ "$ECODE" -gt 128 ]; then
  EMACS_SIG=$((ECODE - 128))
fi
if command -v gdb >/dev/null 2>&1; then
  ALL_PIDS="$(printf '%s\n' "$EPID" $KIDS | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u)"
  capture_gdb_bt() {
    local pid="$1" exe="$2" core="$3"
    local bt="$OUT/$NAME-backtrace-$pid.txt"
    [ -f "$core" ] || return 1
    if [ -n "$exe" ] && [ -x "$exe" ]; then
      gdb -nx -batch -ex 'bt' -ex 'thread apply all bt' "$exe" "$core" >"$bt" 2>&1 || true
    else
      gdb -nx -batch -ex 'bt' -ex 'thread apply all bt' -c "$core" >"$bt" 2>&1 || true
    fi
    if [ -s "$bt" ]; then
      BT_FILES="$BT_FILES $bt"
      case "${exe:-}" in
        *ecef-host|*ecef-helper|*emacs*|"" )
          echo "FAIL harness-crash pid=$pid exe=${exe:-unknown} backtrace=$bt" >> "$RESULT"
          ;;
        * )
          echo "[run-test] child crash pid=$pid exe=$exe (backtrace: $bt)" >&2
          ;;
      esac
      return 0
    fi
    return 1
  }

  # 1. Check systemd-coredump via coredumpctl (when core_pattern pipes to it).
  if command -v coredumpctl >/dev/null 2>&1; then
    if [ "$EMACS_SIG" -gt 0 ]; then
      for _ in $(seq 10); do
        coredumpctl info "$EPID" --no-pager >/dev/null 2>&1 && break
        sleep 0.2
      done
    fi
    CRASHED_PIDS="$(coredumpctl list --since="@$START" --no-legend --no-pager 2>/dev/null \
      | awk '{for(i=4;i<=NF;i++) if($i ~ /^SIG[A-Z0-9]+$/){print $(i-3); break}}' | sort -u)"
    for cp in $CRASHED_PIDS; do
      if printf '%s\n' "$ALL_PIDS" | grep -qx "$cp"; then
        TMP_CORE="$OUT/$NAME-core-$cp"
        if coredumpctl dump "$cp" -o "$TMP_CORE" >/dev/null 2>&1; then
          EXE="$(coredumpctl info "$cp" --no-pager 2>/dev/null | sed -n 's/^ *Executable: *//p' | head -n 1)"
          capture_gdb_bt "$cp" "$EXE" "$TMP_CORE" || true
        fi
        rm -f "$TMP_CORE"
      fi
    done
  fi

  # 2. Check local core files in $OUT or $PWD (traditional core_pattern).
  for dir in "$OUT" "$PWD"; do
    for core in "$dir"/core "$dir"/core.[0-9]*; do
      [ -f "$core" ] || continue
      [ "$core" -nt "$RESULT" ] || [ "$core" -nt "$STDERR" ] || continue
      cp="${core##*.}"
      case "$cp" in *[!0-9]*|"") cp="$EPID" ;; esac
      [ -f "$OUT/$NAME-backtrace-$cp.txt" ] && continue
      if [ "$cp" = "$EPID" ] || printf '%s\n' "$ALL_PIDS" | grep -qx "$cp"; then
        EXE=""
        [ "$cp" = "$EPID" ] && EXE="$EMACS"
        capture_gdb_bt "$cp" "$EXE" "$core" || true
      fi
    done
  done
fi

if [ "$EMACS_SIG" -gt 0 ] && ! grep -q '^FAIL harness-crash ' "$RESULT"; then
  echo "FAIL harness-crash emacs died with signal $EMACS_SIG (exit=$ECODE, see $STDERR)" >> "$RESULT"
fi
# Auto-fail on any silent subprocess crash (minidumps, coredumpctl incl.
# ecef-helper, or fatal-signal/GPU/renderer crash signatures in logs).
_CRASH_SCAN_ARGS=(--out "$OUT" --name "$NAME" --start "$START" --result "$RESULT" --stderr "$STDERR")
for _hlog in "$XDG_STATE_HOME"/ecef/host.log*; do
  [ -f "$_hlog" ] && _CRASH_SCAN_ARGS+=(--host-log "$_hlog")
done
if [ "$NAME" = "lifecycle" ] || [ "$NAME" = "js-world" ]; then
  # These two tests intentionally SIGKILL a renderer to verify recovery;
  # SIGSEGV/minidumps/FATAL/GPU crashes still fail.
  _CRASH_SCAN_ARGS+=(--allow-renderer-kill)
fi
python3 "$TEST_DIR/crash_hang.py" scan-crashes "${_CRASH_SCAN_ARGS[@]}" --pids "$EPID" $KIDS >/dev/null 2>&1 || true
if [ -n "${ECEF_TEST_SAN:-}" ]; then
  SAN_RE='ERROR: (Address|Leak|UndefinedBehavior)Sanitizer|WARNING: ThreadSanitizer|ThreadSanitizer: |runtime error:'
  for f in "$STDERR" "$SAN_LOG".* "$XDG_STATE_HOME"/ecef/host.log*; do
    [ -f "$f" ] || continue
    SAN_LINE="$(grep -m1 -E "$SAN_RE" "$f")" || continue
    echo "FAIL sanitizer $SAN_LINE (see $f)" >> "$RESULT"
  done
fi
if ! grep -qE '^(PASS|FAIL|SKIP)' "$RESULT"; then
  echo "FAIL harness-no-results emacs exit=$ECODE (see $STDERR)" >> "$RESULT"
fi

echo "==== $NAME: emacs exit $ECODE, $(( $(date +%s) - START ))s ===="
cat "$RESULT"
if grep -q '^FAIL' "$RESULT"; then
  for bt in $BT_FILES; do
    echo "---- gdb backtrace ($bt) ----"
    grep -v "^\[New LWP " "$bt" | head -n 40
  done
  exit 1
fi
exit 0
