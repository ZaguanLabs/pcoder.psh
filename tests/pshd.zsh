# Exercise the shared dispatcher independently of curses, Ollama and any
# configured servers. Run after the tool, search and MCP libraries are loaded.
pshd_dispatch_tests() {
  emulate -L zsh
  setopt extendedglob
  local -i UI_ACTIVE=0
  local REPLY PSHD_ID PSHD_EVENT PSHD_OUTPUT PSHD_BYTES PSHD_EXIT job
  local -F deadline
  tool_pshd_available || return 0
  {
    pshd_stream -- "$commands[psh]" -dfc 'printf "abc\\0ø"; exit 7'
    job=$REPLY
    deadline=$(( EPOCHREALTIME + 3 ))
    # Poll on behalf of another owner until the complete stream is deferred.
    while [[ ${PSHD_PENDING[$job,2]:-} != done ]] && (( EPOCHREALTIME < deadline )); do
      _tool_pshd_poll 0
    done
    assert_eq stream_data "${PSHD_PENDING[$job,1]:-}" 'a second waiter preserves another stream'
    _tool_pshd_poll "$job"
    assert_eq $'abc\0ø' "$PSHD_OUTPUT" 'queued data preserves embedded NUL and UTF-8 bytes'
    _tool_pshd_poll "$job"
    assert_eq "done:$job:7:6" "$PSHD_EVENT:$PSHD_ID:$PSHD_EXIT:$PSHD_BYTES" 'queued completion follows its data with status and byte count'
    assert_eq 0 "${#PSHD_PENDING}" 'delivery releases the deferred payload'

    local name=probe ZCODER_WORKSPACE="$TEST_TMP"
    local MCP_RUNTIME_ROOT="$TEST_TMP/dispatcher-mcp" MCP_ERROR='' MCP_RESPONSE='' command_json
    local -A MCP_STREAM_ID=() MCP_BROKER_PID=() MCP_BROKER_DIR=()
    local -A MCP_COMMAND=(probe "$commands[psh]") MCP_TYPE=(probe stdio) MCP_ARGS=() MCP_CWD=()
    local -A MCP_ENV=(probe '{"TEST_LABEL":"hello world"}')
    zjson_quote 'IFS= read -r request
      print -ru2 -- "$TEST_LABEL"
      print -r -- "{\"jsonrpc\":\"2.0\",\"id\":88,\"method\":\"unsupported\"}"
      IFS= read -r reply
      [[ $reply == *-32601* ]] || exit 3
      print -r -- "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":false}"
      print -r -- "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":\"${(l:160000::x:)}\"}"
      IFS= read -r request || print -r -- eof > closed'
    command_json=$REPLY
    MCP_ARGS[probe]="[\"-df\",\"-c\",$command_json]"
    mcp_broker_start probe
    assert_success 'native MCP stream starts' $?
    [[ -n ${MCP_STREAM_ID[probe]:-} && -z ${MCP_BROKER_PID[probe]:-} ]]
    assert_success 'a stream replaces the per-server broker process' $?
    mcp_broker_request probe R 1 '{"jsonrpc":"2.0","id":1,"method":"probe"}' 3
    assert_success 'a reverse RPC is answered and unrelated response IDs are skipped' $?
    [[ $MCP_RESPONSE == '{"jsonrpc":"2.0","id":1,"result":"'"${(l:160000::x:)}"'"}' ]]
    assert_success 'a JSON response spanning multiple credit windows is reassembled exactly' $?
    assert_eq $'hello world\n' "${mapfile[$MCP_BROKER_DIR[probe]/server.log]:-}" 'explicit MCP environment and stderr stay separate from JSON'
    mcp_broker_stop probe
    assert_eq $'eof\n' "${mapfile[$TEST_TMP/closed]:-}" 'clean shutdown closes server stdin in its configured working directory'
  } always {
    tool_pshd_close
  }
}
pshd_dispatch_tests
unfunction pshd_dispatch_tests
