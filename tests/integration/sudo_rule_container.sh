#!/usr/bin/env bash
# The intel_gpu_top sudo rule with the real sudo, visudo, dpkg and intel_gpu_top.
#
# It changes accounts, packages and /etc/sudoers.d, so it runs as root INSIDE A DISPOSABLE
# CONTAINER and refuses to run anywhere else. Start it with tests/integration/run-container.sh.
set -uo pipefail

if [[ "${SC7_RACK_CONTAINER_TEST:-}" != 1 ]] || [[ ! -e /run/.containerenv && ! -e /.dockerenv ]] || (( EUID != 0 )); then
    echo "Refusing to run: this test is only for a disposable container (see run-container.sh)." >&2
    exit 2
fi

SOURCE="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SUDO_PACKAGE="${SC7_RACK_SUDO_PACKAGE:-sudo}"
RULE_FILE=/etc/sudoers.d/sc7-intel-gpu-top
BOOTSTRAP=/etc/sudoers.d/00-test-bootstrap
BIN=/usr/bin/intel_gpu_top
WORK=/root/sudo-rule-test
FAILED=0
PASSED=0

# ── Helpers ────────────────────────────────────────────────────────────────

section() { printf '\n== %s\n' "$*"; }
ok()  { PASSED=$((PASSED + 1)); printf 'ok      %s\n' "$*"; }
bad() { FAILED=$((FAILED + 1)); printf 'NOT OK  %s\n' "$*"; [[ ! -s "$WORK/out" ]] || sed 's/^/        | /' "$WORK/out"; }
# check TEXT COMMAND...: the command must succeed.
check() { local text="$1"; shift; if "$@" >"$WORK/check" 2>&1; then ok "$text"; else bad "$text"; fi; }
# expect CODE TEXT COMMAND...: the command must exit with exactly CODE; its output goes to $WORK/out.
expect() {
    local want="$1" text="$2" got=0
    shift 2
    "$@" >"$WORK/out" 2>&1 </dev/null || got=$?
    if [[ "$got" == "$want" ]]; then ok "$text (exit $got)"; else bad "$text (exit $got, expected $want)"; fi
}
printed() { grep -qE -- "$1" "$WORK/out"; }
as() { local user="$1"; shift; runuser -u "$user" -- env -i HOME="/home/$user" PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin "$@"; }
library() { local user="$1"; shift; as "$user" "/home/$user/sc7-rack/scripts/intel-gpu-sudo.sh" "$@"; }
canonical() { printf '%s ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top ""\n' "$1"; }
plant() { rm -f "$RULE_FILE"; cat >"$RULE_FILE"; chmod "${1:-0440}" "$RULE_FILE"; }
holds() { [[ "$(stat -c '%F %U:%G %a' "$RULE_FILE")" == "regular file root:root 440" ]] && canonical "$1" | cmp -s - "$RULE_FILE"; }
no_rule() { [[ ! -e "$RULE_FILE" && ! -L "$RULE_FILE" && ! -e "$RULE_FILE.new" && ! -L "$RULE_FILE.new" ]]; }
no_staged() { [[ ! -e "$RULE_FILE.new" ]]; }
config_valid() { visudo -c; }
marker() { [[ -f "/home/$1/.config/sc7-rack/intel-gpu-sudo.installed" ]]; }
no_marker() { ! marker "$1"; }
# The refusal must come from sudo itself, not from the program it would have started.
refused() {
    local text="$1" got=0
    shift
    "$@" >"$WORK/out" 2>&1 </dev/null || got=$?
    if (( got != 0 )) && printed "password is required|can't do that|not allowed|authentication (is )?required|may not run"; then
        ok "$text: refused by sudo"
    else
        bad "$text: not refused by sudo (exit $got)"
    fi
}

# Lets both accounts use sudo freely, so that the code under test can authenticate. It is always
# removed before anything is concluded about what the rule permits.
bootstrap_on() { printf '%s\n' 'alice ALL=(ALL:ALL) NOPASSWD: ALL' 'bob ALL=(ALL:ALL) NOPASSWD: ALL' >"$BOOTSTRAP"; chmod 0440 "$BOOTSTRAP"; }
bootstrap_off() { rm -f "$BOOTSTRAP"; }

# ── Preparation ────────────────────────────────────────────────────────────

