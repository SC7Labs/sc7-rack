#!/usr/bin/env bash
# Build the pinned Sway (patches/SWAY_VERSION) with the authenticated Rack input policy, using only
# Rack's private wlroots library. Neither system Sway nor system wlroots change.
set -euo pipefail

die() { echo "SC7 Rack Sway: $*" >&2; exit 1; }
info() { echo "SC7 Rack Sway: $*"; }

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SOURCE="$ROOT/vendor/sway"
BUILD="$SOURCE/build"
SWAY="$BUILD/sway/sway"
PATCH="$ROOT/patches/sway-sc7labs-rack.patch"
POPUP_PATCH="$ROOT/patches/sway-popup-lifecycle.patch"
SHM_PATCH="$ROOT/patches/sway-shm-input.patch"
BASE_FILE="$ROOT/patches/SWAY_BASE_REVISION"
VERSION_FILE="$ROOT/patches/SWAY_VERSION"
# Upstream base upgrades: an authentic checkout of the previous pinned Sway (identified by its patch IDs) is kept
# under a tag and moved to the new pin. The 1.9 popup/SHM migrations apply only while their patches exist.
RETIRED_BASE_FILE="$ROOT/patches/SWAY_RETIRED_BASE_REVISION"
RETIRED_IDS_FILE="$ROOT/patches/SWAY_RETIRED_PATCH_IDS"
RETIRED_GENERATIONS_FILE="$ROOT/patches/SWAY_RETIRED_GENERATIONS"
WLROOTS_BUILD="$ROOT/vendor/wlroots/build"
WLROOTS_LIBRARY="libwlroots.so.12"
[[ -f "$ROOT/patches/WLROOTS_LIBRARY" ]] && WLROOTS_LIBRARY="$(tr -d '[:space:]' < "$ROOT/patches/WLROOTS_LIBRARY")"
WLROOTS_LIB="$WLROOTS_BUILD/$WLROOTS_LIBRARY"
# libwlroots-0.18.so -> pkg-config name wlroots-0.18; the 0.17 libwlroots.so.12 -> wlroots
WLROOTS_PC="wlroots"
[[ "$WLROOTS_LIBRARY" =~ ^lib(wlroots-[0-9.]+[0-9])\.so$ ]] && WLROOTS_PC="${BASH_REMATCH[1]}"
SWAY_VERSION="1.9"
[[ -f "$VERSION_FILE" ]] && SWAY_VERSION="$(tr -d '[:space:]' < "$VERSION_FILE")"
[[ "$SWAY_VERSION" =~ ^[0-9]+\.[0-9]+(\.[0-9]+)?$ ]] || die "Invalid pinned Sway version"
LEGACY=false
[[ -f "$POPUP_PATCH" && -f "$SHM_PATCH" ]] && LEGACY=true
POPUP_PATCH_ID="" PARTIAL_PATCH_ID="" EXPECTED_POPUP_TREE="" EXPECTED_PARTIAL_TREE=""
WLROOTS_STAMP="$WLROOTS_BUILD/.sc7-patch-id"
STAMP="$BUILD/.sc7-patch-id"
INSTALL_DEPS=false
FORCE_REBUILD=false
CHECK_ONLY=false


for arg in "$@"; do
    case "$arg" in
        --install-deps) INSTALL_DEPS=true ;;
        --force-rebuild) FORCE_REBUILD=true ;;
        --check) CHECK_ONLY=true ;;
        *) die "Unknown option: $arg" ;;
    esac
done
if [[ "$CHECK_ONLY" == true && ( "$INSTALL_DEPS" == true || "$FORCE_REBUILD" == true ) ]]; then
    die "--check cannot be combined with build options"
fi

[[ -f "$BASE_FILE" && -f "$PATCH" ]] ||
    die "Pinned source or Rack Sway patch is missing"
[[ -f "$WLROOTS_LIB" && -f "$WLROOTS_STAMP" ]] ||
    die "Rack-local wlroots is missing; run ./scripts/bootstrap-wlroots.sh first"
