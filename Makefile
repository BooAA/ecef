# ecef top-level Makefile (unified for both prebuilt tarballs and source builds)
#
#   make               in a prebuilt tarball matching scripts/patches/ & CEF pin:
#                      prints "already built" + Emacs load-path snippet and exits 0;
#                      otherwise checks build deps (never invokes sudo), ensures a
#                      matching self-built CEF under ../deps/cef/selfbuilt/ (running
#                      `make cef` if missing and CEF_ROOT is unset), and builds ecef
#   make WIDEVINE=1    also download Google's proprietary Widevine CDM (accepts Google's terms)
#   make help          show available targets
#   make check         verify runtime libraries (scripts/check-runtime.sh), SHA256SUMS, and host binary
#   make version       print ecef, CEF, Chromium, patch_set, and build_id versions
#   make clean-prebuilt remove build/ and BUILD-MANIFEST so `make` rebuilds from source
#   make fetch-widevine download Google's proprietary Widevine CDM (L3) for local use
#   make deps          install Debian/Ubuntu build dependencies for ecef and the test environment (explicit; uses sudo)
#   make test-emacs    build pinned test Emacs/WM variants (notk, pwayl, pgtk, ewm, exwm)
#   make test-emacs-<v> build one test variant (notk, pwayl, pgtk, ewm, exwm); test-emacs-check checks status
#   make cef           fetch CEF 8195 + Chromium 160, apply scripts/patches/, build release config (~3h)
#   make cef-args      dry run: checkout + gclient_hook + patches + gn gen only
#   make test          run CTest unit + Lisp ERT tests (checks test-emacs status)
#   make lint          byte-compile lisp/ and tests/ (error-on-warn) + checkdoc lisp/
#   make info          build doc/ecef.info and doc/ecef-dev.info (plus doc/dir)
#   make docs          render docs/diagrams/*.dot (SVG + PNG) and build Info manuals
#   make fuzz          build and run tests/proto-fuzz (FUZZ_TIME=600)
#   make wpt-smoke     run curated upstream WPT embedder smoke suite
#   make test-office   run rootless Podman office-server E2E suite (Etherpad, Collabora, OnlyOffice)
#   make gate          run tests/release-gate.py allowing missing test variants to skip (GATE_ARGS, ECEF_TEST_DISPLAYS)
#   make release-gate  run full release gate (refuses to start unless all test-emacs variants match pins)
#   make bench         run scripts/perf-run.sh + bench/bench.py (BENCH_ARGS)
#   make dist          package relocatable prebuilt bundle + .tar.gz + .sha256 (DIST_OUT),
#                      plus the binary-only native bundle ecef-native-$(DIST_VERSION)-linux-x86_64.tar.gz
#   make elpa          build the ELPA package tarball ecef-<version>.tar (ELPA_OUT)
#   make clean         remove build/ and compiled test outputs
#
# Knobs:
#   CEF_ROOT=...         path to CEF binary distribution (skips automatic `make cef`)
#   CEF_WORK=...         working directory for make cef / cef-args (default: ${XDG_CACHE_HOME:-~/.cache}/ecef/cef-build)
#   BUILD_DIR=build      CMake build directory
#   CMAKE_BUILD_TYPE=Release
#   ECEF_EWM_EMACS_DIR=  pinned test Emacs dir (default: ${XDG_CACHE_HOME:-~/.cache}/ecef-test-emacs)
#   ECEF_TEST_ELPA=      pinned EWM/EXWM dir   (default: ${XDG_CACHE_HOME:-~/.cache}/ecef-test-elpa)
#   JOBS=                parallel build jobs for make test-emacs (default: nproc)
#   SKIA_PREFIX=         self-built Skia prefix for test-emacs-pwayl (skips Debian .deb download)
#   GATE_ARGS=           extra flags for tests/release-gate.py (e.g. --profile smoke)
#   ECEF_TEST_DISPLAYS=  optional X display list for make gate / make bench
#   OFFICE_APPS=         optional app filter for make test-office (e.g. etherpad,collabora,onlyoffice)
#   BENCH_ARGS=          extra flags for bench/bench.py (e.g. --engines ecef --check)
#   DIST_OUT=            output dir for make dist (default: ../ecef-dist/ecef-$(DIST_VERSION)-linux-x86_64)
#   DIST_VERSION=        bundle version label for make dist (default: $(ECEF_VERSION))
#   DIST_CHANNEL=        bundle channel label for make dist (default: release)
#   DIST_ARGS=           extra flags for scripts/pack-upload.sh
#   ELPA_OUT=            output dir for make elpa (default: ../ecef-dist)
#   WIDEVINE=0           set WIDEVINE=1 to fetch Widevine CDM during `make` (accepts Google's terms)
#   WIDEVINE_ARGS=       extra flags forwarded to scripts/fetch-widevine.sh (e.g. --update, --remove)

