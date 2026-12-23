# SC7Labs Rack

An integrated developer workstation rack for the **COSMIC Desktop Environment**.

SC7Labs Rack presents **one outer COSMIC window** containing a native, nested Wayland compositor (**Sway / wlroots**) tiling four essential developer views in a crisp 2x2 grid:

```
+-----------------------------------+-----------------------------------+
| Top-Left: GPU Diagnostics         | Top-Right: Workspace Files        |
| GPU monitor (by provider setting) | COSMIC Files ($HOME)              |
+-----------------------------------+-----------------------------------+
| Bottom-Left: System Monitor       | Bottom-Right: Process Monitor     |
| COSMIC Monitor                    | htop                              |
+-----------------------------------+-----------------------------------+
```

---

## Key Features

1. **Native 2x2 Tiled Grid in a Single Window**
   - The entire rack is treated as a single window by the host COSMIC compositor.
   - Resizing, maximizing, moving workspaces, or minimizing preserves the exact 50/50 quadrant split without any position polling loops or hacks.
2. **App-by-App Startup Experience**
   - Each tool tiles sequentially on startup with zero jitter.
3. **Seamless Bidirectional Clipboard Bridge (`sc7-clipboard-bridge`)**
   - Out-of-the-box copy/paste between host COSMIC applications and rack apps.
   - Text copy into and out of the rack.
   - Full file copy/paste: copy files in nested COSMIC Files (`Ctrl+C`) and paste in host COSMIC Files (`Ctrl+V`), and vice-versa.
   - Rich MIME support: preserves `text/plain`, `text/plain;charset=utf-8`, `text/uri-list`, `image/png`, and custom formats.
   - True zero-copy: pipes are directly plumbed across compositors via Wayland file descriptor passing (`SCM_RIGHTS`).
4. **Security & Privacy by Design**
   - **Zero logging of clipboard payloads**: The bridge never inspects, parses, or logs clipboard data.
   - **Zero disk persistence**: Data streams entirely through ephemeral kernel pipe buffers in RAM.
   - **User control**: Clipboard sharing can be enabled or disabled at any time via settings.
5. **Configurable Settings & Autostart**
   - Configure start-at-login (`[x] Start SC7 Rack at login`).
   - Toggle clipboard integration (`[x] Share clipboard with desktop`).
   - Customize default Files folder path (defaults to `$HOME`).
   - Select GPU diagnostics provider (`auto`, `intel`, `nvidia`, `amd`, `custom`).

---

## Architecture

```
Host Desktop: System76 COSMIC Desktop Environment (smithay)
  └─ Host Wayland Socket: $WAYLAND_DISPLAY (dynamically discovered)
       │
       ├─ SC7 Rack Outer Window (wlroots Wayland Backend)
       │    └─ Nested Sway Compositor ($WAYLAND_DISPLAY)
       │         ├─ Top-Left: GPU monitor (in cosmic-term)
       │         ├─ Top-Right: cosmic-files ($FILES_PATH, defaults to $HOME)
       │         ├─ Bottom-Left: cosmic-monitor
       │         └─ Bottom-Right: htop (in cosmic-term)
       │
       └─ SC7 Clipboard Bridge Daemon (sc7-clipboard-bridge)
            ├─ Connects to Host ($SC7_HOST_WAYLAND_DISPLAY) via zwlr_data_control_manager_v1
            └─ Connects to Rack ($WAYLAND_DISPLAY) via zwlr_data_control_manager_v1
```

---

## Clipboard & File Transfer Integration

### Text Copy / Paste
- **Rack -> Host**: Select text in nested terminal or editor -> `Ctrl+Shift+C` -> paste with `Ctrl+V` into any host application.
- **Host -> Rack**: Copy text in host browser, terminal, or document -> `Ctrl+V` inside nested rack terminal or files.

### File Copy / Paste
- **Rack -> Host**: Inside nested COSMIC Files, select file(s) -> `Ctrl+C` -> click host COSMIC Files window or desktop -> `Ctrl+V`. Files are copied/transferred normally via standard `text/uri-list` protocol.
- **Open files**: Double-click a document in Rack's COSMIC Files to open its associated application on the host desktop. You can move that application between monitors; COSMIC Files stays in Rack.
- **Host -> Rack**: In host COSMIC Files, select file(s) -> `Ctrl+C` -> click nested COSMIC Files -> `Ctrl+V`.

---

## Drag-and-Drop (DnD) Across the Rack Boundary

