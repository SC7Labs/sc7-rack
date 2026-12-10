# Live acceptance: wlroots 0.20.2 / Sway 1.12 (one session)

Prepared December 9, 2026 for the owner's single live session. It replaces separate
sessions for steps 1 (0.18/1.10) and 2 (0.19/1.11): step 3 goes directly to the current
upstream releases.

## What is already qualified offline

- All 29 test modules pass on wlroots 0.20.2 / Sway 1.12, including the render
  diagnostics (protocol trace, input lifetime, output experiment, frame correlation,
  diagnostic workflow) and the new buffer-age cross-check against wlroots' own damage
  history. Only `render_damage_tests` needs a live session (below).
- The Rack patch applies to 0.20.2; the CVE-2026-121604 WM_CLASS bound is upstream since
  0.20.2. The Sway patch applies to 1.12 unchanged.
- Nested-only build (`-Dxwayland=disabled -Dbackends=`); Sway carries an RPATH to the
  Rack's wlroots, so the distribution's `libwlroots-0.19` cannot be loaded by mistake.
- Your current `~/.config/sc7-rack/config` validates under Sway 1.12 (`sway -C`, exit 0,
  no warnings). Installation preserves existing configuration files.
- Rollback: installing from one checkout and then from another leaves your home
  byte-identical to an install from the second checkout only (symlinks, desktop entries,
  icons, shell aliases; checked in a sandbox home, 16 files, no differences).

## Before the session (owner, once)

1. APT build inputs (owner packet step 4), so the build uses the distribution's packages
   instead of private extracted copies:

   ```bash
   sudo apt-get install --no-install-recommends libdrm-dev libgbm-dev libudev-dev libjson-c-dev libevdev-dev
   sudo apt-mark manual libdrm-dev libgbm-dev libudev-dev libjson-c-dev libevdev-dev
   ```

2. Clean, reproducible build from the step 3 branch (no private prefixes):

   ```bash
   cd ~/projects/sc7-rack-upgrade && git switch upgrade/sway-1.12-wlroots-0.20
   ./scripts/bootstrap-wlroots.sh --force-rebuild && ./scripts/bootstrap-sway.sh --force-rebuild
   readelf -d vendor/sway/build/sway/sway | grep RUNPATH   # only .../sc7-rack-upgrade/vendor/wlroots/build
   ```

3. Readiness check (read-only; must end with "Ready for the live acceptance session."):

   ```bash
   ./scripts/acceptance-preflight.sh
   ```

## The session

Your production Rack (`~/projects/opensource projects/sc7-rack`, wlroots 0.17.4 / Sway 1.9)
is never modified; its builds stay in place for rollback.

1. Save work and close the running Rack windows.
2. Install from the upgrade checkout: `cd ~/projects/sc7-rack-upgrade && ./install.sh`
   (re-points `~/.local/bin`, `~/bin`, desktop entries and icons; existing settings kept).
3. Start the Rack as usual. Checklist, in order:
   - `swaymsg -t get_version` reports 1.12; Settings opens; outputs and scaling unchanged.
   - Terminal, COSMIC Files, browser: open, type, resize, close; popups and menus.
   - Drag and drop: Files to terminal and back; a drop onto a closing window.
   - Clipboard both ways between Rack and the host desktop (bridge).
   - Live render diagnostic (needs COSMIC System Monitor open):
     `python3 tests/render_damage_tests.py` from the upgrade checkout.
   - Leave it running 30 minutes of normal use, then
     `./scripts/diagnose-live-rack.sh` and keep its output for the record.
4. Accept: keep it. AutoPatch records the component versions at the next cycle.

## Rollback (any time, about one minute)

```bash
cd ~/projects/opensource\ projects/sc7-rack && ./install.sh
```

then restart the Rack. This re-points everything at the unchanged 0.17.4 checkout; its
verified builds are reused, nothing is rebuilt. No reboot is needed in either direction.
