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

# Run the stdio script with --init-function=ignore, arguments $5..., and a stub
# emacsclient with sh body $1, and check that it exits with $2, prints exactly
# $3 on stderr, logs a line matching $4, and leaves its TMPDIR empty.
check_stub_emacsclient_call() {
	local -r stub_body="$1"
	local -r expected_rc="$2"
	local -r expected_stderr="$3"
	local -r log_pattern="$4"
	shift 4
	local stdio_rc=0

	make_stub_command emacsclient "$stub_body"
	debug_log_file=$(mktemp "${TMPDIR:-/tmp}/mcp-debug-$$-XXXXXX")
	stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
	PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" EMACS_MCP_DEBUG_LOG="$debug_log_file" $STDIO_CMD \
		--init-function=ignore "$@" </dev/null 2>stdio-stderr.txt || stdio_rc=$?
	check_exit_code "$expected_rc" "$stdio_rc"
	check_stderr "$expected_stderr"
	check_log_contains "$debug_log_file" "$log_pattern" "Debug log doesn't contain '$log_pattern'"
	check_no_files_left "$stdio_tmpdir"
	rm -r "$stub_dir"
	rm stdio-stderr.txt "$debug_log_file"
}

run_emacs_function() {
	local -r func_name="$1"
	local -r err_msg="$2"
	local func_output
	local func_return_code

	func_output=$(emacsclient -s "$TEST_SERVER_NAME" -e "($func_name)")
	func_return_code=$?

	if [ $func_return_code -ne 0 ] || [ "$func_output" != "t" ]; then
		echo "FAIL: $err_msg, got output: $func_output, return code: $func_return_code"
		exit 1
	fi
}

TESTS_RUN=0

readonly TEST_SERVER_NAME="mcp-test-server-$$"
readonly STDIO_SCRIPT="./emacs-mcp-stdio.sh"
readonly STDIO_CMD="$STDIO_SCRIPT --socket=$TEST_SERVER_NAME"
# A stub records the PID of a helper it leaves running in this file in stub_dir.
readonly STUB_HELPER_PID_FILE="helper.pid"
# Test the stdio script's defaults, not the caller's settings.
unset EMACS_MCP_DEBUG_LOG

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
	emacsclient -s "$TEST_SERVER_NAME" -e "(kill-emacs)" >/dev/null 2>&1 || true
	wait "$SERVER_PID" 2>/dev/null || true
}
trap cleanup EXIT

readonly MAX_TRIES=50
COUNT=0
while ! emacsclient -s "$TEST_SERVER_NAME" -e 't' >/dev/null 2>&1; do
	sleep 0.2
	COUNT=$((COUNT + 1))
	if [ $COUNT -ge $MAX_TRIES ]; then
		echo "ERROR: Server failed to start after 10 seconds"
		exit 1
	fi
done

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
TOOL_COUNT=$(echo "$TOOLS_RESP" | grep -o '"name":"multi-server-tool"' | wc -l)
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
server_socket=$(emacsclient -s "$TEST_SERVER_NAME" -e '(expand-file-name server-name server-socket-dir)')
ln -s "${server_socket//\"/}" "$socket_dir/test server"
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
	"MCP-EMACSCLIENT-ERROR: emacsclient exited with status 3"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 15: A successful emacsclient call's stderr is logged, not printed"

check_stub_emacsclient_call 'echo "emacsclient: stub warning" >&2; echo t' 0 "" \
	"MCP-EMACSCLIENT-STDERR: emacsclient: stub warning"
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
	'MCP-EMACSCLIENT-STDERR: emacsclient: stop failure$' \
	--stop-function=mcp-test-stop
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 17: A process that keeps emacsclient's stderr open does not hold up the call"

