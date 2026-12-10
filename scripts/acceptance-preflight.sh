#!/usr/bin/env bash
# Read-only readiness check before the live wlroots 0.20 / Sway 1.12 acceptance session
# (docs/LIVE_ACCEPTANCE_WLROOTS_0.20.md). Changes nothing; exits 0 only when every check passes.
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PRODUCTION="${SC7_RACK_PRODUCTION:-$HOME/projects/opensource projects/sc7-rack}"
CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/sc7-rack/config"
SWAY="$ROOT/vendor/sway/build/sway/sway"
WLROOTS_BUILD="$ROOT/vendor/wlroots/build"
failures=0
ok() { printf '  ok    %s\n' "$1"; }
bad() { printf '  FAIL  %s\n' "$1"; failures=$((failures + 1)); }

echo "Upgrade checkout: $ROOT"
branch="$(git -C "$ROOT" rev-parse --abbrev-ref HEAD)"
[[ "$branch" == upgrade/sway-1.12-wlroots-0.20 ]] && ok "branch $branch" || bad "branch is $branch, expected upgrade/sway-1.12-wlroots-0.20"
git -C "$ROOT" diff --quiet && git -C "$ROOT" diff --cached --quiet && ok "upgrade checkout has no uncommitted changes" \
    || bad "upgrade checkout has uncommitted changes"

missing=()
for package in libdrm-dev libgbm-dev libudev-dev libjson-c-dev libevdev-dev libinput-dev; do
    dpkg-query -W -f='${db:Status-Abbrev}' "$package" 2>/dev/null | grep -q '^ii' || missing+=("$package")
done
(( ${#missing[@]} == 0 )) && ok "APT build inputs installed" || bad "APT build inputs missing: ${missing[*]} (owner packet step 4)"

if [[ -x "$SWAY" ]]; then
    version="$("$SWAY" --version 2>/dev/null)"
    [[ "$version" == "sway version 1.12"* ]] && ok "$version" || bad "unexpected Sway: $version"
    runpath="$(readelf -d "$SWAY" 2>/dev/null | sed -n 's/.*Library runpath: \[\(.*\)\]/\1/p')"
    [[ "$runpath" == "$WLROOTS_BUILD" ]] && ok "Sway RUNPATH is only the Rack's wlroots build" \
        || bad "Sway RUNPATH is '$runpath' (rebuild with --force-rebuild after step 4: no private prefixes)"
    resolved="$(ldd "$SWAY" 2>/dev/null | awk '/libwlroots/ {print $3}')"
    [[ "$resolved" == "$WLROOTS_BUILD/libwlroots-0.20.so" ]] && ok "Sway loads $resolved" || bad "Sway resolves wlroots to '$resolved'"
    unresolved="$(ldd "$SWAY" 2>/dev/null | grep -c 'not found')"
    [[ "$unresolved" == 0 ]] && ok "all Sway libraries resolve" || bad "$unresolved Sway libraries not found"
    if [[ -f "$CONFIG" ]]; then
        "$SWAY" -C -c "$CONFIG" >/dev/null 2>&1 && ok "your Rack config validates under Sway 1.12" \
            || bad "your Rack config does not validate: $SWAY -C -c $CONFIG"
    else
        ok "no existing Rack config (the default is installed)"
    fi
else
    bad "Sway 1.12 is not built: $SWAY"
fi

if [[ -d "$PRODUCTION/.git" ]]; then
    # The installer rebuilds the tracked clipboard bridge for this machine on every install: not a source change.
    git -C "$PRODUCTION" diff --quiet -- . ':!bin/sc7-clipboard-bridge' && ok "production checkout unchanged (rollback target)" \
        || bad "production checkout has local changes"
    prod_sway="$PRODUCTION/vendor/sway/build/sway/sway"
    [[ -x "$prod_sway" ]] && ok "rollback build present: $("$prod_sway" --version 2>/dev/null)" || bad "rollback Sway build missing"
else
    bad "production checkout not found: $PRODUCTION"
fi
command -v cosmic-monitor >/dev/null 2>&1 || [[ -n "$(flatpak list --app --columns=application 2>/dev/null | grep -i monitor)" ]] \
    && ok "a system monitor is available for the live render check" || bad "COSMIC System Monitor not found (live render check)"

echo
if (( failures )); then echo "Not ready: $failures check(s) failed."; exit 1; fi
echo "Ready for the live acceptance session."
