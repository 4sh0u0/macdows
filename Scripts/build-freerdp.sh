#!/usr/bin/env bash
# build-freerdp.sh: apply the patch queue, configure FreeRDP with "config A'" (adr/0004's
# config A, corrected per adr/0006 §3), build with Ninja, and install to
# .build/freerdp/<config-hash>/prefix. A `.build/freerdp/current` symlink always points
# at the most recently built config so downstream consumers (App/, Tools/rail-probe)
# don't need to know the hash.
#
# Idempotent: if a prefix already exists for the current config hash (submodule SHA +
# patch contents + this script's own contents + Xcode version, mirroring the CI cache
# key in adr/0006 §6), the build is skipped. Pass --force to rebuild anyway.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=Scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"

require_cmd cmake
require_cmd ninja
require_cmd jq
require_cmd shasum
require_cmd git

FORCE=0
PRINT_HASH=0
for arg in "$@"; do
	case "$arg" in
	--force) FORCE=1 ;;
	# --print-config-hash: compute and print the config hash, then exit without touching
	# .build/ -- the offline seam Scripts/test-build-freerdp-toggle.sh pins the toggles on.
	--print-config-hash) PRINT_HASH=1 ;;
	*) die "unknown argument: $arg (supported: --force, --print-config-hash)" ;;
	esac
done

# CRDP_WITH_FFMPEG: Phase 2 W0(2) AVC caps flip (adr/0007, docs/plans/phase2.md W0 item 2).
# Default ON as of this flip -- deps/freerdp.lock's committed flags already say WITH_FFMPEG/
# WITH_VIDEO_FFMPEG=ON, so CRDP_WITH_FFMPEG=1 is a no-op pass-through of the lock. Set
# CRDP_WITH_FFMPEG=0 to force those (plus the WITH_FFMPEG_HWACCEL hwaccel flag that depends on
# WITH_VIDEO_FFMPEG) back to OFF at configure time -- the pre-flip config -- without editing
# the lock. See "--- ffmpeg (H264 decode) ---" below for why this has to fold into the config
# hash rather than being a silent flag substitution like CMAKE_INSTALL_PREFIX/OPENSSL_ROOT_DIR.
CRDP_WITH_FFMPEG="${CRDP_WITH_FFMPEG:-1}"
case "$CRDP_WITH_FFMPEG" in
0 | 1) ;;
*) die "CRDP_WITH_FFMPEG must be 0 or 1, got: $CRDP_WITH_FFMPEG" ;;
esac

# CRDP_LAB_SCALEDMAP_ADVERTISE: ADR-0016 (D1 contrast experiment). Default 0 = the product
# build. 1 passes -DMACDOWS_LAB_SCALEDMAP_ADVERTISE=ON to the (patched) FreeRDP configure so the
# RDPGFX capability sets are advertised WITHOUT RDPGFX_CAPS_FLAG_SCALEDMAP_DISABLE -- a
# protocol-level false advertisement (no scaler is compiled in) that is only ever linked by the
# non-rendering capture client Tools/rail-probe (Scripts/probe.sh with CRDP_FREERDP_PREFIX).
# Three guards keep it out of the product: it folds into the config hash (its own prefix dir),
# that prefix is NEVER made `current` (App/ and every default consumer keep the product build),
# and the run refuses unless the patch that defines the option is actually in the applied tree
# (a stale queue would otherwise let cmake ignore the flag and build a "lab" prefix that is
# really the product build).
CRDP_LAB_SCALEDMAP_ADVERTISE="${CRDP_LAB_SCALEDMAP_ADVERTISE:-0}"
case "$CRDP_LAB_SCALEDMAP_ADVERTISE" in
0 | 1) ;;
*) die "CRDP_LAB_SCALEDMAP_ADVERTISE must be 0 or 1, got: $CRDP_LAB_SCALEDMAP_ADVERTISE" ;;
esac

LOCK_FILE="$CRDP_REPO_ROOT/deps/freerdp.lock"
[ -f "$LOCK_FILE" ] || die "missing $LOCK_FILE"