# A wrapper whose helper redirects its stdout but not its stderr.
real_client=$(command -v emacsclient)
make_stub_command emacsclient "sleep 30 >/dev/null & echo \$! >\"\${0%/*}/$STUB_HELPER_PID_FILE\"
\"\${0%/*}/real-emacsclient\" \"\$@\""
ln -s "$real_client" "$stub_dir/real-emacsclient"
call_start=$SECONDS
STDIO_RC=0
RESPONSE=$(printf '%s\n' "$INIT_REQUEST" | PATH="$stub_dir:$PATH" $STDIO_CMD) || STDIO_RC=$?
call_seconds=$((SECONDS - call_start))
check_exit_code 0 "$STDIO_RC"
check_initialize_response "$RESPONSE"
if [ "$call_seconds" -ge 10 ]; then
	echo "$TEST_CASE"
	echo "FAIL: The call took ${call_seconds}s"
	exit 1
fi
kill "$(cat "$stub_dir/$STUB_HELPER_PID_FILE")"
rm -r "$stub_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 18: A TMPDIR that does not exist gives only mktemp's error"

stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
STDIO_RC=0
TMPDIR="$stdio_tmpdir/missing" $STDIO_CMD --init-function=ignore </dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 1 "$STDIO_RC"
check_stderr_one_line 'mktemp: '
rmdir "$stdio_tmpdir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 19: An empty TMPDIR stands for /tmp"

make_stub_command emacsclient 'echo t'
STDIO_RC=0
PATH="$stub_dir:$PATH" TMPDIR='' $STDIO_CMD --init-function=ignore </dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 0 "$STDIO_RC"
check_stderr ""
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 20: emacsclient gets none of the stdio script's own file descriptors"

# A stub lists its open descriptors above 2: run directly with fd 9 open, which
# it must list, run directly, and run as emacsclient, which must not have any
# that the direct run lacks.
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
check_stub_emacsclient_call "$fd_stub" 0 "" 'MCP-INIT-OUTPUT: t$'
while read -r fd; do
	if ! grep -qx "$fd" "$fd_dir/direct"; then
		echo "$TEST_CASE"
		echo "FAIL: emacsclient got the stdio script's fd $fd"
		exit 1
	fi
done <"$fd_dir/fds"
unset FD_LIST_FILE
rm -r "$fd_dir"
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 21: A failed unlink of the stderr file ends the call before emacsclient runs"

# The rm stub fails as an unlink does once TMPDIR has lost write permission.
make_stub_command rm 'echo "rm: stub failure" >&2; exit 1'
add_stub_command emacsclient "touch \"\${0%/*}/ran\"; echo t"
stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
STDIO_RC=0
PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" $STDIO_CMD --init-function=ignore \
	</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 1 "$STDIO_RC"
check_stderr "rm: stub failure"
if [ -e "$stub_dir/ran" ]; then
	echo "$TEST_CASE"
	echo "FAIL: emacsclient ran"
	exit 1
fi
rm -r "$stub_dir" "$stdio_tmpdir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

TEST_CASE="Test case 22: A umask that denies the owner access does not stop the script"

make_stub_command emacsclient 'echo t'
stdio_tmpdir=$(mktemp -d "${TMPDIR:-/tmp}/mcp-stdio-tmp-$$-XXXXXX")
STDIO_RC=0
# stdio-stderr.txt is created before the umask is set.
(umask 0700 && PATH="$stub_dir:$PATH" TMPDIR="$stdio_tmpdir" $STDIO_CMD --init-function=ignore) \
	</dev/null 2>stdio-stderr.txt || STDIO_RC=$?
check_exit_code 0 "$STDIO_RC"
check_stderr ""
check_no_files_left "$stdio_tmpdir"
rm -r "$stub_dir"
rm stdio-stderr.txt
TESTS_RUN=$((TESTS_RUN + 1))

# Stop the MCP server at the end
run_emacs_function "mcp-server-lib-stop" "Failed to stop MCP at end"

echo "$TESTS_RUN tests run OK!"
exit 0
