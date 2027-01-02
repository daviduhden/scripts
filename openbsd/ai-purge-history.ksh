#!/bin/ksh

set -eu

# Purge selected AI assistant history as the user who owns it.
# Use --dry-run to preview permanent deletion. OpenCode sessions are removed
# through its CLI so the credential database stays in place. The entire
# Crush data directory, including any settings, requires --include-crush-data.
# Swival cleanup targets SWIVAL_PROJECT_HOME or the current project.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# Tool data directories. Each can be overridden from the environment;
# the defaults follow the tools' own conventions. Crush honors XDG_DATA_HOME
# and falls back to ~/.local/share, while Swival state is tied to the current
# project directory unless SWIVAL_PROJECT_HOME points elsewhere.
CODEX_HOME=${CODEX_HOME:-"$HOME/.codex"}
COPILOT_HOME=${COPILOT_HOME:-"$HOME/.copilot"}
CLAUDE_HOME=${CLAUDE_CONFIG_DIR:-"$HOME/.claude"}
OPENCODE_STATE_HOME=${OPENCODE_STATE_HOME:-"${XDG_STATE_HOME:-$HOME/.local/state}/opencode"}
CRUSH_DATA_HOME=${CRUSH_GLOBAL_DATA:-"${XDG_DATA_HOME:-$HOME/.local/share}/crush"}
SWIVAL_PROJECT_HOME=${SWIVAL_PROJECT_HOME:-"$PWD"}

# Normalize DRY_RUN from the environment. Any value other than one of the
# truthy spellings below means a real purge, and the --dry-run option can
# still enable it later.
typeset DRY_RUN INCLUDE_CRUSH
DRY_RUN="${DRY_RUN:-0}"
case "$DRY_RUN" in
1 | true | TRUE | yes | YES | on | ON) DRY_RUN=1 ;;
*) DRY_RUN=0 ;;
esac
INCLUDE_CRUSH=0
SELECTED=''
SELECT_ALL=0

# Help text. ksh's print builtin is used throughout this tree instead of
# echo because its escape and option handling is predictable.
usage() {
	print "Usage: ai-purge-history.ksh [--dry-run|-n] [--include-crush-data] [--help]"
	print ""
	print "Select one or more agents. Without selectors, the default agents are selected."
	print "OpenCode sessions are scoped to the current project on OpenCode 2."
	print ""
	print "  --codex --copilot-cli --claude --opencode --swival"
	print "  --crush               Select Crush (requires --include-crush-data)"
	print "  --all                 Select the default agents"
	print "  --dry-run, -n          Show the paths that would be removed, delete nothing"
	print "  --include-crush-data   Also remove the whole Crush data directory"
	print "  --help, -h             Show this help"
}

# Parse options before anything is deleted. Unknown options print the usage
# text to stderr and exit with status 2.
while [ "$#" -gt 0 ]; do
	case "$1" in
	--dry-run | -n) DRY_RUN=1 ;;
	--include-crush-data) INCLUDE_CRUSH=1 ;;
	--all) SELECT_ALL=1 ;;
	--codex | --copilot-cli | --copilot | --claude | --opencode | --crush | --swival)
		agent=${1#--}
		[ "$agent" != copilot-cli ] || agent=copilot
		SELECTED="$SELECTED $agent"
		;;
	--help | -h)
		usage
		exit 0
		;;
	*)
		print "[ERROR] unknown option: $1" >&2
		usage >&2
		exit 2
		;;
	esac
	shift
done

selected() {
	case " $SELECTED " in
	*" $1 "*) return 0 ;;
	*) return 1 ;;
	esac
}

if [ "$SELECT_ALL" -eq 1 ] && [ -n "$SELECTED" ]; then
	printf '%s\n' '[ERROR] --all cannot be combined with agent selectors.' >&2
	exit 2
