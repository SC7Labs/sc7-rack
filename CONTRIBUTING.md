# Contributing to SC7Labs Rack

SC7Labs Rack is maintained by one person. Reports and small, focused changes are welcome; replies may take a while.

Security problems go through [private vulnerability reporting](https://github.com/SC7Labs/sc7-rack/security/advisories/new),
not issues or pull requests. See [SECURITY.md](SECURITY.md).

## Changes

- `main` is the only long-lived branch. Each change is a short-lived branch and one pull request, which is
  squash-merged; the branch is then deleted.
- Keep the README and docs to what has been tested. Say which OS, desktop and GPU you used.
- `./install.sh` rebuilds `bin/sc7-clipboard-bridge`, which is tracked. Do not commit your local build:
  `git checkout -- bin/sc7-clipboard-bridge`.

## Tests

The offline tests need no desktop session and install nothing. CI runs the modules listed in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml); run the ones for the area you change, for example:

```bash
python3 -m compileall -q scripts tests
python3 tests/fresh_install_tests.py
python3 tests/gpu_provider_tests.py
```

If you change `scripts/intel-gpu-sudo.sh`, the installer or the uninstaller, also run the sudo rule tests in a
disposable container (needs podman or docker; it downloads images and packages):

```bash
tests/integration/run-container.sh ubuntu:24.04 sudo
tests/integration/run-container.sh ubuntu:26.04 sudo-rs
```

Other modules in `tests/` need the locally built wlroots or Sway, compilers or extra packages and are not run in CI.

Contributions are under the [MIT License](LICENSE).