BUILD_DIR ?= build
CMAKE_BUILD_TYPE ?= Release
REAL_CURDIR := $(shell pwd -P)
CACHE_HOME := $(or $(XDG_CACHE_HOME),$(HOME)/.cache)
ECEF_EWM_EMACS_DIR ?= $(CACHE_HOME)/ecef-test-emacs
ECEF_TEST_ELPA ?= $(CACHE_HOME)/ecef-test-elpa
export ECEF_EWM_EMACS_DIR ECEF_TEST_ELPA
TEST_ENV_SH := bash $(REAL_CURDIR)/tests/env/test-emacs.sh
TEST_EMACS_VARIANTS := notk pwayl pgtk ewm exwm
EMACS ?= $(or $(ECEF_TEST_EMACS),$(firstword $(wildcard $(ECEF_EWM_EMACS_DIR)/notk/bin/emacs $(REAL_CURDIR)/../build-notk/src/emacs) emacs))
LISP := $(wildcard lisp/*.el)
TEST_LISP := $(wildcard tests/*.el)
CLANG := $(shell command -v clang 2>/dev/null)
CLANG_GCC_FLAG := $(if $(CLANG),$(if $(findstring /,$(shell $(CLANG) -print-file-name=libstdc++.so 2>/dev/null)),,$(patsubst %/,--gcc-install-dir=%,$(dir $(lastword $(sort $(wildcard /usr/lib/gcc/*/*/libstdc++.so)))))),)
FUZZ_TIME ?= 600
CEF_WORK ?= $(CACHE_HOME)/ecef/cef-build
CEF_CMAKE_ARG := $(if $(CEF_ROOT),-DCEF_ROOT=$(CEF_ROOT),)
GATE_ARGS ?=
BENCH_ARGS ?=
ECEF_VERSION ?= v1.6.0
DIST_VERSION ?= $(ECEF_VERSION)
DIST_CHANNEL ?= release
DIST_OUT ?= $(REAL_CURDIR)/../ecef-dist/ecef-$(DIST_VERSION)-linux-x86_64
DIST_ARGS ?=
ELPA_OUT ?= $(REAL_CURDIR)/../ecef-dist
WIDEVINE ?= 0
WIDEVINE_ARGS ?=

.PHONY: all help check version clean-prebuilt fetch-widevine deps test-emacs test-emacs-check $(addprefix test-emacs-,$(TEST_EMACS_VARIANTS)) cef cef-selfbuilt cef-args test lint info docs fuzz fuzz-replay wpt-smoke ceftests dist-smoke test-office remote-check rc gate release-gate bench dist elpa va-probe clean

# Detect whether this tree is an up-to-date prebuilt bundle whose BUILD-MANIFEST
# matches scripts/patches/*.patch and scripts/build-cef.sh's pinned CEF_COMMIT.
ifeq ($(CEF_ROOT),)
PREBUILT_OK := $(shell \
  if [ -x "$(BUILD_DIR)/host/ecef-host" ] && \
     [ -f "$(BUILD_DIR)/host/libcef.so" ] && \
     [ -f "$(BUILD_DIR)/module/ecef-module.so" ] && \
     [ -f BUILD-MANIFEST ]; then \
    m_psha=$$(awk '/^patch_set_sha256_16:/ {print $$2; exit}' BUILD-MANIFEST); \
    p_files=$$(find scripts/patches -maxdepth 1 -type f -name '*.patch' 2>/dev/null | LC_ALL=C sort); \
    if [ -z "$$p_files" ]; then \
      t_psha="none"; \
    else \
      t_psha=$$(printf '%s\n' "$$p_files" | xargs sha256sum | awk '{print $$1}' | sha256sum | cut -c1-16); \
    fi; \
    m_cef=$$(awk '/^cef_commit:/ {print $$2; exit}' BUILD-MANIFEST); \
    t_cef=$$(sed -n 's/^CEF_COMMIT="\([^"]*\)"/\1/p' scripts/build-cef.sh 2>/dev/null | head -n 1); \
    if [ -n "$$m_psha" ] && [ "$$m_psha" = "$$t_psha" ] && \
       { [ -z "$$m_cef" ] || [ -z "$$t_cef" ] || [ "$$m_cef" = "$$t_cef" ]; }; then \
      echo 1; \
    fi; \
  fi)
