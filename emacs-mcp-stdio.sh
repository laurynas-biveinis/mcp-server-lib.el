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
EMACS_MCP_TIMEOUT=${EMACS_MCP_TIMEOUT:-60}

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

# Larger values can break the watchdog's read -t: bash 3.2 rejects 2^32 and
# more, and macOS setitimer rejects more than 1e8 seconds.
if [[ ! "$EMACS_MCP_TIMEOUT" =~ ^[0-9]{1,8}$ ]]; then
	echo "Error: EMACS_MCP_TIMEOUT must be a whole number of seconds from 0 to 99999999: $EMACS_MCP_TIMEOUT" >&2
	exit 1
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

# Log error message $2 under label $1, and print it.
report_error() {
	mcp_debug_log "$1" "$2"
	echo "Error: $2" >&2
}

# Status of a timed-out call, as from timeout(1), and the script's exit status
# then.
readonly TIMEOUT_STATUS=124

if [ "$EMACS_MCP_TIMEOUT" -eq 0 ]; then
	mcp_debug_log "INFO" "No emacsclient timeout"

	# Replace this shell with command $@, with fd 5 as its stderr.
	# run_emacsclient runs this last in a subshell.  Redirecting in exec
	# without a command leaves bash no copies of the descriptors to save.
	run_with_timeout() {
		exec 2>&5 5>&-
		exec "$@"
	}
else
	mcp_debug_log "INFO" "Using emacsclient timeout: ${EMACS_MCP_TIMEOUT}s"

	# Without job control, a watchdog would kill this script's own process
	# group, which may include its client.
	if ! (set -m) 2>/dev/null; then
		echo "Error: the emacsclient timeout needs a bash with job control; set EMACS_MCP_TIMEOUT=0 for no limit" >&2
		exit 1
	fi

	# emacsclient watchdogs sleep by reading this FIFO on fd 3.  It never
	# has input, and reaches EOF once this script exits for any reason,
	# even by SIGKILL: only the script's main shell keeps it open for
	# writing, on fd 4, which run_emacsclient closes.  fd 4 is opened
	# read-write, as opening either end alone blocks until the other end is
	# open.  Unlike sleep(1), this leaves no child process behind when a
	# watchdog is killed.  The FIFO is made in a directory that mktemp
	# creates for this user only, under a umask that lets this user use it,
	# where no other process can take its name, and the directory is
	# removed once the FIFO is open.
	idle_dir=$(umask 077 && mktemp -d "${TMPDIR:-/tmp}/mcp-idle.XXXXXX")
	idle_rc=0
	{ mkfifo -m 600 "$idle_dir/fifo" && exec 4<>"$idle_dir/fifo" && exec 3<"$idle_dir/fifo"; } || idle_rc=$?
	rm -rf "$idle_dir"
	[ "$idle_rc" -eq 0 ] || exit "$idle_rc"

	# After EMACS_MCP_TIMEOUT seconds, or once this script has exited, kill
	# this watchdog's process group with SIGKILL, which no process in it can
	# ignore.
	kill_after_timeout() {
		read -r -t "$EMACS_MCP_TIMEOUT" _ <&3 || true
		kill -KILL 0
	}

	# Record signal $1, which run_with_timeout received.  Once
	# run_with_timeout has set its job_pid local, kill that job, which can
	# ignore SIGTERM, and die of the signal as without the trap: if this
	# shell exited instead, the shell waiting for it would take a SIGINT as
	# handled and carry on.
	kill_job_on_signal() {
		received_signal=$1
		if [ -n "$job_pid" ]; then
			kill -KILL -- "-$job_pid" || true
			trap - "$received_signal"
			# bash 3.2 has no BASHPID.
			kill -s "$received_signal" "$(exec sh -c 'echo "$PPID"')"
		fi
	}

	# Run command $@, with fd 5 as its stderr, and a watchdog as a job in
	# its own process group, so that killing the job also kills the
	# processes the command starts, such as the client of a wrapper script
	# that does not exec it.  If the command has not finished and closed
	# its stdout in EMACS_MCP_TIMEOUT seconds, the watchdog kills the job's
	# process group, and this returns TIMEOUT_STATUS.  The watchdog also
	# kills it once this script exits.
	run_with_timeout() {
		local job_pid="" job_rc=0 received_signal="" start=$SECONDS
		# Signals sent to the script's process group do not reach the
		# job's.  A SIGHUP or SIGTERM kills the main shell, whose exit
		# makes the watchdog kill the job, but the main shell can
		# outlive a SIGINT or SIGQUIT while the call runs, so pass those
		# on.  run_emacsclient runs this in a subshell, which these
		# traps do not outlive.
		trap 'kill_job_on_signal INT' INT
		trap 'kill_job_on_signal QUIT' QUIT
		# Job control gives the job its own process group, but no longer
		# redirects its stdin from /dev/null.
		set -m
		(
			# The watchdog must keep running to kill the job: a job
			# process that uses the terminal stops the job's process
			# group, as the job is in the background, and pkill -f
			# also sends the watchdog its SIGHUP or SIGTERM.
			trap '' TTIN TTOU HUP TERM
			kill_after_timeout >/dev/null 5>&- &
			watchdog_pid=$!
			trap - TTIN TTOU HUP TERM
			command_rc=0
			# Collect the command's stdout until every process
			# holding it, such as a client that a wrapper runs in
			# the background, closes it.  A timeout kills the whole
			# job, this subshell included.
			command_output=$("$@" 2>&5 3<&- 5>&-) || command_rc=$?
			# The watchdog ignores SIGHUP, SIGINT, SIGQUIT and
			# SIGTERM, and any signal ignored when this script
			# started, but cannot ignore SIGKILL.
			kill -KILL "$watchdog_pid" || true
			# The process that adopts an orphan may never reap it.
			wait "$watchdog_pid" || true
			# Pass the output on only now, as this script may not
			# read it in time, such as while it is stopped.
			printf '%s' "$command_output"
			exit "$command_rc"
		) </dev/null &
		job_pid=$!
		set +m
		# Act on a signal received before job_pid was set.
		[ -z "$received_signal" ] || kill_job_on_signal "$received_signal"
		wait "$job_pid" || job_rc=$?
		# Do not signal the reaped job's process group, whose ID may
		# have been reused.
		trap - INT QUIT
		# The watchdog's SIGKILL gives status 137, no earlier than
		# EMACS_MCP_TIMEOUT seconds after start.
		if [ "$job_rc" -eq 137 ] && [ $((SECONDS - start)) -ge "$EMACS_MCP_TIMEOUT" ]; then
			return "$TIMEOUT_STATUS"
		fi
		return "$job_rc"
	}
