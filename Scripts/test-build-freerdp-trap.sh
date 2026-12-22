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
#   - a closed grammar on build-freerdp.sh, 23 gates, each one case: a lexer (scan_view) reads the
#     file line by line into a view (comments and the text inside quotes dropped, here-document
#     bodies emptied) and the gates allow only listed shapes: no here-document, $'...', $"...",
#     backquote, carriage return, NUL byte, glued empty quotes, or a builtin that runs code from
#     data or changes the shell (eval, alias, unset ...); trap, set, source, exit, local and
#     arithmetic ($((, ((, $[, [[, let, a subscript of one level of brackets on the left of = or +=,
#     and a [ in a compound assignment) only where the script has them now; export, read, printf
#     and ${...} only in listed shapes; a function definition
#     (a word of anything but blanks and ; & | ( ) < > =,
#     then ( ) with or without blanks) only for the two functions there are now; the names of the
#     sentinel and the function on a fixed number of lines; no command word that starts with a
#     quote or $; the code lines from the early exit for a built config through the loop that
#     applies the patches (the frame) once and in order; and the lines above the sentinel's start
#     parsed by /bin/bash -n (parsed, never executed), so no compound command or operator is left
#     open there. The lexer has ten self-tests (L1-L10), every gate passes on a known-good sample
#     (K1), and every gate has a self-test on K1 with a line added;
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
# The source pins and the gates read text and do not see: what Scripts/lib.sh and the functions
# it defines do when they run (log, die, require_cmd ...); the caller's environment (BASH_ENV,
# SHELLOPTS, exported functions); a dead branch after the frame that skips the build, such as
# `if false; then` after the patches are applied and `fi` before the last line (the sentinel is
# still set on the last line); a command word that starts with a quote or $, or a . command, in a
# command position the gates G11 and G8c do not know (G11 knows the start of a line and the places
# after ; && || | & then do else time { and (; the . of G8c only the start of a line and the places
# after ; & | ( then do else; neither knows, for example, the places after if, while, until, elif,
# ! or a case pattern, or after an assignment prefix such as x=1); a case inside $(...) after a
# subshell in it, such as $( (:); case ... (G8l stops at the first ) after $(); a command word
# that starts with a quote or $ at the start of a line inside a <(...) over several lines (G11
# does not look at the start of a line that starts inside a quote or a substitution); a subscript
# with brackets inside it on the left of = or += where something other than ] stands between the
# inner ] and the =, such as a[b[k]+1]=0 (G8i); other ways a builtin takes a name from data than
# the ones listed above; a lexer that falls out of step with bash without ending inside a quote
# (G4 turns red only when it does end there).
#
# Usage: Scripts/test-build-freerdp-trap.sh
#   BUILD_FREERDP_UNDER_TEST=<path>  read that copy of build-freerdp.sh instead (a mutant).
# Exit: 0 when every case passes, 1 otherwise, 2 when a tool is missing. Last line:
#   "test-build-freerdp-trap: PASS|FAIL ...".
set -euo pipefail
LC_ALL=C
export LC_ALL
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

# --- closed grammar ----------------------------------------------------------------------------
# The pins above match spellings. The gates below read the file through a small lexer (scan_view)
# and allow only a closed set of shapes. Each gate is one case on the file under test, and each has
# a self-test on the known-good sample K1 with a line or two added.

# The frame (gate S1'): the code lines (blank and full-line comment lines dropped) from the early
# exit for a config that is already built through the loop that applies the patches. Lines 10-38
# of the frame are the block F: the sentinel's start, the function, the trap and the two loops.
# Written straight to a file: inside $(...), bash 3.2 joins a backslash-newline of a quoted
# here-document body into one line.
FRAME_FILE="$TMP/frame"
cat >"$FRAME_FILE" <<'EOF'
if [ "$FORCE" -eq 0 ] && [ -f "$MANIFEST" ] && [ -f "$INSTALL_PREFIX/lib/libfreerdp3.dylib" ]; then
	log "Config $CONFIG_HASH already built at $INSTALL_PREFIX; skipping. Pass --force to rebuild."
	if crdp_freerdp_build_publishes_current "$CRDP_LAB_SCALEDMAP_ADVERTISE"; then
		ln -sfn "$CONFIG_HASH" "$CURRENT_LINK"
	else
		log "lab build (CRDP_LAB_SCALEDMAP_ADVERTISE=1): NOT updating $CURRENT_LINK; use $INSTALL_PREFIX explicitly"
	fi
	exit 0
fi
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
EOF
GATES="G1 G2 G3 G4 G5 G6 G7 G8a G8b G8c G8d G8e G8f G8g G8h G8i G8jk G8l G9 G10 G11 S1 S2"

