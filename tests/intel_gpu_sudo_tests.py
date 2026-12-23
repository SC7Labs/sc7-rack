#!/usr/bin/env python3
"""The intel_gpu_top sudo rule (scripts/intel-gpu-sudo.sh).

The rule must never follow PATH, must name one fixed root-owned program, must be
checked before it takes effect, and removal must never be claimed when it did not happen.
The library is sourced in bash and its system helpers are replaced by stand-ins.
"""
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
LIB = ROOT / "scripts" / "intel-gpu-sudo.sh"


def run(body, *, user="rackuser", owner="0", mode="755", real="/usr/bin/intel_gpu_top",
        exists=True, sudo_fail="", tty=False, path_prefix="", staged_text=None):
    """Run bash `body` after sourcing the library with stand-ins. Returns (rc, stdout, stderr, calls)."""
    with tempfile.TemporaryDirectory(prefix="sc7-igt-") as tmp:
        log = Path(tmp) / "calls"
        # an empty pattern would match every call: only add the failing case when one is asked for
        fail_case = f'case " $* " in *{sudo_fail!r}*) return 1;; esac;' if sudo_fail else ""
        cat_reply = f"cat {tmp}/staged" if staged_text is None else f"printf '%s\\n' {staged_text!r}"
        script = f"""
set -u
{path_prefix}
source {LIB!s}
sc7_igt_id() {{ echo {user!r}; }}
sc7_igt_realpath() {{ echo {real!r}; }}
sc7_igt_stat() {{ if [[ $1 == %u ]]; then echo {owner}; else echo {mode}; fi; }}
sc7_igt_is_file() {{ {'true' if exists else 'false'}; }}
sc7_igt_sudo() {{
    echo "sudo $*" >> {log!s}
    {fail_case}
    case "$1" in
        /usr/bin/install) cat > {tmp}/staged ;;
        /usr/bin/cat) {cat_reply} ;;
    esac
    return 0
}}
{body}
"""
        done = subprocess.run(["bash", "-c", script], capture_output=True, text=True,
                              stdin=None if tty else subprocess.DEVNULL)
        calls = log.read_text().splitlines() if log.exists() else []
        return done.returncode, done.stdout, done.stderr, calls


class Rule(unittest.TestCase):
    def test_rule_names_the_fixed_path_and_forbids_arguments(self):
        rc, out, _, _ = run("sc7_igt_rule")
        self.assertEqual(rc, 0)
        self.assertEqual(out.strip(), 'rackuser ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top ""')

    def test_a_program_earlier_in_path_is_never_used(self):
        with tempfile.TemporaryDirectory(prefix="sc7-igt-path-") as fake:
            stub = Path(fake) / "intel_gpu_top"
            stub.write_text("#!/bin/sh\n")
            stub.chmod(0o755)
            rc, out, _, calls = run("sc7_igt_install", path_prefix=f"PATH={fake}:$PATH")
            self.assertEqual(rc, 0)
            self.assertNotIn(fake, out + " ".join(calls))
            self.assertIn("/usr/bin/intel_gpu_top", out)

    def test_user_name_with_sudoers_syntax_is_refused(self):
        for bad in ("root ALL=(ALL) NOPASSWD: ALL #", "a,b", "x y", "", "root", "ALL", "%wheel", "#0", "caf\u00e9"):
            rc, out, _, calls = run("sc7_igt_install", user=bad)
            self.assertNotEqual(rc, 0, bad)
            self.assertEqual(calls, [], bad)


class Validation(unittest.TestCase):
    def refuses(self, **kw):
        rc, out, err, calls = run("sc7_igt_install", **kw)
        self.assertNotEqual(rc, 0)
        self.assertEqual(calls, [], "no sudo call may happen for a refused program")
        return err

    def test_missing_program(self):
        self.assertIn("not installed", self.refuses(exists=False))

    def test_not_owned_by_root(self):
        self.assertIn("not owned by root", self.refuses(owner="1000"))

    def test_writable_by_group_or_others(self):
        for mode in ("775", "757", "777", "4777"):
            self.assertIn("writable", self.refuses(mode=mode))

    def test_resolves_outside_the_system_tree(self):
        self.assertIn("not a system file", self.refuses(real="/home/rackuser/bin/intel_gpu_top"))

    def test_setuid_or_plain_root_owned_modes_pass(self):
        for mode in ("755", "555", "4755", "0755"):
            rc, _, _, calls = run("sc7_igt_install", mode=mode)
            self.assertEqual(rc, 0, mode)
            self.assertTrue(calls, mode)


