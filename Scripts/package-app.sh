#!/usr/bin/env bash
# package-app.sh: turn an existing, already signed Macdows.app into a zip and a SHA-256 file, on
# this machine only. It does not build, sign, notarize, staple, upload or publish anything, reads
# no credentials, does not launch the app and calls no network tool (whether codesign itself
# contacts a server for a Developer ID signature, for revocation say, has not been measured).
#
# Usage: Scripts/package-app.sh <path/to/Macdows.app> <output-dir> [--offline]
#
# This script does not verify notarization. Before it runs, the bundle must already have passed
# the release gate: Scripts/sign-and-verify.sh --release, then notarization and stapling. Of the
# ticket this script only checks that codesign reports one as stapled (step 3).
#
# Steps, in order; the first one that does not hold ends the run with a non-zero status. The checks
# below print which step failed; a command that fails in some other way (set -e) ends the run with
# its own status. On a non-zero exit, including HUP, INT or TERM sent to this script, a running
# ditto is stopped and waited for, then the files this run created in <output-dir> and its
# temporary directory are removed (SIGKILL excepted: no trap runs then). From its second command
# on, this cleanup ignores HUP, INT and TERM, so a signal that arrives after that does not cut it
# short. codesign and ditto are called by name and found through PATH. The steps:
#   1. the input, after symbolic links are resolved, is a directory named *.app with
#      Contents/Info.plist; its CFBundleIdentifier must equal the Release configuration's id read
#      from App/project.yml (a development build is refused); CFBundleShortVersionString and
#      CFBundleVersion must be non-empty, made of digits and dots only and not start with a dot
#      (they become part of the file name; App/project.yml sets them as MARKETING_VERSION "0.1.0"
#      and CURRENT_PROJECT_VERSION "1"), so neither holds the '-' that separates them in the name;
#   2. codesign --verify --deep --strict passes on the input;
#   3. without --offline, on one `codesign -dvvv` output: the signature is not ad-hoc, a
#      TeamIdentifier is set, and a stapled notarization ticket is reported. The ticket part is a
#      local check that the ticket file is present, NOT a validation of the ticket: `xcrun stapler
#      validate` is not used because stapler(1) says it "requires internet access to retrieve
#      tickets when stapling or validating". With --offline the step is skipped and the file names
#      carry the marker -UNNOTARIZED-REHEARSAL, so a rehearsal does not share its name with an
#      artifact of the same version and build on which step 3 found no Signature=adhoc line,
#      exactly one TeamIdentifier line whose value is neither empty nor "not set", and a
#      "Notarization Ticket=stapled" line. Step 3 reads only those lines: it does not read the
#      Authority= lines, so it cannot tell which kind of certificate made the signature;
#   4. ditto -c -k --sequesterRsrc --keepParent into a private temporary directory, named
#      Macdows-<version>-<build>[-UNNOTARIZED-REHEARSAL].zip;
#   5. the zip is extracted into the same temporary directory; it must hold exactly one entry,
#      named like the input, which must pass codesign --verify --deep --strict and match the input
#      in its set of paths, in each path's type, in the permission bits of everything but symbolic
#      links (ditto -x gives a link the bits of the current umask), in symbolic link targets and in
#      the bytes of every regular file (extended attributes are not compared; a file name that
#      holds a newline makes the comparison fail, so such a bundle is refused). A link inside the
#      signature's seal whose target changed is refused by the codesign check of this step before
#      the comparison runs; the comparison of link targets has no test case of its own;
#   6. <zip name>.sha256 holds one line in the format `shasum -a 256 -c` reads, with the file name
#      only (no directory);
#   7. both files are created in <output-dir> without replacing anything (an existing name is
#      refused after step 1, once the names are known, and again at creation), the copied zip is
#      hashed again and must match,
#      and the zip's path, size and SHA-256 are printed.
#
# Exit status: 0 on success, 2 for a usage error, 1 for a failed check, otherwise the status of
# the command or signal that ended the run. The last line on success is "package-app: OK".
set -euo pipefail

PKG_NAME="package-app"
REHEARSAL_MARK="-UNNOTARIZED-REHEARSAL"
TMP_PREFIX="macdows-pkg"
OWN_MARKER=".macdows-pkg-owned"