# scan_view <file> <dir>: a line-by-line, character-by-character bash lexer. Writes <dir>/view
# (one line per line of <file>: comments dropped, the text inside quotes dropped with the quotes
# kept, $NAME, ${...}, $(...), $((...)) and the $[ of $[...] inside double quotes kept,
# here-document bodies emptied), <dir>/flags (per line: HD here-document start, HB here-document
# body, AQ $'...', DQ$ $"...", BQ backquote, CONT trailing backslash, IN the line starts inside a
# quote or a substitution), <dir>/unt (the line after the last when the file ends inside a quote,
# a substitution or a here-document, else empty) and <dir>/loc (see locate_frame).
scan_view() {
	local f="$1" d="$2" line n=0 i len c nx nx2 top flags out rest nm prev j dash w cmp lead pw
	local sp=0 qh=0 qt=0 hd="" tab=$'\t'
	local -a st dp hq
	st[0]=C
	dp[0]=0
	mkdir -p "$d"
	while IFS= read -r line || [ -n "$line" ]; do
		n=$((n + 1))
		if [ -n "$hd" ]; then
			cmp="$line"
			case "$hd" in
			-*)
				lead="${line%%[!"$tab"]*}"
				cmp="${line#"$lead"}"
				;;
			esac
			if [ "$cmp" = "${hd#-}" ]; then
				hd=""
				if [ "$qh" -lt "$qt" ]; then
					hd="${hq[qh]}"
					qh=$((qh + 1))
				fi
			fi
			printf '\n' >&3
			printf 'HB\n' >&4
			continue
		fi
		flags=""
		if [ "$sp" -gt 0 ]; then flags=",IN"; fi
		out=""
		pw=-1
		len=${#line}
		i=0
		while [ "$i" -lt "$len" ]; do
			c="${line:i:1}"
			top="${st[sp]}"
			case "$top" in
			S)
				if [ "$c" = "'" ]; then
					out="$out'"
					sp=$((sp - 1))
				fi
				i=$((i + 1))
				continue
				;;
			E)
				if [ "$c" = "\\" ]; then
					i=$((i + 2))
					continue
				fi
				if [ "$c" = "'" ]; then
					out="$out'"
					sp=$((sp - 1))
				fi
				i=$((i + 1))
				continue
				;;
			D)
				case "$c" in
				\\) i=$((i + 2)) ;;
				'"')
					out="$out\""
					sp=$((sp - 1))
					i=$((i + 1))
					;;
				'`')
					flags="$flags,BQ"
					out="$out\`"
					sp=$((sp + 1))
					st[sp]=B
					dp[sp]=0
					i=$((i + 1))
					;;
				'$')
					nx="${line:i+1:1}"
					nx2="${line:i+2:1}"
					if [ "$nx" = "(" ] && [ "$nx2" = "(" ]; then
						out="$out\$(("
						sp=$((sp + 1))
						st[sp]=A
						dp[sp]=2
						i=$((i + 3))
					elif [ "$nx" = "(" ]; then
						out="$out\$("
						sp=$((sp + 1))
						st[sp]=C
						dp[sp]=1
						i=$((i + 2))
					elif [ "$nx" = "{" ]; then
						out="$out\${"
						sp=$((sp + 1))
						st[sp]=P
						dp[sp]=1
						i=$((i + 2))
					elif [ "$nx" = "[" ]; then
						out="$out\$["
						i=$((i + 2))
					else
						rest="${line:i+1}"
						nm="${rest%%[!A-Za-z0-9_]*}"
						if [ -n "$nm" ]; then
							out="$out\$$nm"
							i=$((i + 1 + ${#nm}))
						else
							case "$nx" in
							[@*#?\$!0-9-])
								out="$out\$$nx"
								i=$((i + 2))
								;;
							*) i=$((i + 1)) ;;
							esac
						fi
					fi
					;;
				*) i=$((i + 1)) ;;
				esac
				continue
				;;
			esac
			# C (code), P (${...}), A (arithmetic), B (backquote)
			case "$c" in
			\\)
				if [ $((i + 1)) -ge "$len" ]; then
					flags="$flags,CONT"
					i=$((i + 1))
				else
					out="$out${line:i:2}"
					i=$((i + 2))
				fi
				;;
			"'")
				out="$out'"
				sp=$((sp + 1))
				st[sp]=S
				dp[sp]=0
				i=$((i + 1))
				;;
			'"')
				out="$out\""
				sp=$((sp + 1))
				st[sp]=D
				dp[sp]=0
				i=$((i + 1))
				;;
			'`')
				flags="$flags,BQ"
				out="$out\`"
				if [ "$top" = B ]; then
					sp=$((sp - 1))
				else
					sp=$((sp + 1))
					st[sp]=B
					dp[sp]=0
				fi
				i=$((i + 1))
				;;
			'#')
				prev=""
				if [ "$i" -gt 0 ]; then prev="${line:i-1:1}"; fi
				if [ "$top" != A ] && [ "$top" != P ]; then
					case "$prev" in
					')') if [ "$pw" != "$i" ]; then break; fi ;;
					'' | [[:space:]\;\&\|\(]) break ;;
					esac
				fi
				out="$out#"
				i=$((i + 1))
				;;
			'$')
				nx="${line:i+1:1}"
				nx2="${line:i+2:1}"
				if [ "$nx" = "'" ]; then
					flags="$flags,AQ"
					out="$out\$'"
					sp=$((sp + 1))
					st[sp]=E
					dp[sp]=0
					i=$((i + 2))
				elif [ "$nx" = '"' ]; then
					flags="$flags,DQ\$"
					out="$out\$\""
					sp=$((sp + 1))
					st[sp]=D
					dp[sp]=0
					i=$((i + 2))
				elif [ "$nx" = "(" ] && [ "$nx2" = "(" ]; then
					out="$out\$(("
					sp=$((sp + 1))
					st[sp]=A
					dp[sp]=2
					i=$((i + 3))
				elif [ "$nx" = "(" ]; then
					out="$out\$("
					sp=$((sp + 1))
					st[sp]=C
					dp[sp]=1
					i=$((i + 2))
				elif [ "$nx" = "{" ]; then
					out="$out\${"
					sp=$((sp + 1))
					st[sp]=P
					dp[sp]=1
					i=$((i + 2))
				else
					out="$out\$"
					i=$((i + 1))
				fi
				;;
			'<')
				prev=""
				if [ "$i" -gt 0 ]; then prev="${line:i-1:1}"; fi
				if [ "$top" = C ] && [ "${line:i+1:1}" = "(" ]; then
					out="$out<("
					sp=$((sp + 1))
					st[sp]=C
					dp[sp]=1
					i=$((i + 2))
				elif [ "$top" != A ] && [ "${line:i+1:1}" = "<" ] && [ "${line:i+2:1}" != "<" ] && [ "$prev" != "<" ]; then
					flags="$flags,HD"
					j=$((i + 2))
					dash=""
					if [ "${line:j:1}" = "-" ]; then
						dash="-"
						j=$((j + 1))
					fi
					rest="${line:j}"
					rest="${rest#"${rest%%[![:space:]]*}"}"
					w="${rest%%[[:space:];&|<>()]*}"
					w="${w//\'/}"
					w="${w//\"/}"
					w="${w//\\/}"
					hq[qt]="$dash$w"
					qt=$((qt + 1))
					out="$out<<$dash"
					i=$((i + 2 + ${#dash}))
				else
					out="$out<"
					i=$((i + 1))
				fi
				;;
			'>')
				if [ "$top" = C ] && [ "${line:i+1:1}" = "(" ]; then
					out="$out>("
					sp=$((sp + 1))
					st[sp]=C
					dp[sp]=1
					i=$((i + 2))
				else
					out="$out>"
					i=$((i + 1))
				fi
				;;
			'(')
				if [ "$top" = C ] || [ "$top" = A ]; then dp[sp]=$((dp[sp] + 1)); fi
				out="$out("
				i=$((i + 1))
				;;
			')')
				out="$out)"
				if [ "$top" = C ] || [ "$top" = A ]; then
					dp[sp]=$((dp[sp] - 1))
					if [ "$sp" -gt 0 ] && [ "${dp[sp]}" -le 0 ]; then sp=$((sp - 1)); pw=$((i + 1)); fi
				fi
				i=$((i + 1))
				;;
			'{')
				out="$out{"
				i=$((i + 1))
				;;
			'}')
				out="$out}"
				if [ "$top" = P ]; then
					dp[sp]=$((dp[sp] - 1))
					if [ "${dp[sp]}" -le 0 ]; then sp=$((sp - 1)); fi
				fi
				i=$((i + 1))
				;;
			*)
				out="$out$c"
				i=$((i + 1))
				;;
			esac
		done
		if [ -z "$hd" ] && [ "$qh" -lt "$qt" ]; then
			hd="${hq[qh]}"
			qh=$((qh + 1))
		fi
		printf '%s\n' "$out" >&3
		printf '%s\n' "${flags#,}" >&4
	done <"$f" 3>"$d/view" 4>"$d/flags"
	if [ "$sp" -ne 0 ] || [ -n "$hd" ]; then echo "$((n + 1))" >"$d/unt"; else : >"$d/unt"; fi
	locate_frame "$f" "$d"
}

