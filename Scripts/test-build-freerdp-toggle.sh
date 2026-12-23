#!/usr/bin/env bash
# test-build-freerdp-toggle.sh: offline pins for Scripts/build-freerdp.sh's lab toggle
# CRDP_LAB_SCALEDMAP_ADVERTISE (ADR-0016 D1) through the `--print-config-hash` seam, which
# computes the config hash and exits before anything under .build/ is touched.
#
# Pinned: the toggle is validated (only 0/1), it folds into the config hash (so the lab build
# can never land in the product prefix), and the seam itself is side-effect free. What this
# cannot pin (live wiring, no offline seam): that a lab build never moves `.build/freerdp/
# current` and that the -D flag reaches cmake -- both are guarded by inspection and by the
# manifest of the real lab build (crdpLabScaledmapAdvertise / cmakeCache.MACDOWS_LAB_SCALEDMAP_ADVERTISE).
#
# Needs the script's own prerequisites (cmake, ninja, jq, shasum, git, the pinned submodule at
# the lock commit); CRDP_WITH_FFMPEG=0 keeps it independent of a self-built ffmpeg prefix. Where a
# prerequisite is missing it says SKIP and exits 0; Tier 1 installs ninja-build and its Patch queue
# validation step fails on a line starting with SKIP. Run it before pushing a build-script change.
set -euo pipefail
# Guard only, nothing to clean up: an EXIT trap that reads status 0 before the completion
# sentinel below is set prints an error and turns that status into 1; after a signal the shell
# still ends with the signal's status. The two SKIP exits below set it first, so they stay a
# plain exit 0 for the Tier 1 step that rejects a line starting with SKIP.
TEST_COMPLETED=0
guard_on_exit() {
    local status=$?
    if [ "$status" -eq 0 ] && [ "$TEST_COMPLETED" -ne 1 ]; then
        status=1
        echo "test-build-freerdp-toggle: ERROR read exit status 0 before the suite completed (an unbound variable under bash 3.2, or a signal); exiting 1, except after a signal, where the shell still ends with the signal's status"
    fi
    exit "$status"
}
trap guard_on_exit EXIT
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_FREERDP="${BUILD_FREERDP:-$SCRIPT_DIR/build-freerdp.sh}"

for c in cmake ninja jq shasum git; do
    if ! command -v "$c" >/dev/null 2>&1; then echo "SKIP: $c not installed (build-freerdp.sh needs it before the hash seam)"; TEST_COMPLETED=1; exit 0; fi
done
[ -e "$REPO_ROOT/ThirdParty/FreeRDP/.git" ] || { echo "SKIP: ThirdParty/FreeRDP submodule not checked out"; TEST_COMPLETED=1; exit 0; }

pass=0; fail=0
ok()   { pass=$((pass + 1)); echo "  ok   $1"; }
bad()  { fail=$((fail + 1)); echo "  FAIL $1"; }
snapshot() {
    # A fresh checkout (CI) has no .build/freerdp at all; that is "nothing there", not a failure.
    [ -d "$REPO_ROOT/.build/freerdp" ] || { echo "<no .build/freerdp>"; return 0; }
    find "$REPO_ROOT/.build/freerdp" -mindepth 1 -maxdepth 1 | sort | tr '\n' ' '
}

before="$(snapshot)"
set +e
h0="$(CRDP_WITH_FFMPEG=0 CRDP_LAB_SCALEDMAP_ADVERTISE=0 "$BUILD_FREERDP" --print-config-hash 2>/dev/null)"; r0=$?
h1="$(CRDP_WITH_FFMPEG=0 CRDP_LAB_SCALEDMAP_ADVERTISE=1 "$BUILD_FREERDP" --print-config-hash 2>/dev/null)"; r1=$?
hd="$(CRDP_WITH_FFMPEG=0 "$BUILD_FREERDP" --print-config-hash 2>/dev/null)"; rd=$?
e2="$(CRDP_WITH_FFMPEG=0 CRDP_LAB_SCALEDMAP_ADVERTISE=2 "$BUILD_FREERDP" --print-config-hash 2>&1)"; r2=$?
set -e
after="$(snapshot)"