FREERDP_SRC="$CRDP_REPO_ROOT/ThirdParty/FreeRDP"
# A submodule's .git is a *file* (a gitdir pointer), not a directory — hence -e, not -d.
[ -e "$FREERDP_SRC/.git" ] || die "ThirdParty/FreeRDP submodule not initialized — run Scripts/bootstrap.sh first"

SUBMODULE_SHA="$(git -C "$FREERDP_SRC" rev-parse HEAD)"
EXPECTED_SHA="$(jq -er '.commit' "$LOCK_FILE")" || die "deps/freerdp.lock has no .commit field"
[ "$SUBMODULE_SHA" = "$EXPECTED_SHA" ] || die "ThirdParty/FreeRDP HEAD ($SUBMODULE_SHA) != deps/freerdp.lock commit ($EXPECTED_SHA). Run Scripts/bootstrap.sh."

DEPLOYMENT_TARGET="$(jq -er '.deployment_target' "$LOCK_FILE")" || die "deps/freerdp.lock has no .deployment_target field"

if ! git -C "$FREERDP_SRC" diff --quiet -- . || ! git -C "$FREERDP_SRC" diff --cached --quiet -- .; then
	die "ThirdParty/FreeRDP has local modifications outside the patch queue.
This should never happen from a clean run of this script (it always reverts patches on
exit). Clean it manually and re-run: git -C ThirdParty/FreeRDP checkout -- ."
fi

# --- Patch queue --------------------------------------------------------------------
PATCH_DIR="$CRDP_REPO_ROOT/ThirdParty/patches"
PATCHES=()
if [ -d "$PATCH_DIR" ]; then
	while IFS= read -r -d '' p; do PATCHES+=("$p"); done \
		< <(find "$PATCH_DIR" -maxdepth 1 -name '*.patch' -print0 | sort -z)
fi
log "Patch queue: ${#PATCHES[@]} patch(es)"

# Rule 1 is lib.sh's crdp_patch_record_ok -- the same verdict Tier 1's Scripts/check-patch-queue.sh
# uses, so the build and CI cannot disagree about what a valid header is.
for patch in "${PATCHES[@]:-}"; do
	[ -n "$patch" ] || continue
	crdp_patch_record_ok "$patch" \
		|| die "patch $patch has no upstream issue/PR link and no lab-only marker in its header (ThirdParty/patches/README.md rule 1)"
done

# --- Config hash (mirrors the CI cache key formula in adr/0006 §6) ------------------
XCODE_VERSION="$(xcodebuild -version 2>/dev/null | tr '\n' ' ' || echo 'no-xcode')"

compute_config_hash() {
	{
		printf 'submodule_sha=%s\n' "$SUBMODULE_SHA"
		printf 'xcode_version=%s\n' "$XCODE_VERSION"
		printf 'crdp_with_ffmpeg=%s\n' "$CRDP_WITH_FFMPEG"
		printf 'crdp_lab_scaledmap_advertise=%s\n' "$CRDP_LAB_SCALEDMAP_ADVERTISE"
		printf -- '--- build-freerdp.sh ---\n'
		cat "$SCRIPT_DIR/build-freerdp.sh"
		printf -- '--- lib.sh ---\n'
		cat "$SCRIPT_DIR/lib.sh"
		printf -- '--- lock cmake_config ---\n'
		jq -c '.cmake_config' "$LOCK_FILE"
		printf -- '--- lock openssl ---\n'
		jq -c '.openssl' "$LOCK_FILE"
		# Same role the .openssl block plays: an ffmpeg version/flag bump changes what
		# libfreerdp3 links against, so it has to invalidate this build cache. (Like
		# .openssl, this hashes the lock's record rather than Scripts/build-ffmpeg.sh's
		# contents -- the lock is the reviewable pin, and the script cross-checks its own
		# version/sha256 against it on every run, so they cannot drift apart unnoticed.)
		printf -- '--- lock ffmpeg ---\n'
		jq -c '.ffmpeg' "$LOCK_FILE"
		printf -- '--- patches ---\n'
		for patch in "${PATCHES[@]:-}"; do
			[ -n "$patch" ] || continue
			printf -- '-- %s --\n' "$(basename "$patch")"
			cat "$patch"
		done
	} | shasum -a 256 | awk '{print $1}' | cut -c1-16
}
CONFIG_HASH="$(compute_config_hash)"
log "Config hash: $CONFIG_HASH"

