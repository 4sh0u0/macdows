#!/usr/bin/env bash
# test-check-action-pins.sh: offline pins for Scripts/check-action-pins.sh, the check that every
# `uses:` line of the workflow files names its action by a 40-digit lower-case commit hash with a
# version note in a trailing comment (or is a `./` path of this repository).
#
# Every fixture is written under a mktemp directory and removed at the end; nothing is fetched,
# nothing in the repository is changed. A case that goes through check(), default_case() or the
# repository-workflows case runs the check three ways -- `/bin/bash FILE` (the macOS 3.2 when run
# on a Mac), `bash FILE` (the first bash on PATH) and `./FILE` (the shebang) -- and passes only
# when the three outputs and exit statuses are identical and match what the case expects. The one
# case that reads the repository's own workflows runs the check as it is laid out in this tree; it
# does not hard-code today's count of `uses:` lines.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$SCRIPT_DIR/check-action-pins.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/check-action-pins-test.XXXXXX")"
TEST_COMPLETED=0
cleanup_on_exit() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
		status=1
		echo "test-check-action-pins: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
	fi
	rm -rf "$TMP"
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

if [ ! -x "$SUT" ]; then
	echo "test-check-action-pins: ERROR $SUT is not an executable file"
	exit 1
fi

H40="11d5960a326750d5838078e36cf38b85af677262"
H39="${H40%?}"
H41="${H40}0"
HUP="$(printf '%s' "$H40" | tr 'a-f' 'A-F')"
HUP39="${HUP%?}"
HUP41="${HUP}0"
HMIX="${H40:0:20}${HUP:20}"
NBSP="$(printf '\302\240')"

OUT=""
RC=0
# run_sut <args...>: run the check three ways, put the first run's combined output in OUT and its
# status in RC; set DISAGREE=1 when the three runs differ in output or status.
DISAGREE=0
run_sut() {
	local o1 r1 o2 r2 o3 r3
	o1="$(/bin/bash "$SUT" "$@" 2>&1)" && r1=0 || r1=$?
	o2="$(bash "$SUT" "$@" 2>&1)" && r2=0 || r2=$?
	o3="$("$SUT" "$@" 2>&1)" && r3=0 || r3=$?
	OUT="$o1"
	RC="$r1"
	DISAGREE=0
	if [ "$o1" != "$o2" ] || [ "$o1" != "$o3" ] || [ "$r1" != "$r2" ] || [ "$r1" != "$r3" ]; then
		DISAGREE=1
	fi
}

# viol_lines: the line numbers of the `FILE:LINE: reason` lines in OUT, comma-joined ("-" for none).
viol_lines() {
	local nums
	nums="$(printf '%s\n' "$OUT" | sed -n 's/^[^:]*:\([0-9][0-9]*\): .*/\1/p' | paste -sd, - || true)"
	if [ -z "$nums" ]; then
		nums="-"
	fi
	printf '%s' "$nums"
}

# check <name> <want status> <want violation lines, comma-joined, or -> <substring that must be in
# OUT, or -> <args...>: one case.
check() {
	local name="$1" want_rc="$2" want_lines="$3" want_sub="$4" got_lines why=""
	shift 4
	run_sut "$@"
	got_lines="$(viol_lines)"
	if [ "$DISAGREE" -ne 0 ]; then
		why="the three ways of running the check disagree"
	elif [ "$RC" -ne "$want_rc" ]; then
		why="exit status $RC (want $want_rc)"
	elif [ "$got_lines" != "$want_lines" ]; then
		why="violation lines $got_lines (want $want_lines)"
	elif [ "$want_sub" != "-" ] && [[ "$OUT" != *"$want_sub"* ]]; then
		why="output lacks: $want_sub"
	fi
	if [ -z "$why" ]; then
		ok "$name"
	else
		bad "$name :: $why"
		printf '%s\n' "$OUT" | head -n 12 | sed 's/^/         | /'
	fi
}

# fixture <path> <line...>: write the lines, each ending in a newline.
fixture() {
	local path="$1"
	shift
	mkdir -p "$(dirname "$path")"
	printf '%s\n' "$@" >"$path"
}

GOOD="      - uses: actions/checkout@$H40 # v4"
# bad_line_case <name> <line> <reason substring>: a fixture whose line 6 is compliant and whose
# line 8 is <line>; the check must exit 1 and name line 8 and no other.
BAD_N=0
bad_line_case() {
	BAD_N=$((BAD_N + 1))
	local f="$TMP/bad-$BAD_N.yml"
	fixture "$f" "name: t" "on: push" "jobs:" "  j:" "    steps:" "$GOOD" "      - name: x" "$2" "      - run: true"
	check "$1" 1 8 "$3" "$f"
}