BASE_SHA="$(tr -d '[:space:]' < "$BASE_FILE")"
[[ "$BASE_SHA" =~ ^[0-9a-f]{40}$ ]] || die "Invalid pinned Sway revision"
SWAY_PATCH_ID="$(git patch-id --stable < "$PATCH" | awk '{print $1}')"
if [[ "$LEGACY" == true ]]; then
    POPUP_PATCH_ID="$(git patch-id --stable < "$POPUP_PATCH" | awk '{print $1}')"
    # The first VM bootstrap committed the popup handlers but left the protocol
    # version change unstaged. Identify that precise intermediate source state from
    # the tracked historical popup patch so it can be completed without accepting other edits.
    PARTIAL_PATCH_ID="$(awk '/^diff --git a\/sway\/server\.c b\/sway\/server\.c$/ { exit } { print }' "$POPUP_PATCH" |
        git patch-id --stable | awk '{print $1}')"
fi
WLROOTS_PATCH_ID="$(git patch-id --stable < "$ROOT/patches/wlroots-sc7labs-rack.patch" | awk '{print $1}')"
[[ "$SWAY_PATCH_ID" =~ ^[0-9a-f]{40}$ && "$WLROOTS_PATCH_ID" =~ ^[0-9a-f]{40}$ &&
   ( "$LEGACY" == false || ( "$POPUP_PATCH_ID" =~ ^[0-9a-f]{40}$ && "$PARTIAL_PATCH_ID" =~ ^[0-9a-f]{40}$ &&
                             "$SWAY_PATCH_ID" != "$PARTIAL_PATCH_ID" ) ) ]] ||
    die "Could not identify tracked patches"
[[ "$(tr -d '[:space:]' < "$WLROOTS_STAMP")" == "$WLROOTS_PATCH_ID" ]] ||
    die "Rack-local wlroots build is stale; rerun ./scripts/bootstrap-wlroots.sh"
EXPECTED_STAMP="$SWAY_PATCH_ID $WLROOTS_PATCH_ID"

prepare_expected_trees() {
    [[ -d "$SOURCE/.git" ]] || die "Sway source is not a Git checkout: $SOURCE"
    local temporary index
    temporary="$(mktemp -d "${TMPDIR:-/tmp}/sc7-sway-index.XXXXXXXX")" ||
        die "Could not create a temporary Sway index"
    index="$temporary/index"
    if [[ "$LEGACY" == false ]]; then
        GIT_INDEX_FILE="$index" git -C "$SOURCE" read-tree "$BASE_SHA" ||
            die "Could not read the pinned Sway tree"
        GIT_INDEX_FILE="$index" git -C "$SOURCE" apply --cached "$PATCH" ||
            die "Could not reconstruct the complete Rack Sway patch"
        EXPECTED_FULL_TREE="$(GIT_INDEX_FILE="$index" git -C "$SOURCE" write-tree)" ||
            die "Could not identify the expected Sway tree"
        rm -f -- "$index"
        rmdir -- "$temporary"
        return
    fi
    GIT_INDEX_FILE="$index" git -C "$SOURCE" read-tree "$BASE_SHA" ||
        die "Could not read the pinned Sway tree"
    awk '/^diff --git a\/sway\/server\.c b\/sway\/server\.c$/ { exit } { print }' "$POPUP_PATCH" |
        GIT_INDEX_FILE="$index" git -C "$SOURCE" apply --cached - ||
        die "Could not reconstruct the previous partial popup patch"
    EXPECTED_PARTIAL_TREE="$(GIT_INDEX_FILE="$index" git -C "$SOURCE" write-tree)" ||
        die "Could not identify the previous partial Sway tree"
    GIT_INDEX_FILE="$index" git -C "$SOURCE" read-tree "$BASE_SHA" ||
        die "Could not reset the temporary Sway index"
    GIT_INDEX_FILE="$index" git -C "$SOURCE" apply --cached "$POPUP_PATCH" ||
        die "Could not reconstruct the tracked popup patch"
    EXPECTED_POPUP_TREE="$(GIT_INDEX_FILE="$index" git -C "$SOURCE" write-tree)" ||
        die "Could not identify the previous complete popup tree"
    GIT_INDEX_FILE="$index" git -C "$SOURCE" apply --cached "$SHM_PATCH" ||
        die "Could not reconstruct the incremental SHM policy"
    local incremental_tree
    incremental_tree="$(GIT_INDEX_FILE="$index" git -C "$SOURCE" write-tree)"
    GIT_INDEX_FILE="$index" git -C "$SOURCE" read-tree "$BASE_SHA"
    GIT_INDEX_FILE="$index" git -C "$SOURCE" apply --cached "$PATCH" ||
        die "Could not reconstruct the complete Rack Sway patch"
    EXPECTED_FULL_TREE="$(GIT_INDEX_FILE="$index" git -C "$SOURCE" write-tree)" ||
        die "Could not identify the expected Sway tree"
    [[ "$incremental_tree" == "$EXPECTED_FULL_TREE" ]] ||
        die "Incremental SHM policy does not match the complete Rack Sway patch"
    rm -f -- "$index"
    rmdir -- "$temporary"
}

