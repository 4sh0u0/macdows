#!/usr/bin/env bash
# check-action-pins.sh: check that every `uses:` line of the workflow files names its action by a
# full commit hash, with the human-readable version in a trailing comment. The rule is written down
# as one comment in .github/workflows/tier1.yml ("Pinned to commit SHA, not a mutable tag"); the
# "Action pin check" step of that workflow runs this script, bare, after its suite.
#
# Usage: Scripts/check-action-pins.sh [FILE...]
#   no FILE   every *.yml and *.yaml directly under .github/workflows/ of this repository
#   FILE...   only those files (each must exist and be readable)
#
# What counts as a `uses:` line: after the leading white space and at most one `- ` are removed,
# the line starts with `uses:`. A line whose first non-blank character is `#` is skipped.
#
# The accepted shapes are closed; anything else is a violation:
#   (a) uses: <owner>/<repo>[/<path>]@<40 lower-case hex digits> # <non-empty note>
#       The note after the hash is part of the rule (it carries the version a reader sees).
#   (b) uses: ./<path inside this repository>   (the repository's own action: nothing to pin; an
#       optional trailing comment is allowed; a path with a .. component is refused, whether or
#       not it would leave the repository)
# Refused, among others: a tag or branch (@v4, @main), a hash of 39 or 41 digits, upper-case hex,
# a quoted value, docker://, a missing or empty trailing comment, a missing `@`.
#
# Floor: every given file must exist and be a readable file (else exit 2, before anything is
# read), and the files together must hold at least one `uses:` line. A check that matched nothing
# does not pass: it prints "read no uses: lines" and exits 1.
#
# Output: one `FILE:LINE: reason` line per violation, then one summary line (files read, `uses:`
# lines read, violations). Exit status: 0 no violation, 1 a violation or nothing read, 2 usage
# or file error.
#
# Known limits (said as they are):
#   - It reads text, not YAML. A line inside a `run: |` block that happens to start with `uses:`
#     is taken for a `uses:` line, so it errs toward a false alarm, not a miss. A `uses:` written
#     on the same line after other text (flow style, `{ uses: x }`), written as `uses :` or with a
#     quoted key (`"uses":`), is not seen.
#   - Composite actions (action.yml) and reusable-workflow files are not in the default set;
#     name them as FILE arguments to have them read.
#   - It does not check that the hash exists upstream, nor that it is the commit of the version
#     the note names; the note is only required to be non-empty.
#   - A `uses:` that continues on the next line (a folded value) is read as what the first line
#     holds and so is refused.
#   - The two no-break-space cases of the suite do not catch the removal of `export LC_ALL=C` when
#     the suite itself is run with LC_ALL=C in its environment (measured: they stay green there).
#
# Written for bash 3.2 (the macOS /bin/bash): no `grep -P`, no `\s`, no bash 4 feature. It sets
# -euo pipefail like Scripts/check-patch-queue.sh and Scripts/upgrade-gate.sh and installs no EXIT
# trap, so there is no completion sentinel to keep; the exit statuses above are explicit `exit`s.
# It sets LC_ALL=C: [[:space:]] follows the locale, and without the setting a no-break space after
# uses: was refused under bash 3.2 and accepted under bash 5.3 (measured with LANG and LC_ALL
# unset: bash 3.2.57 and bash 5.3.20).
set -euo pipefail
export LC_ALL=C

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

usage() {
	echo "usage: check-action-pins.sh [FILE...]" >&2
	echo "  no FILE: every *.yml and *.yaml under .github/workflows/ of this repository" >&2
}

files=()
while [ "$#" -gt 0 ]; do
	case "$1" in
	-h | --help)
		usage
		exit 0
		;;
	--)
		shift
		while [ "$#" -gt 0 ]; do
			files+=("$1")
			shift
		done
		break
		;;
	-?*)
		echo "check-action-pins: unknown option: $1" >&2
		usage
		exit 2
		;;
	*)
		files+=("$1")
		shift
		;;
	esac
done