A deep technical audit was conducted regarding cross-compositor Drag-and-Drop between the host COSMIC desktop and the nested rack window.

### Findings Summary
- Wayland Drag-and-Drop (`wl_data_device.start_drag`) is strictly bound to pointer seat grabs, window surfaces, and input event serials.
- Neither `zwlr_data_control_manager_v1` nor `ext_data_control_manager_v1` support DnD (by design, data-control protocols manage only clipboard and primary selection).
- Stock wlroots' Wayland backend (`backend/wayland/backend.c`) does **not** bind the host's `wl_data_device_manager` and has no proxying logic for DnD sessions.
- As a result, transparent cross-boundary DnD cannot work with stock Sway/wlroots without maintaining a custom wlroots fork.
- Full details, protocol traces, and proposed upstream architectural patches are documented in [`docs/DND_RESEARCH.md`](docs/DND_RESEARCH.md).

---

## Platforms

The target is the **COSMIC desktop on Wayland**. Status as of 22 December 2026:

| System | What is known |
|---|---|
| Pop!_OS 26.04 with COSMIC | Rack runs today on an AMD Radeon integrated GPU. That installation was carried over from 24.04: wlroots and Sway were built on 24.04, only the clipboard bridge has been rebuilt on 26.04. A from-scratch install on 26.04 and the acceptance suite there are not recorded. |
| Pop!_OS 24.04 with COSMIC | Clean build and fresh-user installer checks on 1 October 2026 ([record](docs/FRESH_INSTALL_VALIDATION.md)), and earlier use on real hardware. Not re-run on a 24.04 desktop with the installer changes of 22 December. |
| Other distributions | Not tested. |

CI runs offline tests on Ubuntu 24.04, and the sudo rule tests in Ubuntu 24.04 and 26.04 containers. CI has no desktop session and does not build the compositor.

## Installation & Quickstart