mkdir -p "$WORK"
section "Preparation ($SUDO_PACKAGE)"
export DEBIAN_FRONTEND=noninteractive
{ apt-get update -q && apt-get install -y -q --no-install-recommends "$SUDO_PACKAGE" intel-gpu-tools python3 dash; } >"$WORK/apt" 2>&1 \
    || { tail -20 "$WORK/apt"; echo "The packages could not be installed." >&2; exit 1; }
# shellcheck source=/dev/null
echo "system:  $(. /etc/os-release; echo "$PRETTY_NAME")"
echo "sudo:    $(sudo --version | head -1) ($(readlink -f /usr/bin/sudo))"
echo "visudo:  $(readlink -f /usr/sbin/visudo)"
echo "program: $(dpkg-query -S "$BIN"), sudoers.d mode $(stat -c %a /etc/sudoers.d)"
# Some images ship /etc/sudoers with a mode that their own "visudo -c" rejects.
chmod 0440 /etc/sudoers
useradd -m -s /bin/bash alice
useradd -m -s /bin/bash bob
chmod 0755 /home/alice /home/bob

# Stand-ins for what the installer needs around the sudo rule: the desktop and the two builds.
for name in sway swaymsg cosmic-term cosmic-files cosmic-monitor htop xdg-open fuser pgrep make; do
    printf '#!/bin/sh\necho "cosmic-monitor 1.9.0"\n' >"/usr/local/bin/$name"
    chmod 0755 "/usr/local/bin/$name"
done
for user in alice bob; do
    clone="/home/$user/sc7-rack"
    mkdir -p "$clone/vendor/wlroots/build" "$clone/vendor/sway/build/sway" "$clone/bin" "$clone/bridge"
    for name in install.sh uninstall.sh scripts config settings desktop assets; do cp -r "$SOURCE/$name" "$clone/"; done
    touch "$clone/vendor/wlroots/build/libwlroots.so.12"
    for name in vendor/sway/build/sway/sway scripts/bootstrap-wlroots.sh scripts/bootstrap-sway.sh scripts/wlroots_build_deps.py \
            bin/sc7-rack bin/sc7-rack-settings bin/sc7-rack-open-host bin/sc7-rack-files bin/sc7-clipboard-bridge; do
        printf '#!/bin/sh\nexit 0\n' >"$clone/$name"
        chmod 0755 "$clone/$name"
    done
    chown -R "$user:$user" "$clone"
done
installer()   { local user="$1"; shift; as "$user" "/home/$user/sc7-rack/install.sh" "$@"; }
uninstaller() { local user="$1"; shift; as "$user" "/home/$user/sc7-rack/uninstall.sh" "$@"; }

check "the sudo configuration is valid before the test" config_valid
refused "an ordinary account" as alice sudo -n true

# ── 1. Opt-in installation ─────────────────────────────────────────────────

section "1. Opt-in installation and the effective policy"
expect 0 "status without a rule" library alice status
check "status says absent" printed '^absent$'
bootstrap_on
expect 0 "install for alice" library alice install
check "root:root 0440 and exactly the canonical text" holds alice
check "sudo confirmed the rule: no note about an override" eval '! printed NOTE'
check "the marker of alice was written" marker alice
expect 10 "status" library alice status
check "status says canonical" printed '^canonical$'
inode="$(stat -c %i "$RULE_FILE")"
expect 0 "a second install" library alice install
check "a second install leaves the file alone" test "$(stat -c %i "$RULE_FILE")" = "$inode"
bootstrap_off
check "the whole configuration is valid" config_valid
expect 0 "sudo lists the program for alice" as alice sudo -n -l "$BIN"
expect 1 "sudo does not list it with an argument" as alice sudo -n -l "$BIN" -h
refused "the program with an argument" as alice sudo -n "$BIN" -h
refused "another program" as alice sudo -n /usr/bin/id
refused "a shell" as alice sudo -n /bin/sh -c id
refused "another account as target" as alice sudo -n -u bob "$BIN"
refused "the program for bob" as bob sudo -n "$BIN"
as alice timeout 20 sudo -n "$BIN" >"$WORK/out" 2>&1 </dev/null
check "the real program is started by sudo" eval '! printed "^sudo:"'
cp -a "$BIN" "$WORK/program"
printf '#!/bin/sh\necho "uid=$(id -u) arguments=$#"\n' >"$BIN"
expect 0 "a stand-in at the same path" as alice sudo -n "$BIN"
check "it runs as root, without a password, without arguments" printed '^uid=0 arguments=0$'
restore_program() { rm -f "$BIN"; cp -a "$WORK/program" "$BIN"; }
restore_program
expect 13 "status when sudo needs a password and there is no terminal" library alice status
check "status says unknown" printed '^unknown$'