fi
EXPLICIT_SELECTION=0
if [ -n "$SELECTED" ]; then
	EXPLICIT_SELECTION=1
else
	SELECTED='codex copilot claude opencode swival'
	if [ "$INCLUDE_CRUSH" -eq 1 ]; then SELECTED="$SELECTED crush"; fi
fi
if selected crush && [ "$INCLUDE_CRUSH" -ne 1 ]; then
	printf '%s\n' '[ERROR] --crush requires --include-crush-data (removes the entire Crush data directory).' >&2
	exit 2
fi
if [ "$INCLUDE_CRUSH" -eq 1 ] && ! selected crush; then
	printf '%s\n' '[ERROR] Select --crush to use --include-crush-data with individual selectors.' >&2
	exit 2
fi

# Delete every path given as an argument. Missing paths are not an error
# because each tool creates only the files it uses.
#
# In dry-run mode, test -e as well as -L so dangling symlinks are reported.
# A real run uses rm -rf, which removes symlinks themselves rather than
# following them, and the leading -- stops a path starting with "-" from
# being read as an option.
validate_remove_path() {
	typeset path="$1"
	case "$path" in
	"") return 1 ;;
	/*) : ;;
	*)
		print "[ERROR] refusing non-absolute path: $path" >&2
		return 1
		;;
	esac
	if [ "$path" = "/" ] || [ "$path" = "$HOME" ] || [ "$path" = "$HOME/" ]; then
		print "[ERROR] refusing protected path: $path" >&2
		return 1
	fi
	case "$path" in
	*/../* | */.. | */./* | */. | *//*)
		print "[ERROR] refusing unnormalized path: $path" >&2
		return 1
		;;
	esac
	return 0
}

remove_paths() {
	typeset path

	for path in "$@"; do
		validate_remove_path "$path" || continue
		if [ "$DRY_RUN" -eq 1 ]; then
			if [ -e "$path" ] || [ -L "$path" ]; then
				print "[DRY-RUN] would remove: $path"
			fi
		else
			rm -rf -- "$path"
		fi
	done
}

