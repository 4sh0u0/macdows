#!/usr/bin/env bash
# test-window-smoke-pins.sh: source pins on Tools/window-smoke/main.swift for the extra apps'
# single bounded ClientExecute retry (tool m-3; F r2a 2026-09-06 and checkpoint run 1a 2026-09-09
# both sent `[extra-apps] ClientExecute sent: notepad` and never saw a notepad window, which made
# the whole run invalid under the checkpoint pre-registration (v5) and cost a manual rerun).
#
# Why a shell suite and not a test target (gate r1-A m-7): the repo's existing pins on this file
# live in App/MacdowsAppTests/*PinTests.swift, which need a built app target and cannot run in
# Tier 1. These are pure text pins over one source file -- no toolchain, no FreeRDP prefix, no
# binary -- so they run everywhere, in the same "SOURCE PINS always run" shape as
# Scripts/test-rail-probe-plan.sh.
#
# CALL-SHAPE pins only. Per project memory ("source pins must match call shapes, not names") a
# bare name count also counts doc comments and prose, so every pin below anchors on an opening
# parenthesis or on a string interpolation. What they hold together, structurally:
#   * ClientExecute leaves this harness from exactly TWO call sites (the launch loop and the one
#     bounded retry) -- a third is a send path that bypasses the attempt counter;
#   * each of the four log lines a record reads (`RETRY attempt=`, `attempts=/retried=`,
#     `DIAG: retry fired`, `retry-outcome=`) has its text BUILT in exactly one place and PRINTED
#     from exactly one place;
#   * the decision is one pure function with one live caller;
#   * the things this lane promised not to touch are still untouched (rasterScale byte-identical,
#     the hard multi-window gate not relaxed, the pre-exec window-id set captured once).
#
# Usage: test-window-smoke-pins.sh [path to main.swift]   (default: the tracked one; pass an older
# copy -- e.g. `git show <rev>:Tools/window-smoke/main.swift` -- to confirm the pins go red on it.)
set -euo pipefail
# Guard only, nothing to clean up: an EXIT trap that reads status 0 before the completion
# sentinel below is set prints an error and turns that status into 1; after a signal the shell
# still ends with the signal's status.
TEST_COMPLETED=0
guard_on_exit() {
	local status=$?
	if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
		status=1
		echo "test-window-smoke-pins: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
	fi
	exit "$status"
}
trap guard_on_exit EXIT
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SRC="${1:-$REPO_ROOT/Tools/window-smoke/main.swift}"
FAILURES=0
# Every pin() call below is counted; the total must equal EXPECTED_PINS, so a deleted pin or a loop
# that never ran is red rather than silently green. Bump it when a pin is deliberately added or
# removed.
PINS=0
EXPECTED_PINS=167

if [ ! -f "$SRC" ]; then
	printf 'FAIL  %-52s %s\n' "source present" "no such file: $SRC"
	exit 1
fi

pin() { # pin <expected> <actual> <name>
	PINS=$((PINS + 1))
	if [ "$1" = "$2" ]; then
		printf 'PASS  %-52s %s\n' "$3" "expected=$1 got=$2"
	else
		printf 'FAIL  %-52s %s\n' "$3" "expected=$1 got=$2"
		FAILURES=$((FAILURES + 1))
	fi
}

# Comment lines never count. This suite caught itself on that once: a `///` doc bullet that NAMES
# the `session.executeProgram(` call shape made the "two send paths" pin read 3 (project memory:
# "source pins must match call shapes, not names" -- a doc comment carrying the shape counts too).
# Anchored at line start, so a legal `let u = "https://..."` is not filtered; two known blind
# spots, neither of which affects the pins below: a trailing comment on a code line still counts,
# and a multi-line string literal whose line starts with `//` would be filtered out.
code_only() { grep -vE '^[[:space:]]*(//|\*)' "$SRC"; }
# Same filter, keeping the file's own line numbers (for ORDER pins).
code_only_n() { grep -nE '' "$SRC" | grep -vE '^[0-9]+:[[:space:]]*(//|\*)'; }
BRIDGE_SRC="$REPO_ROOT/Tools/bridge-smoke/main.mm"
BRIDGE_SHIM="$REPO_ROOT/Tools/bridge-smoke/GateShim.swift"

echo "== send paths (always) =="
# 1. ClientExecute leaves this harness from exactly TWO call sites -- the t>=6s launch loop and
#    the single bounded retry. A third site is a send path that bypasses the attempt counter.
pin 2 "$(code_only | grep -cE 'session\.executeProgram\(' || true)" "executeProgram call sites (launch + retry)"

echo "== the decision, as one pure function with one live caller =="
pin 1 "$(code_only | grep -cE 'static func programsToResend\(' || true)" "programsToResend definition"
# The self-test calls programsToResend with literals; only the LIVE caller feeds it this run's own
# answer bookkeeping, so that argument shape is what identifies it.
pin 1 "$(code_only | grep -cE 'answered: execAnsweredPrograms' || true)" "one live programsToResend caller"
# gate r1-A I-2: the "everything answered but the count is short -> resend them all" fallback is
# gone. It was the only path that could duplicate an already-launched program.
pin 0 "$(code_only | grep -cE 'unanswered\.isEmpty \? all' || true)" "no all-answered resend-everything fallback"
pin 1 "$(code_only | grep -cE 'unanswered\.filter \{ !failed\.contains\(' || true)" "a rejected path is never resent"
pin 1 "$(code_only | grep -cE 'private func runExtraAppsRetry\(' || true)" "runExtraAppsRetry definition"
pin 1 "$(code_only | grep -cE '[^.]runExtraAppsRetry\(session: session, elapsed: elapsed\)' || true)" "runExtraAppsRetry driven from tick once"
# gate r1-A I-1: the count the retry ACTS on and the count its DIAG line REPORTS must be the same
# measurement, taken once at the decision moment -- a second call would print a number the
# decision never saw.
pin 1 "$(code_only | grep -cE 'let observedAtRetry = newExtraAppContentWindowCount\(\)' || true)" "the retry measures once and reuses it"
# ... and the whole harness reads that measure exactly twice: once when the retry decides, once at
# finish for the outcome line. A third read is a number printed that no decision was taken on.
pin 2 "$(code_only | grep -cE '(= |: )newExtraAppContentWindowCount\(\)' || true)" "the live measure is read twice: decision, finish"

