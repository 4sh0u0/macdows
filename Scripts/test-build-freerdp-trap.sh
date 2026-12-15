#!/usr/bin/env bash
# test-build-freerdp-trap.sh: offline pins and behaviour cases for the EXIT trap of
# Scripts/build-freerdp.sh (cleanup_patches) and its success sentinel BUILD_FREERDP_COMPLETED.
#
# Why this exists: under the macOS system /bin/bash (3.2) with `set -e` and `set -u` both on, a
# death on an unbound variable can leave $? at 0 inside an EXIT trap, so a script whose trap ends in
# `exit "$status"` exits 0 after dying half-way. The trap therefore turns a status of 0 into 1 while
# the sentinel (set as the last line of the script) is not yet 1. Scripts/package-app.sh and
# Scripts/sign-and-verify.sh carry the same guard; this suite is what keeps it in build-freerdp.sh.
#
# What runs (no build, no network, no real git, no submodule; the real build-freerdp.sh is never
# executed, and neither is --print-config-hash):
#   - source pins on build-freerdp.sh, read as text (most of them with comment lines removed). They
#     hold under every interpreter: the sentinel's three lines, the trap's closed shape, no exit or exec after the
#     trap is installed, the first code lines after the trap (the start of the loop that runs
#     `git apply --check` on each patch), `done` as the code line before the last line, and the
#     sentinel set on the very last line;
#   - an extraction of two pieces of the real file (one piece from the line that starts the sentinel
#     at 0 through the trap line, full-line comments dropped, and the last line) into a generated
#     script, with a fake PATCHES list, the real Scripts/lib.sh (for log and die) and a fake git
#     that records its arguments and exits with a status the case sets. The start of the sentinel
#     must stand at column 0 with only blank and comment lines between it and the function, and a
#     blank or comment line just before it (so no backslash carries another command onto it); the
#     line that starts the sentinel in the generated script is the real file's line. Extraction is
#     closed: a piece that is missing, is there twice or has another shape is a red case and the
#     behaviour cases are not run;
#   - the generated script is run under the system /bin/bash and under the bash that comes first on
#     PATH, each time with a different way to end: success, `false`, a failing function, a failing
#     pipeline, die, `exit 3`, an early `exit 0`, an unbound variable (a scalar and an array
#     element), a failing revert, and TERM, HUP and INT delivered to the process group. Each case
#     records the final exit status; most also check the reverts the fake git saw.
#
# Each case label carries a tag for where it means something (measured on 3.2.57 and 5.3.20,
# 2026-12-15):
#   - [all]: the same expectation under every interpreter. The early `exit 0` cases (with and
#     without the sentinel in the caller's environment) turn red when the guard is taken out,
#     under every interpreter (the control without the guard shows that for the case without the
#     sentinel in the environment), and
#     the success case turns red when the guard fires on a run that reached its end. The others in this group
#     (a failing command, die, `exit 3`, a failing revert, a signal, no patches) hold what the trap
#     did before the guard: the status is kept and the reverts are done. A TERM or HUP (and an INT
#     under bash 5) reaches the trap with status 0, so the guard prints its message there, but the
#     shell still exits with the signal's status; the signal cases check that status and the
#     reverts, not the message. When both reverts fail the status stays 0: a failed revert is
#     logged as a WARNING and does not change the status. That is the trap's behaviour from before
#     the guard, kept on purpose and pinned by its case here. One more [all] case runs the early
#     `exit 0` with BUILD_FREERDP_COMPLETED=1 in the caller's environment and expects 1;
#   - [3.2]: only under bash 3.2. An unbound variable is fatal with status 1 under bash 5 whether or
#     not the trap has the guard, so under bash 5 these cases still run and pass but do not show
#     the guard is there. Their message check, and the control case that runs the trap as it was
#     before the guard, cannot stand there and are printed as SKIP with the reason. A SKIP counts
#     toward the case tally and is counted in the last line.
# A reference copy of the trap without the guard is kept in this file (PREFIX_TRAP) as the control:
# it must exit 0 where the defect exists, which shows the generated script reproduces it.
# Not covered: SIGKILL; a signal sent to the script alone and not to its group; the real build.
# The source pins are text and do not see: a name built from pieces (eval); a spelling of exit the
# pattern does not match (not measured on the real script; the early `exit 0` cases show what the
# guard does with the plain spelling); a dead branch (such as `if false; then ... fi`) around the
# whole piece from the sentinel's start through the patch-check loop; the loop that applies the
# patches moved to before the sentinel's start; a here-document whose body takes in the sentinel's
# start, the function and the trap line, or the end of the file; a quoted string that takes in the
# sentinel's start; a spelling of trap the pattern does not match (a tab after the word); or
# `set +u` after the trap.
#
# Usage: Scripts/test-build-freerdp-trap.sh
#   BUILD_FREERDP_UNDER_TEST=<path>  read that copy of build-freerdp.sh instead (a mutant).
# Exit: 0 when every case passes, 1 otherwise, 2 when a tool is missing. Last line:
#   "test-build-freerdp-trap: PASS|FAIL ...".
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET="${BUILD_FREERDP_UNDER_TEST:-$SCRIPT_DIR/build-freerdp.sh}"
LIB="$SCRIPT_DIR/lib.sh"

