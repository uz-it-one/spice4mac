#!/bin/sh
# Build and run the libFuzzer harnesses in Tests/Fuzz against spice-common's decoders.
# Needs Homebrew llvm (Apple clang ships no libFuzzer runtime) and the sources and generated
# demarshallers from `python3 Build/build-dependencies.py`.
#   ./Build/fuzz.sh                 every target for FUZZ_SECONDS (default 60) each
#   ./Build/fuzz.sh quic lz         selected targets
#   FUZZ_BUILD_ONLY=1 ./Build/fuzz.sh
# Corpora live in .build-native/fuzz/corpus/<target>; crashes go to Artifacts/fuzz/<target>.
set -eu
cd "$(dirname "$0")/.."
. Build/native-env.sh
LLVM=${LLVM:-/opt/homebrew/opt/llvm/bin}
COMMON=.build-native/sources/spice-gtk/subprojects/spice-common
GENERATED=.build-native/build-spice-gtk/subprojects/spice-common
OUT=.build-native/fuzz
SECONDS_PER_TARGET=${FUZZ_SECONDS:-60}
test -x "$LLVM/clang" || { echo "Homebrew llvm not found at $LLVM (brew install llvm)" >&2; exit 2; }
test -f "$GENERATED/common/generated_client_demarshallers.c" || { echo "Run python3 Build/build-dependencies.py first" >&2; exit 2; }
mkdir -p "$OUT" Artifacts/fuzz
CFLAGS="-g -O1 -fsanitize=fuzzer,address,undefined -fno-sanitize-recover=undefined -isysroot $(xcrun --show-sdk-path)
 -I$COMMON -I$COMMON/common -I$GENERATED -I$GENERATED/common -ITests/Fuzz $(pkg-config --cflags spice-protocol glib-2.0 pixman-1)
 -DSPICE_COMPILATION -Wno-unused-parameter"
LIBS="$(pkg-config --libs glib-2.0)"

build() {
    target=$1; shift
    "$LLVM/clang" $CFLAGS ${EXTRA:-} "Tests/Fuzz/fuzz_$target.c" "$@" $LIBS -o "$OUT/fuzz_$target"
}
build quic "$COMMON/common/quic.c" Tests/Fuzz/fuzz-log.c
build lz "$COMMON/common/lz.c" Tests/Fuzz/fuzz-log.c
# Known upstream issue: the generated parsers write nested structs (e.g. SpiceImage) at
# 4-byte offsets that need 8-byte alignment. arm64 tolerates such accesses; the check is
# skipped so the fuzzer can reach bounds bugs behind it (ASan still checks every access).
EXTRA=-fno-sanitize=alignment build demarshal "$GENERATED/common/generated_client_demarshallers.c" "$COMMON/common/mem.c" Tests/Fuzz/fuzz-log.c
echo "Built fuzzers in $OUT"
[ "${FUZZ_BUILD_ONLY:-0}" = 1 ] && exit 0

targets=${*:-quic lz demarshal}
# Committed reproducers of fixed bugs (Tests/Fuzz/regressions/<target>-*) must stay fixed.
for target in $targets; do
    for input in Tests/Fuzz/regressions/"$target"-*; do
        [ -e "$input" ] || continue
        "$OUT/fuzz_$target" "$input" > /dev/null 2>&1 || { echo "Regression: $input fails fuzz_$target again" >&2; exit 1; }
    done
done
export ASAN_OPTIONS='detect_leaks=0:abort_on_error=1:symbolize=1'
export UBSAN_OPTIONS='print_stacktrace=1:halt_on_error=1'
status=0
for target in $targets; do
    corpus="$OUT/corpus/$target"; crashes="Artifacts/fuzz/$target"
    mkdir -p "$corpus" "$crashes"
    seeds=""
    [ "$target" = quic ] && seeds="$COMMON/tests/fuzzer-quic-testcases"
    echo "== fuzz_$target for ${SECONDS_PER_TARGET}s"
    if ! "$OUT/fuzz_$target" -max_total_time="$SECONDS_PER_TARGET" -rss_limit_mb=2048 -timeout=10 \
         -artifact_prefix="$crashes/" -print_final_stats=1 "$corpus" $seeds > "Artifacts/fuzz/$target.log" 2>&1; then
        tail -40 "Artifacts/fuzz/$target.log" >&2
        echo "fuzz_$target found a failure; reproducer in $crashes/" >&2
        status=1
    else
        grep -E '^stat::(number_of_executed_units|new_units_added|peak_rss_mb)' "Artifacts/fuzz/$target.log" || true
    fi
done
exit $status