staged_patch_id() {
    git -C "$SOURCE" diff --cached --binary "$BASE_SHA" |
        git patch-id --stable | awk '{print $1}'
}

retired_sway_generations() {
    # "<base> <patch-id>" lines: patches/SWAY_RETIRED_GENERATIONS (e.g. the 1.9 production Rack moving straight to the
    # current pin), then the older single-base files.
    [[ -f "$RETIRED_GENERATIONS_FILE" ]] && grep -vE '^[[:space:]]*(#|$)' "$RETIRED_GENERATIONS_FILE"
    if [[ -f "$RETIRED_BASE_FILE" && -f "$RETIRED_IDS_FILE" ]]; then
        local base id
        base="$(tr -d '[:space:]' < "$RETIRED_BASE_FILE")"
        while read -r id; do [[ -n "$id" ]] && printf '%s %s\n' "$base" "$id"; done < "$RETIRED_IDS_FILE"
    fi
    return 0
}

move_retired_sway_source() {
    [[ -d "$SOURCE/.git" ]] || return 0
    local retired="" head actual_id base id on_known_base=false
    head="$(git -C "$SOURCE" rev-parse HEAD)" || return 0
    git -C "$SOURCE" merge-base --is-ancestor "$BASE_SHA" "$head" 2>/dev/null && return 0
    while read -r base id; do
        [[ "$base" =~ ^[0-9a-f]{40}$ && "$id" =~ ^[0-9a-f]{40}$ ]] || die "Invalid retired Sway generation"
        git -C "$SOURCE" merge-base --is-ancestor "$base" "$head" 2>/dev/null || continue
        on_known_base=true
        if [[ "$head" == "$base" ]]; then
            retired="$base"; break
        fi
        actual_id="$(git -C "$SOURCE" diff --binary "$base" "$head" | git patch-id --stable | awk '{print $1}')"
        if [[ "$actual_id" == "$id" ]]; then
            retired="$base"; break
        fi
    done < <(retired_sway_generations)
    if [[ -z "$retired" ]]; then
        [[ "$on_known_base" == true ]] && die "Sway changes on the retired base do not match a supported Rack patch"
        return 0
    fi
    git -C "$SOURCE" diff --quiet && git -C "$SOURCE" diff --cached --quiet ||
        die "Sway has uncommitted tracked source changes; the base upgrade preserves owner work and stops"
    info "Moving the authentic Sway source from ${retired:0:12} to the pinned $SWAY_VERSION ($BASE_SHA)..."
    git -C "$SOURCE" tag -f "sc7-retired-${head:0:12}" "$head" >/dev/null || die "Could not preserve the retired Sway source"
    if ! git -C "$SOURCE" cat-file -e "$BASE_SHA^{commit}" 2>/dev/null; then
        git -C "$SOURCE" fetch --depth 1 origin tag "$SWAY_VERSION" || die "Could not fetch Sway $SWAY_VERSION"
    fi
    git -C "$SOURCE" checkout -q --detach "$BASE_SHA" || die "Could not check out the pinned Sway"
    # a new upstream release never reuses the generated build graph (its cached dependency probes and paths)
    [[ "$BUILD" == "$SOURCE/build" ]] && rm -rf -- "$BUILD"
}

