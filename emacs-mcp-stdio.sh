#!/usr/bin/env bash
# emacs-mcp-stdio.sh - Connect to Emacs MCP server via stdio transport
#
# Copyright (C) 2025 Laurynas Biveinis
#
# This program is free software: you can redistribute it and/or modify
# it under the terms of the GNU General Public License as published by
# the Free Software Foundation, either version 3 of the License, or
# (at your option) any later version.
#
# This program is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
# GNU General Public License for more details.
#
# You should have received a copy of the GNU General Public License
# along with this program.  If not, see <https://www.gnu.org/licenses/>.

set -eu -o pipefail

# Default values
INIT_FUNCTION=""
STOP_FUNCTION=""
SOCKET=""
SERVER_ID=""
EMACS_MCP_DEBUG_LOG=${EMACS_MCP_DEBUG_LOG:-""}

# Debug logging setup
if [ -n "$EMACS_MCP_DEBUG_LOG" ]; then
	# Verify log file is writable
	if ! touch "$EMACS_MCP_DEBUG_LOG" 2>/dev/null; then
		echo "Error: Cannot write to debug log file: $EMACS_MCP_DEBUG_LOG" >&2
		exit 1
	fi

	# Helper function for debug logging
	mcp_debug_log() {
		local direction="$1"
		local message="$2"
		local timestamp
		timestamp=$(date "+%Y-%m-%d %H:%M:%S")
		echo "[$timestamp] [$$] MCP-${direction}: ${message}" >>"$EMACS_MCP_DEBUG_LOG"
	}

	mcp_debug_log "INFO" "Debug logging enabled"
else
	# No-op function when debug logging is disabled
	mcp_debug_log() {
		:
	}
fi

# Parse command line arguments
while [ $# -gt 0 ]; do
	case "$1" in
	--init-function=*)
		INIT_FUNCTION="${1#--init-function=}"
		shift
		;;
	--stop-function=*)
		STOP_FUNCTION="${1#--stop-function=}"
		shift
		;;
	--socket=*)
		SOCKET="${1#--socket=}"
		shift
		;;
	--server-id=*)
		SERVER_ID="${1#--server-id=}"
		shift
		;;
	*)
		echo "Unknown option: $1" >&2
		echo "Usage: $0 [--init-function=name] [--stop-function=name] [--socket=path] [--server-id=id]" >&2
		exit 1
		;;
	esac
done

# Set socket arguments if provided
if [ -n "$SOCKET" ]; then
	readonly SOCKET_OPTIONS=("-s" "$SOCKET")
	mcp_debug_log "INFO" "Using socket: $SOCKET"
else
	readonly SOCKET_OPTIONS=()
fi

# Run emacsclient with the socket options and arguments $2..., logging the call
# as shell input under label $1 unless it is empty.  Log emacsclient's stderr,
# and also print it if emacsclient fails.  Report a failure without stderr by
# its exit status.
run_emacsclient() {
	local -r label="$1"
	shift
	local -ra client_cmd=(emacsclient "${SOCKET_OPTIONS[@]+"${SOCKET_OPTIONS[@]}"}" "$@")
	[ -z "$label" ] || mcp_debug_log "$label" "${client_cmd[0]}$(printf ' %q' "${client_cmd[@]:1}")"
	local stderr_file client_stderr file_rc=0 client_rc=0
	# emacsclient writes its stderr to a temporary file for this call, open
	# for appending on fd 7 and for reading on fd 8, so that a process that
	# emacsclient or a wrapper leaves running with that stderr does not hold
	# up the call.  On Linux, >/dev/stderr reopens the file and truncates
	# it: appending keeps writes through fd 7 from overwriting what such a
	# writer wrote, and a file for each call keeps it from affecting other
	# calls.  mktemp creates the file for this user only, under a umask
	# that lets this user reopen it, and it is unlinked once open, so that
	# nothing is left behind: the call ends if it cannot be.  The
	# descriptors close with the command substitution that runs this
	# function.
	stderr_file=$(umask 077 && mktemp "${TMPDIR:-/tmp}/mcp-stdio.XXXXXX") || return
	{ exec 7>>"$stderr_file" && exec 8<"$stderr_file"; } || file_rc=$?
	rm -f "$stderr_file" || file_rc=$?
	[ "$file_rc" -eq 0 ] || return "$file_rc"
	"${client_cmd[@]}" 2>&7 7>&- 8<&- || client_rc=$?
	client_stderr=$(cat <&8)
	if [ -n "$client_stderr" ]; then
		mcp_debug_log "EMACSCLIENT-STDERR" "$client_stderr"
		[ "$client_rc" -eq 0 ] || printf '%s\n' "$client_stderr" >&2
	elif [ "$client_rc" -ne 0 ]; then
		local -r message="emacsclient exited with status $client_rc"
		mcp_debug_log "EMACSCLIENT-ERROR" "$message"
		echo "Error: $message" >&2
	fi
	return "$client_rc"
}

