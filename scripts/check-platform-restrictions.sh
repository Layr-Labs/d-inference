#!/bin/bash
# Run every Darkbloom executable in a signed app with --report-startup-hardening
# and fail unless the kernel runs it under Apple's platform restrictions: its
# startup record (ProcessStartupHardening.report) must say
# "platform_restrictions":true. The entitlements only ask for them; this checks
# the kernel applied them. Needs macOS 26.4 or later (earlier kernels do not
# read the string-form keys) and proves only the host it runs on. The flag makes
# each executable print its record and exit before it does anything else.
#
# usage: check-platform-restrictions.sh APP CLI_NAME ENCLAVE_NAME FAN_HELPER_NAME
set -euo pipefail
[[ $# == 4 ]] || { echo 'usage: check-platform-restrictions.sh APP CLI_NAME ENCLAVE_NAME FAN_HELPER_NAME' >&2; exit 2; }
app="$1"
executables=("MacOS/$2" "MacOS/$3" "Helpers/$4" "Helpers/darkbloom-cluster-worker" "Helpers/darkbloom-cluster-plan")
for name in "${executables[@]}"; do
  path="$app/Contents/$name"
  if ! record=$("$path" --report-startup-hardening); then
    echo "::error::Contents/$name could not report its startup hardening" >&2
    exit 1
  fi
  case "$record" in
    *'"platform_restrictions":true'*) echo "Contents/$name: $record" ;;
    *) echo "::error::Contents/$name does not run under Apple's platform restrictions: $record" >&2; exit 1 ;;
  esac
done
