#!/usr/bin/env bash
# test-rdpsnd.sh: build Tools/rdpsnd-check against a FreeRDP install prefix and run it -- an
# OFFLINE and SILENT behaviour check (no socket, no host, no credentials, nothing played) of the
# prefix's built-in rdpsnd channel under the argument vector the App's On mode passes
# (App/CRBridge/CRSession.mm, crb_rdpsnd_playback_args; adr/0026 L1). The server PDUs come from
# FreeRDP's own server-side rdpsnd encoder. It records which of a representative server format
# list the client offers back (Q1), what the client does when the host picks 8-bit PCM (Q2) or a
# rate other than 44.1 kHz (Q3), what happens to later wave data after the output device failed to
# open (Q4), and what Off's FreeRDP default (`rdpsnd sys:fake`) offers (Q5).
#
# Silent by construction: the `mac` backend's Open / Play / SetVolume / Close are replaced with
# recorders before the channel holds the device, and no wave is fed unless they are; the two
# AVFoundation cases run in a child process and never start an engine on a device. Where CoreAudio
# reports no default output device, the AVFoundation case that needs the output unit is skipped and
# the skip is counted in the verdict line; with a device present, a probe that cannot run is a FAIL.
#
# Not Scripts/probe.sh and nothing like it: no host.env, no boundary gate, nothing dials.
#
# NOT RUN IN CI, on purpose: adr/0026 A-8 places this offline rdpsnd check (lane L1b) on the
# maintainer's Mac, outside CI. Whether it should also run in CI is a separate decision for the
# owner. Run it locally, from the repository root, after Scripts/build-freerdp.sh:
#   Scripts/test-rdpsnd.sh          (or: /bin/bash Scripts/test-rdpsnd.sh)
# and read the last line. RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE=1 is a test-only switch that makes
# the binary judge as if there were no default output device (the system's sound settings are not
# touched); a run with it set is marked in the verdict line and is not a real result.
#
# The argument vector is read from the one place it lives, CRSession.mm, after its comments are
# stripped: exactly one definition of crb_rdpsnd_playback_args (it may span lines), with exactly four
# elements -- the token RDPSND_CHANNEL_NAME and three "<key>:<value>" string literals -- and that
# same array passed to both channel adds (freerdp_client_add_static_channel and
# freerdp_client_add_dynamic_channel). Anything else and the run cannot judge.
#
# Usage: Scripts/test-rdpsnd.sh
#   CRDP_FREERDP_PREFIX=<prefix>   check that prefix instead of .build/freerdp/current/prefix
# The binary is built under .build/rdpsnd-check/<key>/ (untracked), keyed like
# Scripts/test-cliprdr.sh. Configure and build output goes to stderr; stdout is the binary's case
# lines, ending in one verdict line "rdpsnd-check: PASS|FAIL|ERROR ...".
# Exit: 0 PASS; 1 FAIL (the channel does not behave as recorded); 2 ERROR (could not judge: no
# prefix, no toolchain, no vector, the build failed, the binary crashed, a self-check failed, the
# CoreAudio query failed, or the device state could not be confirmed independently); 3 the test
# switch was set: the run is not a result, whatever its last line says.
#
# The verdict line is pinned here (there is no CI step to check it): EXPECTED_CASES and
# EXPECTED_SELF_CHECKS below must equal the tool's EXPECTED_CASES / EXPECTED_SELF_CHECKS in
# Tools/rdpsnd-check/rdpsnd-check.c. Adding or removing a case or a self-check means changing
# four places: the tool's counting (the case/self-check itself and its EXPECTED_* define), the
# two constants below, and the shape of the tool's "self-check <n>: ... -> ok" lines if that
# changes (SELF_OK_PATTERN below, which counts them); the case patterns further down are built
# from the constants. Before a PASS is accepted the script counts the tool's own "ok" self-check
# lines: exactly EXPECTED_SELF_CHECKS of them, whatever the verdict line says.
# The skip count must agree with the tool's own CoreAudio line: 0 with a default output device,
# at most MAX_SKIPS_WITHOUT_DEVICE (the two AVFoundation cases) without one, exactly 1 under the
# test switch (whose verdict line carries its NOT A REAL RESULT marker; such a run exits 3, never
# 0, and is never a result). Without the switch the script also asks the system, on its own and
# through system_profiler, whether a default output device exists, and compares: the tool's line
# and the system's answer must agree, else the run cannot judge (the tool's probe is never taken on
# its own word). system_profiler SPAudioDataType plays nothing and changes no setting.
set -euo pipefail
EXPECTED_CASES=14
EXPECTED_SELF_CHECKS=8
MAX_SKIPS_WITHOUT_DEVICE=2
SELF_OK_PATTERN='^self-check [0-9][0-9]*: .* -> ok$'
SYSTEM_PROFILER_SECONDS=20
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=Scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"