### Installation
Use a normal user terminal on **Pop!_OS with the COSMIC Wayland desktop** (see [Platforms](#platforms)).
You need internet access and permission to install packages with `sudo`.
On a fresh system, install Git, clone the repository, then run Rack's installer:

```bash
sudo apt update
sudo apt install -y git
git clone https://github.com/SC7Labs/sc7-rack.git
cd sc7-rack
./install.sh
./bin/sc7-rack
```

Run `./install.sh` without `sudo`; it asks for your password when system packages
are missing. No Git name, email, signing key, or manual development-package setup
is required. Keep the clone in place: the installed launchers use its local builds.

This will:
1. Install missing runtime tools, COSMIC application packages when the desktop is present, and the Python Tkinter dependency for graphical Settings. If COSMIC System Monitor is older than 1.9.0, upgrade it from the configured Pop!_OS packages so the Dashboard shows its CPU, Memory, and Disk cards first.
2. Install missing build requirements, including C headers and EGL/GLES2/GBM development packages, and verify them before compiling. Build patched wlroots locally for SC7Labs DnD and compositor lifecycle, then build a pinned local Sway with the popup lifecycle fix. System wlroots and `/usr/bin/sway` are **never replaced**. Rerunning `./install.sh` resumes verified partial builds.
3. Rebuild `sc7-clipboard-bridge` from source for the current machine.
4. Link binaries into `~/.local/bin` and `~/bin`: `sc7-rack`, `rack`, `sc7-rack-settings`, `sc7-clipboard-bridge`, `sc7-rack-open-host` and `sc7-rack-files`. An existing file with one of these names in those two directories is replaced.
5. Setup Sway configuration in `~/.config/sc7-rack/`.
6. Install FreeDesktop hicolor application icons and `.desktop` launchers for COSMIC App Library.
7. Configure the `rack` shell alias in existing Bash/Zsh settings, preserving a user-defined alias.

The COSMIC App Library entries work immediately, even if your current session
does not yet include `~/.local/bin` in `PATH`. Use `./bin/sc7-rack` from the clone
for the first terminal launch; open a new terminal to load the `rack` alias.
GPU monitoring utilities are optional: Rack keeps all four panes when none is installed.

After installation, verify the local compositor with:

```bash
./scripts/bootstrap-sway.sh --check
```

To update or retry an interrupted installation, run `./install.sh` again.
Your `settings.json` is preserved. The Rack's Sway `config` and `inner.sh` are replaced by the
installed version; if you had changed `config`, the installer first saves your copy beside it
as `config.bak-<date>`.

#### Intel GPU pane and sudo

`intel_gpu_top` needs root. The Intel GPU pane therefore runs `sudo -n intel_gpu_top`, which
works only with a sudo rule. The installer does **not** add that rule unless you ask for it:

```bash
./install.sh --with-intel-gpu-sudo
```

The rule lets your account run exactly `/usr/bin/intel_gpu_top`, with no arguments, without a
password, and nothing else. It is written to `/etc/sudoers.d/sc7-intel-gpu-top` only if:

- every directory and symbolic link on the way to that program is under root's control only;
- the program is an unmodified file of an installed package;
- the system tools used to write the rule pass the same ownership checks;
- `visudo` has accepted the rule.

Each change is one `sudo` call that holds a lock on `/etc/sudoers.d`, so two installations at the
same time cannot leave a partial rule. `scripts/intel-gpu-sudo.sh status` prints the state of the rule:

| State | Exit code | Meaning | `./install.sh` | `./install.sh --with-intel-gpu-sudo` |
|---|---|---|---|---|
| `absent` | 0 | No rule | writes nothing | installs the rule |
| `canonical` | 10 | The rule above, for your account | keeps it | keeps it |
| `legacy` | 11 | Anything else, for example a rule for a program in a home directory | **removes it** | replaces it, or removes it if the new rule is refused |
| `foreign` | 12 | The rule above, for another account | leaves it alone | leaves it alone and reports it |
| `unknown` | 13 | It could not be read without a password | prints how to check it | asks for the password |

**Upgrading:** earlier installers could add this rule without asking, for whichever
`intel_gpu_top` came first in `PATH`; a program you can modify would then run as root without a
password. `./install.sh` removes such a rule when `sudo` needs no password at that moment. It never
asks for one just for this: it prints a line instead. Account names with a dot or a capital letter
are not supported: an old rule for such an account counts as `legacy`, and once it is removed the
installer refuses to add a new one. To check and clean up yourself:

```bash
scripts/intel-gpu-sudo.sh status
scripts/intel-gpu-sudo.sh migrate   # removes a legacy rule, and nothing else
```

`./uninstall.sh` removes your rule and verifies that it is gone. By hand:
`scripts/intel-gpu-sudo.sh remove`, or `sudo rm -f /etc/sudoers.d/sc7-intel-gpu-top`.

For automation:

- `./uninstall.sh` prints one line, `SC7_RACK_SUDO_RULE=<state>`. It exits with 0 for
  `absent`, `removed` and `not-applicable` (nothing suggests that there is a rule), and with 3 for
  `left` and `unverified`: Rack is uninstalled, but a rule remains or may remain. The rule of
  another account counts as `left`. Any other non-zero status means that it stopped early; if
  the line is missing, the rule was not checked.
- `./install.sh` exits with 3 when Rack is installed, but the rule you asked for was not written
  or the removal of a legacy rule failed. Without the option, a rule that could not be read because
  `sudo` needs a password does **not** change the exit status, and an old rule may still be active:
  check with `scripts/intel-gpu-sudo.sh status`.
- `install`, `remove`, `status` and `migrate` never ask for a password without a terminal. Their
  other exit codes are listed at the top of `scripts/intel-gpu-sudo.sh`.

AMD and NVIDIA panes need no sudo rule, and on a machine without Intel tooling or an old rule the
scripts never call `sudo` for it.

The installer checks the actual `cosmic-monitor` executable after the package
step and stops with an explanation if version 1.9.0 or newer is unavailable.
See [Monitor version parity](docs/MONITOR_VERSION_PARITY.md) for the version
difference and its retest.

> **Note:** SC7Labs Rack targets the **COSMIC Desktop Environment on Wayland** (System76 COSMIC).
> Generic Ubuntu/Wayland support is not guaranteed.

The clean build and fresh-user installer checks are recorded in
[`docs/FRESH_INSTALL_VALIDATION.md`](docs/FRESH_INSTALL_VALIDATION.md).


### Launching SC7Labs Rack
Launch via the COSMIC App Menu by clicking **SC7Labs Rack**, or from terminal:
```bash
sc7-rack
# or simply:
rack
```

Rack’s private compositor advertises SHM client buffers by default while
keeping accelerated GLES2 rendering and output allocation on GPU systems.
Plain `rack` uses this policy; no diagnostic flag is needed. Physical A/B
testing on a second test laptop found GLES2 + DMA-BUF inputs corrupt and GLES2 + SHM inputs clean
on the same installation. The SHM-input production policy subsequently passed
repeated dry reinstall testing on that laptop with plain `rack`, including
Dashboard/CPU switching and repeated resizing.

The exact DMA-BUF producer/import/driver defect remains unproven; see the
[source and upstream audit](docs/DMABUF_INPUT_AUDIT.md). Long-session COSMIC
Files validation on the development machine also remained healthy for New Folder,
Copy/Paste, Move To, and Extract operations. The physical A/B evidence and
resize testing are recorded in
[`docs/RENDERER_COMPATIBILITY.md`](docs/RENDERER_COMPATIBILITY.md).

### Exiting
Press **`Super+Shift+Q`** to close the entire rack window and terminate all nested processes cleanly.

---

## Settings & Status

SC7Labs Rack includes a dedicated settings utility `sc7-rack-settings`:

### View Status
```bash
sc7-rack-settings --status
```
Example output:
```
========================================
        SC7Labs Rack Settings
========================================
Status:                      Running (PID 2133265)
[ ] Start SC7Labs Rack at login: Disabled
[x] Share clipboard with desktop: Enabled
Files path:                  /home/user
GPU Provider:                auto
----------------------------------------
Clipboard bridge:            Connected (PID 2133295)
Host Wayland:                wayland-1
Rack Wayland:                wayland-2
========================================
```

Settings are stored in `~/.config/sc7-rack/settings.json`, which reinstalling keeps. A GPU provider or
command change applies the next time Rack starts.

### CLI Configuration
```bash
# Toggle / configure autostart at login
sc7-rack-settings --autostart on
sc7-rack-settings --autostart off

# Toggle / configure desktop clipboard bridge
sc7-rack-settings --share-clipboard on
sc7-rack-settings --share-clipboard off

# Change default Files path
sc7-rack-settings --files-path ~/projects

# Select GPU monitor provider
sc7-rack-settings --gpu-provider intel
sc7-rack-settings --gpu-provider auto
sc7-rack-settings --gpu-provider custom --gpu-command "nvtop"
```

### GUI Dialog
Launch via the COSMIC App Menu by clicking **SC7 Rack Settings**, or from terminal:
```bash
sc7-rack-settings --gui
```

---

## GPU Diagnostics & Hardware Providers

The top-left quadrant hosts hardware GPU diagnostics. SC7 Rack supports configurable GPU providers:

| Provider | Command / Tool | What is tested |
|---|---|---|
| `auto` (default) | The first **installed** tool of: `intel_gpu_top`, `nvidia-smi`, `nvtop`, `radeontop` | Order among `nvidia-smi`, `nvtop` and `radeontop` covered by an offline test |
| `intel` | `sudo -n intel_gpu_top` | Used on Intel Arc hardware. The current sudo rule (22 December 2026) is tested in containers, not re-run on Intel hardware |
| `nvidia` | `nvidia-smi -l 1`, else `nvtop` | Not tested on NVIDIA hardware |
| `amd` | `radeontop -c` | Run on AMD Radeon integrated graphics (Ryzen 9 9950X3D): load, memory and clocks, colour output |
| `custom` | The command set with `--gpu-command` | Not tested with any particular command |

`auto` does not detect the GPU: on an AMD or NVIDIA machine that also has `intel_gpu_top` installed it picks
the Intel pane. Choose the provider explicitly there.

---

## Acceptance Checks

`tests/acceptance_tests.sh` has 41 numbered gates. It is not run in CI: it needs an installed Rack with its
local builds, a COSMIC session with Rack running, and `wl-copy`/`wl-paste`.

```bash
./tests/acceptance_tests.sh
```

It acts on your live session: it uses the clipboard, restarts Rack's clipboard bridge, and changes settings.
Afterwards check `sc7-rack-settings --status`: start at login is left **off** and clipboard sharing **on**.

A passing count does not mean 41 behaviours were verified:

| Gates | What they really check |
|---|---|
| 5, 27, 32 | Always pass |
| 7-10, 18-20, 26, 31, 33, 35-39 | Only that repository files exist or contain certain text |
| 1-3, 6, 16, 17, 40 | That files, commands, links, the shell alias and the built library are present |
| 4 | The Sway configuration parses, if Rack's Sway is built; otherwise only that the files exist |
| 11-15 | `sc7-rack-settings` commands |
| 21-25, 28-30 | The clipboard bridge between the host and Rack displays, driven by `wl-copy`/`wl-paste` (gate 28 uses 2 MB), not by clicking in COSMIC Files |
| 34 | `tests/cosmic_files_parity_tests.sh`, see [COSMIC Files parity](docs/COSMIC_FILES_PARITY.md) |
| 41 | The host-open tests, with fake host applications |
