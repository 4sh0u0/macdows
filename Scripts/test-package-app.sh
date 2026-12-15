#!/usr/bin/env bash
# test-package-app.sh: behaviour and source pins for Scripts/package-app.sh.
#
# What runs (macOS only; elsewhere one SKIP line and exit 0):
#   - a minimal .app fixture is built in a temp dir (a tiny C executable, an Info.plist, a resource
#     file whose name has a space, a relative symbolic link) and signed ad-hoc (`codesign -s -`, no
#     keychain identity). No real Macdows.app is ever used. A "stapled" fixture gets a fake
#     Contents/CodeResources after signing: that makes `codesign -dvvv` print
#     "Notarization Ticket=stapled" while --verify still passes (measured on the macOS this suite
#     was written on); it is not a real ticket, and the script refuses it without --offline
#     because the signature is ad-hoc (case R12);
#   - stand-ins first on PATH: xcrun, stapler, notarytool, spctl and curl only record that they were
#     called and fail; every behaviour case except the usage errors and the injected run asserts
#     that none of them was called. ditto and shasum
#     are forwarded to /usr/bin, except in the cases that ask a stand-in to block (to deliver a
#     signal at a known point), to pause before extracting, to ignore TERM until the suite lets it
#     exit (cases G-TERM-twice and G-HUP-twice), or to zip a tampered copy: one whose Info.plist
#     has other permission bits, one whose Contents/Resources directory has other permission bits,
#     or one whose fake ticket file has other bytes (these differences pass codesign on the macOS
#     this suite was written on, so only the script's read-back comparison can see them).
#     codesign is forwarded to /usr/bin, except that a case may have it print a given text for
#     `codesign -dvvv` (that is how a Developer ID signature with a team and a stapled ticket is
#     stood in for: no such signature is made here) or fail --verify on the extracted copy. mktemp
#     is forwarded and every path it prints is recorded; every behaviour case asserts that no
#     recorded path exists after the run (the T and G cases: after the script was stopped);
#   - usage errors (exit 2) and a run with an unbound variable injected half-way (a staged copy);
#   - each behaviour case runs under the system /bin/bash and through the shebang;
#   - source pins on the script under test, and a direct test of its deletion guard
#     (remove_own_tmp), sourced from the file's own text. The pins are a tripwire, not a proof:
#     they look for listed words in the code with comment lines removed, and code that spells a
#     tool or a path another way gets past them. The pins on CHILD_PID are text only and have no
#     behaviour case: that run_child empties CHILD_PID after its wait, and that nothing assigns
#     it again after that (the kill in the EXIT trap is a builtin, so no stand-in can show which
#     PID it was sent to). Not covered: an assignment that builds the name from pieces (eval, or
#     a name in quoted pieces given to export, read or printf -v).
#
# Usage: Scripts/test-package-app.sh
#   PACKAGE_APP_UNDER_TEST=<path>  test that copy of package-app.sh instead (a mutant). It is staged
#                                  next to a copy of this repository's App/project.yml.
# Exit: 0 when every case passes, 1 otherwise. Last line: "test-package-app: PASS|FAIL ...".
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_IN="${PACKAGE_APP_UNDER_TEST:-$SCRIPT_DIR/package-app.sh}"
PROJECT_IN="$SCRIPT_DIR/../App/project.yml"

if [ "$(uname -s)" != "Darwin" ]; then
	echo "test-package-app: SKIP not macOS (needs codesign, ditto and PlistBuddy)"
	exit 0
fi
for f in "$TARGET_IN" "$PROJECT_IN"; do
	[ -f "$f" ] || {
		echo "test-package-app: ERROR no such file: $f"
		exit 2
	}
done
for c in cc codesign ditto shasum stat cmp zipinfo xattr /usr/bin/perl /usr/bin/mktemp /usr/bin/find /usr/libexec/PlistBuddy; do
	command -v "$c" >/dev/null 2>&1 || {
		echo "test-package-app: ERROR required command not found: $c"
		exit 2
	}
done

TMP="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/package-app-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
TEST_COMPLETED=0
cleanup_on_exit() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
		status=1
		echo "test-package-app: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
	fi
	rm -rf "${TMP:?}"
	exit "$status"
}
trap cleanup_on_exit EXIT

pass=0
fail=0
ok() {
	pass=$((pass + 1))
	echo "  ok   $1"
}
bad() {
	fail=$((fail + 1))
	echo "  FAIL $1"
}
check() {
	local label="$1"
	shift
	if "$@"; then ok "$label"; else bad "$label"; fi
}

# --- staging: the script next to App/project.yml, as in the repository -----------------------
STAGE="$TMP/stage"
mkdir -p "$STAGE/Scripts" "$STAGE/App"
cp "$TARGET_IN" "$STAGE/Scripts/package-app.sh"
chmod +x "$STAGE/Scripts/package-app.sh"
cp "$PROJECT_IN" "$STAGE/App/project.yml"
SUT="$STAGE/Scripts/package-app.sh"
RELEASE_ID="$(awk '/^      configs:$/{c=1} c && /^        Release:$/{r=1; next} r && /^          PRODUCT_BUNDLE_IDENTIFIER: /{print $2; exit}' "$PROJECT_IN")"
DEV_ID="$RELEASE_ID.dev"

# --- stand-ins ----------------------------------------------------------------------------
STUBS="$TMP/stubs"
mkdir -p "$STUBS"
for t in xcrun stapler notarytool spctl curl; do
	cat >"$STUBS/$t" <<EOF
#!/bin/bash
printf '%s %s\n' "$t" "\$*" >>"\${PKG_CALLS_LOG:-/dev/null}"
exit 99
EOF
	chmod +x "$STUBS/$t"
