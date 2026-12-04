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
for name in "${executables[@]}"; do
  path="$app/$name"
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