if [ "${#files[@]}" -eq 0 ]; then
	wf_dir="$REPO_ROOT/.github/workflows"
	if [ ! -d "$wf_dir" ]; then
		echo "check-action-pins: no such directory: $wf_dir" >&2
		exit 2
	fi
	for f in "$wf_dir"/*.yml "$wf_dir"/*.yaml; do
		# An unmatched glob stays literal; a dangling symlink is kept so the readability check names it.
		if [ -e "$f" ] || [ -L "$f" ]; then
			files+=("$f")
		fi
	done
fi

for f in ${files[@]+"${files[@]}"}; do
	if [ ! -f "$f" ] || [ ! -r "$f" ]; then
		echo "check-action-pins: cannot read (missing, not a regular file, or unreadable): $f" >&2
		exit 2
	fi
done

RE_HEX40='^[0-9a-f]{40}$'
RE_HEX40_THEN_HASHMARK='^[0-9a-fA-F]{40}#'
RE_HEX40_ANYCASE='^[0-9a-fA-F]{40}$'
RE_HEX_ANYCASE='^[0-9a-fA-F]+$'
RE_REPO='^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+(/[^[:space:]]+)?$'

n_files=0
n_uses=0
n_bad=0

violation() {
	# violation <file> <line number> <reason>
	printf '%s:%s: %s\n' "$1" "$2" "$3"
	n_bad=$((n_bad + 1))
}

# check_comment <file> <line number> <text after the reference>: the text must be blanks, then
# `#`, a blank and a non-empty note; anything else is reported as a violation.
check_comment() {
	local tail="$3" lead note
	lead="${tail%%[![:space:]]*}"
	tail="${tail#"$lead"}"
	if [ -z "$tail" ]; then
		violation "$1" "$2" "no trailing comment (the version note after the hash is required)"
		return 0
	fi
	if [ "${tail:0:1}" != "#" ]; then
		violation "$1" "$2" "unexpected text after the reference (want ' # <version note>')"
		return 0
	fi
	note="${tail#\#}"
	if [ -z "$note" ] || [ -z "${note//[[:space:]]/}" ]; then
		violation "$1" "$2" "empty trailing comment (the version note is required)"
		return 0
	fi
	case "$note" in
	[[:space:]]*) ;;
	*) violation "$1" "$2" "trailing comment must read '# <version note>' (a blank after the #)" ;;
	esac
	return 0
}

# check_value <file> <line number> <text after `uses:`, leading white space removed>
check_value() {
	local file="$1" ln="$2" val="$3" ref tail repo sha
	if [ -z "$val" ]; then
		violation "$file" "$ln" "empty uses: value"
		return 0
	fi
	case "$val" in
	\"* | \'*)
		violation "$file" "$ln" "quoted value (write the reference bare)"
		return 0
		;;
	docker://*)
		violation "$file" "$ln" "docker:// reference (not pinned to a commit)"
		return 0
		;;
	esac
	ref="${val%%[[:space:]]*}"
	tail="${val#"$ref"}"
	case "$ref" in
	./*)
		if [ "$ref" = "./" ]; then
			violation "$file" "$ln" "local path is empty (want ./<path>)"
			return 0
		fi
		case "/$ref/" in
		*/../*)
			violation "$file" "$ln" "local path has a .. component (it could leave the repository)"
			return 0
			;;
		esac
		case "$ref" in
		*"#"*)
			violation "$file" "$ln" "local path contains # (put a blank before a comment)"
			return 0
			;;
		esac
		tail="${tail#"${tail%%[![:space:]]*}"}"
		if [ -n "$tail" ] && [ "${tail:0:1}" != "#" ]; then
			violation "$file" "$ln" "unexpected text after the local path"
		fi
		return 0
		;;
	esac
	case "$ref" in
	*@*) ;;
	*)
		violation "$file" "$ln" "no @<commit hash> (the action is not pinned)"
		return 0
		;;
	esac
	repo="${ref%%@*}"
	sha="${ref#*@}"
	if ! [[ "$repo" =~ $RE_REPO ]]; then
		violation "$file" "$ln" "not an <owner>/<repo>[/<path>] action reference"
		return 0
	fi
	if [[ "$sha" =~ $RE_HEX40_THEN_HASHMARK ]]; then
		violation "$file" "$ln" "a # right after the commit hash (put a blank before the comment)"
		return 0
	fi
	if ! [[ "$sha" =~ $RE_HEX40 ]]; then
		if [[ "$sha" =~ $RE_HEX40_ANYCASE ]]; then
			violation "$file" "$ln" "commit hash has upper-case hex digits (want lower case)"
		elif [[ "$sha" =~ $RE_HEX_ANYCASE ]]; then
			violation "$file" "$ln" "commit hash has ${#sha} hex digits (want 40)"
		else
			violation "$file" "$ln" "@${sha} is a tag or branch name, not a 40-digit commit hash"
		fi
		return 0
	fi
	check_comment "$file" "$ln" "$tail"
	return 0
}

for f in ${files[@]+"${files[@]}"}; do
	n_files=$((n_files + 1))
	shown="$f"
	lineno=0
	while IFS= read -r line || [ -n "$line" ]; do
		lineno=$((lineno + 1))
		rest="${line#"${line%%[![:space:]]*}"}"
		case "$rest" in
		"" | \#*) continue ;;
		esac
		case "$rest" in
		-[[:space:]]*)
			rest="${rest#-}"
			rest="${rest#"${rest%%[![:space:]]*}"}"
			;;
		esac
		case "$rest" in
		uses:*) ;;
		*) continue ;;
		esac
		n_uses=$((n_uses + 1))
		val="${rest#uses:}"
		case "$val" in
		"" | [[:space:]]*) ;;
		*)
			violation "$shown" "$lineno" "no blank after uses:"
			continue
			;;
		esac
		val="${val#"${val%%[![:space:]]*}"}"
		check_value "$shown" "$lineno" "$val"
	done <"$f"
done

if [ "$n_uses" -eq 0 ]; then
	echo "check-action-pins: ERROR read no uses: lines in $n_files file(s) -- a check that matched nothing does not pass"
	echo "check-action-pins: FAIL: read $n_files files, $n_uses uses: lines, $n_bad violations"
	exit 1
fi
if [ "$n_bad" -ne 0 ]; then
	echo "check-action-pins: FAIL: read $n_files files, $n_uses uses: lines, $n_bad violations"
	exit 1
fi
echo "check-action-pins: PASS: read $n_files files, $n_uses uses: lines, $n_bad violations"
exit 0
