#!/bin/bash
# Run every executable in an app with --report-startup-hardening and fail
# unless the kernel runs it under Apple's platform restrictions: its startup
# record (ProcessStartupHardening.report) must say
# "platform_restrictions":true. The entitlements only ask for them; this checks
# the kernel applied them. Needs macOS 26.4 or later (earlier kernels do not
# read the string-form keys) and proves only the host it runs on. The flag makes
# each executable print its record and exit before it does anything else.
#
# With --signed (the release and signing-validation lanes, on the final signed
# bytes), each executable is started as a launchd job (`launchctl submit`), as
# the provider's own service is, instead of as a child of this shell, and its
# record must also show the release serving gate's facts (ProcessServingGate):
# no inherited exception handler that could be sent its task port or rewrite
# its registers ("inherited_exposing_task":0,"inherited_exposing_thread":0,
# present: absent means unread) and no integrity problem
# ("process_integrity_problems":[]). Without --signed, for a local unsigned
# build, only the platform restrictions are checked, from a direct run.
#
# The executables are not a fixed list: they are every file the static check
# (provider-signing-validation.py bundle-entitlements) holds to the executable
# rules, listed by the same function (bundle-executables), so one added later is
# read back too. An app with none fails. CHECKED is the list bundle-entitlements
# --record wrote of the executables it checked; unless the app holds exactly the
# names there (none added, none gone), none is started. It is required with
# --signed; a local unsigned build has no static check to compare.
#
# An executable whose signature carries a launch constraint (the release
# cluster worker, which only the provider may start: provider-signing-validation.py
# launch-constrained) is refused by a kernel that enforces launch constraints
# whenever this script starts it. So first an ad hoc control carrying the same
# parent constraint is run from this shell. Where the kernel refuses the control
# (exit 137), the constrained executable must be refused the same way (exit 137,
# no output) and is not read back here; where the control runs, this host does
# not enforce launch constraints and the executable is read back like the others.
# Any other control result fails. The script prints which it did.
#
# --check-record checks one record given on the command line, as the loop does
# (the tests use it with fixed records).
#
# usage: check-platform-restrictions.sh --signed APP CHECKED
#        check-platform-restrictions.sh APP [CHECKED]
#        check-platform-restrictions.sh --check-record [--signed] NAME RECORD
set -euo pipefail

usage() {
  echo 'usage: check-platform-restrictions.sh --signed APP CHECKED' >&2
  echo '       check-platform-restrictions.sh APP [CHECKED]' >&2
  echo '       check-platform-restrictions.sh --check-record [--signed] NAME RECORD' >&2
  exit 2
}

# Prints why RECORD fails, or nothing when it passes. Keys are sorted in the
# record, so each pair of adjacent keys below is one match.
record_problem() {
  local signed="$1" record="$2"
  if [[ "$record" != '{'*'}' || "$record" == *$'\n'* ]]; then
    echo 'did not print one startup record'
  elif [[ "$record" != *'"platform_restrictions":true'* ]]; then
    echo "does not run under Apple's platform restrictions"
  elif [[ "$signed" == 1 && "$record" != *'"inherited_exposing_task":0,"inherited_exposing_thread":0,"inherited_task":'* ]]; then
    echo 'was started with an exception handler that could be sent its task port or rewrite its registers, or did not read its handlers'
  elif [[ "$signed" == 1 && "$record" != *'"process_integrity_problems":[]'* ]]; then
    echo 'reports process integrity problems, or none were read'
  fi
}

check_record() {
  local name="$1" signed="$2" record="$3" problem
  problem="$(record_problem "$signed" "$record")"
  if [[ -n "$problem" ]]; then
    echo "::error::$name $problem: $record" >&2
    return 1
  fi
  echo "$name: $record"
}