fi

# Succeed if exit status $1 of run_emacsclient is from a timeout.
is_timeout() {
	[ "$EMACS_MCP_TIMEOUT" -ne 0 ] && [ "$1" -eq "$TIMEOUT_STATUS" ]
}

# Run emacsclient with the socket options and arguments $2..., logging the call
# as shell input under label $1 unless it is empty.  Log emacsclient's stderr,
# and also print it if emacsclient fails.  Report a failure without stderr by
# its exit status.  Kill emacsclient, report a timeout and return TIMEOUT_STATUS
# if it has not finished and closed its stdout in EMACS_MCP_TIMEOUT seconds,
# unless that is 0.  With a limit, an emacsclient that exits with TIMEOUT_STATUS
# itself, or is killed by SIGKILL once the limit is up, is also reported as
# timed out.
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
	# Unlike redirecting the call, exec leaves bash no copies of the
	# redirected descriptors to save, which processes the call starts could
	# inherit.  Only the main shell may keep the watchdogs' FIFO open for
	# writing.
	exec 4>&-
	# The subshell's own stderr is /dev/null, which keeps what bash itself
	# reports, such as a failed setpgid in a job or a job killed by a
	# signal, out of emacsclient's.
	(
		exec 5>&7 2>/dev/null 7>&- 8<&-
		run_with_timeout "${client_cmd[@]}"
	) || client_rc=$?
	client_stderr=$(cat <&8)
	if [ -n "$client_stderr" ]; then
		mcp_debug_log "EMACSCLIENT-STDERR" "$client_stderr"
		[ "$client_rc" -eq 0 ] || printf '%s\n' "$client_stderr" >&2
	fi
	if is_timeout "$client_rc"; then
		report_error "TIMEOUT" "emacsclient timed out after ${EMACS_MCP_TIMEOUT}s"
	elif [ "$client_rc" -ne 0 ] && [ -z "$client_stderr" ]; then
		report_error "EMACSCLIENT-ERROR" "emacsclient exited with status $client_rc"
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

# Stop MCP if a stop function is provided.
call_stop_function() {
	if [ -n "$STOP_FUNCTION" ]; then
		mcp_debug_log "INFO" "Stopping MCP with function: $STOP_FUNCTION"

		STOP_OUTPUT=$(run_emacsclient STOP-CALL -e "($STOP_FUNCTION)") || return
		mcp_debug_log "STOP-OUTPUT" "$STOP_OUTPUT"
	else
		mcp_debug_log "INFO" "Skipping stop function call (none provided)"
	fi
}

# Initialize MCP if init function is provided.  A failed init function call
# ends the script without calling the stop function: over a local socket,
# Emacs drops a timed-out call that it has not started, and the stop function
# could then release what another stdio script registered for the same server
# ID.  Over TCP, Emacs still runs such a call, which then keeps its
# registration.
if [ -n "$INIT_FUNCTION" ]; then
	INIT_OUTPUT=$(run_emacsclient INIT-CALL -e "($INIT_FUNCTION)")
	mcp_debug_log "INIT-OUTPUT" "$INIT_OUTPUT"
else
	mcp_debug_log "INFO" "Skipping init function call (none provided)"
fi

# The server id goes into the Elisp source base64-encoded, like each request,
# so quotes or backslashes in it are not read as Elisp string syntax
server_id_base64=$(printf '%s' "$SERVER_ID" | base64)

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
	elisp_expr="(base64-encode-string (encode-coding-string (or (mcp-server-lib-process-jsonrpc (base64-decode-string \"$base64_input\") (decode-coding-string (base64-decode-string \"$server_id_base64\") 'utf-8-unix)) \"\") 'utf-8 t) t)"

	base64_response=$(run_emacsclient "" -e "$elisp_expr") || {
		request_rc=$?
		# After a timeout, call the stop function as at end of input.
		if is_timeout "$request_rc"; then
			call_stop_function || true
		fi
		exit "$request_rc"
	}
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

call_stop_function