cannot_judge() {
	log "ERROR: $*"
	echo "rdpsnd-check: ERROR $* -- this run cannot judge the rdpsnd channel"
	exit 2
}

# Asks the system, independently of the tool, whether a default output device exists: sets
# SYS_DEVICE to "present" or "absent", or cannot judge. The query is bounded (it is killed after
# SYSTEM_PROFILER_SECONDS) and neither a failure nor an unreadable answer falls back to the tool.
SYS_DEVICE=""
ask_system_default_output() {
	local sp=/usr/sbin/system_profiler out="$1" pid ticks=0 sprc
	[ -x "$sp" ] || cannot_judge "no $sp to confirm the default output device independently"
	rm -f "$out"
	"$sp" SPAudioDataType >"$out" 2>/dev/null &
	pid=$!
	while kill -0 "$pid" 2>/dev/null; do
		if [ "$ticks" -ge $((SYSTEM_PROFILER_SECONDS * 5)) ]; then
			kill -9 "$pid" 2>/dev/null || true
			wait "$pid" 2>/dev/null || true
			cannot_judge "system_profiler SPAudioDataType did not finish within ${SYSTEM_PROFILER_SECONDS} s; the default output device could not be confirmed independently"
		fi
		sleep 0.2
		ticks=$((ticks + 1))
	done
	if wait "$pid"; then sprc=0; else sprc=$?; fi
	[ "$sprc" = "0" ] || cannot_judge "system_profiler SPAudioDataType exited $sprc; the default output device could not be confirmed independently"
	if grep -qE '^[[:space:]]*Default Output Device: Yes[[:space:]]*$' "$out"; then
		SYS_DEVICE=present
	elif grep -qx 'Audio:' "$out"; then
		SYS_DEVICE=absent
	else
		cannot_judge "system_profiler SPAudioDataType printed neither a default output device nor an Audio section; the default output device could not be confirmed independently"
	fi
}

for c in cmake pkg-config; do
	command -v "$c" >/dev/null 2>&1 || cannot_judge "required command not found: $c"
done

ARGS_SOURCE="$CRDP_REPO_ROOT/App/CRBridge/CRSession.mm"
[ -f "$ARGS_SOURCE" ] || cannot_judge "no $ARGS_SOURCE to read the rdpsnd argument vector from"
command -v perl >/dev/null 2>&1 || cannot_judge "required command not found: perl"
# The source without its comments (block and line comments), so a definition left in a comment
# cannot be read as the live one.
CODE="$(perl -0777 -pe 's{/\*.*?\*/}{ }gs; s{//[^\n]*}{}g' "$ARGS_SOURCE")"
DEFS="$(printf '%s\n' "$CODE" | grep -cE 'crb_rdpsnd_playback_args\[\][[:space:]]*=' || true)"
[ "$DEFS" = "1" ] || cannot_judge "expected exactly one definition of crb_rdpsnd_playback_args outside comments in $ARGS_SOURCE, found $DEFS"
USES="$(printf '%s\n' "$CODE" | grep -cE 'freerdp_client_add_(static|dynamic)_channel\(settings, ARRAYSIZE\(crb_rdpsnd_playback_args\), crb_rdpsnd_playback_args\)' || true)"
[ "$USES" = "2" ] || cannot_judge "expected crb_rdpsnd_playback_args in both channel adds outside comments in $ARGS_SOURCE, found $USES"
BODY="$(printf '%s' "$CODE" | perl -0777 -ne 'print $1 if /crb_rdpsnd_playback_args\[\]\s*=\s*\{([^}]*)\}/s')"
VECTOR=()
while IFS= read -r element; do
	[ -n "$element" ] && VECTOR+=("$element")