endif

ifeq ($(PREBUILT_OK),1)
all:
	@printf '%s\n' \
	  'ecef is already built (prebuilt matches tree pin), nothing to do.' \
	  '' \
	  'Add ecef to your Emacs configuration (GNU Emacs master / 32.0.50 with --with-modules):' \
	  "  (add-to-list 'load-path \"$(REAL_CURDIR)/lisp\")" \
	  "  (require 'ecef)" \
	  '' \
	  'Run `make check` to verify runtime libraries, `make version` to inspect versions,' \
	  'or `make clean-prebuilt` followed by `make` to rebuild from source.'
ifeq ($(WIDEVINE),1)
	sh "$(REAL_CURDIR)/scripts/fetch-widevine.sh" --yes $(WIDEVINE_ARGS)
endif
else
all:
	bash scripts/build-cef.sh --check-deps
ifeq ($(CEF_ROOT),)
	bash scripts/build-cef.sh --ensure --work "$(CEF_WORK)" --args scripts/cef-args.gn --out "$(REAL_CURDIR)/../deps/cef/selfbuilt"
endif
	mkdir -p "$(REAL_CURDIR)/$(BUILD_DIR)"
	cd "$(REAL_CURDIR)" && cmake -S . -B "$(BUILD_DIR)" -G Ninja -DCMAKE_BUILD_TYPE=$(CMAKE_BUILD_TYPE) $(CEF_CMAKE_ARG) && cmake --build "$(BUILD_DIR)"
ifeq ($(WIDEVINE),1)
	sh "$(REAL_CURDIR)/scripts/fetch-widevine.sh" --yes $(WIDEVINE_ARGS)
endif
endif

help:
	@awk '/^#/{sub(/^# ?/,""); print; next} {exit}' Makefile

check:
	@sh scripts/check-runtime.sh
	@if [ -f SHA256SUMS ]; then \
	  echo ">> verifying SHA256SUMS..."; \
	  sha256sum -c --quiet SHA256SUMS && echo ">> SHA256SUMS: OK"; \
	fi
	@if [ -x "$(BUILD_DIR)/host/ecef-host" ]; then \
	  "$(BUILD_DIR)/host/ecef-host" --version; \
	fi

version:
	@if [ -x "$(BUILD_DIR)/host/ecef-host" ]; then \
	  "$(BUILD_DIR)/host/ecef-host" --version; \
	fi
	@if [ -f BUILD-MANIFEST ]; then \
	  awk '/^(bundle_name|bundle_channel|bundle_version|ecef_git_tag|ecef_git_commit|ecef_source_sha256|cef_version|chromium_version|patch_set_sha256_16|build_id):/ && !seen[$$1]++' BUILD-MANIFEST; \
	fi

clean-prebuilt:
	rm -rf "$(BUILD_DIR)" BUILD-MANIFEST

fetch-widevine:
	sh "$(REAL_CURDIR)/scripts/fetch-widevine.sh" $(if $(filter 1,$(WIDEVINE)),--yes,) $(WIDEVINE_ARGS)

deps:
	bash scripts/build-cef.sh --deps --work "$(CEF_WORK)"
	$(TEST_ENV_SH) deps

test-emacs:
	$(TEST_ENV_SH) build

$(addprefix test-emacs-,$(TEST_EMACS_VARIANTS)): test-emacs-%:
	$(TEST_ENV_SH) build $*

test-emacs-check:
	$(TEST_ENV_SH) check

cef:
	bash scripts/build-cef.sh --check-deps
	bash scripts/build-cef.sh --work "$(CEF_WORK)" --args scripts/cef-args.gn --out "$(REAL_CURDIR)/../deps/cef/selfbuilt"

cef-selfbuilt: cef