# ── 2. The installer without the option ────────────────────────────────────

section "2. install.sh"
bootstrap_on
rm -f "$RULE_FILE"
expect 0 "install.sh without the option" installer alice
check "no rule was written" no_rule
check "it says how to opt in" printed 'with-intel-gpu-sudo'
printf '{"kept": true}\n' >/home/alice/.config/sc7-rack/settings.json
expect 0 "install.sh with the option" installer alice --with-intel-gpu-sudo
check "the canonical rule was written" holds alice
expect 0 "install.sh without the option, canonical rule present" installer alice
check "the canonical rule stays" holds alice
check "the user's settings stay" grep -qx '{"kept": true}' /home/alice/.config/sc7-rack/settings.json
expect 2 "an unknown option" installer alice --nope
rm -f "$RULE_FILE" /home/alice/.config/sc7-rack/intel-gpu-sudo.installed

# No Intel tooling: a recording stand-in for /usr/bin/sudo must never be called.
mv "$BIN" "$WORK/hidden-program"
mv /usr/bin/sudo /usr/bin/sudo.real
printf '#!/bin/sh\necho called >>/tmp/sudo-was-called\nexit 1\n' >/usr/bin/sudo
chmod 0755 /usr/bin/sudo
expect 0 "install.sh on a machine without Intel tooling" installer alice
check "it prints nothing about a sudo rule" eval '! printed "[Ss]udo rule|SUDO_RULE|needs a sudo"'
expect 0 "uninstall.sh on a machine without Intel tooling" uninstaller alice
check "it reports not-applicable" printed '^SC7_RACK_SUDO_RULE=not-applicable$'
check "sudo was never called" test ! -e /tmp/sudo-was-called
mv -f /usr/bin/sudo.real /usr/bin/sudo
mv "$WORK/hidden-program" "$BIN"

# ── 3. Trust chain ─────────────────────────────────────────────────────────

section "3. Trust chain"
rejects() { # TEXT REASON
    expect 14 "$1" library alice install
    check "  reason: $2" printed "$2"
    check "  no rule was written" no_rule
}
chmod g+w "$BIN"
rejects "a program writable by its group" "/usr/bin/intel_gpu_top is writable by group or others"
restore_program
chmod g+w /usr/bin
rejects "a directory writable by its group" "/usr/bin is writable by group or others"
chmod g-w /usr/bin
chown alice "$BIN"
rejects "a program owned by a user" "is not owned by root"
restore_program
printf '#!/bin/sh\nid\n' >"$BIN"
rejects "a program that differs from its package" "differs from the file in its package"
restore_program
for by in "--package other" --local; do
    # shellcheck disable=SC2086
    dpkg-divert $by --rename --add "$BIN" >/dev/null
    printf '#!/bin/sh\nid\n' >"$BIN"; chmod 0755 "$BIN"
    rejects "a program put in place of a diverted package file ($by)" "is diverted"
    # shellcheck disable=SC2086
    rm -f "$BIN"; dpkg-divert $by --rename --remove "$BIN" >/dev/null
done
package="$(dpkg-query -S "$BIN")"  # its name differs between releases
sums="$(dpkg-query --control-path "${package%%:*}" md5sums)"
mv "$sums" "$WORK/md5sums"
rejects "a program whose package has no checksums" "has no checksum for /usr/bin/intel_gpu_top"
mv "$WORK/md5sums" "$sums"
canonical alice | plant
chown alice "$BIN"
expect 14 "an untrusted program under an existing rule" library alice install
check "it warns that the rule stays active" printed 'stays active although the check above failed'
check "it does not call the rule correct" eval '! printed "is correct"'
check "the rule itself is untouched" holds alice
rm -f "$RULE_FILE"
restore_program
install -d -o alice -g alice /home/alice/bin
printf '#!/bin/sh\necho "mine uid=$(id -u)"\n' >/home/alice/bin/intel_gpu_top
chown alice:alice /home/alice/bin/intel_gpu_top
chmod 0755 /home/alice/bin/intel_gpu_top
rm -f "$BIN"; ln -s /home/alice/bin/intel_gpu_top "$BIN"
rejects "a link into a home directory" "/home/alice is not owned by root"
cp -a "$WORK/program" /usr/libexec/program
ln -s /usr/libexec/program /home/alice/bin/hop
rm -f "$BIN"; ln -s /home/alice/bin/hop "$BIN"
rejects "a link through a home directory to a system file" "/home/alice is not owned by root"
rm -f "$BIN"; ln -s /usr/libexec/program "$BIN"
rejects "a program of no package" "does not belong to any installed package"
rm -f /usr/libexec/program /home/alice/bin/hop
restore_program
visudo_file="$(readlink -f /usr/sbin/visudo)"
chmod g+w "$visudo_file"
rejects "a visudo writable by its group" "$visudo_file is writable by group or others"
chmod g-w "$visudo_file"
expect 0 "the restored system is accepted" library alice install
rm -f "$RULE_FILE"