for f in "$TARGET" "$LIB"; do
	[ -f "$f" ] || {
		echo "test-build-freerdp-trap: ERROR no such file: $f"
		exit 2
	}
done
for c in bash /bin/bash /usr/bin/perl awk sed grep tr tail sleep mktemp; do
	command -v "$c" >/dev/null 2>&1 || {
		echo "test-build-freerdp-trap: ERROR required command not found: $c"
		exit 2
	}
done

TMP="$(mktemp -d "${TMPDIR:-/tmp}/build-freerdp-trap-test.XXXXXX")"
TMP="$(cd "$TMP" && pwd -P)"
TEST_COMPLETED=0
cleanup_on_exit() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
		status=1
		echo "test-build-freerdp-trap: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
	fi
	rm -rf "${TMP:?}"
	exit "$status"
}
trap cleanup_on_exit EXIT

pass=0
fail=0
skip=0
ok() {
	pass=$((pass + 1))
	echo "  ok   $1"
}
bad() {
	fail=$((fail + 1))
	echo "  FAIL $1"
}
skipped() {
	skip=$((skip + 1))
	echo "  SKIP $1"
}
check() {
	local label="$1"
	shift
	if "$@"; then ok "$label"; else bad "$label"; fi
}

# --- source pins ------------------------------------------------------------------------------
echo "== source pins on $(basename "$TARGET") (every interpreter)"
CODE="$(sed -e 's/^[[:space:]]*#.*$//' "$TARGET")"
count() { printf '%s\n' "$CODE" | grep -cE -- "$1" || true; }
raw_count() { grep -cE -- "$1" "$TARGET" || true; }
lineno() { grep -nE -- "$1" "$TARGET" | head -1 | cut -d: -f1 || true; }

INIT_RE='^BUILD_FREERDP_COMPLETED=0$'
FUNC_RE='^cleanup_patches\(\) \{$'
TRAP_RE='^trap cleanup_patches EXIT$'
FINAL_LINE="$(tail -n1 "$TARGET")"
SEG="$(awk '/^cleanup_patches\(\) \{$/{g=1} g{print} g && /^trap cleanup_patches EXIT$/{exit}' "$TARGET" | sed -e '/^[[:space:]]*#/d')"
# The piece the generated script runs: from the line that starts the sentinel through the trap line.
SEG_ALL="$(awk '/^BUILD_FREERDP_COMPLETED=0$/{g=1} g{print} g && /^trap cleanup_patches EXIT$/{exit}' "$TARGET" | sed -e '/^[[:space:]]*#/d')"
SEG_FIRST="$(printf '%s\n' "$SEG" | sed -n '1p')"
SEG_LAST="$(printf '%s\n' "$SEG" | tail -n1)"
SEG_PREV="$(printf '%s\n' "$SEG" | tail -n2 | sed -n '1p')"
SEG_HEAD="$(printf '%s\n' "$SEG" | sed -n '1,6p')"
# shellcheck disable=SC2016 # the $ signs below are literal text of the script under test
WANT_HEAD=$'cleanup_patches() {\n\tlocal status=$?\n\tif [ "$status" -eq 0 ] && [ "$BUILD_FREERDP_COMPLETED" -ne 1 ]; then\n\t\tstatus=1\n\t\tlog "ERROR: cleanup_patches read status 0 before the script completed (an unbound variable under bash 3.2, or a signal); the status becomes 1, except after a signal, where the shell still exits with the signal\'s status"\n\tfi'
# shellcheck disable=SC2016 # the $ signs below are literal text of the script under test
WANT_AFTER_TRAP=$'for patch in "${PATCHES[@]:-}"; do\n\t[ -n "$patch" ] || continue\n\tlog "  checking $patch"\n\tgit -C "$FREERDP_SRC" apply --check "$patch" \\'
ext=1
note_ext() { [ "$1" -eq 1 ] || ext=0; }