CONFIG_ROOT="$CRDP_BUILD_DIR/freerdp/$CONFIG_HASH"
BUILD_DIR="$CONFIG_ROOT/build"
INSTALL_PREFIX="$CONFIG_ROOT/prefix"
MANIFEST="$CONFIG_ROOT/build-manifest.json"
CURRENT_LINK="$CRDP_BUILD_DIR/freerdp/current"
if [ "$PRINT_HASH" = "1" ]; then
	printf '%s\n' "$CONFIG_HASH"
	exit 0
fi

# --- Prerequisites that do not feed the hash (checked only when we are going to build) --------
# The static OpenSSL prefix and the self-built ffmpeg prefix are inputs to CONFIGURE, not to the
# config hash (the hash folds the lock's records of both), so they are checked here, AFTER the
# --print-config-hash seam: Tier 1's ubuntu runner has neither prefix and runs the seam-based
# Scripts/test-build-freerdp-toggle.sh (gate d1-lane r2 B-3).
[ -f "$CRDP_DEPS_PREFIX/lib/libssl.a" ] || die "static OpenSSL not found at $CRDP_DEPS_PREFIX — run Scripts/build-openssl.sh first"
# --- ffmpeg (H264 decode) -------------------------------------------------------------
# adr/0007: ffmpeg dynamically linked (LGPL §6; never static) + VideoToolbox hwaccel.
# Phase 2 W8 replaced the previous Homebrew source with a pinned, self-built, LGPL-only
# ffmpeg (Scripts/build-ffmpeg.sh) -- Homebrew's formula is --enable-gpl --enable-version3,
# i.e. GPL-3.0, which is undistributable inside this Apache-2.0 app, and it links by
# absolute /opt/homebrew path (adr/0006 §3 defect #1). See deps/freerdp.lock's "ffmpeg"
# block for the full record.
if [ "$CRDP_WITH_FFMPEG" = "1" ]; then
	require_cmd pkg-config
	[ -d "$CRDP_FFMPEG_PREFIX/lib/pkgconfig" ] \
		|| die "self-built ffmpeg not found at $CRDP_FFMPEG_PREFIX -- run Scripts/build-ffmpeg.sh first (or set CRDP_WITH_FFMPEG=0 to build without H264 decode)."

	# The stamp, not just the directory: Scripts/build-ffmpeg.sh writes it last, only after
	# every one of its guards (component set, relocatability, LGPL posture) has passed on the
	# staged tree. So a prefix with no stamp is a prefix that either failed those guards or
	# was interrupted mid-promotion, and linking libfreerdp3 against it would quietly undo
	# the entire point of W8. The version is in the stamp's name, so this also catches a
	# stale prefix left over from a previous pin after deps/freerdp.lock is bumped.
	LOCKED_FFMPEG_VERSION="$(jq -er '.ffmpeg.version' "$LOCK_FILE")" \
		|| die "deps/freerdp.lock has no .ffmpeg.version field"
	FFMPEG_STAMP="$CRDP_FFMPEG_PREFIX/.ffmpeg-${LOCKED_FFMPEG_VERSION}.stamp"
	[ -f "$FFMPEG_STAMP" ] \
		|| die "ffmpeg prefix at $CRDP_FFMPEG_PREFIX has no completed-build stamp for the pinned version $LOCKED_FFMPEG_VERSION (expected $FFMPEG_STAMP).
