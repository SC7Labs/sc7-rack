#!/usr/bin/env bash
# Passwordless sudo for intel_gpu_top (the Intel GPU pane), installed only on request.
#
# The rule never follows PATH. It names one fixed system path, and that file must be
# owned by root and writable by nobody else, so no program a normal user can replace
# is ever granted root. The rule is checked by visudo under a name sudo ignores
# (a "." in the file name) before it takes its real name.
#
#   scripts/intel-gpu-sudo.sh install   write the rule (asks for the sudo password)
#   scripts/intel-gpu-sudo.sh remove    remove it, or say exactly what is left
#   scripts/intel-gpu-sudo.sh rule      print the rule that would be written
#
# Sourced by install.sh and uninstall.sh for the functions below.

SC7_IGT_BIN=/usr/bin/intel_gpu_top
SC7_IGT_SUDOERS=/etc/sudoers.d/sc7-intel-gpu-top

# System tools by absolute path: neither PATH nor a shell function of the same name
# decides what the checks below see. (The tests replace these helpers.)
sc7_igt_id() { /usr/bin/id -un; }
sc7_igt_stat() { /usr/bin/stat -c "$1" -- "$2"; }
sc7_igt_realpath() { /usr/bin/readlink -f -- "$1"; }
sc7_igt_is_file() { [[ -f "$1" ]]; }
sc7_igt_sudo() { /usr/bin/sudo "$@"; }

sc7_igt_user() {
    local user
    local LC_ALL=C
    user="$(sc7_igt_id)" || return 1
    [[ "$user" != root && "$user" =~ ^[a-z_][a-z0-9_-]*\$?$ ]] || {
        echo "intel_gpu_top sudo rule: run this as your normal desktop user (got '$user')." >&2
        return 1
    }
    printf '%s\n' "$user"
}

# The program must be the system's own: a regular file under /usr, owned by root,
# not writable by group or others.
sc7_igt_validate() {
    local real owner mode
    sc7_igt_is_file "$SC7_IGT_BIN" || { echo "$SC7_IGT_BIN is not installed (package intel-gpu-tools)." >&2; return 1; }
    real="$(sc7_igt_realpath "$SC7_IGT_BIN")" || return 1
    [[ "$real" == /usr/* ]] && sc7_igt_is_file "$real" || { echo "$SC7_IGT_BIN resolves to '$real', which is not a system file under /usr." >&2; return 1; }
    owner="$(sc7_igt_stat %u "$real")" || return 1
    mode="$(sc7_igt_stat %a "$real")" || return 1
    [[ "$owner" == 0 ]] || { echo "$real is not owned by root: no sudo rule is written for it." >&2; return 1; }
    (( (8#$mode & 8#022) == 0 )) || { echo "$real is writable by group or others (mode $mode): no sudo rule is written for it." >&2; return 1; }
}

# No arguments are allowed: the trailing "" in the rule forbids them.
sc7_igt_rule() {
    local user
    user="$(sc7_igt_user)" || return 1
    printf '%s ALL=(root) NOPASSWD: %s ""\n' "$user" "$SC7_IGT_BIN"
}

sc7_igt_install() {
    local rule staged="$SC7_IGT_SUDOERS.new"
    sc7_igt_validate || return 1
    rule="$(sc7_igt_rule)" || return 1
    echo "Installing the sudo rule for intel_gpu_top (your password may be asked):"
    echo "  $rule"
    # The rule reaches root through a pipe, not through a temporary file that another process
    # could change while the password is typed. sudo ignores names containing ".", so the
    # staged file grants nothing until it is renamed.
    if printf '%s\n' "$rule" | sc7_igt_sudo /usr/bin/install -o root -g root -m 0440 -- /dev/stdin "$staged" \
        && [[ "$(sc7_igt_sudo /usr/bin/cat -- "$staged")" == "$rule" ]] \
        && sc7_igt_sudo /usr/sbin/visudo -cf "$staged" >/dev/null \
        && sc7_igt_sudo /usr/bin/mv -f -- "$staged" "$SC7_IGT_SUDOERS"; then
        echo "Sudo rule installed: $SC7_IGT_SUDOERS"
        return 0
    fi
    # -n: a wrong password above must not lead to a second prompt just to clean up.
    sc7_igt_sudo -n /usr/bin/rm -f -- "$staged" 2>/dev/null || true
    echo "The sudo rule was NOT installed." >&2
    return 1
}

# Removes the rule when sudo is available (asking for the password on a terminal);
# otherwise says exactly what may be left and how to remove it. Never claims a removal it did not do.
sc7_igt_remove() {
    if sc7_igt_sudo -n true 2>/dev/null || [[ -t 0 ]]; then
        sc7_igt_sudo -n true 2>/dev/null || echo "Removing the intel_gpu_top sudo rule ($SC7_IGT_SUDOERS) needs your password:"
        if sc7_igt_sudo /usr/bin/rm -f -- "$SC7_IGT_SUDOERS" "$SC7_IGT_SUDOERS.new"; then
            echo "Sudo rule removed (if it existed): $SC7_IGT_SUDOERS"
            return 0
        fi
    fi
    echo "NOTE: a sudo rule may remain at $SC7_IGT_SUDOERS." >&2
    echo "      Remove it with: sudo rm -f $SC7_IGT_SUDOERS" >&2
    return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -euo pipefail
    case "${1:-}" in
        install) sc7_igt_install ;;
        remove)  sc7_igt_remove ;;
        rule)    sc7_igt_validate && sc7_igt_rule ;;
        *) echo "Usage: $0 install | remove | rule" >&2; exit 2 ;;
    esac
fi
