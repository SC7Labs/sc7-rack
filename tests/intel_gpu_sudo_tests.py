#!/usr/bin/env python3
"""The intel_gpu_top sudo rule: scripts/intel-gpu-sudo.sh and its use by the installer scripts.

Nothing here uses the real sudo, visudo or /etc/sudoers.d. The root program is the library's own
text, run by the system's sh; only its two constants that name the directory and its owner (and,
where a test says so, one tool) are replaced, so that it works in a scratch directory. The library
is sourced in bash with stand-ins for its system helpers. The same code is run with the real sudo
and visudo in a container by tests/integration/run-container.sh.
"""
import fcntl
import os
import re
import shlex
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "scripts" / "intel-gpu-sudo.sh"
SH = shutil.which("dash") or "/bin/sh"
USER = "rackuser"
OWNER = f"{os.getuid()}:{os.getgid()}"


def canonical(user=USER):
    return f'{user} ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top ""'


ROOT_PROGRAM = subprocess.run(["bash", "-c", f'. "{LIB}"; printf %s "$SC7_IGT_ROOT_TXN"'],
                              capture_output=True, text=True, check=True).stdout


def replaced(text, old, new):
    if old not in text:
        raise AssertionError(f"the root program no longer contains {old!r}")
    return text.replace(old, new)


class Scratch(unittest.TestCase):
    """A scratch sudoers directory and the root program adapted to it."""

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="sc7-igt-")
        self.addCleanup(temporary.cleanup)
        self.tmp = Path(temporary.name)
        self.dir = self.tmp / "sudoers.d"
        self.dir.mkdir(mode=0o755)
        self.dir.chmod(0o755)
        self.rule = self.dir / "sc7-intel-gpu-top"
        self.staged = self.dir / "sc7-intel-gpu-top.new"

    def program(self, **tools):
        text = replaced(ROOT_PROGRAM, "\ndir=/etc/sudoers.d\n", f"\ndir={self.dir}\n")
        text = replaced(text, "\nown=0:0\n", f"\nown={OWNER}\n")
        tools.setdefault("visudo", "/bin/true")
        for name, stand_in in tools.items():
            path = "/usr/sbin/visudo" if name == "visudo" else f"/usr/bin/{name}"
            text = replaced(text, path + " ", stand_in + " ")
        return text

    def txn(self, op, user=USER, rule=None, text=None, **kw):
        return subprocess.run([SH, "-c", text or self.program(), "sc7-igt", op, user,
                               canonical(user) if rule is None else rule],
                              capture_output=True, text=True, timeout=60, **kw)

    def plant(self, content, mode=0o440, path=None):
        path = path or self.rule
        path.unlink(missing_ok=True)
        path.write_text(content)
        path.chmod(mode)

    def content(self):
        return self.rule.read_text() if self.rule.exists() else None

    def assert_result(self, done, code, word):
        self.assertEqual((done.returncode, done.stdout.strip()), (code, word), done.stderr)


