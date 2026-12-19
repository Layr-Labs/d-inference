#!/bin/bash
# Lint the docs tree. Fails (exit 1) on:
#   1. a doc without a freshness stamp in its first 12 lines
#        > Last updated: YYYY-MM-DD
#      (add or refresh with scripts/docs-stamp.sh)
#   2. a relative Markdown link whose target file/directory does not exist
#      (frozen source links may instead be verified through document history)
#   3. an inline-code citation of a repo path that does not exist, e.g.
#      `coordinator/api/server.go` or `provider-swift/Sources/ProviderCore/`
#      (line/symbol suffixes such as `file.go:123` or `file.go:Func` are
#      stripped before the path lookup, and globs and placeholders are
#      skipped; scripts/check-contribution-rules.py separately refuses new
#      line-number citations in current docs). Historical directories
#      (docs/reports/, docs/releases/, docs/design/) are exempt from this check
#      because they legitimately describe code that has since moved.
#   4. a docs/ Markdown file that no other doc links to (orphan) — every page
#      must be reachable from an index. Exempt: docs/README.md, docs/AGENTS.md.
#   5. on full runs, a repository contribution rule
#      (scripts/check-contribution-rules.py, after its self-test).
#
# Usage:
#   scripts/docs-check.sh            # check git-tracked docs (what CI runs)
#   scripts/docs-check.sh --all      # also include untracked docs
#   scripts/docs-check.sh FILE...    # check only the given files (no orphan check)
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

INCLUDE_UNTRACKED=0
FILES=()
for arg in "$@"; do
    case "$arg" in
        --all) INCLUDE_UNTRACKED=1 ;;
        -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) FILES+=("$arg") ;;
    esac
done