echo "== the four lines a record reads: built once, printed once =="
# `RETRY attempt=2 program=<p>` and `attempts=<n> retried=<0|1>` are the shapes the T3 task book
# fixed; `DIAG: retry fired ...` and `retry-outcome=...` are gate r1-A I-1's additions, which let a
# record tell "no window at all" from "a window that was merely slow" without guessing.
pin 1 "$(code_only | grep -cE 'RETRY attempt=\\\(' || true)" "RETRY text built in one place"
pin 1 "$(code_only | grep -cE 'static func retryLine\(' || true)" "retryLine definition"
pin 1 "$(code_only | grep -cE 'print\(ExtraAppsRetry\.retryLine\(' || true)" "retryLine printed from one site"
pin 1 "$(code_only | grep -cE 'attempts=\\\(attempts\)' || true)" "summary text built in one place"
pin 1 "$(code_only | grep -cE 'static func summaryLine\(' || true)" "summaryLine definition"
pin 1 "$(code_only | grep -cE 'print\(ExtraAppsRetry\.summaryLine\(' || true)" "summaryLine printed from one site"
pin 1 "$(code_only | grep -cE 'DIAG: retry fired at t=\\\(' || true)" "retry DIAG text built in one place"
pin 1 "$(code_only | grep -cE 'static func diagLine\(' || true)" "diagLine definition"
pin 1 "$(code_only | grep -cE 'print\(ExtraAppsRetry\.diagLine\(' || true)" "diagLine printed from one site"
pin 1 "$(code_only | grep -cE 'retry-outcome=\\\(' || true)" "retry-outcome text built in one place"
pin 1 "$(code_only | grep -cE 'static func outcomeLine\(' || true)" "outcomeLine definition"
pin 1 "$(code_only | grep -cE 'print\(ExtraAppsRetry\.outcomeLine\(' || true)" "outcomeLine printed from one site"
# ... and it compares against the count the RETRY decided on. Feeding it a fresh finish-time
# measure would make the line say "none" on every run, unfailably.
pin 1 "$(code_only | grep -cE 'observedAtRetry: extraAppsObservedAtRetry' || true)" "outcome measured against the retry-time baseline"
# The DIAG line rides the channel the F r2a record already reads; the gate's own short-count line
# on that channel stays exactly where it was.
pin 1 "$(code_only | grep -cE 'DIAG: fewer new non-About content windows' || true)" "the gate's own DIAG line untouched"

echo "== the knob (default ON, and only the literal \"0\" disables it) =="
pin 1 "$(code_only | grep -cE 'WINDOW_SMOKE_EXTRA_APPS_RETRY"\] != "0"' || true)" "retry knob read once, default-on"
pin 0 "$(code_only | grep -cE 'WINDOW_SMOKE_EXTRA_APPS_RETRY"\] == "1"' || true)" "retry knob is not opt-in"

echo "== untouched by this lane =="
# windowIdsBeforeExtraApps is captured ONCE, at the launch -- a retry that recaptured it would
# disqualify a window the first attempt did produce.
pin 1 "$(code_only | grep -cE 'windowIdsBeforeExtraApps = Set\(' || true)" "pre-exec id set captured once"
# Task book: not one byte of rasterScale. Holds "these lines changed", not "nothing near them
# changed" -- the independent check is a diff against the merge base.
# It covers every line of main.swift that contains that word, comment lines included and nothing
# stripped, so adding or rewording a comment that mentions it turns this red too. After a
# deliberate edit, get the new value by running this from the repo root and paste it below:
#   grep 'rasterScale' Tools/window-smoke/main.swift | shasum -a 256 | cut -c1-16
# Re-freeze in the same commit as that edit. Add a "RE-FROZEN by <change>: <why>" note here, as
# the RE-FROZEN paragraphs in App/MacdowsAppTests/AppDelegateAutolaunchPinTests.swift do, and
# reword the message text on the pin line below: it names the commit of the previous freeze.
pin e1ef86b57fc2f275 "$(grep 'rasterScale' "$SRC" | shasum -a 256 | cut -c1-16)" "rasterScale lines byte-identical to d99aed8"
# The retry does not relax the verdict: a still-short count after it is the same hard failure.
pin 1 "$(code_only | grep -cE 'newContentIds\.count >= extraApps\.count,' || true)" "the hard multi-window gate still there"