check "the script runs under set -euo pipefail, once (the fixture reproduces that mode)" [ "$(count '^set -euo pipefail$')" -eq 1 ]
check "the sentinel starts at 0 on one line of its own" [ "$(raw_count "$INIT_RE")" -eq 1 ]
note_ext "$([ "$(raw_count "$INIT_RE")" -eq 1 ] && echo 1 || echo 0)"
check "the function cleanup_patches is defined once" [ "$(raw_count "$FUNC_RE")" -eq 1 ]
note_ext "$([ "$(raw_count "$FUNC_RE")" -eq 1 ] && echo 1 || echo 0)"
check "the EXIT trap is installed once, with cleanup_patches, and is the only trap in the code" \
	[ "$(raw_count "$TRAP_RE")/$(count '(^|[^A-Za-z_])trap ')" = "1/1" ]
note_ext "$([ "$(raw_count "$TRAP_RE")" -eq 1 ] && echo 1 || echo 0)"
seg_shape=0
if [ "$SEG_FIRST" = 'cleanup_patches() {' ] && [ "$SEG_LAST" = 'trap cleanup_patches EXIT' ] && [ "$SEG_PREV" = '}' ] &&
	[ "$(printf '%s\n' "$SEG" | grep -cx '}')" -eq 1 ]; then seg_shape=1; fi
check "the function ends with its closing brace on the line before the trap line, with no other closing brace between" [ "$seg_shape" -eq 1 ]
note_ext "$seg_shape"
init_before=0
init_at="$(lineno "$INIT_RE")"
func_at="$(lineno "$FUNC_RE")"
if [ -n "$init_at" ] && [ -n "$func_at" ] && [ "$init_at" -lt "$func_at" ] &&
	[ "$(awk -v a="$init_at" -v b="$func_at" 'NR == a - 1 || (NR > a && NR < b)' "$TARGET" | grep -cvE '^[[:space:]]*(#.*)?$' || true)" -eq 0 ]; then init_before=1; fi
check "the sentinel starts at 0 at column 0 before the function is defined, with only blank and comment lines between them and a blank or comment line just before the start" [ "$init_before" -eq 1 ]
note_ext "$init_before"
check "the function opens with local status=\$? and the four-line guard that turns a status of 0 into 1 before the sentinel is set" \
	[ "$SEG_HEAD" = "$WANT_HEAD" ]
check "the function ends with exit \"\$status\" on the line before its closing brace" \
	[ "$(printf '%s\n' "$SEG" | tail -n3 | sed -n '1p')" = $'\texit "$status"' ]
check "the sentinel is named on exactly three code lines (start, guard, final set)" [ "$(count 'BUILD_FREERDP_COMPLETED')" -eq 3 ]
check "the sentinel is set on the last line of the file" [ "$FINAL_LINE" = 'BUILD_FREERDP_COMPLETED=1' ]
note_ext "$([ "$FINAL_LINE" = 'BUILD_FREERDP_COMPLETED=1' ] && echo 1 || echo 0)"
check "the code line before the last line is done (the end of the loop that prunes older builds), with no backslash that would carry it onto the last line" \
	[ "$(printf '%s\n' "$CODE" | grep -v '^[[:space:]]*$' | tail -n2 | sed -n '1p')" = 'done' ]
