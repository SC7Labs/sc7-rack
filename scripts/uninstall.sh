#!/usr/bin/env bash
set -euo pipefail

PURGE=false
for arg in "$@"; do
    if [[ "$arg" == "--purge" ]]; then
        PURGE=true
    elif [[ "$arg" == "-h" || "$arg" == "--help" ]]; then
        echo "Usage: $0 [--purge]"
        echo "  Uninstalls SC7 Rack application, desktop launchers, and binaries."
        echo "  --purge  Also remove user configuration and settings ($HOME/.config/sc7-rack)"
        echo "Prints SC7_RACK_SUDO_RULE=<absent|removed|left|unverified|not-applicable>."
        echo "Exit codes: 0 uninstalled; 3 uninstalled, but the intel_gpu_top sudo rule remains or may remain."
        exit 0
    fi
done

echo "== Uninstalling SC7 Rack =="

XDG_CONFIG_HOME="${XDG_CONFIG_HOME:-$HOME/.config}"
XDG_DATA_HOME="${XDG_DATA_HOME:-$HOME/.local/share}"
XDG_BIN_HOME="${XDG_BIN_HOME:-$HOME/.local/bin}"
RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$UID}"

# 1. Stop any running SC7 Rack instance
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ -x "$SCRIPT_DIR/bin/sc7-rack" ]]; then
    "$SCRIPT_DIR/bin/sc7-rack" --stop 2>/dev/null || true
fi

# 2. Remove desktop launchers
echo "Removing desktop entries..."
rm -f "$XDG_DATA_HOME/applications/sc7-rack.desktop"
rm -f "$XDG_DATA_HOME/applications/sc7-rack-settings.desktop"
rm -f "$XDG_DATA_HOME/applications/dev.sc7labs.rack.desktop"
rm -f "$XDG_CONFIG_HOME/autostart/sc7-rack.desktop"

# 3. Remove icons
echo "Removing icons..."
HICOLOR="$XDG_DATA_HOME/icons/hicolor"
rm -f "$HICOLOR/scalable/apps/sc7-rack.svg"
for s in 512 256 128 64 48 32; do
    rm -f "$HICOLOR/${s}x${s}/apps/sc7-rack.png"
done

if command -v gtk-update-icon-cache >/dev/null 2>&1; then
    gtk-update-icon-cache -q -t "$HICOLOR" 2>/dev/null || true
fi

# 4. Remove binaries / symlinks
echo "Removing binaries and symlinks..."
for bindir in "$XDG_BIN_HOME" "$HOME/bin"; do
    for name in sc7-rack sc7-rack-settings sc7-clipboard-bridge sc7-rack-open-host sc7-rack-files rack; do
        target="$bindir/$name"
        source_name="$name"
        [[ "$name" == rack ]] && source_name=sc7-rack
        if [[ -L "$target" && "$(readlink -f -- "$target")" == "$SCRIPT_DIR/bin/$source_name" ]]; then
            rm -f "$target"
        fi
    done
done

# Remove only the shell alias block installed by Rack.
python3 "$SCRIPT_DIR/scripts/install_launchers.py" --remove-aliases

# 5. Remove the intel_gpu_top sudo rule and verify it, or say exactly what is left
# shellcheck source=scripts/intel-gpu-sudo.sh
source "$SCRIPT_DIR/scripts/intel-gpu-sudo.sh"
SUDO_RULE_LEFT=false
sc7_igt_uninstall || SUDO_RULE_LEFT=true

# 6. Clean runtime directory
rm -rf "$RUNTIME_DIR/sc7-rack" 2>/dev/null || true

# 7. Config files / Purge
CONFIG_DIR="$XDG_CONFIG_HOME/sc7-rack"
if [[ "$PURGE" == "true" ]]; then
    echo "Purging configuration directory $CONFIG_DIR..."
    MARKER="$(sc7_igt_marker)"
    if [[ "$SUDO_RULE_LEFT" == true && -f "$MARKER" ]]; then
        # Keep the record of the rule, so that a later run still knows there is one to remove.
        find "$CONFIG_DIR" -mindepth 1 -maxdepth 1 ! -name "${MARKER##*/}" -exec rm -rf -- {} +
    else
        rm -rf "$CONFIG_DIR"
    fi
    if [[ "$SUDO_RULE_LEFT" == true ]]; then
        echo "SC7 Rack uninstalled and purged, except one system file that may remain: the intel_gpu_top sudo rule (see the note above)."
    else
        echo "✓ SC7 Rack completely uninstalled and purged."
    fi
else
    if [[ -d "$CONFIG_DIR" ]]; then
        echo "Preserved configuration at $CONFIG_DIR (use --purge to remove)."
    fi
    if [[ "$SUDO_RULE_LEFT" == true ]]; then
        echo "SC7 Rack uninstalled, except one system file that may remain: the intel_gpu_top sudo rule (see the note above)."
    else
        echo "✓ SC7 Rack uninstalled successfully."
    fi
fi

# The application is gone in every case; automation can tell that a system file is not.
[[ "$SUDO_RULE_LEFT" == false ]] || exit 3