done
cat >"$STUBS/mktemp" <<'EOF'
#!/bin/bash
out="$(/usr/bin/mktemp "$@")" || exit $?
printf '%s\n' "$out" >>"${PKG_MKTEMP_LOG:-/dev/null}"
printf '%s\n' "$out"
EOF
# ditto: PKG_STUB_BLOCK_DITTO=<marker> creates <marker> on a -c call and blocks until the suite
# removes it (30 s at most), then fails; PKG_STUB_PAUSE_DITTO=<marker> does the same but then goes on
# with the real ditto. PKG_STUB_TAMPER=mode zips a copy of the source whose
# Contents/Info.plist is mode 600; PKG_STUB_TAMPER=bytes, one whose Contents/CodeResources has
# other bytes (same length, same mode); PKG_STUB_TAMPER=dirmode, one whose Contents/Resources
# directory is mode 700. PKG_STUB_PAUSE_DITTO_X=<marker> pauses an -x call the way
# PKG_STUB_PAUSE_DITTO pauses a -c call; both create <marker>.went-on when they go on to the real
# ditto. PKG_STUB_DEAF_DITTO=<dir> makes a -c call create
# <dir>/started, answer TERM only by creating <dir>/termed, and exit 1 once <dir>/release exists
# (30 s at most).
cat >"$STUBS/ditto" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-c" ] && [ -n "${PKG_STUB_DEAF_DITTO:-}" ]; then
	trap ': >"$PKG_STUB_DEAF_DITTO/termed"' TERM
	: >"$PKG_STUB_DEAF_DITTO/started"
	i=0
	while [ ! -e "$PKG_STUB_DEAF_DITTO/release" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	exit 1
fi
if [ "${1:-}" = "-x" ] && [ -n "${PKG_STUB_PAUSE_DITTO_X:-}" ]; then
	: >"$PKG_STUB_PAUSE_DITTO_X"
	i=0
	while [ -e "$PKG_STUB_PAUSE_DITTO_X" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	: >"$PKG_STUB_PAUSE_DITTO_X.went-on"
	exec /usr/bin/ditto "$@"
fi
if [ "${1:-}" = "-c" ] && [ -n "${PKG_STUB_BLOCK_DITTO:-}" ]; then
	: >"$PKG_STUB_BLOCK_DITTO"
	i=0
	while [ -e "$PKG_STUB_BLOCK_DITTO" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	exit 1
fi
if [ "${1:-}" = "-c" ] && [ -n "${PKG_STUB_PAUSE_DITTO:-}" ]; then
	: >"$PKG_STUB_PAUSE_DITTO"
	i=0
	while [ -e "$PKG_STUB_PAUSE_DITTO" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	: >"$PKG_STUB_PAUSE_DITTO.went-on"
	exec /usr/bin/ditto "$@"
fi
if [ "${1:-}" = "-c" ] && [ -n "${PKG_STUB_TAMPER:-}" ]; then
	args=("$@")
	n=${#args[@]}
	src="${args[$((n - 2))]}"
	t="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/pkg-tamper.XXXXXX")"
	/usr/bin/ditto "$src" "$t/${src##*/}"
	if [ "$PKG_STUB_TAMPER" = mode ]; then
		chmod 600 "$t/${src##*/}/Contents/Info.plist"
	elif [ "$PKG_STUB_TAMPER" = dirmode ]; then
		chmod 700 "$t/${src##*/}/Contents/Resources"
	else
		printf 'FAKE TICKET\n' >"$t/${src##*/}/Contents/CodeResources"
	fi
	args[n - 2]="$t/${src##*/}"
	/usr/bin/ditto "${args[@]}"
	rc=$?
	rm -rf "$t"
	exit $rc
fi
exec /usr/bin/ditto "$@"
EOF
# shasum: PKG_STUB_BLOCK_SHASUM=<dir>:<marker> does the same for a call made from <dir>. (An earlier
# version waited for its parent to exit instead; with the call inside a command substitution that
# run hung, so the suite now releases the stand-in itself.)
cat >"$STUBS/shasum" <<'EOF'
#!/bin/bash
if [ -n "${PKG_STUB_BLOCK_SHASUM:-}" ] && [ "$PWD" = "${PKG_STUB_BLOCK_SHASUM%%:*}" ]; then
	m="${PKG_STUB_BLOCK_SHASUM#*:}"
	: >"$m"
	i=0
	while [ -e "$m" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	exit 1
fi
exec /usr/bin/shasum "$@"
EOF
# codesign: PKG_STUB_CODESIGN_DISPLAY=<file> prints <file> on stderr for a -dvvv call and exits 0;
# PKG_STUB_CODESIGN_FAIL_EXTRACT=1 fails a --verify call whose last argument has "/extract/" in it.
cat >"$STUBS/codesign" <<'EOF'
#!/bin/bash
if [ "${1:-}" = "-dvvv" ] && [ -n "${PKG_STUB_CODESIGN_DISPLAY:-}" ]; then
	cat "$PKG_STUB_CODESIGN_DISPLAY" >&2
	exit 0
fi
if [ "${1:-}" = "--verify" ] && [ -n "${PKG_STUB_CODESIGN_FAIL_EXTRACT:-}" ]; then
	case "${!#}" in
	*/extract/*) exit 1 ;;
	*) ;;
	esac
fi
exec /usr/bin/codesign "$@"
EOF
chmod +x "$STUBS/mktemp" "$STUBS/ditto" "$STUBS/shasum" "$STUBS/codesign"
# Texts for the codesign stand-in's -dvvv output (only the line shapes the script reads matter).
DISP="$TMP/display"
mkdir -p "$DISP"
disp_head='Executable=/x/PkgFixture.app/Contents/MacOS/PkgFixture
Format=app bundle with Mach-O thin (arm64)'
printf '%s\nAuthority=Developer ID Application: Example (ABCDE12345)\nNotarization Ticket=stapled\nTeamIdentifier=ABCDE12345\n' "$disp_head" >"$DISP/good"
printf '%s\nAuthority=Developer ID Application: Example (ABCDE12345)\nTeamIdentifier=ABCDE12345\n' "$disp_head" >"$DISP/no-ticket"
printf '%s\nNotarization Ticket=stapled\nTeamIdentifier=not set\n' "$disp_head" >"$DISP/team-not-set"
printf '%s\nNotarization Ticket=stapled\n' "$disp_head" >"$DISP/team-missing"
printf '%s\nSignature=adhoc\nNotarization Ticket=stapled\nTeamIdentifier=ABCDE12345\n' "$disp_head" >"$DISP/adhoc-with-team"
printf '%s\nNotarization Ticket=stapled\nTeamIdentifier=\n' "$disp_head" >"$DISP/team-empty"
printf '%s\nNotarization Ticket=stapled\nTeamIdentifier=ABCDE12345\nTeamIdentifier=FGHIJ67890\n' "$disp_head" >"$DISP/team-two-lines"

# --- fixture ------------------------------------------------------------------------------
printf 'int main(void) { return 0; }\n' >"$TMP/main.c"
cc -o "$TMP/PkgFixture" "$TMP/main.c" >/dev/null 2>&1 || {
	echo "test-package-app: ERROR could not compile the fixture executable"
	exit 2
}
# make_app <dir> <bundle id> <version> <build> [stapled]: <dir>/PkgFixture.app, ad-hoc signed.
make_app() {
	local dir="$1" id="$2" ver="$3" build="$4" stapled="${5:-}" app="$1/PkgFixture.app"
	mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
	cp "$TMP/PkgFixture" "$app/Contents/MacOS/PkgFixture"
	printf 'notes\n' >"$app/Contents/Resources/read me.txt"
	ln -s "read me.txt" "$app/Contents/Resources/alias.txt"
	/usr/libexec/PlistBuddy -c "Add :CFBundleExecutable string PkgFixture" \
		-c "Add :CFBundleIdentifier string $id" \
		-c "Add :CFBundlePackageType string APPL" \
		-c "Add :CFBundleShortVersionString string $ver" \
		-c "Add :CFBundleVersion string $build" "$app/Contents/Info.plist" >/dev/null
	codesign --force --sign - "$app" >/dev/null 2>&1
	if [ "$stapled" = stapled ]; then printf 'fake ticket\n' >"$app/Contents/CodeResources"; fi
	printf '%s' "$app"
}

# run_pkg <interpreter: bash32|shebang> <dir> <args...>: runs the staged script with the stand-ins
# first on PATH; output in <dir>/out.txt, stand-in calls in <dir>/calls.log, mktemp paths in
# <dir>/mktemp.log. Prints the exit code. RUN_UMASK=<mask> runs the script under that umask (the
# function runs in a command substitution, so the suite's own umask is not changed).
run_pkg() {
	local how="$1" dir="$2" rc
	shift 2
	: >"$dir/calls.log"
	: >"$dir/mktemp.log"
	if [ -n "${RUN_UMASK:-}" ]; then umask "$RUN_UMASK"; fi
	set +e
	if [ "$how" = bash32 ]; then
		PKG_CALLS_LOG="$dir/calls.log" PKG_MKTEMP_LOG="$dir/mktemp.log" PATH="$STUBS:$PATH" /bin/bash "$SUT" "$@" >"$dir/out.txt" 2>&1
	else
		PKG_CALLS_LOG="$dir/calls.log" PKG_MKTEMP_LOG="$dir/mktemp.log" PATH="$STUBS:$PATH" "$SUT" "$@" >"$dir/out.txt" 2>&1
	fi
	rc=$?
	set -e
	printf '%s' "$rc"
}

no_calls() { [ ! -s "$1/calls.log" ]; }
no_leftovers() {
	local p
	while IFS= read -r p; do
		[ -n "$p" ] || continue
		if [ -e "$p" ]; then return 1; fi
	done <"$1/mktemp.log"
	return 0
}
# entries <dir>: the names in <dir>, sorted, each followed by "|".
entries() { (cd "$1" && /usr/bin/find . -mindepth 1 -maxdepth 1 | sed 's|^\./||' | LC_ALL=C sort | tr '\n' '|'); }
dir_empty() { [ -z "$(ls -A "$1")" ]; }
# one_line_no_dir <file>: exactly one line, and no "/" in it.
one_line_no_dir() { [ "$(wc -l <"$1" | tr -d ' ')" = 1 ] && ! grep -q / "$1"; }
# only_old <dir> <name>: <name> is the only entry of <dir> and still holds "old".
only_old() { [ "$(ls -A "$1")" = "$2" ] && [ "$(cat "$1/$2")" = old ]; }
says() { grep -qF -- "$2" "$1/out.txt"; }
# last_line_ok <dir>: the last line of the output is exactly "package-app: OK".
last_line_ok() { [ "$(tail -n1 "$1/out.txt")" = "package-app: OK" ]; }

# same_tree <a> <b>: same paths, types, permission bits, link targets and file bytes.
listing() { (cd "$1" && /usr/bin/find . -exec stat -f '%HT %Lp %N%SY' {} + | LC_ALL=C sort); }
same_tree() {
	[ "$(listing "$1")" = "$(listing "$2")" ] && diff -r "$1" "$2" >/dev/null 2>&1
}

# refused <name> <dir> <rc> <expected text>: the shared assertions of a refusal.
refused() {
	local n="$1" dir="$2" rc="$3" text="$4"
	check "$n: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
	check "$n: names the failing step ('$text')" says "$dir" "$text"
	check "$n: no OK line" eval "! says '$dir' 'package-app: OK'"
	check "$n: output directory left empty" dir_empty "$dir/out"
	check "$n: no stand-in for a network tool was called" no_calls "$dir"
	check "$n: no temporary directory left behind" no_leftovers "$dir"
}

# --- source pins ----------------------------------------------------------------------------
echo "== source pins"
CODE="$(sed -e 's/^[[:space:]]*#.*$//' "$TARGET_IN")"
count() { printf '%s\n' "$CODE" | grep -cE -- "$1" || true; }
check "no network, credential or launch tool is named in the code (xcrun, stapler, notarytool, curl, wget, security, open, osascript, nc, ncat, telnet, ssh, scp, sftp, rsync)" \
	[ "$(count '(^|[^A-Za-z_-])(xcrun|stapler|notarytool|curl|wget|security|open|osascript|nc|ncat|telnet|ssh|scp|sftp|rsync)([^A-Za-z_-]|$)')" -eq 0 ]
check "no /dev/tcp or /dev/udp in the code" [ "$(count '/dev/(tcp|udp)')" -eq 0 ]
check "the code does not name the bundle's executable directory (Contents/MacOS)" [ "$(count 'Contents/MacOS')" -eq 0 ]
check "the code does not name the home directory (HOME, ~/)" [ "$(count 'HOME|~/')" -eq 0 ]
check "ditto runs through run_child, twice" [ "$(count '(^|[^A-Za-z_])run_child ditto ')" -eq 2 ]
check "no line starts with a bare ditto call" [ "$(count '^[[:space:]]*ditto ')" -eq 0 ]
check "rm -rf occurs exactly once" [ "$(count 'rm -rf')" -eq 1 ]
guard_body="$(awk '/^remove_own_tmp\(\) \{$/{g=1} g{print} g && /^}$/{exit}' "$TARGET_IN")"
check "the one rm -rf is inside remove_own_tmp" [ "$(printf '%s\n' "$guard_body" | grep -c 'rm -rf')" -eq 1 ]
check "mktemp occurs exactly once" [ "$(count 'mktemp')" -eq 1 ]
check "the success sentinel occurs exactly 3 times (init, trap read, final set)" [ "$(count 'PACKAGE_APP_COMPLETED')" -eq 3 ]
check "the sentinel is set on the last line" [ "$(sed -n '$p' "$TARGET_IN")" = "PACKAGE_APP_COMPLETED=1" ]
check "five traps: EXIT, HUP, INT, TERM, and the one in cleanup_on_exit that ignores HUP, INT and TERM" [ "$(count '(^|[^A-Za-z_])trap ')" -eq 5 ]
check "cleanup_on_exit holds the line that ignores HUP, INT and TERM (its place: case G-TERM-twice)" \
	[ "$(awk '/^cleanup_on_exit\(\) \{$/{g=1} g{print} g && /^}$/{exit}' "$TARGET_IN" | grep -cx "[[:space:]]*trap '' HUP INT TERM")" -eq 1 ]
check "the EXIT trap is cleanup_on_exit" [ "$(count '^trap cleanup_on_exit EXIT$')" -eq 1 ]
check "the HUP, INT and TERM traps exit with 128+N" \
	[ "$(count "^trap 'exit (129' HUP|130' INT|143' TERM)$")" -eq 3 ]
# shellcheck disable=SC2016 # the $ in the grep pattern is a literal
check "the EXIT trap stops and waits for a running child before removing anything" \
	[ "$(awk '/^cleanup_on_exit\(\) \{$/{g=1} g{print} g && /^}$/{exit}' "$TARGET_IN" | grep -cE 'kill -TERM "\$CHILD_PID"|wait "\$CHILD_PID"')" -eq 2 ]
# Text only (see the header): run_child empties CHILD_PID once, on the line after its wait.
# shellcheck disable=SC2016 # the $ in the grep pattern is a literal
check "run_child empties CHILD_PID on the line after its wait" \
	[ "$(awk '/^run_child\(\) \{$/{g=1} g{print} g && /^}$/{exit}' "$TARGET_IN" | grep -A1 -x '[[:space:]]*wait "\$CHILD_PID" || rc=\$?' | grep -cx '[[:space:]]*CHILD_PID=""')" -eq 1 ]
# The two pins below close the gap the pin above leaves: it does not see CHILD_PID being set to $!
# again after run_child emptied it. The first is the whole list of code lines that name CHILD_PID,
# in file order (the initial empty value, the EXIT trap's four lines, run_child's three).
child_pid_lines="$(printf '%s\n' "$CODE" | { grep -F 'CHILD_PID' || true; } | sed -e 's/^[[:space:]]*//' | tr '\n' '|')"
# shellcheck disable=SC2016 # the $ in the expected text is a literal
child_pid_want='CHILD_PID=""|if [ -n "$CHILD_PID" ]; then|kill -TERM "$CHILD_PID" 2>/dev/null|wait "$CHILD_PID" 2>/dev/null|CHILD_PID=""|CHILD_PID=$!|wait "$CHILD_PID" || rc=$?|CHILD_PID=""|'
check "the code lines that name CHILD_PID are exactly these eight, in this order (initial empty value, EXIT trap, run_child)" \
	[ "$child_pid_lines" = "$child_pid_want" ]
# shellcheck disable=SC2016 # the $ in the grep pattern is a literal
check "CHILD_PID is assigned from \$! once and emptied three times (four lines that contain CHILD_PID=)" \
	[ "$(count 'CHILD_PID=\$!')/$(count 'CHILD_PID=""')/$(count 'CHILD_PID=')" = "1/3/4" ]
check "no bare \"\${NAME[@]}\" expansion of a possibly empty array" [ "$(count '"\$\{[A-Za-z_]+\[@\]\}"')" -eq 0 ]

echo "== deletion guard, sourced from the script's own text"
guard_case() {
	local g="$TMP/guard" parent
	mkdir -p "$g/parent/macdows-pkg.ok" "$g/parent/macdows-pkg.nomark" "$g/parent/other.x" "$g/parent/sub/macdows-pkg.deep"
	: >"$g/parent/macdows-pkg.ok/.macdows-pkg-owned"
	: >"$g/parent/other.x/.macdows-pkg-owned"
	: >"$g/parent/sub/macdows-pkg.deep/.macdows-pkg-owned"
	ln -s "$g/parent/macdows-pkg.ok" "$g/parent/macdows-pkg.link"
	parent="$g/parent"
	(
		set +e
		# shellcheck disable=SC2034 # all three are read by the guard function that eval defines below
		TMP_PREFIX="macdows-pkg" OWN_MARKER=".macdows-pkg-owned" PKG_TMP_PARENT="$parent"
		eval "$guard_body"
		remove_own_tmp "$parent/macdows-pkg.nomark"
		remove_own_tmp "$parent/other.x"
		remove_own_tmp "$parent/sub/macdows-pkg.deep"
		remove_own_tmp "$parent/macdows-pkg.link"
	)
	check "guard: a directory without the marker file is kept" [ -d "$parent/macdows-pkg.nomark" ]
	check "guard: a directory with another name is kept" [ -d "$parent/other.x" ]
	check "guard: a directory that is not a direct child of the parent is kept" [ -d "$parent/sub/macdows-pkg.deep" ]
	check "guard: a symbolic link is kept" [ -L "$parent/macdows-pkg.link" ]
	check "guard: the target of that link is kept" [ -d "$parent/macdows-pkg.ok" ]
	(
		set +e
		# shellcheck disable=SC2034 # all three are read by the guard function that eval defines below
		TMP_PREFIX="macdows-pkg" OWN_MARKER=".macdows-pkg-owned" PKG_TMP_PARENT="$parent"
		eval "$guard_body"
		remove_own_tmp "$parent/macdows-pkg.ok"
	)
	check "guard: a marked direct child with the prefix is removed" [ ! -e "$parent/macdows-pkg.ok" ]
}
guard_case

BASH_VER="$(/bin/bash -c 'printf %s "$BASH_VERSION"')"
echo "== behaviour (system /bin/bash is $BASH_VER)"
for how in bash32 shebang; do
	H="$TMP/$how"
	mkdir -p "$H"

	# A1 normal path, --offline
	d="$H/a1"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 7)"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	n="$how A1 --offline normal path"
	zip="Macdows-0.1.0-7-UNNOTARIZED-REHEARSAL.zip"
	check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
	check "$n: the last line is exactly 'package-app: OK'" last_line_ok "$d"
	check "$n: exactly the rehearsal zip and its .sha256 in the output directory" \
		[ "$(entries "$d/out")" = "$zip|$zip.sha256|" ]
	check "$n: shasum -a 256 -c accepts the .sha256 file" eval "(cd '$d/out' && shasum -a 256 -c '$zip.sha256' >/dev/null 2>&1)"
	check "$n: the .sha256 file is one line naming the file only (no directory)" \
		one_line_no_dir "$d/out/$zip.sha256"
	check "$n: the printed SHA-256 equals the file's" says "$d" "sha256:  $(cut -d' ' -f1 "$d/out/$zip.sha256")"
	mkdir -p "$d/x"
	/usr/bin/ditto -x -k "$d/out/$zip" "$d/x" 2>/dev/null || true
	check "$n: the zip holds exactly PkgFixture.app" [ "$(ls -A "$d/x")" = "PkgFixture.app" ]
	check "$n: the extracted bundle equals the input file by file (paths, modes, links, bytes)" same_tree "$app" "$d/x/PkgFixture.app"
	check "$n: the extracted bundle passes codesign --verify --deep --strict" codesign --verify --deep --strict "$d/x/PkgFixture.app"
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# A2 without --offline; the codesign stand-in reports a Developer ID signature with a team
	# and a stapled ticket: the name carries no rehearsal marker
	d="$H/a2"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 8)"
	rc="$(PKG_STUB_CODESIGN_DISPLAY="$DISP/good" run_pkg "$how" "$d" "$app" "$d/out")"
	n="$how A2 team and stapled ticket reported, without --offline"
	check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
	check "$n: the last line is exactly 'package-app: OK'" last_line_ok "$d"
	check "$n: step 3 names the team it found" says "$d" "step 3: not ad-hoc, TeamIdentifier=ABCDE12345, a stapled notarization ticket is present"
	check "$n: exactly Macdows-0.1.0-8.zip and its .sha256, no rehearsal marker" \
		[ "$(entries "$d/out")" = "Macdows-0.1.0-8.zip|Macdows-0.1.0-8.zip.sha256|" ]
	check "$n: shasum -a 256 -c accepts the .sha256 file" eval "(cd '$d/out' && shasum -a 256 -c 'Macdows-0.1.0-8.zip.sha256' >/dev/null 2>&1)"
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# R1 development bundle id
	d="$H/r1"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$DEV_ID" 0.1.0 1)"
	refused "$how R1 development bundle id" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleIdentifier"

	# R2 broken signature (one byte of the executable changed after signing)
	d="$H/r2"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	printf 'X' | dd of="$app/Contents/MacOS/PkgFixture" bs=1 seek=100 conv=notrunc 2>/dev/null
	refused "$how R2 broken signature" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 2: codesign --verify --deep --strict failed"

	# R3 the zip name already exists / R3b only the .sha256 name exists
	d="$H/r3"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	printf 'old\n' >"$d/out/Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	n="$how R3 the zip already exists"
	check "$n: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
	check "$n: refused by the check before packaging" says "$d" "already exists; refusing to replace it"
	check "$n: refused before any temporary directory was made" [ ! -s "$d/mktemp.log" ]
	check "$n: the existing file is unchanged and nothing else was written" \
		only_old "$d/out" Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"
	d="$H/r3b"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	printf 'old\n' >"$d/out/Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip.sha256"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	n="$how R3b the .sha256 already exists"
	check "$n: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
	check "$n: the existing file is unchanged and no zip was written" \
		only_old "$d/out" Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip.sha256
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# R11 the zip name appears in the output directory while the zip is being made (after the
	# check before packaging): the exclusive creation must refuse it
	d="$H/r11"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	mark="$d/paused"
	: >"$d/calls.log"
	: >"$d/mktemp.log"
	set +e
	if [ "$how" = bash32 ]; then
		PKG_STUB_PAUSE_DITTO="$mark" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" /bin/bash "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
	else
		PKG_STUB_PAUSE_DITTO="$mark" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
	fi
	pid=$!
	i=0
	while [ ! -e "$mark" ] && [ "$i" -lt 150 ]; do
		sleep 0.2
		i=$((i + 1))
	done
	reached=0
	[ -e "$mark" ] && reached=1
	printf 'old\n' >"$d/out/Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip"
	rm -f "$mark"
	wait "$pid"
	rc=$?
	set -e
	n="$how R11 the zip name appears during packaging"
	check "$n: the stand-in was reached" [ "$reached" -eq 1 ]
	check "$n: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
	check "$n: refused at creation" says "$d" "appeared while packaging; refusing to replace it"
	check "$n: the file that appeared is unchanged and nothing else was written" \
		only_old "$d/out" Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# R4 without --offline: team reported, no stapled ticket (codesign stand-in)
	d="$H/r4"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	refused "$how R4 no stapled ticket, without --offline" "$d" "$(PKG_STUB_CODESIGN_DISPLAY="$DISP/no-ticket" run_pkg "$how" "$d" "$app" "$d/out")" "step 3: no stapled notarization ticket"

	# R12 without --offline: the real codesign on an ad-hoc fixture with a fake ticket file, which
	# it reports as "Notarization Ticket=stapled": refused for the ad-hoc signature
	d="$H/r12"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1 stapled)"
	refused "$how R12 ad-hoc signature with a fake ticket file, without --offline" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out")" "step 3: $app has an ad-hoc signature"

	# R-team-not-set, R-team-missing, R-adhoc-with-team, R-team-empty, R-team-two-lines: without
	# --offline, codesign stand-in: TeamIdentifier=not set; no TeamIdentifier line; Signature=adhoc
	# next to a team and a ticket; TeamIdentifier= with no value; two TeamIdentifier lines
	for v in team-not-set team-missing adhoc-with-team team-empty team-two-lines; do
		d="$H/r-$v"
		mkdir -p "$d/out"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		case "$v" in
		adhoc-with-team) text="step 3: $app has an ad-hoc signature" ;;
		*) text="step 3: no TeamIdentifier on $app" ;;
		esac
		refused "$how R-$v without --offline" "$d" "$(PKG_STUB_CODESIGN_DISPLAY="$DISP/$v" run_pkg "$how" "$d" "$app" "$d/out")" "$text"
	done

	# R5 input is not a directory; R6 no Info.plist; R7 a version that would leave the output dir
	d="$H/r5"
	mkdir -p "$d/out"
	printf 'x' >"$d/Plain.app"
	refused "$how R5 input is a file" "$d" "$(run_pkg "$how" "$d" "$d/Plain.app" "$d/out" --offline)" "step 1: input is not a directory"
	d="$H/r6"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	rm "$app/Contents/Info.plist"
	refused "$how R6 no Info.plist" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: no Contents/Info.plist"
	d="$H/r7"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 "../../1")"
	refused "$how R7 CFBundleVersion with a path separator" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleVersion"

	# R8 project.yml without a single Release id (a staged variant with two)
	d="$H/r8"
	mkdir -p "$d/out" "$d/stage/Scripts" "$d/stage/App"
	cp "$SUT" "$d/stage/Scripts/package-app.sh"
	awk '{print} /^          PRODUCT_BUNDLE_IDENTIFIER: /{print}' "$STAGE/App/project.yml" >"$d/stage/App/project.yml"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	SUT_SAVED="$SUT"
	SUT="$d/stage/Scripts/package-app.sh"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	SUT="$SUT_SAVED"
	refused "$how R8 two Release ids in project.yml" "$d" "$rc" "step 1: expected exactly one Release PRODUCT_BUNDLE_IDENTIFIER"

	# R9 the zip differs from the input only in a permission bit (codesign does not see it)
	d="$H/r9"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	refused "$how R9 read-back differs in permissions" "$d" "$(PKG_STUB_TAMPER=mode run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 5: the extracted bundle differs"

	# R10 the zip differs from the input only in the bytes of a file outside the seal (the fake
	# ticket): codesign and the path/mode listing both pass, only the byte comparison sees it
	d="$H/r10"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1 stapled)"
	refused "$how R10 read-back differs in the bytes of one file" "$d" "$(PKG_STUB_TAMPER=bytes run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 5: the extracted file differs"

	# R21 the zip differs from the input only in a directory's permission bits (codesign does not
	# see them): only the script's path/mode listing can see it
	d="$H/r21"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	refused "$how R21 read-back differs in a directory's permissions" "$d" "$(PKG_STUB_TAMPER=dirmode run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 5: the extracted bundle differs"

	# R16 the extracted copy fails codesign --verify (codesign stand-in) while its paths, modes and
	# bytes match the input
	d="$H/r16"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	refused "$how R16 the extracted copy fails codesign" "$d" "$(PKG_STUB_CODESIGN_FAIL_EXTRACT=1 run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 5: the extracted bundle fails codesign"

	# R17/R18 a version or a build outside digits and dots (a '-' or a letter)
	d="$H/r17"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0-beta 1)"
	refused "$how R17 CFBundleShortVersionString with a hyphen and letters" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleShortVersionString '0.1.0-beta' cannot be used"
	d="$H/r18"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1a)"
	refused "$how R18 CFBundleVersion with a letter" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleVersion '1a' cannot be used"

	# R17b/R18b a '-' between digits, in the version and in the build
	d="$H/r17b"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1-2 1)"
	refused "$how R17b CFBundleShortVersionString with a hyphen" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleShortVersionString '0.1-2' cannot be used"
	d="$H/r18b"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1-2)"
	refused "$how R18b CFBundleVersion with a hyphen" "$d" "$(run_pkg "$how" "$d" "$app" "$d/out" --offline)" "step 1: CFBundleVersion '1-2' cannot be used"

	# R19 a symbolic link named X.app that resolves to a bundle directory named NotAnApp
	d="$H/r19"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	mv "$app" "$d/NotAnApp"
	ln -s "$d/NotAnApp" "$d/X.app"
	refused "$how R19 X.app links to a directory not named *.app" "$d" "$(run_pkg "$how" "$d" "$d/X.app" "$d/out" --offline)" "step 1: input is not named *.app (resolved to $d/NotAnApp)"

	# R20 the output directory is not writable: refused at creation, not reported as a name that
	# appeared
	d="$H/r20"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	chmod 555 "$d/out"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	chmod 755 "$d/out"
	refused "$how R20 output directory not writable" "$d" "$rc" "step 7: could not create $d/out/Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip"
	check "$how R20 output directory not writable: not reported as a name that appeared" eval "! says '$d' 'appeared while packaging'"

	# A3/A4 normal path under umask 077 and 002 (the fixture has a symbolic link)
	for m in 077 002; do
		d="$H/a-umask-$m"
		mkdir -p "$d/out"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		rc="$(RUN_UMASK=$m run_pkg "$how" "$d" "$app" "$d/out" --offline)"
		n="$how A-umask-$m normal path under umask $m"
		check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
		check "$n: the last line is exactly 'package-app: OK'" last_line_ok "$d"
		check "$n: shasum -a 256 -c accepts the .sha256 file" eval "(cd '$d/out' && shasum -a 256 -c 'Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip.sha256' >/dev/null 2>&1)"
		check "$n: no stand-in for a network tool was called" no_calls "$d"
		check "$n: no temporary directory left behind" no_leftovers "$d"
	done

	# A5 the input path ends in two slashes
	d="$H/a5"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	rc="$(run_pkg "$how" "$d" "$app//" "$d/out" --offline)"
	n="$how A5 input path with two trailing slashes"
	check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
	check "$n: the last line is exactly 'package-app: OK'" last_line_ok "$d"
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# X1 a file with an extended attribute (set after signing; codesign --verify still passes on
	# the macOS this suite was written on): the attribute goes into __MACOSX/, not into a ._ entry
	# next to the file
	d="$H/x1"
	mkdir -p "$d/out"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	xattr -w com.example.package-app-test 1 "$app/Contents/Resources/read me.txt"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	n="$how X1 extended attribute on a file"
	zip="$d/out/Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip"
	# The listing goes to a file first: grep -q on a pipe under pipefail can fail with SIGPIPE.
	zipinfo -1 "$zip" >"$d/zip-entries.txt" 2>/dev/null || true
	check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
	check "$n: the zip has a __MACOSX/ entry for the attribute" grep -qx '__MACOSX/PkgFixture.app/Contents/Resources/\._read me.txt' "$d/zip-entries.txt"
	check "$n: no ._ entry outside __MACOSX/" eval "! grep -q '^PkgFixture.app/\(.*/\)\{0,1\}\._' '$d/zip-entries.txt'"
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# U1-U3 usage errors: exit 2 and nothing written
	for u in none three unknown; do
		d="$H/u-$u"
		mkdir -p "$d/out"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		case "$u" in
		none) rc="$(run_pkg "$how" "$d")" ;;
		three) rc="$(run_pkg "$how" "$d" "$app" "$d/out" "$d/out")" ;;
		*) rc="$(run_pkg "$how" "$d" "$app" "$d/out" --bogus)" ;;
		esac
		n="$how U-$u usage error ($u)"
		check "$n: exit 2 (got $rc)" [ "$rc" -eq 2 ]
		check "$n: output directory left empty" dir_empty "$d/out"
		check "$n: no temporary directory left behind" no_leftovers "$d"
	done

	# I1 an unbound variable injected after the read-back (bash 3.2 can report status 0 to the
	# EXIT trap then; the success sentinel must turn that into a failure)
	d="$H/i1"
	mkdir -p "$d/out" "$d/stage/Scripts" "$d/stage/App"
	awk 'index($0, "log \"step 5: the extracted bundle verifies") == 1 { print; print "echo \"$PKG_TEST_UNBOUND_VARIABLE\""; next } { print }' "$SUT" >"$d/stage/Scripts/package-app.sh"
	cp "$STAGE/App/project.yml" "$d/stage/App/project.yml"
	chmod +x "$d/stage/Scripts/package-app.sh"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	n="$how I1 unbound variable injected after step 5"
	check "$n: the injection landed exactly once" [ "$(grep -c 'PKG_TEST_UNBOUND_VARIABLE' "$d/stage/Scripts/package-app.sh")" -eq 1 ]
	SUT_SAVED="$SUT"
	SUT="$d/stage/Scripts/package-app.sh"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out" --offline)"
	SUT="$SUT_SAVED"
	check "$n: non-zero exit (got $rc)" [ "$rc" -ne 0 ]
	check "$n: no OK line" eval "! says '$d' 'package-app: OK'"
	check "$n: output directory left empty" dir_empty "$d/out"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# S1 spaces in the input path and in the output path
	d="$H/s1 with space"
	mkdir -p "$d/out dir"
	app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
	rc="$(run_pkg "$how" "$d" "$app" "$d/out dir" --offline)"
	n="$how S1 spaces in both paths"
	check "$n: exit 0 (got $rc)" [ "$rc" -eq 0 ]
	check "$n: the last line is exactly 'package-app: OK'" last_line_ok "$d"
	check "$n: shasum -a 256 -c accepts the .sha256 file" eval "(cd \"\$d/out dir\" && shasum -a 256 -c Macdows-0.1.0-1-UNNOTARIZED-REHEARSAL.zip.sha256 >/dev/null 2>&1)"
	check "$n: no stand-in for a network tool was called" no_calls "$d"
	check "$n: no temporary directory left behind" no_leftovers "$d"

	# T1 TERM while the zip is being made; T2 TERM after both files were created in the output dir
	for point in zip publish; do
		d="$H/t-$point"
		mkdir -p "$d/out"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		mark="$d/blocked"
		: >"$d/calls.log"
		: >"$d/mktemp.log"
		set +e
		if [ "$point" = zip ]; then
			export PKG_STUB_BLOCK_DITTO="$mark"
		else
			out_phys="$(cd "$d/out" && pwd -P)"
			export PKG_STUB_BLOCK_SHASUM="$out_phys:$mark"
		fi
		if [ "$how" = bash32 ]; then
			PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" /bin/bash "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		else
			PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		fi
		pid=$!
		unset PKG_STUB_BLOCK_DITTO PKG_STUB_BLOCK_SHASUM
		i=0
		while [ ! -e "$mark" ] && [ "$i" -lt 150 ]; do
			sleep 0.2
			i=$((i + 1))
		done
		reached=0
		[ -e "$mark" ] && reached=1
		kill -TERM "$pid" 2>/dev/null
		sleep 0.5
		rm -f "$mark"
		wait "$pid"
		rc=$?
		set -e
		n="$how T-$point TERM while blocked at the $point step"
		check "$n: the stand-in was reached" [ "$reached" -eq 1 ]
		check "$n: exit status 143 (got $rc)" [ "$rc" -eq 143 ]
		check "$n: output directory left empty" dir_empty "$d/out"
		check "$n: no stand-in for a network tool was called" no_calls "$d"
		check "$n: no temporary directory left behind" no_leftovers "$d"
	done

	# G1-G3 TERM, HUP or INT sent to the script alone while its ditto -c is paused, and G4 TERM
	# while its ditto -x is paused; the suite then lets the stand-in go on with the real ditto. The
	# script must end while the stand-in is still paused, and must have stopped that ditto: after it
	# exits and 2 s more, the stand-in has not gone on to the real ditto (it creates
	# <marker>.went-on when it does) and the script's private TMPDIR holds no macdows-pkg.* entry.
	# An orphaned ditto -c recreated the directory with a complete zip in it; an orphaned ditto -x
	# did not recreate it in this suite's runs, so the went-on file is what sees it. perl resets the
	# three signals to their default first: a job started with & by a non-interactive shell ignores
	# INT, and a signal ignored on entry cannot be trapped.
	for g in TERM HUP INT TERM-x; do
		sig="${g%-x}"
		d="$H/g-$g"
		mkdir -p "$d/out" "$d/tmpparent"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		mark="$d/paused"
		: >"$d/calls.log"
		: >"$d/mktemp.log"
		case "$sig" in
		TERM) want=143 ;;
		HUP) want=129 ;;
		*) want=130 ;;
		esac
		if [ "$g" = TERM-x ]; then
			pause_c="" pause_x="$mark" stage="ditto -x"
		else
			pause_c="$mark" pause_x="" stage="ditto -c"
		fi
		set +e
		if [ "$how" = bash32 ]; then
			TMPDIR="$d/tmpparent" PKG_STUB_PAUSE_DITTO="$pause_c" PKG_STUB_PAUSE_DITTO_X="$pause_x" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" \
				/usr/bin/perl -e '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec { $ARGV[0] } @ARGV or exit 127' /bin/bash "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		else
			TMPDIR="$d/tmpparent" PKG_STUB_PAUSE_DITTO="$pause_c" PKG_STUB_PAUSE_DITTO_X="$pause_x" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" \
				/usr/bin/perl -e '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec { $ARGV[0] } @ARGV or exit 127' "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		fi
		pid=$!
		i=0
		while [ ! -e "$mark" ] && [ "$i" -lt 150 ]; do
			sleep 0.2
			i=$((i + 1))
		done
		reached=0
		[ -e "$mark" ] && reached=1
		kill "-$sig" "$pid" 2>/dev/null
		# The script should end while the stand-in is still paused (it stops its ditto itself);
		# wait up to 10 s for that before letting the stand-in go on.
		i=0
		while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 50 ]; do
			sleep 0.2
			i=$((i + 1))
		done
		ended_first=1
		kill -0 "$pid" 2>/dev/null && ended_first=0
		rm -f "$mark"
		wait "$pid"
		rc=$?
		sleep 2
		set -e
		n="$how G-$g $sig to the script while $stage is paused, then ditto let go on"
		check "$n: the stand-in was reached" [ "$reached" -eq 1 ]
		check "$n: the script ended before the stand-in was let go on" [ "$ended_first" -eq 1 ]
		check "$n: exit status $want (got $rc)" [ "$rc" -eq "$want" ]
		check "$n: no OK line" eval "! says '$d' 'package-app: OK'"
		check "$n: output directory left empty" dir_empty "$d/out"
		check "$n: no macdows-pkg.* entry in the script's TMPDIR afterwards" [ -z "$(/usr/bin/find "$d/tmpparent" -mindepth 1 -maxdepth 1 -name 'macdows-pkg.*')" ]
		check "$n: the paused stand-in did not go on to the real ditto" [ ! -e "$mark.went-on" ]
		check "$n: no stand-in for a network tool was called" no_calls "$d"
		check "$n: no temporary directory left behind" no_leftovers "$d"
	done

	# G-TERM-twice and G-HUP-twice: the ditto -c stand-in does not exit on the TERM that the script
	# sends it while cleaning up; it only creates a file, then waits for the suite to let it exit.
	# The suite sends the signal (TERM or HUP) to the script, waits for that file (the script is then
	# waiting for its ditto inside cleanup_on_exit), checks that the script is still running 1 s
	# later, sends a second signal of the same kind, then lets the stand-in exit. The second signal
	# must not cut the cleanup short; the exit status is that of the first signal (143 for TERM, 129
	# for HUP). The still-running check cannot turn red on correct code, which is waiting for its
	# ditto at that point; a script that does not wait could in principle get past it only if it had
	# not yet exited 1 s after the stand-in saw TERM.
	# INT is not in this loop. Measured with an INT version of this group (592 cases, all green
	# against the unchanged script): with INT removed from the ignore line of cleanup_on_exit, 2 of
	# its 9 cells were red for the script run through its shebang (bash 5.3.20 on that machine) and
	# none for the script run by /bin/bash 3.2.57 (2 runs, one machine).
	for gs in TERM HUP; do
		case "$gs" in
		TERM) want=143 saw="the stand-in saw the first TERM" ;;
		HUP) want=129 saw="the stand-in saw a TERM from the script after the first HUP" ;;
		esac
		d="$H/g-$gs-twice"
		mkdir -p "$d/out" "$d/tmpparent" "$d/deaf"
		app="$(make_app "$d" "$RELEASE_ID" 0.1.0 1)"
		: >"$d/calls.log"
		: >"$d/mktemp.log"
		set +e
		if [ "$how" = bash32 ]; then
			TMPDIR="$d/tmpparent" PKG_STUB_DEAF_DITTO="$d/deaf" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" \
				/usr/bin/perl -e '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec { $ARGV[0] } @ARGV or exit 127' /bin/bash "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		else
			TMPDIR="$d/tmpparent" PKG_STUB_DEAF_DITTO="$d/deaf" PKG_CALLS_LOG="$d/calls.log" PKG_MKTEMP_LOG="$d/mktemp.log" PATH="$STUBS:$PATH" \
				/usr/bin/perl -e '$SIG{$_} = "DEFAULT" for qw(INT HUP TERM); exec { $ARGV[0] } @ARGV or exit 127' "$SUT" "$app" "$d/out" --offline >"$d/out.txt" 2>&1 &
		fi
		pid=$!
		i=0
		while [ ! -e "$d/deaf/started" ] && [ "$i" -lt 150 ]; do
			sleep 0.2
			i=$((i + 1))
		done
		reached=0
		[ -e "$d/deaf/started" ] && reached=1
		kill "-$gs" "$pid" 2>/dev/null
		i=0
		while [ ! -e "$d/deaf/termed" ] && [ "$i" -lt 150 ]; do
			sleep 0.2
			i=$((i + 1))
		done
		termed=0
		[ -e "$d/deaf/termed" ] && termed=1
		sleep 1
		still_running=0
		kill -0 "$pid" 2>/dev/null && still_running=1
		kill "-$gs" "$pid" 2>/dev/null
		sleep 0.5
		: >"$d/deaf/release"
		wait "$pid"
		rc=$?
		sleep 1
		set -e
		n="$how G-$gs-twice a second $gs while the script waits for a ditto that ignores TERM"
		check "$n: the stand-in was reached" [ "$reached" -eq 1 ]
		check "$n: $saw" [ "$termed" -eq 1 ]
		check "$n: the script was still running 1 s after that (waiting for its ditto)" [ "$still_running" -eq 1 ]
		check "$n: exit status $want (got $rc)" [ "$rc" -eq "$want" ]
		check "$n: no OK line" eval "! says '$d' 'package-app: OK'"
		check "$n: output directory left empty" dir_empty "$d/out"
		check "$n: no macdows-pkg.* entry in the script's TMPDIR afterwards" [ -z "$(/usr/bin/find "$d/tmpparent" -mindepth 1 -maxdepth 1 -name 'macdows-pkg.*')" ]
		check "$n: no stand-in for a network tool was called" no_calls "$d"
		check "$n: no temporary directory left behind" no_leftovers "$d"
	done
done

EXPECTED_CASES=576
if [ $((pass + fail)) -ne "$EXPECTED_CASES" ]; then
	bad "case tally: $((pass + fail)) cases reported, expected $EXPECTED_CASES -- a case was removed, produced no verdict, or was added"
fi
echo
TEST_COMPLETED=1
if [ "$fail" -eq 0 ]; then
	echo "test-package-app: PASS $pass cases, 0 failed (system bash $BASH_VER)"
else
	echo "test-package-app: FAIL $pass passed, $fail failed (system bash $BASH_VER)"
fi
[ "$fail" -eq 0 ]