ORPHAN_CHECK=1
if [ ${#FILES[@]} -eq 0 ]; then
    while IFS= read -r f; do FILES+=("$f"); done < <(git ls-files -- 'docs/*.md' 'docs/**/*.md')
    if [ "$INCLUDE_UNTRACKED" -eq 1 ]; then
        while IFS= read -r f; do FILES+=("$f"); done < <(git ls-files --others --exclude-standard -- 'docs/*.md' 'docs/**/*.md')
    fi
else
    ORPHAN_CHECK=0
fi

# Files we lint for links but never for stamps/orphans.
EXTRA_LINK_FILES=(README.md CONTRIBUTING.md AGENTS.md)

ERRORS=0
fail() { printf 'docs-check: %s\n' "$*" >&2; ERRORS=$((ERRORS + 1)); }

# ---------------------------------------------------------------------------
# 1. Freshness stamp
# ---------------------------------------------------------------------------
for f in "${FILES[@]}"; do
    case "$f" in docs/.private/*) continue ;; esac
    # Read all twelve lines: grep -q can SIGPIPE head under pipefail.
    if ! head -n 12 "$f" | grep -E '^> Last updated: [0-9]{4}-[0-9]{2}-[0-9]{2}$' >/dev/null; then
        fail "$f: missing date-only freshness stamp (run scripts/docs-stamp.sh \"$f\")"
    fi
done

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
# Print Markdown text with fenced code blocks removed (so example output is not
# treated as citations) — inline code spans are kept.
strip_fences() {
    awk 'BEGIN { infence = 0 }
         /^[[:space:]]*(```|~~~)/ { infence = !infence; next }
         !infence { print }' "$1"
}

# Collapse `.` and `..` segments of a repo-relative path without touching the
# filesystem (pure bash; avoids a subshell per link).
normpath() {
    local IFS='/' seg out=()
    for seg in $1; do
        case "$seg" in
            ''|.) ;;
            ..) [ ${#out[@]} -gt 0 ] && unset 'out[${#out[@]}-1]' ;;
            *)  out+=("$seg") ;;
        esac
    done
    printf '%s\n' "${out[*]}"
}

# Unlike the orphan check's normalizer, historical lookup must reject paths
# above the repository root and treat every component literally (no globs).
historical_repo_path() {
    local IFS='/' seg parts=() out=()
    read -r -a parts <<< "$1"
    for seg in "${parts[@]}"; do
        case "$seg" in
            ''|.) ;;
            ..)
                [ ${#out[@]} -gt 0 ] || return 1
                unset 'out[${#out[@]}-1]' ;;
            *) out+=("$seg") ;;
        esac
    done
    [ ${#out[@]} -gt 0 ] || return 1
    printf '%s\n' "${out[*]}"
}

historical_source_exists() {
    local f=$1 path record
    record=$(historical_repo_path "$f") || return 1
    case "$record" in
        docs/reports/*|docs/releases/*|docs/design/*) ;;
        *) return 1 ;;
    esac
    path=$(historical_repo_path "$2") || return 1
    # Only repository source roots can use history. Documentation navigation,
    # including Markdown pages stored beside source, must keep working today.
    case "$path" in
        *.[mM][dD]|*.[mM][aA][rR][kK][dD][oO][wW][nN]) return 1 ;;
    esac
    case "$path" in
        coordinator/*|provider-swift/*|console-ui/*|admin-ui/*|landing/*|scripts/*|deploy/*|e2e/*|.github/*|.githooks/*|libs/*|fixtures/*) ;;
        *) return 1 ;;
    esac
    if [ "$(git rev-parse --is-shallow-repository 2>/dev/null)" != false ]; then
        printf 'docs-check: %s: historical source requires complete Git history; fetch --unshallow first\n' "$f" >&2
        return 1
    fi
    python3 scripts/docs-historical-source.py "$record" "$path" "$3"
}

# ---------------------------------------------------------------------------
# 2. Relative links
# ---------------------------------------------------------------------------
check_links() {
    local f=$1 dir target path original_target
    dir=$(dirname "$f")
    # Inline links [text](target) and reference definitions [id]: target.
    # The loop reads from process substitution (not a pipeline) so that `fail`
    # increments ERRORS in this shell rather than in a throwaway subshell.
    while IFS= read -r target; do
        case "$target" in
            http://*|https://*|mailto:*|\#*|tel:*) continue ;;
        esac
        original_target=$target
        target=${target%%#*}
        target=${target%%\?*}
        [ -z "$target" ] && continue
        # Percent-decode spaces only (the common case).
        target=${target//%20/ }
        case "$target" in
            /*) path=".${target}" ;;   # repo-absolute
            *)  path="$dir/$target" ;;
        esac
        if [ ! -e "$path" ]; then
            historical_source_exists "$f" "$path" "$original_target" && continue
            fail "$f: broken link -> $target"
        fi
    done < <(
        { grep -oE '\]\([^)[:space:]]+' "$f" | sed 's/^](//' ;
          grep -oE '^\[[^]]+\]:[[:space:]]+[^[:space:]]+' "$f" | sed -E 's/^\[[^]]+\]:[[:space:]]+//' ; } 2>/dev/null
    )
}

for f in "${FILES[@]}" "${EXTRA_LINK_FILES[@]}"; do
    [ -f "$f" ] || continue
    check_links "$f"
done

# ---------------------------------------------------------------------------
# 3. Code-path citations in inline code
# ---------------------------------------------------------------------------
# Roots deleted from this repository (coordinator, admin-ui, deploy, e2e,
# console-ui, .githooks) stay listed here and in historical_source_exists on
# purpose: a current doc citing one fails, and frozen records still resolve
# their relative source links through Git history.
CITE_ROOTS='coordinator|provider-swift|console-ui|admin-ui|landing|scripts|deploy|e2e|docs|\.github|\.githooks|libs|fixtures'

check_citations() {
    local f=$1 cite path sub
    # Process substitution, not a pipeline: see check_links.
    while IFS= read -r cite; do
        # Skip globs, placeholders, ranges, and prose fragments.
        case "$cite" in
            *'*'*|*'{'*|*'<'*|*'$'*|*'…'*|*'...'*|*'['*|*'|'*) continue ;;
        esac
        path=$cite
        # Drop `:line`, `:line-line`, `:Symbol`, and trailing punctuation.
        path=${path%%:*}
        path=${path%%,}
        path=${path%%.}
        path=${path%%\)}
        [ -z "$path" ] && continue
        # Citations into a submodule that is not initialised in this checkout
        # (empty libs/<name>/ — e.g. CI without `submodules: recursive`, or a
        # fresh worktree) cannot be verified here; skip rather than fail.
        case "$path" in
            libs/*/*)
                sub=${path#libs/}; sub="libs/${sub%%/*}"
                if [ -d "$sub" ] && [ -z "$(ls -A "$sub" 2>/dev/null)" ]; then continue; fi ;;
        esac
        if [ ! -e "$path" ]; then
            fail "$f: cites missing path \`$cite\`"
        fi
    done < <(
        strip_fences "$f" |
        grep -oE '`('"$CITE_ROOTS"')/[^` ]*`' 2>/dev/null |
        tr -d '`' |
        sort -u
    )
}

for f in "${FILES[@]}"; do
    case "$f" in
        docs/reports/*|docs/releases/*|docs/design/*|docs/.private/*) continue ;;
    esac
    check_citations "$f"
done

# ---------------------------------------------------------------------------
# 4. Orphans — every docs page must be linked from somewhere in docs/ or the
#    root README/CONTRIBUTING/AGENTS.
# ---------------------------------------------------------------------------
if [ "$ORPHAN_CHECK" -eq 1 ]; then
    # Build the set of link targets, normalised to repo-relative paths.
    LINKED=$(mktemp)
    for f in "${FILES[@]}" "${EXTRA_LINK_FILES[@]}"; do
        [ -f "$f" ] || continue
        dir=$(dirname "$f")
        grep -oE '\]\([^)[:space:]]+' "$f" 2>/dev/null | sed 's/^](//' |
        while IFS= read -r target; do
            case "$target" in http://*|https://*|mailto:*|\#*) continue ;; esac
            target=${target%%#*}; target=${target%%\?*}
            [ -z "$target" ] && continue
            case "$target" in
                /*) path=".${target}" ;;
                *)  path="$dir/$target" ;;
            esac
            [ -e "$path" ] || continue
            normpath "$path"
        done
    done | sort -u > "$LINKED"

    for f in "${FILES[@]}"; do
        case "$f" in
            docs/README.md|docs/AGENTS.md|docs/.private/*) continue ;;
        esac
        if ! grep -qxF "$f" "$LINKED"; then
            fail "$f: orphan (no doc links to it — add it to the nearest README index)"
        fi
    done
    rm -f "$LINKED"
fi

# ---------------------------------------------------------------------------
# 5. Contribution rules — full runs only: the repository rules that agent
#    instructions used to state as prose. Its findings print above.
# ---------------------------------------------------------------------------
if [ "$ORPHAN_CHECK" -eq 1 ]; then
    if ! python3 scripts/test-check-contribution-rules.py >/dev/null 2>&1; then
        fail "scripts/test-check-contribution-rules.py fails; run it for details"
    fi
    python3 scripts/check-contribution-rules.py || fail "contribution rules (scripts/check-contribution-rules.py)"
fi

# ---------------------------------------------------------------------------
if [ "$ERRORS" -gt 0 ]; then
    printf 'docs-check: %d problem(s) in %d file(s)\n' "$ERRORS" "${#FILES[@]}" >&2
    exit 1
fi
printf 'docs-check: %d file(s) OK\n' "${#FILES[@]}"