# ── 4. Legacy and foreign rules ────────────────────────────────────────────

section "4. Legacy and foreign rules"
legacy='alice ALL=(root) NOPASSWD: /home/alice/bin/intel_gpu_top ""'
plant <<<"$legacy"
bootstrap_off
expect 0 "the legacy rule is a real hole: alice's own file" as alice sudo -n /home/alice/bin/intel_gpu_top
check "it runs as root" printed '^mine uid=0$'
expect 0 "install.sh without the option when sudo needs a password" installer alice
check "it says how to check, and did not remove anything" eval 'printed "intel-gpu-sudo.sh status" && [[ -e $RULE_FILE ]]'
expect 3 "install.sh with the option when sudo needs a password" installer alice --with-intel-gpu-sudo
check "it says that the old rule may still be active" eval 'printed "may still be active" && [[ -e $RULE_FILE ]]'
expect 13 "migrate when sudo needs a password" library alice migrate
check "it says that nothing was checked or changed" printed 'neither checked nor changed'
bootstrap_on
expect 11 "status" library alice status
check "status says legacy" printed '^legacy$'
check "and names the program" printed 'names /home/alice/bin/intel_gpu_top'
expect 0 "install.sh without the option" installer alice
check "the legacy rule was removed" no_rule
check "it says so" printed 'old, unsafe intel_gpu_top sudo rule was removed'
bootstrap_off
refused "alice's own file afterwards" as alice sudo -n /home/alice/bin/intel_gpu_top
bootstrap_on
plant <<<"$legacy"
expect 0 "install.sh with the option" installer alice --with-intel-gpu-sudo
check "the legacy rule was replaced" holds alice
# The new rule is refused (no system program): the old one must not stay active because of that.
mv "$BIN" "$WORK/hidden-program"
plant <<<"$legacy"
bootstrap_off
expect 3 "install.sh with the option, refused, when sudo needs a password" installer alice --with-intel-gpu-sudo
check "it says that the old rule may still be active" printed 'may still be active'
bootstrap_on
expect 3 "install.sh with the option, refused" installer alice --with-intel-gpu-sudo
check "it says that the program is not installed" printed '/usr/bin/intel_gpu_top is not installed'
check "it says that the old rule was removed" printed 'old, unsafe intel_gpu_top sudo rule was removed'
check "the legacy rule was removed and none was written" no_rule
bootstrap_off
refused "alice's own file afterwards" as alice sudo -n /home/alice/bin/intel_gpu_top
bootstrap_on
canonical bob | plant
expect 14 "a refused install with the rule of bob" library alice install
check "the rule of bob is untouched" holds bob
mv "$WORK/hidden-program" "$BIN"
plant <<<"$legacy"
expect 0 "migrate" library alice migrate
check "the legacy rule was removed" no_rule
canonical alice | plant 0644
expect 11 "the right text with the wrong mode" library alice status
{ canonical alice; echo 'alice ALL=(ALL) NOPASSWD: ALL'; } | plant
expect 11 "the right text with an extra line" library alice status
canonical bob | plant
expect 12 "alice's status with the rule of bob" library alice status
check "status says foreign" printed '^foreign$'
expect 12 "alice's install" library alice install
expect 3 "alice's install.sh with the option" installer alice --with-intel-gpu-sudo
expect 0 "alice's install.sh without the option" installer alice
expect 0 "alice's migrate" library alice migrate
expect 12 "alice's remove" library alice remove
expect 3 "alice's uninstall.sh" uninstaller alice
check "it reports left" printed '^SC7_RACK_SUDO_RULE=left$'
check "the rule of bob is untouched" holds bob
rm -f "$RULE_FILE"

# ── 5. Concurrency ─────────────────────────────────────────────────────────

