#!/bin/sh
# Protocol-level tests against an ASan/UBSan build of spice-gtk and spice-server.
# Prerequisite: python3 Build/build-dependencies.py --server --sanitize
# (that replaces the release libraries in .build-native; rebuild without --sanitize before packaging).
set -eu
cd "$(dirname "$0")/.."
. Build/native-env.sh
mkdir -p Artifacts
SAN='-fsanitize=address,undefined -fno-omit-frame-pointer -fno-sanitize-recover=undefined -g'
# LeakSanitizer is not supported on macOS; every other report aborts the test.
export ASAN_OPTIONS='detect_leaks=0:abort_on_error=1:halt_on_error=1:strict_string_checks=1'
export UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=1'
meson test -C .build-native/build-spice-gtk --no-rebuild
clang $SAN Tests/Integration/spice-fixture.c $(pkg-config --cflags --libs spice-server gio-unix-2.0) -o .build-native/spice-fixture
clang $SAN -ISources/CSpiceBridge/include Sources/CSpiceBridge/bridge.c Tests/Integration/bridge-smoke.c $(pkg-config --cflags --libs spice-client-glib-2.0) -o .build-native/bridge-smoke
clang $SAN -ISources/CSpiceBridge/include Tests/Integration/bridge-pack.c $(pkg-config --cflags --libs spice-client-glib-2.0) -o .build-native/bridge-pack
.build-native/bridge-pack
python3 Tests/Integration/run-integration.py
echo 'PASS: sanitized bridge, fixture and protocol integration tests'