echo "== O-A edge profile: opt-in, one sampler, one printer (WINDOW_SMOKE_EDGE_PROFILE) =="
# ADR-0018 §5.1 增补 2026-09-10 14:27 item (1). The whole diagnostic is measurement-only, so what
# has to hold is NEGATIVE as much as positive: with the knob unset nothing is sampled, nothing is
# printed, and RemoteWindow.edgeProfileSample(currentMapped:) is never entered. That is structural
# knob is opt-in, the sampler's FIRST statement is the guard, and every read and every print lives
# inside that one guarded function.
pin 1 "$(code_only | grep -cE 'WINDOW_SMOKE_EDGE_PROFILE"\] == "1"' || true)" "edge knob read once, opt-in"
pin 0 "$(code_only | grep -cE 'WINDOW_SMOKE_EDGE_PROFILE"\] != "0"' || true)" "edge knob is not default-on"
pin 1 "$(code_only | grep -cE 'private func sampleEdgeProfiles\(' || true)" "sampleEdgeProfiles definition"
pin 1 "$(code_only | grep -cE 'guard edgeProfileEnabled else \{ return \}' || true)" "the knob guard, once"
# The guard is the FIRST statement of the sampler: a guard placed after the loop would still pin
# above while sampling every window. Checked positionally, not by counting.
# KNOWN BRITTLENESS (gate O-A r1 m-5): `grep -A1` reads the line that physically follows the
# signature, so wrapping the signature onto two lines turns this pin red against code that is
# perfectly correct. Fail-safe, and stated here so the next reader fixes the pin rather than
# doubting the guard.
pin 1 "$(code_only | grep -A1 -E 'private func sampleEdgeProfiles\(' | grep -cE 'guard edgeProfileEnabled else \{ return \}' || true)" "the guard is the sampler's first line"
# Exactly three CALL SHAPES: the definition and its two callers (first frame, finish). Anchored on
# `(registry:` rather than on the bare name (gate O-A r1 m-6, and the project's own rule that a
# name count also counts prose): `code_only` only drops lines that START with a comment marker, so
# a trailing comment naming the function would otherwise pollute the count.
pin 3 "$(code_only | grep -cE 'sampleEdgeProfiles\(registry: ' || true)" "sampleEdgeProfiles: definition + two callers"
pin 1 "$(code_only | grep -cE 'sampleEdgeProfiles\(registry: registry, at: \.firstFrame\)' || true)" "first-frame sample driven once"
pin 1 "$(code_only | grep -cE 'sampleEdgeProfiles\(registry: registry, at: \.finish\)' || true)" "finish sample driven once"
# The diagnostic is reached from exactly one place in the whole harness ...
pin 1 "$(code_only | grep -cE 'registry\.edgeBorderProfile\(windowId:' || true)" "one registry.edgeBorderProfile call site"
# ... its text is built in one place. DELIBERATE PIN CHANGE, O-A finish 2026-09-15 (E-D (e3)): the
# builder used to take `profile: RemoteWindow.EdgeBorderProfile?` and now takes
# `sample: RemoteWindow.EdgeProfileSample?` -- a sum type, so "this surface is stale" and "here are
# the profile numbers" cannot be stated at the same time (the numbers would be about the older
# surface, which is exactly what the 2026-09-15 finish line read like). Same pin, same property,
# new call shape; a builder that went back to taking a bare optional profile goes red here.
pin 1 "$(code_only | grep -cE 'windowId: UInt32, sample: RemoteWindow\.EdgeProfileSample\?, hasDisplayedContent: Bool,' || true)" "EdgeProfile.line definition"
# Three shapes, TWO builders: the profiled line, and the one `unavailable=` grammar all three
# reasons share (no-displayed-surface / surface-not-readable / stale-surface, the last one with a
# detail between the token and `visible=`). Still 2 -- a third `[edge] id=` site would be a shape
# no pin below governs.
pin 2 "$(code_only | grep -cE '\[edge\] id=\\\(windowId\)' || true)" "[edge] text built in one place (profile + unavailable)"
pin 1 "$(code_only | grep -cE 'private static func unavailableLine\(' || true)" "one unavailable= grammar"
# ... and printed from one place. A second print site is a line no pin above governs.
pin 1 "$(code_only | grep -cE 'print\(EdgeProfile\.line\(' || true)" "[edge] printed from one site"
# One first-frame sample per window per run (a 60fps stream would otherwise print per frame).
pin 1 "$(code_only | grep -cE 'edgeProfileFirstFrameSampled\.insert\(' || true)" "first-frame sample deduped once per window"
# ... and one -- at most one -- "nothing displayed yet" line per window in that same phase, from a
# SECOND set: inserting into the set above would cost that window its real first-frame sample.
pin 1 "$(code_only | grep -cE 'edgeProfileFirstFrameUnavailable\.insert\(' || true)" "the unavailable first-frame line deduped separately"
# THIRD set, same reasoning one more time (gate r1 I-1). `stale-surface` is a transient state -- a
# window sitting between a `.surfaceMapped` and the frame behind it -- and the first-frame sample
# fires once per drain batch that saw ANY window's frame, so a window under study can be caught
# stale by a batch that was about somebody else. Routing that line into the `sampled` set would
# spend the window's single profiled first-frame slot on it and cost the run its first-frame
# baseline for the whole run; a third set keeps the window eligible. Ceiling: three lines per
# window per first-frame phase, each state at most once.
pin 1 "$(code_only | grep -cE 'edgeProfileFirstFrameStale\.insert\(' || true)" "the stale first-frame line deduped separately"
# The sample is fetched ONCE, above the dedupe, because the dedupe now keys on its SHAPE; a second
# fetch inside the branches could observe a different state than the line eventually printed.
pin 1 "$(code_only | grep -cE 'let sample = registry\.edgeBorderProfile\(windowId: snapshot\.windowId\)' || true)" "the sample is read once, before the dedupe"
# THE NEGATIVE PIN THAT MATTERS (gate O-A r1 B-1). No content filter on the sampler's loop: every
# window in the registry gets a line, and one that has displayed nothing says so. A `where` clause
# here would silently drop exactly the window this diagnostic exists to report (C-2' run 2's About
# held `layer.contents == nil` for its whole run) while the other windows kept the knob looking
# alive.
# Scoped to the sampler's own body: `sampleF1BackingVsMapped` above KEEPS its `where` clause and
# is right to (it pairs a presented frame with a mapped size and has nothing to say without one),
# so a file-wide count of that clause is 1 and always will be. `-A25` covers the FIRST HALF of this
# function -- the body is 49 lines in the comment-filtered stream since ADR-0018 §5.2 (2)b added the
# [gfx-queue] print and the period/overflow rows (gate r1 m-2; it was 25-ish when this was written)
# -- and the `for snapshot` loop it guards sits at +6, well inside. It still stops short of the next
# function, so a `where` clause reintroduced on that loop is caught; a body that grew past the
# window relaxes this pin rather than breaking it, which is why the positive loop-shape pin below is
# the one that actually holds the line.
pin 0 "$(code_only | grep -A25 -E 'private func sampleEdgeProfiles\(registry: ' | grep -cE 'where snapshot\.hasDisplayedContent' || true)" "no content filter inside the edge sampler"
# The loop shape itself: every snapshot, sorted, and the line ENDS at the opening brace -- a
# `where` clause of any kind would have to sit between the two and would break this pin.
# shellcheck disable=SC2016  # `$0`/`$1` are Swift closure parameters inside the ERE, not shell
pin 1 "$(code_only | grep -cE 'for snapshot in registry\.windowSnapshots\(\)\.sorted\(by: \{ \$0\.windowId < \$1\.windowId \}\) \{$' || true)" "the edge sampler iterates every window"
# The window's own displayed-content flag reaches the line builder as DATA (it picks the reason
# token), which is the shape that replaced the filter.
pin 1 "$(code_only | grep -cE 'hasDisplayedContent: snapshot\.hasDisplayedContent' || true)" "hasDisplayedContent is passed, not filtered on"
pin 1 "$(code_only | grep -cE 'hasDisplayedContent \? \.surfaceNotReadable : \.noDisplayedSurface' || true)" "the two unavailable reasons, decided in one place"
pin 1 "$(code_only | grep -cE 'case noDisplayedSurface = "no-displayed-surface"' || true)" "no-displayed-surface token"
pin 1 "$(code_only | grep -cE 'case surfaceNotReadable = "surface-not-readable"' || true)" "surface-not-readable token"
# O-A finish: the third reason, and the two mapped sizes it exists to name. `edge-mapped=` is the
# mapping the DISPLAYED surface was presented under, `current-mapped=` the one the registry holds
# now -- without both, a reader cannot tell which surface the missing profile would have been about.
pin 1 "$(code_only | grep -cE 'case staleSurface = "stale-surface"' || true)" "stale-surface token"
pin 1 "$(code_only | grep -cE 'edge-mapped=\\\(fmtSize\(edgeMapped\)\) current-mapped=\\\(fmtSize\(currentMapped\)\)' || true)" "both mapped sizes on the stale shape"
pin 1 "$(code_only | grep -cE 'visible=\\\(isVisible \? 1 : 0\)' || true)" "visible= on the unavailable shape"
# The inward scan (gate O-A r1 I-1) is on the line, in the same edge order as the ratios, and is
# built from the profile's own fields rather than re-derived here.
pin 1 "$(code_only | grep -cE 'firstDark=\\\(fmtOffset\(profile\.firstDarkRowFromTop\)\)' || true)" "firstDark= built from the profile"
pin 1 "$(code_only | grep -cE 'static func fmtOffset\(' || true)" "one absent-offset formatter"
# gate r1 m-2: the stale shape's two sizes are formatted BY `[f1]`'s own formatter, not by a second
# copy of its rule -- the doc comment sells character-for-character comparability with an `[f1]`
# line, and two copies of "integral as integer, otherwise %.3f" can drift apart silently.
pin 1 "$(code_only | grep -cE 'static func fmtSize\(' || true)" "one declared-size formatter"
pin 2 "$(code_only | grep -A4 -E 'static func fmtSize\(' | grep -cE 'F1BackingVsMapped\.Observation\.fmt\(' || true)" "fmtSize defers to the [f1] formatter"