cef-args:
	bash scripts/build-cef.sh --work "$(CEF_WORK)" --args scripts/cef-args.gn --stop-after-gn

# Build ecef only if a matching CEF is already present (never auto-triggers a
# multi-hour CEF source build; only plain `make` / `make cef` may do that).
ensure-built:
ifeq ($(PREBUILT_OK),1)
	@true
else
	@cef_root="$(CEF_ROOT)"; \
	if [ -z "$$cef_root" ] && [ -f "$(BUILD_DIR)/CMakeCache.txt" ]; then \
	  cef_root="$$(awk -F= '/^CEF_ROOT(:[A-Z]+)?=/{print $$2; exit}' "$(BUILD_DIR)/CMakeCache.txt")"; \
	fi; \
	if [ -z "$$cef_root" ]; then \
	  p_files=$$(find scripts/patches -maxdepth 1 -type f -name '*.patch' 2>/dev/null | LC_ALL=C sort); \
	  t_psha=$$(if [ -z "$$p_files" ]; then echo none; else printf '%s\n' "$$p_files" | xargs sha256sum | awk '{print $$1}' | sha256sum | cut -c1-16; fi); \
	  found=0; \
	  for m in "$(REAL_CURDIR)/../deps/cef/selfbuilt"/*/BUILD-MANIFEST; do \
	    [ -f "$$m" ] || continue; \
	    m_psha=$$(awk '/^patch_set_sha256_16:/ {print $$2; exit}' "$$m"); \
	    if [ "$$m_psha" = "$$t_psha" ] && grep -q 'proprietary_codecs=true' "$$m" && grep -q 'ffmpeg_branding="Chrome"' "$$m"; then \
	      found=1; break; \
	    fi; \
	  done; \
	  if [ "$$found" -ne 1 ]; then \
	    echo "error: CEF missing/mismatched (want patch_set=$$t_psha): run 'make cef' or install the matching prebuilt" >&2; \
	    exit 1; \
	  fi; \
	fi
	mkdir -p "$(REAL_CURDIR)/$(BUILD_DIR)"
	cd "$(REAL_CURDIR)" && cmake -S . -B "$(BUILD_DIR)" -G Ninja -DCMAKE_BUILD_TYPE=$(CMAKE_BUILD_TYPE) $(CEF_CMAKE_ARG) && cmake --build "$(BUILD_DIR)"
endif

test: ensure-built
	@$(TEST_ENV_SH) check || true
	ctest --test-dir "$(BUILD_DIR)" --output-on-failure

lint: doc/version.texi
	$(EMACS) -Q --batch -L lisp --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $(LISP)
	$(EMACS) -Q --batch -L lisp -L tests --eval '(setq byte-compile-error-on-warn t)' -f batch-byte-compile $(TEST_LISP)
	rm -f tests/*.elc
	$(EMACS) -Q --batch --eval '(require (quote checkdoc))' --eval '(let ((bad 0)) (dolist (f command-line-args-left) (with-current-buffer (find-file-noselect f) (let ((checkdoc-diagnostic-buffer "*Warnings*")) (checkdoc-current-buffer t) (when (get-buffer "*Warnings*") (with-current-buffer "*Warnings*" (when (string-match-p "^[^[:space:]:]+:[0-9]+:" (buffer-string)) (princ (buffer-string)) (setq bad 1)) (let ((inhibit-read-only t)) (erase-buffer))))))) (kill-emacs bad))' $(LISP)
	$(EMACS) -Q --batch -L lisp -l tests/doc-sync-test.el -f ert-run-tests-batch-and-exit
	python3 tests/doc-dev-test.py
	bash scripts/check-public.sh $(or $(CHECK_PUBLIC_ARGS),--tree)

doc/version.texi: lisp/ecef.el
	@ver="$$(sed -n 's/^(defconst ecef-version "\([^"]*\)".*/\1/p' lisp/ecef.el | head -n 1)"; \
	[ -n "$$ver" ] || { echo "error: could not extract ecef-version from lisp/ecef.el" >&2; exit 1; }; \
	printf '@set VERSION %s\n@set UPDATED %s\n' "$$ver" "$$(date -u '+%B %Y')" > $@.tmp; \
	if [ -f $@ ] && cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