log() { printf '[%s] %s\n' "$PKG_NAME" "$*" >&2; }
die() {
	printf '[%s] ERROR: %s\n' "$PKG_NAME" "$*" >&2
	exit 1
}

usage() {
	cat <<EOF
Usage: $(basename "$0") <path/to/Macdows.app> <output-dir> [--offline]

--offline   skip step 3 (signature kind, team and stapled ticket); the zip and the .sha256 file
            are then named with ${REHEARSAL_MARK}, which marks them as a rehearsal.

This script does not verify notarization: run it only on a bundle that has passed the release
gate (Scripts/sign-and-verify.sh --release, then notarization and stapling). Of the ticket it
only checks that codesign reports one as stapled.
EOF
}

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_YML="$SCRIPT_DIR/../App/project.yml"

OFFLINE=0
POSITIONAL=()
while [ $# -gt 0 ]; do
	case "$1" in
	-h | --help)
		usage
		exit 0
		;;
	--offline)
		OFFLINE=1
		shift
		;;
	-*)
		usage >&2
		printf '[%s] ERROR: unknown option: %s\n' "$PKG_NAME" "$1" >&2
		exit 2
		;;
	*)
		POSITIONAL+=("$1")
		shift
		;;
	esac
done
if [ "${#POSITIONAL[@]}" -ne 2 ]; then
	usage >&2
	printf '[%s] ERROR: expected exactly two arguments, <path/to/Macdows.app> and <output-dir>\n' "$PKG_NAME" >&2
	exit 2
fi
APP_IN="${POSITIONAL[0]}"
OUT_IN="${POSITIONAL[1]}"

# --- Cleanup state. Every variable the EXIT trap reads is initialised before the trap is
# installed: under bash 3.2 a trap that dies on an unbound variable would replace the real status.
NL=$'\n'
PKG_TMP=""
PKG_TMP_PARENT=""
PUBLISHED=""
# PID of the ditto that run_child started and has not yet waited for; empty otherwise.
CHILD_PID=""
# Success sentinel, set to 1 as the last command of this script. bash 3.2 can leave $? at 0 inside
# an EXIT trap after a death on an unbound variable, so the trap does not trust $? alone: a status
# of 0 before the sentinel is set is turned into 1.
PACKAGE_APP_COMPLETED=0

# remove_own_tmp <path>: the only deletion of a directory. It removes <path> only if it is a
# direct child of PKG_TMP_PARENT (fixed before mktemp runs, see step 4), its name starts with
# "$TMP_PREFIX.", it is a real directory and not a symbolic link, and it holds the marker file
# this run wrote into it. All four must hold.
remove_own_tmp() {
	local p="$1"
	[ -n "$p" ] && [ -n "$PKG_TMP_PARENT" ] || return 0
	[ "${p%/*}" = "$PKG_TMP_PARENT" ] || return 0
	case "${p##*/}" in
	"$TMP_PREFIX".*) ;;
	*) return 0 ;;
	esac
	if [ -L "$p" ] || [ ! -d "$p" ]; then return 0; fi
	[ -f "$p/$OWN_MARKER" ] || return 0
	rm -rf "$p"
}

# remove_published: delete the files this run created in the output directory, and nothing else.
# A name is added to PUBLISHED only after this run created it exclusively (noclobber), so a file
# that existed before the run is never on the list.
remove_published() {
	local f
	while IFS= read -r f; do
		[ -n "$f" ] || continue
		if [ -f "$f" ] && [ ! -L "$f" ]; then rm -f "$f"; fi
	done <<EOF
$PUBLISHED
EOF
}