class RootProgram(Scratch):
    def test_is_posix_sh_and_uses_absolute_tools_only(self):
        for shell in {SH, "/bin/sh"}:
            self.assertEqual(subprocess.run([shell, "-n"], input=ROOT_PROGRAM, text=True).returncode, 0)
        for tool in ("flock", "stat", "cat", "chown", "chmod", "mv", "rm", "visudo"):
            for line in ROOT_PROGRAM.splitlines():
                self.assertNotRegex(line, rf"(^|[|;&(]|\$\()\s*{tool}\s+[-\"$]", "called without its path")
        used = set(re.findall(r"/usr/s?bin/\w+", ROOT_PROGRAM)) - {"/usr/bin/intel_gpu_top"}
        listed = re.search(r"SC7_IGT_TOOLS=\((.*?)\)", LIB.read_text(), re.S).group(1).split()
        self.assertEqual(used | {"/bin/sh", "/usr/bin/sudo"}, set(listed), "every tool must be in the trust check")

    def test_environment_cannot_redirect_anything(self):
        hostile = {name: "/tmp/elsewhere" for name in (
            "dir", "own", "prog", "final", "staged", "SC7_IGT_SUDOERS", "SC7_IGT_BIN", "SC7_IGT_ROOT_TXN", "SC7_IGT_TOOLS")}
        done = subprocess.run(
            ["bash", "-c", f'. "{LIB}"; printf "%s|%s|%s" "$SC7_IGT_SUDOERS" "$SC7_IGT_BIN" "$SC7_IGT_ROOT_TXN"'],
            env={**os.environ, **hostile}, capture_output=True, text=True)
        self.assertEqual(done.stdout, f"/etc/sudoers.d/sc7-intel-gpu-top|/usr/bin/intel_gpu_top|{ROOT_PROGRAM}")
        self.assert_result(self.txn("install", env={**os.environ, **hostile}), 0, "installed")
        self.assertEqual(self.content(), canonical() + "\n")

    def test_install_status_remove(self):
        self.assert_result(self.txn("status"), 0, "absent")
        self.assert_result(self.txn("install"), 0, "installed")
        self.assertEqual(self.content(), canonical() + "\n")
        self.assertEqual(self.rule.stat().st_mode & 0o7777, 0o440)
        self.assertEqual(list(self.dir.iterdir()), [self.rule])
        self.assert_result(self.txn("status"), 10, "canonical")
        inode = self.rule.stat().st_ino
        self.assert_result(self.txn("install"), 0, "canonical")
        self.assertEqual(self.rule.stat().st_ino, inode, "a canonical rule is left alone")
        self.assert_result(self.txn("remove"), 0, "removed")
        self.assertEqual(list(self.dir.iterdir()), [])
        self.assert_result(self.txn("remove"), 0, "absent")

    def test_everything_else_is_legacy(self):
        good = canonical() + "\n"
        cases = {
            "another path": f'{USER} ALL=(root) NOPASSWD: /home/{USER}/bin/intel_gpu_top ""\n',
            "arguments allowed": f"{USER} ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top\n",
            "extra line": good + f"{USER} ALL=(ALL) NOPASSWD: ALL\n",
            "extra blank line": good + "\n",
            "no newline": good.rstrip("\n"),
            "carriage return": good.replace("\n", "\r\n"),
            "NUL byte": good.rstrip("\n") + "\0\n",
            "two spaces": good.replace(" ALL", "  ALL"),
            "empty": "",
            "sudoers keyword as account": canonical("ALL") + "\n",
            "root": canonical("root") + "\n",
            "group": canonical("%sudo") + "\n",
        }
        for name, text in cases.items():
            with self.subTest(name):
                self.plant(text)
                self.assert_result(self.txn("status"), 11, "legacy")
        self.plant(good, mode=0o644)
        done = self.txn("status")
        self.assert_result(done, 11, "legacy")
        self.assertIn("owner or mode", done.stderr)
        self.rule.unlink()
        self.rule.symlink_to("/etc/passwd")
        self.assert_result(self.txn("status"), 11, "legacy")
        self.rule.unlink()
        self.plant("anything", path=self.staged)
        self.assert_result(self.txn("status"), 11, "legacy")

    def test_wrong_owner_is_legacy(self):
        self.plant(canonical() + "\n")
        text = replaced(self.program(), f'= "$own 440" ]', '= "4242:4242 440" ]')
        self.assert_result(self.txn("status", text=text), 11, "legacy")

    def test_legacy_is_replaced_and_its_program_is_named(self):
        self.plant(f'{USER} ALL=(root) NOPASSWD: /home/{USER}/bin/intel_gpu_top ""\n')
        done = self.txn("install")
        self.assert_result(done, 0, "replaced")
        self.assertIn(f"names /home/{USER}/bin/intel_gpu_top", done.stderr)
        self.assertEqual(self.content(), canonical() + "\n")

    def test_the_old_content_cannot_write_to_the_terminal(self):
        self.plant(f"{USER} ALL=(root) NOPASSWD: /home/\x1b]0;x\x07/intel_gpu_top\n")
        done = self.txn("status")
        self.assert_result(done, 11, "legacy")
        self.assertNotIn("\x1b", done.stderr + done.stdout)

    def test_foreign_is_never_changed(self):
        theirs = canonical("otheruser") + "\n"
        for leftover in (False, True):
            self.plant(theirs)
            if leftover:
                self.plant("partial", path=self.staged)
            before = self.rule.stat()
            for op, code, word in (("install", 12, "foreign"), ("remove", 12, "foreign"), ("migrate", 0, "foreign")):
                done = self.txn(op)
                self.assert_result(done, code, word)
                self.assertIn("otheruser", done.stderr)
                self.assertEqual(self.content(), theirs)
                self.assertEqual(self.rule.stat().st_ino, before.st_ino)
        self.assertFalse(self.staged.exists(), "migrate removes the leftover staged file")
        self.assert_result(self.txn("status"), 12, "foreign")

    def test_migrate_removes_only_what_is_unsafe(self):
        self.assert_result(self.txn("migrate"), 0, "absent")
        self.plant(canonical() + "\n")
        self.plant("partial", path=self.staged)
        self.assert_result(self.txn("migrate"), 0, "canonical")
        self.assertEqual(list(self.dir.iterdir()), [self.rule])
        self.plant("john.doe ALL=(root) NOPASSWD: /opt/x/intel_gpu_top \"\"\n")
        self.assert_result(self.txn("migrate", user="john.doe"), 0, "removed")
        self.assertEqual(list(self.dir.iterdir()), [])

    def test_only_the_canonical_rule_is_accepted(self):
        for user, rule in ((USER, f"{USER} ALL=(ALL) NOPASSWD: ALL"), (USER, canonical("otheruser")),
                           (USER, canonical() + "\nx ALL=(ALL) ALL"), ("root", None), ("a,b", None), ("", None), ("ALL", None)):
            self.assertEqual(self.txn("install", user=user, rule=rule).returncode, 22, (user, rule))
        self.assertEqual(self.txn("nonsense").returncode, 22)
        self.assertEqual(subprocess.run([SH, "-c", self.program(), "sc7-igt", "install"], capture_output=True).returncode, 22)
        self.assertEqual(list(self.dir.iterdir()), [])

    def test_a_failure_at_any_step_changes_nothing(self):
        spoil = self.tmp / "spoil"  # stands in for chmod, then changes the staged file
        spoil.write_text('/usr/bin/chmod "$@"; /usr/bin/chmod 0640 "$3"; echo "x ALL=(ALL) ALL" >>"$3"; /usr/bin/chmod 0440 "$3"\n')
        steps = {
            "chown": (self.program(chown="/bin/false"), 23),
            "chmod": (self.program(chmod="/bin/false"), 23),
            "write": (replaced(self.program(), 'printf "%s\\n" "$rule" >"$staged"', 'printf "%s\\n" "$rule" >/dev/full'), 23),
            "read back": (self.program(chmod=f"/bin/sh {spoil}"), 24),
            "visudo": (self.program(visudo="/bin/false"), 25),
            "rename": (self.program(mv="/bin/false"), 26),
        }
        legacy = f"{USER} ALL=(root) NOPASSWD: /opt/intel_gpu_top\n"
        for before in (None, legacy):
            for name, (text, code) in steps.items():
                with self.subTest(step=name, before=before):
                    if before:
                        self.plant(before)
                    done = self.txn("install", text=text)
                    self.assertEqual((done.returncode, done.stdout), (code, ""), done.stderr)
                    self.assertEqual(self.content(), before)
                    self.assertFalse(self.staged.exists())

    def test_a_rule_that_fails_its_final_check_is_removed(self):
        spoil = self.tmp / "spoil"
        spoil.write_text('/usr/bin/mv "$@"; /usr/bin/chmod 0644 "$4"\n')
        done = self.txn("install", text=self.program(mv=f"/bin/sh {spoil}"))
        self.assertEqual(done.returncode, 27, done.stderr)
        self.assertEqual(list(self.dir.iterdir()), [])

    def test_interruption_leaves_no_staged_file(self):
        for signal in ("HUP", "INT", "TERM"):
            stub = self.tmp / "visudo"
            stub.write_text(f"test -e {self.staged} && kill -{signal} $PPID\n")
            done = self.txn("install", text=self.program(visudo=f"/bin/sh {stub}"))
            self.assertEqual(done.returncode, 29, (signal, done.stderr))
            self.assertEqual(list(self.dir.iterdir()), [], signal)

    def test_removal_is_verified(self):
        for op in ("remove", "migrate"):
            self.plant("legacy")
            done = self.txn(op, text=self.program(rm="/bin/true"))
            self.assertEqual((done.returncode, done.stdout), (28, ""), done.stderr)
            self.assertIn("could not be removed", done.stderr)

    def test_an_unsafe_directory_is_refused(self):
        for mode in (0o775, 0o757, 0o1777):
            self.dir.chmod(mode)
            for op in ("status", "install", "remove", "migrate"):
                self.assertEqual(self.txn(op).returncode, 20, (oct(mode), op))
        self.dir.chmod(0o755)
        text = replaced(self.program(), f"\nown={OWNER}\n", "\nown=4242:4242\n")
        self.assertEqual(self.txn("install", text=text).returncode, 20)
        real = self.tmp / "real"
        self.dir.rename(real)
        self.dir.symlink_to(real)
        self.assertEqual(self.txn("install").returncode, 20)
        self.dir.unlink()
        self.assertEqual(self.txn("install").returncode, 20)
        self.assertEqual(list(real.iterdir()), [])