# locate_frame <file> <dir>: writes "<frame count> <F's first line> <F's last line> <trap line>"
# to <dir>/loc, matching the frame and F against the code lines (blank and full-line comment lines
# dropped) of <file>. The three line numbers are those of the one match of F, 0 when F is not
# there exactly once.
locate_frame() {
	awk -v fr="$FRAME_FILE" '
		BEGIN { while ((getline l < fr) > 0) F[++nf] = l }
		!/^[[:space:]]*(#.*)?$/ { C[++k] = $0; N[k] = NR }
		END {
			for (s = 1; s + nf - 1 <= k; s++) {
				ok = 1
				for (t = 1; t <= nf; t++) if (C[s + t - 1] != F[t]) { ok = 0; break }
				if (ok) fc++
			}
			for (s = 1; s + nf - 10 <= k; s++) {
				ok = 1
				for (t = 10; t <= nf; t++) if (C[s + t - 10] != F[t]) { ok = 0; break }
				if (ok) { ff++; fa = N[s]; fb = N[s + nf - 10]; tl = N[s + 17] }
			}
			if (ff != 1) { fa = 0; fb = 0; tl = 0 }
			print fc + 0, fa + 0, fb + 0, tl + 0
		}' "$1" >"$2/loc"
}

wre() { printf '(^|[^A-Za-z0-9_-])(%s)([^A-Za-z0-9_-]|$)' "$1"; }
# report <gate> <why>: turns "<line>:<text>" lines on stdin into the failure lines of a gate.
report() { awk -v g="$1" -v w="$2" '{ i = index($0, ":"); print "gate " g ": line " substr($0, 1, i - 1) ": " substr($0, i + 1) " (" w ")" }' >&2; }
# hits <gate> <text file> <ERE> <why>: a failure line per matching line; status 1 when there is one,
# or when grep fails (status 2: a bad pattern or a missing file is not read as no match).
hits() {
	local h rc=0
	h="$(grep -nE -- "$3" "$2")" || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "gate $1: grep failed ($rc)" >&2
		return 1
	fi
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | report "$1" "$4"
	return 1
}
# lines_of <ERE> <text file>: the numbers of the matching lines, one per line. When grep fails
# (status 2) it prints the word grep-failed instead, which no gate takes for a line number.
lines_of() {
	local h rc=0
	h="$(grep -nE -- "$1" "$2")" || rc=$?
	if [ "$rc" -gt 1 ]; then
		echo "lines_of: grep failed ($rc)" >&2
		echo grep-failed
		return 1
	fi
	if [ -n "$h" ]; then printf '%s\n' "$h" | cut -d: -f1; fi
}
# outside_f <gate> <dir> <why> <line numbers>: a failure line per line outside the block F.
outside_f() {
	local g="$1" d="$2" why="$3" fc fa fb tl h
	read -r fc fa fb tl <"$d/loc"
	h="$(printf '%s\n' "$4" | awk -v a="$fa" -v b="$fb" 'NF && (a == 0 || $1 < a || $1 > b)')"
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | awk 'NR == FNR { w[$1] = 1; next } FNR in w { print FNR ":" $0 }' - "$d/view" | report "$g" "$why"
	return 1
}

gate_G1() { hits G1 "$1" '(^|[^<])<<([^<]|$)' 'here-document'; }
gate_G2() { hits G2 "$1" "\\\$['\"]" "\$'...' or \$\"...\""; }
gate_G3() { hits G3 "$2/view" '`' 'backquote'; }
gate_G4() {
	local rc=0 u
	# A NUL byte is read differently by bash 3.2 (the line ends there) and bash 5 (the byte is
	# dropped), so it is red here as a carriage return is: tr turns each NUL into one.
	tr '\000' '\r' <"$1" >"$2/crnul" || return 1
	hits G4 "$2/crnul" $'\r' 'carriage return or NUL byte' || rc=1
	u="$(cat "$2/unt")"
	if [ -n "$u" ]; then
		echo "gate G4: line $u: (end of file inside a quote, a substitution or a here-document)" >&2
		rc=1
	fi
	return "$rc"
}
gate_G5() {
	local rc=0
	local h
	hits G5 "$1" '[^[:space:]\\]\\$' 'a continuation backslash with no blank before it' || rc=1
	h="$(awk 'p && !/^[[:space:]]/ { print NR ":" $0 } { p = /\\$/ }' "$1")"
	if [ -n "$h" ]; then
		printf '%s\n' "$h" | report G5 'a continuation line that does not start with a blank'
		rc=1
	fi
	hits G5 "$2/view" '[\]' 'a backslash outside quotes' || rc=1
	hits G5 "$2/view" '(&&|\|\||\|)[[:space:]]*$' 'a line that ends in &&, || or |' || rc=1
	return "$rc"
}
gate_G6() { hits G6 "$2/view" "[A-Za-z0-9_](''|\"\")|(''|\"\")[A-Za-z0-9_]" 'an empty quote pair glued to a word'; }
gate_G7() {
	hits G7 "$2/view" "$(wre 'eval|exec|alias|unalias|shopt|enable|builtin|command|declare|typeset|readonly|unset|let|getopts|mapfile|readarray|function|return|coproc|select')" 'a builtin or keyword that is not allowed'
}
gate_G8a() {
	local fc fa fb tl l
	read -r fc fa fb tl <"$2/loc"
	l="$(lines_of "$(wre trap)" "$2/view")"
	if [ "$tl" -gt 0 ] && [ "$l" = "$tl" ]; then return 0; fi
	if [ -z "$l" ]; then
		echo "gate G8a: no line (the word trap must stand once, on the trap line of the block F)" >&2
	else
		printf '%s\n' "$l" | awk 'NR == FNR { w[$1] = 1; next } FNR in w { print FNR ":" $0 }' - "$2/view" |
			report G8a 'the word trap must stand once, on the trap line of the block F'
	fi
	return 1
}
# only_line <gate> <file> <dir> <line numbers> <raw text> <why>: one line, before the block F,
# whose raw text is the given one.
only_line() {
	local g="$1" fc fa fb tl
	read -r fc fa fb tl <"$3/loc"
	case "$4" in
	'' | *[!0-9]*) ;;
	*) if [ "$fa" -gt 0 ] && [ "$4" -lt "$fa" ] && [ "$(sed -n "$4p" "$2")" = "$5" ]; then return 0; fi ;;
	esac
	if [ -z "$4" ]; then
		echo "gate $g: no line ($6)" >&2
	else
		printf '%s\n' "$4" | awk 'NR == FNR { w[$1] = 1; next } FNR in w { print FNR ":" $0 }' - "$3/view" | report "$g" "$6"
	fi
	return 1
}
gate_G8b() {
	only_line G8b "$1" "$2" "$(lines_of "$(wre set)" "$2/view")" 'set -euo pipefail' \
		'the word set must stand once, as set -euo pipefail before the block F'
}
gate_G8c() {
	local l
	l="$({
		lines_of "$(wre source)" "$2/view"
		lines_of '(^|[;&|(]|then|do|else)[[:space:]]*\.[[:space:]]' "$2/view"
	} | awk '!s[$0]++')"
	# shellcheck disable=SC2016 # the $ sign is literal text of the script under test
	only_line G8c "$1" "$2" "$l" 'source "$SCRIPT_DIR/lib.sh"' \
		'a command source or . must stand once, as source "$SCRIPT_DIR/lib.sh" before the block F'
}
gate_G8d() {
	local fc fa fb tl h
	read -r fc fa fb tl <"$2/loc"
	h="$(awk -v re="$(wre exit)" -v a="$fa" -v b="$fb" '
		$0 ~ re {
			t = $0
			sub(/^[[:space:]]+/, "", t)
			if (a == 0) print NR ":" $0 " (the block F was not found)"
			else if (NR < a) { nb++; if (t != "exit 0") print NR ":" $0 " (before the block F only the line exit 0)" }
			else if (NR <= b) ni++
			else print NR ":" $0 " (no exit after the block F)"
		}
		END {
			if (a > 0 && nb != 2) print "0:(" nb + 0 " exit lines before the block F, want 2)"
			if (a > 0 && ni != 1) print "0:(" ni + 0 " exit lines in the block F, want 1)"
		}' "$2/view")"
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | sed -e 's/^\([0-9]*\):/gate G8d: line \1: /' >&2
	return 1
}
gate_G8e() { outside_f G8e "$2" 'local only in the block F' "$(lines_of "$(wre local)" "$2/view")"; }
# after_word <gate> <view> <word> <ERE> <why>: every use of the word must be followed by text
# that matches the ERE.
after_word() {
	local h
	h="$(awk -v w="$3" -v ok="$4" '
		function isw(ch) { return ch ~ /[A-Za-z0-9_-]/ }
		{
			s = $0
			p = 1
			while ((k = index(substr(s, p), w)) > 0) {
				a = p + k - 1
				e = a + length(w)
				if ((a == 1 || !isw(substr(s, a - 1, 1))) && !isw(substr(s, e, 1)) && substr(s, e) !~ ok) {
					print NR ":" $0
					break
				}
				p = a + 1
			}
		}' "$2")"
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | report "$1" "$5"
	return 1
}
gate_G8f() {
	local rc=0
	after_word G8f "$2/view" export '^([[:space:]]+[A-Za-z_][A-Za-z0-9_]*=[^[:space:];&|)]*)+[[:space:]]*([;&|)]|$)' \
		'export takes only unquoted NAME=... operands' || rc=1
	hits G8f "$2/view" '(^|[^A-Za-z0-9_-])export([[:space:]]+[^[:space:]]+)*[[:space:]]+BUILD_FREERDP_COMPLETED=' 'export of the sentinel' || rc=1
	return "$rc"
}
gate_G8g() {
	after_word G8g "$2/view" read "^[[:space:]]+(-r[[:space:]]+)?(-d[[:space:]]+''[[:space:]]+)?[A-Za-z_][A-Za-z0-9_]*([[:space:]]+[A-Za-z_][A-Za-z0-9_]*)*[[:space:]]*([;&|)<>]|\$)" \
		"read takes only -r and -d '' and then unquoted names"
}
gate_G8h() {
	local rc=0
	after_word G8h "$2/view" printf "^[[:space:]]+(--|'')" "printf takes -- or a single-quoted format first" || rc=1
	hits G8h "$1" "(^|[^A-Za-z0-9_-])printf[[:space:]]+(-v|'-|\"-)" 'printf with -v or a quoted option' || rc=1
	return "$rc"
}
gate_G8i() {
	outside_f G8i "$2" 'arithmetic only in the block F' \
		"$(lines_of "\\\$\\(\\(|(^|[^\$])\\(\\(|\\[\\[|$(wre let)|\\\$\\[|[A-Za-z_][A-Za-z0-9_]*\\[[^]]*\\]+\\+?=|=\\([^)]*\\[|^[[:space:]]*\\[[^]]*\\]\\+?=" "$2/view")"
}
gate_G8jk() {
	local fc fa fb tl h
	read -r fc fa fb tl <"$2/loc"
	h="$(awk -v a="$fa" -v b="$fb" '
		{
			s = $0
			while (match(s, /[$][{][^}]*[}]/)) {
				e = substr(s, RSTART, RLENGTH)
				s = substr(s, RSTART + RLENGTH)
				gsub(/[A-Za-z_][A-Za-z0-9_]*/, "N", e)
				if (e ~ /^[$][{](N|#N\[@\]|N\[@\]|N\[@\]:-|N:-[^}]*|N\[0\]|N:[+][^}]*)[}]$/) continue
				if (a > 0 && NR >= a && NR <= b && e == "${N[$N]}") continue
				print NR ":" $0
				break
			}
		}' "$2/view")"
	if [ -z "$h" ]; then return 0; fi
	# shellcheck disable=SC2016 # ${...} is text of the message
	printf '%s\n' "$h" | report G8jk 'a ${...} of a shape not on the list'
	return 1
}
# shellcheck disable=SC2016 # the $ signs are text of the pattern and the message
gate_G8l() { hits G8l "$2/view" '\$\(([^)]*[^A-Za-z0-9_])?case([^A-Za-z0-9_]|$)' 'case inside $(...)'; }
gate_G9() {
	local h
	h="$(awk '
		{
			s = $0
			while (match(s, /(^|[[:space:];&|{(])[^[:space:];&|()<>=]+[[:space:]]*\([[:space:]]*\)/)) {
				nm = substr(s, RSTART, RLENGTH)
				s = substr(s, RSTART + RLENGTH)
				sub(/^[[:space:];&|{(]/, "", nm)
				sub(/[[:space:]]*\([[:space:]]*\)$/, "", nm)
				seen[nm]++
				if (nm != "compute_config_hash" && nm != "cleanup_patches") print NR ":" $0
				else if (seen[nm] > 1) print NR ":" $0
			}
		}
		END {
			if (seen["compute_config_hash"] != 1) print "0:(compute_config_hash defined " seen["compute_config_hash"] + 0 " times)"
			if (seen["cleanup_patches"] != 1) print "0:(cleanup_patches defined " seen["cleanup_patches"] + 0 " times)"
		}' "$2/view")"
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | report G9 'only compute_config_hash and cleanup_patches, once each'
	return 1
}
gate_G10() {
	local rs vs rc rcv
	rs="$(grep -c BUILD_FREERDP_COMPLETED "$1" || true)"
	vs="$(grep -c BUILD_FREERDP_COMPLETED "$2/view" || true)"
	rc="$(grep -c cleanup_patches "$1" || true)"
	rcv="$(grep -c cleanup_patches "$2/view" || true)"
	if [ "$rs/$vs/$rc/$rcv" = "3/3/3/2" ]; then return 0; fi
	{
		grep -nE 'BUILD_FREERDP_COMPLETED|cleanup_patches' "$1" | sed -e 's/^\([0-9]*\):/\1:raw: /'
		grep -nE 'BUILD_FREERDP_COMPLETED|cleanup_patches' "$2/view" | sed -e 's/^\([0-9]*\):/\1:view: /'
	} | report G10 "lines naming the sentinel raw/view $rs/$vs, want 3/3; cleanup_patches raw/view $rc/$rcv, want 3/2"
	return 1
}
gate_G11() {
	local h
	h="$(awk -v q="'" '
		NR == FNR { fl[FNR] = $0; next }
		{
			l = $0
			if (fl[FNR] !~ /IN/ && !pc && l ~ ("^[[:space:]]*(" q "|\"|[$])")) { print FNR ":" l; hit = 1 }
			else if (match(l, "(;|&&|[|][|]|[^=|][|]|[^&>]&|[[:space:]](then|do|else)|(^|[^A-Za-z0-9_-])time[[:space:]]|[{]|[^=$<>][(])[[:space:]]*(" q "|\"|[$])")) print FNR ":" l
			pc = (fl[FNR] ~ /CONT/ || l ~ /(&&|[|][|]|[|])[[:space:]]*$/) ? 1 : 0
		}' "$2/flags" "$2/view")"
	if [ -z "$h" ]; then return 0; fi
	printf '%s\n' "$h" | report G11 'a command word that starts with a quote or $'
	return 1
}
gate_S1() {
	local fc fa fb tl
	read -r fc fa fb tl <"$2/loc"
	if [ "$fc" -eq 1 ]; then return 0; fi
	echo "gate S1': line $fa: (the frame of $(grep -c '' "$FRAME_FILE") code lines stands $fc times, want 1; the number is the block F's first line, 0 when F is not there once)" >&2
	return 1
}
# S2: the lines before the sentinel's start are parsed (never executed) by /bin/bash -n, so a
# compound command or an operator left open above it turns red.
gate_S2() {
	local fc fa fb tl at prevl err
	read -r fc fa fb tl <"$2/loc"
	at="$fa"
	if [ "$at" -eq 0 ]; then at="$(grep -nx 'BUILD_FREERDP_COMPLETED=0' "$1" | head -1 | cut -d: -f1 || true)"; fi
	if [ -z "$at" ] || [ "$at" -lt 2 ]; then
		echo "gate S2: no line (the sentinel's start was not found)" >&2
		return 1
	fi
	prevl="$(sed -n "$((at - 1))p" "$1")"
	if ! grep -qE '^[[:space:]]*(#.*)?$' <<<"$prevl" || grep -qE '[\]$' <<<"$prevl"; then
		echo "gate S2: line $((at - 1)): $prevl (the line before the sentinel's start must be blank or a comment)" >&2
		return 1
	fi
	head -n "$((at - 1))" "$1" >"$2/prefix"
	err="$(/bin/bash -n "$2/prefix" 2>&1)" || {
		echo "gate S2: line $((at - 1)): /bin/bash -n on lines 1-$((at - 1)) failed: $(printf '%s\n' "$err" | head -1)" >&2
		return 1
	}
	if [ -n "$err" ]; then
		echo "gate S2: line $((at - 1)): /bin/bash -n on lines 1-$((at - 1)) wrote: $(printf '%s\n' "$err" | head -1)" >&2
		return 1
	fi
}

echo "== closed grammar on $(basename "$TARGET") (every interpreter)"
SCAN="$TMP/scan-target"
scan_view "$TARGET" "$SCAN"
check "gate G1: no here-document (raw text)" gate_G1 "$TARGET" "$SCAN"
check "gate G2: no \$'...' or \$\"...\" (raw text)" gate_G2 "$TARGET" "$SCAN"
check "gate G3: no backquote (view)" gate_G3 "$TARGET" "$SCAN"
check "gate G4: no carriage return or NUL byte (raw text) and the lexer ends outside every quote, substitution and here-document" gate_G4 "$TARGET" "$SCAN"
check "gate G5: a continuation backslash has a blank before it and the next line starts with a blank; no other backslash outside quotes and no line ending in &&, || or | (raw text and view)" gate_G5 "$TARGET" "$SCAN"
check "gate G6: no empty quote pair glued to a word (view)" gate_G6 "$TARGET" "$SCAN"
check "gate G7: none of eval exec alias unalias shopt enable builtin command declare typeset readonly unset let getopts mapfile readarray function return coproc select (view)" gate_G7 "$TARGET" "$SCAN"
check "gate G8a: the word trap stands once, on the trap line of the block F (view)" gate_G8a "$TARGET" "$SCAN"
check "gate G8b: the word set stands once, as set -euo pipefail before the block F (view)" gate_G8b "$TARGET" "$SCAN"
check "gate G8c: one source or . command, the line that sources lib.sh, before the block F (view)" gate_G8c "$TARGET" "$SCAN"
check "gate G8d: two lines exit 0 before the block F, one exit in it, none after it (view)" gate_G8d "$TARGET" "$SCAN"
check "gate G8e: local only in the block F (view)" gate_G8e "$TARGET" "$SCAN"
check "gate G8f: export takes only unquoted NAME=... operands, none of them the sentinel (view)" gate_G8f "$TARGET" "$SCAN"
check "gate G8g: read takes only -r and -d '' and then unquoted names (view)" gate_G8g "$TARGET" "$SCAN"
check "gate G8h: printf takes -- or a single-quoted format first, never -v (view and raw text)" gate_G8h "$TARGET" "$SCAN"
check "gate G8i: \$((, ((, [[ and let only in the block F (view)" gate_G8i "$TARGET" "$SCAN"
check "gate G8jk: every \${...} has a listed shape (view)" gate_G8jk "$TARGET" "$SCAN"
check "gate G8l: no case inside \$(...) (view)" gate_G8l "$TARGET" "$SCAN"
check "gate G9: the functions defined are compute_config_hash and cleanup_patches, once each (view)" gate_G9 "$TARGET" "$SCAN"
check "gate G10: the sentinel is named on 3 lines in the raw text and in the view, cleanup_patches on 3 and 2" gate_G10 "$TARGET" "$SCAN"
check "gate G11: no command word starts with a quote or \$ (view; the command positions are an approximation)" gate_G11 "$TARGET" "$SCAN"
check "gate S1': the frame stands once, as consecutive code lines (raw text)" gate_S1 "$TARGET" "$SCAN"
check "gate S2: the line before the sentinel's start is blank or a comment and /bin/bash -n parses the lines above it (parsed, never executed)" gate_S2 "$TARGET" "$SCAN"

# --- self-tests of the lexer and the gates --------------------------------------------------------
# lex_is <input> <line> <view> [<flags>]: scan_view of <input> gives that view (and those flags)
# on that line and ends outside every quote.
NLEX=0
lex_is() {
	local d
	NLEX=$((NLEX + 1))
	d="$TMP/lex$NLEX"
	mkdir -p "$d"
	printf '%s\n' "$1" >"$d/in"
	scan_view "$d/in" "$d"
	[ "$(sed -n "$2p" "$d/view")" = "$3" ] || return 1
	if [ "$#" -ge 4 ]; then [ "$(sed -n "$2p" "$d/flags")" = "$4" ] || return 1; fi
	[ ! -s "$d/unt" ]
}
# shellcheck disable=SC2016 # the $ signs are literal text of the lexer's inputs
lex_L1() { lex_is 'a#b' 1 'a#b' '' && lex_is 'a #b' 1 'a ' ''; }
# shellcheck disable=SC2016
lex_L2() { lex_is $'x="$(basename "$(readlink "$x")")"\ny=1' 1 'x="$(basename "$(readlink "$x")")"' '' && lex_is $'x="$(basename "$(readlink "$x")")"\ny=1' 2 'y=1' ''; }
# shellcheck disable=SC2016
lex_L3() { lex_is $': "${x:-\'}"; S=1; : "${x:-\'}"\nT=1' 1 $': "${x:-\'\'}"' '' && lex_is $': "${x:-\'}"; S=1; : "${x:-\'}"\nT=1' 2 'T=1' ''; }
lex_L4() { lex_is $': <<\'#\'\nS=1\n#\nT=1' 2 '' HB && lex_is $': <<\'#\'\nS=1\n#\nT=1' 4 'T=1' ''; }
lex_L5() { lex_is $': <<-X\nS=1\n\tX\nT=1' 2 '' HB && lex_is $': <<-X\nS=1\n\tX\nT=1' 4 'T=1' ''; }
# shellcheck disable=SC2016
lex_L6() { lex_is $'x <<<"$y"\nS=1' 1 'x <<<"$y"' '' && lex_is $'x <<<"$y"\nS=1' 2 'S=1' ''; }
# shellcheck disable=SC2016
lex_L7() { lex_is 'n=${#a[@]}; m=$#' 1 'n=${#a[@]}; m=$#' ''; }
lex_L8() { lex_is $': "\n# c\nS=1"\nT=1' 2 '' IN && lex_is $': "\n# c\nS=1"\nT=1' 3 '"' IN && lex_is $': "\n# c\nS=1"\nT=1' 4 'T=1' ''; }
# shellcheck disable=SC2016
lex_L9() {
	lex_is ': $(true)#; x=1' 1 ': $(true)#; x=1' '' && lex_is ': <(true)#; x=1' 1 ': <(true)#; x=1' '' &&
		lex_is ': >(true)#; x=1' 1 ': >(true)#; x=1' '' &&
		lex_is $'(:)# \'\nT=1' 1 '(:)' '' && lex_is $'(:)# \'\nT=1' 2 'T=1' '' &&
		lex_is ': "${x:-<(}"; T=1 #")}"' 1 ': "${x:-<(}"; T=1 ' ''
}
lex_L10() { lex_is $': ${x:-{} #\'\nT=1' 2 'T=1' ''; }
check "lexer L1: a # inside a word stays, a # after a blank starts a comment" lex_L1
check "lexer L2: nested \$( inside double quotes are kept and the lexer is back in code on the next line" lex_L2
check "lexer L3: a ' inside \${...} in double quotes opens a quote, as in bash, so S=1 there is not code" lex_L3
check "lexer L4: a here-document body is emptied through its delimiter line" lex_L4
check "lexer L5: <<- strips the leading tabs before it compares the delimiter" lex_L5
check "lexer L6: <<< is a here-string, not a here-document" lex_L6
check "lexer L7: \${#a[@]} and \$# do not start a comment" lex_L7
check "lexer L8: a # line inside a string is not a comment, and S=1 on the next line is still in the string" lex_L8
check "lexer L9: a # right after the ) that closes \$(...), <(...) or >(...) is part of the word, as in bash, a # right after the ) of a subshell starts a comment, and a <( inside \${...} does not start a process substitution (read as bash 3.2 reads the last sample)" lex_L9
check "lexer L10: a plain { inside \${...} does not nest, so the first } ends it, as in bash, and T=1 on the next line is code" lex_L10

# The known-good sample K1 (never executed): the shapes the gates allow, the frame with a comment
# line before the sentinel's start, and a string over two lines (the second line starts inside it).
# shellcheck disable=SC2016 # the $ signs are literal text of the sample
K1_HEAD='#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib.sh"'
# shellcheck disable=SC2016
K1_PRE='PATCHES=()
while IFS= read -r -d '"''"' p; do PATCHES+=("$p"); done \
	< <(find "$SCRIPT_DIR" -name '"'*.patch'"' -print0)
export K1_DIR="$SCRIPT_DIR"
X="$(cat <<<"$K1_DIR")"
log "a message on two lines,
the second one inside the string"
compute_config_hash() {
	printf -- '"'--- %s ---\n'"' "${PATCHES[@]:-}"
	printf '"'%s\n'"' "${#PATCHES[@]}" "${X:-none}"
}
if [ "${PRINT_HASH:-0}" = "1" ]; then
	exit 0
fi'
# shellcheck disable=SC2016
K1_TAIL='for old in "${PATCHES[@]:-}"; do
	[ -n "$old" ] || continue
done
BUILD_FREERDP_COMPLETED=1'
FRAME_HEAD="$(sed -n '1,9p' "$FRAME_FILE")"
FRAME_INIT="$(sed -n '10p' "$FRAME_FILE")"
FRAME_REST="$(sed -n '11,$p' "$FRAME_FILE")"
# k1 <out> [<top> [<mid> [<after init> [<after F> [<tail>]]]]]: K1 with text added after the
# source line, between the frame's head and its comment line, after the sentinel's start, after F;
# <tail> replaces K1's last lines.
k1() {
	local part
	{
		for part in "$K1_HEAD" "${2:-}" "$K1_PRE" "$FRAME_HEAD" "${3:-}" '# the sentinel starts here' \
			"$FRAME_INIT" "${4:-}" "$FRAME_REST" "${5:-}" "${6:-$K1_TAIL}"; do
			if [ -n "$part" ]; then printf '%s\n' "$part"; fi
		done
	} >"$1"
}
NSAMPLE=0
# sample <args of k1 without <out>>: writes a sample, scans it, sets SAMPLE and SDIR.
sample() {
	NSAMPLE=$((NSAMPLE + 1))
	SAMPLE="$TMP/sample$NSAMPLE.sh"
	SDIR="$TMP/sample$NSAMPLE.scan"
	k1 "$SAMPLE" "$@"
	scan_view "$SAMPLE" "$SDIR"
}
# others_pass <gate>: every gate but that one passes on the last sample.
others_pass() {
	local o
	for o in $GATES; do
		if [ "$o" != "$1" ] && ! "gate_$o" "$SAMPLE" "$SDIR" 2>/dev/null; then
			echo "    (the sample also turns gate $o red)"
			return 1
		fi
	done
}
# red_at <gate> <needle>: the gate fails on the last sample and names the first line holding the
# fixed string <needle> (any line when <needle> is empty).
red_at() {
	local want="" lab="$1"
	if [ "$1" = S1 ]; then lab="S1'"; fi
	if "gate_$1" "$SAMPLE" "$SDIR" 2>"$SDIR/err"; then
		echo "    (gate $1 passed on $SAMPLE)"
		return 1
	fi
	if [ -n "$2" ]; then want="$(grep -nF -- "$2" "$SAMPLE" | head -1 | cut -d: -f1)"; fi
	grep -q "^gate $lab: line $want" "$SDIR/err" || {
		echo "    (gate $1 did not name line ${want:-?}: $(head -1 "$SDIR/err"))"
		return 1
	}
}
# only_red <gate> <needle> <args of k1 without <out>>: red on that gate alone.
only_red() {
	local g="$1" n="$2"
	shift 2
	sample "$@"
	red_at "$g" "$n" && others_pass "$g"
}
# also_red <gate> <args of k1 without <out>>: red on that gate (other gates may be red too).
also_red() {
	local g="$1"
	shift
	sample "$@"
	red_at "$g" ""
}

all_pass_k1() {
	local o
	sample
	for o in $GATES; do
		"gate_$o" "$SAMPLE" "$SDIR" || return 1
	done
}
check "known-good sample K1: every gate passes" all_pass_k1

CR=$'\r'
TAB=$'\t'
# shellcheck disable=SC2016 # the $ signs below are literal text of the samples
{
	st_G1() { only_red G1 "cat <<'EOF'" '' '' '' $'cat <<\'EOF\'\nbody\nEOF' && also_red G1 '' ": <<'#'" '#'; }
	st_G2() { only_red G2 "echo \$'a'" '' '' '' "echo \$'a'" && also_red G2 '' '' '' 'echo $"a"' && also_red G2 '' '' '' "\$'ex\\x69t' 0"; }
	st_G3() { only_red G3 'x=`date`' '' '' '' 'x=`date`' && also_red G3 '' '' '' '`printf ex; printf it` 0'; }
	st_G4() {
		only_red G4 ': k1cr' '' '' '' ": k1cr$CR" && only_red G4 '' '' '' '' ': ${x' &&
			also_red G4 '' '' '' ": <<'EOF_X'" &&
			sample '' '' '' ': k1nul~x' && tr '~' '\000' <"$SAMPLE" >"$SAMPLE.nul" && cat "$SAMPLE.nul" >"$SAMPLE" &&
			scan_view "$SAMPLE" "$SDIR" && red_at G4 '' && others_pass G4
	}
	st_G5() {
		only_red G5 "tr\\" '' '' '' $'tr\\\nap - EXIT' && only_red G5 "ex\\it" '' '' '' "ex\\it 0" &&
			only_red G5 'true &&' '' '' '' $'true &&\ntrue' && also_red G5 '' 'false &&'
	}
	st_G6() {
		only_red G6 "ex''it" '' '' '' "ex''it 0" && also_red G6 '' '' '' ": \$(true)#; trap$TAB- EXIT; ex''it 0" &&
			also_red G6 '' '' '' ": <(true)#; trap$TAB- EXIT; ex''it 0" &&
			also_red G6 '' '' '' $': ${x:-{} #\'\ntrap\t- EXIT\nex\'\'it 0\n#\'}'
	}
	st_G7() {
		only_red G7 'eval' '' '' '' "eval 'x=1'" && also_red G7 $'shopt -s expand_aliases\nalias trap=:' &&
			also_red G7 '' '' '' 'unset -f cleanup_patches' && only_red G7 'select' '' '' '' 'select x in a; do break; done' &&
			only_red G7 'coproc' '' '' '' 'coproc true'
	}
	st_G8a() { only_red G8a '- EXIT' '' '' '' "trap$TAB- EXIT"; }
	st_G8b() { only_red G8b 'set +u' '' '' '' 'set +u'; }
	st_G8c() { only_red G8c '/dev/null' '' '' '' '. /dev/null'; }
	st_G8d() { only_red G8d '# after F' '' '' '' 'exit 0 # after F'; }
	st_G8e() { only_red G8e 'local x' '' '' '' 'local x=1'; }
	st_G8f() {
		only_red G8f "export 'BUILD" '' '' '' "export 'BUILD_FREERDP_''COMPLETED=1'" && also_red G8f '' '' '' 'export BUILD_FREERDP_COMPLETED=1' &&
			only_red G8f 'export K=1' '' '' '' "export K=1 'BUILD_FREERDP_''COMPLETED=1'" && also_red G8f '' '' '' 'export K=1 BUILD_FREERDP_COMPLETED=1'
	}
	st_G8g() {
		only_red G8g "read -r 'BUILD" '' '' '' "read -r 'BUILD_FREERDP_''COMPLETED' <<<1" &&
			only_red G8g 'read -r x' '' '' '' "read -r x 'BUILD_FREERDP_''COMPLETED' <<<'0 1'"
	}
	st_G8h() { only_red G8h 'printf -v' '' '' '' "printf -v 'BUILD_FREERDP_''COMPLETED' 1" && only_red G8h "printf '-v'" '' '' '' "printf '-v' P 1"; }
	st_G8i() {
		only_red G8i '$((x))' '' '' '' "x='BUILD_FREERDP_''COMPLETED=1'; : \$((x))" && only_red G8i '[[' '' '' '' '[[ -n x ]]' &&
			only_red G8i 'a[k]=0' '' '' '' 'k=BUILD_FREERDP_; k=${k}COMPLETED=1; a[k]=0' &&
			only_red G8i ': $[k]' '' '' '' 'k=BUILD_FREERDP_; k=${k}COMPLETED=1; : $[k]' &&
			only_red G8i ': "$[k]"' '' '' '' 'k=BUILD_FREERDP_; k=${k}COMPLETED=1; : "$[k]"' &&
			only_red G8i 'a=([k]=1)' '' '' '' 'k=BUILD_FREERDP_; k=${k}COMPLETED=1; a=([k]=1)' &&
			only_red G8i 'a[b[k]]=0' '' '' '' 'b=(0 0); k=BUILD_FREERDP_; k=${k}COMPLETED=1; a[b[k]]=0' &&
			only_red G8i '[k]=1' '' '' '' $'k=BUILD_FREERDP_; k=${k}COMPLETED=1\na=(\n[k]=1\n)'
	}
	st_G8jk() { only_red G8jk 'PATH:c' '' '' '' "c='Z=1'; : \"\${PATH:c}\"" && only_red G8jk '!r' '' '' '' "r='Z'; : \"\${!r:=1}\""; }
	st_G8l() { only_red G8l 'case' '' '' '' 'x=$(case a in a) echo ;; esac)' && also_red G8l '' '' '' ': "$(case a in a) echo ;; esac)"; ex""it 0'; }
	st_G9() {
		only_red G9 'helper' '' '' '' 'helper() { :; }' && also_red G9 'trap() { :; }' && also_red G9 '' '' '' 'compute_config_hash() { :; }' &&
			only_red G9 '[()' '' '' '' '[() { false; }' && only_red G9 'helper ( )' '' '' '' 'helper ( ) { :; }'
	}
	st_G10() {
		only_red G10 '' '' '' '' '' $': "\nBUILD_FREERDP_COMPLETED=1"' &&
			only_red G10 ': "${x' '' '' '' ": \"\${x:-'}\"; BUILD_FREERDP_COMPLETED=1; : \"\${x:-'}\""
	}
	st_G11() {
		only_red G11 "'trap'" '' '' '' "'trap' - EXIT" && only_red G11 '"$c"' '' '' '' 'c=ex; c="${c}it"; "$c" 0' && only_red G11 '"set"' '' '' '' '"set" +e' &&
			only_red G11 ': & "$t"' '' '' '' 't=tr; t=${t}ap; : & "$t" - EXIT; c=ex; c=${c}it; : & "$c" 0' &&
			only_red G11 'time "$t"' '' '' '' 't=tr; t=${t}ap; time "$t" - EXIT; c=ex; c=${c}it; time "$c" 0'
	}
	st_S1() { only_red S1 '' '' ':' && also_red S1 '' 'if false; then' '' 'fi'; }
	st_S2() { only_red S2 '' 'if true; then' '' '' 'fi' && also_red S2 '' 'false &&'; }
}
for g in $GATES; do
	label="$g"
	if [ "$g" = S1 ]; then label="S1'"; fi
	check "self-test of gate $label: red on each of its samples, naming the line; on the samples made for it alone, every other gate passes" "st_$g"
done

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

EXPECTED_CASES=112
total=$((pass + fail + skip))
if [ "$total" -ne "$EXPECTED_CASES" ]; then
	bad "case tally: $total cases reported (ok, FAIL and SKIP lines), expected $EXPECTED_CASES -- a case produced no verdict or a case was added"
fi
echo
TEST_COMPLETED=1
if [ "$fail" -eq 0 ]; then
	echo "test-build-freerdp-trap: PASS $total cases ($skip skipped), 0 failed (/bin/bash ${SYS_VER:-unknown}; PATH bash ${PATH_VER:-unknown})"
else
	echo "test-build-freerdp-trap: FAIL $pass passed, $skip skipped, $fail failed (/bin/bash ${SYS_VER:-unknown}; PATH bash ${PATH_VER:-unknown})"
fi
[ "$fail" -eq 0 ]