echo "== O-A finish: the present counter (WINDOW_SMOKE_EDGE_PROFILE) =="
# `[edge-presents]` is what tells "the server published no frame for the newer mapping" from "it
# did and this client is behind" -- the question the 2026-09-15 record could not answer. Same
# one-place-built / one-place-printed shape as `[edge]` itself, and read through the registry's
# read-only forwarder rather than counted here (a harness-side counter would count what the
# harness saw, not what the window presented).
pin 1 "$(code_only | grep -cE 'static func presentsLine\(windowId: UInt32, count: Int, at phase: Phase\)' || true)" "presentsLine definition"
pin 1 "$(code_only | grep -cE '\[edge-presents\] id=\\\(windowId\)' || true)" "[edge-presents] text built in one place"
pin 1 "$(code_only | grep -cE 'print\(EdgeProfile\.presentsLine\(' || true)" "[edge-presents] printed from one site"
pin 1 "$(code_only | grep -cE 'registry\.presentCount\(windowId:' || true)" "one registry.presentCount call site"

echo "== ADR-0018 §5.2 (2): the per-surface [gfx-frames] rows (WINDOW_SMOKE_EDGE_PROFILE) =="
# The row is the lane's whole product and it is MEASUREMENT ONLY, so the same
# one-place-built / one-place-printed / inside-the-knob-guard shape the [edge] lines already
# have applies here too. `code_only` drops comment lines, so each pin anchors on a call shape
# or on a string interpolation rather than on a name (project memory: a doc comment naming a
# shape counts too).
pin 1 "$(code_only | grep -cE 'static func framesLine\(row: RemoteWindowRegistry\.GfxFrameRow, at phase: Phase\)' || true)" "framesLine definition"
# One builder for BOTH shapes -- a window's own surface and the `id=none` orphan. A second
# `[gfx-frames]` site would be a grammar no pin governs, and the orphan shape's `id=none` comes
# from the row itself rather than from a second format string.
pin 1 "$(code_only | grep -cE '\[gfx-frames\] id=\\\(row\.windowId' || true)" "[gfx-frames] text built in one place"
# shellcheck disable=SC2016  # `$0` is a Swift closure parameter inside the ERE, not shell
pin 1 "$(code_only | grep -cE 'row\.windowId\.map \{ String\(\$0\) \} \?\? "none"' || true)" "the orphan id token comes from the row, not a second shape"
# Printed from exactly the two loops below, both inside the sampler.
pin 2 "$(code_only | grep -cE 'print\(EdgeProfile\.framesLine\(row: row, at: phase\)\)' || true)" "[gfx-frames] printed from the two row loops"
pin 1 "$(code_only | grep -cE 'for row in registry\.gfxFrameRows\(windowId: snapshot\.windowId\)' || true)" "per-window rows read once, per window"
pin 1 "$(code_only | grep -cE 'for row in registry\.gfxFrameOrphanRows\(\)' || true)" "orphan rows read once"
# The orphan pass is finish-only: at first-frame the mapping set is still filling, so a surface
# mapped a moment later would be printed as orphaned and then contradicted by the finish pass.
# Checked positionally (same known brittleness as the guard pin above: a reflowed `if` makes
# this red against correct code, which is the fail-safe direction).
pin 1 "$(code_only | grep -A1 -E 'if phase == \.finish \{' | grep -cE 'for row in registry\.gfxFrameOrphanRows\(\)' || true)" "the orphan rows are finish-only"
# THE KNOB PIN THAT MATTERS: with WINDOW_SMOKE_EDGE_PROFILE unset the registry must not be
# asked for a single row. Both readers exist exactly twice in the whole file -- once each -- and
# both of those live inside `sampleEdgeProfiles`, whose first statement is the knob guard
# (pinned above). `-A49` is that function's body EXACTLY in the comment-filtered stream (measured:
# the body runs +0..+49, the last line being its closing brace; it was 38 before ADR-0018 §5.2 (2)b
# added the [gfx-queue] print, the period-row loop and the overflow line -- gate r1 m-1 asked for
# the span to match the body rather than overshoot into the next function, which is what this is).
# A body that outgrows it makes this pin red rather than silently permissive.
pin 2 "$(code_only | grep -cE 'registry\.gfxFrame(Rows|OrphanRows)\(' || true)" "the two row readers, called from nowhere else"
pin 2 "$(code_only | grep -A49 -E 'private func sampleEdgeProfiles\(registry: ' | grep -cE 'registry\.gfxFrame(Rows|OrphanRows)\(' || true)" "both row readers sit inside the guarded sampler"
# The harness reports the registry's numbers and derives none of its own: a locally computed
# count would measure what this harness observed, not what the client did.
pin 0 "$(code_only | grep -cE '(gfxFrameCount|framesSeen|presentsSeen)[[:space:]]*\+= 1' || true)" "no harness-side frame counter"
# gate r1 I-1: the drain's generation filter is the last thing that can eat a published frame,
# and it sits BETWEEN `publishes=` and `ready=` -- both that it is on the line at all and that it
# is in that position (a key printed after `ready=` would read as a disposition of a delivered
# frame rather than as a reason one was never delivered).
# Two rows carry it since ADR-0018 §5.2 (2)b ([gfx-frames] and [gfx-period]), both from the row.
pin 2 "$(code_only | grep -cE 'stale=\\\(row\.stale\)' || true)" "stale= built from the row, on both row shapes"
pin 1 "$(code_only | grep -A2 -E 'publishes=\\\(row\.publishes\)' | grep -cE '\+ " stale=\\\(row\.stale\)"' || true)" "stale= sits between publishes= and ready="
# The declared size on the row is formatted by the same `[f1]` formatter the stale `[edge]`
# shape uses, so a mapped size can be compared with an `[f1]` line character for character.
# shellcheck disable=SC2016  # `$0` is a Swift closure parameter inside the ERE, not shell
pin 2 "$(code_only | grep -cE 'mapped=\\\(row\.mappedSize\.map \{ fmtSize\(\$0\) \} \?\? "n/a"\)' || true)" "both row shapes' mapped size use the [f1] formatter, or say n/a"