if [ "$r0" -eq 0 ] && [[ "$h0" =~ ^[0-9a-f]{16}$ ]]; then ok "--print-config-hash prints a 16-hex config hash and exits 0"; else bad "--print-config-hash: rc=$r0 out=[$h0]"; fi
if [ "$rd" -eq 0 ] && [ "$hd" = "$h0" ]; then ok "the toggle defaults to 0 (unset == 0, same hash)"; else bad "default toggle: rc=$rd hash=[$hd] vs [$h0]"; fi
if [ "$r1" -eq 0 ] && [[ "$h1" =~ ^[0-9a-f]{16}$ ]] && [ "$h1" != "$h0" ]; then ok "CRDP_LAB_SCALEDMAP_ADVERTISE=1 folds into the hash (a different prefix dir)"; else bad "toggle=1: rc=$r1 hash=[$h1] vs [$h0]"; fi
if [ "$r2" -ne 0 ] && [[ "$e2" == *"CRDP_LAB_SCALEDMAP_ADVERTISE must be 0 or 1"* ]]; then ok "CRDP_LAB_SCALEDMAP_ADVERTISE=2 is refused by name"; else bad "toggle=2: rc=$r2 out=[$e2]"; fi
if [ "$before" = "$after" ]; then ok "the hash seam created nothing under .build/freerdp"; else bad "seam side effect: before=[$before] after=[$after]"; fi

# gate r1 I-5: "a lab build never publishes `current`" is a lib.sh predicate both link sites call.
# shellcheck source=Scripts/lib.sh
source "$SCRIPT_DIR/lib.sh"
set +e
crdp_freerdp_build_publishes_current 0; p0=$?
crdp_freerdp_build_publishes_current 1; p1=$?
set -e
if [ "$p0" -eq 0 ] && [ "$p1" -ne 0 ]; then ok "crdp_freerdp_build_publishes_current: product build publishes current, lab build (toggle 1) never does"; else bad "publishes_current predicate: toggle0=$p0 toggle1=$p1"; fi
# gate r3 B-5 / r4: not a count of mentions -- a small state machine over build-freerdp.sh. Every
# line that links `current` (any `ln -s...` whose arguments mention CURRENT_LINK, braces or not)
# must execute inside the THEN branch of `if crdp_freerdp_build_publishes_current ...` (a `!` form,
# an else branch, or no such if at all is a violation), and there must be exactly two such links.
publish_sites="$(awk '
    /^[[:space:]]*if[[:space:]]+crdp_freerdp_build_publishes_current[[:space:]]+"/ { state = "then"; next }
    /^[[:space:]]*if[[:space:]]+!/ && /crdp_freerdp_build_publishes_current/ { state = "neg"; next }
    /^[[:space:]]*if[[:space:]]/ { state = "other"; next }
    /^[[:space:]]*else([[:space:]]|$)/ { if (state == "then") state = "else"; else if (state == "neg") state = "then-of-neg"; next }
    /^[[:space:]]*fi([[:space:]]|$)/ { state = ""; next }
    /ln -s[a-zA-Z]*[[:space:]].*\$\{?CURRENT_LINK\}?/ { total++; if (state == "then") guarded++ }
    END { printf "%d/%d", guarded + 0, total + 0 }' "$BUILD_FREERDP")"
if [ "$publish_sites" = "2/2" ]; then ok "exactly two current-publish sites in build-freerdp.sh, each inside a positive publishes_current branch ($publish_sites)"; else bad "current-publish sites guarded/total = $publish_sites (want 2/2)"; fi

# Each of the seven decisions above reports exactly one ok or one bad, and the tally holds that count to
# EXPECTED_CASES. It sees verdicts only: a condition rewritten to be always true, or the number lowered
# together with a removed decision, passes unnoticed. An early exit 0 before the sentinel below is caught
# by the EXIT trap at the top; the two SKIP exits at the top are deliberate, and Tier 1 rejects a SKIP line.
EXPECTED_CASES=7
if [ $((pass + fail)) -ne "$EXPECTED_CASES" ]; then
    bad "case tally: $((pass + fail)) cases reported, expected $EXPECTED_CASES -- a case was removed, produced no verdict, or was added"
fi

echo; echo "$pass passed, $fail failed"
# Set after the case tally and the summary line. Apart from the two deliberate SKIP exits at the top,
# which set it themselves, a run that bypasses the tally never reads 1; only the last line below runs
# after it.
TEST_COMPLETED=1
[ "$fail" -eq 0 ]