after_trap="$(printf '%s\n' "$CODE" | awk 'f{print} /^trap cleanup_patches EXIT$/{f=1}')"
check "the first code lines after the trap line open the loop that runs git apply --check on each patch" \
	[ "$(printf '%s\n' "$after_trap" | grep -v '^[[:space:]]*$' | sed -n '1,4p')" = "$WANT_AFTER_TRAP" ]
check "no exit or exec in the code after the trap is installed (the exits are die, a failing command, an unbound variable, a signal, and the end of the file)" \
	[ "$(printf '%s\n' "$after_trap" | grep -cE '(^|[^A-Za-z_./-])(exit|exec)([^A-Za-z_]|$)' || true)" -eq 0 ]

# --- generated script ---------------------------------------------------------------------------
# The trap as it was before the guard (Scripts/build-freerdp.sh at main f2a06bf), for the control cases.
PREFIX_TRAP="$(
	cat <<'EOF'
cleanup_patches() {
	local status=$?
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
EOF
)"

# shellcheck disable=SC2016 # the generated lines hold literal $ signs
body_for() {
	case "$1" in
	ok | revertfails) echo ':' ;;
	false) echo 'false' ;;
	funcfalse) echo 'f() { false; echo after; }; f' ;;
	pipefail) echo 'false | true' ;;
	die) echo 'die "boom"' ;;
	exit3) echo 'exit 3' ;;
	exit0) echo 'exit 0' ;;
	unbound) echo 'echo "$FIX_UNSET_VARIABLE"' ;;
	unboundarray) echo 'E=(); echo "${E[0]}"' ;;
	signal) echo 'echo ready >>"$FIX_DIR/marks"; sleep 5' ;;
	esac
}

# shellcheck disable=SC2016 # the generated lines hold literal $ signs
# make_fixture <dir> <mode> <patches> <real|prefix>: writes <dir>/build-freerdp.sh. The real pieces
# come out of the file under test: the piece from the sentinel's start through the trap line, and
# the last line; the rest follows the order of the real script (strict mode, lib.sh, the patch
# list). The prefix variant has no sentinel start: the trap as it was before the guard never reads it.
make_fixture() {
	local dir="$1" mode="$2" np="$3" which="$4" i
	mkdir -p "$dir/bin" "$dir/src"
	cat >"$dir/bin/git" <<'EOF'
#!/bin/sh
echo "git $*" >>"$FIX_DIR/git.log"
exit "${FIX_GIT_RC:-0}"
EOF
	chmod +x "$dir/bin/git"
	{
		echo 'set -euo pipefail'
		echo 'source "$FIX_LIB"'
		echo 'FREERDP_SRC="$FIX_DIR/src"'
		echo 'PATCHES=()'
		i=1
		while [ "$i" -le "$np" ]; do
			echo "PATCHES+=(\"\$FIX_DIR/p$i.patch\")"
			i=$((i + 1))
		done
		if [ "$which" = real ]; then printf '%s\n' "$SEG_ALL"; else printf '%s\n' "$PREFIX_TRAP"; fi
		body_for "$mode"
		echo 'echo reached_end >>"$FIX_DIR/marks"'
		printf '%s\n' "$FINAL_LINE"
	} >"$dir/build-freerdp.sh"
	: >"$dir/marks"
	: >"$dir/git.log"
}

