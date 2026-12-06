# shellcheck shell=bash
# Source this file in interactive Bash to enable vi key bindings and export
# editor defaults when EDITOR or VISUAL is unset or empty.
#
# See the LICENSE file at the top of the project tree for copyright
# and license details.

# If this is not an interactive shell, do nothing. Use return rather than
# exit so sourcing from a non-interactive context does not terminate it.
case $- in
*i*) ;;
*) return 0 ;;
esac

# Make sure we are running in Bash before using Bash-only settings.
[ -n "${BASH_VERSION-}" ] || return 0

set -o vi

# Set EDITOR / VISUAL only if they are not defined yet. The := form also
# treats an empty value as unset; export both so child programs inherit them.
: "${EDITOR:=vim}"
: "${VISUAL:=kak}"
export EDITOR VISUAL
