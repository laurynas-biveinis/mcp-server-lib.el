#!/bin/bash
# emacs-mcp-stdio-test.sh - Test the MCP stdio adapter

set -eu -o pipefail

check_log_contains() {
	local -r log="$1"
	local -r pattern="$2"
	local -r err_msg="$3"

	if ! grep -q "$pattern" "$log"; then
		echo "$TEST_CASE"
		echo "FAIL: $err_msg: $log"
		exit 1
	fi
}

check_log_not_contains() {
	local -r log="$1"
	local -r pattern="$2"
	local -r err_msg="$3"

	if grep -q "$pattern" "$log"; then
		echo "$TEST_CASE"
		echo "FAIL: $err_msg: $log"
		exit 1
	fi
}

verify_handshake_sequence() {
	local -r debug_log="$1"

	# Verify from the log file that all requests were processed
	local -r init_count=$(grep -c "MCP-REQUEST.*$INIT_REQUEST" "$debug_log")
	local -r notification_count=$(grep -c "MCP-REQUEST.*$NOTIFICATION" "$debug_log")
	local -r tools_count=$(grep -c "MCP-REQUEST.*$TOOLS_REQUEST" "$debug_log")

	# All three requests should be processed in a correct implementation
	if [ "$init_count" -ne 1 ] || [ "$notification_count" -ne 1 ] || [ "$tools_count" -ne 1 ]; then
		echo "$TEST_CASE"
		echo "FAIL: Not all requests in the handshake sequence were processed"
		echo "Init request count: $init_count"
		echo "Notification count: $notification_count"
		echo "Tools request count: $tools_count"
		cat "$debug_log"
		exit 1
	fi
}

check_exit_code() {
	local -r expected="$1"
	local -r actual="$2"

	if [ "$actual" -ne "$expected" ]; then
		echo "$TEST_CASE"
		echo "FAIL: Expected exit code $expected, got $actual"
		exit 1
	fi
}

check_initialize_response() {
	local -r response="$1"

	if [[ "$response" != '{"jsonrpc":"2.0","id":1,"result":'* ]]; then
		echo "$TEST_CASE"
		echo "FAIL: Expected an initialize response, got: $response"
		exit 1
	fi
}

# Run command $@ every 0.2 seconds until it succeeds, at most MAX_TRIES times.
# Return 1 if it never does.  With a leading "!", wait for it to fail instead.
wait_until() {
	local negate=""
	local tries=0

	if [ "$1" = "!" ]; then
		negate=1
		shift
	fi
	until if [ -n "$negate" ]; then ! "$@"; else "$@"; fi; do
		tries=$((tries + 1))
		[ "$tries" -lt "$MAX_TRIES" ] || return 1
		sleep 0.2
	done
}

# Fail if a stdio script or emacsclient process for the test server is still
# running after MAX_TRIES polls.  A script can exit before the processes of its
# killed call have exited.
check_no_leftover_processes() {
	local pgrep_rc=0

	wait_until ! pgrep -f "$LEFTOVER_PROCESS_PATTERN" >/dev/null || true
	pgrep -l -f "$LEFTOVER_PROCESS_PATTERN" || pgrep_rc=$?
	if [ "$pgrep_rc" -ne 1 ]; then
		echo "$TEST_CASE"
		echo "FAIL: Processes left running, listed above (pgrep exit code $pgrep_rc)"
		exit 1
	fi
}

# Fail if a process of process group $1 is still running after MAX_TRIES polls,
# killing the group with SIGKILL, as its processes may ignore SIGTERM.
check_process_group_ended() {
	local -r group="$1"
	local pgrep_rc=0

	wait_until ! pgrep -g "$group" >/dev/null || true
	pgrep -l -g "$group" || pgrep_rc=$?
	if [ "$pgrep_rc" -ne 1 ]; then
		kill -KILL -- -"$group" 2>/dev/null || true
		echo "$TEST_CASE"
		echo "FAIL: Processes left running in process group $group, listed above (pgrep exit code $pgrep_rc)"
		exit 1
	fi
}

# Start command $@ in its own process group, as a terminal job would be, with
# input INIT_REQUEST, output in stdio-response.txt and stderr in
# stdio-stderr.txt.  Set stdio_pid to its PID.
start_stdio_job() {
	set -m
	"$@" <<<"$INIT_REQUEST" >stdio-response.txt 2>stdio-stderr.txt &
	stdio_pid=$!
	set +m
}

# Wait for the emacsclient process matching pattern $1 to start, and set
# client_group to its process group ID.
wait_for_client_group() {
	local -r pattern="$1"
	local client_pid

	if ! wait_until pgrep -f "$pattern" >/dev/null; then
		echo "$TEST_CASE"
		echo "FAIL: emacsclient did not start"
		exit 1
	fi
	client_pid=$(pgrep -f "$pattern")
	client_group=$(($(ps -o pgid= -p "$client_pid")))
}

# Wait for the stdio script with PID $1 to exit, and set stdio_rc to its exit
# status.  If it does not exit within MAX_TRIES polls, kill $2..., given as kill
# arguments, with SIGKILL, and fail.
wait_for_stdio_exit() {
	local -r pid="$1"
	shift

	if ! wait_until ! kill -0 "$pid" 2>/dev/null; then
		kill -KILL -- "$@" 2>/dev/null || true
		echo "$TEST_CASE"
		echo "FAIL: stdio script did not exit"
		exit 1
	fi
	stdio_rc=0
	wait "$pid" || stdio_rc=$?
}

# Feed $2 to the stdio script, run with the remaining arguments, while Emacs is
# stopped, and check that a 1-second EMACS_MCP_TIMEOUT makes it exit with
# status 124, print exactly $1 on stderr, and leave no processes behind.
check_times_out_on_stopped_emacs() {
	local -r expected_stderr="$1"
	local -r input="$2"
	shift 2
	local stdio_rc

	debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
	kill -STOP "$EMACS_PID"
	printf '%s' "$input" | EMACS_MCP_TIMEOUT=1 EMACS_MCP_DEBUG_LOG="$debug_log_file" \
		$STDIO_CMD "$@" >/dev/null 2>stdio-stderr.txt &
	local -r stdio_pid=$!
	# Bound the wait here too, so that a missing timeout fails the test
	# instead of hanging it.
	wait_for_stdio_exit "$stdio_pid" "$stdio_pid"

	check_exit_code 124 "$stdio_rc"
	check_stderr "$expected_stderr"
	rm stdio-stderr.txt
	check_log_contains "$debug_log_file" "MCP-TIMEOUT: emacsclient timed out after 1s" \
		"Debug log doesn't record the timeout"
	check_log_not_contains "$debug_log_file" "MCP-[A-Z]*-OUTPUT:" \
		"Debug log shows output of a call to the stopped Emacs"
	rm "$debug_log_file"
	# Check while Emacs is stopped, so that no leftover client can finish.
	check_no_leftover_processes
	kill -CONT "$EMACS_PID"
}

# Fail unless stdio-stderr.txt is $1 followed by a newline, or empty if $1 is.
check_stderr() {
	local -r expected="$1"

	if ! { [ -z "$expected" ] || printf '%s\n' "$expected"; } | cmp -s - stdio-stderr.txt; then
		echo "$TEST_CASE"
		echo "FAIL: Expected stderr '$expected', got:"
		cat stdio-stderr.txt
		exit 1
	fi
}