It is either a failed/interrupted build or a leftover from a different pin -- refusing to link against it. Run Scripts/build-ffmpeg.sh (add --force to rebuild), or set CRDP_WITH_FFMPEG=0 to build without H264 decode."

	# PKG_CONFIG_LIBDIR, not PKG_CONFIG_PATH: LIBDIR *replaces* pkg-config's default search
	# path, PATH only prepends to it. That difference is load-bearing here.
	# ThirdParty/FreeRDP/cmake/FindFFmpeg.cmake probes all eight ffmpeg components and links
	# every one it finds; with PKG_CONFIG_PATH merely prepended, our prefix would satisfy
	# avcodec/avutil/swresample/swscale while Homebrew's default pkgconfig dir would still
	# satisfy avformat/avfilter/avdevice -- silently reintroducing three GPL, absolute-path
	# Homebrew dylibs into the link line for libraries libfreerdp3 references zero symbols
	# from. Replacing the search path makes the minimal link line structurally impossible to
	# widen by accident.
	#
	# Safe for the rest of the configure: a CMakeCache audit of the pre-W8 build showed
	# ffmpeg was the *only* dependency this config resolved through pkg-config at all (every
	# other pkg_check_modules consumer in the tree is behind a flag this build turns off --
	# KRB5/PCSC/soxr/opus/uriparser/JSON/WebP/SDL/Wayland/gstreamer). As a bonus this closes
	# the same auto-detection landmine class that WITH_URIPARSER=OFF / WITH_JSON_DISABLED=ON
	# had to be added for (see deps/freerdp.lock corrections_applied).
	export PKG_CONFIG_LIBDIR="$CRDP_FFMPEG_PREFIX/lib/pkgconfig"
	log "ffmpeg: $CRDP_FFMPEG_PREFIX (self-built, pinned, LGPL; dynamic link only; PKG_CONFIG_LIBDIR pinned to it for CMake's find_package(FFmpeg))"
fi

# A lab build must land in its OWN prefix. If the toggle somehow resolved to the hash `current`
# already points at (the fold into the hash lost, a stale link...), building would overwrite the
# product prefix in place while the "NOT updating current" log line reassures -- refuse instead
# (gate d1-lane r1 I-2; expressed through the same predicate the two `current` link sites use,
# r2 m-11; compared by basename so an absolute link target cannot slip past, r2 m-7).
if ! crdp_freerdp_build_publishes_current "$CRDP_LAB_SCALEDMAP_ADVERTISE" \
	&& [ -L "$CURRENT_LINK" ] && [ "$(basename "$(readlink "$CURRENT_LINK")")" = "$CONFIG_HASH" ]; then
	die "CRDP_LAB_SCALEDMAP_ADVERTISE=1 resolved to config hash $CONFIG_HASH, which is what $CURRENT_LINK already points at -- the lab build is not separated from the product build; refusing to build into the product prefix"
fi

if [ "$FORCE" -eq 0 ] && [ -f "$MANIFEST" ] && [ -f "$INSTALL_PREFIX/lib/libfreerdp3.dylib" ]; then
	log "Config $CONFIG_HASH already built at $INSTALL_PREFIX; skipping. Pass --force to rebuild."
	if crdp_freerdp_build_publishes_current "$CRDP_LAB_SCALEDMAP_ADVERTISE"; then
		ln -sfn "$CONFIG_HASH" "$CURRENT_LINK"
	else
		log "lab build (CRDP_LAB_SCALEDMAP_ADVERTISE=1): NOT updating $CURRENT_LINK; use $INSTALL_PREFIX explicitly"
	fi
	exit 0
fi

