#!/usr/bin/env bash
# Look for inputs that make fastws fail or hang, with AFL++, starting from
# corpus/. The targets run side by side, a processor each.
#
#   fuzz/run.sh                         every target, for a minute
#   MINUTES=30 fuzz/run.sh decoder      this one, for longer
#
# Needs afl-fuzz, and an opam switch of its own: the compiler must instrument
# the code, and afl-persistent makes it hundreds of times faster.
#
#   opam switch create fastws-fuzz \
#     --packages=ocaml-variants.5.5.0+options,ocaml-option-afl
#   opam install . --deps-only --with-test && opam install afl-persistent
#
# What AFL finds is left in fuzz/_out/<target>/default/{crashes,hangs}. To see how
# an input fails: dune exec fuzz/fuzz_<target>.exe <file>. Once it is fixed, the
# input goes to corpus/<target>/, that the tests replay.
set -euo pipefail

readonly MINUTES=${MINUTES:-1}
readonly ALL_TARGETS=(codec decoder deflate handshake)
# Longer inputs find little more, and take longer.
readonly MAX_LENGTH=4096

if [[ $# -gt 0 ]]; then targets=("$@"); else targets=("${ALL_TARGETS[@]}"); fi
readonly targets

cd "$(dirname "$0")/.."
readonly out=$PWD/fuzz/_out

if ! command -v afl-fuzz >/dev/null; then
  echo "afl-fuzz is not installed" >&2
  exit 1
fi

programs=("${targets[@]/#/./fuzz/fuzz_}")
dune build "${programs[@]/%/.exe}"
# This directory may be the root of dune's workspace or somewhere below it.
# shellcheck disable=SC2016 # dune sets these for the inner shell
build_dir=$(dune exec --no-build -- sh -c 'echo "$INSIDE_DUNE${PWD#"$DUNE_SOURCEROOT"}"')
readonly build_dir

program() { echo "$build_dir/fuzz/fuzz_$1.exe"; }

fuzz() {
  local target=$1
  mkdir -p "$out/$target"
  find "$out/$target" -mindepth 1 -delete
  # The compiler's instrumentation has a map of 64 KiB. For a program it knows
  # nothing of, AFL takes 8 MiB, and spends its time clearing them: the check of
  # the program, which decides that, is skipped, and what else it would find, the
  # persistent mode, is said here. The last two variables are about the machine:
  # how it handles core dumps, which are not used, and the speed of its
  # processors.
  AFL_NO_UI=1 AFL_NO_AFFINITY=1 \
    AFL_MAP_SIZE=65536 AFL_SKIP_BIN_CHECK=1 __AFL_PERSISTENT=1 \
    AFL_I_DONT_CARE_ABOUT_MISSING_CRASHES=1 AFL_SKIP_CPUFREQ=1 \
    afl-fuzz -V $((MINUTES * 60)) -G "$MAX_LENGTH" -t 1000 \
    -i "fuzz/corpus/$target" -o "$out/$target" -- "$(program "$target")" \
    >"$out/$target/afl.log" 2>&1
}

stat() { sed -n "s/^$2 *: *//p" "$out/$1/default/fuzzer_stats"; }

# An input can be slow because the machine is busy. It hangs if it is still slow
# by itself, and one that does is enough.
first_hang() {
  local input
  for input in "$out/$1"/default/hangs/id*; do
    if [[ -e $input ]] && ! timeout 10 "$(program "$1")" "$input" >/dev/null 2>&1; then
      echo "$input"
      return
    fi
  done
}

check() {
  local target=$1 stability found
  stability=$(stat "$target" stability)
  echo "$target: $(stat "$target" execs_done) inputs," \
    "$(stat "$target" corpus_count) kept, stability $stability"
  # When the same input seldom runs the same code, AFL is lost, and finding
  # nothing means nothing.
  if ((${stability%%.*} < 90)); then
    echo "$target: one input changes what the next ones do" >&2
    return 1
  fi
  found=$(find "$out/$target/default/crashes" -name 'id*' && first_hang "$target")
  if [[ -n $found ]]; then
    printf '%s: fails or hangs on\n%s\n' "$target" "$found" >&2
    return 1
  fi
}

for target in "${targets[@]}"; do
  if ! grep -q '##SIG_AFL_PERSISTENT##' "$(program "$target")"; then
    echo "afl-persistent is not installed in this switch" >&2
    exit 1
  fi
done

pids=()
for target in "${targets[@]}"; do
  fuzz "$target" &
  pids+=($!)
done
failed=0
for i in "${!targets[@]}"; do
  if ! wait "${pids[i]}"; then
    tail -n 20 "$out/${targets[i]}/afl.log" >&2
    failed=1
  elif ! check "${targets[i]}"; then
    failed=1
  fi
done
exit "$failed"