# Fail unless stdio-stderr.txt is exactly one line, matching ^$1 and ending in a
# newline.
check_stderr_one_line() {
	local -r pattern="$1"
	local stderr_newlines stderr_lines

	stderr_newlines=$(wc -l <stdio-stderr.txt)
	# Unlike wc -l, grep -c also counts a last line without a newline.
	stderr_lines=$(grep -c '' stdio-stderr.txt) || true
	if [ "$stderr_newlines" -ne 1 ] || [ "$stderr_lines" -ne 1 ] ||
		! grep -q "^$pattern" stdio-stderr.txt; then
		echo "$TEST_CASE"
		echo "FAIL: Expected one stderr line matching '$pattern', got:"
		cat stdio-stderr.txt
		exit 1
	fi
}

# Fail if directory $1, a TMPDIR given to the stdio script, is not empty.
# Remove it otherwise.
check_no_files_left() {
	local -r dir="$1"
	local left_files

	left_files=$(ls -A "$dir")
	if [ -n "$left_files" ]; then
		echo "$TEST_CASE"
		echo "FAIL: stdio script left temporary files: $left_files"
		exit 1
	fi
	rmdir "$dir"
}

# Run the stdio script with stdin $2 and arguments $3..., and check that it
# exits with 1, prints a line with an emacsclient error matching $1 and nothing
# else, and logs that error.
check_reports_failed_call() {
	local -r error_pattern="$1"
	local -r input="$2"
	shift 2
	local stdio_rc=0

	debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
	printf '%s' "$input" | EMACS_MCP_DEBUG_LOG="$debug_log_file" $STDIO_CMD "$@" \
		>/dev/null 2>stdio-stderr.txt || stdio_rc=$?
	check_exit_code 1 "$stdio_rc"
	check_stderr_one_line "$error_pattern"
	check_log_contains "$debug_log_file" "MCP-EMACSCLIENT-STDERR: $error_pattern" \
		"Debug log doesn't contain emacsclient's error"
	rm stdio-stderr.txt "$debug_log_file"
}

# Make a stub command $1 with sh body $2 in a new directory, stub_dir.
make_stub_command() {
	stub_dir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stub-$$-XXXXXX")
	add_stub_command "$1" "$2"
}

# Add a stub command $1 with sh body $2 to stub_dir.
add_stub_command() {
	printf '#!/bin/sh\n%s\n' "$2" >"$stub_dir/$1"
	chmod +x "$stub_dir/$1"
}

# Make a stub command $1 in a new directory, stub_dir, that runs sh commands
# $2, then the real $1 as real/$1 without exec, followed by sh text $3.  The
# real command keeps its name, which a multicall binary such as uutils
# coreutils requires.
make_command_wrapper() {
	local -r command_name="$1"
	local real_command
	real_command=$(command -v "$command_name")
	make_stub_command "$command_name" "$2\"\${0%/*}/real/$command_name\" \"\$@\"$3"
	mkdir "$stub_dir/real"
	ln -s "$real_command" "$stub_dir/real/$command_name"
}

# Run the stdio script with stdin $5, --init-function=ignore, arguments $6...,
# and a stub emacsclient with sh body $1, and check that it exits with $2,
# prints exactly $3 on stderr, logs a line matching $4, and leaves its TMPDIR
# empty.
check_stub_emacsclient_call() {
	local -r stub_body="$1"
	local -r expected_rc="$2"
	local -r expected_stderr="$3"
	local -r log_pattern="$4"
	local -r input="$5"
	shift 5
	local stdio_rc=0

	make_stub_command emacsclient "$stub_body"
	debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	printf '%s' "$input" | PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" EMACS_MCP_DEBUG_LOG="$debug_log_file" \
		$STDIO_CMD --init-function=ignore "$@" 2>stdio-stderr.txt || stdio_rc=$?
	check_exit_code "$expected_rc" "$stdio_rc"
	check_stderr "$expected_stderr"
	check_log_contains "$debug_log_file" "$log_pattern" "Debug log doesn't contain '$log_pattern'"
	check_no_files_left "$stdio_tmpdir"
	rm -r "$stub_dir"
	rm stdio-stderr.txt "$debug_log_file"
}

# Run the stdio script with a 1-second EMACS_MCP_TIMEOUT through a stub
# emacsclient that starts a process in another process group, with sh
# redirections $1, and returns at once.  Check that the script exits with status
# $2, prints exactly $3 on stderr, and leaves no files behind.
check_call_leaving_process() {
	local -r redirections="$1"
	local -r expected_rc="$2"
	local -r expected_stderr="$3"
	local stdio_rc

	make_stub_command emacsclient "bash -c 'set -m; sleep 30 $redirections & echo \$! >\"\$0\"' \"\${0%/*}/$STUB_HELPER_PID_FILE\"
echo t"
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=1 TMPDIR="$stdio_tmpdir" $STDIO_CMD --init-function=ignore \
		</dev/null >/dev/null 2>stdio-stderr.txt &
	local -r stdio_pid=$!
	# Bound the wait, so that a script waiting for that process fails the
	# test before the process exits.
	wait_for_stdio_exit "$stdio_pid" "$stdio_pid"
	check_exit_code "$expected_rc" "$stdio_rc"
	check_stderr "$expected_stderr"
	check_no_files_left "$stdio_tmpdir"
	kill "$(cat "$stub_dir/$STUB_HELPER_PID_FILE")"
	rm -r "$stub_dir"
	rm stdio-stderr.txt
}

run_emacs_function() {
	local -r func_name="$1"
	local -r err_msg="$2"
	local func_output
	local func_return_code=0

	# Capture the status without tripping set -e, so the FAIL message below prints
	func_output=$(emacsclient -s "$TEST_SERVER_NAME" -e "($func_name)") || func_return_code=$?

	if [ $func_return_code -ne 0 ] || [ "$func_output" != "t" ]; then
		echo "FAIL: $err_msg, got output: $func_output, return code: $func_return_code"
		exit 1
	fi
}

TESTS_RUN=0

# The stdio script runs under whichever bash its "env bash" shebang finds.
echo "(stdio script bash: $(env bash -c "echo \"\$BASH_VERSION\""))"

readonly TEST_SERVER_NAME="mcp-test-server-$$"
readonly STDIO_SCRIPT="./emacs-mcp-stdio.sh"
readonly STDIO_CMD="$STDIO_SCRIPT --socket=$TEST_SERVER_NAME"
# These match the test server's socket given by name or by path.
readonly CLIENT_PROCESS_PATTERN="emacsclient -s (.*/)?$TEST_SERVER_NAME( |\$)"
readonly LEFTOVER_PROCESS_PATTERN="emacs-mcp-stdio\.sh --socket=(.*/)?$TEST_SERVER_NAME( |\$)|$CLIENT_PROCESS_PATTERN"
readonly TIMEOUT_ERROR="Error: emacsclient timed out after 1s"
# A stub records the PID of a helper it leaves running in this file in stub_dir.
readonly STUB_HELPER_PID_FILE="helper.pid"
# Test the stdio script's defaults, not the caller's settings.
unset EMACS_MCP_DEBUG_LOG EMACS_MCP_TIMEOUT

emacs -Q --daemon="$TEST_SERVER_NAME" --load "$(pwd)/mcp-server-lib-metrics.el" --load "$(pwd)/mcp-server-lib.el" --load "$(pwd)/mcp-server-lib-commands.el" --eval "(mcp-server-lib-start)" 2>/dev/null &
readonly SERVER_PID=$!

