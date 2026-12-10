#!/usr/bin/env python3
"""Re-pin a vendored upstream (wlroots or Sway) to a new release tag: the first step of an upgrade candidate.

    scripts/prepare-upstream.py wlroots 0.20.3 <tag commit sha>
    scripts/prepare-upstream.py sway 1.12.1 <tag commit sha>

What it changes (patches/ only, nothing is built or installed):
  - <X>_BASE_REVISION   -> the commit of the release tag (verified against the upstream repository);
  - <X>_RETIRED_GENERATIONS gains "<previous base> <patch-id of the tracked patch>", so an existing checkout on the
    previous pin (e.g. the installed production Rack) is migrated by the bootstrap instead of rejected;
  - WLROOTS_LIBRARY (libwlroots-0.N.so) or SWAY_VERSION follows the release.
The tracked patch itself is not rewritten: `git apply` on the new base keeps its patch-id, which is what the
bootstraps verify. Whether the patch applies, builds and passes the suite is checked afterwards (bootstrap, then
scripts/run-suite.sh). Refuses anything that is not a stable release tag of the official upstream.
"""
import argparse
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
PATCHES = ROOT / "patches"
UPSTREAM = {
    "wlroots": "https://gitlab.freedesktop.org/wlroots/wlroots.git",
    "sway": "https://github.com/swaywm/sway.git",
}
PATCH = {"wlroots": "wlroots-sc7labs-rack.patch", "sway": "sway-sc7labs-rack.patch"}
PREFIX = {"wlroots": "WLROOTS", "sway": "SWAY"}
STABLE = re.compile(r"^(\d+)\.(\d+)(?:\.(\d+))?$")
SHA = re.compile(r"^[0-9a-f]{40}$")


class Refused(Exception):
    pass


def git(*args, stdin=None, cwd=None):
    r = subprocess.run(["git", *args], input=stdin, capture_output=True, text=True, timeout=120, cwd=cwd,
                       env={"PATH": "/usr/bin:/bin", "GIT_TERMINAL_PROMPT": "0", "LC_ALL": "C"})
    if r.returncode:
        raise Refused("git %s failed: %s" % (args[0], r.stderr.strip()[-200:]))
    return r.stdout


def tags(url):
    """{tag: commit} of the upstream's tags (annotated tags peeled)."""
    out = {}
    for line in git("ls-remote", "--tags", url).splitlines():
        sha, _, ref = line.partition("\trefs/tags/")
        if ref.endswith("^{}"):
            out[ref[:-3]] = sha
        else:
            out.setdefault(ref, sha)
    return out


def read(name):
    return (PATCHES / name).read_text(encoding="utf-8").strip()


def prepare(component, version, sha, upstream=None):
    if component not in UPSTREAM:
        raise Refused("unknown component %r" % component)
    m = STABLE.match(version)
    if not m or not SHA.match(sha):
        raise Refused("not a stable release version and full commit: %r %r" % (version, sha))
    prefix = PREFIX[component]
    remote = tags(upstream or UPSTREAM[component])
    if remote.get(version) != sha:
        raise Refused("upstream tag %s is %s, not %s" % (version, remote.get(version), sha))
    base_file = "%s_BASE_REVISION" % prefix
    previous = read(base_file)
    if previous == sha:
        raise Refused("%s is already pinned to %s" % (component, version))
    previous_version = next((t for t, c in remote.items() if c == previous and STABLE.match(t)), previous[:12])
    patch_id = git("patch-id", "--stable", stdin=(PATCHES / PATCH[component]).read_text(encoding="utf-8")).split()[0]
    generations = PATCHES / ("%s_RETIRED_GENERATIONS" % prefix)
    entry = "%s %s" % (previous, patch_id)
    text = generations.read_text(encoding="utf-8") if generations.exists() else ""
    if entry not in text.split("\n"):
        text = text.rstrip("\n") + "\n# %s (superseded by %s)\n%s\n" % (previous_version, version, entry)
        generations.write_text(text, encoding="utf-8")
    (PATCHES / base_file).write_text(sha + "\n", encoding="utf-8")
    major, minor = int(m.group(1)), int(m.group(2))
    if component == "wlroots":
        if (major, minor) < (0, 18):
            raise Refused("wlroots before 0.18 is not a supported upgrade target")
        (PATCHES / "WLROOTS_LIBRARY").write_text("libwlroots-%d.%d.so\n" % (major, minor), encoding="utf-8")
    else:
        (PATCHES / "SWAY_VERSION").write_text(version + "\n", encoding="utf-8")
    return {"component": component, "from": previous_version, "to": version, "base": sha,
            "retired": entry}


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("component", choices=sorted(UPSTREAM))
    parser.add_argument("version")
    parser.add_argument("sha")
    parser.add_argument("--upstream", help=argparse.SUPPRESS)        # offline tests only
    args = parser.parse_args(argv)
    try:
        result = prepare(args.component, args.version, args.sha, args.upstream)
    except Refused as error:
        print("prepare-upstream: refused: %s" % error, file=sys.stderr)
        return 2
    print("prepared %(component)s %(from)s -> %(to)s (base %(base)s); retired generation: %(retired)s" % result)
    return 0


if __name__ == "__main__":
    sys.exit(main())