# Claude's projects tree also holds auto memory. Select only transcript files.
history_no_symlinks() {
	typeset ancestor="$1"
	validate_remove_path "$ancestor" || return 1
	while [ -n "$ancestor" ]; do
		if [ -L "$ancestor" ]; then
			printf '[ERROR] refusing a history path through a symbolic link: %s\n' "$ancestor" >&2
			return 1
		fi
		ancestor=${ancestor%/*}
	done
}

remove_history_files() {
	typeset path
	for path in "$@"; do
		history_no_symlinks "$path" || return 1
		[ -f "$path" ] || continue
		if [ "$DRY_RUN" -eq 1 ]; then
			printf '[DRY-RUN] would remove: %s\n' "$path"
		else
			rm -f -- "$path" || return 1
		fi
	done
}

purge_claude_history() {
	typeset projects project session subagents
	while [ "${CLAUDE_HOME%/}" != "$CLAUDE_HOME" ]; do
		CLAUDE_HOME=${CLAUDE_HOME%/}
	done
	history_no_symlinks "$CLAUDE_HOME" || return 1
	projects="$CLAUDE_HOME/projects"
	history_no_symlinks "$projects" || return 1
	remove_history_files "$CLAUDE_HOME/history.jsonl" || return 1
	for project in "$projects"/*; do
		[ -L "$project" ] || [ -d "$project" ] || continue
		history_no_symlinks "$project" || return 1
		remove_history_files "$project"/*.jsonl "$project"/*.jsonl.superseded-* || return 1
		for session in "$project"/*; do
			[ "${session##*/}" != memory ] || continue
			[ -L "$session" ] || [ -d "$session" ] || continue
			history_no_symlinks "$session" || return 1
			subagents="$session/subagents"
			history_no_symlinks "$subagents" || return 1
			remove_history_files "$subagents"/*.jsonl || return 1
		done
	done
}

# OpenCode can store credentials alongside sessions. Delete sessions through
# the CLI and validate each complete page of IDs before issuing deletions.
# Sort the IDs so a repeated page signals lack of progress regardless of order.
purge_opencode_history() {
	typeset batch ids previous='' session_id
	if [ "$DRY_RUN" -eq 1 ]; then
		printf '%s\n' '[DRY-RUN] would delete OpenCode sessions through the CLI if available.'
	elif ! command -v opencode >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
		printf '%s\n' '[WARN] OpenCode session cleanup requires opencode and jq.' >&2
		[ "$EXPLICIT_SELECTION" -eq 0 ] || return 1
	else
		while :; do
			if ! batch=$(command opencode session list --max-count 100 --format json 2>/dev/null); then
				printf '%s\n' '[ERROR] OpenCode could not list sessions.' >&2
				return 1
			fi
			# OpenCode 1 may produce no output when no sessions remain.
			[ -n "$batch" ] || break
			if ! ids=$(printf '%s\n' "$batch" | jq -sr '
				if length == 1 and (.[0] | type == "array"
					and all(.[]; type == "object" and (.id | type == "string" and test("^ses_[a-zA-Z0-9]+$")))
					and (map(.id) | length == (unique | length)))
				then .[0] | sort_by(.id) | .[].id else error("invalid session list") end
			' 2>/dev/null); then
				printf '%s\n' '[ERROR] OpenCode returned an invalid session list.' >&2
				return 1
			fi
			[ -n "$ids" ] || break
			if [ "$ids" = "$previous" ]; then
				printf '%s\n' '[ERROR] OpenCode session deletion made no progress.' >&2
				return 1
			fi
			previous=$ids
			while IFS= read -r session_id; do
				if ! command opencode session delete "$session_id" >/dev/null 2>&1; then
					printf '%s\n' '[ERROR] OpenCode could not delete a session.' >&2
					return 1
				fi
			done <<EOF
$ids
EOF
		done
	fi
	remove_history_files "$OPENCODE_STATE_HOME/prompt-history.jsonl"
}

# Pin the verified project state as the working directory for this batch.
# Never resolve the project path again while removing individual entries.
purge_swival_history() {
	typeset state physical entry
	state="$SWIVAL_PROJECT_HOME/.swival"
	history_no_symlinks "$state" || return 1
	[ -e "$state" ] || return 0
	(
		cd -P "$state" || exit 1
		physical=$(pwd -P) || exit 1
		if [ "$physical" != "$state" ]; then
			printf '%s\n' '[ERROR] Swival project path changed.' >&2
			exit 1
		fi
		set -- HISTORY.md HISTORY.md.lock continue.md repl_history memory cache.db audit
		for entry in "$@"; do
			if [ -L "./$entry" ]; then
				printf '[ERROR] Refusing linked Swival entry: %s\n' "$entry" >&2
				exit 1
			fi
		done
		for entry in "$@"; do
			[ -e "./$entry" ] || continue
			if [ "$DRY_RUN" -eq 1 ]; then
				printf '[DRY-RUN] would remove: %s/%s\n' "$state" "$entry"
			else
				/bin/rm -rf -- "./$entry" || exit 1
			fi
		done
	)
}

if selected opencode; then purge_opencode_history; fi
if selected claude; then purge_claude_history; fi
if selected codex; then
	remove_paths "$CODEX_HOME/sessions" "$CODEX_HOME/archived_sessions"
fi
if selected copilot; then
	remove_paths "$COPILOT_HOME/session-state" "$COPILOT_HOME/logs"
fi
if selected crush; then remove_paths "$CRUSH_DATA_HOME"; fi
if selected swival; then purge_swival_history; fi

if [ "$DRY_RUN" -eq 1 ]; then
	print "Dry run complete; no files were removed."
else
	print "AI assistant history purged for OpenBSD"
fi