done < <(printf '%s\n' "$BODY" | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')
[ "${#VECTOR[@]}" = "4" ] || cannot_judge "expected four elements in crb_rdpsnd_playback_args, found ${#VECTOR[@]}"
[ "${VECTOR[0]}" = "RDPSND_CHANNEL_NAME" ] || cannot_judge "the first element of crb_rdpsnd_playback_args is not RDPSND_CHANNEL_NAME"
for i in 1 2 3; do
	[[ "${VECTOR[$i]}" =~ ^\"[a-z]+:[A-Za-z0-9]+\"$ ]] || cannot_judge "element $i of crb_rdpsnd_playback_args is not a \"<key>:<value>\" literal: ${VECTOR[$i]}"
	VECTOR[i]="${VECTOR[$i]//\"/}"
done
log "rdpsnd argument vector from CRSession.mm: ${VECTOR[*]}"

PREFIX_IN="${CRDP_FREERDP_PREFIX:-$CRDP_BUILD_DIR/freerdp/current/prefix}"
[ -d "$PREFIX_IN" ] || cannot_judge "no FreeRDP prefix at $PREFIX_IN -- run Scripts/build-freerdp.sh first, or set CRDP_FREERDP_PREFIX"
# Physical path: `current` is a moving link (see Scripts/test-cliprdr.sh).
FREERDP_PREFIX="$(cd "$PREFIX_IN" && pwd -P)"
CONFIG_DIR="$(basename "$(dirname "$FREERDP_PREFIX")")"
if [[ "$CONFIG_DIR" =~ ^[0-9a-f]{16}$ ]]; then
	KEY="$CONFIG_DIR"
else
	KEY="path-$(printf '%s' "$FREERDP_PREFIX" | shasum -a 256 | cut -c1-16)"
fi
BUILD_DIR="$CRDP_BUILD_DIR/rdpsnd-check/$KEY"
log "checking the rdpsnd channel of the FreeRDP prefix $FREERDP_PREFIX (build dir $BUILD_DIR)"

# A binary left by an earlier build must never be judged: delete it first, and require a new one.
BIN="$BUILD_DIR/rdpsnd-check"
rm -f "$BIN"
[ ! -e "$BIN" ] || cannot_judge "could not remove the previous $BIN"
cmake -S "$CRDP_REPO_ROOT/Tools/rdpsnd-check" -B "$BUILD_DIR" \
	-DCMAKE_BUILD_TYPE=RelWithDebInfo -DFREERDP_PREFIX="$FREERDP_PREFIX" >&2 \
	|| cannot_judge "configuring Tools/rdpsnd-check against $FREERDP_PREFIX failed"
cmake --build "$BUILD_DIR" -j"$(sysctl -n hw.ncpu 2>/dev/null || echo 2)" >&2 \
	|| cannot_judge "building Tools/rdpsnd-check failed"
[ -x "$BIN" ] || cannot_judge "the build did not produce $BIN"

RUN_OUT="$BUILD_DIR/last-run.out"
set +e
"$BIN" "$FREERDP_PREFIX" "${VECTOR[@]}" >"$RUN_OUT"
rc=$?
set -e
cat "$RUN_OUT"
# The test switch marks the verdict line; without the switch, a marked line means the binary
# applied it on its own, and such a run cannot be a result.
if [ "${RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE:-}" != "1" ] && grep -q 'TEST SWITCH' "$RUN_OUT"; then
	cannot_judge "the binary reports the test switch although RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE is not set"
fi
case "$rc" in
0)
	LAST_LINE="$(tail -n1 "$RUN_OUT")"
	SELF_OK_LINES="$(grep -c "$SELF_OK_PATTERN" "$RUN_OUT" || true)"
	[ "$SELF_OK_LINES" = "$EXPECTED_SELF_CHECKS" ] || cannot_judge "the tool printed $SELF_OK_LINES self-check ok line(s), expected exactly $EXPECTED_SELF_CHECKS"
	PASS_HEAD="rdpsnd-check: PASS ${EXPECTED_CASES}/${EXPECTED_CASES} cases ("
	PASS_TAIL="skipped: no audio device; nothing played, no engine started on a device), self-checks ${EXPECTED_SELF_CHECKS}/${EXPECTED_SELF_CHECKS} ok"
	MARK=" -- TEST SWITCH RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE=1 WAS SET: device forced absent, NOT A REAL RESULT"
	if [ "${RDPSND_CHECK_TEST_NO_OUTPUT_DEVICE:-}" = "1" ]; then
		WANT="${PASS_HEAD}1 ${PASS_TAIL}${MARK}"
		[ "$LAST_LINE" = "$WANT" ] || {
			echo "rdpsnd-check: ERROR verdict line mismatch -- expected '$WANT', got '$LAST_LINE'"
			exit 2
		}
		log "test switch set: this PASS is NOT A REAL RESULT (exit 3)"
		echo "rdpsnd-check: NOT A REAL RESULT -- exit 3, the test switch was set" >&2
		exit 3
	fi
	SKIPS=""
	case "$LAST_LINE" in
	"${PASS_HEAD}"[0-9]" ${PASS_TAIL}") SKIPS="${LAST_LINE#"$PASS_HEAD"}"; SKIPS="${SKIPS%% *}" ;;
	esac
	# Second, independent guard: the whole line, rebuilt from the constants, must be equal.
	if [ -z "$SKIPS" ] || [ "$LAST_LINE" != "${PASS_HEAD}${SKIPS} ${PASS_TAIL}" ]; then
		echo "rdpsnd-check: ERROR verdict line mismatch -- expected '${PASS_HEAD}<n> ${PASS_TAIL}', got '$LAST_LINE'"
		exit 2
	fi
	if grep -qx 'rdpsnd-check: default output device present (CoreAudio)' "$RUN_OUT"; then
		TOOL_DEVICE=present
		MAX_SKIPS=0
	elif grep -qx 'rdpsnd-check: default output device absent (CoreAudio)' "$RUN_OUT"; then
		TOOL_DEVICE=absent
		MAX_SKIPS=$MAX_SKIPS_WITHOUT_DEVICE
	else
		echo "rdpsnd-check: ERROR no CoreAudio device line in the tool's output"
		exit 2
	fi
	# The device state, asked of the system on its own, must agree with the tool's CoreAudio line.
	ask_system_default_output "$BUILD_DIR/system-profiler-audio.out"
	[ "$SYS_DEVICE" = "$TOOL_DEVICE" ] || cannot_judge "the tool reports a default output device as $TOOL_DEVICE (CoreAudio) but system_profiler reports it as $SYS_DEVICE"
	if [ "$SKIPS" -gt "$MAX_SKIPS" ]; then
		echo "rdpsnd-check: ERROR $SKIPS case(s) skipped, at most $MAX_SKIPS allowed for this device state"
		exit 2
	fi
	exit 0
	;;
1 | 2) exit "$rc" ;;
*) cannot_judge "rdpsnd-check exited $rc (a crash is not a verdict)" ;;
esac