docs:
	@command -v dot >/dev/null 2>&1 || { echo "error: dot (graphviz) is required for 'make docs'" >&2; exit 1; }
	@for f in docs/diagrams/*.dot; do \
	  [ -f "$$f" ] || continue; \
	  b="$${f%.dot}"; \
	  dot -Tsvg "$$f" -o "$${b}.svg" && dot -Tpng -Gdpi=150 "$$f" -o "$${b}.png"; \
	done
	@$(MAKE) info

info: doc/version.texi
	@command -v makeinfo >/dev/null 2>&1 || { echo "error: makeinfo (texinfo) is required for 'make info'" >&2; exit 1; }
	makeinfo --no-split -I doc -I docs -o doc/ecef.info doc/ecef.texi
	@if command -v pandoc >/dev/null 2>&1; then \
	  python3 doc/build-dev-texi.py --output doc/ecef-dev.texi && \
	  makeinfo --no-split -I doc -I docs -o doc/ecef-dev.info doc/ecef-dev.texi; \
	else \
	  echo "Skipping doc/ecef-dev.info (pandoc not found; install pandoc to build developer Info manual)"; \
	fi
	@rm -f doc/dir
	@if command -v install-info >/dev/null 2>&1; then \
	  install-info doc/ecef.info doc/dir; \
	  if [ -f doc/ecef-dev.info ]; then install-info doc/ecef-dev.info doc/dir; fi; \
	fi

tests/proto-fuzz: tests/proto-fuzz.c protocol/ecef_proto.h
ifneq ($(CLANG),)
	$(CLANG) $(CLANG_GCC_FLAG) -std=gnu11 -Wall -Wextra -O1 -g -fsanitize=fuzzer,address,undefined -fno-omit-frame-pointer \
	  -DECEF_LIBFUZZER -Iprotocol -o $@ $<
else
	$(CC) -std=gnu11 -Wall -Wextra -O1 -g -fsanitize=address,undefined -fno-omit-frame-pointer \
	  -Iprotocol -o $@ $<
endif

fuzz: tests/proto-fuzz
	ASAN_OPTIONS="detect_leaks=1:quarantine_size_mb=64" UBSAN_OPTIONS="print_stacktrace=1:halt_on_error=1" \
	  ./tests/proto-fuzz -max_total_time=$(FUZZ_TIME) $(if $(CLANG),-rss_limit_mb=4096)

fuzz-replay:
	bash tests/run-fuzz.sh --replay --short-time 5

wpt-smoke: ensure-built
	python3 tests/wpt-smoke/run-wpt-smoke.py $(if $(ECEF_TEST_DISPLAY),--display "$(ECEF_TEST_DISPLAY)",)

ceftests:
	bash scripts/run-ceftests.sh $(if $(ECEF_TEST_DISPLAY),--display "$(ECEF_TEST_DISPLAY)",)

dist-smoke: ensure-built
	python3 tests/test_dist_smoke.py --make-dist $(if $(ECEF_TEST_DISPLAY),--display "$(ECEF_TEST_DISPLAY)",)

test-office:
	python3 tests/office-server/run-office-server.py $(if $(ECEF_TEST_DISPLAY),--display "$(ECEF_TEST_DISPLAY)",) $(if $(OFFICE_APPS),--apps "$(OFFICE_APPS)",)

remote-check:
	python3 scripts/remote-shard.py $(if $(ECEF_REMOTE_HOSTS),--hosts "$(ECEF_REMOTE_HOSTS)",) $(REMOTE_ARGS)

rc:
	bash scripts/rc.sh $(RC_ARGS)

gate: ensure-built
	@$(TEST_ENV_SH) check || true
	$(if $(ECEF_TEST_DISPLAYS),ECEF_TEST_DISPLAYS="$(ECEF_TEST_DISPLAYS)") python3 tests/release-gate.py --allow-missing-test-env $(GATE_ARGS)

release-gate: ensure-built
	$(TEST_ENV_SH) check --require
	$(if $(ECEF_TEST_DISPLAYS),ECEF_TEST_DISPLAYS="$(ECEF_TEST_DISPLAYS)") python3 tests/release-gate.py $(GATE_ARGS)

bench: ensure-built
	$(if $(ECEF_TEST_DISPLAYS),ECEF_TEST_DISPLAYS="$(ECEF_TEST_DISPLAYS)") sh scripts/perf-run.sh python3 bench/bench.py $(BENCH_ARGS)

dist:
	@command -v makeinfo >/dev/null 2>&1 || { echo "error: makeinfo (texinfo) is required for 'make dist'" >&2; exit 1; }
	@command -v pandoc >/dev/null 2>&1 || { echo "error: pandoc is required for 'make dist' to build doc/ecef-dev.info" >&2; exit 1; }
	@$(MAKE) info
	@set -e; cef_root="$(CEF_ROOT)"; \
	if [ -z "$$cef_root" ] && [ -f "$(BUILD_DIR)/CMakeCache.txt" ]; then \
	  cef_root="$$(awk -F= '/^CEF_ROOT(:[A-Z]+)?=/{print $$2; exit}' "$(BUILD_DIR)/CMakeCache.txt")"; \
	fi; \
	if [ -z "$$cef_root" ]; then \
	  cef_root="$$(ls -1d "$(REAL_CURDIR)/../deps/cef/selfbuilt"/*/cef_binary_*_linux64 2>/dev/null | sort | tail -n 1)"; \
	fi; \
	[ -n "$$cef_root" ] || { echo "error: CEF_ROOT not set and no self-built CEF found in ../deps/cef/selfbuilt/ (run 'make cef' first)" >&2; exit 1; }; \
	bash scripts/pack-upload.sh --cef-root "$$cef_root" --out "$(DIST_OUT)" --version "$(DIST_VERSION)" --channel "$(DIST_CHANNEL)" $(DIST_ARGS); \
	tar -C "$$(dirname "$(DIST_OUT)")" -czf "$(DIST_OUT).tar.gz" "$$(basename "$(DIST_OUT)")"; \
	(cd "$$(dirname "$(DIST_OUT)")" && sha256sum "$$(basename "$(DIST_OUT)").tar.gz" > "$$(basename "$(DIST_OUT)").tar.gz.sha256"); \
	echo "dist ready: $(DIST_OUT).tar.gz (+ .sha256)"; \
	bash scripts/pack-native.sh "$(DIST_OUT)" "$$(dirname "$(DIST_OUT)")/ecef-native-$(DIST_VERSION)-linux-x86_64.tar.gz"

