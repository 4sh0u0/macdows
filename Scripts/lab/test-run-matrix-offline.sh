#!/usr/bin/env bash
# test-run-matrix-offline.sh -- offline guard test for run-matrix.sh.
#
#   ./test-run-matrix-offline.sh [--keep]
#
# Drives the REAL run-matrix.sh (and the real run-scenario.sh, the real jobs/*.env, the real
# share/*.ps1 that its staging step copies, and the real Scripts/lib.sh boundary gate) through
# every verdict it can produce, in a throwaway sandbox, in a few seconds. The WAIT_* knobs at
# the top of run-matrix.sh exist for exactly this: the code path under test is the shipping
# one, not a paraphrase of it in a test.
#
# OFFLINE BY CONSTRUCTION -- this is the property that matters, so it is enforced three ways
# rather than promised in a comment:
#   1. `open` is PATH-shimmed. It never launches Terminal.app and never executes the .command
#      files; it writes the artefacts a real relay/probe run would have left behind. That is
#      the whole seam -- `open -a Terminal <x>.command` is the single point where this harness
#      crosses from the Mac side to a live connection, in run-matrix.sh (probe.command) and in
#      run-scenario.sh (relay.command) alike. Nothing test-only had to be added to either file.
#   2. relay.command and probe.command are deliberately NOT copied into the sandbox. Even a bug
#      in the shim cannot execute a relay that is not there.
#   3. `xfreerdp`, `nc` and `osascript` are PATH-shimmed to refuse loudly (exit 97). If a future
#      change ever does reach for a live connection from here, the test fails; it does not dial.
#      `pgrep` is shimmed to "nothing running" so the real machine's process table cannot decide
#      this test's timing.
# HOME is redirected too, so the owner's real ~/.config/macdows/host.env and lab-boundary.env
# are never read and the real target address never enters this process. The sandbox host.env
# carries an RFC 5737 documentation address and no credentials at all.
#
# Everything is written under a mktemp sandbox: the real .build/evidence/tsallowlist-matrix.log,
# the real .build/lab-runtime/relay.log and the real runtime share/*-out.txt are never touched.
# --keep leaves the sandbox (with each case's captured output) in place for inspection.
#
# SANDBOX LAYOUT mirrors the real one exactly, because run-matrix.sh derives both halves of it
# from its own location and nothing may be overridden (that is the point -- an override knob
# would be a way for the shipping script and the test to disagree):
#   <sb>/root/Scripts/lab/          the tracked scripts under test, copied in fresh
#   <sb>/root/.build/lab-runtime/   the artefacts a run produces, created by the code under test
#
# Three of the cases are MUTATION PROOFS: they delete one guard from a sandbox COPY of
# run-matrix.sh and require the case that claims to pin it to fail. A pin that would also pass
# against the broken code pins nothing, and two of this suite's cases were exactly that until
# review measured it. See mutate_delete_block.
#
# Exit: 0 if every case passed, 1 otherwise. An exit status of 0 read by the EXIT trap before the
# suite completed (an unbound variable under bash 3.2, an early top-level `exit 0`) is turned
# into 1; after SIGTERM the trap prints the same error and the shell still ends with status 143.
set -uo pipefail

LAB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$LAB/../.." && pwd)"

KEEP=0
if [ "${1:-}" = "--keep" ]; then KEEP=1; fi

PASSES=0
FAILURES=0
CASES_RUN=0
CASE=''
pass() { printf 'PASS  %s\n' "$*"; PASSES=$((PASSES + 1)); }
fail() { printf 'FAIL  %s\n' "$*"; FAILURES=$((FAILURES + 1)); }
note() { printf '        %s\n' "$*"; }

SB="$(mktemp -d "${TMPDIR:-/tmp}/macdows-matrix-offline.XXXXXX")" || exit 1
# Set to 1 just after the count checks near the end, before the summary; the EXIT trap reads it.
TEST_COMPLETED=0
# shellcheck disable=SC2329,SC2317  # invoked by the EXIT trap below (0.11 emits SC2329, older CI shellcheck emits SC2317 for the same indirect-invocation shape)
cleanup() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
		status=1
		echo "test-run-matrix-offline: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
	fi
	if [ "$KEEP" -eq 1 ]; then
		printf 'sandbox kept: %s\n' "$SB"
	else
		rm -rf "$SB"
	fi
	exit "$status"
}
trap cleanup EXIT

SBROOT="$SB/root"
SBLAB="$SBROOT/Scripts/lab"
SBRUNTIME="$SBROOT/.build/lab-runtime"
SBSHARE="$SBRUNTIME/share"
export LABTEST_TRACE="$SB/trace.txt"

# Content census of the sandbox's TRACKED tree, used to prove a run writes nothing into it.
# cksum rather than shasum/sha256sum: it is POSIX, present on every runner this suite has to
# work on, and the requirement here is change detection, not a security property. Names are
# included as well as contents, so an added or deleted file is caught too.
#
# Defined up here, before the sandbox is built, because the PRISTINE census has to be taken the
# moment construction finishes -- see TRACKED_PRISTINE below and case 16.
#
# `labtest-mutant-*` is skipped: those are the mutation proofs' own scratch copies, written into
# the sandbox lab dir by THIS FILE (they have to sit at that exact depth, because run-matrix.sh
# derives REPO_ROOT from its own location). The prefix is a namespace no shipping script
# produces or reads, so excluding it cannot mask a write by the code under test -- which is why
# the mutants were renamed off `run-matrix.*.sh` when this census became a whole-suite
# invariant: an exclusion pattern has to be obviously test-owned to be safe.
snapshot_tracked() {
	(
		cd "$SBLAB" || exit 1
		find . -type f ! -name 'labtest-mutant-*' | sort | while IFS= read -r f; do
			printf '%s  %s\n' "$(cksum < "$f")" "$f"
		done
	)
}

# ------------------------------------------------------------------------------------------
# Sandbox
# ------------------------------------------------------------------------------------------

# NB $SBRUNTIME is deliberately NOT pre-created: run-matrix.sh's own staging step has to make
# it, and a sandbox that handed it the directory would hide a regression in exactly the code
# this refactor introduced.
mkdir -p "$SBLAB/jobs" "$SBLAB/share" "$SBROOT/Tools/host-agent" \
	"$SB/bin" "$SB/home/.config/macdows" "$SB/fixtures" || exit 1