class Locking(Scratch):
    def lock(self):
        handle = os.open(self.dir, os.O_RDONLY)
        self.addCleanup(os.close, handle)
        fcntl.flock(handle, fcntl.LOCK_EX)
        return handle

    def test_a_held_lock_is_a_distinct_failure(self):
        self.lock()
        text = replaced(self.program(), "-w 30 9", "-w 0.2 9")
        for op in ("status", "install", "remove", "migrate"):
            self.assertEqual(self.txn(op, text=text).returncode, 21, op)
        self.assertEqual(list(self.dir.iterdir()), [])

    def test_the_lock_is_taken_before_the_first_read(self):
        handle = self.lock()
        waiting = subprocess.Popen([SH, "-c", self.program(), "sc7-igt", "install", USER, canonical()],
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        time.sleep(0.4)
        self.assertIsNone(waiting.poll())
        self.plant(canonical("otheruser") + "\n")
        fcntl.flock(handle, fcntl.LOCK_UN)
        out, err = waiting.communicate(timeout=30)
        self.assertEqual((waiting.returncode, out.strip()), (12, "foreign"), err)

    def test_the_lock_is_held_while_the_rule_is_checked_and_renamed(self):
        free = self.tmp / "free"
        probe = self.tmp / "probe"
        probe.write_text(f'/usr/bin/flock -x -n {self.dir} /usr/bin/touch {free}\nif [ "$1" = -fT ]; then exec /usr/bin/mv "$@"; fi\n'
                         f'if [ "$1" = -cf ]; then exit 0; fi\n')
        done = self.txn("install", text=self.program(visudo=f"/bin/sh {probe}", mv=f"/bin/sh {probe}"))
        self.assert_result(done, 0, "installed")
        self.assertFalse(free.exists())

    def test_parallel_installs_and_removals_end_in_a_valid_state(self):
        users = (USER, "otheruser")
        jobs = [subprocess.Popen([SH, "-c", self.program(), "sc7-igt", op, user, canonical(user)],
                                 stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
                for _ in range(5) for user in users for op in ("install", "remove")]
        allowed = {None, *(canonical(user) + "\n" for user in users)}
        while any(job.poll() is None for job in jobs):
            try:
                seen = self.rule.read_text()
            except FileNotFoundError:
                seen = None
            self.assertIn(seen, allowed)
        for job in jobs:
            job.communicate()
            self.assertIn(job.returncode, (0, 12))
        self.assertFalse(self.staged.exists())
        self.assertIn(self.content(), allowed)


class UserSide(Scratch):
    """Runs the library with the root program working in the scratch directory instead of under sudo."""

    def run_library(self, body, *, user=USER, sudo="ready", terminal=False, trusted=True, tooling=True,
                    look=None, home=None, extra="", program=None):
        """sudo: "ready" (no password needed), "password" (works only when it may ask) or "refused"."""
        log = self.tmp / "calls"
        log.unlink(missing_ok=True)
        text = self.tmp / "program"
        text.write_text(program or self.program())
        self.home = home or self.tmp / "home"
        self.home.mkdir(exist_ok=True)
        script = f"""
source "{LIB}"
SC7_IGT_SUDOERS={self.rule}
SC7_IGT_ROOT_TXN="$(cat {text})"$'\\n'
sc7_igt_id() {{ echo {shlex.quote(user)}; }}
sc7_igt_exists() {{
    case "$1" in */intel_gpu_top) {'[[ "$1" == /usr/bin/* ]]' if tooling else 'false'} ;; *) [[ -e "$1" || -L "$1" ]] ;; esac
}}
sc7_igt_terminal() {{ {'true' if terminal else 'false'}; }}
{'sc7_igt_validate() { true; }' if trusted else 'sc7_igt_validate() { echo "not trusted" >&2; return 1; }'}
{f'sc7_igt_look() {{ echo {look}; }}' if look else ''}
sc7_igt_sudo() {{
    {{ printf 'sudo'; printf ' [%s]' "$@"; echo; }} | tr '\\n' '~' | sed 's/~$/\\n/' >>{log}
    local never=no
    if [[ "$1" == -n ]]; then never=yes; shift; fi
    case {sudo}:$never in ready:*|password:no) ;; *) echo "sudo: a password is required" >&2; return 1 ;; esac
    case "$1" in true) ;; -l) ;; /bin/sh) "$@" ;; *) echo "unexpected sudo call" >&2; return 99 ;; esac
}}
{extra}
{body}
"""
        done = subprocess.run(["bash", "-c", script], capture_output=True, text=True, stdin=subprocess.DEVNULL,
                              timeout=60, env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"})
        done.calls = log.read_text().splitlines() if log.exists() else []
        return done

    @property
    def marker(self):
        return self.home / ".config/sc7-rack/intel-gpu-sudo.installed"


class Library(UserSide):
    def test_rule_names_the_fixed_path_and_forbids_arguments(self):
        self.assertEqual(self.run_library("sc7_igt_rule").stdout.strip(), canonical())

    def test_account_name_with_sudoers_syntax_is_refused(self):
        for bad in ("root ALL=(ALL) NOPASSWD: ALL #", "a,b", "x y", "", "root", "ALL", "%wheel", "#0", "caf\u00e9"):
            done = self.run_library("sc7_igt_install", user=bad)
            self.assertEqual((done.returncode, done.calls), (14, []), bad)

    def test_install_is_one_root_call_with_a_constant_text(self):
        done = self.run_library("sc7_igt_install")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.content(), canonical() + "\n")
        root = [call for call in done.calls if "[/bin/sh]" in call]
        self.assertEqual(len(root), 1)
        self.assertEqual(root[0], "sudo [-n] [/bin/sh] [-c] [" + self.program().rstrip("\n").replace("\n", "~")
                         + f"~] [sc7-igt] [install] [{USER}] [{canonical()}]")
        self.assertIn("sudo [-n] [-l] [/usr/bin/intel_gpu_top]", done.calls)
        self.assertIn(canonical(), self.marker.read_text())

    def test_a_program_that_is_not_trusted_never_reaches_sudo(self):
        done = self.run_library("sc7_igt_install", trusted=False)
        self.assertEqual((done.returncode, done.calls), (14, []))

    def test_a_refused_program_does_not_keep_a_legacy_rule_active(self):
        legacy = f'{USER} ALL=(root) NOPASSWD: /home/{USER}/bin/intel_gpu_top ""\n'
        for tooling in (True, False):
            self.plant(legacy)
            done = self.run_library("sc7_igt_install", trusted=False, tooling=tooling)
            self.assertEqual(done.returncode, 14, done.stderr)
            self.assertEqual(list(self.dir.iterdir()), [], "the legacy rule is removed and nothing is written")
            self.assertIn("unsafe", done.stdout)
        self.plant('john.doe ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top ""\n')
        self.assertEqual(self.run_library("sc7_igt_install", user="john.doe").returncode, 14)
        self.assertEqual(list(self.dir.iterdir()), [], "the same when the account name is refused")
        self.plant(legacy)
        done = self.run_library("sc7_igt_install", trusted=False, sudo="password")
        self.assertEqual((done.returncode, self.content()), (14, legacy))
        self.assertIn("neither checked nor changed", done.stderr)
        self.assertIn("may still be active", done.stderr)
        for text in (canonical() + "\n", canonical("otheruser") + "\n"):
            self.plant(text)
            done = self.run_library("sc7_igt_install", trusted=False)
            self.assertEqual((done.returncode, self.content()), (14, text))
            self.assertEqual("stays active although" in done.stderr, text == canonical() + "\n")
            self.assertNotIn("is correct", done.stdout + done.stderr)

    def test_install_reports_each_outcome(self):
        self.plant(canonical() + "\n")
        self.assertIn("not changed", self.run_library("sc7_igt_install").stdout)
        self.plant("legacy /x")
        self.assertIn("replaced", self.run_library("sc7_igt_install").stdout)
        self.plant(canonical("otheruser") + "\n")
        done = self.run_library("sc7_igt_install", home=self.tmp / "second")
        self.assertEqual(done.returncode, 12)
        self.assertIn("NOT installed", done.stderr)
        self.assertFalse(self.marker.exists())
        self.rule.unlink()
        done = self.run_library("sc7_igt_install", program=self.program(visudo="/bin/false"), home=self.tmp / "third")
        self.assertEqual(done.returncode, 25)
        self.assertNotIn("Sudo rule installed", done.stdout)
        self.assertFalse(self.marker.exists())

    def test_a_failed_install_mentions_a_rule_that_may_still_be_active(self):
        for look, noted in ((None, False), ("hidden", True)):
            done = self.run_library("sc7_igt_install", sudo="password", look=look)
            self.assertEqual((done.returncode, "may still be active" in done.stderr), (13, noted), done.stderr)
        self.plant("legacy")
        for code, kw in ((13, {"sudo": "password"}), (25, {"program": self.program(visudo="/bin/false")})):
            done = self.run_library("sc7_igt_install", **kw)
            self.assertEqual((done.returncode, self.content()), (code, "legacy"))
            self.assertIn("may still be active", done.stderr)

    def test_migrate_says_when_sudo_could_not_be_used(self):
        self.plant("legacy")
        done = self.run_library("sc7_igt_migrate ask", sudo="password")
        self.assertEqual((done.returncode, done.stdout, self.content()), (13, "", "legacy"))
        self.assertIn("neither checked nor changed", done.stderr)

    def test_without_a_terminal_nothing_prompts(self):
        self.plant("legacy")
        for body, code in (("sc7_igt_install", 13), ("sc7_igt_remove", 13), ("sc7_igt_status", 13),
                           ("sc7_igt_migrate ask", 13), ("sc7_igt_uninstall", 3)):
            done = self.run_library(body, sudo="password")
            self.assertEqual(done.returncode, code, body)
            self.assertTrue(all(call.startswith("sudo [-n]") for call in done.calls), done.calls)
        self.assertEqual(self.content(), "legacy")
        done = self.run_library("sc7_igt_status", sudo="password", terminal=True)
        self.assertEqual((done.returncode, done.stdout.strip()), (11, "legacy"))
        self.assertIn("password", done.stderr)

    def test_status_words_and_codes(self):
        for text, code, word in ((None, 0, "absent"), (canonical(), 10, "canonical"),
                                 (canonical("otheruser"), 12, "foreign"), ("x", 11, "legacy")):
            if text:
                self.plant(text + "\n")
            for look in (None, "hidden"):
                done = self.run_library("sc7_igt_status", look=look)
                self.assertEqual((done.returncode, done.stdout), (code, word + "\n"))
        done = self.run_library("sc7_igt_status", sudo="refused", terminal=True)
        self.assertEqual((done.returncode, done.stdout), (13, "unknown\n"))

    def test_remove_never_claims_what_did_not_happen(self):
        self.run_library("sc7_igt_install")
        done = self.run_library("sc7_igt_remove", program=self.program(rm="/bin/true"))
        self.assertEqual(done.returncode, 28)
        self.assertNotIn("removed", done.stdout)
        self.assertIn(f"sudo rm -f {self.rule}", done.stderr)
        self.assertTrue(self.marker.exists())
        done = self.run_library("sc7_igt_remove")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(self.rule.exists() or self.marker.exists())

    # ── the installer without the option ──

    def test_no_intel_tooling_means_no_sudo_call_and_no_output(self):
        """AMD and NVIDIA machines: any call of the sudo helper fails this test."""
        trap = 'sc7_igt_sudo() { echo called >>"$HOME/sudo-was-called"; return 1; }'
        for look in ("absent", "hidden"):
            done = self.run_library("sc7_igt_without_opt_in", tooling=False, look=look, extra=trap)
            self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "", ""))
            done = self.run_library("sc7_igt_uninstall", tooling=False, look=look, extra=trap)
            self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "SC7_RACK_SUDO_RULE=not-applicable\n", ""))
            self.assertFalse((self.home / "sudo-was-called").exists())

    def test_without_the_option_a_legacy_rule_is_removed_and_nothing_is_written(self):
        self.plant(f'{USER} ALL=(root) NOPASSWD: /home/{USER}/bin/intel_gpu_top ""\n')
        done = self.run_library("sc7_igt_without_opt_in")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("--with-intel-gpu-sudo", done.stdout)
        self.assertEqual(list(self.dir.iterdir()), [])
        for text in (canonical() + "\n", canonical("otheruser") + "\n"):
            self.plant(text)
            self.assertEqual(self.run_library("sc7_igt_without_opt_in").returncode, 0)
            self.assertEqual(self.content(), text)
        self.rule.unlink()
        for look in (None, "hidden"):
            done = self.run_library("sc7_igt_without_opt_in", look=look)
            self.assertEqual(done.returncode, 0)
            self.assertEqual(list(self.dir.iterdir()), [], "no rule without the option")

    def test_without_the_option_nothing_asks_for_a_password(self):
        self.plant("legacy")
        done = self.run_library("sc7_igt_without_opt_in", sudo="password", terminal=True)
        self.assertEqual(done.returncode, 0)
        self.assertEqual(done.calls, ["sudo [-n] [true]"])
        self.assertEqual(len(done.stdout.splitlines()), 1)
        self.assertIn("scripts/intel-gpu-sudo.sh status", done.stdout)
        self.assertEqual(self.content(), "legacy")

    def test_a_legacy_rule_left_by_a_removed_tool_is_still_found(self):
        self.plant("legacy")
        done = self.run_library("sc7_igt_without_opt_in", tooling=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(self.rule.exists())

    def test_a_failed_migration_is_an_error(self):
        self.plant("legacy")
        done = self.run_library("sc7_igt_without_opt_in", program=self.program(rm="/bin/true"))
        self.assertEqual(done.returncode, 28)
        self.assertIn("WARNING", done.stderr)

    # ── the uninstaller ──

    def test_uninstall_states_and_codes(self):
        def outcome(**kw):
            done = self.run_library("sc7_igt_uninstall", **kw)
            return done.returncode, done.stdout.splitlines()[-1].removeprefix("SC7_RACK_SUDO_RULE=")
        self.assertEqual(outcome(), (0, "absent"))
        self.assertEqual(outcome(look="hidden"), (0, "absent"))
        self.assertEqual(outcome(look="hidden", sudo="password"), (3, "unverified"))
        self.assertEqual(outcome(look="hidden", sudo="refused", terminal=True), (3, "unverified"))
        self.plant(canonical() + "\n")
        self.assertEqual(outcome(sudo="password"), (3, "left"))
        self.assertEqual(outcome(program=self.program(rm="/bin/true"), look="hidden"), (3, "left"))
        self.assertEqual(outcome(sudo="password", terminal=True), (0, "removed"))
        self.plant(canonical("otheruser") + "\n")
        self.assertEqual(outcome(), (3, "left"))
        self.assertTrue(self.rule.exists())

    def test_the_marker_alone_makes_a_rule_plausible(self):
        self.run_library("sc7_igt_install")
        done = self.run_library("sc7_igt_uninstall", tooling=False, look="hidden", sudo="refused")
        self.assertEqual((done.returncode, done.stdout), (3, "SC7_RACK_SUDO_RULE=unverified\n"))
        self.assertTrue(self.marker.exists())


class TrustChain(unittest.TestCase):
    """A small system tree; files in it count as root's unless they are below /home."""

    TOOLS = ("usr/bin/sudo", "usr/bin/dash", "usr/bin/flock", "usr/bin/stat", "usr/bin/cat", "usr/bin/chown",
             "usr/bin/chmod", "usr/bin/mv", "usr/bin/rm", "usr/lib/sudo/visudo", "usr/bin/intel_gpu_top")

    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="sc7-igt-tree-")
        self.addCleanup(temporary.cleanup)
        self.fs = Path(temporary.name).resolve()
        for name in ("usr/sbin", "usr/libexec", "etc/alternatives", "home/rackuser/bin", *(str(Path(t).parent) for t in self.TOOLS)):
            (self.fs / name).mkdir(parents=True, exist_ok=True)
        for name in self.TOOLS:
            (self.fs / name).write_text("program")
        (self.fs / "home/rackuser/bin/intel_gpu_top").write_text("program")
        for path in (self.fs, *self.fs.rglob("*")):
            path.chmod(0o755)
        (self.fs / "bin").symlink_to("usr/bin")
        (self.fs / "usr/bin/sh").symlink_to("dash")
        (self.fs / "usr/sbin/visudo").symlink_to("../../etc/alternatives/visudo")
        (self.fs / "etc/alternatives/visudo").symlink_to("../../usr/lib/sudo/visudo")
        self.program = self.fs / "usr/bin/intel_gpu_top"

    def validate(self, *, dpkg=True, owned="intel-gpu-tools: /usr/bin/intel_gpu_top", verify="", verify_rc=0,
                 sums="0123456789abcdef0123456789abcdef  usr/bin/intel_gpu_top", extra=""):
        script = f"""
source "{LIB}"
FS={self.fs}
sc7_igt_stat() {{
    if [[ "$1" == %u ]]; then case "$2" in /home/*) echo 1000;; *) /usr/bin/stat -c %u -- "$FS$2" >/dev/null && echo 0;; esac
    else /usr/bin/stat -c "$1" -- "$FS$2"; fi
}}
sc7_igt_realpath() {{ local r; r="$(/usr/bin/readlink -f -- "$FS$1")" && echo "${{r#"$FS"}}"; }}
sc7_igt_readlink() {{ /usr/bin/readlink -- "$FS$1"; }}
sc7_igt_is_file() {{ [[ -f "$FS$1" ]]; }}
sc7_igt_is_link() {{ [[ -L "$FS$1" ]]; }}
sc7_igt_exists() {{ [[ -e "$FS$1" || -L "$FS$1" ]]; }}
sc7_igt_has_dpkg() {{ {'true' if dpkg else 'false'}; }}
sc7_igt_dpkg() {{
    case "$1 $2" in
        "/usr/bin/dpkg-query --control-show") echo {shlex.quote(sums)} ;;
        "/usr/bin/dpkg-query -S") [[ -n {shlex.quote(owned)} ]] && echo {shlex.quote(owned)} ;;
        "/usr/bin/dpkg --verify") printf '%s' {shlex.quote(verify)}; return {verify_rc} ;;
    esac
}}
sc7_igt_sudo() {{ echo SUDO-CALLED; }}
sc7_igt_look() {{ echo absent; }}
sc7_igt_id() {{ echo rackuser; }}
{extra}
"""
        checked = subprocess.run(["bash", "-c", script + "sc7_igt_validate"], capture_output=True, text=True)
        if checked.returncode:
            whole = subprocess.run(["bash", "-c", script + "sc7_igt_install"], capture_output=True, text=True)
            self.assertEqual(whole.returncode, 14)
            self.assertNotIn("SUDO-CALLED", whole.stdout + whole.stderr)
        return checked

    def accepts(self, **kw):
        done = self.validate(**kw)
        self.assertEqual(done.returncode, 0, done.stderr)
        return done.stdout

    def refuses(self, reason, **kw):
        done = self.validate(**kw)
        self.assertNotEqual(done.returncode, 0)
        self.assertIn(reason, done.stderr)

    def test_a_sound_system_is_accepted(self):
        self.assertEqual(self.accepts(), "")
        self.program.chmod(0o4755)
        self.accepts()

    def test_missing_program(self):
        self.program.unlink()
        self.refuses("not installed")

    def test_program_writable_by_others(self):
        for mode in (0o775, 0o757, 0o777, 0o4775):
            self.program.chmod(mode)
            self.refuses("/usr/bin/intel_gpu_top is writable by group or others")

    def test_every_directory_is_checked(self):
        for name in ("", "usr", "usr/bin"):
            for mode in (0o775, 0o757, 0o1777):
                (self.fs / name).chmod(mode)
                self.refuses(f"/{name} is writable by group or others")
            (self.fs / name).chmod(0o755)

    def test_program_not_owned_by_root(self):
        self.refuses("/usr/bin/intel_gpu_top is not owned by root", extra="""
sc7_igt_stat() { if [[ "$1" == %u ]]; then if [[ "$2" == */intel_gpu_top ]]; then echo 1000; else echo 0; fi; else echo 755; fi; }""")

    def test_not_a_regular_file(self):
        self.program.unlink()
        self.program.mkdir(mode=0o755)
        self.refuses("not a regular file")

    def test_a_link_out_of_the_system_tree(self):
        self.program.unlink()
        self.program.symlink_to("/home/rackuser/bin/intel_gpu_top")
        self.refuses("/home/rackuser is not owned by root")

    def test_a_link_that_passes_through_a_user_directory(self):
        """Its final path is a sound system file; the user can still point it elsewhere later."""
        (self.fs / "usr/libexec/real").write_text("program")
        (self.fs / "usr/libexec/real").chmod(0o755)
        self.program.unlink()
        self.program.symlink_to("../../home/rackuser/bin/hop")
        (self.fs / "home/rackuser/bin/hop").symlink_to("../../../usr/libexec/real")
        self.refuses("/home/rackuser is not owned by root", owned="intel-gpu-tools: /usr/libexec/real")

    def test_a_root_owned_target_outside_usr(self):
        (self.fs / "opt").mkdir(mode=0o755)
        (self.fs / "opt").chmod(0o755)
        (self.fs / "opt/intel_gpu_top").write_text("program")
        (self.fs / "opt/intel_gpu_top").chmod(0o755)
        self.program.unlink()
        self.program.symlink_to("../../opt/intel_gpu_top")
        self.refuses("not a system file under /usr")

    def test_a_link_loop_ends(self):
        self.program.unlink()
        self.program.symlink_to("intel_gpu_top")
        self.refuses("too many symbolic links")

    def test_each_tool_of_the_root_program_is_checked(self):
        for name in self.TOOLS[:-1]:
            (self.fs / name).chmod(0o775)
            self.refuses(f"/{name} is writable by group or others")
            (self.fs / name).chmod(0o755)
        (self.fs / "etc/alternatives").chmod(0o775)
        self.refuses("/etc/alternatives is writable by group or others")

    def test_package_checks(self):
        self.refuses("does not belong to any installed package", owned="")
        for diversion in ("diversion by x from", "local diversion from"):
            self.refuses("is diverted", owned=f"{diversion}: /usr/bin/intel_gpu_top\nintel-gpu-tools: /usr/bin/intel_gpu_top")
        self.refuses("differs from the file in its package (igt-gpu-tools)", owned="igt-gpu-tools: /usr/bin/intel_gpu_top",
                     verify="??5??????   /usr/bin/intel_gpu_top\n")
        self.refuses("could not be verified", verify_rc=2)
        for sums in ("", "0123456789abcdef0123456789abcdef  usr/bin/intel_gpu_top.old"):
            self.refuses("has no checksum for /usr/bin/intel_gpu_top", sums=sums)
        self.accepts(verify="missing     /usr/share/man/man1/intel_gpu_top.1.gz\n")
        self.assertIn("does not use dpkg", self.accepts(dpkg=False, owned=""))