# --- Apply patches, always revert on exit (submodule stays pristine at rest) --------
# Success sentinel, set to 1 as the last command of this script. With `set -e` and `set -u` both
# on, the macOS system bash 3.2 can leave $? at 0 inside an EXIT trap after a death on an unbound
# variable, so the trap does not trust $? alone: a status of 0 before the sentinel is set is
# turned into 1.
BUILD_FREERDP_COMPLETED=0
cleanup_patches() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$BUILD_FREERDP_COMPLETED" -ne 1 ]; then
		status=1
		log "ERROR: cleanup_patches read status 0 before the script completed (an unbound variable under bash 3.2, or a signal); the status becomes 1, except after a signal, where the shell still exits with the signal's status"
	fi
	if [ "${#PATCHES[@]}" -gt 0 ]; then
		log "Reverting applied patches (submodule checkout must stay pristine at rest)"
		local i
		for ((i = ${#PATCHES[@]} - 1; i >= 0; i--)); do
			git -C "$FREERDP_SRC" apply -R "${PATCHES[$i]}" \
				|| log "WARNING: failed to revert ${PATCHES[$i]} — check ThirdParty/FreeRDP with 'git status'"
		done
	fi
	exit "$status"
}
trap cleanup_patches EXIT

for patch in "${PATCHES[@]:-}"; do
	[ -n "$patch" ] || continue
	log "  checking $patch"
	git -C "$FREERDP_SRC" apply --check "$patch" \
		|| die "patch $patch fails to apply cleanly against $SUBMODULE_SHA"
done
for patch in "${PATCHES[@]:-}"; do
	[ -n "$patch" ] || continue
	log "  applying $patch"
	git -C "$FREERDP_SRC" apply "$patch"
done
if [ "$CRDP_LAB_SCALEDMAP_ADVERTISE" = "1" ]; then
	grep -q 'option(MACDOWS_LAB_SCALEDMAP_ADVERTISE' "$FREERDP_SRC/cmake/ConfigOptions.cmake" \
		|| die "CRDP_LAB_SCALEDMAP_ADVERTISE=1 but the applied tree defines no MACDOWS_LAB_SCALEDMAP_ADVERTISE option -- the lab patch (ThirdParty/patches/0002-rdpgfx-lab-scaledmap-advertise-option.patch) is missing, so cmake would silently ignore the flag"
fi

# --- Configure -----------------------------------------------------------------------
mkdir -p "$CONFIG_ROOT"

# CMAKE_INSTALL_PREFIX is baked into compiled code at *configure* time (FreeRDP
# generates buildflags.h with FREERDP_INSTALL_PREFIX/FREERDP_PLUGIN_PATH/
# FREERDP_ADDIN_PATH/FREERDP_EXTENSION_PATH etc. derived from it, for runtime addin
# dlopen()-ing) — same defect class as OpenSSL's ENGINESDIR/MODULESDIR
# (Scripts/build-openssl.sh), found the same way: `strings` on the built dylib turned up
# $HOME even after OPENSSL_ROOT_DIR was fixed. Configure against a placeholder that will
# never exist on any real machine, then override the destination at install time with
# `cmake --install --prefix` (a pure copy-destination override — it does not touch what
# configure already baked into the compiled headers). Nothing in Phase 1's config
# (WITH_SERVER=OFF, no proxy, minimal channels) dynamically dlopen()s a plugin — the
# static-registration table is checked first (adr/0006 §3) — so the placeholder paths
# are dead configuration, never actually read at runtime.
FREERDP_PREFIX_PLACEHOLDER="/private/var/macdows-freerdp-buildtime-prefix"

# Read into a variable first (not `done < <(jq ...)`): a process substitution's exit
# status isn't checked by a trailing `||` on the while loop, so a truncated/failed jq
# there would silently pass. Command substitution's exit status *does* propagate.
FLAGS_RAW="$(jq -er '.cmake_config.flags[]' "$LOCK_FILE")" || die "failed to read .cmake_config.flags[] from $LOCK_FILE"
FLAGS=()
while IFS= read -r flag; do
	# CRDP_WITH_FFMPEG=0 escape hatch: drop the ffmpeg cache seeds outright rather than
	# substitute them. With WITH_FFMPEG=OFF nothing ever calls find_package(FFmpeg), so
	# they would be inert either way -- but this keeps the revert path from depending on
	# Scripts/build-ffmpeg.sh having been run at all (the prefix they point at legitimately
	# does not exist in that configuration).
	if [ "$CRDP_WITH_FFMPEG" != "1" ]; then
		case "$flag" in
		-DFFMPEG_* | -DAVCODEC_* | -DAVUTIL_*) continue ;;
		esac
	fi
	case "$flag" in
	-DCMAKE_INSTALL_PREFIX=*) flag="-DCMAKE_INSTALL_PREFIX=$FREERDP_PREFIX_PLACEHOLDER" ;;
	-DOPENSSL_ROOT_DIR=*) flag="-DOPENSSL_ROOT_DIR=$CRDP_DEPS_PREFIX" ;;
	-DCMAKE_OSX_DEPLOYMENT_TARGET=*) flag="-DCMAKE_OSX_DEPLOYMENT_TARGET=$DEPLOYMENT_TARGET" ;;
	# Pre-seed FindFFmpeg.cmake's result cache rather than let it discover components.
	# See deps/freerdp.lock's matching corrections_applied entry for the full why; the
	# short version is that the module links every component it *finds*, its find_library
	# fallback reaches Homebrew's prefix on a brew-installed CMake, and it skips its entire
	# discovery block when FFMPEG_LIBRARIES is already set. Seeding exactly the four
	# components we build (avcodec, avutil, swresample, and -- since the 3.31.1 pin --
	# swscale, whose header h264_ffmpeg.c includes unconditionally from 3.31.0 on and whose
	# sws_* symbols it calls under WITH_FFMPEG_HWACCEL, which this build enables) is what keeps
	# libavformat/libavfilter/libavdevice out of libfreerdp3's link line no matter what
	# happens to be installed on the machine.
	-DFFMPEG_INCLUDE_DIRS=*) flag="-DFFMPEG_INCLUDE_DIRS=$CRDP_FFMPEG_PREFIX/include" ;;
	-DFFMPEG_LIBRARIES=*)
		flag="-DFFMPEG_LIBRARIES=$CRDP_FFMPEG_PREFIX/lib/libavcodec.dylib;$CRDP_FFMPEG_PREFIX/lib/libavutil.dylib;$CRDP_FFMPEG_PREFIX/lib/libswresample.dylib;$CRDP_FFMPEG_PREFIX/lib/libswscale.dylib"
		;;
	-DAVCODEC_INCLUDE_DIRS=*) flag="-DAVCODEC_INCLUDE_DIRS=$CRDP_FFMPEG_PREFIX/include" ;;
	-DAVCODEC_LIBRARIES=*) flag="-DAVCODEC_LIBRARIES=$CRDP_FFMPEG_PREFIX/lib/libavcodec.dylib" ;;
	-DAVUTIL_INCLUDE_DIRS=*) flag="-DAVUTIL_INCLUDE_DIRS=$CRDP_FFMPEG_PREFIX/include" ;;
	-DAVUTIL_LIBRARIES=*) flag="-DAVUTIL_LIBRARIES=$CRDP_FFMPEG_PREFIX/lib/libavutil.dylib" ;;
	# CRDP_WITH_FFMPEG=0 revert path (see the flag's definition above): the lock's
	# committed flags are the new (post-flip) default of ON, so only force these OFF --
	# never force them ON, that's what the lock's own committed values already do.
	-DWITH_FFMPEG=*) [ "$CRDP_WITH_FFMPEG" = "1" ] || flag="-DWITH_FFMPEG=OFF" ;;
	-DWITH_VIDEO_FFMPEG=*) [ "$CRDP_WITH_FFMPEG" = "1" ] || flag="-DWITH_VIDEO_FFMPEG=OFF" ;;
	-DWITH_FFMPEG_HWACCEL=*) [ "$CRDP_WITH_FFMPEG" = "1" ] || flag="-DWITH_FFMPEG_HWACCEL=OFF" ;;
	esac
	FLAGS+=("$flag")