section "5. Parallel installs and removals"
rm -f "$WORK/stop" "$WORK/samples" "$WORK/broken" "$WORK/vanished"
# sudo and visudo list the directory first and then open each file, without any lock. When a file is
# removed in between, by whatever means, visudo of sudo-rs reports that it cannot open it (sudo itself
# prints that and goes on). True only if the report $1 says this about the rule and nothing else.
only_vanished() {
    grep -qF "cannot open sudoers file '$RULE_FILE'" <<<"$1" \
        && ! grep -vqE "^/etc/sudoers:[0-9:]+ syntax error: cannot open sudoers file '$RULE_FILE'\$|^@includedir /etc/sudoers\.d\$|^ *\^~+\$|^visudo: invalid sudoers file\$" <<<"$1"
}
(
    while [[ ! -e "$WORK/stop" ]]; do
        text="$(cat "$RULE_FILE" 2>/dev/null)"
        case "$text" in ''|"$(canonical alice)"|"$(canonical bob)") ;; *) printf 'content: %s\n' "$text" >>"$WORK/broken" ;; esac
        if ! report="$(visudo -c 2>&1)"; then
            # Between two transactions, that is under their lock, the configuration must be valid.
            if only_vanished "$report" && flock -s /etc/sudoers.d visudo -c >/dev/null 2>&1; then
                echo x >>"$WORK/vanished"
            else
                printf 'visudo: %s\n' "$report" >>"$WORK/broken"
            fi
        fi
        echo x >>"$WORK/samples"
    done
) &
sampler=$!
: >"$WORK/codes"
for round in 1 2 3; do
    jobs=()
    for _ in 1 2 3 4 5; do
        for user in alice bob; do
            for operation in install remove; do
                ( code=0; library "$user" "$operation" >/dev/null 2>&1 </dev/null || code=$?; echo "$operation $code" >>"$WORK/codes" ) &
                jobs+=($!)
            done
        done
    done
    wait "${jobs[@]}"
    check "round $round: 20 operations end without a staged file" no_staged
    check "round $round: the end state is absent or canonical" eval 'no_rule || holds alice || holds bob'
done
# The checks before the root program take most of the time above. Without them the transactions meet
# much more often: 10 processes install 10 times each while 10 others remove until those are done,
# all through the real sudo.
: >"$WORK/storm"
storm() { # ACCOUNT OPERATION
    as "$1" bash -c '. "$1"; turn=0
        until if [[ "$2" == install ]]; then (( turn++ == 10 )); else [[ -e /tmp/installs-done ]]; fi; do
            code=0; sc7_igt_run "$2" never || code=$?; echo "$2 $SC7_IGT_RESULT $code"
        done' - "/home/$1/sc7-rack/scripts/intel-gpu-sudo.sh" "$2" >>"$WORK/storm" 2>/dev/null </dev/null
}
installers=() removers=()
for _ in 1 2 3 4 5; do
    for user in alice bob; do
        storm "$user" remove & removers+=($!)
        storm "$user" install & installers+=($!)
    done
done
wait "${installers[@]}"
touch /tmp/installs-done
wait "${removers[@]}"
check "the transactions end without a staged file" no_staged
check "their end state is absent or canonical" eval 'no_rule || holds alice || holds bob'
touch "$WORK/stop"
wait "$sampler"
sort "$WORK/storm" | uniq -c | sed 's/^/        /'
check "every transaction ended with 0 or 12" eval '[[ $(grep -c "^install" "$WORK/storm") == 100 ]] && ! grep -vqE " (0|12)$" "$WORK/storm"'
check "installs and removals really alternated" eval '(( $(grep -c "^install installed 0" "$WORK/storm") >= 3 && $(grep -c "^remove removed 0" "$WORK/storm") >= 3 ))'
sort "$WORK/codes" | uniq -c | sed 's/^/        /'
check "every operation ended with 0 or 12 (the rule of the other account)" eval '[[ $(wc -l <"$WORK/codes") == 60 ]] && ! grep -vqE " (0|12)$" "$WORK/codes"'
cp "$WORK/broken" "$WORK/out" 2>/dev/null || : >"$WORK/out"
check "$(wc -l <"$WORK/samples") samples: only valid rules, and visudo -c never found an invalid one" test ! -e "$WORK/broken"
[[ ! -e "$WORK/vanished" ]] || echo "        in $(wc -l <"$WORK/vanished") of them the rule was removed while visudo was reading the directory"
: >"$WORK/out"
rm -f "$RULE_FILE"

# ── 6. Removal ─────────────────────────────────────────────────────────────

