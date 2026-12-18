#!/usr/bin/env bash
# Report-only: print what a macOS CI job has on disk, at its start and at its
# end (provider-tests.yml), so that the bytes a job adds and the paths that
# hold them can be read from its log. Prints the root volume's use (`df -k /`)
# and the size in KiB (`du -sk`) of each path that exists. The paths overlap
# (the workspace holds .git and the .build directories; /private/tmp holds the
# fixed build path and its caches). Never fails a job.
#
# Usage: ci-disk-use.sh LABEL   (start or end)
label=${1:-}
echo "disk use at the $label of $GITHUB_JOB (${RUNNER_NAME:-})"
df -k / || true
paths=(
  "${GITHUB_WORKSPACE:-.}/"
  "${GITHUB_WORKSPACE:-.}/.git"
  "${GITHUB_WORKSPACE:-.}/provider-swift/.build"
)
shopt -s nullglob
paths+=("${GITHUB_WORKSPACE:-.}"/libs/*/.build "${GITHUB_WORKSPACE:-.}"/libs/*/.build-*)
shopt -u nullglob
paths+=(
  /private/tmp
  /private/tmp/dinf-ci
  "${RUNNER_TEMP:-}"
  "${RUNNER_TOOL_CACHE:-}"
  "$HOME/Library/Caches"
  "$HOME/.cache"
  "$HOME/Library/Developer"
  "$HOME/Library/Logs/DiagnosticReports"
  /Library/Logs/DiagnosticReports
  /private/var/folders
)
for path in "${paths[@]}"; do
  [ -n "$path" ] && [ -e "$path" ] || continue
  size=$(du -sk "$path" 2>/dev/null | tail -n 1 | cut -f1)
  printf 'disk-use %s %12s KiB  %s\n' "$label" "${size:-?}" "$path"
done
exit 0