# Log init function info if provided
if [ -n "$INIT_FUNCTION" ]; then
	mcp_debug_log "INFO" "Using init function: $INIT_FUNCTION"

	# Derive server-id from init function if not explicitly provided
	# This is a hack for backwards compatibility and will be removed later
	if [ -z "$SERVER_ID" ]; then
		# Extract server-id by removing -mcp-enable suffix
		SERVER_ID="${INIT_FUNCTION%-mcp-enable}"
		mcp_debug_log "INFO" "Derived server-id from init function: $SERVER_ID"
	fi
else
	mcp_debug_log "INFO" "No init function specified"
fi

# Log server-id
if [ -n "$SERVER_ID" ]; then
	mcp_debug_log "INFO" "Using server-id: $SERVER_ID"
else
	# Default to "default" if not specified
	SERVER_ID="default"
	mcp_debug_log "INFO" "Using default server-id: $SERVER_ID"
fi

# Initialize MCP if init function is provided
if [ -n "$INIT_FUNCTION" ]; then
	INIT_OUTPUT=$(run_emacsclient INIT-CALL -e "($INIT_FUNCTION)")
	mcp_debug_log "INIT-OUTPUT" "$INIT_OUTPUT"
else
	mcp_debug_log "INFO" "Skipping init function call (none provided)"
fi

# Process input and print response
while read -r line; do
	# Log the incoming request
	mcp_debug_log "REQUEST" "$line"

	# Base64 encode the raw JSON to avoid emacsclient transport issues
	# with a specific combination of length, UTF-8 characters, and quoting
	# that occurs in Test 5 with the Lithuanian letter 'ą'
	base64_input=$(echo -n "$line" | base64)
	mcp_debug_log "BASE64-INPUT" "$base64_input"

	# Process JSON-RPC request and return the result with UTF-8 encoding
	# Encode the response to base64 to avoid any character encoding issues
	# Handle nil responses from notifications by converting to empty string
	elisp_expr="(base64-encode-string (encode-coding-string (or (mcp-server-lib-process-jsonrpc (base64-decode-string \"$base64_input\") \"$SERVER_ID\") \"\") 'utf-8 t) t)"

	base64_response=$(run_emacsclient "" -e "$elisp_expr")
	mcp_debug_log "BASE64-RESPONSE" "$base64_response"

	# Handle the base64 response - first strip quotes if present
	if [[ "$base64_response" == \"* && "$base64_response" == *\" ]]; then
		# Remove the surrounding quotes
		base64_response="${base64_response:1:${#base64_response}-2}"
		# Unescape any quotes inside
		base64_response="${base64_response//\\\"/\"}"
	fi

	# Decode the base64 content
	formatted_response=$(echo -n "$base64_response" | base64 -d)

	mcp_debug_log "RESPONSE" "$formatted_response"

	# Only output non-empty responses
	if [ -n "$formatted_response" ]; then
		# Output the response
		echo "$formatted_response"
	fi
done

# Stop MCP if stop function is provided
if [ -n "$STOP_FUNCTION" ]; then
	mcp_debug_log "INFO" "Stopping MCP with function: $STOP_FUNCTION"

	STOP_OUTPUT=$(run_emacsclient STOP-CALL -e "($STOP_FUNCTION)")
	mcp_debug_log "STOP-OUTPUT" "$STOP_OUTPUT"
else
	mcp_debug_log "INFO" "Skipping stop function call (none provided)"
fi