echo "== compliant files"
fixture "$TMP/good.yml" "name: t" "on: push" "jobs:" "  j:" "    steps:" "$GOOD" "      - name: y" "        uses: anthropics/claude-code-action@$H40 # v1.0.271"
check "all compliant: exit 0, two uses: lines, no violation" 0 - "read 1 files, 2 uses: lines, 0 violations" "$TMP/good.yml"

fixture "$TMP/good-path.yml" "      - uses: actions/cache/restore@$H40 # v4.3.0" "      - uses: owner/repo/sub/dir@$H40 # v1"
check "a path after the repo name is accepted" 0 - "2 uses: lines, 0 violations" "$TMP/good-path.yml"

fixture "$TMP/good-local.yml" "      - uses: ./.github/actions/local" "      - uses: ./x # a note is allowed" "      - uses: ./y#z-is-not-a-comment-so-this-line-is-bad"
check "a ./ path passes without a hash or a note (and ./y#z is refused)" 1 3 "local path contains #" "$TMP/good-local.yml"

fixture "$TMP/good-local-only.yml" "      - uses: ./.github/actions/local" "        uses: ./other # note"
check "./ shapes alone pass" 0 - "2 uses: lines, 0 violations" "$TMP/good-local-only.yml"

fixture "$TMP/pos.yml" "      - uses: actions/checkout@$H40 # v4" "        uses: actions/checkout@$H40 # v4" "uses: actions/checkout@$H40 # v4" "      -   uses: actions/checkout@$H40 # v4" "$(printf '\t- uses:\tactions/checkout@%s # v4' "$H40")"
check "- uses:, indented uses:, column-0 uses:, extra blanks and tabs are all read" 0 - "5 uses: lines, 0 violations" "$TMP/pos.yml"

printf 'jobs:\r\n  j:\r\n    steps:\r\n      - uses: actions/checkout@%s # v4\r\n' "$H40" >"$TMP/crlf.yml"
check "a CRLF file is read" 0 - "1 uses: lines, 0 violations" "$TMP/crlf.yml"

printf '      - uses: actions/checkout@%s # v4' "$H40" >"$TMP/nonl.yml"
check "a last line without a newline is read" 0 - "1 uses: lines, 0 violations" "$TMP/nonl.yml"

echo "== refused shapes: each is reported on its own line number"
bad_line_case "39-digit hash" "        uses: actions/checkout@$H39 # v4" "39 hex digits"
bad_line_case "41-digit hash" "        uses: actions/checkout@$H41 # v4" "41 hex digits"
bad_line_case "upper-case hex" "        uses: actions/checkout@$HUP # v4" "upper-case"
bad_line_case "tag @v4" "        uses: actions/checkout@v4" "tag or branch"
bad_line_case "branch @main" "        uses: actions/checkout@main # main" "tag or branch"
bad_line_case "double-quoted value" "        uses: \"actions/checkout@$H40\" # v4" "quoted"
bad_line_case "single-quoted value" "        uses: 'actions/checkout@$H40' # v4" "quoted"
bad_line_case "docker://" "        uses: docker://alpine:3.19" "docker://"
bad_line_case "no trailing comment" "        uses: actions/checkout@$H40" "no trailing comment"
bad_line_case "no trailing comment, blanks only after the hash" "        uses: actions/checkout@$H40   " "no trailing comment"
bad_line_case "empty trailing comment (# then nothing)" "        uses: actions/checkout@$H40 #" "empty trailing comment"
bad_line_case "empty trailing comment (# then blanks)" "        uses: actions/checkout@$H40 #   " "empty trailing comment"
bad_line_case "comment without a blank after the #" "        uses: actions/checkout@$H40 #v4" "blank after the #"
bad_line_case "text after the hash that is not a comment" "        uses: actions/checkout@$H40 v4" "unexpected text"
bad_line_case "no @ at all" "        uses: actions/checkout # v4" "no @"
bad_line_case "no owner" "        uses: checkout@$H40 # v4" "not an <owner>/<repo>"
bad_line_case "no blank after uses:" "        uses:actions/checkout@$H40 # v4" "no blank after uses:"
bad_line_case "empty value" "        uses:" "empty uses: value"
bad_line_case "./ alone" "        uses: ./" "local path is empty"
bad_line_case "./../elsewhere has a .. component" "        uses: ./../elsewhere" "has a .. component"
bad_line_case "./a/../../x has a .. component and leaves the repository" "        uses: ./a/../../x" "has a .. component"
bad_line_case "./a/../b has a .. component and stays inside the repository" "        uses: ./a/../b" "has a .. component"
bad_line_case "../ is not a ./ shape" "        uses: ../elsewhere # x" "no @"
bad_line_case "hash inside a - uses: line" "      - uses: actions/checkout@v4" "tag or branch"
bad_line_case "# right after the hash, no blank" "        uses: actions/checkout@$H40# v4" "a # right after the commit hash"
# A no-break space (U+00A0, bytes 302 240) is not a blank of the closed shape: the check sets
# LC_ALL=C so that [[:space:]] does not take it for one, in bash 3.2 and in bash 5.3 alike.
bad_line_case "U+00A0 between uses: and the value" "        uses:${NBSP}actions/checkout@$H40 # v4" "no blank after uses:"
bad_line_case "U+00A0 between the hash and the #" "        uses: actions/checkout@$H40${NBSP}# v4" "tag or branch"
# The length and letter-case classes of the hash, from the side the cases above leave open.
bad_line_case "39-digit hash then # without a blank" "        uses: actions/checkout@${H39}# v4" "tag or branch"
bad_line_case "41-digit hash then # without a blank" "        uses: actions/checkout@${H41}# v4" "tag or branch"
bad_line_case "upper-case 40-digit hash then # without a blank" "        uses: actions/checkout@${HUP}# v4" "a # right after the commit hash"
bad_line_case "mixed-case 40-digit hash" "        uses: actions/checkout@$HMIX # v4" "upper-case"
bad_line_case "upper-case 39-digit hash" "        uses: actions/checkout@$HUP39 # v4" "39 hex digits"
bad_line_case "upper-case 41-digit hash" "        uses: actions/checkout@$HUP41 # v4" "41 hex digits"