recover_partial_popup_patch() {
    [[ "$LEGACY" == true && -d "$SOURCE/.git" ]] || return 0
    git -C "$SOURCE" merge-base --is-ancestor "$BASE_SHA" HEAD || return 0
    local current_head actual_id
    current_head="$(git -C "$SOURCE" rev-parse HEAD)"
    [[ "$current_head" != "$BASE_SHA" ]] || return 0
    actual_id="$(git -C "$SOURCE" diff --binary "$BASE_SHA" HEAD |
        git patch-id --stable | awk '{print $1}')"
    [[ "$actual_id" == "$PARTIAL_PATCH_ID" &&
       "$(git -C "$SOURCE" rev-parse 'HEAD^{tree}')" == "$EXPECTED_PARTIAL_TREE" ]] || return 0
    git -C "$SOURCE" diff --cached --quiet || return 0
    [[ "$(git -C "$SOURCE" diff --name-only)" == sway/server.c ]] || return 0
    [[ "$(git -C "$SOURCE" show HEAD:sway/server.c |
        grep -c '^#define SWAY_XDG_SHELL_VERSION 2$')" == 1 ]] || return 0
    cmp -s "$SOURCE/sway/server.c" <(
        git -C "$SOURCE" show HEAD:sway/server.c |
            sed 's/^#define SWAY_XDG_SHELL_VERSION 2$/#define SWAY_XDG_SHELL_VERSION 3/'
    ) || return 0

    info "Completing the interrupted authenticated popup patch..."
    git -C "$SOURCE" add -- sway/server.c
    [[ "$(staged_patch_id)" == "$POPUP_PATCH_ID" ]] ||
        die "Recovered popup patch does not match the tracked patch"
    [[ "$(git -C "$SOURCE" write-tree)" == "$EXPECTED_POPUP_TREE" ]] ||
        die "Recovered popup tree does not match the tracked patch"
    git -C "$SOURCE" diff --quiet ||
        die "Recovered popup patch left unstaged tracked changes"
    git -C "$SOURCE" -c user.name='SC7 Rack build' \
        -c user.email='build@sc7.invalid' commit --no-gpg-sign \
        -m 'fix(xdg-shell): expose popup reposition protocol' >/dev/null ||
        die "Could not commit recovered popup patch"
}

verify_source() {
    [[ -d "$SOURCE/.git" ]] || die "Sway source is not a Git checkout: $SOURCE"
    git -C "$SOURCE" diff --quiet && git -C "$SOURCE" diff --cached --quiet ||
        die "Sway has uncommitted tracked source changes"
    git -C "$SOURCE" merge-base --is-ancestor "$BASE_SHA" HEAD ||
        die "Sway source does not descend from the pinned revision"
    local current_head actual_id
    current_head="$(git -C "$SOURCE" rev-parse HEAD)"
    if [[ "$current_head" == "$BASE_SHA" ]]; then
        SOURCE_PATCH_ID=""
        return
    fi
    actual_id="$(git -C "$SOURCE" diff --binary "$BASE_SHA" HEAD | git patch-id --stable | awk '{print $1}')"
    local actual_tree
    actual_tree="$(git -C "$SOURCE" rev-parse 'HEAD^{tree}')"
    if [[ "$actual_id" == "$SWAY_PATCH_ID" && "$actual_tree" == "$EXPECTED_FULL_TREE" ]] ||
       [[ "$LEGACY" == true && "$actual_id" == "$POPUP_PATCH_ID" && "$actual_tree" == "$EXPECTED_POPUP_TREE" ]]; then
        SOURCE_PATCH_ID="$actual_id"
    else
        die "Sway source does not match the tracked Rack patch"
    fi
}