cleanup_on_exit() {
	local status=$?
	# Without this, a second HUP, INT or TERM during the cleanup would run that signal's own trap
	# (exit 129, 130 or 143) and cut the cleanup short, leaving the temporary directory behind.
	trap '' HUP INT TERM
	set +e
	if [ "$status" -eq 0 ] && [ "$PACKAGE_APP_COMPLETED" -ne 1 ]; then
		status=1
		printf "[%s] ERROR: read exit status 0 before the script completed (an unbound variable under bash 3.2, or a signal this script does not trap); exiting 1, except after such a signal, where the shell still ends with the signal's status\n" "$PKG_NAME" >&2
	fi
	# A ditto still running would go on writing into the temporary directory after it is removed
	# (and recreate it), so it is stopped and waited for first.
	if [ -n "$CHILD_PID" ]; then
		kill -TERM "$CHILD_PID" 2>/dev/null
		wait "$CHILD_PID" 2>/dev/null
		CHILD_PID=""
	fi
	if [ "$status" -ne 0 ]; then
		remove_published
	fi
	remove_own_tmp "$PKG_TMP"
	exit "$status"
}
trap cleanup_on_exit EXIT
# HUP, INT and TERM end the script through the EXIT trap above with status 128+N. bash(1): a
# signal that has a trap makes the wait builtin return at once, so a signal that arrives while
# run_child waits is acted on before ditto finishes; during any other command it is acted on
# when that command returns.
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# run_child <command...>: run the command in the background and wait for it, so that the EXIT
# trap knows its PID and a signal is acted on without waiting for the command to finish.
run_child() {
	local rc=0
	"$@" &
	CHILD_PID=$!
	wait "$CHILD_PID" || rc=$?
	CHILD_PID=""
	return "$rc"
}