done <<<"$FLAGS_RAW"
if [ "$CRDP_LAB_SCALEDMAP_ADVERTISE" = "1" ]; then
	FLAGS+=("-DMACDOWS_LAB_SCALEDMAP_ADVERTISE=ON")
fi
GENERATOR="$(jq -er '.cmake_config.generator' "$LOCK_FILE")" || die "deps/freerdp.lock has no .cmake_config.generator field"

# Guardrail against a truncated/corrupted flags read silently configuring FreeRDP with
# almost nothing set (e.g. jq returning early, a bad substitution loop) — the real flag
# list is ~30 entries; anything drastically short is a bug, not a legitimate config.
[ "${#FLAGS[@]}" -ge 20 ] || die "only read ${#FLAGS[@]} CMake flags from $LOCK_FILE (expected >= 20) — refusing to configure with a suspiciously short flag list"

log "Configuring FreeRDP $SUBMODULE_SHA -> $INSTALL_PREFIX"
cmake -S "$FREERDP_SRC" -B "$BUILD_DIR" -G "$GENERATOR" "${FLAGS[@]}"

NPROC="$(sysctl -n hw.ncpu)"
log "Building (cmake --build -j$NPROC)"
cmake --build "$BUILD_DIR" -j"$NPROC"

log "Installing (real destination $INSTALL_PREFIX overrides the configured placeholder — a pure copy-destination override, doesn't touch what's already baked into compiled code)"
rm -rf "$INSTALL_PREFIX"
cmake --install "$BUILD_DIR" --prefix "$INSTALL_PREFIX"

