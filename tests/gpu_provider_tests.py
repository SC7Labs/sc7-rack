#!/usr/bin/env python3
"""The GPU pane command chosen for each provider (config/inner.sh, resolve_gpu_command).

The function is taken from the launcher as written and run in bash with a stand-in for
`command -v`, so the host's own GPU tools do not decide the result.
"""
import re
import subprocess
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
SOURCE = (ROOT / "config" / "inner.sh").read_text()
MATCH = re.search(r"^resolve_gpu_command\(\) \{\n.*?^\}\n", SOURCE, re.S | re.M)


def resolve(provider, present=(), custom=""):
    assert MATCH, "resolve_gpu_command() not found in config/inner.sh"
    tools = "|".join(present) or "__none__"
    script = (
        "command() {\n"
        "  if [[ ${1:-} == -v ]]; then\n"
        f"    case ${{2:-}} in {tools}) printf '/usr/bin/%s\\n' \"$2\"; return 0;; "
        "intel_gpu_top|nvidia-smi|nvtop|radeontop) return 1;; esac\n"
        "  fi\n"
        "  builtin command \"$@\"\n"
        "}\n"
        f"GPU_CUSTOM={custom!r}\n" + MATCH.group(0) + f"resolve_gpu_command {provider}\n"
    )
    done = subprocess.run(["bash", "-c", script], check=True, capture_output=True, text=True)
    return done.stdout.strip()


class GpuProviderCommand(unittest.TestCase):
    def test_amd_uses_radeontop_in_colour(self):
        self.assertEqual(resolve("amd", present=("radeontop",)), "radeontop -c")

    def test_amd_without_radeontop_leaves_a_terminal(self):
        self.assertIn("radeontop is not installed", resolve("amd"))

    def test_auto_falls_back_to_radeontop_in_colour(self):
        self.assertEqual(resolve("auto", present=("radeontop",)), "radeontop -c")

    def test_auto_keeps_its_order(self):
        self.assertEqual(resolve("auto", present=("nvtop", "radeontop")), "nvtop")
        self.assertEqual(resolve("auto", present=("nvidia-smi", "nvtop")), "nvidia-smi -l 1")

    def test_custom_command_is_used_as_given(self):
        self.assertEqual(resolve("custom", custom="radeontop -c -d -"), "radeontop -c -d -")


if __name__ == "__main__":
    unittest.main()