echo "== ADR-0018 §5.2 (2)b: the per-mapping-period [gfx-period] rows and [gfx-queue] =="
# Same one-place-built / one-place-printed / inside-the-knob-guard shape as the rows above. The
# grammar is this lane's whole product, and the KEY ORDER is part of it -- a record reads these
# columns positionally, so a key moved into the wrong slot is a silent misreading, not a diff.
pin 1 "$(code_only | grep -cE 'static func periodLine\(row: RemoteWindowRegistry\.GfxPeriodRow, at phase: Phase\)' || true)" "periodLine definition"
pin 1 "$(code_only | grep -cE '\[gfx-period\] id=\\\(row\.windowId\)' || true)" "[gfx-period] text built in one place"
# One shape only, unlike [gfx-frames]: a period row always belongs to a window (there is no
# id=none orphan period), so `id=` interpolates the row's own non-optional windowId.
pin 1 "$(code_only | grep -cE 'print\(EdgeProfile\.periodLine\(row: row, at: phase\)\)' || true)" "[gfx-period] printed from one site"
pin 1 "$(code_only | grep -cE 'for row in registry\.gfxPeriodRows\(windowId: snapshot\.windowId\)' || true)" "per-window period rows read once, per window"
pin 1 "$(code_only | grep -cE 'registry\.gfxPeriodRows\(' || true)" "the period reader, called from nowhere else"
pin 1 "$(code_only | grep -A49 -E 'private func sampleEdgeProfiles\(registry: ' | grep -cE 'registry\.gfxPeriodRows\(' || true)" "the period reader sits inside the guarded sampler"
# KEY ORDER, pinned positionally where a wrong slot would change the meaning rather than the text:
# `writes` is the bridge's accepted-write count and belongs between what was handed to the hook
# (dirty) and what left it (publishes) -- printed after `publishes` it would read as a disposition
# of a forwarded frame instead of the reason one never landed.
pin 1 "$(code_only | grep -cE 'updates=\\\(row\.updates\) dirty=\\\(row\.dirty\) writes=\\\(row\.writes\)' || true)" "writes= sits between dirty= and publishes="
# GRAMMAR v3 (lane fix/w3-remap-slot-erase): `refused` is the DECLINED half of `updates` and sits
# immediately after its partner `writes`, before `publishes` -- the pair partitions `updates`
# (`updates = writes + refused`), and since the fix a declined write is never published, so a
# `refused` printed after `publishes` would read as a disposition of a forwarded frame, which is
# precisely what it is not.
pin 1 "$(code_only | grep -cE 'writes=\\\(row\.writes\) refused=\\\(row\.refused\)' || true)" "refused= sits immediately after writes="
# ... and it belongs to the PERIOD row only: [gfx-frames] stays byte-identical, so exactly one
# interpolation of it exists in the whole harness.
pin 1 "$(code_only | grep -cE 'refused=\\\(row\.refused\)' || true)" "refused= is interpolated once -- [gfx-frames] did not gain it"
pin 1 "$(code_only | grep -cE 'publishes=\\\(row\.publishes\) stale=\\\(row\.stale\) ready=\\\(row\.ready\)' || true)" "publishes= stale= ready= keep their order"
# The six drop keys in the order a frame meets them, and `erased` last before the outcome.
pin 1 "$(code_only | grep -cE 'drop-nomap=\\\(row\.dropNoMap\) drop-nowindow=\\\(row\.dropNoWindow\)' || true)" "drop-nomap= then drop-nowindow="
pin 1 "$(code_only | grep -cE 'drop-noslot=\\\(row\.dropNoSlot\) drop-neverwritten=\\\(row\.dropNeverWritten\)' || true)" "drop-noslot= then drop-neverwritten="
pin 1 "$(code_only | grep -cE 'drop-leased=\\\(row\.dropLeased\) drop-generation=\\\(row\.dropGeneration\)' || true)" "drop-leased= then drop-generation="
pin 1 "$(code_only | grep -cE 'erased=\\\(row\.erased\) presents=\\\(row\.presents\)' || true)" "erased= sits last, before presents="
# [gfx-queue]: one builder, one print, once per phase. The dedupe set is what keeps the first-frame
# phase (which samples once per drain batch) from printing it dozens of times.
pin 1 "$(code_only | grep -cE 'static func queueLine\(dropped: UInt64, at phase: Phase\)' || true)" "queueLine definition"
pin 1 "$(code_only | grep -cE '\[gfx-queue\] dropped=\\\(dropped\) at=' || true)" "[gfx-queue] text built in one place"
pin 1 "$(code_only | grep -cE 'print\(EdgeProfile\.queueLine\(dropped: session\.droppedEventsCount, at: phase\)\)' || true)" "[gfx-queue] printed once, from the session counter"
pin 1 "$(code_only | grep -cE 'gfxQueueLinePhases\.insert\(phase\)' || true)" "the per-phase dedupe marks the phase exactly once"
pin 1 "$(code_only | grep -cE 'if let session, !gfxQueueLinePhases\.contains\(phase\)' || true)" "the [gfx-queue] print is guarded by that set"
# The harness reports the session's number and derives none of its own.
pin 0 "$(code_only | grep -cE '(queueDropped|droppedSeen)[[:space:]]*\+= 1' || true)" "no harness-side queue counter"
# [gfx-period-overflow] (gate r1 I-2): its own line, printed ONLY when the registry says periods
# were discarded -- an unconditional print would put a dropped=0 line under every window of every
# run, and the one case it exists to report would be lost in it.
pin 1 "$(code_only | grep -cE 'static func periodOverflowLine\(windowId: UInt32, dropped: Int, at phase: Phase\)' || true)" "periodOverflowLine definition"
pin 1 "$(code_only | grep -cE '\[gfx-period-overflow\] id=\\\(windowId\) dropped=\\\(dropped\) at=' || true)" "[gfx-period-overflow] text built in one place"
pin 1 "$(code_only | grep -cE 'print\(EdgeProfile\.periodOverflowLine\(' || true)" "[gfx-period-overflow] printed from one site"
pin 1 "$(code_only | grep -cE 'if periodsDropped > 0 \{' || true)" "the overflow line is printed only when something was dropped"
pin 1 "$(code_only | grep -cE 'registry\.gfxPeriodOverflowCount\(windowId: snapshot\.windowId\)' || true)" "the drop count comes from the registry, once per window"

