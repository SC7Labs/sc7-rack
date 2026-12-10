#!/usr/bin/env bash
# Full offline regression suite: every tests/*_tests.py and tests/*_tests.sh module, one process each.
# Prints one line per module and a summary; exits 0 only when every module passed. A module that needs something
# this host lacks (render_damage_tests: grim) is reported as "skipped" with the reason, never as passed.
# Modules that exercise the owner's live desktop session (host clipboard round-trips, the session's D-Bus portal and
# file manager) run only with --live: they write to the host clipboard and cannot pass in an isolated build sandbox.
#   scripts/run-suite.sh [--grim /path/to/grim] [--json results.json] [--live]
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GRIM="$(command -v grim || true)"
JSON=""
LIVE=false
LIVE_MODULES=" acceptance_tests.sh cosmic_files_parity_tests.sh "
while (( $# )); do
    case "$1" in
        --grim) GRIM="$2"; shift 2 ;;
        --json) JSON="$2"; shift 2 ;;
        --live) LIVE=true; shift ;;
        *) echo "unknown option: $1" >&2; exit 2 ;;
    esac
done
# Build tools and harnesses execute from TMPDIR; /tmp may be mounted noexec. Nested compositors and harnesses create
# AF_UNIX sockets several levels below it (108-byte path limit), so the path must stay short: an exec-capable $TMPDIR
# is used as given (AutoPatch sets one), otherwise the repository root.
parent="$ROOT"
if [[ -n "${TMPDIR:-}" && -d "$TMPDIR" && -w "$TMPDIR" ]]; then
    probe="$(mktemp "$TMPDIR/.x-XXXXXX")" && printf '#!/bin/sh\nexit 0\n' > "$probe" && chmod +x "$probe" \
        && "$probe" 2>/dev/null && parent="$TMPDIR"
    rm -f -- "${probe:-}"
fi
TMP="$(mktemp -d "$parent/s-XXXXXX")" || exit 1
trap 'rm -rf -- "$TMP"' EXIT
passed=0; failed=0; skipped=0; lines=()
for module in "$ROOT"/tests/*_tests.py "$ROOT"/tests/*_tests.sh; do
    [[ -e "$module" ]] || continue
    name="$(basename "$module")"
    args=()
    if [[ "$LIVE" == false && "$LIVE_MODULES" == *" $name "* ]]; then
        skipped=$((skipped + 1)); lines+=("skipped $name (needs the live host session: --live)"); continue
    fi
    if [[ "$name" == render_damage_tests.py ]]; then
        if [[ -z "$GRIM" ]]; then
            skipped=$((skipped + 1)); lines+=("skipped $name (needs grim: --grim PATH)"); continue
        fi
        args=(--grim "$GRIM")
    fi
    start=$SECONDS
    if [[ "$name" == *.py ]]; then
        env -u PKG_CONFIG_PATH -u LIBRARY_PATH TMPDIR="$TMP" timeout 1800 /usr/bin/python3 "$module" "${args[@]}" \
            > "$TMP/$name.log" 2>&1
    else
        env -u PKG_CONFIG_PATH -u LIBRARY_PATH TMPDIR="$TMP" timeout 1800 bash "$module" > "$TMP/$name.log" 2>&1
    fi
    code=$?
    if (( code == 0 )); then
        passed=$((passed + 1)); lines+=("passed $name ($((SECONDS - start)) s)")
    else
        failed=$((failed + 1)); lines+=("FAILED $name (exit $code)")
        tail -n 25 "$TMP/$name.log" | sed "s/^/    $name: /"
    fi
done
printf '%s\n' "${lines[@]}"
echo "suite: $passed passed, $failed failed, $skipped skipped"
if [[ -n "$JSON" ]]; then
    printf '{"passed": %d, "failed": %d, "skipped": %d, "modules": [' "$passed" "$failed" "$skipped" > "$JSON"
    first=1
    for line in "${lines[@]}"; do
        (( first )) || printf ', ' >> "$JSON"; first=0
        printf '"%s"' "${line//\"/\'}" >> "$JSON"
    done
    printf ']}\n' >> "$JSON"
fi
(( failed == 0 ))
