# Changelog

## Unreleased

These changes are on `main` and are not part of `v0.1.0-rc2`.

- The `amd` GPU provider, and `auto` when it picks radeontop, run `radeontop -c` (colour output) (#8).
- The installer no longer adds the `intel_gpu_top` sudo rule unless you pass `--with-intel-gpu-sudo`. The rule
  names only `/usr/bin/intel_gpu_top`, after ownership and package checks. A changed Rack `config` is backed up
  before it is replaced (#9).
- The sudo rule is changed in one locked, verified root step. An old unsafe rule is removed when sudo needs no
  password; `uninstall.sh` removes your rule or says what is left, and exits with 3 then (#10).
  See [README, Intel GPU pane and sudo](README.md#intel-gpu-pane-and-sudo).
- Security: backport of CVE-2026-121604 to the pinned wlroots 0.17.4 (#2).
- Clipboard: a plain folder or file path copied in the Rack stays plain text on the host and is no longer
  offered as a file list.
- The built `bin/sc7-clipboard-bridge` is no longer in the repository; `./install.sh` builds it, as before. If
  `git pull` stops because of your local build, run `git checkout -- bin/sc7-clipboard-bridge`, pull again, then
  run `./install.sh`.
- Diagnostics: the render damage trace tool consumes its capture trigger without a race (#7).

Earlier releases: [GitHub releases](https://github.com/SC7Labs/sc7-rack/releases).
