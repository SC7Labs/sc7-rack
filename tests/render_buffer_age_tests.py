"""The tracer's derived buffer age agrees with wlroots' own damage history.

wlroots >= 0.19 no longer reports swapchain buffer age. render_damage_trace.c
derives it from observed acquires and successful commits (the 0.17 definition:
commits of the swapchain since this buffer was last committed, 1 = previous
frame, 0 = never). wlroots 0.20 independently tracks, per buffer, the damage
since that buffer last carried a frame (wlr_damage_ring_rotate_buffer). With a
marker that moves one pixel per frame, a buffer of age a at frame k must get
damage spanning exactly x in [k - a, k], and an age-0 buffer full damage. Any
disagreement means the derived age is wrong."""
from __future__ import annotations
import sys as _sys
_sys.path.insert(0, str(__import__("pathlib").Path(__file__).resolve().parent))
from wlroots_library import WLROOTS_LINK  # noqa: E402

import os
from pathlib import Path
import re
import shlex
import subprocess
import tempfile
import unittest

from render_damage_tests import build_trace

ROOT = Path(__file__).resolve().parents[1]
WIDTH, HEIGHT = 64, 8


FULL = (0, 0, WIDTH, HEIGHT)


def frame_damage(j):
    """Scene damage of frame j: frame 0 enables the output and wlr_scene repaints
    the whole output on the frame after an enabling commit (frame 1); frame
    j >= 2 moves the marker from x=j-1 to x=j."""
    return FULL if j <= 1 else (j - 1, 0, j + 1, 1)


def expected_damage(k, age):
    """Damage wlroots must hand a buffer of `age` at frame k: everything since it
    last carried a frame (frames k-age+1 .. k), or the whole buffer if unknown."""
    if age == 0:
        return FULL
    boxes = [frame_damage(j) for j in range(k - age + 1, k + 1)]
    return (min(b[0] for b in boxes), min(b[1] for b in boxes),
            max(b[2] for b in boxes), max(b[3] for b in boxes))


class RenderBufferAgeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.work = tempfile.TemporaryDirectory(prefix=".sc7-buffer-age-", dir=ROOT)
        work = Path(cls.work.name)
        cls.trace = build_trace(work)
        cls.library = ROOT / "vendor/wlroots/build"
        cls.client = work / "buffer-age"
        packages = ["pixman-1", "wayland-server"]
        cflags = shlex.split(subprocess.check_output(["pkg-config", "--cflags", *packages], text=True))
        libs = shlex.split(subprocess.check_output(["pkg-config", "--libs", *packages], text=True))
        subprocess.run(["cc", "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
                        "-DWLR_USE_UNSTABLE", "-I", str(ROOT / "vendor/wlroots/include"),
                        "-I", str(ROOT / "vendor/wlroots/build/include"), *cflags,
                        str(ROOT / "tests/render_buffer_age_harness.c"),
                        "-o", str(cls.client), "-L", str(cls.library), WLROOTS_LINK,
                        *libs], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.work.cleanup()

    def frames(self, frames, hold, experiment=None):
        log = self.trace.parent / f"age-{frames}-{hold}-{experiment}.log"
        env = dict(os.environ, LD_PRELOAD="./" + self.trace.name,
                   LD_LIBRARY_PATH=str(self.library), SC7_RENDER_TRACE=str(log),
                   WLR_RENDERER="pixman")
        for key in [k for k in env if k.startswith("SC7_RENDER_") and k != "SC7_RENDER_TRACE"]:
            env.pop(key)
        if experiment:
            env["SC7_RENDER_EXPERIMENT"] = experiment
        run = subprocess.run([str(self.client), str(frames), str(hold)], env=env,
                             cwd=self.trace.parent, capture_output=True, text=True, timeout=30)
        self.assertEqual(run.returncode, 0, run.stdout + run.stderr)
        rows, acquired = [], None
        for line in log.read_text().splitlines():
            if m := re.search(r" acquire .* age=(-?\d+) .* generation=(\d+)", line):
                acquired = (int(m[1]), int(m[2]))
            elif m := re.search(r" damage ring=\S+ size=(\d+)x(\d+) age=(-?\d+) rects=\d+ "
                                r"box=(-?\d+),(-?\d+),(-?\d+),(-?\d+)", line):
                self.assertIsNotNone(acquired, line)
                size, age = (int(m[1]), int(m[2])), int(m[3])
                box = tuple(int(m[i]) for i in range(4, 8))
                self.assertEqual(size, (WIDTH, HEIGHT))
                self.assertEqual(age, acquired[0], "damage and acquire disagree")
                rows.append((age, acquired[1], box))
                acquired = None
        submits = sum(" submit chain=" in line for line in log.read_text().splitlines())
        self.assertEqual(len(rows), frames)
        self.assertEqual(submits, frames)
        for k, (age, _generation, box) in enumerate(rows):
            self.assertEqual(box, expected_damage(k, age),
                             f"frame {k}: age {age} disagrees with wlroots damage {box}")
        return [age for age, _, _ in rows], [generation for _, generation, _ in rows]

    def test_single_buffer_reuse_is_age_one(self):
        ages, generations = self.frames(12, hold=0)
        self.assertEqual(ages, [0] + [1] * 11)
        self.assertEqual(len(set(generations)), 1)

    def test_held_front_buffers_age_by_queue_depth(self):
        ages, generations = self.frames(16, hold=2)
        self.assertEqual(ages, [0, 0, 0] + [3] * 13)
        self.assertEqual(len(set(generations)), 3)

    def test_fresh_output_experiment_never_reuses_storage(self):
        ages, generations = self.frames(16, hold=1, experiment="fresh-output")
        self.assertEqual(ages, [0] * 16)
        self.assertEqual(len(set(generations)), 16)


if __name__ == "__main__":
    unittest.main()