# --- Manifest --------------------------------------------------------------------------
CACHE_FILE="$BUILD_DIR/CMakeCache.txt"
# WITH_GFX_H264 is deliberately NOT here: it's a plain CMake `set()`, not a cache
# variable (FreeRDP's top-level CMakeLists.txt derives it from WITH_OPENH264/
# WITH_VIDEO_FFMPEG/et al. without CACHE), so it never appears in CMakeCache.txt —
# grepping for it always came back empty, which is a silent no-op, not a real reading of
# the build's H264 posture. WITH_VIDEO_FFMPEG (a real `cmake_dependent_option()`, hence a
# real cache variable) is the actual gate for WITH_GFX_H264 in this build (ADR-0007's
# ffmpeg+VideoToolbox path — WITH_OPENH264 is the other input to that same derivation but
# stays OFF here, adr/0007's rejected alternative A) and is the grep-able signal for
# Phase 2 W0(2)'s AVC-enabled posture, same role WITH_OPENH264 played for the "no H264"
# invariant this flip retires (adr/0004/adr/0007).
CACHE_KEYS=(
	CMAKE_BUILD_TYPE CMAKE_OSX_ARCHITECTURES CMAKE_OSX_DEPLOYMENT_TARGET
	CHANNEL_URBDRC WITH_FFMPEG_HWACCEL WITH_FFMPEG WITH_VIDEO_FFMPEG WITH_SWSCALE WITH_DSP_FFMPEG
	WITH_OPENH264 WITH_URIPARSER WITH_JSON_DISABLED
	OPENSSL_ROOT_DIR OPENSSL_USE_STATIC_LIBS
)
CACHE_JSON="{}"
for key in "${CACHE_KEYS[@]}"; do
	value="$(grep -E "^${key}(:[A-Za-z]+)?=" "$CACHE_FILE" | head -1 | cut -d= -f2-)" \
		|| die "expected CMakeCache key '$key' not found in $CACHE_FILE — either a real config regression or this key needs removing from CACHE_KEYS (e.g. it isn't a real cache variable)"
	CACHE_JSON="$(jq --arg k "$key" --arg v "$value" '. + {($k): $v}' <<<"$CACHE_JSON")"
done

# The lab option (ADR-0016) exists only while ThirdParty/patches/0002-rdpgfx-lab-scaledmap-advertise-
# option.patch is in the queue, so it is recorded as an OPTIONAL key: its cache value when present,
# "<absent>" otherwise. Listing it in CACHE_KEYS would make retiring the patch break every build
# (gate d1-lane r1 I-4).
lab_cache_value="$(grep -E '^MACDOWS_LAB_SCALEDMAP_ADVERTISE(:[A-Za-z]+)?=' "$CACHE_FILE" | head -1 | cut -d= -f2- || true)"
CACHE_JSON="$(jq --arg v "${lab_cache_value:-<absent>}" '. + {MACDOWS_LAB_SCALEDMAP_ADVERTISE: $v}' <<<"$CACHE_JSON")"

PATCHES_JSON="[]"
if [ "${#PATCHES[@]}" -gt 0 ]; then
	PATCHES_JSON="$(printf '%s\n' "${PATCHES[@]}" | xargs -n1 basename | jq -R . | jq -s .)"
fi

