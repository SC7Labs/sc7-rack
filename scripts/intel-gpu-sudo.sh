#!/usr/bin/env bash
# Passwordless sudo for intel_gpu_top (the Intel GPU pane): installed only on request,
# replaced or removed only under a lock, and never reported as removed without a check.
#
#   scripts/intel-gpu-sudo.sh install   write the rule (asks for the sudo password)
#   scripts/intel-gpu-sudo.sh remove    remove the rule and verify that it is gone
#   scripts/intel-gpu-sudo.sh status    print one word: absent, canonical, legacy, foreign or unknown
#   scripts/intel-gpu-sudo.sh migrate   remove a legacy rule; leave every other rule alone
#   scripts/intel-gpu-sudo.sh rule      print the rule that would be written
#
# States of /etc/sudoers.d/sc7-intel-gpu-top
#   absent     no rule and no staged file
#   canonical  exactly the rule printed by "rule" for this account, root:root 0440
#   legacy     anything else: another program path, extra text, wrong owner or mode, or a
#              staged file left by an interrupted installation. This is the unsafe case.
#   foreign    the canonical rule of another account. It is never changed or removed here.
#   unknown    the rule could not be read (sudo needs a password and there is no terminal)
#
# Exit codes
#    0  done; for "status": absent
#    2  wrong usage
#   10  status: canonical
#   11  status: legacy
#   12  foreign: the rule belongs to another account, and nothing was changed
#   13  unknown: sudo could not be used, and nothing was changed
#   14  refused, no rule was written: the program, a system tool or the account name failed a check
#   20  /etc/sudoers.d is not a directory that only root can write
#   21  the lock on /etc/sudoers.d was not obtained within 30 seconds. Any local account that can
#       read the directory can hold it and so block a change, but never cause one: try again, or
#       remove the rule by hand, which needs no lock: sudo rm -f /etc/sudoers.d/sc7-intel-gpu-top
#   22  the root program was called with something other than the canonical rule
#   23  the staged file could not be written
#   24  the staged file read back differently from the rule
#   25  visudo rejected the staged file
#   26  the staged file could not be renamed to the rule
#   27  the final check of the rule failed; the rule was removed
#   28  a file could not be removed: the rule may still be active
#   29  interrupted before the rule took effect
# After 20 to 26 and 29 the rule is what it was before, and nothing half-written is left behind.
#
# Sourced by install.sh and uninstall.sh for the functions below.

SC7_IGT_BIN=/usr/bin/intel_gpu_top
SC7_IGT_SUDOERS=/etc/sudoers.d/sc7-intel-gpu-top

# Every program the root transaction runs, and sudo itself.
SC7_IGT_TOOLS=(/usr/bin/sudo /bin/sh /usr/bin/flock /usr/bin/stat /usr/bin/cat /usr/bin/chown
    /usr/bin/chmod /usr/bin/mv /usr/bin/rm /usr/sbin/visudo)