NCASE=0
# run_case <bash> <mode> <patches> <real|prefix> [git status] [sentinel value in the caller's
# environment, passed on for every mode but signal]: sets RC, ERR, GITLOG, MARKS, DIR.
run_case() {
	local sh="$1" mode="$2" np="$3" which="$4" grc="${5:-0}" sent="${6:-}" n=0 pid
	NCASE=$((NCASE + 1))
	DIR="$TMP/c$NCASE"
	make_fixture "$DIR" "$mode" "$np" "$which"
	RC=0
	case "$mode" in
	signal)
		# shellcheck disable=SC2016 # the $ signs are perl's
		env PATH="$DIR/bin:$PATH" LC_ALL=C FIX_LIB="$LIB" FIX_DIR="$DIR" FIX_GIT_RC="$grc" \
			/usr/bin/perl -e 'setpgrp(0,0); $SIG{INT}="DEFAULT"; $SIG{QUIT}="DEFAULT"; exec @ARGV' \
			"$sh" "$DIR/build-freerdp.sh" >"$DIR/out" 2>"$DIR/err" &
		pid=$!
		while ! grep -q ready "$DIR/marks" && [ "$n" -lt 100 ]; do
			sleep 0.1
			n=$((n + 1))
		done
		kill "-$SIGNAME" -- "-$pid" 2>/dev/null || true
		wait "$pid" 2>/dev/null || RC=$?
		;;
	*)
		env PATH="$DIR/bin:$PATH" LC_ALL=C FIX_LIB="$LIB" FIX_DIR="$DIR" FIX_GIT_RC="$grc" \
			${sent:+"BUILD_FREERDP_COMPLETED=$sent"} \
			"$sh" "$DIR/build-freerdp.sh" >"$DIR/out" 2>"$DIR/err" || RC=$?
		;;
	esac
	ERR="$(cat "$DIR/err")"
	GITLOG="$(cat "$DIR/git.log")"
	MARKS="$(tr '\n' ' ' <"$DIR/marks")"
}

has() { [[ "$ERR" == *"$1"* ]]; }
reverts_ok() { # reverts_ok <n>: n reverts, last patch first
	local want="" i="$1"
	while [ "$i" -ge 1 ]; do
		want="${want}git -C $DIR/src apply -R $DIR/p$i.patch"$'\n'
		i=$((i - 1))
	done
	[ "$GITLOG"$'\n' = "$want" ] || { [ "$1" -eq 0 ] && [ -z "$GITLOG" ]; }
}
GUARD_MSG='cleanup_patches read status 0 before the script completed'
# Verdicts on the last run_case; each is one case's whole condition.
rc_is() { [ "$RC" -eq "$1" ]; }
# died_with <status>: that status, the reverts done, the end of the script not reached.
died_with() { [ "$RC" -eq "$1" ] && reverts_ok 2 && [ -z "$MARKS" ]; }
ended_clean() { [ "$MARKS" = "reached_end " ] && ! has "$GUARD_MSG"; }
no_patches_ok() { [ "$RC" -eq 0 ] && reverts_ok 0; }
revert_failures_named() { [ "$RC" -eq 0 ] && [ "$(printf '%s\n' "$ERR" | grep -c 'WARNING: failed to revert')" -eq 2 ]; }
died_by_die() { [ "$RC" -eq 1 ] && has 'ERROR: boom' && reverts_ok 2; }
exit3_kept() { [ "$RC" -eq 3 ] && reverts_ok 2 && ! has "$GUARD_MSG"; }
exit0_refused() { [ "$RC" -eq 1 ] && reverts_ok 2 && has "$GUARD_MSG"; }
signalled() { [ "$RC" -eq "$1" ] && reverts_ok 2 && [ "$MARKS" = "ready " ]; }

if [ "$ext" -ne 1 ]; then
	bad "extraction: a piece of the script under test is missing, is there twice or has another shape (see the pins above); the behaviour cases were not run"
