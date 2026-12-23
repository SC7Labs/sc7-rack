#!/usr/bin/env bash
# Runs the sudo rule test with the real sudo and visudo in a fresh, disposable container.
#
#   tests/integration/run-container.sh [IMAGE] [SUDO_PACKAGE]
#
# IMAGE is an apt-based image (default ubuntu:24.04). SUDO_PACKAGE is "sudo" (default) or "sudo-rs".
# Needs podman (rootless is enough) or docker; CONTAINER_ENGINE chooses one. The checkout is
# mounted read-only, and nothing on this machine is changed.
set -euo pipefail

image="${1:-ubuntu:24.04}"
sudo_package="${2:-sudo}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
engine="${CONTAINER_ENGINE:-}"
if [[ -z "$engine" ]]; then
    for engine in podman docker ""; do
        [[ -z "$engine" ]] || ! command -v "$engine" >/dev/null 2>&1 || break
    done
fi
[[ -n "$engine" ]] || { echo "podman or docker is needed." >&2; exit 2; }
# podman does not assume a registry for short names.
[[ "$image" == */* ]] || image="docker.io/library/$image"

echo "== $engine, $image, $sudo_package"
exec "$engine" run --rm --name "sc7-rack-sudo-test-$$" \
    -e SC7_RACK_CONTAINER_TEST=1 -e SC7_RACK_SUDO_PACKAGE="$sudo_package" \
    -v "$root:/src:ro" "$image" bash /src/tests/integration/sudo_rule_container.sh
