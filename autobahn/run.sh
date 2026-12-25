#!/usr/bin/env bash
# Run the Autobahn WebSocket test suite against fastws, and fail unless every
# selected case passes strictly.
#
#   autobahn/run.sh client              fastws's client against Autobahn's server
#   autobahn/run.sh server              fastws's server against Autobahn's client
#   autobahn/run.sh client '6.*' '7.*'  only these cases
#
# Needs docker and jq. A full run is cut into parts that run side by side, JOBS
# at a time (4 by default: each takes a processor and some memory), each on a port of its own from PORT
# (9001) up. The reports are left in autobahn/_reports/<client|server>/, with
# the HTML of each part in a directory of its own.
set -euo pipefail

readonly IMAGE=crossbario/autobahn-testsuite@sha256:519915fb568b04c9383f70a1c405ae3ff44ab9e35835b085239c258b6fac3074
readonly PORT=${PORT:-9001}
readonly JOBS=${JOBS:-4}
# What "*" selects in this version of the suite.
readonly ALL_CASES=517

usage() {
  echo "usage: $0 client|server [case-pattern...]" >&2
  exit 2
}

[[ $# -ge 1 ]] || usage
readonly role=$1
shift
[[ $role == client || $role == server ]] || usage

# One part a line. The compression sections, 12 and 13, are most of the work,
# and the second half of their 18 cases most of that.
all_parts() {
  for section in 12.{1..5} 13.{1..7}; do
    echo "$section".{1..9}
    echo "$section".{10..12}
    echo "$section".{13,14}
    echo "$section".{15,16}
    echo "$section".{17,18}
  done
  echo '1.* 2.* 3.* 4.* 5.* 6.* 7.* 9.* 10.*'
}

if [[ $# -eq 0 ]]; then mapfile -t parts < <(all_parts); else parts=("$*"); fi

cd "$(dirname "$0")/.."
readonly reports=$PWD/autobahn/_reports/${REPORT:-$role}
mkdir -p "$reports"
find "$reports" -mindepth 1 -delete

readonly containers=fastws-autobahn-$$
remove_containers() {
  docker ps --quiet --filter "name=^$containers-" |
    xargs --no-run-if-empty docker rm --force >/dev/null
}
trap remove_containers EXIT

wait_for_port() {
  for _ in $(seq 100); do
    if (exec 3<>"/dev/tcp/127.0.0.1/$1") 2>/dev/null; then return; fi
    sleep 0.1
  done
  echo "nothing listens on port $1" >&2
  return 1
}

# [autobahn <part> <mode> <spec>] runs the suite until it has nothing left to do.
autobahn() {
  jq . <<<"$3" >"$reports/$1/spec.json"
  docker run --rm --name "$containers-$1" --network host --user "$(id -u):$(id -g)" \
    --volume "$reports/$1:/reports" "$IMAGE" \
    wstest --mode "$2" --webport 0 --spec /reports/spec.json >"$reports/$1/autobahn.log" 2>&1
}

# [run_part <part> <patterns>], in a subshell of its own.
run_part() (
  part=$1
  read -ra patterns <<<"$2"
  mkdir "$reports/$part"
  port=$((PORT + part))
  spec=$(jq -n --arg url "ws://127.0.0.1:$port" --arg role "$role" '
    { outdir: "/reports", cases: $ARGS.positional, "exclude-cases": [], "exclude-agent-cases": {} }
    + if $role == "client" then { url: $url } else { servers: [{ agent: "fastws", url: $url }] } end
    ' --args "${patterns[@]}")
  if [[ $role == client ]]; then
    # The suite's server never ends by itself. Whether docker manages to remove
    # it says nothing about the cases.
    trap 'docker rm --force "$containers-$part" >/dev/null || true' EXIT
    autobahn "$part" fuzzingserver "$spec" &
    wait_for_port "$port"
    "$peer" "ws://127.0.0.1:$port" >"$reports/$part/fastws.log" 2>&1
  else
    "$peer" -port "$port" >"$reports/$part/fastws.log" 2>&1 &
    # shellcheck disable=SC2064 # this very process
    trap "kill $!" EXIT
    wait_for_port "$port"
    autobahn "$part" fuzzingclient "$spec"
  fi
)

if [[ $role == client ]]; then program=wstest; else program=wsecho; fi
dune build "./bin/$program.exe"
# This directory may be the root of dune's workspace or somewhere below it.
# shellcheck disable=SC2016 # dune sets these for the inner shell
build_dir=$(dune exec --no-build -- sh -c 'echo "$INSIDE_DUNE${PWD#"$DUNE_SOURCEROOT"}"')
readonly peer=$build_dir/bin/$program.exe

pids=()
for part in "${!parts[@]}"; do
  while (($(jobs -rp | wc -l) >= JOBS)); do wait -n || true; done
  run_part "$part" "${parts[part]}" &
  pids+=($!)
done
failed=0
for part in "${!pids[@]}"; do
  if ! wait "${pids[part]}"; then
    echo "part $part did not finish, see $reports/$part/" >&2
    failed=1
  fi
done

# INFORMATIONAL marks the cases the suite defines no right answer for (7.1.6,
# 7.13.x). NON-STRICT is a protocol error caught later than it could be, and
# UNIMPLEMENTED a case skipped: neither is a pass here.
jq --slurp 'map(.fastws) | add // {}' "$reports"/*/index.json >"$reports/index.json"
jq -r '[.[].behavior] | group_by(.) | map("\(length) \(.[0])") | join(", ")' "$reports/index.json"
jq -r 'to_entries[]
  | select([.value.behavior, .value.behaviorClose] - ["OK", "INFORMATIONAL"] != [])
  | "\(.key): \(.value.behavior), close \(.value.behaviorClose)"' "$reports/index.json" |
  sort -V | tee "$reports/failures.txt"

ran=$(jq length "$reports/index.json")
if [[ $# -eq 0 && $ran -ne $ALL_CASES ]]; then
  echo "$ran cases ran, not $ALL_CASES" >&2
  failed=1
elif [[ $ran -eq 0 ]]; then
  echo "no case matches" >&2
  failed=1
fi
[[ $failed -eq 0 && ! -s $reports/failures.txt ]]