jq -n \
	--arg configHash "$CONFIG_HASH" \
	--arg submoduleSha "$SUBMODULE_SHA" \
	--arg builtAt "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
	--arg installPrefix "$INSTALL_PREFIX" \
	--arg xcodeVersion "$XCODE_VERSION" \
	--arg crdpWithFfmpeg "$CRDP_WITH_FFMPEG" \
	--arg crdpLabScaledmapAdvertise "$CRDP_LAB_SCALEDMAP_ADVERTISE" \
	--argjson patches "$PATCHES_JSON" \
	--argjson cmakeCache "$CACHE_JSON" \
	'{configHash: $configHash, submoduleSha: $submoduleSha, builtAt: $builtAt, installPrefix: $installPrefix, xcodeVersion: $xcodeVersion, crdpWithFfmpeg: $crdpWithFfmpeg, crdpLabScaledmapAdvertise: $crdpLabScaledmapAdvertise, patches: $patches, cmakeCache: $cmakeCache}' \
	>"$MANIFEST"

log "FreeRDP installed to $INSTALL_PREFIX"
log "Manifest: $MANIFEST"
if crdp_freerdp_build_publishes_current "$CRDP_LAB_SCALEDMAP_ADVERTISE"; then
	ln -sfn "$CONFIG_HASH" "$CURRENT_LINK"
	log "Stable path: $CURRENT_LINK -> $CONFIG_HASH"
else
	log "lab build (CRDP_LAB_SCALEDMAP_ADVERTISE=1): NOT updating $CURRENT_LINK; link Tools/rail-probe against $INSTALL_PREFIX explicitly (Scripts/probe.sh CRDP_FREERDP_PREFIX)"
fi

# --- Retention: keep this build, `current`'s target, and the newest other config-hash dir ----
# Each full FreeRDP build is ~100s of MB; old config-hash dirs from superseded lock/patch
# states otherwise accumulate forever. Keep the one just built, whatever `current` points at
# (never pruned: a lab build is not published as `current`, and a later build must not leave the
# link dangling -- gate d1-lane r1 I-1, reproduced in a sandbox), plus one more prior (covers
# "just rolled back a bad change"), and drop the rest, sorted by mtime. Compared by basename
# so an absolute link target is protected too (r2 m-7).
CURRENT_TARGET=""
[ -L "$CURRENT_LINK" ] && CURRENT_TARGET="$(basename "$(readlink "$CURRENT_LINK")")"
# A `read` loop, not `mapfile -t`: mapfile is a bash 4 builtin and macOS ships bash 3.2 as
# /bin/bash, so on a stock macOS this line was `mapfile: command not found` -> exit 127, AFTER
# a completely successful build (found on Tier 2's first run, 2026-09-21; every local run had
# survived it only because a maintainer's Mac has Homebrew's bash 5 ahead of /bin/bash on PATH).
# This is the only bash-4-only construct in the whole bootstrap chain, and a build script for a
# macOS-only product has no business needing a newer shell than the platform ships.
#
# A directory name that contained a newline would split into two entries here where mapfile
# would also have split it: these are config-hash directories this script creates itself
# (16 hex characters), so the case does not arise -- and the `[ -n "$old" ]` guard below plus
# `rm -rf` on a non-existent path make a split entry harmless rather than dangerous.
OLD_CONFIGS=()
while IFS= read -r old_config; do
	[ -n "$old_config" ] || continue
	OLD_CONFIGS+=("$old_config")
done < <(
	find "$CRDP_BUILD_DIR/freerdp" -mindepth 1 -maxdepth 1 -type d ! -name "$CONFIG_HASH" ${CURRENT_TARGET:+! -name "$CURRENT_TARGET"} -print0 \
		| xargs -0 -I{} stat -f '%m%t%N' {} 2>/dev/null \
		| sort -rn -t"$(printf '\t')" -k1,1 \
		| cut -f2- \
		| tail -n +2
)
for old in "${OLD_CONFIGS[@]:-}"; do
	[ -n "$old" ] || continue
	log "Pruning older build: $old"
	rm -rf "$old"
done
BUILD_FREERDP_COMPLETED=1