else
	for sh in /bin/bash bash; do
		if [ "$sh" = bash ]; then
			SHPATH="$(command -v bash)"
			KIND="PATH bash"
		else
			SHPATH="$sh"
			KIND="/bin/bash"
		fi
		# shellcheck disable=SC2016 # $BASH_VERSION is expanded by the interpreter under test
		VER="$("$SHPATH" -c 'printf %s "$BASH_VERSION"')"
		case "$VER" in
		3.2.*) IS32=1 ;;
		*) IS32=0 ;;
		esac
		if [ "$KIND" = "/bin/bash" ]; then SYS_VER="$VER"; else PATH_VER="$VER"; fi
		T="$KIND $VER"
		echo "== behaviour under $T (the cases marked [3.2] can tell the guard from its absence only on 3.2; this interpreter is $([ "$IS32" -eq 1 ] && echo 3.2 || echo 'not 3.2'))"

		run_case "$SHPATH" ok 2 real
		check "$T, success [all]: exit status 0 (got $RC)" rc_is 0
		check "$T, success [all]: the two patches are reverted, last first" reverts_ok 2
		check "$T, success [all]: the end of the script is reached and the guard message is not printed" ended_clean

		run_case "$SHPATH" ok 0 real
		check "$T, success with no patches [all]: exit status 0 (got $RC) and no git call" no_patches_ok

		run_case "$SHPATH" revertfails 2 real 1
		check "$T, both reverts fail [all]: exit status stays 0 (got $RC) and both failures are named" revert_failures_named

		for m in false funcfalse pipefail; do
			run_case "$SHPATH" "$m" 2 real
			check "$T, $m [all]: exit status 1 (got $RC), reverts done, end not reached" died_with 1
		done

		run_case "$SHPATH" die 2 real
		check "$T, die [all]: exit status 1 (got $RC), the die text is printed, reverts done" died_by_die

		run_case "$SHPATH" exit3 2 real
		check "$T, exit 3 [all]: exit status 3 (got $RC), reverts done, guard message not printed" exit3_kept

		run_case "$SHPATH" exit0 2 real
		check "$T, exit 0 before the end [all]: exit status 1 (got $RC), reverts done, guard message printed" exit0_refused
		run_case "$SHPATH" exit0 2 real 0 1
		check "$T, exit 0 before the end with BUILD_FREERDP_COMPLETED=1 in the caller's environment [all]: exit status 1 (got $RC), reverts done, guard message printed" exit0_refused
		run_case "$SHPATH" exit0 2 prefix
		check "$T, control, exit 0 before the end with the trap as it was before the guard [all]: exit status 0 (got $RC)" rc_is 0

		for m in unbound unboundarray; do
			run_case "$SHPATH" "$m" 2 real
			if [ "$IS32" -eq 1 ]; then
				check "$T, $m [3.2]: exit status 1 (got $RC), reverts done, end not reached" died_with 1
				check "$T, $m [3.2]: the guard message is printed (the trap read 0)" has "$GUARD_MSG"
			else
				check "$T, $m [not discriminating here, runs for the record]: exit status 1 (got $RC), reverts done, end not reached" died_with 1
				skipped "$T, $m [3.2]: guard message: the trap reads 1 here, so the message is not printed and nothing can be asserted"
			fi
		done
		run_case "$SHPATH" unbound 2 prefix
		if [ "$IS32" -eq 1 ]; then
			check "$T, control, unbound variable with the trap as it was before the guard [3.2]: exit status 0 (got $RC), the defect" rc_is 0
		else
			skipped "$T, control, unbound variable with the trap as it was before the guard [3.2]: this bash exits 1 without the guard, so the defect cannot be reproduced"
		fi

		for pair in TERM:143 HUP:129 INT:130; do
			SIGNAME="${pair%%:*}"
			want="${pair##*:}"
			run_case "$SHPATH" signal 2 real
			check "$T, $SIGNAME to the process group [all]: exit status $want (got $RC), reverts done, end not reached" signalled "$want"
		done
	done
fi

EXPECTED_CASES=55
echo
TEST_COMPLETED=1
total=$((pass + fail + skip))
if [ "$total" -ne "$EXPECTED_CASES" ]; then
	bad "case tally: $total cases reported (ok, FAIL and SKIP lines), expected $EXPECTED_CASES -- a case produced no verdict or a case was added"
fi
if [ "$fail" -eq 0 ]; then
	echo "test-build-freerdp-trap: PASS $total cases ($skip skipped), 0 failed (/bin/bash ${SYS_VER:-unknown}; PATH bash ${PATH_VER:-unknown})"
else
	echo "test-build-freerdp-trap: FAIL $pass passed, $skip skipped, $fail failed (/bin/bash ${SYS_VER:-unknown}; PATH bash ${PATH_VER:-unknown})"
fi
[ "$fail" -eq 0 ]