echo "== comment lines and other lines are not uses: lines"
fixture "$TMP/comments.yml" "      # uses: actions/checkout@v4" "# uses: actions/checkout@main" "    #uses: x" "$GOOD" "      - run: echo uses: actions/checkout@v4" "      - name: uses:" "        with: { uses: x }"
check "comment lines and uses: in other places are skipped; one real line is read" 0 - "1 uses: lines, 0 violations" "$TMP/comments.yml"

echo "== mixed files and several files"
fixture "$TMP/mixed.yml" "name: t" "jobs:" "$GOOD" "      - uses: actions/cache@v4" "$GOOD" "      - uses: actions/cache@$H41 # v4" "$GOOD"
check "compliant and refused lines together: exit 1, only the refused lines are reported" 1 "4,6" "5 uses: lines, 2 violations" "$TMP/mixed.yml"
fixture "$TMP/two-a.yml" "$GOOD"
fixture "$TMP/two-b.yml" "name: nothing here" "        uses: actions/cache@v4"
check "several files: the file name and line number of each violation are right" 1 2 "two-b.yml:2: " "$TMP/two-a.yml" "$TMP/two-b.yml"
check "several files: the summary counts the files and the lines" 1 2 "read 2 files, 2 uses: lines, 1 violations" "$TMP/two-a.yml" "$TMP/two-b.yml"
check "only the given files are checked (the bad file is not named, so exit 0)" 0 - "read 1 files, 1 uses: lines, 0 violations" "$TMP/two-a.yml"

echo "== floor: reading nothing never passes"
: >"$TMP/empty.yml"
fixture "$TMP/nouses.yml" "name: t" "on: push" "# uses: actions/checkout@v4" "      - run: true"
check "an empty file fails: read no uses: lines" 1 - "read no uses: lines" "$TMP/empty.yml"
check "a file with no uses: lines fails: read no uses: lines" 1 - "read no uses: lines" "$TMP/nouses.yml"
check "two files with no uses: lines fail, and the summary says 0 lines" 1 - "read 2 files, 0 uses: lines" "$TMP/empty.yml" "$TMP/nouses.yml"
check "an empty file next to a file with uses: lines passes (the floor is over all the files)" 0 - "read 2 files, 1 uses: lines, 0 violations" "$TMP/empty.yml" "$TMP/two-a.yml"

