#!/usr/bin/env python3
"""Offline checks for scripts/prepare-upstream.py (the re-pin step of an upstream upgrade candidate).

A local Git repository stands in for the upstream; the script runs from a temporary copy of the repository's
scripts/ and patches/, so the tracked pin files are never touched.
"""

from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parent.parent
ENV = {"PATH": "/usr/bin:/bin", "LC_ALL": "C", "GIT_CONFIG_NOSYSTEM": "1", "HOME": "/nonexistent",
       "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
       "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid"}


def git(*args, cwd):
    return subprocess.run(["git", *args], cwd=cwd, env=ENV, check=True, capture_output=True, text=True).stdout.strip()


class PrepareUpstreamTests(unittest.TestCase):
    def setUp(self):
        self.tmp = Path(tempfile.mkdtemp(prefix="sc7-prepare-upstream-"))
        self.addCleanup(shutil.rmtree, self.tmp)
        self.upstream = self.tmp / "upstream"
        self.upstream.mkdir()
        git("init", "-q", cwd=self.upstream)
        self.commits = {}
        for version in ("0.20.2", "0.20.3", "0.21.0", "0.21.0-rc1"):
            (self.upstream / "VERSION").write_text(version)
            git("add", "VERSION", cwd=self.upstream)
            git("commit", "-q", "-m", version, cwd=self.upstream)
            git("tag", "-a", "-m", version, version, cwd=self.upstream)        # annotated: must be peeled
            self.commits[version] = git("rev-parse", "HEAD", cwd=self.upstream)
        self.repo = self.tmp / "rack"
        (self.repo / "scripts").mkdir(parents=True)
        shutil.copy2(ROOT / "scripts/prepare-upstream.py", self.repo / "scripts")
        shutil.copytree(ROOT / "patches", self.repo / "patches")
        (self.repo / "patches/WLROOTS_BASE_REVISION").write_text(self.commits["0.20.2"] + "\n")
        self.patches = self.repo / "patches"

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(self.repo / "scripts/prepare-upstream.py"), *args,
                               "--upstream", self.upstream.as_uri()], capture_output=True, text=True, env=ENV)

    def patch_id(self):
        return subprocess.run(["git", "patch-id", "--stable"], input=(self.patches / "wlroots-sc7labs-rack.patch")
                              .read_text(), capture_output=True, text=True, check=True).stdout.split()[0]

    def test_patch_release_repins_and_keeps_the_previous_generation_migratable(self):
        patch_before = (self.patches / "wlroots-sc7labs-rack.patch").read_bytes()
        r = self.run_script("wlroots", "0.20.3", self.commits["0.20.3"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.patches / "WLROOTS_BASE_REVISION").read_text().strip(), self.commits["0.20.3"])
        self.assertEqual((self.patches / "WLROOTS_LIBRARY").read_text().strip(), "libwlroots-0.20.so")
        generations = (self.patches / "WLROOTS_RETIRED_GENERATIONS").read_text().splitlines()
        self.assertIn("%s %s" % (self.commits["0.20.2"], self.patch_id()), generations)
        self.assertIn("# 0.20.2 (superseded by 0.20.3)", generations)
        self.assertEqual((self.patches / "wlroots-sc7labs-rack.patch").read_bytes(), patch_before)
        again = self.run_script("wlroots", "0.20.3", self.commits["0.20.3"])        # idempotent refusal
        self.assertEqual(again.returncode, 2)
        self.assertIn("already pinned", again.stderr)

    def test_minor_release_follows_the_library_name(self):
        self.assertEqual(self.run_script("wlroots", "0.21.0", self.commits["0.21.0"]).returncode, 0)
        self.assertEqual((self.patches / "WLROOTS_LIBRARY").read_text().strip(), "libwlroots-0.21.so")

    def test_refuses_wrong_commit_prerelease_and_unknown_component(self):
        before = {p.name: p.read_bytes() for p in self.patches.iterdir()}
        for args, reason in ((("wlroots", "0.20.3", self.commits["0.20.2"]), "upstream tag 0.20.3 is"),
                             (("wlroots", "0.21.0-rc1", self.commits["0.21.0-rc1"]), "not a stable release"),
                             (("wlroots", "0.20.3", "abc"), "not a stable release"),
                             (("wlroots", "0.20.9", "a" * 40), "upstream tag 0.20.9 is None")):
            r = self.run_script(*args)
            self.assertEqual(r.returncode, 2, args)
            self.assertIn(reason, r.stderr)
        self.assertNotEqual(self.run_script("weston", "1.0", "a" * 40).returncode, 0)
        self.assertEqual({p.name: p.read_bytes() for p in self.patches.iterdir()}, before)   # nothing written

    def test_sway_version_file_follows(self):
        (self.patches / "SWAY_BASE_REVISION").write_text(self.commits["0.20.2"] + "\n")
        r = self.run_script("sway", "0.20.3", self.commits["0.20.3"])
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.patches / "SWAY_VERSION").read_text().strip(), "0.20.3")
        self.assertEqual((self.patches / "SWAY_BASE_REVISION").read_text().strip(), self.commits["0.20.3"])


if __name__ == "__main__":
    unittest.main()