class Scripts(UserSide):
    """install.sh and uninstall.sh themselves, under their own 'set -euo pipefail'."""

    def stand_ins(self, *, ready=True, tooling=True, trusted=True, rm=None):
        """A copy of the scripts whose library ends with stand-ins for the system."""
        self.home = self.tmp / "home"
        self.home.mkdir(exist_ok=True)
        (self.tmp / "program").write_text(self.program(rm=rm) if rm else self.program())
        clone = self.tmp / "clone"
        shutil.copytree(ROOT / "scripts", clone / "scripts", dirs_exist_ok=True)
        with (clone / "scripts/intel-gpu-sudo.sh").open("a") as lib:
            lib.write(f"""
SC7_IGT_SUDOERS={self.rule}
SC7_IGT_ROOT_TXN="$(cat {self.tmp / 'program'})"
sc7_igt_id() {{ echo {USER}; }}
sc7_igt_validate() {{ {'true' if trusted else 'false'}; }}
sc7_igt_exists() {{ case "$1" in */intel_gpu_top) {'true' if tooling else 'false'} ;; *) [[ -e "$1" ]] ;; esac; }}
sc7_igt_sudo() {{ echo "$1 $2" >>{self.tmp}/sudo-calls; [[ "$1" != -n ]] || shift; {'true' if ready else 'return 1'}; case "$1" in /bin/sh) "$@" ;; esac; }}
""")
        return clone

    def uninstall(self, *arguments, **kw):
        clone = self.stand_ins(**kw)
        return subprocess.run(["bash", str(clone / "scripts/uninstall.sh"), *arguments], stdin=subprocess.DEVNULL,
                              capture_output=True, text=True, timeout=60,
                              env={"HOME": str(self.home), "PATH": "/usr/bin:/bin", "XDG_RUNTIME_DIR": str(self.tmp / "run")})

    def install_phase(self, option, **kw):
        """The sudo rule phase and the final status of install.sh, cut from the script itself."""
        clone = self.stand_ins(**kw)
        text = (clone / "scripts/install.sh").read_text()
        phase = text[text.index("# ─── Phase 4"):text.index("# ─── Phase 5")]
        ending = text[text.rindex('if [[ "$SUDO_RULE_ATTENTION" == true ]]'):]
        script = f'set -euo pipefail\nSCRIPT_DIR="{clone}"\nWITH_INTEL_GPU_SUDO={option}\n{phase}\necho phase-done\n{ending}'
        return subprocess.run(["bash", "-c", script], stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=60,
                              env={"HOME": str(self.home), "PATH": "/usr/bin:/bin"})

    def test_uninstall_reports_a_removed_rule(self):
        self.plant(canonical() + "\n")
        done = self.uninstall()
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("\nSC7_RACK_SUDO_RULE=removed\n", done.stdout)
        self.assertIn("uninstalled successfully", done.stdout)
        self.assertFalse(self.rule.exists())

    def test_uninstall_finishes_and_exits_3_when_the_rule_is_left(self):
        for arguments in ((), ("--purge",)):
            self.plant(canonical() + "\n")
            config = self.tmp / "home/.config/sc7-rack"
            config.mkdir(parents=True, exist_ok=True)
            (config / "settings.json").write_text("{}")
            (config / "intel-gpu-sudo.installed").write_text("x")
            done = self.uninstall(*arguments, ready=False)
            self.assertEqual(done.returncode, 3, done.stderr)
            self.assertIn("\nSC7_RACK_SUDO_RULE=left\n", done.stdout)
            self.assertNotIn("✓", done.stdout)
            self.assertEqual((config / "settings.json").exists(), not arguments)
            self.assertTrue((config / "intel-gpu-sudo.installed").exists(), "a later run must still know about the rule")
        done = self.uninstall("--purge")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertFalse(config.exists())

    def test_uninstall_without_intel_tooling_never_calls_sudo(self):
        done = self.uninstall(tooling=False)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertIn("\nSC7_RACK_SUDO_RULE=not-applicable\n", done.stdout)
        self.assertFalse((self.tmp / "sudo-calls").exists())
        self.assertNotIn("intel", done.stdout + done.stderr)

    def test_install_without_the_option(self):
        done = self.install_phase("false", tooling=False)
        self.assertEqual((done.returncode, done.stdout, done.stderr), (0, "phase-done\n", ""))
        self.assertFalse((self.tmp / "sudo-calls").exists())
        done = self.install_phase("false")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(list(self.dir.iterdir()), [])
        self.plant("legacy")
        self.assertEqual(self.install_phase("false").returncode, 0)
        self.assertEqual(list(self.dir.iterdir()), [])
        self.plant("legacy")
        done = self.install_phase("false", rm="/bin/true")
        self.assertEqual(done.returncode, 3, done.stderr)
        self.assertIn("phase-done", done.stdout)

    def test_install_with_the_option(self):
        done = self.install_phase("true")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertEqual(self.content(), canonical() + "\n")
        self.plant(canonical("otheruser") + "\n")
        done = self.install_phase("true")
        self.assertEqual(done.returncode, 3)
        self.assertIn("phase-done", done.stdout, "the application is installed all the same")
        self.assertEqual(self.content(), canonical("otheruser") + "\n")
        self.plant("legacy")
        done = self.install_phase("true", trusted=False)
        self.assertEqual(done.returncode, 3)
        self.assertIn("phase-done", done.stdout)
        self.assertEqual(list(self.dir.iterdir()), [], "a refused option removes a legacy rule, as the default does")

    def test_the_installer_uses_only_the_library(self):
        for name in ("install.sh", "uninstall.sh"):
            text = (ROOT / "scripts" / name).read_text()
            self.assertNotIn("/etc/sudoers", text)
            self.assertNotRegex(text, r"(?m)^\s*sudo\s")
        self.assertNotIn("command -v", LIB.read_text())
        self.assertNotIn("mktemp", LIB.read_text())

    def test_help_and_unknown_option(self):
        installer = str(ROOT / "scripts/install.sh")
        ok = subprocess.run(["bash", installer, "--help"], capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0)
        self.assertIn("--with-intel-gpu-sudo", ok.stdout)
        self.assertEqual(subprocess.run(["bash", installer, "--nope"], capture_output=True).returncode, 2)
        for arguments in ((), ("nope",), ("status", "extra")):
            self.assertEqual(subprocess.run(["bash", str(LIB), *arguments], capture_output=True).returncode, 2)

    def test_every_exit_code_is_documented(self):
        header = LIB.read_text().split("\nSC7_IGT_BIN=")[0]
        used = {int(code) for code in re.findall(r"(?:\bfail|\bexit|\breturn) (\d+)", LIB.read_text())} - {1, 3}
        for code in used:
            self.assertRegex(header, rf"(?m)^# +{code}  ", f"exit code {code}")


if __name__ == "__main__":
    unittest.main()