# ELPA package tarball (Lisp, hints.js, ecef-player.html, Info manual; no native code).
# Package metadata comes from lisp/ecef.el's headers.
elpa: doc/version.texi
	@command -v makeinfo >/dev/null 2>&1 || { echo "error: makeinfo (texinfo) is required for 'make elpa'" >&2; exit 1; }
	@set -e; ver="$$(sed -n 's/^;; Version: *//p' lisp/ecef.el | head -n 1)"; \
	stage="$$(mktemp -d)"; trap 'rm -rf "$$stage"' EXIT; \
	pkg="$$stage/ecef-$$ver"; mkdir -p "$$pkg" "$(ELPA_OUT)"; \
	cp lisp/*.el lisp/hints.js lisp/ecef-player.html "$$pkg/"; \
	makeinfo --no-split -I doc -I docs -o "$$pkg/ecef.info" doc/ecef.texi; \
	install-info "$$pkg/ecef.info" "$$pkg/dir" >/dev/null; \
	$(EMACS) -Q --batch --eval "(progn (require 'package) (with-temp-buffer (insert-file-contents \"lisp/ecef.el\") (package-generate-description-file (package-buffer-info) \"$$pkg/ecef-pkg.el\")))"; \
	tar -C "$$stage" --sort=name --owner=0 --group=0 --numeric-owner --mode=go+rX,go-w -cf "$(ELPA_OUT)/ecef-$$ver.tar" "ecef-$$ver"; \
	echo "elpa package ready: $(ELPA_OUT)/ecef-$$ver.tar"

va-probe: $(BUILD_DIR)/tools/ecef-va-probe

$(BUILD_DIR)/tools/ecef-va-probe: tools/ecef-va-probe.c
	@mkdir -p "$(dir $@)"
	$(CC) -std=c11 -O2 -Wall -Wextra -march=x86-64 -msse3 $< -o $@ -lva -lva-drm

clean:
	rm -rf "$(BUILD_DIR)" tests/proto-fuzz lisp/*.elc lisp/test/*.elc tests/*.elc doc/ecef.info doc/ecef-dev.info doc/ecef-dev.texi doc/dir
