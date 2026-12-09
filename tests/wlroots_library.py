"""The Rack-local wlroots library the tests build and load against (patches/WLROOTS_LIBRARY).

wlroots 0.17 built libwlroots.so.12 plus an unversioned libwlroots.so link; from 0.18 the build produces only
libwlroots-<series>.so. Harness gates and link lines use these names so an upgraded build is tested, not skipped."""
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
_FILE = ROOT / "patches/WLROOTS_LIBRARY"
WLROOTS_LIBRARY = _FILE.read_text(encoding="utf-8").strip() if _FILE.is_file() else "libwlroots.so.12"
# -l:<file> links the exact library file, whatever its soname scheme
WLROOTS_LINK = "-l:" + WLROOTS_LIBRARY