echo "== ADR-0018 §5.2 增补二 item 2: WINDOW_SMOKE_MOVE_KEEP guards BOTH closes of the move target =="
# WHY THESE ARE SOURCE PINS AND NOT SELF-CHECKS. The knob's DECISION is a pure function and
# `WindowSmokeGateSelfTest.moveKeepKnobIsLiteralOneOnly` already holds it. What no offline check
# can hold is the other half -- that the two `SC_CLOSE` sites of the move/resize scenario actually
# consult it -- because both sit inside a live per-tick state machine that needs a session, a
# server and a real NSWindow. A run whose guard was dropped from either site looks identical to a
# correct one until the operator finds the window gone on the host, which is a day later and one
# batch wasted (the prereg gate's own reason for asking: the second site is reachable only at
# round > 1, i.e. exactly the runs nobody exercises by accident).
#
# The scenario sends SC_CLOSE to its locked target from exactly two places -- the round-end close
# and the "rounds stopped, no bounded offset" exit -- and each must be unreachable without first
# passing the guard.
pin 2 "$(code_only | grep -cE 'print\("\[move-resize\] sent SC_CLOSE' || true)" "the move target has exactly two close sites"
pin 2 "$(code_only | grep -cE 'if moveResizeKeepTargetOpen \{' || true)" "both close sites are guarded by the knob"
# POSITIONAL, and the numbers are measured: in the comment-filtered stream the guard's `if` sits
# exactly 6 lines above each `sent SC_CLOSE` print (guard, print, phase, return, closing brace,
# sendSysCommand). A guard DELETED from either site makes this read 1; a guard moved BELOW its
# close, or a third unguarded close, also makes it read 1. KNOWN BRITTLENESS, in the fail-safe
# direction and stated for the same reason the `-A1` pins above state theirs: reflowing either
# block makes this red against correct code, and the fix is to re-measure the span here rather
# than to doubt the guard.
pin 2 "$(code_only | grep -B6 -E 'print\("\[move-resize\] sent SC_CLOSE' | grep -cE 'if moveResizeKeepTargetOpen \{' || true)" "each close sits below its own guard"
# ... and each guard RETURNS before reaching the close (a guard that only printed would keep the
# close). `-A3` is the guard's whole body: print, phase, return.
pin 2 "$(code_only | grep -A3 -E 'if moveResizeKeepTargetOpen \{' | grep -cE 'return$' || true)" "each guard returns before the close"
# PER SITE (gate r1 m4). The two pins above are counts over ONE merged context stream: they say
# "2 guards appeared in 2 windows", not "each of the two named sites has one". The two close
# prints are textually DISTINCT -- the rounds-stopped exit carries ` (rounds stopped)` and the
# round-end one does not -- so each site can be anchored on its own text and asked for its own
# guard, its own kept-open print and its own return. What this buys over the merged pins: the
# merged ones stay green if one site grew a second guard while the other lost its only one
# (mutant D3's shape; it happened not to fit in a 6-line window, which was luck, not design),
# and they go red for a reason that does not name the site. The merged pins are KEPT: they also
# hold "exactly two close sites, exactly two guards", which no per-site pin says.
moveclose_ctx() { # moveclose_ctx <extended regex matching ONE close print>
	code_only | grep -B6 -E "$1"
}
ROUNDS_STOPPED='print\("\[move-resize\] sent SC_CLOSE to windowId=\\\(windowId\) \(rounds stopped\)"\)'
ROUND_END='print\("\[move-resize\] sent SC_CLOSE to windowId=\\\(windowId\)"\)'
pin 1 "$(code_only | grep -cE "$ROUNDS_STOPPED" || true)" "the rounds-stopped close print is one site"
pin 1 "$(code_only | grep -cE "$ROUND_END" || true)" "the round-end close print is one site"
for site in "rounds-stopped:$ROUNDS_STOPPED" "round-end:$ROUND_END"; do
	site_name="${site%%:*}"
	site_re="${site#*:}"
	pin 1 "$(moveclose_ctx "$site_re" | grep -cE 'if moveResizeKeepTargetOpen \{' || true)" "$site_name close: its own guard above it"
	pin 1 "$(moveclose_ctx "$site_re" | grep -cE 'print\(MoveResizeKeep\.keptOpenLine\)' || true)" "$site_name close: its own kept-open print"
	pin 1 "$(moveclose_ctx "$site_re" | grep -cE '^[[:space:]]*return$' || true)" "$site_name close: its guard returns"
done
# One line, built once, printed from both sites -- so a record of a kept-open run reads the same
# whichever exit the scenario took. Anchored on the assignment and on the call shape, never on the
# bare name (project memory: a doc comment naming the shape counts too; the self-check's own
# equality assertion carries the TEXT, which is why the text itself is not what is counted).
pin 1 "$(code_only | grep -cE 'static let keptOpenLine = "\[move-resize\] keep=1 target left open \(WINDOW_SMOKE_MOVE_KEEP\)"' || true)" "the kept-open line is built in one place"
pin 2 "$(code_only | grep -cE 'print\(MoveResizeKeep\.keptOpenLine\)' || true)" "the kept-open line is printed from the two guards"
pin 0 "$(code_only | grep -cE 'print\("\[move-resize\] keep=' || true)" "no site prints a second copy of that text"
# The decision is one pure function with one live binding, and the environment is read once.
pin 1 "$(code_only | grep -cE 'static func suppressesTargetClose\(' || true)" "suppressesTargetClose definition"
pin 1 "$(code_only | grep -cE 'let moveResizeKeepTargetOpen = MoveResizeKeep\.suppressesTargetClose\(' || true)" "one live binding of the knob"
pin 1 "$(code_only | grep -cE 'environment\["WINDOW_SMOKE_MOVE_KEEP"\]' || true)" "WINDOW_SMOKE_MOVE_KEEP is read once"

echo "== the pre-leg baseline RAIL geometry line (pre-registration gate r1 B1) =="
# The line syntax is FROZEN -- this lane's pre-registration quotes it verbatim -- so what is
# pinned is (i) that it is built in exactly one place, (ii) that it is printed from exactly one
# place, (iii) that the print sits between the target-id assignment and the first leg, and
# (iv) the field order/spelling inside the builder itself.
#
# WHY NOT A BARE "the literal appears once in main.swift": the same text also appears in the
# harness's own self-check assertions, deliberately -- that is what makes the frozen syntax
# checkable offline. Counting it file-wide would either be red on arrival or force the self-check
# to stop quoting the text. So the text pins below are scoped to the BUILDER's body, and the
# file-wide pins are on call shapes (project memory: source pins match call shapes, not names).
baseline_body() { awk '/func baselineLine\(forWindowId/{f=1} f{print} f && /^    \}$/{exit}' "$SRC"; }
pin 1 "$(code_only | grep -cE 'func baselineLine\(forWindowId' || true)" "the baseline line is built in one place"
pin 1 "$(code_only | grep -cE 'print\(latestRailSize\.baselineLine\(forWindowId: w\.windowId\)\)' || true)" "the baseline line is printed from one place"
pin 0 "$(code_only | grep -cE 'print\("\[move-resize\] baseline RAIL geometry' || true)" "no site prints a second copy of that text"
pin 1 "$(code_only | grep -cE 'self\.latestRailSize\.record\(' || true)" "the size table is written from one place"
pin 2 "$(baseline_body | grep -cE '\[move-resize\] baseline RAIL geometry: windowId=' || true)" "both branches use the frozen prefix"
pin 1 "$(baseline_body | grep -cE 'windowWidth=n/a windowHeight=n/a source=none' || true)" "the never-reported branch says n/a and source=none"
pin 1 "$(baseline_body | grep -cE 'source=last-order' || true)" "the reported branch says source=last-order"
pin 0 "$(baseline_body | grep -cE 'source=(unknown|stale|order)"' || true)" "source= takes no third value"
# ORDER, not just presence: printing BEFORE the assignment would name the previous target (or
# nothing), and printing after `startMoveLeg` would report a size the leg may already have
# changed. Both are single-line anchors, and each is pinned to occur exactly once first.
pin 1 "$(grep -cE '^[[:space:]]*moveResizeWindowId = w\.windowId$' "$SRC" || true)" "the target id is assigned at one site"
assign_ln="$(grep -nE '^[[:space:]]*moveResizeWindowId = w\.windowId$' "$SRC" | cut -d: -f1)"
baseline_ln="$(grep -nE 'print\(latestRailSize\.baselineLine\(forWindowId: w\.windowId\)\)' "$SRC" | cut -d: -f1)"
leg_ln="$(grep -nE 'startMoveLeg\(session: session, windowId: w\.windowId' "$SRC" | cut -d: -f1)"
pin yes "$([ -n "$assign_ln" ] && [ -n "$baseline_ln" ] && [ "$assign_ln" -lt "$baseline_ln" ] && echo yes || echo no)" "the baseline print is AFTER the id assignment"
pin yes "$([ -n "$leg_ln" ] && [ -n "$baseline_ln" ] && [ "$baseline_ln" -lt "$leg_ln" ] && echo yes || echo no)" "the baseline print is BEFORE the first leg"

echo "== ADR-0024 D-4 (W-b): the lab certificate pin, set once before -start, no nil fallback =="
# The bridge rejects every certificate unless `acceptedCertificateFingerprint` names it, so each
# harness assigns it from MACDOWS_LAB_PIN_SHA256 at exactly one site, before the session's first
# start, from a value that cannot be nil there (a missing / invalid key exits first). No assignment
# of nil, no `?? ` default and no optional-chained fallback may appear at that site.
pin 1 "$(code_only | grep -cE 'acceptedCertificateFingerprint = ' || true)" "window-smoke: one snapshot assignment"
pin 0 "$(code_only | grep -cE 'acceptedCertificateFingerprint = (nil|.*\?\?)' || true)" "window-smoke: no nil / ?? fallback at the site"
ws_assign_ln="$(code_only_n | grep -E 'acceptedCertificateFingerprint = ' | head -1 | cut -d: -f1 || true)"
ws_start_ln="$(code_only_n | grep -E 'newSession\.start\(\)' | head -1 | cut -d: -f1 || true)"
ws_new_ln="$(code_only_n | grep -E 'let newSession = CRSession\(' | head -1 | cut -d: -f1 || true)"
pin yes "$([ -n "$ws_assign_ln" ] && [ -n "$ws_start_ln" ] && [ -n "$ws_new_ln" ] && [ "$ws_new_ln" -lt "$ws_assign_ln" ] && [ "$ws_assign_ln" -lt "$ws_start_ln" ] && echo yes || echo no)" "window-smoke: assignment after CRSession(, before .start()"
pin 1 "$(code_only | grep -cE 'switch LabCertificatePin\.resolve\(EnvFile\.value\(forKey: LabCertificatePin\.key, in: fileEnv\)\)' || true)" "window-smoke: one resolve, env-then-host.env"
pin 1 "$(code_only | grep -cE 'exit\(LabCertificatePin\.refusalExitCode\)' || true)" "window-smoke: refusal exits"
pin 1 "$(code_only | grep -cE 'CertificateDecision\.acceptedFingerprint\(for: \.preset\(' || true)" "window-smoke: snapshot via the preset rule"
ws_resolve_ln="$(code_only_n | grep -E 'switch LabCertificatePin\.resolve\(' | head -1 | cut -d: -f1 || true)"
ws_delegate_ln="$(code_only_n | grep -E '^[0-9]+:let delegate = WindowSmokeDelegate\(' | head -1 | cut -d: -f1 || true)"
pin yes "$([ -n "$ws_resolve_ln" ] && [ -n "$ws_delegate_ln" ] && [ "$ws_resolve_ln" -lt "$ws_delegate_ln" ] && echo yes || echo no)" "window-smoke: resolved before the delegate exists"
if [ -f "$BRIDGE_SRC" ] && [ -f "$BRIDGE_SHIM" ]; then
	bridge_code() { grep -vE '^[[:space:]]*(//|\*|/\*)' "$BRIDGE_SRC"; }
	pin 1 "$(bridge_code | grep -cE 'acceptedCertificateFingerprint = ' || true)" "bridge-smoke: one snapshot assignment"
	pin 0 "$(bridge_code | grep -cE 'acceptedCertificateFingerprint = (nil|.*\?)' || true)" "bridge-smoke: no nil / ternary fallback at the site"
	bs_assign_ln="$(grep -nE 'session\.acceptedCertificateFingerprint = acceptedFingerprint;' "$BRIDGE_SRC" | head -1 | cut -d: -f1 || true)"
	bs_start_ln="$(grep -nE '^[[:space:]]*\[session start\];' "$BRIDGE_SRC" | head -1 | cut -d: -f1 || true)"
	bs_alloc_ln="$(grep -nE 'session = \[\[CRSession alloc\]' "$BRIDGE_SRC" | head -1 | cut -d: -f1 || true)"
	bs_refuse_ln="$(grep -nE '^[[:space:]]*return 77;' "$BRIDGE_SRC" | head -1 | cut -d: -f1 || true)"
	pin yes "$([ -n "$bs_assign_ln" ] && [ -n "$bs_start_ln" ] && [ -n "$bs_alloc_ln" ] && [ "$bs_alloc_ln" -lt "$bs_assign_ln" ] && [ "$bs_assign_ln" -lt "$bs_start_ln" ] && echo yes || echo no)" "bridge-smoke: assignment after alloc, before the first start"
	pin yes "$([ -n "$bs_refuse_ln" ] && [ -n "$bs_alloc_ln" ] && [ "$bs_refuse_ln" -lt "$bs_alloc_ln" ] && echo yes || echo no)" "bridge-smoke: refusal (77) before any CRSession"
	pin 1 "$(bridge_code | grep -cE '\[BridgeSmokeGate resolveLabAcceptedFingerprint\]' || true)" "bridge-smoke: one resolve call"
	pin 1 "$(grep -vE '^[[:space:]]*//' "$BRIDGE_SHIM" | grep -cE 'CertificateDecision\.acceptedFingerprint\(for: \.preset\(fingerprint\)\)\?\.canonical' || true)" "bridge-smoke shim: snapshot via the preset rule"
	pin 1 "$(grep -vE '^[[:space:]]*//' "$BRIDGE_SHIM" | grep -cE 'EnvFile\.value\(forKey: "MACDOWS_LAB_PIN_SHA256", in: fileValues\)' || true)" "bridge-smoke shim: env-then-host.env lookup"
else
	pin present missing "bridge-smoke sources"
fi

echo "== lane smoke-clip-audio: the lab-channel knobs =="
# The four session properties are written ONLY in Tools/window-smoke/LabChannelKnobs.swift (its own
# shape is pinned by MacdowsAppTests' ClipboardBridgeTests), so main.swift must not spell either mode
# property in any case, and reaches them through exactly two apply calls, each on the line right
# before a `.start()` -- the first connect and the cycle restart -- and touches the tally through
# exactly those two calls and the one readout call (no other `labChannels.` use, one tally). "Unset
# touches nothing" is the self-test's case labChannelUnsetTouchesNothing, which drives that same
# applyBeforeStart on a recording double; the lab file's every mention of the four names is pinned
# by MacdowsAppTests (theLabKnobFileNamesThePropertiesOnlyInFrozenPlaces).
KNOBS_SRC="$(dirname "$SRC")/LabChannelKnobs.swift"
pin 0 "$(grep -ciE 'clipboardmode|audioplaybackmode|clipboardbytelimit|clipboardeventhandler' "$SRC" || true)" "main.swift names none of the four channel properties"
pin 2 "$(code_only | grep -cE '^[[:space:]]*labChannels\.applyBeforeStart\(to: (newSession|session)\)$' || true)" "two applyBeforeStart call sites"
pin 2 "$(code_only | grep -A1 -E '^[[:space:]]*labChannels\.applyBeforeStart\(to: ' | grep -cE '^[[:space:]]*(newSession|session)\.start\(\)$' || true)" "each applyBeforeStart is right before a .start()"
pin 1 "$(code_only | grep -cE 'labChannels\.readoutLines\(session: session\)' || true)" "one readout print site (both exits)"
pin 3 "$(code_only | grep -oE 'labChannels\.' | grep -c . || true)" "labChannels is used by the two applyBeforeStart calls and the readout only"
pin 1 "$(code_only | grep -oE 'LabClipboardTally\(' | grep -c . || true)" "one tally"
pin 0 "$(code_only | grep -cE 'LabChannelKnobs\.(apply|plan)\(' || true)" "main.swift does not call apply or plan itself"
# fold r1: what reaches applyBeforeStart is the parsed environment, one hop out as well -- the knob
# block is frozen line for line (the three variable names, the `.ok` branch's `return parsed`, the
# refusal exit), the tally is built from it in exactly one line, `labChannelKnobs` is named only
# there, and main.swift builds no Parsed value of its own.
LAB_KNOB_BLOCK_EXPECTED='let labChannelKnobs: LabChannelKnobs.Parsed = {
    let env = ProcessInfo.processInfo.environment
    switch LabChannelKnobs.parse(clipboard: env["WINDOW_SMOKE_CLIPBOARD"], audio: env["WINDOW_SMOKE_AUDIO"],
                                 offer: env["WINDOW_SMOKE_CLIP_OFFER"]) {
    case .ok(let parsed):
        print("[config] lab channels: clipboard=\(parsed.clipboard.rawValue) audio=\(parsed.audio.rawValue) "
            + "clip-offer=\(parsed.offer ? 1 : 0)")
        return parsed
    case .invalid(let reason):
        print("[config] FAIL: \(reason); refusing to run rather than silently connecting without the knob")
        exit(LabChannelKnobs.refusalExitCode)
    }
}()'
LAB_KNOB_BLOCK="$(sed -n '/^let labChannelKnobs: LabChannelKnobs.Parsed = {$/,/^}()$/p' "$SRC")"
if [ "$LAB_KNOB_BLOCK" = "$LAB_KNOB_BLOCK_EXPECTED" ]; then pin same same "the lab knob block is frozen"; else pin frozen changed "the lab knob block is frozen"; fi
pin 1 "$(grep -cE '^let labChannelKnobs: LabChannelKnobs\.Parsed = \{$' "$SRC" || true)" "one lab knob block"
pin 1 "$(code_only | grep -cE '^    private let labChannels = LabClipboardTally\(parsed: labChannelKnobs\)$' || true)" "the tally is built from the parsed knobs"
pin 2 "$(code_only | grep -oE '\blabChannelKnobs\b' | grep -c . || true)" "labChannelKnobs is named by its declaration and the tally only"
pin 0 "$(code_only | grep -cE 'Parsed\(' || true)" "main.swift builds no Parsed value"
# fold r2 (gate r2 B1): the pins above match spellings, so `apply (` with a space, a typealias, a
# tally built inline or under another name, and an environment write above the frozen block all
# passed. These count IDENTIFIERS (whitespace, line breaks and aliases do not matter), forbid
# environment writes in main.swift, and keep the lab-knob types out of every other file here.
pin 4 "$(code_only | grep -oE '\bLabChannelKnobs\b' | grep -c . || true)" "main.swift names LabChannelKnobs only in the self-test call and the frozen knob block"
pin 1 "$(code_only | grep -oE '\bLabClipboardTally\b' | grep -c . || true)" "main.swift names LabClipboardTally once (the property)"
pin 2 "$(code_only | grep -oE '\bapplyBeforeStart\b' | grep -c . || true)" "applyBeforeStart is named by its two call sites only"
pin 4 "$(code_only | grep -oE '\blabChannels\b' | grep -c . || true)" "labChannels is named by its declaration, two applies and the readout"
pin 2 "$(grep -lE '\b(LabChannelKnobs|LabClipboardTally)\b' "$(dirname "$SRC")"/*.swift | grep -c . || true)" "only main.swift and LabChannelKnobs.swift name the lab-knob types"
# fold r2b (gate r2b B1): an alias (typealias LK = LabChannelKnobs), a function value
# (let f = setenv) or a third source file got past the counts above; these name no spelling.
pin 0 "$(code_only | grep -oE '\b(apply|Plan)\b' | grep -c . || true)" "main.swift never names apply or Plan (any spelling, alias or not)"
pin 0 "$(code_only | grep -oE '\b(setenv|putenv|unsetenv)\b' | grep -c . || true)" "main.swift names no environment writer, called or not"
WS_SWIFT_FILES=("$(dirname "$SRC")"/*.swift)
pin 2 "${#WS_SWIFT_FILES[@]}" "Tools/window-smoke holds exactly main.swift and LabChannelKnobs.swift"
# fold r2c (gate r2c B1): no runtime route to a session setter in main.swift -- KVC, selectors,
# the ObjC runtime, raw pointers. A name list (main.swift is too large to freeze whole); forKey,
# value(for and withUnsafe have ordinary uses here and are not listed.
pin 0 "$(code_only | grep -oE '\b(setValue|setValuesForKeys|perform|performSelector|NSSelectorFromString|Selector|NSClassFromString|unsafeBitCast|dlsym|Unmanaged)\b|\b(class_|object_|method_|ivar_|objc_)[A-Za-z]*' | grep -c . || true)" "main.swift has no KVC, selector, runtime or raw-pointer route to a session setter"
pin 1 "$(code_only | grep -cE 'exit\(LabChannelKnobs\.refusalExitCode\)' || true)" "the knob refusal exits"
if [ -f "$KNOBS_SRC" ]; then
	pin 1 "$(grep -cE '^    static func apply<S: LabChannelSettable>\(' "$KNOBS_SRC" || true)" "LabChannelKnobs.swift: one apply"
else
	pin present missing "LabChannelKnobs.swift"
fi
# This harness never reads or writes this Mac's pasteboard: no NSPasteboard in ANY of its sources
# (comments included -- a name in prose is a cheap price for a closed rule).
pin 0 "$(cat "$(dirname "$SRC")"/*.swift | grep -c 'NSPasteboard' || true)" "no NSPasteboard anywhere in Tools/window-smoke"

if [ "$PINS" -ne "$EXPECTED_PINS" ]; then
	printf 'FAIL  %-52s %s\n' "pin count" "expected=$EXPECTED_PINS got=$PINS"
	FAILURES=$((FAILURES + 1))
fi

echo "== summary =="
printf 'failures=%s\n' "$FAILURES"
# Set after the pin-count comparison and the summary lines, so a bypassed or skipped comparison
# never reads 1; only the last line below runs after it.
TEST_COMPLETED=1
[ "$FAILURES" -eq 0 ]
