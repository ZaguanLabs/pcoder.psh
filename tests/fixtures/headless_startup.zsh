#!/usr/bin/env psh

# Exercise real CLI loading in a fresh shell, replacing only the blocking
# transport entry points and model/approval responses. No listener or Ollama.
headless_probe() {
  local name="" session_id="" worker_pid=""
  local -i probe_pshd=0
  for name in curses ui input terminal process overlays commands stream delegate relay; do
    (( ! ${+ZCODER_LOADED_LIBS[$name]} )) || return 10
  done
  for name in ui_init input_reset ui_command_palette ui_modal_run TRAPWINCH main_tui handle_slash_command zdraw-list zdraw-layout-center zdraw-help ui_document_view zdraw-document; do
    (( ! $+functions[$name] )) || return 11
  done
  for name in zdraw zsh/curses zsh/terminfo; do
    zmodload -e "$name" && return 12
  done
  [[ "$REMOTE_MODE" == server ]] || return 0

  REMOTE_RUNTIME_DIR="$ZCODER_HOME/remote/probe"
  zf_mkdir -p "$REMOTE_RUNTIME_DIR/events" "$REMOTE_RUNTIME_DIR/approvals" || return 13
  _remote_server_hello_json || return 14
  json_parse_flat_object "$REPLY" || return 15
  [[ "${JSON_OBJECT[protocol]}" == 1 && ${+JSON_OBJECT[harnesses]} == 1 ]] || return 16
  (( ${+ZCODER_LOADED_LIBS[harnesses]} && ! ${+ZCODER_LOADED_LIBS[delegate]} )) || return 17
  (( ! $+functions[delegate_async_start] )) || return 18

  ZCODER_SESSIONS_DIR="$REMOTE_RUNTIME_DIR/sessions"
  state_init || return 19
  state_save_session --allow-empty || return 19
  session_id="$CURRENT_SESSION_ID"
  REMOTE_TURN_ID="${EPOCHSECONDS}_${RANDOM}"
  ZCODER_COMMAND_POLICY=ask
  # Change disk state after CLI startup, leaving the listener snapshot stale.
  local probe_rule='FRESH_API_RULE' probe_command='fresh-api-command'
  mapfile[$ZCODER_HOME/AGENTS.md]="$probe_rule"
  mapfile[$ZCODER_HOME/mcp.json]='{"mcpServers":{"probe":{"command":"'"$probe_command"'"}}}'
  if (( $+commands[rg] )) && tool_pshd_available; then
    mapfile[$ZCODER_WORKSPACE/pshd-headless-probe.txt]='leased runtime needle'
    probe_pshd=1
  fi
  typeset -gi PROBE_APPROVAL_CALLS=0
  remote_server_request_approval() {
    (( PROBE_APPROVAL_CALLS++ ))
    (( PROBE_APPROVAL_CALLS == 1 )) && REPLY=n || REPLY=y
  }
  agent_user_turn() {
    [[ "$INSTRUCTIONS_TEXT" == *"$probe_rule"* ]] || return 32
    [[ "${MCP_COMMAND[probe]:-}" == "$probe_command" ]] || return 33
    if (( probe_pshd )); then
      (( TOOL_PSHD_OWNER == sysparams[pid] )) || return 38
      tool_search 'leased runtime needle' pshd-headless-probe.txt || return 39
      [[ "$TOOL_RESULT" == *'leased runtime needle'* ]] || return 40
    fi
    tool_approve_command 'print denied' && return 20
    tool_approve_command 'print approved' || return 21
    (( PROBE_APPROVAL_CALLS == 2 )) || return 22
    agent_add_message user "$1"
    agent_add_message assistant "headless reply"
    agent_emit assistant "headless reply" "saved reasoning"
  }
  _remote_server_spawn_turn 'headless prompt' "$session_id" '' 0 0 ''
  worker_pid=$REPLY
  wait "$worker_pid" || return 23
  STATE_ENABLED=0
  state_load_session "$session_id" || return 24
  [[ "${(j:,:)UI_ROLES}" == user,assistant ]] || return 25
  [[ "${UI_CONTENTS[1]}" == 'headless prompt' && "${UI_CONTENTS[2]}" == 'headless reply' ]] || return 26
  [[ "${UI_THINKINGS[2]}" == 'saved reasoning' && -n "${UI_TIMES[2]}" ]] || return 27
  [[ "${(j:,:)UI_REASONING_OPEN}" == 0,0 && ${#AGENT_MESSAGES} == 2 ]] || return 28
  _remote_server_next_event 0 || return 29
  json_parse_flat_object "$REPLY" || return 30
  [[ "${JSON_OBJECT[content]}" == 'headless reply' ]] || return 31
  probe_rule='UPDATED_API_RULE'
  probe_command='updated-api-command'
  mapfile[$ZCODER_HOME/AGENTS.md]="$probe_rule"
  mapfile[$ZCODER_HOME/mcp.json]='{"mcpServers":{"probe":{"command":"'"$probe_command"'"}}}'
  PROBE_APPROVAL_CALLS=0
  _remote_server_spawn_turn 'second prompt' "$session_id" '' 0 0 ''
  worker_pid=$REPLY
  wait "$worker_pid" || return 34
  # Removing files must also clear the listener's inherited configuration.
  zf_rm -f "$ZCODER_HOME/AGENTS.md" "$ZCODER_HOME/mcp.json"
  agent_user_turn() {
    [[ "$INSTRUCTIONS_TEXT" != *FRESH_API_RULE* && "$INSTRUCTIONS_TEXT" != *UPDATED_API_RULE* ]] || return 35
    (( ! ${+MCP_COMMAND[probe]} )) || return 36
  }
  _remote_server_spawn_turn 'third prompt' "$session_id" '' 0 0 ''
  worker_pid=$REPLY
  wait "$worker_pid" || return 37
  return 0
}

source() {
  builtin source "$@" || return $?
  case "$1" in
    */lib/remote.zsh) remote_server_main() { headless_probe; } ;;
    */lib/acp.zsh) acp_main() { headless_probe; } ;;
  esac
  return 0
}

typeset -g probe_entrypoint="$1"
shift
builtin source "$probe_entrypoint" "$@"