# The only text that ever runs as root for this feature: POSIX sh, a constant, one sudo call per
# operation. Called as: sh -c TEXT sc7-igt OPERATION ACCOUNT RULE, with the caller's data only in
# the positional parameters. It holds an exclusive lock on the sudoers directory itself (there is
# no lock file to plant) from before the first read until after the last check. sudo ignores file
# names containing ".", so the staged file grants nothing until the rename, which is atomic.
# It prints one word on standard output; explanations go to standard error.
# shellcheck disable=SC2016
SC7_IGT_ROOT_TXN='set -eu
umask 0337
LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL PATH
exec </dev/null
dir=/etc/sudoers.d
own=0:0
prog=/usr/bin/intel_gpu_top
final=$dir/sc7-intel-gpu-top
staged=$final.new
nl="
"
note() { printf "%s\n" "intel_gpu_top sudo rule: $*" >&2; }
fail() { code=$1; shift; note "$*"; exit "$code"; }
exists() { [ -e "$1" ] || [ -L "$1" ]; }
valid_name() {
    [ "$1" != root ] || return 1
    case ${1%\$} in ""|[!a-z_]*|*[!a-z0-9_-]*) return 1 ;; esac
}
canonical() { printf "%s ALL=(root) NOPASSWD: %s \"\"" "$1" "$prog"; }
holds() {
    [ "$(/usr/bin/stat -c %s -- "$1")" = "$((${#2} + 1))" ] || return 1
    [ "$(/usr/bin/cat -- "$1" && printf .)" = "$2$nl." ]
}
sealed() { [ -f "$1" ] && [ ! -L "$1" ] && [ "$(/usr/bin/stat -c "%u:%g %a" -- "$1")" = "$own 440" ]; }
classify() {
    state=absent why="" leftover=""
    if exists "$staged"; then leftover=yes; fi
    exists "$final" || return 0
    state=legacy why="it is not a regular file"
    if [ ! -f "$final" ] || [ -L "$final" ]; then return 0; fi
    why="it could not be read"
    text=$(/usr/bin/cat -- "$final") || return 0
    named=${text##*NOPASSWD:}
    named=${named%%"$nl"*}
    named=${named# }
    named=${named%% *}
    case $named in
        *[!A-Za-z0-9/._+-]*) named="a program with an unusual path" ;;
        /*) ;;
        *) named="no program path" ;;
    esac
    why="it names $named and is not the expected text"
    who=${text%% *}
    valid_name "$who" || return 0
    holds "$final" "$(canonical "$who")" || return 0
    why="its owner or mode is not root:root 0440"
    sealed "$final" || return 0
    why=""
    if [ "$who" = "$user" ]; then state=canonical; else state=foreign; fi
}
explain() {
    if [ -n "$why" ]; then note "the rule in $final is not safe: $why."; fi
    if [ -n "$leftover" ]; then note "an interrupted installation left $staged (it grants nothing)."; fi
    if [ "$state" = foreign ]; then note "the rule in $final belongs to the account $who."; fi
}
discard() {
    /usr/bin/rm -f -- "$@" || :
    for path in "$@"; do
        if exists "$path"; then fail 28 "$path could not be removed."; fi
    done
}

[ "$#" -eq 3 ] || fail 22 "wrong number of arguments."
op=$1 user=$2 rule=$3
if [ ! -d "$dir" ] || [ -L "$dir" ]; then fail 20 "$dir is not a directory."; fi
exec 9<"$dir"
/usr/bin/flock -x -w 30 9 || fail 21 "$dir is locked by another process."
[ "$(/usr/bin/stat -c %u -- "$dir")" = "${own%:*}" ] || fail 20 "$dir is not owned by root."
case $(/usr/bin/stat -c %a -- "$dir") in
    *[2367]|*[2367]?) fail 20 "$dir is writable by group or others." ;;
esac
classify

case $op in
status)
    explain
    if [ -n "$leftover" ]; then state=legacy; fi
    printf "%s\n" "$state"
    case $state in absent) exit 0 ;; canonical) exit 10 ;; legacy) exit 11 ;; *) exit 12 ;; esac
    ;;
remove)
    explain
    if [ "$state" = foreign ]; then printf "foreign\n"; exit 12; fi
    if [ "$state" = absent ] && [ -z "$leftover" ]; then printf "absent\n"; exit 0; fi
    discard "$final" "$staged"
    printf "removed\n"
    ;;
migrate)
    explain
    if [ -n "$leftover" ]; then discard "$staged"; fi
    if [ "$state" = legacy ]; then discard "$final"; state=removed; fi
    printf "%s\n" "$state"
    ;;
install)
    valid_name "$user" && [ "$rule" = "$(canonical "$user")" ] || fail 22 "refusing a rule that is not the expected one."
    explain
    if [ "$state" = foreign ]; then printf "foreign\n"; exit 12; fi
    if [ "$state" = canonical ]; then
        if [ -n "$leftover" ]; then discard "$staged"; fi
        printf "canonical\n"
        exit 0
    fi
    trap "/usr/bin/rm -f -- \"\$staged\" || :" EXIT
    trap "exit 29" HUP INT TERM PIPE
    discard "$staged"
    set -C
    printf "%s\n" "$rule" >"$staged" || fail 23 "the staged file could not be written."
    set +C
    /usr/bin/chown -- "$own" "$staged" || fail 23 "the staged file could not be given to root."
    /usr/bin/chmod -- 0440 "$staged" || fail 23 "the mode of the staged file could not be set."
    sealed "$staged" && holds "$staged" "$rule" || fail 24 "the staged file does not hold the rule."
    /usr/sbin/visudo -cf "$staged" >/dev/null || fail 25 "visudo rejected the rule."
    trap "" HUP INT TERM PIPE
    /usr/bin/mv -fT -- "$staged" "$final" || fail 26 "the rule could not be put in place."
    if ! sealed "$final" || ! holds "$final" "$rule"; then
        discard "$final"
        fail 27 "the installed rule failed its final check and was removed."
    fi
    if [ "$state" = legacy ]; then printf "replaced\n"; else printf "installed\n"; fi
    ;;
*) fail 22 "unknown operation." ;;
esac
'

# The system boundary, by absolute path: neither PATH nor any environment variable decides what the
# checks below see. (The tests replace these helpers.)
sc7_igt_id() { /usr/bin/id -un; }
sc7_igt_stat() { /usr/bin/stat -c "$1" -- "$2"; }
sc7_igt_realpath() { /usr/bin/readlink -f -- "$1"; }
sc7_igt_readlink() { /usr/bin/readlink -- "$1"; }
sc7_igt_is_file() { [[ -f "$1" ]]; }
sc7_igt_is_link() { [[ -L "$1" ]]; }
sc7_igt_exists() { [[ -e "$1" || -L "$1" ]]; }
sc7_igt_dpkg() { /usr/bin/env -i LC_ALL=C PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@"; }
sc7_igt_has_dpkg() { [[ -x /usr/bin/dpkg-query ]]; }
sc7_igt_terminal() { [[ -t 0 ]]; }
sc7_igt_sudo() { /usr/bin/sudo "$@"; }

# What this account can see without sudo: "present", "absent", or "hidden" when the directory
# cannot be searched. Used to avoid needless sudo calls, never to judge the content of a rule.
sc7_igt_look() {
    local dir="${SC7_IGT_SUDOERS%/*}"
    if [[ -e "$SC7_IGT_SUDOERS" || -L "$SC7_IGT_SUDOERS" || -e "$SC7_IGT_SUDOERS.new" || -L "$SC7_IGT_SUDOERS.new" ]]; then
        echo present
    elif [[ -d "$dir" && -r "$dir" && -x "$dir" ]]; then
        echo absent
    else
        echo hidden
    fi
}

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

# No arguments are allowed: the trailing "" in the rule forbids them.
sc7_igt_rule() {
    local user
    user="$(sc7_igt_user)" || return 1
    printf '%s ALL=(root) NOPASSWD: %s ""\n' "$user" "$SC7_IGT_BIN"
}

# ── Trust chain ────────────────────────────────────────────────────────────

# $1 (a file or a directory) is owned by root and not writable by group or others.
sc7_igt_root_only() {
    local owner mode
    owner="$(sc7_igt_stat %u "$1")" && mode="$(sc7_igt_stat %a "$1")" || { echo "$1 could not be examined." >&2; return 1; }
    [[ "$owner" == 0 ]] || { echo "$1 is not owned by root." >&2; return 1; }
    [[ "$mode" =~ ^[0-7]+$ ]] && (( (8#$mode & 8#022) == 0 )) || { echo "$1 is writable by group or others (mode $mode)." >&2; return 1; }
}

# Follows $1 one component at a time, through every symbolic link, and checks each directory it
# passes before looking inside it. A final path under /usr is not enough: a link on the way that
# lies in a user's directory could be pointed elsewhere later. Prints the final path.
sc7_igt_trusted() {
    local start="$1" todo="$1" at="" part target real hops=0
    sc7_igt_root_only / || return 1
    while [[ -n "$todo" ]]; do
        part="${todo%%/*}"
        if [[ "$todo" == */* ]]; then todo="${todo#*/}"; else todo=""; fi
        case "$part" in
            ''|.) continue ;;
            ..) at="${at%/*}"; continue ;;
        esac
        if sc7_igt_is_link "$at/$part"; then
            (( ++hops <= 40 )) || { echo "$start goes through too many symbolic links." >&2; return 1; }
            target="$(sc7_igt_readlink "$at/$part")" && [[ -n "$target" ]] || { echo "$at/$part could not be followed." >&2; return 1; }
            [[ "$target" != /* ]] || at=""
            todo="$target${todo:+/$todo}"
        else
            at="$at/$part"
            [[ -z "$todo" ]] || sc7_igt_root_only "$at" || return 1
        fi
    done
    real="$(sc7_igt_realpath "$start")" || real=""
    [[ "$at" == /usr/* && "$real" == "$at" ]] || { echo "$start resolves to '${real:-$at}', which is not a system file under /usr." >&2; return 1; }
    sc7_igt_is_file "$at" || { echo "$at is not a regular file." >&2; return 1; }
    sc7_igt_root_only "$at" || return 1
    printf '%s\n' "$at"
}

# On a dpkg system, the file belongs to a package and still has the package's content.
sc7_igt_packaged() {
    local file="$1" line owners sums report package="" rc=0
    sc7_igt_has_dpkg || { echo "This system does not use dpkg: the package check of $file is skipped."; return 0; }
    owners="$(sc7_igt_dpkg /usr/bin/dpkg-query -S "$file" 2>/dev/null)" || owners=""
    while IFS= read -r line; do
        [[ "$line" != *"diversion "*": $file" ]] || { echo "$file is diverted (dpkg-divert), so its package cannot vouch for it." >&2; return 1; }
        [[ "$line" == *": $file" ]] || continue
        package="${line%": $file"}"
        package="${package%%,*}"
        break
    done <<<"$owners"
    [[ -n "$package" ]] || { echo "$file does not belong to any installed package." >&2; return 1; }
    # Without a recorded checksum dpkg --verify has nothing to compare and reports no difference.
    sums="$(sc7_igt_dpkg /usr/bin/dpkg-query --control-show "$package" md5sums 2>/dev/null)" || sums=""
    [[ $'\n'"$sums"$'\n' == *"  ${file#/}"$'\n'* ]] || { echo "The package $package has no checksum for $file, so it could not be verified." >&2; return 1; }
    report="$(sc7_igt_dpkg /usr/bin/dpkg --verify "$package" 2>/dev/null)" || rc=$?
    while IFS= read -r line; do
        [[ "$line" != *" $file" ]] || { echo "$file differs from the file in its package ($package)." >&2; return 1; }
    done <<<"$report"
    # A failure with a report is about other files of the package; without one, nothing was checked.
    [[ "$rc" == 0 || -n "$report" ]] || { echo "The package $package of $file could not be verified." >&2; return 1; }
}

# The program, its directories, its package and every tool that will run as root.
sc7_igt_validate() {
    local real tool
    sc7_igt_exists "$SC7_IGT_BIN" || { echo "$SC7_IGT_BIN is not installed (package intel-gpu-tools)." >&2; return 1; }
    real="$(sc7_igt_trusted "$SC7_IGT_BIN")" && sc7_igt_packaged "$real" || {
        echo "No sudo rule is written for $SC7_IGT_BIN." >&2
        return 1
    }
    for tool in "${SC7_IGT_TOOLS[@]}"; do
        sc7_igt_trusted "$tool" >/dev/null || { echo "The system tool $tool is not trusted: no sudo rule is written." >&2; return 1; }
    done
}

# ── Operations ─────────────────────────────────────────────────────────────

# Runs one root transaction. $1 is the operation; $2 is "ask" when a password may be asked on a
# terminal, "never" otherwise. SC7_IGT_RESULT receives the word it printed, or "unknown".
sc7_igt_run() {
    local op="$1" ask="$2" rule="" user output rc=0
    local flags=(-n)
    SC7_IGT_RESULT=unknown
    if [[ "$op" == install ]]; then
        rule="$(sc7_igt_rule)" && user="$(sc7_igt_user)" || return 14
    else
        # Nothing there, visible without sudo: no reason to use sudo or to ask for a password.
        if [[ "$(sc7_igt_look)" == absent ]]; then SC7_IGT_RESULT=absent; return 0; fi
        user="$(sc7_igt_id)" || return 13
    fi
    if ! sc7_igt_sudo -n true 2>/dev/null; then
        [[ "$ask" == ask ]] && sc7_igt_terminal || return 13
        echo "The intel_gpu_top sudo rule ($SC7_IGT_SUDOERS) can only be handled as root: sudo may ask for your password." >&2
        flags=()
    fi
    output="$(sc7_igt_sudo "${flags[@]}" /bin/sh -c "$SC7_IGT_ROOT_TXN" sc7-igt "$op" "$user" "$rule")" || rc=$?
    output="${output##*$'\n'}"
    case "$op:$rc:$output" in
        status:0:absent|status:10:canonical|status:11:legacy|status:12:foreign) ;;
        remove:0:absent|remove:0:removed|remove:12:foreign) ;;
        migrate:0:absent|migrate:0:removed|migrate:0:canonical|migrate:0:foreign) ;;
        install:0:installed|install:0:replaced|install:0:canonical|install:12:foreign) ;;
        # Not an answer of the root program: sudo refused, or the program failed (20 and above).
        *) (( rc >= 20 )) || rc=13; return "$rc" ;;
    esac
    SC7_IGT_RESULT="$output"
    return "$rc"
}

# A note for the uninstaller that this account asked for the rule. Information only: nothing is
# ever trusted because of it.
sc7_igt_marker() { printf '%s\n' "${XDG_CONFIG_HOME:-${HOME:-}/.config}/sc7-rack/intel-gpu-sudo.installed"; }
sc7_igt_marker_write() {
    local marker
    marker="$(sc7_igt_marker)"
    { mkdir -p "${marker%/*}" && printf 'installed: %(%Y-%m-%d %H:%M:%S %z)T\nfile: %s\nrule: %s\n' -1 "$SC7_IGT_SUDOERS" "$1" >"$marker"; } 2>/dev/null \
        || echo "NOTE: $marker could not be written; the rule itself is not affected." >&2
}
sc7_igt_marker_clear() { /usr/bin/rm -f -- "$(sc7_igt_marker)" 2>/dev/null || true; }

# After a failure: a rule that was there before may still be. Silent when there visibly is none.
sc7_igt_note_old_rule() {
    [[ "$(sc7_igt_look)" == absent ]] \
        || echo "NOTE: an old intel_gpu_top sudo rule may still be active; check it with: scripts/intel-gpu-sudo.sh status" >&2
}

sc7_igt_install() {
    local rule rc=0
    { sc7_igt_validate && rule="$(sc7_igt_rule)"; } || {
        # No new rule, but an old, unsafe one must not stay active because of this refusal.
        if sc7_igt_plausible; then
            sc7_igt_migrate ask || sc7_igt_note_old_rule
            [[ "$SC7_IGT_RESULT" != canonical ]] \
                || echo "WARNING: that rule stays active although the check above failed. Unless you trust $SC7_IGT_BIN, remove it with: scripts/intel-gpu-sudo.sh remove" >&2
        fi
        return 14
    }
    echo "Installing the sudo rule for intel_gpu_top (your password may be asked):"
    echo "  $rule"
    sc7_igt_run install ask || rc=$?
    case "$SC7_IGT_RESULT" in
        installed) echo "Sudo rule installed: $SC7_IGT_SUDOERS" ;;
        replaced)  echo "The old sudo rule was replaced: $SC7_IGT_SUDOERS" ;;
        canonical) echo "The sudo rule is already in place and was not changed: $SC7_IGT_SUDOERS" ;;
        foreign)
            echo "The sudo rule was NOT installed: $SC7_IGT_SUDOERS holds the rule of another account, and nothing was changed." >&2
            return "$rc" ;;
        *)
            [[ "$rc" != 13 ]] || echo "sudo could not be used (it needs your password on a terminal, or it refused)." >&2
            echo "The sudo rule was NOT installed (code $rc)." >&2
            sc7_igt_note_old_rule
            return "$rc" ;;
    esac
    sc7_igt_marker_write "$rule"
    sc7_igt_sudo -n -l "$SC7_IGT_BIN" >/dev/null 2>&1 \
        || echo "NOTE: sudo does not confirm the rule for this account; another sudo setting may override it (see: sudo -l)." >&2
}

# Claims a removal only when the root program has verified it (or nothing is there to remove).
sc7_igt_remove() {
    local rc=0
    sc7_igt_run remove ask || rc=$?
    case "$SC7_IGT_RESULT" in
        absent)  echo "There is no intel_gpu_top sudo rule: $SC7_IGT_SUDOERS" ;;
        removed) echo "Sudo rule removed: $SC7_IGT_SUDOERS" ;;
        foreign) echo "NOTE: that rule was left in place: only its own account, or an administrator, should remove it." >&2; return "$rc" ;;
        *)
            echo "NOTE: a sudo rule may remain at $SC7_IGT_SUDOERS." >&2
            echo "      Remove it with: sudo rm -f $SC7_IGT_SUDOERS $SC7_IGT_SUDOERS.new" >&2
            return "$rc" ;;
    esac
    sc7_igt_marker_clear
}

sc7_igt_status() {
    local rc=0
    sc7_igt_run status ask || rc=$?
    echo "$SC7_IGT_RESULT"
    [[ "$SC7_IGT_RESULT" != unknown ]] || rc=13
    return "$rc"
}

# Removes a legacy rule and nothing else. $1: "ask" or "never", as for sc7_igt_run.
sc7_igt_migrate() {
    local rc=0
    sc7_igt_run migrate "$1" || rc=$?
    case "$SC7_IGT_RESULT" in
        absent)    sc7_igt_marker_clear ;;
        canonical) echo "The intel_gpu_top sudo rule has the expected text and stays in place: $SC7_IGT_SUDOERS" ;;
        foreign)   echo "The intel_gpu_top sudo rule of another account was not touched: $SC7_IGT_SUDOERS" ;;
        removed)
            sc7_igt_marker_clear
            echo "An old, unsafe intel_gpu_top sudo rule was removed: $SC7_IGT_SUDOERS"
            echo "  To add the safe rule for the Intel GPU pane, run: ./install.sh --with-intel-gpu-sudo" ;;
        *)
            if (( rc >= 20 )); then
                echo "WARNING: the intel_gpu_top sudo rule could not be checked or removed (code $rc): $SC7_IGT_SUDOERS" >&2
            elif [[ "$1" == ask ]]; then
                echo "sudo could not be used, so the intel_gpu_top sudo rule was neither checked nor changed: $SC7_IGT_SUDOERS" >&2
            fi ;;
    esac
    return "$rc"
}

# ── Used by install.sh and uninstall.sh ────────────────────────────────────

# Is there any reason to think that a rule exists or is wanted? Without one (a machine with AMD or
# NVIDIA graphics only), sudo is never called for this feature. Earlier installers took the program
# from PATH, so the directories of PATH count as well; this decides nothing about trust.
sc7_igt_plausible() {
    local dir dirs
    if sc7_igt_exists "$(sc7_igt_marker)" || [[ "$(sc7_igt_look)" == present ]]; then return 0; fi
    IFS=: read -ra dirs <<<"/usr/bin:/usr/sbin:/usr/local/bin:/usr/local/sbin:${HOME:-}/bin:${HOME:-}/.local/bin:${PATH:-}"
    for dir in "${dirs[@]}"; do
        if [[ "$dir" == /* ]] && sc7_igt_exists "$dir/intel_gpu_top"; then return 0; fi
    done
    return 1
}

# install.sh without --with-intel-gpu-sudo: never writes a rule and never asks for a password.
# Fails only when the root program ran and could not finish, so a legacy rule may remain.
sc7_igt_without_opt_in() {
    local rc=0
    sc7_igt_plausible || return 0
    sc7_igt_migrate never || rc=$?
    if [[ "$SC7_IGT_RESULT" == absent ]] && sc7_igt_exists "$SC7_IGT_BIN"; then
        echo "intel_gpu_top is installed. The Intel GPU pane needs a sudo rule for it;"
        echo "  to add it, run: ./install.sh --with-intel-gpu-sudo   (see README, 'Intel GPU pane and sudo')"
    elif [[ "$rc" == 13 ]]; then
        echo "An intel_gpu_top sudo rule from an earlier installation may exist; check it with: scripts/intel-gpu-sudo.sh status"
        return 0
    fi
    return "$rc"
}

# uninstall.sh: prints one line for automation. Returns 3 when a rule remains, or may remain.
sc7_igt_uninstall() {
    local rule=unverified rc=0
    if ! sc7_igt_plausible; then
        rule=not-applicable
    else
        sc7_igt_remove || rc=$?
        case "$SC7_IGT_RESULT" in
            absent|removed) rule="$SC7_IGT_RESULT" ;;
            foreign) rule=left ;;
            *) if [[ "$rc" == 28 || "$(sc7_igt_look)" == present ]]; then rule=left; fi ;;
        esac
    fi
    echo "SC7_RACK_SUDO_RULE=$rule"
    [[ "$rule" != left && "$rule" != unverified ]] || return 3
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    set -uo pipefail
    [[ $# == 1 ]] || set -- usage
    case "$1" in
        install) sc7_igt_install ;;
        remove)  sc7_igt_remove ;;
        status)  sc7_igt_status ;;
        migrate) sc7_igt_migrate ask ;;
        rule)    sc7_igt_validate && sc7_igt_rule || exit 14 ;;
        *) echo "Usage: $0 install | remove | status | migrate | rule" >&2; exit 2 ;;
    esac
    exit $?
fi
