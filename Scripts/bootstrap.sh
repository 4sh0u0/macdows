#!/usr/bin/env bash
# bootstrap.sh: one-time / idempotent environment setup.
#   - requires git (stops if it is missing) and checks brew dependencies (cmake, ninja, xcodegen,
#     jq, pkg-config), installing any that are missing; initializes the ThirdParty/FreeRDP submodule
#   - verifies the submodule's checked-out commit matches deps/freerdp.lock
#   - builds OpenSSL, then FFmpeg (skipped when CRDP_WITH_FFMPEG=0), then FreeRDP, and runs
#     `xcodegen generate` only when App/project.yml exists (otherwise it logs and skips that step)
#
# End to end, this is "clean checkout -> one command -> buildable Xcode project": after
# this script, `xcodebuild -project App/Macdows.xcodeproj -scheme Macdows build`
# just works, with no manual ordering of the individual Scripts/*.sh required first.
#
# Safe to re-run at any time; every step is a no-op if already satisfied.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=Scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"

# pkg-config: Scripts/build-freerdp.sh defaults CRDP_WITH_FFMPEG=1, and FreeRDP's
# find_package(FFmpeg) (ThirdParty/FreeRDP/cmake/FindFFmpeg.cmake) resolves the H264-decode
# backend through pkg-config; ffmpeg's own configure uses it too.
#
# The `ffmpeg` formula is deliberately NOT here (Phase 2 W8): Homebrew builds it
# --enable-gpl --enable-version3, i.e. GPL-3.0, which cannot be redistributed inside this
# Apache-2.0 app, and it links by absolute /opt/homebrew path. Scripts/build-ffmpeg.sh
# builds a pinned, LGPL-only replacement instead -- see deps/freerdp.lock's "ffmpeg" block
# and LGPL_RELINK.md.
REQUIRED_FORMULAS=(cmake ninja xcodegen jq pkg-config)

require_cmd git

if ! command -v brew >/dev/null 2>&1; then
	die "Homebrew not found. Install it from https://brew.sh, then re-run bootstrap.sh."
fi

log "Checking Homebrew dependencies: ${REQUIRED_FORMULAS[*]}"
for formula in "${REQUIRED_FORMULAS[@]}"; do
	if command -v "$formula" >/dev/null 2>&1; then
		log "  $formula: found ($(command -v "$formula"))"
		continue
	fi
	log "  $formula: missing, installing via brew"
	brew install "$formula"
done

log "Initializing git submodules"
git -C "$CRDP_REPO_ROOT" submodule update --init --recursive

LOCK_FILE="$CRDP_REPO_ROOT/deps/freerdp.lock"
[ -f "$LOCK_FILE" ] || die "missing $LOCK_FILE"

SUBMODULE_DIR="$CRDP_REPO_ROOT/ThirdParty/FreeRDP"
# A submodule's .git is a *file* (a gitdir pointer), not a directory — hence -e, not -d.
[ -e "$SUBMODULE_DIR/.git" ] || die "ThirdParty/FreeRDP has no .git after submodule update — check network access to github.com"

EXPECTED_SHA="$(jq -r '.commit' "$LOCK_FILE")"
# Explicit if, not `A && B || die` (shellcheck SC2015): with two conditions chained through
# && before the ||, a review-round CI tightening (shellcheck -S style) treats the pattern
# as an error, not just a style note, since it reads ambiguously as "if A then B else die"
# when it's actually "die unless both A and B hold" -- this form says exactly that.
if [ -z "$EXPECTED_SHA" ] || [ "$EXPECTED_SHA" = "null" ]; then
	die "deps/freerdp.lock has no .commit field"
fi

ACTUAL_SHA="$(git -C "$SUBMODULE_DIR" rev-parse HEAD)"

if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
	die "ThirdParty/FreeRDP is at $ACTUAL_SHA but deps/freerdp.lock pins $EXPECTED_SHA.
Fix with: git -C ThirdParty/FreeRDP checkout $EXPECTED_SHA"
fi
log "submodule SHA matches deps/freerdp.lock ($ACTUAL_SHA)"

log "Building OpenSSL (idempotent, no-op if already built)"
"$SCRIPT_DIR/build-openssl.sh"

# Must precede build-freerdp.sh: that script dies if the self-built ffmpeg prefix is
# missing (it no longer falls back to Homebrew's GPL build).
#
# Honour the same CRDP_WITH_FFMPEG toggle build-freerdp.sh reads: with H264 decode turned
# off, build-freerdp.sh never looks at the ffmpeg prefix, so spending several minutes
# compiling one here would be pure waste.
if [ "${CRDP_WITH_FFMPEG:-1}" = "0" ]; then
	log "CRDP_WITH_FFMPEG=0 -- skipping the FFmpeg build (FreeRDP will be configured without H264 decode)"
else
	log "Building FFmpeg (idempotent, no-op if already built)"
	"$SCRIPT_DIR/build-ffmpeg.sh"
fi

log "Building FreeRDP (idempotent, no-op if already built)"
"$SCRIPT_DIR/build-freerdp.sh"

PROJECT_SPEC="$CRDP_REPO_ROOT/App/project.yml"
if [ -f "$PROJECT_SPEC" ]; then
	log "Generating the Xcode project (xcodegen generate --spec App/project.yml)"
	xcodegen generate --spec "$PROJECT_SPEC"
else
	log "No App/project.yml yet — skipping xcodegen generate"
fi

log "bootstrap.sh: OK"