echo "== usage and file errors: exit 2, nothing is read"
check "a missing file: exit 2" 2 - "cannot read" "$TMP/does-not-exist.yml"
check "a missing file next to a good one: exit 2, no verdict line" 2 - "cannot read" "$TMP/two-a.yml" "$TMP/does-not-exist.yml"
mkdir -p "$TMP/adir"
check "a directory given as a file: exit 2" 2 - "cannot read" "$TMP/adir"
check "an unknown option: exit 2" 2 - "unknown option" --bogus "$TMP/two-a.yml"
check "-h prints the usage and exits 0" 0 - "usage: check-action-pins.sh" -h
check "-- ends the options and the files after it are read" 0 - "read 1 files, 1 uses: lines, 0 violations" -- "$TMP/two-a.yml"
run_sut "$TMP/two-a.yml" "$TMP/does-not-exist.yml"
if [ "$DISAGREE" -ne 0 ]; then
	bad "a file error prints no summary line: the three ways of running the check disagree"
elif [[ "$OUT" != *"read "*"uses: lines"* ]]; then ok "a file error prints no summary line (nothing was read)"; else bad "a file error printed a summary line"; fi

echo "== default set: .github/workflows/ of the repository the script sits in"
# A staged repository: Scripts/check-action-pins.sh plus a .github/workflows with the files the
# default set must pick up (*.yml, *.yaml) and must not (other extensions, subdirectories).
STAGE="$TMP/stage"
mkdir -p "$STAGE/Scripts"
cp "$SUT" "$STAGE/Scripts/check-action-pins.sh"
chmod +x "$STAGE/Scripts/check-action-pins.sh"
fixture "$STAGE/.github/workflows/a.yml" "$GOOD"
fixture "$STAGE/.github/workflows/b.yaml" "$GOOD"
fixture "$STAGE/.github/workflows/c.txt" "        uses: actions/checkout@v4"
fixture "$STAGE/.github/workflows/sub/d.yml" "        uses: actions/checkout@v4"
default_case() {
	# default_case <name> <want status> <want substring>: run the staged copy with no arguments.
	local o1 r1 o2 r2 o3 r3 why=""
	o1="$(/bin/bash "$STAGE/Scripts/check-action-pins.sh" 2>&1)" && r1=0 || r1=$?
	o2="$(bash "$STAGE/Scripts/check-action-pins.sh" 2>&1)" && r2=0 || r2=$?
	o3="$("$STAGE/Scripts/check-action-pins.sh" 2>&1)" && r3=0 || r3=$?
	if [ "$o1" != "$o2" ] || [ "$o1" != "$o3" ] || [ "$r1" != "$r2" ] || [ "$r1" != "$r3" ]; then
		why="the three ways of running the check disagree"
	elif [ "$r1" -ne "$2" ]; then
		why="exit status $r1 (want $2)"
	elif [[ "$o1" != *"$3"* ]]; then
		why="output lacks: $3 -- got: $o1"
	fi
	if [ -z "$why" ]; then ok "$1"; else bad "$1 :: $why"; fi
}
default_case "default set reads *.yml and *.yaml only, not other extensions or subdirectories" 0 "read 2 files, 2 uses: lines, 0 violations"
rm "$STAGE/.github/workflows/a.yml" "$STAGE/.github/workflows/b.yaml"
default_case "default set with no workflow file: reads nothing, exit 1" 1 "read no uses: lines in 0 file(s)"
rm -rf "$STAGE/.github/workflows"
default_case "default set with no workflows directory: exit 2" 2 "no such directory"

run_sut
if [ "$DISAGREE" -ne 0 ]; then
	bad "the repository's own workflows: the three ways of running the check disagree"
elif [ "$RC" -ne 0 ]; then
	bad "the repository's own workflows: exit status $RC (want 0): $OUT"
else
	n_lines="$(printf '%s\n' "$OUT" | sed -n 's/.*read [0-9][0-9]* files, \([0-9][0-9]*\) uses: lines, 0 violations.*/\1/p')"
	if [ -n "$n_lines" ] && [ "$n_lines" -gt 0 ]; then
		ok "the repository's own workflows pass and the check read $n_lines uses: lines (more than 0)"
	else
		bad "the repository's own workflows: no positive uses: count in: $OUT"
	fi
fi

EXPECTED_CASES=60
if [ $((pass + fail)) -ne "$EXPECTED_CASES" ]; then
	bad "case tally: $((pass + fail)) cases reported, expected $EXPECTED_CASES -- a case was removed, produced no verdict, or was added"
fi
echo
TEST_COMPLETED=1
if [ "$fail" -eq 0 ]; then
	echo "test-check-action-pins: PASS $pass cases, 0 failed"
else
	echo "test-check-action-pins: FAIL $pass passed, $fail failed"
fi
[ "$fail" -eq 0 ]