verify_binary() {
    [[ -x "$SWAY" && -f "$STAMP" ]] || return 1
    [[ "$(cat "$STAMP")" == "$EXPECTED_STAMP" ]] || return 1
    local linkage
    linkage="$(LD_LIBRARY_PATH="$WLROOTS_BUILD${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" ldd "$SWAY")" || return 1
    [[ "$linkage" == *"$WLROOTS_LIB"* && "$linkage" != *"not found"* ]] || return 1
    LD_LIBRARY_PATH="$WLROOTS_BUILD${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}" \
        "$SWAY" --version | grep -q "^sway version ${SWAY_VERSION//./\\.}-"
}

if [[ "$CHECK_ONLY" == true ]]; then
    prepare_expected_trees
    verify_source
    [[ "$SOURCE_PATCH_ID" == "$SWAY_PATCH_ID" ]] && verify_binary ||
        die "Rack-local Sway source or build is missing or stale"
    info "Verified pinned Sway, popup/SHM policy, and Rack-local wlroots linkage."
    exit 0
fi

if [[ ! -d "$SOURCE/.git" ]]; then
    [[ ! -e "$SOURCE" ]] || die "Unverified existing Sway directory: $SOURCE"
    mkdir -p "$ROOT/vendor"
    info "Cloning pinned Sway $SWAY_VERSION into vendor/sway..."
    git clone --depth 1 --branch "$SWAY_VERSION" https://github.com/swaywm/sway.git "$SOURCE" ||
        die "Sway clone failed"
    [[ "$(git -C "$SOURCE" rev-parse HEAD)" == "$BASE_SHA" ]] ||
        die "Sway $SWAY_VERSION tag does not match pinned revision"
fi

move_retired_sway_source
prepare_expected_trees
recover_partial_popup_patch
verify_source
if [[ "$SOURCE_PATCH_ID" != "$SWAY_PATCH_ID" ]]; then
    if [[ "$LEGACY" == true && "$SOURCE_PATCH_ID" == "$POPUP_PATCH_ID" ]]; then
        info "Adding authenticated SHM input policy to the previous clean Rack Sway..."
        source_patch="$SHM_PATCH"
    else
        source_patch="$PATCH"
    fi
    git -C "$SOURCE" apply --check "$source_patch" || die "Rack Sway patch does not apply"
    git -C "$SOURCE" apply --index "$source_patch"
    [[ "$(staged_patch_id)" == "$SWAY_PATCH_ID" ]] ||
        die "Staged Rack Sway patch does not match the tracked patch"
    [[ "$(git -C "$SOURCE" write-tree)" == "$EXPECTED_FULL_TREE" ]] ||
        die "Staged Rack Sway tree does not match the tracked patch"
    git -C "$SOURCE" diff --quiet ||
        die "Rack Sway patch left unstaged tracked changes"
    git -C "$SOURCE" -c user.name='SC7 Rack build' \
        -c user.email='build@sc7.invalid' commit --no-gpg-sign \
        -m 'fix(rack): preserve popup lifecycle and use SHM client inputs' >/dev/null ||
        die "Could not commit local Rack Sway patch"
    verify_source
    [[ "$SOURCE_PATCH_ID" == "$SWAY_PATCH_ID" ]] || die "Rack Sway patch verification failed"
fi

if [[ "$FORCE_REBUILD" == false ]] && verify_binary; then
    info "Verified local Sway build already present."
    exit 0
fi

for tool in meson ninja pkg-config cc wayland-scanner ldd; do
    command -v "$tool" >/dev/null 2>&1 || die "Missing build tool: $tool"
done

# Meson's uninstalled pkg-config file points at the private headers/library,
# while its installed file carries the feature variables Sway requires. Merge
# those into a private file; no system pkg-config files are changed.
LOCAL_PC_DIR="$SOURCE/.sc7-pkgconfig"
mkdir -p "$LOCAL_PC_DIR"
[[ -f "$WLROOTS_BUILD/meson-uninstalled/${WLROOTS_PC}-uninstalled.pc" &&
   -f "$WLROOTS_BUILD/meson-private/${WLROOTS_PC}.pc" ]] ||
    die "Rack-local wlroots pkg-config metadata is missing"
pc_tmp="$(mktemp "$LOCAL_PC_DIR/${WLROOTS_PC}.pc.XXXXXXXX")" || die "Could not create private pkg-config metadata"
cat "$WLROOTS_BUILD/meson-uninstalled/${WLROOTS_PC}-uninstalled.pc" > "$pc_tmp"
grep '^have_' "$WLROOTS_BUILD/meson-private/${WLROOTS_PC}.pc" >> "$pc_tmp"
mv -f -- "$pc_tmp" "$LOCAL_PC_DIR/${WLROOTS_PC}.pc"

# An optional dependency prefix supports builds without root access; a normal
# installer uses the system development packages instead.
export PKG_CONFIG_PATH="$LOCAL_PC_DIR${SC7_SWAY_DEP_PREFIX:+:$SC7_SWAY_DEP_PREFIX/usr/lib/$(uname -m)-linux-gnu/pkgconfig}${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
export LD_LIBRARY_PATH="$WLROOTS_BUILD${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
# System compiler launchers may use a cache outside the workspace. Keep this
# private build independent of that cache and its permissions.
export CCACHE_DISABLE=1

declare -A APT_PACKAGES=(
    [json-c]=libjson-c-dev [libevdev]=libevdev-dev
    [libpcre2-8]=libpcre2-dev [wayland-server]=libwayland-dev
    [wayland-client]=libwayland-dev [wayland-cursor]=libwayland-dev
    [wayland-protocols]=wayland-protocols [xkbcommon]=libxkbcommon-dev
    [cairo]=libcairo2-dev [pango]=libpango1.0-dev
    [pangocairo]=libpango1.0-dev [pixman-1]=libpixman-1-dev
    [libdrm]=libdrm-dev
)
REQUIRED_PC=(json-c libevdev libpcre2-8 wayland-server wayland-client
    wayland-cursor wayland-protocols xkbcommon cairo pango pangocairo pixman-1 libdrm "$WLROOTS_PC")
missing=()
packages=()
for dependency in "${REQUIRED_PC[@]}"; do
    if ! pkg-config --exists "$dependency"; then
        missing+=("$dependency")
        if [[ -n "${APT_PACKAGES[$dependency]:-}" ]]; then
            packages+=("${APT_PACKAGES[$dependency]}")
        fi
    fi
done
# Sway includes this header even with wlroots' libinput backend disabled.
if [[ ! -f /usr/include/libinput.h &&
      ( -z "${SC7_SWAY_DEP_PREFIX:-}" || ! -f "$SC7_SWAY_DEP_PREFIX/usr/include/libinput.h" ) ]]; then
    missing+=(libinput-header)
    packages+=(libinput-dev)
fi
if (( ${#packages[@]} > 0 )); then
    mapfile -t packages < <(printf '%s\n' "${packages[@]}" | sort -u)
fi
if (( ${#packages[@]} > 0 )) && [[ "$INSTALL_DEPS" == true ]]; then
    "$ROOT/scripts/install-packages.sh" "${packages[@]}" ||
        die "Could not install Sway build dependencies; rerun ./install.sh after fixing the package error"
    missing=()
    for dependency in "${REQUIRED_PC[@]}"; do
        pkg-config --exists "$dependency" || missing+=("$dependency")
    done
    [[ -f /usr/include/libinput.h ||
       ( -n "${SC7_SWAY_DEP_PREFIX:-}" && -f "$SC7_SWAY_DEP_PREFIX/usr/include/libinput.h" ) ]] ||
        missing+=(libinput-header)
fi
if (( ${#missing[@]} > 0 )); then
    die "Missing Sway build dependencies: ${missing[*]}. Run: sudo apt-get install ${packages[*]}; then rerun ./install.sh"
fi

if [[ -n "${SC7_SWAY_DEP_PREFIX:-}" ]]; then
    local_lib="$SC7_SWAY_DEP_PREFIX/usr/lib/$(uname -m)-linux-gnu"
    # Meson parses these strings as shell words. Escape spaces in the repo
    # path so each -I/-L argument remains a single path.
    escaped_prefix="${SC7_SWAY_DEP_PREFIX// /\\ }"
    escaped_lib="${local_lib// /\\ }"
    export CFLAGS="-I${escaped_prefix}/usr/include -I${escaped_prefix}/usr/include/json-c -I${escaped_prefix}/usr/include/libevdev-1.0 ${CFLAGS:-}"
    export LDFLAGS="-L${escaped_lib} ${LDFLAGS:-}"
fi
# Link the Rack Sway with a run path to its private wlroots: it then needs no LD_LIBRARY_PATH, which every program
# started inside the Rack would inherit (a distribution program built on the same wlroots series would otherwise load
# the Rack's nested-only library).
export LDFLAGS="-Wl,-rpath,${WLROOTS_BUILD// /\\ } ${LDFLAGS:-}"
meson_extra=()
# Sway 1.9 had its own xwayland option; from 1.10 it follows wlroots and the Rack config disables Xwayland at runtime.
xwayland_option=()
grep -q "option('xwayland'" "$SOURCE/meson_options.txt" 2>/dev/null && xwayland_option=(-Dxwayland=disabled)
if [[ -n "${SC7_SWAY_DEP_PREFIX:-}" ]]; then
    # Explicit options also refresh a build directory configured before the
    # local dependency prefix was available.
    meson_extra+=("-Dc_args=$CFLAGS" "-Dc_link_args=$LDFLAGS")
else
    meson_extra+=("-Dc_link_args=$LDFLAGS")
fi

if [[ -f "$BUILD/build.ninja" && "$FORCE_REBUILD" == true ]]; then
    # A forced rebuild must not inherit an earlier environment: --reconfigure keeps Meson's cached dependency
    # lookups (include/library paths of a previous dependency prefix), which ended up in Sway's RUNPATH.
    meson setup --wipe "$BUILD" "$SOURCE" --buildtype=release \
        -Dman-pages=disabled "${xwayland_option[@]}" -Dtray=disabled \
        -Dswaybar=false -Dswaynag=false -Dgdk-pixbuf=disabled "${meson_extra[@]}" ||
        die "Sway Meson configuration failed (forced rebuild)"
elif [[ -f "$BUILD/build.ninja" ]]; then
    meson setup --reconfigure "$BUILD" "$SOURCE" \
        -Dman-pages=disabled "${xwayland_option[@]}" -Dtray=disabled \
        -Dswaybar=false -Dswaynag=false -Dgdk-pixbuf=disabled "${meson_extra[@]}"
else
    if ! meson setup "$BUILD" "$SOURCE" --buildtype=release \
        -Dman-pages=disabled "${xwayland_option[@]}" -Dtray=disabled \
        -Dswaybar=false -Dswaynag=false -Dgdk-pixbuf=disabled "${meson_extra[@]}"; then
        [[ -d "$BUILD/meson-private" ]] || die "Sway Meson configuration failed"
    fi
    if [[ ! -f "$BUILD/build.ninja" ]]; then
        [[ -d "$BUILD/meson-private" ]] || die "Sway Meson did not create build.ninja"
        info "Recovering incomplete Sway Meson configuration..."
        meson setup --wipe "$BUILD" "$SOURCE" --buildtype=release \
            -Dman-pages=disabled "${xwayland_option[@]}" -Dtray=disabled \
            -Dswaybar=false -Dswaynag=false -Dgdk-pixbuf=disabled "${meson_extra[@]}" ||
            die "Sway Meson configuration failed after recovery"
    fi
    [[ -f "$BUILD/build.ninja" ]] || die "Sway Meson did not create build.ninja"
fi
ninja -C "$BUILD" sway/sway

# Publish the stamp only after the binary is built and resolves private
# wlroots. This prevents an interrupted rebuild from passing --check.
[[ -x "$SWAY" ]] || die "Local Sway binary was not built"
linkage="$(ldd "$SWAY")" || die "Could not inspect local Sway linkage"
[[ "$linkage" == *"$WLROOTS_LIB"* && "$linkage" != *"not found"* ]] ||
    die "Local Sway does not resolve Rack-local wlroots"
"$SWAY" --version | grep -q "^sway version ${SWAY_VERSION//./\\.}-" || die "Unexpected local Sway version"
stamp_tmp="$(mktemp "$BUILD/.sc7-patch-id.XXXXXXXX")" || die "Could not create build stamp"
printf '%s\n' "$EXPECTED_STAMP" > "$stamp_tmp"
mv -f -- "$stamp_tmp" "$STAMP"
verify_binary || die "Built Sway did not pass final validation"
info "Pinned local Sway is ready: $SWAY"