# --- Inputs ---------------------------------------------------------------------------------
[ -d "$APP_IN" ] || die "step 1: input is not a directory: $APP_IN"
APP="$(cd "$APP_IN" && pwd -P)"
APP_BASE="${APP##*/}"
# The name is checked after symbolic links are resolved: it is the name the zip's entry gets.
case "$APP_BASE" in
?*.app) ;;
*) die "step 1: input is not named *.app (resolved to $APP): $APP_IN" ;;
esac
[ -d "$OUT_IN" ] || die "output directory does not exist: $OUT_IN"
OUT="$(cd "$OUT_IN" && pwd -P)"
case "$OUT/" in
"$APP"/*) die "the output directory is inside the input bundle: $OUT" ;;
*) ;;
esac

PLIST="$APP/Contents/Info.plist"
[ -f "$PLIST" ] || die "step 1: no Contents/Info.plist in $APP"

# The Release configuration's PRODUCT_BUNDLE_IDENTIFIER: the one such line directly under
# `      configs:` / `        Release:` in App/project.yml. Anything other than exactly one
# match (or a value outside [A-Za-z0-9.-]) is a refusal, not a guess.
[ -f "$PROJECT_YML" ] || die "step 1: cannot read the expected bundle id: no $PROJECT_YML"
RELEASE_IDS="$(awk '
	/^      configs:$/ { inconf = 1; inrel = 0; next }
	inconf && /^        Release:$/ { inrel = 1; next }
	inrel && /^          PRODUCT_BUNDLE_IDENTIFIER: / { sub(/^          PRODUCT_BUNDLE_IDENTIFIER: /, ""); print; next }
	inrel && /^          / { next }
	inrel && /^ *#/ { next }
	inrel && /^ *$/ { next }
	{ inrel = 0 }
	/^      [^ ]/ && !/^      configs:$/ { inconf = 0 }
' "$PROJECT_YML")"
case "$RELEASE_IDS" in
"" | *"$NL"*) die "step 1: expected exactly one Release PRODUCT_BUNDLE_IDENTIFIER in $PROJECT_YML, found: '${RELEASE_IDS//$NL/ | }'" ;;
*[!A-Za-z0-9.-]*) die "step 1: the Release bundle id in $PROJECT_YML has unexpected characters: '$RELEASE_IDS'" ;;
*) ;;
esac
EXPECTED_ID="$RELEASE_IDS"

plist_value() {
	/usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null || true
}
BUNDLE_ID="$(plist_value CFBundleIdentifier)"
VERSION="$(plist_value CFBundleShortVersionString)"
BUILD="$(plist_value CFBundleVersion)"

[ "$BUNDLE_ID" = "$EXPECTED_ID" ] \
	|| die "step 1: CFBundleIdentifier is '$BUNDLE_ID', not the Release id '$EXPECTED_ID' (development builds are not packaged)"
# check_name_part <label> <value>: the value goes into a file name, so it may not be empty, start
# with a dot, or hold anything but digits and dots. Without '-' in either value, the file name
# Macdows-<version>-<build>[-UNNOTARIZED-REHEARSAL].zip splits back into one version and one build.
check_name_part() {
	case "$2" in
	"" | .* | *[!0-9.]*) die "step 1: $1 '$2' cannot be used in a file name (allowed: digits and '.'; not empty, not starting with '.')" ;;
	*) ;;
	esac
}
check_name_part CFBundleShortVersionString "$VERSION"
check_name_part CFBundleVersion "$BUILD"

if [ "$OFFLINE" -eq 1 ]; then
	ZIP_NAME="Macdows-$VERSION-$BUILD$REHEARSAL_MARK.zip"
else
	ZIP_NAME="Macdows-$VERSION-$BUILD.zip"
fi
SUM_NAME="$ZIP_NAME.sha256"
for f in "$ZIP_NAME" "$SUM_NAME"; do
	if [ -e "$OUT/$f" ] || [ -L "$OUT/$f" ]; then
		die "$OUT/$f already exists; refusing to replace it"
	fi
done
log "input: $APP ($BUNDLE_ID $VERSION ($BUILD))"

# --- 2. signature -----------------------------------------------------------------------------
codesign --verify --deep --strict "$APP" || die "step 2: codesign --verify --deep --strict failed on $APP"
log "step 2: signature verified"

# --- 3. signature kind, team and stapled ticket (local checks only) -----------------------------
if [ "$OFFLINE" -eq 1 ]; then
	log "step 3: skipped (--offline): this is a rehearsal artifact, notarization not checked"
else
	DISPLAY_OUT="$(codesign -dvvv "$APP" 2>&1)" || die "step 3: codesign -dvvv failed on $APP"
	case "$NL$DISPLAY_OUT$NL" in
	*"${NL}Signature=adhoc$NL"*) die "step 3: $APP has an ad-hoc signature (codesign -dvvv: 'Signature=adhoc'); pass --offline for a rehearsal" ;;
	*) ;;
	esac
	TEAM_LINES="$(printf '%s\n' "$DISPLAY_OUT" | grep '^TeamIdentifier=' || true)"
	case "$TEAM_LINES" in
	"" | *"$NL"* | "TeamIdentifier=" | "TeamIdentifier=not set") die "step 3: no TeamIdentifier on $APP (codesign -dvvv: '${TEAM_LINES//$NL/ | }'); pass --offline for a rehearsal" ;;
	*) ;;
	esac
	case "$NL$DISPLAY_OUT$NL" in
	*"${NL}Notarization Ticket=stapled$NL"*) ;;
	*) die "step 3: no stapled notarization ticket on $APP (codesign -dvvv has no 'Notarization Ticket=stapled' line); pass --offline for a rehearsal" ;;
	esac
	log "step 3: not ad-hoc, ${TEAM_LINES}, a stapled notarization ticket is present (presence only; the ticket was not validated)"
fi

# --- 4. zip into a private temporary directory -------------------------------------------------
# The parent is fixed before mktemp runs, so the deletion guard compares against a value that
# does not come from the directory it is asked to delete.
PKG_TMP_PARENT="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
raw_tmp="$(mktemp -d "$PKG_TMP_PARENT/$TMP_PREFIX.XXXXXX")"
phys_tmp="$(cd "$raw_tmp" && pwd -P)"
[ "${phys_tmp%/*}" = "$PKG_TMP_PARENT" ] || die "step 4: the new temporary directory $phys_tmp is outside $PKG_TMP_PARENT (left in place)"
PKG_TMP="$phys_tmp"
: >"$PKG_TMP/$OWN_MARKER"
ZIP_TMP="$PKG_TMP/$ZIP_NAME"
run_child ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP_TMP" || die "step 4: ditto could not create the zip"
log "step 4: zip created"

# --- 5. read back ---------------------------------------------------------------------------
EXTRACT="$PKG_TMP/extract"
mkdir "$EXTRACT"
run_child ditto -x -k "$ZIP_TMP" "$EXTRACT" || die "step 5: ditto could not extract the zip"
entries="$(ls -A "$EXTRACT")"
[ "$entries" = "$APP_BASE" ] || die "step 5: the zip holds '${entries//$NL/ | }', expected exactly '$APP_BASE'"
BACK="$EXTRACT/$APP_BASE"
codesign --verify --deep --strict "$BACK" || die "step 5: the extracted bundle fails codesign --verify --deep --strict"

# tree_listing <dir>: one line per path below <dir>: type and permission bits, the relative path,
# and for a symbolic link its target. A symbolic link's own permission bits are dropped: ditto -x
# sets them from the umask. Sorted, so two trees compare by text.
tree_listing() {
	(cd "$1" && /usr/bin/find . -exec stat -f '%HT %Lp %N%SY' {} + | sed 's/^Symbolic Link [0-7]* /Symbolic Link /' | LC_ALL=C sort)
}
LIST_IN="$PKG_TMP/list-in.txt"
LIST_BACK="$PKG_TMP/list-back.txt"
tree_listing "$APP" >"$LIST_IN"
tree_listing "$BACK" >"$LIST_BACK"
cmp -s "$LIST_IN" "$LIST_BACK" \
	|| die "step 5: the extracted bundle differs from the input in its paths, types or permissions (first difference: $(diff "$LIST_IN" "$LIST_BACK" | sed -n '2p'))"
while IFS= read -r rel; do
	cmp -s "$APP/$rel" "$BACK/$rel" || die "step 5: the extracted file differs from the input: $rel"
done < <(cd "$APP" && /usr/bin/find . -type f | LC_ALL=C sort)
log "step 5: the extracted bundle verifies and matches the input file by file"

# --- 6. checksum file -------------------------------------------------------------------------
SUM_LINE="$(cd "$PKG_TMP" && shasum -a 256 "$ZIP_NAME")" || die "step 6: shasum failed"
ZIP_SHA="${SUM_LINE%% *}"
case "$ZIP_SHA" in
"" | *[!0-9a-f]*) die "step 6: unexpected shasum output: $SUM_LINE" ;;
*) ;;
esac
[ "${#ZIP_SHA}" -eq 64 ] || die "step 6: unexpected shasum output: $SUM_LINE"
printf '%s  %s\n' "$ZIP_SHA" "$ZIP_NAME" >"$PKG_TMP/$SUM_NAME"

# --- 7. publish without replacing anything ------------------------------------------------------
# publish <source> <name>: create <name> in the output directory exclusively (noclobber: the
# redirection fails if the name exists), record it, then fill it.
publish() {
	local dst="$OUT/$2" err
	if ! err="$( (
		set -C
		: >"$dst"
	) 2>&1)"; then
		if [ -e "$dst" ] || [ -L "$dst" ]; then
			die "step 7: $dst appeared while packaging; refusing to replace it"
		fi
		die "step 7: could not create $dst: $err"
	fi
	PUBLISHED="$PUBLISHED$NL$dst"
	cat "$1" >"$dst" || die "step 7: could not write $dst"
}
publish "$ZIP_TMP" "$ZIP_NAME"
publish "$PKG_TMP/$SUM_NAME" "$SUM_NAME"
OUT_LINE="$(cd "$OUT" && shasum -a 256 "$ZIP_NAME")" || die "step 7: shasum failed on the copied zip"
[ "${OUT_LINE%% *}" = "$ZIP_SHA" ] || die "step 7: the copied zip's SHA-256 differs from the one computed before copying"
ZIP_SIZE="$(stat -f %z "$OUT/$ZIP_NAME")"

printf 'zip:     %s\n' "$OUT/$ZIP_NAME"
printf 'size:    %s bytes\n' "$ZIP_SIZE"
printf 'sha256:  %s\n' "$ZIP_SHA"
printf 'sha256 file: %s\n' "$OUT/$SUM_NAME"
if [ "$OFFLINE" -eq 1 ]; then
	printf 'note:    rehearsal artifact (--offline): notarization was not checked\n'
fi
echo "package-app: OK"
PACKAGE_APP_COMPLETED=1