# The files under test, copied fresh on every run so the sandbox cannot drift from the
# originals. NB probe.command / relay.command are NOT among them, on purpose (see header).
cp "$LAB/run-matrix.sh" "$SBLAB/run-matrix.sh" || exit 1
cp "$LAB/run-scenario.sh" "$SBLAB/run-scenario.sh" || exit 1
cp "$LAB"/jobs/*.env "$SBLAB/jobs/" || exit 1
cp "$REPO_ROOT/Scripts/lib.sh" "$SBROOT/Scripts/lib.sh" || exit 1
printf 'offline test placeholder\n' > "$SBROOT/Tools/host-agent/placeholder.txt"

# The real host-side scripts, ALL of them including the *.Tests.ps1 -- so that the staging
# step's exclusion of the test suites is measured against the real directory rather than
# against a sandbox that never contained them. They are only ever copied here: nothing in this
# sandbox runs PowerShell, and the host they are written for does not exist.
cp "$LAB"/share/*.ps1 "$SBLAB/share/" || exit 1

# The tracked tree exactly as construction left it, captured ONCE, before any case has run.
# Case 16 diffs the post-run census against THIS, not against a census taken inside case 16
# itself: a same-case before/after is blind to any write that happens identically on every run,
# because the "before" already contains it. Measured in review -- a mutation that wrote job.env
# into the tracked lab dir on every single case left that weaker form green. This makes the
# "a run writes nothing into the tracked tree" claim an invariant over the WHOLE suite.
TRACKED_PRISTINE="$SB/tracked-pristine.txt"
snapshot_tracked > "$TRACKED_PRISTINE" || exit 1

# -- PATH shims ------------------------------------------------------------------------------

cat > "$SB/bin/open" <<'SHIM_OPEN'
#!/usr/bin/env bash
# OFFLINE TEST SHIM for open(1). Terminal.app is never launched and the .command files are
# never executed; this writes the artefacts a real relay/probe would have left behind, so the
# caller's own polling, parsing and verdict logic runs for real against realistic inputs.
set -u
target=''
for a in "$@"; do
	case "$a" in
	*.command) target="$a" ;;
	esac
done
if [ -z "$target" ]; then
	printf 'open-shim:unexpected-argv\n' >> "$LABTEST_TRACE"
	exit 0
fi
# The .command files live in the TRACKED script home; every artefact a real run would leave
# behind lands in the IGNORED runtime dir. Both are derived here the same way the real
# probe.command and relay.command derive them -- from the script's own location -- so a future
# change to that derivation breaks this shim loudly instead of quietly writing somewhere the
# caller is not watching.
lab="$(cd "$(dirname "$target")" && pwd)"
runtime="$(cd "$lab/../.." && pwd)/.build/lab-runtime"
mkdir -p "$runtime/share"
case "$(basename "$target")" in
probe.command)
	printf 'probe\n' >> "$LABTEST_TRACE"
	printf '%s\n' "${LABTEST_PROBE:-REACHABLE}" > "$runtime/probe-result.txt"
	;;
relay.command)
	# Which job this is, decided the way a human would: by reading the job.env that
	# run-scenario.sh just copied into place. That keeps jobs/*.env on the tested path --
	# rename a job file and run-scenario.sh's cp fails, exactly as it would live.
	job='unknown'
	if grep -c 'tsallowlist-probe\.ps1' "$runtime/job.env" >/dev/null 2>&1; then
		job='regprobe'
	elif grep -c 'tsallowlist-matrix-verify\.ps1' "$runtime/job.env" >/dev/null 2>&1; then
		job='verify'
	elif grep -c 'charmap' "$runtime/job.env" >/dev/null 2>&1; then
		job='negative'
	elif grep -cE "^PROGRAM='C:.*logoff\.exe'" "$runtime/job.env" >/dev/null 2>&1; then
		# checked before the generic 'logoff' branch below: logoff-path.env's PROGRAM
		# value contains "logoff.exe", which the generic branch would also match, and
		# the more specific full-path job must win the case so the trace can tell the
		# two apart (jobs-twins lane). Anchored on the PROGRAM= line itself (gate r1
		# m-1) so a future comment mentioning "logoff.exe" cannot mis-route the trace.
		job='logoff-path'
	elif grep -c 'logoff' "$runtime/job.env" >/dev/null 2>&1; then
		job='logoff'
	elif grep -c 'stage\.ps1' "$runtime/job.env" >/dev/null 2>&1; then
		# stage.env and stage-path.env both reference stage.ps1 via CMDARGS; only the
		# PROGRAM value tells them apart (`||powershell` vs a C:\ full path).
		if grep -cF "PROGRAM='C:" "$runtime/job.env" >/dev/null 2>&1; then
			job='stage-path'
		else
			job='stage'
		fi
	fi
	printf 'relay:%s\n' "$job" >> "$LABTEST_TRACE"
	# relay.command truncates its log at startup; mirror that or a previous job's DONE
	# line would still be sitting there when the caller starts polling.
	: > "$runtime/relay.log"
	# LABTEST_CLIENT_LINE models relay.command's own `[relay] client=...` line (gate r1 I-3:
	# run-matrix.sh no longer resolves a client itself, only transcribes this line out of
	# relay.log after each job). Unset/empty leaves relay.log without one, the same as a job
	# refused before relay_resolve_client() ever ran (a boundary refusal, a job.env problem,
	# CLIENT-INVALID) -- which matrix_log_client() must then record as `absent`.
	if [ -n "${LABTEST_CLIENT_LINE:-}" ]; then
		printf '[relay] %s\n' "$LABTEST_CLIENT_LINE" >> "$runtime/relay.log"
	fi
	printf '[relay] OFFLINE SHIM job=%s -- no xfreerdp started, no packet sent\n' "$job" \
		>> "$runtime/relay.log"
	rc=0
	case "$job" in
	regprobe)
		rc="${LABTEST_RC_REGPROBE:-0}"
		if [ -n "${LABTEST_OUT_REGPROBE:-}" ]; then
			cp "$LABTEST_OUT_REGPROBE" "$runtime/share/tsallowlist-probe-out.txt"
		fi
		;;
	verify)
		rc="${LABTEST_RC_VERIFY:-0}"
		if [ -n "${LABTEST_OUT_VERIFY:-}" ]; then
			cp "$LABTEST_OUT_VERIFY" "$runtime/share/tsallowlist-matrix-out.txt"
		fi
		;;
	negative)
		rc="${LABTEST_RC_NEGATIVE:-0}"
		if [ "${LABTEST_RAIL_REFUSED:-1}" = "1" ]; then
			printf '[relay] RAIL exec error: execResult=RAIL_EXEC_E_NOT_IN_ALLOWLIST\n' \
				>> "$runtime/relay.log"
		fi
		;;
	logoff)
		rc="${LABTEST_RC_LOGOFF:-0}"
		;;
	esac
	# LABTEST_NO_DONE=1 models a relay that never reported: the window is open, nothing comes
	# back, the caller has to time out on its own. LABTEST_NO_DONE_JOB=<job> does the same for
	# one job only -- that is the only way to reach "everything worked except the logoff",
	# which is the state main()'s verdict downgrade exists for.
	silent=0
	if [ "${LABTEST_NO_DONE:-0}" = "1" ]; then silent=1; fi
	if [ "${LABTEST_NO_DONE_JOB:-}" = "$job" ]; then silent=1; fi
	if [ "$silent" -eq 0 ]; then
		printf 'DONE exit=%s\n' "$rc" >> "$runtime/relay.log"
	fi
	;;
esac
exit 0
SHIM_OPEN

cat > "$SB/bin/pgrep" <<'SHIM_PGREP'
#!/usr/bin/env bash
# OFFLINE TEST SHIM: "no such process" by default. The sandbox never starts xfreerdp, and an
# unrelated xfreerdp on the maintainer's Mac must not be allowed to stall or fail this test --
# hence a fixed answer rather than the real process table. LABTEST_PGREP_BUSY=0 flips it to
# "one is running", which is the only way to reach the one-relay-at-a-time refusal.
exit "${LABTEST_PGREP_BUSY:-1}"
SHIM_PGREP

cat > "$SB/bin/xfreerdp" <<'SHIM_XFREERDP'
#!/usr/bin/env bash
# OFFLINE TEST SHIM. run-matrix.sh records the client build in its transcript; that one
# read-only call is answered here. Anything else is a bug in the test and is refused.
if [ "${1:-}" = "--version" ]; then
	printf 'xfreerdp OFFLINE TEST SHIM (never connects)\n'
	exit 0
fi
printf 'xfreerdp shim REFUSED -- the offline test must never invoke xfreerdp: %s\n' "$*" >&2
exit 97
SHIM_XFREERDP

for refuse in nc osascript; do
	cat > "$SB/bin/$refuse" <<SHIM_REFUSE
#!/usr/bin/env bash
# OFFLINE TEST SHIM: belt and braces. Nothing in this test should reach $refuse -- the
# .command files that use it are not even present in the sandbox. If this ever fires, the
# seam moved and the test must be fixed before it is trusted again.
printf '$refuse shim REFUSED -- offline test: %s\n' "\$*" >&2
exit 97
SHIM_REFUSE
done

chmod +x "$SB/bin/"* || exit 1

# The shim bodies live in quoted heredocs, so shellcheck cannot see them. Parse them here
# instead -- a typo in a shim would otherwise surface as a baffling case failure.
for shim in "$SB/bin/"*; do
	if ! bash -n "$shim"; then
		printf 'FATAL: generated shim does not parse: %s\n' "$shim"
		exit 1
	fi
done

# -- fixtures ----------------------------------------------------------------------------------
# CRLF throughout, because that is what the host side really writes: both producers go through
# [IO.File]::WriteAllLines, which joins on Environment.NewLine. The CR is the entire point of
# cases 7 and 8. No host-identifying content: these are shapes, not captures.

FIX_REG_ENFORCED="$SB/fixtures/regprobe-enforced.txt"
FIX_REG_UNENFORCED="$SB/fixtures/regprobe-unenforced.txt"
FIX_VERIFY_PASS="$SB/fixtures/verify-pass.txt"
FIX_VERIFY_FAIL="$SB/fixtures/verify-fail.txt"
FIX_VERIFY_PRECOND="$SB/fixtures/verify-precondition.txt"

write_regprobe_fixture() { # <path> <fDisabledAllowList value>
	{
		printf 'PSVersion: 5.1.26200.9999\r\n'
		printf 'IsInRole(Administrator): False\r\n'
		printf 'TSAppAllowList\\fDisabledAllowList = %s\r\n' "$2"
		printf 'TSAppAllowList\\fHasCertificate = <absent>\r\n'
		printf 'Applications: 4 key(s)\r\n'
		printf '  [winver]\r\n'
		printf '    Name = winver\r\n'
		printf 'HKLM TSAppAllowList writable by this token: False\r\n'
	} > "$1"
}
write_verify_fixture() { # <path> <RESULT word>
	{
		printf 'macdows TS allow-list matrix verify (offline fixture)\r\n'
		printf '  published: 4  matched: 4  mismatched: 0\r\n'
		printf 'RESULT: %s\r\n' "$2"
	} > "$1"
}

write_regprobe_fixture "$FIX_REG_ENFORCED" 0
write_regprobe_fixture "$FIX_REG_UNENFORCED" 1
write_verify_fixture "$FIX_VERIFY_PASS" PASS
write_verify_fixture "$FIX_VERIFY_FAIL" FAIL
write_verify_fixture "$FIX_VERIFY_PRECOND" PRECONDITION

# -- sandbox HOME ---------------------------------------------------------------------------
# 192.0.2.0/24 and 198.51.100.0/24 are RFC 5737 documentation ranges: they are not routable,
# not anybody's host, and not the owner's segment. The real segments are never read here.

home_reset() { rm -f "$SB/home/.config/macdows/host.env" "$SB/home/.config/macdows/lab-boundary.env"; }
home_hostenv() { printf "WIN_HOST='%s'\n" "$1" > "$SB/home/.config/macdows/host.env"; }
home_boundary() { printf "MACDOWS_LAB_ALLOWED_NETS='192.0.2.0/24'\n" > "$SB/home/.config/macdows/lab-boundary.env"; }
home_ok() { home_reset; home_hostenv '192.0.2.10'; home_boundary; }

# ------------------------------------------------------------------------------------------
# Harness
# ------------------------------------------------------------------------------------------

OUT=''
RC=0

reset_stubs() {
	export LABTEST_PROBE='REACHABLE'
	export LABTEST_OUT_REGPROBE="$FIX_REG_ENFORCED"
	export LABTEST_OUT_VERIFY="$FIX_VERIFY_PASS"
	export LABTEST_RC_REGPROBE=0
	export LABTEST_RC_VERIFY=0
	export LABTEST_RC_NEGATIVE=0
	export LABTEST_RC_LOGOFF=0
	export LABTEST_RAIL_REFUSED=1
	export LABTEST_NO_DONE=0
	export LABTEST_NO_DONE_JOB=''
	export LABTEST_PGREP_BUSY=1
	export LABTEST_CLIENT_LINE=''
}

MUTANTS_RUN=0  # counted in begin() below
check_count() { # <what> <got> <want> <hint>: records one failure unless got equals want
	if [ "$2" -ne "$3" ]; then
		fail "case count: $2 $1, expected $3 -- $4"
	fi
}

begin() { # <slug> <description>
	CASE="$1"
	CASES_RUN=$((CASES_RUN + 1))
	case "$1" in
	*-mutant) MUTANTS_RUN=$((MUTANTS_RUN + 1)) ;; # the mutation proofs are told apart by their slug
	esac
	printf -- '--- case %s: %s\n' "$1" "$2"
	reset_stubs
	home_ok
}

run_sandbox() { # [script] [preseed function name]
	local script="${1:-$SBLAB/run-matrix.sh}"
	# The whole runtime tree, not a list of files: it is regenerated from the tracked tree by
	# the staging step under test, so wiping it is both the cheapest reset and a per-case
	# assertion that staging really does put everything back.
	rm -rf "$SBRUNTIME"
	# Optional hook, called after the wipe and before the run: the only legitimate way for a case
	# to plant something run-matrix.sh's own staging step would not otherwise create (relay-client.env
	# is a runtime artefact, never part of the tracked tree run-matrix.sh stages from).
	if [ -n "${2:-}" ]; then mkdir -p "$SBRUNTIME" && "$2"; fi
	: > "$LABTEST_TRACE"
	OUT="$SB/out-$CASE.txt"
	# Every WAIT_* is driven down to the smallest value that still exercises the real loop
	# (the polls sleep 2, so 2 is one full iteration). SETTLE_SECONDS=0 removes the only
	# other wall-clock cost. This is what those knobs were put there for.
	HOME="$SB/home" \
		PATH="$SB/bin:$PATH" \
		WAIT_REGPROBE=2 WAIT_VERIFY=2 WAIT_NEGATIVE=2 WAIT_LOGOFF=2 \
		WAIT_RELAY_QUIET=2 WAIT_OUTFILE=2 WAIT_PROBE=2 SETTLE_SECONDS=0 \
		bash "$script" > "$OUT" 2>&1
	RC=$?
}

# grep -c ... >/dev/null, never grep -q: same reason run-matrix.sh gives -- -q exits at the
# first match and the SIGPIPE that follows inverts a pipefail pipeline's status.
assert_rc() { # <expected>
	if [ "$RC" -eq "$1" ]; then
		pass "$CASE: exit $RC"
	else
		fail "$CASE: exit $RC, expected $1"
		note "output: $OUT"
	fi
}
assert_has() { # <fixed string> [label]
	if grep -cF -- "$1" "$OUT" >/dev/null 2>&1; then
		pass "$CASE: says '${2:-$1}'"
	else
		fail "$CASE: expected '${2:-$1}' in the transcript"
	fi
}
assert_lacks() { # <fixed string>
	if grep -cF -- "$1" "$OUT" >/dev/null 2>&1; then
		fail "$CASE: transcript must NOT contain '$1'"
	else
		pass "$CASE: no '$1'"
	fi
}
assert_re() { # <BRE> <label>
	if grep -c -- "$1" "$OUT" >/dev/null 2>&1; then
		pass "$CASE: $2"
	else
		fail "$CASE: $2 -- no line matching /$1/"
	fi
}
assert_trace_empty() {
	if [ -s "$LABTEST_TRACE" ]; then
		fail "$CASE: nothing should have been launched, but was: $(tr '\n' ' ' < "$LABTEST_TRACE")"
	else
		pass "$CASE: nothing launched -- no probe, no relay"
	fi
}
assert_launched() { # <trace token>
	if grep -cFx -- "$1" "$LABTEST_TRACE" >/dev/null 2>&1; then
		pass "$CASE: launched $1"
	else
		fail "$CASE: expected $1 to be launched; trace was: $(tr '\n' ' ' < "$LABTEST_TRACE")"
	fi
}
assert_not_launched() { # <trace token>
	if grep -cFx -- "$1" "$LABTEST_TRACE" >/dev/null 2>&1; then
		fail "$CASE: $1 must NOT have been launched"
	else
		pass "$CASE: $1 not launched"
	fi
}

# Mutation support. A pin that would also pass against the broken code pins nothing, so every
# guard this suite claims to protect is proved by deleting it from a COPY (never the original --
# nothing in this file writes outside the sandbox) and requiring the suite to notice.
#
# Deletes one `if … fi` block: the block whose opening line contains <marker>, through the next
# line that is nothing but `fi`. Fails loudly rather than silently if the marker moved, if the
# result stopped parsing, or if <must-vanish> survived -- all three mean this test needs
# updating, not that the code under test is fine.
mutate_delete_block() { # <src> <dst> <marker> <must-vanish>
	if ! awk -v marker="$3" '
		{
			if (!skip && index($0, marker) > 0) { skip = 1; removed++ }
			if (skip) {
				if ($0 ~ /^[[:space:]]*fi[[:space:]]*$/) { skip = 0 }
				next
			}
			print
		}
		END { if (removed != 1) { exit 3 } }
	' "$1" > "$2"; then
		note "mutation: [$3] not found exactly once in $(basename "$1")"
		return 1
	fi
	if ! bash -n "$2"; then
		note 'mutation: the mutated copy no longer parses -- the block boundaries moved'
		return 1
	fi
	if grep -cF -- "$4" "$2" >/dev/null 2>&1; then
		note "mutation: [$4] survived the deletion -- the wrong block was removed"
		return 1
	fi
	return 0
}

# ------------------------------------------------------------------------------------------
# Cases
# ------------------------------------------------------------------------------------------

printf 'test-run-matrix-offline.sh -- driving %s\n' "$LAB/run-matrix.sh"
printf 'sandbox: %s\n\n' "$SB"

# -- 1. the boundary gate, with no boundary file at all ---------------------------------------
# Fail-closed is the red line this whole harness rests on: no boundary file means the gate
# cannot prove the target is the owner's own machine, so nothing may be launched.
begin gate-nofile 'lab-boundary.env missing -> exit 3, nothing launched'
home_reset
home_hostenv '192.0.2.10'
run_sandbox
assert_rc 3
assert_has '[gate] boundary: FAIL'
assert_trace_empty

# -- 2. a target outside the allowed segments --------------------------------------------------
begin gate-outside 'target outside the allowed segments -> exit 3, nothing launched'
home_reset
home_hostenv '198.51.100.7'
home_boundary
run_sandbox
assert_rc 3
assert_has '[gate] boundary: FAIL'
assert_trace_empty

# -- 3. no host.env at all -----------------------------------------------------------------------
begin gate-nohostenv 'host.env missing -> exit 3, nothing launched'
home_reset
home_boundary
run_sandbox
assert_rc 3
assert_has 'host.env is missing or unreadable'
assert_trace_empty

# -- 4. host not reachable --------------------------------------------------------------------
begin unreachable 'probe says UNREACHABLE -> exit 4, no relay'
export LABTEST_PROBE='UNREACHABLE'
run_sandbox
assert_rc 4
assert_has 'host is not reachable'
assert_launched 'probe'
assert_not_launched 'relay:regprobe'

# -- 5. the precondition path -------------------------------------------------------------------
begin precondition 'fDisabledAllowList=1 (CRLF) -> exit 2, owner instructions, no verify'
export LABTEST_OUT_REGPROBE="$FIX_REG_UNENFORCED"
run_sandbox
assert_rc 2
assert_has 'MATRIX: PRECONDITION'
assert_has 'OWNER ACTION REQUIRED'
assert_re '\[probe\] fDisabledAllowList = 1$' 'the parsed value carries no stray CR'
assert_launched 'relay:regprobe'
assert_not_launched 'relay:verify'

# -- 6. the happy path ----------------------------------------------------------------------------
begin pass 'enforced + verify PASS + negative control refused -> exit 0'
run_sandbox
assert_rc 0
assert_has 'MATRIX: PASS'
assert_has 'negative control: PASS'
assert_has '[state] host session: logged off'
assert_launched 'relay:verify'
assert_launched 'relay:negative'

# -- 6b. the [env] client record: gate r1 I-3 redesign --------------------------------------------
# (STATUS ㊖). run-matrix.sh no longer resolves a client itself -- the earlier mirrored resolver
# could name a DIFFERENT client than the one Terminal's relay.command actually dialled, since
# Terminal does not pass this script's own environment through (see run-matrix.sh's own header).
# Two independent facts are checked instead, each pulled out of the transcript rather than
# asserted with assert_has/assert_re where the property is a NEGATIVE one those helpers cannot
# express (assert_lacks checks the whole transcript, and RUNTIME's own sandbox path legitimately
# appears elsewhere in it):
#   1. the ONE startup line records only whether relay-client.env EXISTS (present|absent) -- never
#      its content, never a path;
#   2. after each relay job, that job's own `[relay] client=...` line is transcribed verbatim out
#      of relay.log (or recorded as `absent` when relay.log carries none for that job).
env_line() { grep -m1 '\[env\] relay-client-env=' "$OUT" || true; }
job_client_line() { grep -m1 "\[env\] relay-client($1):" "$OUT" || true; }

begin client-env-file "relay-client.env present, whatever it contains -> startup line is relay-client-env=present"
# shellcheck disable=SC2329,SC2317  # invoked indirectly by run_sandbox's preseed hook (0.11 emits SC2329, older CI shellcheck emits SC2317 for the same indirect-invocation shape)
seed_client_present() { printf 'never read -- existence only\n' > "$SBRUNTIME/relay-client.env"; }
run_sandbox "" seed_client_present
line="$(env_line)"
if [[ "$line" == *'relay-client-env=present'* ]]; then
	pass "$CASE: startup line is '$line'"
else
	fail "$CASE: startup line is '$line' -- expected relay-client-env=present"
fi
if [[ "$line" != *'/'* ]]; then
	pass "$CASE: startup line carries no '/' (gate r2 B-2)"
else
	fail "$CASE: startup line '$line' carries a '/' -- content, not just existence, leaked"
fi

begin client-env-dangling-symlink 'a dangling relay-client.env symlink still counts as present (matches relay.command own -e || -L presence test)'
# shellcheck disable=SC2329,SC2317  # invoked indirectly by run_sandbox's preseed hook (0.11 emits SC2329, older CI shellcheck emits SC2317 for the same indirect-invocation shape)
seed_client_symlink() { ln -s "$SBRUNTIME/relay-client-target-does-not-exist" "$SBRUNTIME/relay-client.env"; }
run_sandbox "" seed_client_symlink
line="$(env_line)"
if [[ "$line" == *'relay-client-env=present'* ]]; then
	pass "$CASE: startup line is '$line'"
else
	fail "$CASE: startup line is '$line' -- expected relay-client-env=present"
fi
if [[ "$line" != *'/'* ]]; then
	pass "$CASE: startup line carries no '/' (gate r2 B-2)"
else
	fail "$CASE: startup line '$line' carries a '/' -- content, not just existence, leaked"
fi

begin client-env-path 'no relay-client.env at all -> startup line is relay-client-env=absent'
run_sandbox
line="$(env_line)"
if [[ "$line" == *'relay-client-env=absent'* ]]; then
	pass "$CASE: startup line is '$line'"
else
	fail "$CASE: startup line is '$line' -- expected relay-client-env=absent"
fi
if [[ "$line" != *'/'* ]]; then
	pass "$CASE: startup line carries no '/' (gate r2 B-2)"
else
	fail "$CASE: startup line '$line' carries a '/' -- content, not just existence, leaked"
fi

begin client-line-present "relay.log carries a client= line for a job -> transcribed verbatim, no '/'"
export LABTEST_CLIENT_LINE='client=7.7.7 sha8=deadbeef source=file'
run_sandbox
line="$(job_client_line regprobe)"
if [[ "$line" == *'client=7.7.7'* ]] && [[ "$line" == *'sha8=deadbeef'* ]] && [[ "$line" == *'source=file'* ]] && [[ "$line" != *'/'* ]]; then
	pass "$CASE: transcribed line is '$line'"
else
	fail "$CASE: transcribed line is '$line' -- expected client=7.7.7 sha8=deadbeef source=file verbatim, no '/'"
fi

begin client-line-absent 'relay.log carries no client= line for a job (default) -> transcribed as absent'
run_sandbox
line="$(job_client_line regprobe)"
if [[ "$line" == *'relay-client(regprobe): absent'* ]]; then
	pass "$CASE: transcribed line is '$line'"
else
	fail "$CASE: transcribed line is '$line' -- expected relay-client(regprobe): absent"
fi

# -- 7. the CRLF regression pin ---------------------------------------------------------------
# THE bug from 2026-09-01: the probe writes 'fDisabledAllowList = 0\r', the CR survived into
# the comparison, '0\r' != '0', and an enforced host scored PRECONDITION -- i.e. the matrix
# reported "nothing to measure yet" about a host that was fully enforced. The earlier runs read
# '1\r' and were right by accident. Pinned two ways: the exit code must not be 2, and the
# parsed value must reach the transcript with nothing after the 0 (the $ anchor is the assay --
# a surviving CR sits between the 0 and the newline and breaks the match).
# The verify result is FAIL here on purpose, so that "not PRECONDITION" cannot be satisfied by
# accidentally landing on the PASS path instead.
begin crlf-pin 'enforced + CRLF must NOT score PRECONDITION (regression pin)'
export LABTEST_OUT_VERIFY="$FIX_VERIFY_FAIL"
run_sandbox
assert_rc 1
assert_lacks 'MATRIX: PRECONDITION'
assert_re '\[probe\] fDisabledAllowList = 0$' 'the parsed value carries no stray CR'
assert_has 'MATRIX: FAIL'

# -- 8. does the pin actually bite? ---------------------------------------------------------------
# A regression pin that would also pass against the broken code pins nothing. Remove the one
# line that strips the CR from a copy of the script and re-run case 7's inputs: the old bug must
# come back (exit 2, PRECONDITION). If the strip cannot be found, that is a hard failure and the
# string below needs updating -- silently skipping would leave a test that only looks like one.
begin crlf-mutant 'the pin fails against a copy with the CR strip removed'
MUTANT="$SBLAB/labtest-mutant-crlf-unfixed.sh"
# shellcheck disable=SC2016  # $path is literal here: this is the source line to match, not code
STRIP_LINE='tr -d '"'"'\r'"'"' < "$path"'
grep -vF -- "$STRIP_LINE" "$SBLAB/run-matrix.sh" > "$MUTANT"
REMOVED=$(($(wc -l < "$SBLAB/run-matrix.sh") - $(wc -l < "$MUTANT")))
if [ "$REMOVED" -ne 1 ]; then
	fail "$CASE: expected to remove exactly 1 line matching [$STRIP_LINE], removed $REMOVED"
	note 'the CRLF strip in wait_for_file was reworded -- update STRIP_LINE in this test'
else
	pass "$CASE: mutated a copy by removing the CR strip"
	export LABTEST_OUT_VERIFY="$FIX_VERIFY_FAIL"
	run_sandbox "$MUTANT"
	if [ "$RC" -eq 2 ]; then
		pass "$CASE: without the strip the bug returns (exit 2) -- case 7 is a real pin"
	else
		fail "$CASE: without the strip the run exited $RC, expected 2; case 7 proves nothing"
	fi
fi

# -- 9. the relay refused the target mid-run -------------------------------------------------------
# relay.command writes DONE exit=78 when its own boundary gate refuses, without contacting the
# host. Matching a bare 'DONE exit=' once scored that as a completed step.
begin relay-78 'relay reports DONE exit=78 -> exit 1, refusal named'
export LABTEST_RC_REGPROBE=78
run_sandbox
assert_rc 1
assert_has "relay job 'regprobe' FAILED"
assert_has "exit=78 is relay.command's own boundary refusal"

# -- 9b/9c. the relay refused its own job.env (sysexits 66 / 65) ---------------------------------
# relay.command writes DONE exit=66 (job.env unreadable) / 65 (job.env sets no PROGRAM) instead
# of dying on `set -u` before the DONE line; run_relay_job names each so the operator does not
# read them as a generic failure.
begin relay-66 'relay reports DONE exit=66 -> exit 1, JOB-ENV-MISSING named'
export LABTEST_RC_REGPROBE=66
run_sandbox
assert_rc 1
assert_has "relay job 'regprobe' FAILED"
assert_has "exit=66 is relay.command's own JOB-ENV-MISSING refusal"

begin relay-65 'relay reports DONE exit=65 -> exit 1, JOB-ENV-INVALID named'
export LABTEST_RC_REGPROBE=65
run_sandbox
assert_rc 1
assert_has "relay job 'regprobe' FAILED"
assert_has "exit=65 is relay.command's own JOB-ENV-INVALID refusal"

# -- 9d. the relay refused because the client pin could not be resolved (gate r1 I-1) -------------
# relay.command writes DONE exit=69 (CLIENT-INVALID) when relay_resolve_client() fails, the same
# shape as 78/66/65: named here so a `snapshot relay:`-style reader never mistakes 69 for a code
# the run itself produced (checkpoint.sh's own registered-stale sentence, gate r1 I-1).
begin relay-69 'relay reports DONE exit=69 -> exit 1, CLIENT-INVALID named'
export LABTEST_RC_REGPROBE=69
run_sandbox
assert_rc 1
assert_has "relay job 'regprobe' FAILED"
assert_has "exit=69 is relay.command's own CLIENT-INVALID refusal"

# -- 9e. the relay dialled but could not mask relay.log (LB-7 gate r1 I-4) -------------------------
# relay.command writes DONE exit=74 (MASK-FAILED) when the LOGON-INFO MASK could not be applied: the
# log may still carry the host and account names. Named here, the twin of relay-69, so a reader of
# the matrix log is told not to archive that relay.log as is.
begin relay-74 'relay reports DONE exit=74 -> exit 1, MASK-FAILED named'
export LABTEST_RC_REGPROBE=74
run_sandbox
assert_rc 1
assert_has "relay job 'regprobe' FAILED"
assert_has "exit=74 is relay.command's own MASK-FAILED"

# -- 10. the relay never reported at all --------------------------------------------------------
# Both the job and the logoff time out, so the host is left logged in and main() has to say so.
begin no-done 'no DONE line -> exit 1 and HOST SESSION: STILL LOGGED IN'
export LABTEST_NO_DONE=1
run_sandbox
assert_rc 1
assert_has "TIMEOUT: relay job 'regprobe' produced no DONE line"
assert_has 'HOST SESSION: STILL LOGGED IN'

# -- 11. the dead-man switch fired mid-run --------------------------------------------------------
# The registry probe saw enforced, the verify job saw unenforced: something restored the host in
# between (-ArmRestoreIn does exactly that). Nothing under test failed, so this is PRECONDITION,
# not FAIL.
begin verify-precondition 'verify reports PRECONDITION inside the enforced branch -> exit 2'
export LABTEST_OUT_VERIFY="$FIX_VERIFY_PRECOND"
run_sandbox
assert_rc 2
assert_has 'the host reports PRECONDITION inside the enforced branch'
assert_has 'MATRIX: PRECONDITION'
assert_not_launched 'relay:negative'

# -- 12. main()'s verdict downgrade ------------------------------------------------------------
# Everything under test passes, but the logoff never reports, so the host is left logged in. A
# verdict that reads "nothing to do here" must never sit next to that line: main() downgrades
# 0 and 2 to 1, and prints the original verdict rather than losing it. This is the ONLY way to
# reach that code -- case 10 leaves the host logged in too, but via a run that already returns
# 1, so the downgrade never executes there (measured in review; case 10 alone does not pin it).
begin downgrade 'a PASS run whose logoff never reports -> exit 0 downgraded to 1'
export LABTEST_NO_DONE_JOB=logoff
run_sandbox
assert_rc 1
assert_has 'MATRIX: PASS'
assert_has 'HOST SESSION: STILL LOGGED IN'
assert_has 'downgrading exit 0 to 1'

# -- 13. does case 12 bite? --------------------------------------------------------------------
begin downgrade-mutant 'case 12 fails against a copy with the downgrade removed'
MUTANT_DG="$SBLAB/labtest-mutant-no-downgrade.sh"
# shellcheck disable=SC2016  # $rc is literal: this is the source line to match, not code
if mutate_delete_block "$SBLAB/run-matrix.sh" "$MUTANT_DG" \
	'[ "$rc" -eq 0 ] || [ "$rc" -eq 2 ]' 'downgrading exit'; then
	pass "$CASE: mutated a copy by removing main()'s verdict downgrade"
	export LABTEST_NO_DONE_JOB=logoff
	run_sandbox "$MUTANT_DG"
	if [ "$RC" -eq 0 ]; then
		pass "$CASE: without it the run reports success over a logged-in host -- case 12 is a real pin"
	else
		fail "$CASE: without the downgrade the run exited $RC, expected 0; case 12 proves nothing"
	fi
else
	fail "$CASE: could not remove main()'s verdict downgrade -- update the marker in this test"
fi

# -- 14. one relay connection at a time ----------------------------------------------------------
# A hard lab rule, and itself a fix: the check used to live in do_logoff, where every caller
# ignored its return and walked straight past it. It now sits at the single choke point every
# job passes through. The suite has to notice if it ever leaves again.
begin relay-busy 'an xfreerdp is already running -> every job refused, nothing launched'
export LABTEST_PGREP_BUSY=0
run_sandbox
assert_rc 1
assert_has "REFUSED to start job 'regprobe'"
assert_has 'one relay connection at a time is a hard rule'
assert_not_launched 'relay:regprobe'
assert_not_launched 'relay:logoff'

# -- 15. does case 14 bite? ------------------------------------------------------------------------
begin busy-mutant 'case 14 fails against a copy with the one-relay refusal removed'
MUTANT_BUSY="$SBLAB/labtest-mutant-no-relay-guard.sh"
# shellcheck disable=SC2016  # $WAIT_RELAY_QUIET is literal: the source line to match, not code
if mutate_delete_block "$SBLAB/run-matrix.sh" "$MUTANT_BUSY" \
	'! wait_for_relay_quiet "$WAIT_RELAY_QUIET"' 'REFUSED to start job'; then
	pass "$CASE: mutated a copy by removing the one-relay-at-a-time refusal"
	export LABTEST_PGREP_BUSY=0
	run_sandbox "$MUTANT_BUSY"
	if [ "$RC" -eq 0 ]; then
		pass "$CASE: without it a relay is started on top of a live one -- case 14 is a real pin"
		assert_launched 'relay:regprobe'
	else
		fail "$CASE: without the refusal the run exited $RC, expected 0; case 14 proves nothing"
	fi
else
	fail "$CASE: could not remove the one-relay-at-a-time refusal -- update the marker in this test"
fi

# -- 16. the promotion split: tracked scripts in, runtime artefacts out ----------------------
# New on 2026-09-01, when this harness moved from the ignored .build/lab into the tracked
# Scripts/lab. The redirected drive is now a DIFFERENT directory from the tracked share/, and
# two properties have to hold or the first live run fails in a way none of the cases above
# would catch:
#   * every host-side script actually arrives in the runtime share (the host can only run what
#     staging put there -- a missing file shows up on the host as a job that does nothing and
#     reports nothing, which is far harder to read than a refusal on the Mac);
#   * a run writes NOTHING into the tracked tree. That is the property that keeps a
#     host-written artefact off a tracked path, and so out of a commit.
# The *.Tests.ps1 exclusion is measured against the real directory: the sandbox copy of
# share/ contains them (see the sandbox setup), so their absence downstream is staging's doing.
begin stage-split 'staging fills the runtime share and leaves the tracked tree untouched'
run_sandbox
snapshot_tracked > "$SB/tracked-after.txt"
assert_rc 0
assert_has '[stage] host-side scripts staged into the runtime share'

STAGE_MISSING=''
for f in "$SBLAB"/share/*.ps1; do
	sbase="$(basename "$f")"
	case "$sbase" in *.Tests.ps1) continue ;; esac
	[ -f "$SBSHARE/$sbase" ] || STAGE_MISSING="$STAGE_MISSING $sbase"
done
if [ -z "$STAGE_MISSING" ]; then
	pass "$CASE: every host-side script reached the runtime share"
else
	fail "$CASE: not staged:$STAGE_MISSING"
fi

STAGE_LEAKED=''
for f in "$SBSHARE"/*.Tests.ps1; do
	[ -f "$f" ] && STAGE_LEAKED="$STAGE_LEAKED $(basename "$f")"
done
if [ -z "$STAGE_LEAKED" ]; then
	pass "$CASE: no *.Tests.ps1 on the redirected drive"
else
	fail "$CASE: test suites staged onto the redirected drive:$STAGE_LEAKED"
fi

if [ -f "$SBSHARE/host-agent/placeholder.txt" ]; then
	pass "$CASE: host-agent refreshed from Tools/host-agent into the runtime share"
else
	fail "$CASE: host-agent was not refreshed into the runtime share"
fi

# Against the PRISTINE census taken at construction, so this covers every case that has run so
# far, not just this one. See TRACKED_PRISTINE.
if diff "$TRACKED_PRISTINE" "$SB/tracked-after.txt" > "$SB/tracked-diff.txt" 2>&1; then
	pass "$CASE: the tracked tree is byte-identical to its pristine state after the whole suite"
else
	fail "$CASE: the tracked tree was modified by a run"
	note "diff: $SB/tracked-diff.txt"
fi

# -- 17. a hand-launched lane stages the share on its own ------------------------------------
# run-matrix.sh drives four relay jobs from jobs/ (regprobe, matrix-verify, matrix-negative,
# logoff). The other relay jobs -- e.g. stage-path, logoff-path, readback, host-agent-tests,
# server-snapshot -- are launched by hand, straight through run-scenario.sh, and were the
# reason staging ended up in that script rather than in run-matrix.sh: staged from run-matrix
# alone, a hand-launched lane would run against whatever the last matrix run left in the share,
# which on a fresh clone is an empty directory. Driven here WITHOUT run-matrix.sh, because that
# is the whole point -- going through run-matrix would pass either way.
begin scenario-standalone 'run-scenario.sh alone fills the runtime share (hand-launched lanes)'
rm -rf "$SBRUNTIME"
: > "$LABTEST_TRACE"
OUT="$SB/out-$CASE.txt"
HOME="$SB/home" PATH="$SB/bin:$PATH" bash "$SBLAB/run-scenario.sh" relay logoff > "$OUT" 2>&1
RC=$?
assert_rc 0
assert_has '[stage] host-side scripts staged into the runtime share'
assert_launched 'relay:logoff'
if [ -f "$SBSHARE/stage.ps1" ] && [ -f "$SBSHARE/readback.ps1" ] &&
	[ -f "$SBSHARE/host-agent/placeholder.txt" ]; then
	pass "$CASE: the host-side scripts and the host-agent reached the share without run-matrix.sh"
else
	fail "$CASE: a hand-launched lane left the redirected drive unstaged"
fi
if [ -f "$SBRUNTIME/job.env" ]; then
	pass "$CASE: the job instance was written to the runtime dir, not the tracked tree"
else
	fail "$CASE: no runtime job.env"
fi
if [ -f "$SBLAB/job.env" ]; then
	fail "$CASE: job.env was written into the TRACKED script home"
else
	pass "$CASE: nothing written into the tracked script home"
fi

# -- 18. staging prunes the share it owns -------------------------------------------------------
# `cp -f` overwrites but never removes, so before the prune landed, a host-side script renamed or
# deleted in git kept a stale copy on the redirected drive indefinitely -- and the
# "no *.Tests.ps1 on the drive" property of case 16 held only for a FRESH runtime dir, because
# every other case starts from `rm -rf "$SBRUNTIME"` and so can never see a survivor.
#
# This case is the one that starts from a DIRTY share. It also pins the prune's scope: host-written
# artefacts must survive it, or a run would delete the report the previous job just produced.
begin stage-prune 'staging prunes stale .ps1 from a dirty share and spares host artefacts'
rm -rf "$SBRUNTIME"
mkdir -p "$SBSHARE"
printf 'stale -- deleted from git long ago\n' > "$SBSHARE/gone-from-git.ps1"
printf 'stale -- must never survive on the drive\n' > "$SBSHARE/Set-TsAllowListMatrix.Tests.ps1"
printf 'RESULT: PASS\n' > "$SBSHARE/tsallowlist-probe-out.txt"
printf 'ok\n' > "$SBSHARE/readback.done"
: > "$LABTEST_TRACE"
OUT="$SB/out-$CASE.txt"
HOME="$SB/home" PATH="$SB/bin:$PATH" bash "$SBLAB/run-scenario.sh" relay logoff > "$OUT" 2>&1
RC=$?
assert_rc 0
if [ -f "$SBSHARE/gone-from-git.ps1" ]; then
	fail "$CASE: a .ps1 with no counterpart in the tracked tree survived staging"
else
	pass "$CASE: the orphaned .ps1 was pruned"
fi
if [ -f "$SBSHARE/Set-TsAllowListMatrix.Tests.ps1" ]; then
	fail "$CASE: a pre-existing *.Tests.ps1 survived staging onto the redirected drive"
else
	pass "$CASE: a pre-existing *.Tests.ps1 was pruned, not merely never copied"
fi
if [ -f "$SBSHARE/tsallowlist-probe-out.txt" ] && [ -f "$SBSHARE/readback.done" ]; then
	pass "$CASE: host-written artefacts survived the prune"
else
	fail "$CASE: the prune deleted host-written artefacts -- its scope is too wide"
fi
if [ -f "$SBSHARE/tsallowlist-probe.ps1" ]; then
	pass "$CASE: the share was re-filled from the tracked tree after the prune"
else
	fail "$CASE: the prune ran but staging did not re-fill the share"
fi

# -- 19. the full-path twins launch outside the Enforce window (jobs-twins lane) -------------
# stage.env/logoff.env use the `||alias` RAIL form, which resolves only while the TS
# allow-list matrix's Enforce step has a publication for it; on the restored host (the
# default state this sandbox models) it comes back RAIL_EXEC_E_FILE_NOT_FOUND. stage-path.env
# and logoff-path.env are the full-path twins that work in both states -- see owner ruling
# 2026-09-15 00:04 JST, option (b). This pins both twins through the real
# run-scenario.sh/relay.command path and checks the RUNTIME job.env they leave behind, not the
# tracked template, so a future template edit that breaks the copy is caught here too.
#
# The check is on the EFFECTIVE PROGRAM value, not on how many lines merely match the grammar
# (gate r1 I-1): relay.command sources job.env in a subshell, so if a second `PROGRAM=` line
# ever appeared, the LAST assignment would win at launch time regardless of what the first one
# said. `nlines` catches a second line outright; sourcing the file the same way relay.command
# does and matching the grammar against the resulting value catches it even if some other
# mutation kept the count at one.
begin scenario-standalone-path 'the full-path twins launch and leave a full-path, single-assignment PROGRAM= in the runtime job.env'
for tmpl in stage-path logoff-path; do
	rm -rf "$SBRUNTIME"
	: > "$LABTEST_TRACE"
	OUT="$SB/out-$CASE-$tmpl.txt"
	HOME="$SB/home" PATH="$SB/bin:$PATH" bash "$SBLAB/run-scenario.sh" relay "$tmpl" > "$OUT" 2>&1
	RC=$?
	if [ "$RC" -eq 0 ]; then
		pass "$CASE: relay $tmpl exits 0"
	else
		fail "$CASE: relay $tmpl exited $RC (output: $OUT)"
	fi
	if grep -cFx "relay:$tmpl" "$LABTEST_TRACE" >/dev/null 2>&1; then
		pass "$CASE: launch trace shows relay:$tmpl"
	else
		fail "$CASE: expected relay:$tmpl in the trace; trace was: $(tr '\n' ' ' < "$LABTEST_TRACE")"
	fi
	rt_nlines=0
	rt_effective=''
	if [ -f "$SBRUNTIME/job.env" ]; then
		rt_nlines="$(grep -c '^PROGRAM=' "$SBRUNTIME/job.env")"
		# shellcheck source=/dev/null
		rt_effective="$( . "$SBRUNTIME/job.env" >/dev/null 2>&1; printf '%s' "${PROGRAM:-}" )"
	fi
	# No grep -q on a pipe: under pipefail it can exit early and SIGPIPE the left side, flipping the verdict.
	if [ "$rt_nlines" -eq 1 ] && printf '%s' "$rt_effective" | grep -E '^C:\\.*[^\\]\.exe$' >/dev/null; then
		pass "$CASE: $tmpl's runtime job.env has exactly one PROGRAM= line and its effective value (sourced the way relay.command reads it) is a full Windows .exe path"
	else
		fail "$CASE: $tmpl's runtime job.env -- $rt_nlines PROGRAM= line(s) (want 1), effective PROGRAM='$rt_effective' (checked the copy, not the template)"
	fi
done

# -- 20. the Enforce-window note is harmless to the copier ------------------------------------
# jobs/stage.env and jobs/logoff.env each gained a leading `#` comment line pointing at their
# full-path twin (see jobs-fullpath-pin below). run-scenario.sh's relay mode never parses
# job.env -- it is a plain `cp` -- so this case proves the comment does not upset THAT path.
# It does NOT prove anything about relay.command's own `.` source step: relay.command is
# deliberately not copied into this sandbox (suite header, point 2), so the real proof that a
# `#` line survives being sourced is test-relay-offline.sh's case 5, which drives the real
# relay.command against every tracked jobs/*.env, comments included ("all 11 tracked
# jobs/*.env reach xfreerdp ...").
begin scenario-standalone-comment 'relay stage / relay logoff still copy cleanly with the new comment line'
for tmpl in stage logoff; do
	rm -rf "$SBRUNTIME"
	: > "$LABTEST_TRACE"
	OUT="$SB/out-$CASE-$tmpl.txt"
	HOME="$SB/home" PATH="$SB/bin:$PATH" bash "$SBLAB/run-scenario.sh" relay "$tmpl" > "$OUT" 2>&1
	RC=$?
	if [ "$RC" -eq 0 ]; then
		pass "$CASE: relay $tmpl exits 0 with its comment line in place"
	else
		fail "$CASE: relay $tmpl exited $RC (output: $OUT)"
	fi
	if grep -cFx "relay:$tmpl" "$LABTEST_TRACE" >/dev/null 2>&1; then
		pass "$CASE: launch trace shows relay:$tmpl (comment did not confuse the copier or the shim)"
	else
		fail "$CASE: expected relay:$tmpl in the trace; trace was: $(tr '\n' ' ' < "$LABTEST_TRACE")"
	fi
done

# -- 21. source pin: every *-path.env twin, every alias job is paired or allow-listed --------
# Guards the future (jobs-twins brief, deliverable 5 case B): a new `||alias` job added to
# jobs/ later must either ship its own <name>-path.env twin or be added to the explicit
# allow-list below, or this case fails. The allow-list is the Enforce-window matrix's own
# alias-only jobs (out of scope for this lane, per the brief). Every name on it must also be
# an existing alias job with no -path.env twin: a job that gains a twin (as readback did with
# readback-path.env) is paired by the first branch below and its allow-list entry is dead, so
# the last loop of this case fails on such an entry, and on a name with no alias job, instead of
# letting the list keep names nothing needs. Default-deny only -- no filename
# exemptions (gate r1 I-2): a file with no PROGRAM= line simply never matches the `||` check
# below and is skipped by that, not by a separate carve-out. Runs against $LAB/jobs directly --
# these files are never mutated by any case in this suite (only $SBLAB/jobs and $SBRUNTIME
# are), so a plain read of the tracked tree is exactly what a "source pin" is for.
begin jobs-fullpath-pin 'every jobs/*-path.env has one single-assignment full-path PROGRAM=; every alias job is paired or allow-listed'
ENFORCE_WINDOW_ONLY='host-agent-tests matrix-verify regprobe'
path_count=0
for f in "$LAB"/jobs/*-path.env; do
	[ -f "$f" ] || continue
	path_count=$((path_count + 1))
	nlines="$(grep -c '^PROGRAM=' "$f")"
	# shellcheck source=/dev/null
	v="$( . "$f" >/dev/null 2>&1; printf '%s' "${PROGRAM:-}" )"
	if [ "$nlines" -eq 1 ] && printf '%s' "$v" | grep -E '^C:\\.*[^\\]\.exe$' >/dev/null; then
		pass "$CASE: $(basename "$f") has exactly one PROGRAM= line and its effective value is a full Windows .exe path"
	else
		fail "$CASE: $(basename "$f") -- $nlines PROGRAM= line(s) (want 1), effective PROGRAM='$v'"
	fi
done
# Floor assertion (gate r1 m-3): with both twins gone the glob above stays a literal string and
# the loop silently does nothing, which without this would read as "0 failures" rather than
# naming the real problem.
if [ "$path_count" -ge 2 ]; then
	pass "$CASE: $path_count *-path.env twin(s) found"
else
	fail "$CASE: only $path_count *-path.env file(s) found under jobs/ (want >=2) -- jobs/ shrank or lost its twins"
fi
for f in "$LAB"/jobs/*.env; do
	base="$(basename "$f" .env)"
	case "$base" in *-path) continue ;; esac
	if ! grep -qE "^PROGRAM='\\|\\|" "$f"; then
		continue
	fi
	allowed=0
	for a in $ENFORCE_WINDOW_ONLY; do
		[ "$a" = "$base" ] && allowed=1 && break
	done
	if [ -f "$LAB/jobs/$base-path.env" ]; then
		pass "$CASE: alias job $base is paired with $base-path.env"
	elif [ "$allowed" -eq 1 ]; then
		pass "$CASE: alias job $base is Enforce-window allow-listed"
	else
		fail "$CASE: alias job $base has neither a $base-path.env twin nor an Enforce-window allow-list entry"
	fi
done
# No name appears twice in the allow-list (a repeated entry would pass both loops below twice
# and read as two live entries).
dup_names=""
seen_names=" "
for a in $ENFORCE_WINDOW_ONLY; do
	case "$seen_names" in
	*" $a "*) dup_names="$dup_names $a" ;;
	*) seen_names="$seen_names$a " ;;
	esac
done
if [ -z "$dup_names" ]; then
	pass "$CASE: the Enforce-window allow-list names no job twice"
else
	fail "$CASE: the Enforce-window allow-list names a job more than once:$dup_names -- remove the repeated entries from ENFORCE_WINDOW_ONLY"
fi
# Every allow-list entry must be live: an existing alias job (PROGRAM='||...') with no
# <name>-path.env twin. Each violation names the entry and which condition it breaks.
for a in $ENFORCE_WINDOW_ONLY; do
	if [ -f "$LAB/jobs/$a.env" ] && grep -qE "^PROGRAM='\\|\\|" "$LAB/jobs/$a.env"; then
		pass "$CASE: allow-list entry $a is an existing alias job"
	else
		fail "$CASE: allow-list entry $a has no alias job jobs/$a.env with a PROGRAM='||...' line -- remove it from ENFORCE_WINDOW_ONLY"
	fi
	if [ ! -f "$LAB/jobs/$a-path.env" ]; then
		pass "$CASE: allow-list entry $a has no $a-path.env twin"
	else
		fail "$CASE: allow-list entry $a has a twin jobs/$a-path.env, so the entry is dead -- remove it from ENFORCE_WINDOW_ONLY"
	fi
done

# ------------------------------------------------------------------------------------------

# Every case must have started: begin() counts them, and counts apart the ones whose slug ends in
# -mutant (the mutation proofs), because a case block that is deleted, or that sits behind a
# branch that is never taken, would otherwise leave the PASS line below claiming a case count the
# run never reached. The two expected numbers are written here once and the total is their sum;
# the PASS line prints the counted numbers, which the two checks hold to them. A mutation proof
# whose slug does not end in -mutant is counted as a pin, and the check then reports the mutation
# proofs one short. The count sees begin() calls only: a case whose body is emptied after begin(),
# and a hard-set counter, pass unnoticed. Deleting a check_count call, or the self-test, also
# passes unnoticed. An early top-level `exit 0` after a begin() (the summary and this check never
# run) no longer does: the EXIT trap reads TEST_COMPLETED, which is set just after the two checks
# below.
# check_count is tried on made-up numbers first: an equal count must print nothing and
# leave FAILURES as it is, a short or an extra one must add one to it; each try runs in a command
# substitution, so this run's counters stay untouched.
EXPECTED_PINS=27
EXPECTED_MUTANTS=3
EXPECTED_CASES=$((EXPECTED_PINS + EXPECTED_MUTANTS))
if [ "$(check_count x 30 30 h; echo "$FAILURES")" != "$FAILURES" ] || [ "$(check_count x 29 30 h > /dev/null; echo "$FAILURES")" -ne $((FAILURES + 1)) ] || [ "$(check_count x 31 30 h > /dev/null; echo "$FAILURES")" -ne $((FAILURES + 1)) ]; then
	fail "count self-test: check_count must stay silent on an equal count and record a failure on a short or an extra one"
fi
check_count 'cases began' "$CASES_RUN" "$EXPECTED_CASES" 'a case block is missing, duplicated, or was never reached'
check_count 'mutation proofs began' "$MUTANTS_RUN" "$EXPECTED_MUTANTS" 'a mutation proof is missing or duplicated, or a case gained or lost the -mutant slug ending'
# The two count checks above come first: the sentinel is set only once they have run.
TEST_COMPLETED=1

printf '\n'
printf -- '---------------------------------------------------------------------\n'
if [ "$FAILURES" -eq 0 ]; then
	printf 'OFFLINE GUARD TEST: PASS -- %s assertions, %s cases (%s pins + %s mutation proofs)\n' "$PASSES" "$CASES_RUN" "$((CASES_RUN - MUTANTS_RUN))" "$MUTANTS_RUN"
	exit 0
fi
printf 'OFFLINE GUARD TEST: FAIL -- %s failed, %s passed\n' "$FAILURES" "$PASSES"
exit 1