# Starts EXECUTABLE --report-startup-hardening as a launchd job and prints the
# first line it writes. `launchctl submit` keeps a job alive, so the job is
# removed as soon as that line is there (or after 60 s without it).
launchd_record() {
  local executable="$1" label directory status=1
  label="io.darkbloom.check-platform-restrictions.$$.$RANDOM"
  directory="$(mktemp -d "${TMPDIR:-/tmp}/check-platform-restrictions.XXXXXXXX")"
  if launchctl submit -l "$label" -o "$directory/out" -e "$directory/err" -- "$executable" --report-startup-hardening; then
    for _ in $(seq 1 120); do
      if [[ -f "$directory/out" && "$(wc -l <"$directory/out")" -ge 1 ]]; then status=0; break; fi
      sleep 0.5
    done
    launchctl remove "$label" >/dev/null 2>&1 || true
  fi
  if [[ "$status" == 0 ]]; then
    head -n 1 "$directory/out"
  elif [[ -s "$directory/err" ]]; then
    head -c 2048 "$directory/err" >&2
  fi
  rm -rf "$directory"
  return "$status"
}

# Prints 1 when the kernel refuses an ad hoc control carrying the release
# worker's parent constraint (this host enforces launch constraints), 0 when the
# control runs; fails on anything else.
launch_constraints_enforced() {
  local directory status
  directory="$(mktemp -d "${TMPDIR:-/tmp}/check-platform-restrictions.XXXXXXXX")"
  if ! python3 "$scripts/provider-signing-validation.py" parent-constraint-plist --output "$directory/parent.plist" >/dev/null \
    || ! lipo /bin/echo -thin "$(uname -m | sed 's/^arm64$/arm64e/')" -output "$directory/control" \
    || ! codesign --force --sign - --identifier io.darkbloom.launch-constraint-control \
      --launch-constraint-parent "$directory/parent.plist" "$directory/control" >/dev/null 2>&1; then
    rm -rf "$directory"
    echo "::error::Could not build the launch-constraint control" >&2
    return 1
  fi
  set +e
  "$directory/control" control >/dev/null 2>&1
  status=$?
  set -e
  rm -rf "$directory"
  case "$status" in
    137) echo 1 ;;
    0) echo 0 ;;
    *) echo "::error::The launch-constraint control exited $status; a launch-constrained executable's refusal cannot be judged" >&2
       return 1 ;;
  esac
}

scripts="$(dirname "${BASH_SOURCE[0]}")"
check_only=0 signed=0
if [[ "${1:-}" == --check-record ]]; then check_only=1; shift; fi
if [[ "${1:-}" == --signed ]]; then signed=1; shift; fi
if [[ "$check_only" == 1 ]]; then
  [[ $# == 2 ]] || usage
  check_record "$1" "$signed" "$2"
  exit
fi

[[ $# == 2 || ( "$signed" == 0 && $# == 1 ) ]] || usage
app="$(cd "$1" && pwd -P)"
enumerate=(python3 "$(dirname "${BASH_SOURCE[0]}")/provider-signing-validation.py" bundle-executables --app "$app")
[[ $# == 1 ]] || enumerate+=(--expect "$2")
if ! listing="$("${enumerate[@]}")"; then
  echo "::error::$app has no executable to read back, or not exactly the ones the static check checked" >&2
  exit 1
fi
executables=()
while IFS= read -r name; do executables+=("$name"); done <<<"$listing"
constrained="$(python3 "$scripts/provider-signing-validation.py" launch-constrained --app "$app")"
enforced=""
for name in "${executables[@]}"; do
  path="$app/$name"
  if grep -Fqx -- "$name" <<<"$constrained"; then
    [[ -n "$enforced" ]] || enforced="$(launch_constraints_enforced)"
    if [[ "$enforced" == 1 ]]; then
      set +e
      started="$("$path" --report-startup-hardening 2>/dev/null)"
      status=$?
      set -e
      if [[ "$status" != 137 || -n "$started" ]]; then
        echo "::error::$name carries a launch constraint, but this host, which enforces them, let this script start it (exit $status)" >&2
        exit 1
      fi
      echo "$name: refused when started outside Darkbloom, as its launch constraint requires on this host; not read back here"
      continue
    fi
    echo "$name: this host does not enforce launch constraints (an ad hoc control was not refused); read back like the others"
  fi
  if [[ "$signed" == 1 ]]; then
    if ! record=$(launchd_record "$path"); then
      echo "::error::$name could not report its startup hardening as a launchd job" >&2
      exit 1
    fi
  elif ! record=$("$path" --report-startup-hardening); then
    echo "::error::$name could not report its startup hardening" >&2
    exit 1
  fi
  check_record "$name" "$signed" "$record"
done