section "6. Uninstallation"
expect 0 "install" library alice install
expect 0 "uninstall.sh" uninstaller alice
check "it reports removed" printed '^SC7_RACK_SUDO_RULE=removed$'
check "the rule is gone" no_rule
check "the marker is gone" no_marker alice
expect 0 "uninstall.sh again" uninstaller alice
check "it reports absent" printed '^SC7_RACK_SUDO_RULE=absent$'
expect 0 "install again" library alice install
bootstrap_off
expect 3 "uninstall.sh when sudo needs a password and there is no terminal" uninstaller alice --purge
check "it reports left" printed '^SC7_RACK_SUDO_RULE=left$'
check "it does not claim success" eval '! printed "✓"'
check "the marker is kept" marker alice
chmod 0750 /etc/sudoers.d
expect 3 "the same when the directory cannot be searched" uninstaller alice
check "it reports unverified" printed '^SC7_RACK_SUDO_RULE=unverified$'
chmod 0755 /etc/sudoers.d
mv /usr/bin/sudo /usr/bin/sudo.away
expect 3 "uninstall.sh without any sudo program" uninstaller alice
check "it reports left" printed '^SC7_RACK_SUDO_RULE=left$'
mv /usr/bin/sudo.away /usr/bin/sudo
check "the rule is still there, as reported" holds alice
bootstrap_on
expect 0 "uninstall.sh once sudo works" uninstaller alice
check "it reports removed" printed '^SC7_RACK_SUDO_RULE=removed$'
check "the rule and the marker are gone" eval 'no_rule && no_marker alice'

# With a password, on a terminal: asked once, explained first.
bootstrap_off
password="$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
printf 'alice:%s\n' "$password" | chpasswd
usermod -aG sudo alice
on_terminal() { { sleep 3; printf '%s\n' "$password"; sleep 3; } | as alice script -qec "/home/alice/sc7-rack/scripts/intel-gpu-sudo.sh $1" /dev/null >"$WORK/out" 2>&1; }
on_terminal install
check "install on a terminal asks for the password" printed 'may ask for your password'
check "and writes the rule" holds alice
as alice sudo -k
on_terminal remove
check "remove on a terminal removes the rule" no_rule
gpasswd -d alice sudo >/dev/null
as alice sudo -K

# ── 7. The root program against visudo, a lock and a kill ──────────────────

section "7. Rejected, blocked and killed transactions"
# The test changes a copy of the text of the root program; the production code has no such switch.
program="$(bash -c '. "$1"; printf %s "$SC7_IGT_ROOT_TXN"' - "$SOURCE/scripts/intel-gpu-sudo.sh")"
check "the root program is valid for dash" dash -n -c "$program"
transaction() { sh -c "$1" sc7-igt install alice "$2"; }
broken="${program//NOPASSWD:/NOPASSWDX:}"
broken_rule='alice ALL=(root) NOPASSWDX: /usr/bin/intel_gpu_top ""'
expect 25 "a rule that visudo rejects" transaction "$broken" "$broken_rule"
check "nothing became active and nothing is left" no_rule
plant <<<"$legacy"
expect 25 "the same over an existing rule" transaction "$broken" "$broken_rule"
check "the existing rule did not change" eval '[[ "$(cat $RULE_FILE)" == "$legacy" ]] && no_staged'
rm -f "$RULE_FILE"
expect 22 "production code refuses any other rule" transaction "$program" 'alice ALL=(ALL) NOPASSWD: ALL'
flock -x /etc/sudoers.d sleep 4 & holder=$!
sleep 0.5
expect 21 "a lock held by another process" transaction "${program//-w 30/-w 1}" "$(canonical alice)"
wait "$holder"
check "nothing was written" no_rule
expect 137 "a transaction killed after staging" transaction "${program//\/usr\/sbin\/visudo -cf/kill -9 \$\$; :}" "$(canonical alice)"
check "it left a staged file" test -e "$RULE_FILE.new"
check "the configuration is valid" config_valid
refused "the staged rule grants nothing" as alice sudo -n "$BIN"
bootstrap_on
expect 11 "status reports it" library alice status
expect 0 "migrate" library alice migrate
check "the staged file is gone" no_rule
chmod 0775 /etc/sudoers.d
expect 20 "a sudoers directory writable by its group" library alice install
chmod 0755 /etc/sudoers.d
check "nothing was written" no_rule
bootstrap_off
check "the whole configuration is valid at the end" config_valid

printf '\n%s passed, %s failed (%s)\n' "$PASSED" "$FAILED" "$(sudo --version | head -1)"
(( FAILED == 0 ))
