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

## Before the session — done (Dec 10, 07:48–08:10)

libinput-dev is installed (owner); the final build was made from system packages only
(`--force-rebuild`, no dependency prefix) and `./scripts/acceptance-preflight.sh` reports
"Ready for the live acceptance session." Re-run the preflight right before the session if anything changed.

## The session (about 15 minutes; only what needs your hands and eyes)

Already qualified without you: 29/29 test modules on the final build, the render/resize check (12 host-window resize
cycles each on GLES2 and Pixman, no cross-pane leakage, negative control passed: `tests/render_damage_tests.py` runs
headless), clean rebuild from system packages, your config under `sway -C`, rollback and the in-place migration.

0. Save your work and close the running Rack (its windows close with it).
1. Install from the upgrade checkout:
   `cd ~/projects/sc7-rack-upgrade && ./install.sh` — expect the build to be reused (no compile) and
   "Post-install runtime validation" without ✗.
2. Start "SC7Labs Rack" from the App Library (or run `sc7-rack`). Expect: your usual layout (terminal, Files, Monitor, htop).
   In a Rack terminal: `swaymsg -t get_version` → `1.12`.
3. Input and windows: type in the terminal; click into Files; drag a window border to resize it; resize the Rack
   window itself a few times. Expect: no stale pixels, no lag, focus follows clicks.
4. Clipboard: copy text in a Rack terminal, paste on the host desktop; copy on the host, paste in the Rack.
5. Drag and drop: drag a file from Rack Files into the Rack terminal (path is inserted); drag one back.
6. File opening: in Rack Files, open a text file (opens on the host through `sc7-rack-open-host`).
7. Settings: open "SC7Labs Rack Settings", change nothing, close it.
8. Lifecycle: close the Rack window; start it again (step 2); it comes back with your layout.

Pass = every step as expected. Then tell me "Rack accepted" (or mark sc7-rack PR #4 ready): the integration and the
production install continue autonomously. Any problem: note the step, then roll back (below) — one minute.

## Rollback (any time, about one minute)

```bash
cd ~/projects/opensource\ projects/sc7-rack && ./install.sh
```

then restart the Rack. This re-points everything at the unchanged 0.17.4 checkout; its
verified builds are reused, nothing is rebuilt. No reboot is needed in either direction.