# shellcheck disable=SC2317,SC2329  # Called by trap
cleanup() {
	[ -n "${debug_log_file:-}" ] && [ -f "$debug_log_file" ] && rm -f "$debug_log_file"
	[ -z "${socket_dir:-}" ] || rm -rf "$socket_dir"
	if [ -n "${stub_dir:-}" ]; then
		# A failed test can leave a stub's helper running.
		[ ! -f "$stub_dir/$STUB_HELPER_PID_FILE" ] || kill "$(cat "$stub_dir/$STUB_HELPER_PID_FILE")" 2>/dev/null || true
		rm -rf "$stub_dir"
	fi
	[ -z "${stdio_tmpdir:-}" ] || rm -rf "$stdio_tmpdir"
	[ -z "${fd_dir:-}" ] || rm -rf "$fd_dir"
	rm -f "stdio-response.txt" "stdio-stderr.txt"
	# A test that fails while Emacs is stopped must not hang the cleanup.
	[ -z "${EMACS_PID:-}" ] || kill -CONT "$EMACS_PID" 2>/dev/null || true
	emacsclient -s "$TEST_SERVER_NAME" -e "(kill-emacs)" >/dev/null 2>&1 || true
	wait "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT

readonly MAX_TRIES=50
if ! wait_until emacsclient -s "$TEST_SERVER_NAME" -e 't' >/dev/null 2>&1; then
	echo "ERROR: Server failed to start"
	exit 1
fi

SERVER_SOCKET=$(emacsclient -s "$TEST_SERVER_NAME" -e '(expand-file-name server-name server-socket-dir)')
SERVER_SOCKET=${SERVER_SOCKET//\"/}
readonly SERVER_SOCKET
# SERVER_PID is the launcher, which exits once the daemon is up.
EMACS_PID=$(emacsclient -s "$TEST_SERVER_NAME" -e '(emacs-pid)')
readonly EMACS_PID

TEST_CASE="Test case 1: MCP protocol handshake sequence"

# Create a log file for debugging
debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX.log")

# These are the three messages in the MCP protocol handshake
INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIFICATION='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_REQUEST='{"jsonrpc":"2.0","method":"tools/list","id":2}'

# Send all three requests to the script - this should complete successfully
set +e
RESPONSE=$(printf "%s\n%s\n%s\n" "$INIT_REQUEST" "$NOTIFICATION" "$TOOLS_REQUEST" |
	EMACS_MCP_DEBUG_LOG="$debug_log_file" $STDIO_CMD)
CMD_EXIT_CODE=$?
set -e
if [ $CMD_EXIT_CODE -ne 0 ]; then
	echo "STDIO command failed with exit code: $CMD_EXIT_CODE"
	echo "Debug output may help identify the issue:"
	cat "$debug_log_file"
fi

# Verify all handshake requests were processed
verify_handshake_sequence "$debug_log_file"

# Check that we got responses to both initialize and tools/list requests
# We should have two lines in the output, one for each response
LINE_COUNT=$(echo "$RESPONSE" | wc -l)
if [ "$LINE_COUNT" -ne 2 ]; then
	echo "$TEST_CASE"
	echo "FAIL: Expected 2 response lines (initialize and tools/list), got $LINE_COUNT"
	echo "Response: $RESPONSE"
	rm -f "$debug_log_file"
	exit 1
fi

# Now extract the tools/list response (second line)
TOOLS_RESPONSE=$(echo "$RESPONSE" | tail -n 1)

# Check against the expected response format for tools/list
readonly EXPECTED_TOOLS='{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'

if [ "$TOOLS_RESPONSE" != "$EXPECTED_TOOLS" ]; then
	echo "$TEST_CASE"
	echo "FAIL: tools/list response doesn't match expected"
	echo "Expected: $EXPECTED_TOOLS"
	echo "Actual: $TOOLS_RESPONSE"
	rm -f "$debug_log_file"
	exit 1
fi

# Clean up
rm -f "$debug_log_file"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 2: Debug logging with init and stop functions, default socket"

readonly INIT_FUNCTION="mcp-server-lib-start"
readonly STOP_FUNCTION="mcp-server-lib-stop"

# Stop MCP for this test as we want to test explicit init/stop functions
run_emacs_function "mcp-server-lib-stop" "Failed to stop MCP"

debug_log_file=$(mktemp /tmp/mcp-debug-$$-XXXXXX.log)

# These are the three messages in the MCP protocol handshake
INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIFICATION='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_REQUEST='{"jsonrpc":"2.0","method":"tools/list","id":2}'

# Send all three requests to the script with the init and stop functions.  Run
# it without --socket, as the README does, and have emacsclient find the test
# server through EMACS_SOCKET_NAME instead.
printf "%s\n%s\n%s\n" "$INIT_REQUEST" "$NOTIFICATION" "$TOOLS_REQUEST" |
	EMACS_MCP_DEBUG_LOG="$debug_log_file" EMACS_SOCKET_NAME="$TEST_SERVER_NAME" \
		$STDIO_SCRIPT --init-function="$INIT_FUNCTION" --stop-function="$STOP_FUNCTION" >stdio-response.txt

if [ ! -f "$debug_log_file" ]; then
	echo "$TEST_CASE"
	echo "FAIL: Debug log file was not created: $debug_log_file"
	exit 1
fi

# Verify all handshake requests were processed
verify_handshake_sequence "$debug_log_file"

# Check that we got responses to both initialize and tools/list requests
# We should have two lines in the output, one for each response
LINE_COUNT=$(wc -l <stdio-response.txt)
if [ "$LINE_COUNT" -ne 2 ]; then
	echo "$TEST_CASE"
	echo "FAIL: Expected 2 response lines (initialize and tools/list), got $LINE_COUNT"
	echo "Response: $(cat stdio-response.txt)"
	exit 1
fi

# Now extract the tools/list response (second line)
TOOLS_RESPONSE=$(tail -n 1 stdio-response.txt)

# Check against the expected response format for tools/list
readonly EXPECTED_TOOLS_2='{"jsonrpc":"2.0","id":2,"result":{"tools":[]}}'

if [ "$TOOLS_RESPONSE" != "$EXPECTED_TOOLS_2" ]; then
	echo "$TEST_CASE"
	echo "FAIL: tools/list response doesn't match expected"
	echo "Expected: $EXPECTED_TOOLS_2"
	echo "Actual: $TOOLS_RESPONSE"
	exit 1
fi

# Check for responses from the handshake in the debug log
check_log_contains "$debug_log_file" "MCP-BASE64-RESPONSE" "Debug log doesn't contain the Base64 response from emacsclient"
check_log_contains "$debug_log_file" "MCP-RESPONSE" "Debug log doesn't contain the formatted response"

# Verify basic entries that should always exist
check_log_contains "$debug_log_file" "MCP-INFO:.*init function\|No init function specified" "Debug log doesn't contain the init function info"
check_log_contains "$debug_log_file" "MCP-INFO:.*Stopping MCP with function\|No stop function specified" "Debug log doesn't contain the stop function info"
check_log_contains "$debug_log_file" 'MCP-INIT-CALL: emacsclient  *-e ' "Debug log doesn't show the init call without a socket option"
check_log_contains "$debug_log_file" 'MCP-STOP-CALL: emacsclient  *-e ' "Debug log doesn't show the stop call without a socket option"

# Verify that call/response cycle works
check_log_contains "$debug_log_file" "MCP-REQUEST:" "Debug log doesn't contain the request"
check_log_contains "$debug_log_file" "MCP-RESPONSE:" "Debug log doesn't contain the response"

if ! grep -q -E '\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]' "$debug_log_file"; then
	echo "$TEST_CASE"
	echo "FAIL: Debug log doesn't contain timestamps: $debug_log_file"
	exit 1
fi

rm "$debug_log_file"
rm -f "stdio-response.txt"
TESTS_RUN=$((TESTS_RUN + 1))

# Start MCP again after the test
run_emacs_function "mcp-server-lib-start" "Failed to restart MCP"

TEST_CASE="Test case 3: Debug logging without init and stop functions"

# Test without init and stop functions
debug_log_file=$(mktemp /tmp/mcp-debug-$$-XXXXXX.log)

# These are the three messages in the MCP protocol handshake
INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIFICATION='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_REQUEST='{"jsonrpc":"2.0","method":"tools/list","id":3}'

# Send all three requests to the script
printf "%s\n%s\n%s\n" "$INIT_REQUEST" "$NOTIFICATION" "$TOOLS_REQUEST" | EMACS_MCP_DEBUG_LOG="$debug_log_file" \
	$STDIO_CMD >stdio-response.txt

if [ ! -f "$debug_log_file" ]; then
	echo "$TEST_CASE"
	echo "FAIL: Debug log file was not created: $debug_log_file"
	exit 1
fi

# Verify all handshake requests were processed
verify_handshake_sequence "$debug_log_file"

check_log_contains "$debug_log_file" "MCP-REQUEST" "Debug log doesn't contain the request"
check_log_contains "$debug_log_file" "MCP-BASE64-RESPONSE" "Debug log doesn't contain the Base64 response from emacsclient"
check_log_contains "$debug_log_file" "MCP-RESPONSE" "Debug log doesn't contain the formatted response"

# Verify we don't see init/stop function calls
check_log_not_contains "$debug_log_file" "MCP-INIT-CALL:" "Debug log contains init function call when it shouldn't"
check_log_not_contains "$debug_log_file" "MCP-STOP-CALL:" "Debug log contains stop function call when it shouldn't"

check_log_contains "$debug_log_file" "MCP-INFO: Using emacsclient timeout: 60s" "Debug log doesn't contain the emacsclient timeout"

# Verify info messages about skipping init or logging without init
check_log_contains "$debug_log_file" "MCP-INFO:.*Skipping init function call\|No init function specified" "Debug log doesn't contain the init function skip message"

# Verify info messages about skipping stop or stopping with function
check_log_contains "$debug_log_file" "MCP-INFO:.*Skipping stop function call\|Stopping MCP with function" "Debug log doesn't contain the stop function skip/use message"

if ! grep -q -E '\[[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}\]' "$debug_log_file"; then
	echo "$TEST_CASE"
	echo "FAIL: Debug log doesn't contain timestamps: $debug_log_file"
	exit 1
fi

# Check that we got responses to both initialize and tools/list requests
# We should have two lines in the output, one for each response
LINE_COUNT=$(wc -l <stdio-response.txt)
if [ "$LINE_COUNT" -ne 2 ]; then
	echo "$TEST_CASE"
	echo "FAIL: Expected 2 response lines (initialize and tools/list), got $LINE_COUNT"
	echo "Response: $(cat stdio-response.txt)"
	exit 1
fi

rm "$debug_log_file"
rm -f "stdio-response.txt"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 4: Debug logging with invalid path"

INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'

if echo "$INIT_REQUEST" | EMACS_MCP_DEBUG_LOG="/non-existent-dir/mcp-debug.log" \
	$STDIO_CMD >stdio-response.txt 2>/dev/null; then
	echo "$TEST_CASE"
	echo "FAIL: Script should exit with error when log path is invalid"
	exit 1
fi
rm -f "stdio-response.txt"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 5: Special character escaping test"

emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (defun mcp-test--quote-string ()
    \"Return a test string with a double quote and newline.\"
    \"\\\"\n\")

  (mcp-server-lib-register-tool #'mcp-test--quote-string
    :id \"test-quote-string\"
    :description \"Returns a test string with special characters\")
)
" >/dev/null

INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIFICATION='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_CALL="{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":4,\"params\":{\"name\":\"test-quote-string\"}}"

printf "%s\n%s\n%s\n" "$INIT_REQUEST" "$NOTIFICATION" "$TOOLS_CALL" | $STDIO_CMD >stdio-response.txt

if ! grep -q '"text":"\\"\\n"' stdio-response.txt; then
	echo "$TEST_CASE"
	echo "FAIL: Final response doesn't have properly unescaped quote and newline"
	exit 1
fi
rm -f "stdio-response.txt"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 6: Original failing payload test"

emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (defun mcp-test--original-payload ()
    \"Return the exact original payload that caused the issue.\"
    \"** aaa bbbbbbbbb ccccccc ddd eeeee ffffff                                :@ggggggggg:\\n   https://hhhhhh.iii/jjjjjjjjjjj/kkkkkkkkk/llllll/387\\n   mmmmmmmmm nnn oooooą pp qqqqq\\n** rr s tt uuuu++ vvvvvv wwww xxxx                                       :@yyyyyyyyy:\\n:zzzzzzz:\\n- aaaaa \\\"bbbb\\\"       cccc \\\"dddd\\\"       [1234-56-78 eee 90:12]\\n- fffff \\\"gggg\\\"       hhhh \\\"iiii\\\"       [1234-56-78 jjj 90:12]\\n- kkkkk \\\"llll\\\"       mmmm              [3456-78-90 nnn 12:34]\\n- nnnnn \\\"oooo\\\"       pppp              [5678-90-12 qqq 34:56]\\nrrrrr: [7890-12-34 sss 56:78]--[9012-34-56 ttt 78:90] =>  1:23\\n:uuu:\\nvvvvvv wwwwww xxxxxx yyyyyyyy zzz ~aaa::bbbbb~\\n\")

  (mcp-server-lib-register-tool #'mcp-test--original-payload
    :id \"test-original-payload\"
    :description \"Returns the exact original payload that caused the issue\")
)
" >/dev/null

INIT_REQUEST='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{"roots":{}},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIFICATION='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_CALL="{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"id\":5,\"params\":{\"name\":\"test-original-payload\"}}"

debug_log_file=$(mktemp /tmp/mcp-debug-$$-XXXXXX.log)
printf "%s\n%s\n%s\n" "$INIT_REQUEST" "$NOTIFICATION" "$TOOLS_CALL" |
	EMACS_MCP_DEBUG_LOG="$debug_log_file" $STDIO_CMD >stdio-response.txt 2>/dev/null

# Check for valid content (should have multibyte character)
# and absence of unwanted output (unknown message errors)
check_log_contains "stdio-response.txt" "oooooą pp qqqqq" "Response doesn't contain expected content with multibyte character"
check_log_not_contains "stdio-response.txt" "\*ERROR\*: Unknown message" "Base64 encoding failed to prevent unknown message errors"

rm "$debug_log_file"
rm -f "stdio-response.txt"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 7: Multi-server tool isolation via --server-id"

# Setup: Register same tool ID to two different servers with different handlers
emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (defun mcp-test--server1-handler ()
    \"Handler for server1\"
    \"result-from-server1\")

  (defun mcp-test--server2-handler ()
    \"Handler for server2\"
    \"result-from-server2\")

  (mcp-server-lib-register-tool
   #'mcp-test--server1-handler
   :id \"multi-server-tool\"
   :description \"Test tool\"
   :server-id \"stdio-server1\")

  (mcp-server-lib-register-tool
   #'mcp-test--server2-handler
   :id \"multi-server-tool\"
   :description \"Test tool\"
   :server-id \"stdio-server2\"))
" >/dev/null

# Requests
INIT='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIF='{"jsonrpc":"2.0","method":"notifications/initialized"}'
TOOLS_LIST='{"jsonrpc":"2.0","method":"tools/list","id":2}'
CALL='{"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"multi-server-tool"}}'

# Test server1
printf "%s\n%s\n%s\n%s\n" "$INIT" "$NOTIF" "$TOOLS_LIST" "$CALL" |
	$STDIO_CMD --server-id=stdio-server1 >stdio-s1.txt

# Verify tools/list shows exactly 1 tool
TOOLS_RESP=$(sed -n '2p' stdio-s1.txt)
# No match must give 0 for the check below, not end the run under set -e and pipefail
TOOL_COUNT=$(echo "$TOOLS_RESP" | { grep -o '"name":"multi-server-tool"' || true; } | wc -l)
if [ "$TOOL_COUNT" -ne 1 ]; then
	echo "$TEST_CASE"
	echo "FAIL: Server1 should see exactly 1 tool, saw $TOOL_COUNT"
	cat stdio-s1.txt
	exit 1
fi

# Verify tools/call returns server1's result
if ! grep -q '"text":"result-from-server1"' <<<"$(sed -n '3p' stdio-s1.txt)"; then
	echo "$TEST_CASE"
	echo "FAIL: Server1 should return 'result-from-server1'"
	cat stdio-s1.txt
	exit 1
fi

# Test server2
printf "%s\n%s\n%s\n%s\n" "$INIT" "$NOTIF" "$TOOLS_LIST" "$CALL" |
	$STDIO_CMD --server-id=stdio-server2 >stdio-s2.txt

# Verify tools/call returns server2's result
if ! grep -q '"text":"result-from-server2"' <<<"$(sed -n '3p' stdio-s2.txt)"; then
	echo "$TEST_CASE"
	echo "FAIL: Server2 should return 'result-from-server2'"
	cat stdio-s2.txt
	exit 1
fi

# Cleanup
emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (mcp-server-lib-unregister-tool \"multi-server-tool\" \"stdio-server1\")
  (mcp-server-lib-unregister-tool \"multi-server-tool\" \"stdio-server2\"))
" >/dev/null

rm -f stdio-s1.txt stdio-s2.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 8: Non-ASCII tool parameter via stdio"

# Register a tool that checks string= on a non-ASCII parameter
emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (defun mcp-test--multibyte-check (input-string)
    \"Check INPUT-STRING against multibyte literal.

MCP Parameters:
  input-string - string to compare\"
    (if (string= input-string \"ąčę\")
        \"multibyte-match\"
      (format \"mismatch: %s\" input-string)))

  (mcp-server-lib-register-tool #'mcp-test--multibyte-check
    :id \"test-multibyte-check\"
    :description \"Checks non-ASCII parameter\"))
" >/dev/null

INIT='{"jsonrpc":"2.0","method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"test","version":"1.0"}},"id":1}'
NOTIF='{"jsonrpc":"2.0","method":"notifications/initialized"}'
CALL='{"jsonrpc":"2.0","method":"tools/call","id":3,"params":{"name":"test-multibyte-check","arguments":{"input-string":"ąčę"}}}'

printf "%s\n%s\n%s\n" "$INIT" "$NOTIF" "$CALL" | $STDIO_CMD >stdio-multibyte.txt

if ! grep -q '"multibyte-match"' stdio-multibyte.txt; then
	echo "$TEST_CASE"
	echo "FAIL: Expected multibyte-match in response"
	cat stdio-multibyte.txt
	exit 1
fi

# Cleanup
emacsclient -s "$TEST_SERVER_NAME" -e '(mcp-server-lib-unregister-tool "test-multibyte-check")' >/dev/null
rm -f stdio-multibyte.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 9: Init and stop functions with a socket path containing a space"

# Reach the test server through a symlink whose path has a space.
socket_dir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-socket-$$-XXXXXX")
ln -s "$SERVER_SOCKET" "$socket_dir/test server"
debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX.log")
STDIO_RC=0
RESPONSE=$(printf '%s\n' "$INIT_REQUEST" | EMACS_MCP_DEBUG_LOG="$debug_log_file" \
	$STDIO_SCRIPT --socket="$socket_dir/test server" --init-function=ignore --stop-function=ignore) ||
	STDIO_RC=$?
rm -r "$socket_dir"
check_exit_code 0 "$STDIO_RC"
check_initialize_response "$RESPONSE"
# The debug log shows each call as shell input: the socket path is one word.
check_log_contains "$debug_log_file" 'MCP-INIT-CALL: emacsclient -s .*/test\\ server -e \\(ignore\\)$' \
	"Debug log doesn't show the init call as shell input"
check_log_contains "$debug_log_file" 'MCP-STOP-CALL: emacsclient -s .*/test\\ server -e \\(ignore\\)$' \
	"Debug log doesn't show the stop call as shell input"
rm "$debug_log_file"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 10: Init and stop function names containing a shell-special character"

emacsclient -s "$TEST_SERVER_NAME" -e "
(progn
  (defvar mcp-test--init-ran nil)
  (defvar mcp-test--stop-ran nil)
  (defun mcp-test--init\$fn () (setq mcp-test--init-ran t))
  (defun mcp-test--stop\$fn () (setq mcp-test--stop-ran t)))
" >/dev/null
STDIO_RC=0
$STDIO_CMD --init-function="mcp-test--init\$fn" --stop-function="mcp-test--stop\$fn" </dev/null || STDIO_RC=$?
check_exit_code 0 "$STDIO_RC"
FUNCTIONS_RAN=$(emacsclient -s "$TEST_SERVER_NAME" -e '(list mcp-test--init-ran mcp-test--stop-ran)')
if [ "$FUNCTIONS_RAN" != "(t t)" ]; then
	echo "$TEST_CASE"
	echo "FAIL: Expected init and stop functions to have run, got: $FUNCTIONS_RAN"
	exit 1
fi
TESTS_RUN=$((TESTS_RUN + 1))

readonly UNDEFINED_FUNCTION_ERROR='\*ERROR\*: .*mcp-test--undefined-function'

TEST_CASE="Test case 11: A failing init function call reports its error"

check_reports_failed_call "$UNDEFINED_FUNCTION_ERROR" "" --init-function=mcp-test--undefined-function
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 12: A failing stop function call reports its error"

check_reports_failed_call "$UNDEFINED_FUNCTION_ERROR" "" --stop-function=mcp-test--undefined-function
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 13: A failing request reports its error"

run_emacs_function "mcp-server-lib-stop" "Failed to stop MCP"
check_reports_failed_call '\*ERROR\*: No active MCP server' "$INIT_REQUEST"$'\n'
run_emacs_function "mcp-server-lib-start" "Failed to restart MCP"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 14: A failing emacsclient call that prints no error reports its exit status"

# Fail as an emacsclient killed by a signal does, without an error message.
check_stub_emacsclient_call 'exit 3' 3 "Error: emacsclient exited with status 3" \
	"MCP-EMACSCLIENT-ERROR: emacsclient exited with status 3" ""
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 15: A successful emacsclient call's stderr is logged, not printed"

check_stub_emacsclient_call 'echo "emacsclient: stub warning" >&2; echo t' 0 "" \
	"MCP-EMACSCLIENT-STDERR: emacsclient: stub warning" ""
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 16: A failed emacsclient call prints only its own stderr"

# The stub writes as a wrapper might, through /dev/stderr, which on Linux opens
# emacsclient's stderr anew, and then through its own stderr.
check_stub_emacsclient_call 'case "$*" in
*mcp-test-stop*)
	echo "emacsclient: stop failure" >/dev/stderr
	echo "emacsclient: exiting" >&2
	exit 3
	;;
esac
echo "emacsclient: init warning" >/dev/stderr
echo t' 3 "emacsclient: stop failure"$'\n'"emacsclient: exiting" \
	'MCP-EMACSCLIENT-STDERR: emacsclient: stop failure$' "" \
	--stop-function=mcp-test-stop
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 17: A process that keeps emacsclient's stderr open does not hold up the call"

# A wrapper's helper that redirects its stdout but not its stderr.
make_command_wrapper emacsclient "sleep 30 >/dev/null & echo \$! >\"\${0%/*}/$STUB_HELPER_PID_FILE\"; " ""
for timeout_value in 60 0; do
	call_start=$SECONDS
	STDIO_RC=0
	RESPONSE=$(printf '%s\n' "$INIT_REQUEST" | PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=$timeout_value $STDIO_CMD) ||
		STDIO_RC=$?
	call_seconds=$((SECONDS - call_start))
	check_exit_code 0 "$STDIO_RC"
	check_initialize_response "$RESPONSE"
	if [ "$call_seconds" -ge 10 ]; then
		echo "$TEST_CASE"
		echo "FAIL: With EMACS_MCP_TIMEOUT=$timeout_value, the call took ${call_seconds}s"
		exit 1
	fi
	kill "$(cat "$stub_dir/$STUB_HELPER_PID_FILE")"
done
rm -r "$stub_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 18: A TMPDIR that does not exist gives only mktemp's error"

stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
for timeout_value in 60 0; do
	STDIO_RC=0
	EMACS_MCP_TIMEOUT=$timeout_value TMPDIR="$stdio_tmpdir/missing" $STDIO_CMD --init-function=ignore \
		</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
	check_exit_code 1 "$STDIO_RC"
	check_stderr_one_line 'mktemp: '
done
rmdir "$stdio_tmpdir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 19: An empty TMPDIR stands for /tmp"

make_stub_command emacsclient 'echo t'
for timeout_value in 60 0; do
	STDIO_RC=0
	PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=$timeout_value TMPDIR='' $STDIO_CMD --init-function=ignore \
		</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
	check_exit_code 0 "$STDIO_RC"
	check_stderr ""
done
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 20: emacsclient gets none of the stdio script's own file descriptors"

# A stub lists its open descriptors above 2: run directly with fd 9 open, which
# it must list, run directly, and run as emacsclient with and without a limit,
# which must not have any that the direct run lacks.
fd_dir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-fds-$$-XXXXXX")
# The stub reads its output path from the environment, which keeps any
# character of TMPDIR out of its source.
export FD_LIST_FILE="$fd_dir/fds"
fd_stub="fd=3
while [ \$fd -lt 256 ]; do
	[ ! -e /dev/fd/\$fd ] || echo \$fd
	fd=\$((fd + 1))
done >\"\$FD_LIST_FILE\"
echo t"
make_stub_command emacsclient "$fd_stub"
"$stub_dir/emacsclient" >/dev/null 9</dev/null
if ! grep -qx 9 "$fd_dir/fds"; then
	echo "$TEST_CASE"
	echo "FAIL: The stub did not list the fd 9 it was run with"
	exit 1
fi
"$stub_dir/emacsclient" >/dev/null
rm -r "$stub_dir"
mv "$fd_dir/fds" "$fd_dir/direct"
for timeout_value in 60 0; do
	EMACS_MCP_TIMEOUT=$timeout_value check_stub_emacsclient_call "$fd_stub" 0 "" 'MCP-INIT-OUTPUT: t$' ""
	while read -r fd; do
		if ! grep -qx "$fd" "$fd_dir/direct"; then
			echo "$TEST_CASE"
			echo "FAIL: With EMACS_MCP_TIMEOUT=$timeout_value, emacsclient got the stdio script's fd $fd"
			exit 1
		fi
	done <"$fd_dir/fds"
done
unset FD_LIST_FILE
rm -r "$fd_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 21: A failed unlink of a temporary file ends the script before emacsclient runs"

# The rm stub fails as an unlink does once TMPDIR has lost write permission.
# With a limit, the watchdogs' FIFO is unlinked first, at startup.
make_stub_command rm 'echo "rm: stub failure" >&2; exit 1'
add_stub_command emacsclient "touch \"\${0%/*}/ran\"; echo t"
for timeout_value in 60 0; do
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	STDIO_RC=0
	PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=$timeout_value TMPDIR="$stdio_tmpdir" \
		$STDIO_CMD --init-function=ignore </dev/null 2>stdio-stderr.txt || STDIO_RC=$?
	check_exit_code 1 "$STDIO_RC"
	check_stderr "rm: stub failure"
	if [ -e "$stub_dir/ran" ]; then
		echo "$TEST_CASE"
		echo "FAIL: With EMACS_MCP_TIMEOUT=$timeout_value, emacsclient ran"
		exit 1
	fi
	rm -r "$stdio_tmpdir"
done
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 22: A umask that denies the owner access does not stop the script"

make_stub_command emacsclient 'echo t'
for timeout_value in 60 0; do
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	STDIO_RC=0
	# stdio-stderr.txt is created before the umask is set.
	(umask 0700 && PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=$timeout_value TMPDIR="$stdio_tmpdir" \
		$STDIO_CMD --init-function=ignore) </dev/null 2>stdio-stderr.txt || STDIO_RC=$?
	check_exit_code 0 "$STDIO_RC"
	check_stderr ""
	check_no_files_left "$stdio_tmpdir"
done
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 23: A failed mkfifo leaves no files behind, and makes the script fail unless EMACS_MCP_TIMEOUT=0"

# A mkfifo that fails after making the FIFO.
make_command_wrapper mkfifo "" '; echo "mkfifo: stub failure" >&2; exit 1'
stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
STDIO_RC=0
PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" $STDIO_SCRIPT --socket="$SERVER_SOCKET" \
	</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 1 "$STDIO_RC"
check_stderr "mkfifo: stub failure"
check_no_files_left "$stdio_tmpdir"
STDIO_RC=0
PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=0 $STDIO_SCRIPT --socket="$SERVER_SOCKET" \
	</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 0 "$STDIO_RC"
check_stderr ""
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 24: A file that takes a temporary name before the script uses it is left in place"

# mktemp -u only proposes a name, which another process can take before the
# script uses it.  This wrapper proposes one that is taken, for the watchdogs'
# FIFO and for the init function call's stderr file alike.
make_command_wrapper mktemp "[ \"\$1\" != -u ] || { echo \"\$TMPDIR/taken\"; exit; }; " ""
add_stub_command emacsclient 'echo t'
stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
echo "not the script's" >"$stdio_tmpdir/taken"
STDIO_RC=0
PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" $STDIO_CMD --init-function=ignore </dev/null 2>stdio-stderr.txt ||
	STDIO_RC=$?
if [ "$(cat "$stdio_tmpdir/taken")" != "not the script's" ]; then
	echo "$TEST_CASE"
	echo "FAIL: The script changed or deleted a file that it did not create"
	exit 1
fi
check_exit_code 0 "$STDIO_RC"
check_stderr ""
rm "$stdio_tmpdir/taken"
check_no_files_left "$stdio_tmpdir"
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 25: A bash without job control is refused unless EMACS_MCP_TIMEOUT=0"

# Simulate a bash built without job control, which rejects set -m and set +m.
make_stub_command no-job-control.sh "set() {
	case \"\$1\" in
	-m | +m) return 2 ;;
	esac
	builtin set \"\$@\"
}"
STDIO_RC=0
BASH_ENV="$stub_dir/no-job-control.sh" $STDIO_CMD </dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 1 "$STDIO_RC"
check_stderr "Error: the emacsclient timeout needs a bash with job control; set EMACS_MCP_TIMEOUT=0 for no limit"
STDIO_RC=0
RESPONSE=$(printf '%s\n' "$INIT_REQUEST" | EMACS_MCP_TIMEOUT=0 BASH_ENV="$stub_dir/no-job-control.sh" $STDIO_CMD) ||
	STDIO_RC=$?
check_exit_code 0 "$STDIO_RC"
check_initialize_response "$RESPONSE"
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 26: With EMACS_MCP_TIMEOUT=0, an emacsclient exit status of 124 is not a timeout"

EMACS_MCP_TIMEOUT=0 check_stub_emacsclient_call 'exit 124' 124 "Error: emacsclient exited with status 124" \
	"MCP-EMACSCLIENT-ERROR: emacsclient exited with status 124" ""
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 27: An emacsclient killed by SIGKILL is reported by its exit status, not as a timeout"

for timeout_value in 60 0; do
	EMACS_MCP_TIMEOUT=$timeout_value check_stub_emacsclient_call "kill -KILL \$\$" 137 \
		"Error: emacsclient exited with status 137" "MCP-EMACSCLIENT-ERROR: emacsclient exited with status 137" ""
done
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 28: A timed-out emacsclient call's stderr is printed before the timeout error"

EMACS_MCP_TIMEOUT=1 check_stub_emacsclient_call 'echo "emacsclient: stub warning" >&2; exec sleep 30' 124 \
	"emacsclient: stub warning"$'\n'"$TIMEOUT_ERROR" \
	"MCP-TIMEOUT: emacsclient timed out after 1s" ""
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 29: A call that finishes within the largest EMACS_MCP_TIMEOUT leaves no processes or stderr behind"

debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
# Stop Emacs until the call has started, to find its process group.
kill -STOP "$EMACS_PID"
EMACS_MCP_TIMEOUT=99999999 EMACS_MCP_DEBUG_LOG="$debug_log_file" \
	start_stdio_job $STDIO_SCRIPT --socket="$TEST_SERVER_NAME"
wait_for_client_group "$CLIENT_PROCESS_PATTERN"
kill -CONT "$EMACS_PID"
# A process left holding the script's output can keep it from exiting.
wait_for_stdio_exit "$stdio_pid" -"$stdio_pid" -"$client_group"
check_exit_code 0 "$stdio_rc"
check_initialize_response "$(cat stdio-response.txt)"
check_stderr ""
check_log_not_contains "$debug_log_file" "MCP-EMACSCLIENT-STDERR" "Debug log contains emacsclient stderr output"
check_process_group_ended "$stdio_pid"
check_process_group_ended "$client_group"
check_no_leftover_processes
rm stdio-response.txt stdio-stderr.txt "$debug_log_file"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 30: Request times out when Emacs does not respond"

check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "$INIT_REQUEST"$'\n'
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 31: Init function call times out when Emacs does not respond"

check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --init-function=ignore
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 32: Stop function call times out when Emacs does not respond"

check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --stop-function=ignore
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 33: The stop function is called after a request times out"

# The stop function call times out too.
check_times_out_on_stopped_emacs "$TIMEOUT_ERROR"$'\n'"$TIMEOUT_ERROR" "$INIT_REQUEST"$'\n' \
	--stop-function=ignore
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 34: The stop function is not called after an init function call times out"

check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --init-function=ignore --stop-function=ignore
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 35: A failed stop function call after a timeout keeps the timeout's exit status"

EMACS_MCP_TIMEOUT=1 check_stub_emacsclient_call \
	"case \"\$*\" in *mcp-server-lib-process-jsonrpc*) exec sleep 30 ;; *mcp-test-stop*) exit 3 ;; esac" \
	124 "$TIMEOUT_ERROR"$'\n'"Error: emacsclient exited with status 3" \
	"MCP-EMACSCLIENT-ERROR: emacsclient exited with status 3" "$INIT_REQUEST"$'\n' --stop-function=mcp-test-stop
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 36: The stop function is not called after a request fails without timing out"

for timeout_value_and_rc in 60:3 0:124; do
	timeout_value=${timeout_value_and_rc%:*}
	request_rc=${timeout_value_and_rc#*:}
	EMACS_MCP_TIMEOUT=$timeout_value check_stub_emacsclient_call \
		"case \"\$*\" in *mcp-server-lib-process-jsonrpc*) exit $request_rc ;; *mcp-test-stop*) exit 4 ;; esac" \
		"$request_rc" "Error: emacsclient exited with status $request_rc" \
		"MCP-EMACSCLIENT-ERROR: emacsclient exited with status $request_rc" "$INIT_REQUEST"$'\n' \
		--stop-function=mcp-test-stop
done
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 37: From a launcher that ignores SIGTERM, a call to a stopped Emacs times out and a call that finishes succeeds"

# The script and emacsclient inherit the ignored SIGTERM.
trap '' TERM
check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --init-function=ignore
EMACS_MCP_TIMEOUT=5 check_stub_emacsclient_call 'echo t' 0 "" 'MCP-INIT-OUTPUT: t$' ""
trap - TERM
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 38: A call through an emacsclient wrapper that ignores SIGTERM and does not exec times out"

make_command_wrapper emacsclient "trap '' TERM; " ""
PATH="$stub_dir:$PATH" check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --init-function=ignore
rm -r "$stub_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 39: A call through an emacsclient wrapper that backgrounds the client times out"

make_command_wrapper emacsclient "" " &"
PATH="$stub_dir:$PATH" check_times_out_on_stopped_emacs "$TIMEOUT_ERROR" "" --init-function=ignore
rm -r "$stub_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 40: A process that a call leaves in another process group makes it time out only by keeping its output open"

# The timeout cannot kill such a process, as for a daemon that emacsclient
# starts, but it must not keep the call's output open.  The stub returns at
# once, so that only that process can hold up the call.
check_call_leaving_process "" 124 "$TIMEOUT_ERROR"
check_call_leaving_process ">/dev/null" 0 ""
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 41: EMACS_MCP_TIMEOUT=0 waits for Emacs without a limit"

debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
kill -STOP "$EMACS_PID"
EMACS_MCP_TIMEOUT=0 EMACS_MCP_DEBUG_LOG="$debug_log_file" \
	start_stdio_job $STDIO_SCRIPT --socket="$TEST_SERVER_NAME"
sleep 2
if ! kill -0 "$stdio_pid" 2>/dev/null; then
	echo "$TEST_CASE"
	echo "FAIL: stdio script exited while Emacs was stopped"
	exit 1
fi
kill -CONT "$EMACS_PID"
# Without a limit, emacsclient runs in the script's process group.
wait_for_stdio_exit "$stdio_pid" -"$stdio_pid"
check_exit_code 0 "$stdio_rc"
check_initialize_response "$(cat stdio-response.txt)"
check_stderr ""
check_log_contains "$debug_log_file" "MCP-INFO: No emacsclient timeout" "Debug log doesn't record that there is no timeout"
check_log_not_contains "$debug_log_file" "Using emacsclient timeout" "Debug log records a timeout"
rm stdio-response.txt stdio-stderr.txt "$debug_log_file"
TESTS_RUN=$((TESTS_RUN + 1))

for timeout_value in abc -1 1.5 60s 100000000 4294967296; do
	TEST_CASE="Test case 42: EMACS_MCP_TIMEOUT=$timeout_value is rejected"
	STDIO_RC=0
	printf '%s\n' "$INIT_REQUEST" | EMACS_MCP_TIMEOUT=$timeout_value $STDIO_CMD \
		>/dev/null 2>stdio-stderr.txt || STDIO_RC=$?
	check_exit_code 1 "$STDIO_RC"
	check_stderr "Error: EMACS_MCP_TIMEOUT must be a whole number of seconds from 0 to 99999999: $timeout_value"
done
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

# Reach Emacs through a wrapper, so that its client must be killed too.  The
# client inherits the wrapper's ignored SIGTERM.
make_command_wrapper emacsclient "trap '' TERM; " ""
for target in "process group" PID "job subshells"; do
	for signal_and_rc in HUP:129 INT:130 QUIT:131 TERM:143 KILL:137; do
		signal=${signal_and_rc%:*}
		# Sent to the script's PID alone, a SIGINT takes effect only
		# once the call has ended in bash 5.2, which blocks it while
		# reading a command substitution, and a SIGQUIT has no effect in
		# bash 5.3, which ignores it.  macOS's bash 3.2 dies of either.
		case "$target:$signal" in PID:INT | PID:QUIT) continue ;; esac
		# The watchdog ignores SIGINT and SIGQUIT, and after a SIGKILL
		# sent to the job's subshells nothing is left to kill the job.
		case "$target:$signal" in "job subshells:INT" | "job subshells:QUIT" | "job subshells:KILL") continue ;; esac
		TEST_CASE="Test case 43: SIG$signal sent to the script's $target during an emacsclient call leaves no processes or files behind"
		stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
		kill -STOP "$EMACS_PID"
		# Make the limit longer than all the waits, so that only the
		# script's handling of the signal ends the call in time.
		PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" EMACS_MCP_TIMEOUT=30 \
			start_stdio_job $STDIO_SCRIPT --socket="$SERVER_SOCKET"
		wait_for_client_group "real/$CLIENT_PROCESS_PATTERN"
		if [ "$target" = PID ]; then
			kill -"$signal" "$stdio_pid"
			# The command substitution that runs the call outlives the
			# script, and reports the call's end.
			expected_stderr="Error: emacsclient exited with status 137"
		elif [ "$target" = "job subshells" ]; then
			# As pkill -f can, signal the subshells of the script that
			# the job's process group leader started, the watchdog
			# among them, and then the leader.  The leader's death ends
			# the call before the script's other processes get the
			# signal.
			pkill -"$signal" -P "$client_group" -f 'emacs-mcp-stdio\.sh'
			kill -"$signal" "$client_group"
			expected_stderr="Error: emacsclient exited with status ${signal_and_rc#*:}"
		else
			kill -"$signal" -- -"$stdio_pid"
			expected_stderr=""
		fi
		# Keep bash from reporting the job's death by signal.
		wait_for_stdio_exit "$stdio_pid" -"$stdio_pid" -"$client_group" 2>/dev/null
		check_exit_code "${signal_and_rc#*:}" "$stdio_rc"
		# Check while Emacs is stopped, so that no leftover client can
		# finish.
		check_process_group_ended "$client_group"
		check_no_leftover_processes
		kill -CONT "$EMACS_PID"
		# The script's processes have exited, so none can still write to
		# it.
		check_stderr "$expected_stderr"
		check_no_files_left "$stdio_tmpdir"
	done
done
rm -r "$stub_dir"
rm stdio-response.txt stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 44: A response larger than a pipe holds is not lost when the script is stopped past EMACS_MCP_TIMEOUT"

# The stub answers once the script is stopped, with the base64 of 200000 bytes.
make_stub_command emacsclient "touch \"\${0%/*}/started\"
while [ ! -e \"\${0%/*}/go\" ]; do sleep 0.1; done
cat \"\${0%/*}/response\""
expected_response=$(printf '%200000s' "" | tr ' ' a)
printf '"%s"\n' "$(printf '%s' "$expected_response" | base64 | tr -d '\n')" >"$stub_dir/response"
# The limit exceeds the up to MAX_TRIES polls that the harness may take to see
# the stub start, so that the watchdog cannot end the call before the stub
# answers.
PATH="$stub_dir:$PATH" EMACS_MCP_TIMEOUT=15 start_stdio_job $STDIO_SCRIPT --socket="$TEST_SERVER_NAME"
if ! wait_until [ -e "$stub_dir/started" ]; then
	kill -KILL -- -"$stdio_pid"
	echo "$TEST_CASE"
	echo "FAIL: emacsclient did not start"
	exit 1
fi
kill -STOP -- -"$stdio_pid"
touch "$stub_dir/go"
# Stay stopped past the limit, which counts from before emacsclient started.
sleep 16
kill -CONT -- -"$stdio_pid"
wait_for_stdio_exit "$stdio_pid" -"$stdio_pid"
check_exit_code 0 "$stdio_rc"
check_stderr ""
if [ "$(cat stdio-response.txt)" != "$expected_response" ]; then
	echo "$TEST_CASE"
	echo "FAIL: The response was not printed in full"
	exit 1
fi
rm -r "$stub_dir"
rm stdio-response.txt stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

# The kernel stops a background process group with SIGTTIN when one of its
# processes reads the terminal, and with SIGTTOU when one changes its modes.
for signal in TTIN TTOU; do
	TEST_CASE="Test case 45: A call stopped by SIG$signal, as one that uses the terminal is, times out"
	make_stub_command emacsclient "kill -$signal 0
echo t"
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	# In its own process group, the script cannot stop this one if its
	# call's process group is not separate.
	PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" EMACS_MCP_TIMEOUT=1 \
		start_stdio_job $STDIO_SCRIPT --socket="$TEST_SERVER_NAME" --init-function=ignore
	wait_for_stdio_exit "$stdio_pid" -"$stdio_pid"
	check_exit_code 124 "$stdio_rc"
	check_stderr "$TIMEOUT_ERROR"
	check_no_leftover_processes
	check_no_files_left "$stdio_tmpdir"
	rm -r "$stub_dir"
done
rm stdio-response.txt stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 46: Server ids reach Emacs unchanged"

# The id reaches Emacs as it was given: a backslash is not an escape, and a
# double quote does not end the string. The id is not registered, so initialize
# answers with it as serverInfo.name.
check_server_id() {
	local -r server_id="$1"
	local -r expected_name="$2"
	local response=""
	local stdio_rc=0

	response=$(echo "$INIT" | $STDIO_CMD --server-id="$server_id" 2>stdio-stderr.txt) || stdio_rc=$?
	check_exit_code 0 "$stdio_rc"
	check_stderr ""
	if ! echo "$response" | grep -qF "\"serverInfo\":{\"name\":$expected_name,"; then
		echo "$TEST_CASE"
		echo "FAIL: Expected serverInfo.name $expected_name for server id $server_id"
		echo "Response: $response"
		exit 1
	fi
	rm stdio-stderr.txt
}

check_server_id 'a\b' '"a\\b"'
check_server_id 'a"b' '"a\"b"'
check_server_id 'ąčę' '"ąčę"'
check_server_id $'a\rb' '"a\rb"'
TESTS_RUN=$((TESTS_RUN + 1))

# Stop the MCP server at the end
run_emacs_function "mcp-server-lib-stop" "Failed to stop MCP at end"

echo "$TESTS_RUN tests run OK!"
exit 0