class Install(unittest.TestCase):
    def test_checked_under_an_ignored_name_before_it_takes_effect(self):
        rc, out, _, calls = run("sc7_igt_install")
        self.assertEqual(rc, 0)
        self.assertEqual(len(calls), 4)
        self.assertEqual(calls[1], "sudo /usr/bin/cat -- /etc/sudoers.d/sc7-intel-gpu-top.new")
        self.assertIn("install -o root -g root -m 0440", calls[0])
        self.assertTrue(calls[0].endswith("/etc/sudoers.d/sc7-intel-gpu-top.new"))
        self.assertEqual(calls[2], "sudo /usr/sbin/visudo -cf /etc/sudoers.d/sc7-intel-gpu-top.new")
        self.assertEqual(calls[3], "sudo /usr/bin/mv -f -- /etc/sudoers.d/sc7-intel-gpu-top.new /etc/sudoers.d/sc7-intel-gpu-top")

    def test_what_root_holds_must_equal_the_rule_that_was_shown(self):
        for tampered in ("rackuser ALL=(ALL) NOPASSWD: ALL", ""):
            rc, _, err, calls = run("sc7_igt_install", staged_text=tampered)
            self.assertNotEqual(rc, 0, tampered)
            self.assertIn("NOT installed", err)
            self.assertFalse(any("/mv " in c or "/visudo " in c for c in calls), tampered)
            self.assertEqual(calls[-1], "sudo -n /usr/bin/rm -f -- /etc/sudoers.d/sc7-intel-gpu-top.new")

    def test_the_rule_reaches_root_through_a_pipe_not_a_file(self):
        rc, _, _, calls = run("sc7_igt_install")
        self.assertEqual(rc, 0)
        self.assertIn("-- /dev/stdin /etc/sudoers.d/sc7-intel-gpu-top.new", calls[0])
        self.assertNotIn("mktemp", LIB.read_text())

    def test_a_rule_visudo_rejects_is_removed_and_never_renamed(self):
        rc, _, err, calls = run("sc7_igt_install", sudo_fail="visudo")
        self.assertNotEqual(rc, 0)
        self.assertIn("NOT installed", err)
        self.assertFalse(any("/mv " in c for c in calls))
        self.assertEqual(calls[-1], "sudo -n /usr/bin/rm -f -- /etc/sudoers.d/sc7-intel-gpu-top.new")


class RealTools(unittest.TestCase):
    def test_install_reads_the_rule_from_standard_input(self):
        """The idiom the library relies on, with the system's own install (no sudo, no owner change)."""
        with tempfile.TemporaryDirectory(prefix="sc7-igt-real-") as tmp:
            target = Path(tmp) / "rule.new"
            rule = 'rackuser ALL=(root) NOPASSWD: /usr/bin/intel_gpu_top ""\n'
            done = subprocess.run(["/usr/bin/install", "-m", "0440", "--", "/dev/stdin", str(target)],
                                  input=rule, capture_output=True, text=True)
            self.assertEqual(done.returncode, 0, done.stderr)
            self.assertEqual(target.read_text(), rule)
            self.assertEqual(target.stat().st_mode & 0o777, 0o440)

    def test_absolute_tool_paths_exist_here(self):
        for tool in ("/usr/bin/id", "/usr/bin/stat", "/usr/bin/readlink", "/usr/bin/install",
                     "/usr/bin/cat", "/usr/bin/mv", "/usr/bin/rm"):
            self.assertTrue(Path(tool).exists(), tool)


class Remove(unittest.TestCase):
    def test_removed_when_sudo_is_available(self):
        rc, out, _, calls = run("sc7_igt_remove")
        self.assertEqual(rc, 0)
        self.assertIn("sudo /usr/bin/rm -f -- /etc/sudoers.d/sc7-intel-gpu-top /etc/sudoers.d/sc7-intel-gpu-top.new", calls)
        self.assertIn("removed", out)

    def test_without_sudo_and_without_a_terminal_it_says_what_is_left(self):
        rc, out, err, calls = run("sc7_igt_remove", sudo_fail="-n true")
        self.assertNotEqual(rc, 0)
        self.assertNotIn("removed", out)
        self.assertIn("sudo rm -f /etc/sudoers.d/sc7-intel-gpu-top", err)
        self.assertFalse(any("/rm " in c for c in calls))


class Installer(unittest.TestCase):
    def test_installer_writes_no_rule_unless_asked(self):
        text = (ROOT / "scripts" / "install.sh").read_text()
        lib = LIB.read_text()
        self.assertNotIn("command -v", lib)
        for tool in ("/usr/bin/id", "/usr/bin/stat", "/usr/bin/readlink", "/usr/bin/sudo"):
            self.assertIn(tool, lib)
        self.assertNotIn("command -v intel_gpu_top", text)
        self.assertNotIn("sudo tee", text)
        self.assertIn('if [[ "$WITH_INTEL_GPU_SUDO" == true ]]; then\n    sc7_igt_install', text)

    def test_help_and_unknown_option(self):
        ok = subprocess.run(["bash", str(ROOT / "scripts" / "install.sh"), "--help"], capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0)
        self.assertIn("--with-intel-gpu-sudo", ok.stdout)
        bad = subprocess.run(["bash", str(ROOT / "scripts" / "install.sh"), "--nope"], capture_output=True, text=True)
        self.assertEqual(bad.returncode, 2)


if __name__ == "__main__":
    unittest.main()
