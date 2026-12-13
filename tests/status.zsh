UI_ACTIVE=1; UI_MODAL_ACTIVE=0; REMOTE_MODE=local; SCREEN_W=120; SCREEN_H=24; SIDE_W=25; TOP_H=3; INPUT_H=4
UI_NOTICE_UNTIL=0
AGENT_CONTEXT_WINDOW=1000; AGENT_ESTIMATED_TOKENS=420; GOAL_STATUS=active
ui_set_status Ready
ui_status_update
assert_contains "$UI_STATUS_META" '~42% ctx' "wide headers show an explicitly estimated context percentage"
assert_contains "$UI_STATUS_META" 'goal:active' "wide headers show actual goal state"
assert_eq Ready "$UI_STATUS_DISPLAY" "local accounting stays outside the foreground badge"
MOCK_ZCURSES_CALLS=(); _ui_paint_header 1
assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'string top_win ~42% ctx goal:active' 'idle estimates and goal fit before shell policy'
REMOTE_MODE=client
ui_status_update
assert_not_contains "$UI_STATUS_META" 'ctx' "remote headers do not substitute local context counters"
assert_not_contains "$UI_STATUS_META" 'goal:' "remote headers do not substitute local goal state"
REMOTE_MODE=local; SCREEN_W=60
ui_status_update
assert_eq Ready "$UI_STATUS_DISPLAY" "narrow headers preserve the foreground status"
ui_invalidate header; MOCK_ZCURSES_CALLS=(); ui_draw_header
assert_contains "${(F)MOCK_ZCURSES_CALLS}" '● Ready' "a 60-column terminal still paints its status"

status_header_identity_test() {
  local ZCODER_NAME=pcoder.psh ZCODER_VERSION=0.11.3
  local ZCODER_MODEL=kat-coder-2.5-dev-mtp-q4-128k OLLAMA_HOST=192.168.1.48:11434
  local ZCODER_WORKSPACE=/workspace/project REMOTE_MODE=local ZCODER_PROFILE=coding ZCODER_COMMAND_POLICY=ask
  local -i SCREEN_W=60
  local call='' header_text=''
  for SCREEN_W in 60 80 160; do
    ui_invalidate header; MOCK_ZCURSES_CALLS=(); ui_draw_header
    assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'string top_win project' "the ${SCREEN_W}-column header retains the workspace"
    assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell ask' "the ${SCREEN_W}-column header retains shell policy"
    assert_contains "${(F)MOCK_ZCURSES_CALLS}" '● Ready' "the ${SCREEN_W}-column header retains status"
  done
  for call in "${MOCK_ZCURSES_CALLS[@]}"; do
    [[ "$call" == 'string top_win '* ]] && header_text+="${call#string top_win }"
  done
  assert_contains "$header_text" "project   $ZCODER_MODEL  $OLLAMA_HOST" "workspace precedes model and host on a single line"
  assert_contains "$header_text" 'pcoder.psh v0.11.3' 'wide headers include the version when it fits'
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'move top_win 1 2' 'the framed header leaves a margin inside the border'
  MOCK_ZCURSES_CALLS=(); ZCODER_COMMAND_POLICY=allow; ui_draw_header
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell allow' 'a session grant refreshes policy even with no sidebar'
  local AGENT_TURN_ORIGIN=relay TOOL_SESSION_GRANT_POLICY=ask
  MOCK_ZCURSES_CALLS=(); ui_draw_header
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell ask' 'a relayed task cannot use a personal session grant'
  AGENT_TURN_ORIGIN=user
  MOCK_ZCURSES_CALLS=(); ZCODER_PROFILE=sysadmin; ui_draw_header
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell per-command' 'sysadmin never advertises blanket permission'
  MOCK_ZCURSES_CALLS=(); ZCODER_COMMAND_POLICY=deny; ui_draw_header
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell deny' 'explicit denial remains visible with either profile'
  REMOTE_MODE=client
  local REMOTE_SERVER_NAME=remote-fixture REMOTE_ENDPOINT=192.168.1.48:7337
  for SCREEN_W in 40 60 80 160; do
    ui_invalidate header; MOCK_ZCURSES_CALLS=(); ui_draw_header
    assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'string top_win REMOTE ' "the ${SCREEN_W}-column header labels remote connections independently of model length"
  done
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'remote-fixture' 'remote identity includes the name'
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" 'Shell deny*' 'the header marks policies reported at connection time'
  assert_contains "${(F)MOCK_ZCURSES_CALLS}" '192.168.1.48:7337' 'wide remote headers identify the endpoint'
  SCREEN_W=40; REMOTE_SERVER_NAME=模型模型模型模型模型模型
  ui_invalidate header; MOCK_ZCURSES_CALLS=(); ui_draw_header
  local -i column=0 previous_end=0 on_header=0
  for call in "${MOCK_ZCURSES_CALLS[@]}"; do
    if [[ $call == 'move top_win 1 '* ]]; then
      on_header=1
      column=${call##* }
      assert_success "narrow header fields do not overlap wide glyphs" $(( previous_end <= column ? 0 : 1 ))
      previous_end=$column
    elif (( on_header )) && [[ $call == 'string top_win '* ]]; then
      header_text="${call#string top_win }"
      (( previous_end+=${(m)#header_text} ))
    fi
  done
  assert_eq 38 "$previous_end" 'status leaves space inside the right border'
  REMOTE_MODE=local
  ui_invalidate header; MOCK_ZCURSES_CALLS=(); ui_draw_header
  assert_not_contains "${(F)MOCK_ZCURSES_CALLS}" 'string top_win REMOTE ' 'local headers do not retain a remote label'
}
status_header_identity_test
unfunction status_header_identity_test

# Check the narrow layout, both sides of the 100-column budget change, and
# a wide layout. Busy-phase normalization is covered separately below.
() {
  local -i AGENT_CONTEXT_WINDOW=0
  local GOAL_STATUS=none
  local -i SCREEN_W=80 UI_NOTICE_GENERATION=0 UI_TRANSCRIPT_GENERATION=0
  local UI_NOTICE_TEXT='' UI_NOTICE_KIND='' UI_STATUS='' UI_STATUS_KIND='' UI_STATUS_DISPLAY=''
  local -F UI_NOTICE_UNTIL=0
  local phase='' call='' identity='' baseline='' badge_column='' badge=''
  for SCREEN_W in 40 99 100 160; do
    baseline=''
    for phase in Ready 'Error: long diagnostic that must not cover the project'; do
      UI_NOTICE_UNTIL=0
      ui_set_status "$phase"; ui_status_update
      MOCK_ZCURSES_CALLS=(); _ui_paint_header 1
      identity=''; badge_column=''; badge=''
      for call in "${MOCK_ZCURSES_CALLS[@]}"; do
        if [[ $call == 'move top_win 1 '* ]]; then
          badge_column=${call##* }
        elif [[ $call == 'string top_win ● '* ]]; then
          badge=${call#string top_win }
        elif [[ $call == 'string top_win '* ]]; then
          identity+=${call#string top_win }
        fi
      done
      [[ $phase == Ready ]] && baseline=$identity
      assert_eq "$baseline" "$identity" "$SCREEN_W columns: $phase leaves the header identity unchanged"
      assert_eq "$(( SCREEN_W - 2 ))" "$(( badge_column + ${(m)#badge} ))" "$SCREEN_W columns: $phase keeps status at the right edge"
      assert_not_contains "$badge" '  ' "$SCREEN_W columns: $phase keeps status text compact"
    done
  done
}

ui_append_message error $'Connection lost\nFull diagnostic remains in transcript.'
ui_set_status Error
ui_set_status Ready
ui_status_notice warning 'Less urgent warning'
ui_status_update
assert_eq 'Error: Connection lost' "$UI_STATUS_DISPLAY" "detailed errors outlive Ready and outrank generic statuses and warnings"
assert_contains "${UI_CONTENTS[-1]}" 'Full diagnostic' "the complete diagnostic remains in the transcript"
UI_NOTICE_UNTIL=0
ui_status_update
assert_eq Ready "$UI_STATUS_DISPLAY" "expired notices restore the current foreground status"
ui_set_status 'Goal paused'
ui_status_update
assert_eq 'Warning: Goal paused' "$UI_STATUS_DISPLAY" "warning semantics remain readable without color"
ui_set_status Ready
transcript_reset
ui_status_update
assert_eq Ready "$UI_STATUS_DISPLAY" "notices do not leak across transcript resets"

ui_set_status 'Thinking 1'
ui_status_update
assert_eq Working "$UI_STATUS_DISPLAY" "routine activity has a steady badge without a spinner or timer"
ui_refresh_all
() {
  local REMOTE_MODE=local phase=''
  local -i SCREEN_W=120 AGENT_ESTIMATED_TOKENS=500 AGENT_CONTEXT_WINDOW=1000
  local GOAL_STATUS=active
  for REMOTE_MODE in local client; do
    ui_refresh_all
    MOCK_ZCURSES_CALLS=()
    for phase in 'Tool: read_file' 'Thinking 2' 'Tool: mcp__a_long_server__long_tool' 'Tool: mcp__server__get_errors' Compacting 'Goal verifying' 'Codex consulting' 'Worker working' 'Running command'; do
      ui_set_status "$phase"; (( AGENT_ESTIMATED_TOKENS++ )); ui_refresh_all
      assert_eq Working "$UI_STATUS_DISPLAY" "$REMOTE_MODE: $phase keeps the same visible activity"
      assert_eq "$phase" "$UI_STATUS" 'the detailed event remains available internally'
    done
    assert_eq 0 "${#MOCK_ZCURSES_CALLS}" "$REMOTE_MODE tool phases and accounting updates do not repaint the header"
  done
}
ui_set_status Ready
ui_refresh_all
MOCK_ZCURSES_CALLS=()
ui_refresh_all; ui_refresh_all
assert_eq 0 "${#MOCK_ZCURSES_CALLS}" "idle status issues no curses writes on repeated refreshes"
UI_MODAL_ACTIVE=1
ui_set_status 'Thinking 2'
ui_refresh_all
assert_eq 0 "${#MOCK_ZCURSES_CALLS}" "activity changes cannot repaint under an active modal"
UI_MODAL_ACTIVE=0
ui_set_status $'remote\e[31m\runsafe'
ui_status_update
assert_not_contains "$UI_STATUS_DISPLAY" $'\e' "remote status text cannot inject terminal escapes"
assert_not_contains "$UI_STATUS_DISPLAY" $'\r' "remote status text cannot move the cursor"

test_integration status || return 0

typeset -g status_pty_base="$TEST_TMP/status-pty" status_pty_output='' status_pty_chunk=''
status_pty_wait() {
  local file="$1" expected="$2"
  local -F deadline=$(( EPOCHREALTIME + 8.0 ))
  while (( EPOCHREALTIME < deadline )); do
    while zpty -r status-ui status_pty_chunk 2>/dev/null; do status_pty_output+="$status_pty_chunk"; done
    [[ "${mapfile[$file]:-}" == "$expected"* ]] && return 0
    zselect -t 1 2>/dev/null
  done
  return 1
}
status_pty_run() {
  trap - EXIT INT TERM
  exec psh -f "$TEST_DIR/fixtures/status_ui.zsh" "$PROJECT_DIR" "$status_pty_base"
}
TERM=xterm-256color zpty -b status-ui status_pty_run
assert_success "status fixture starts with real curses" $?
status_pty_wait "$status_pty_base.stable" '0:1'
assert_success "real tool phase changes keep the header still while awaiting input" $?
assert_contains "$status_pty_output" 'zcoder vtest' "real curses displays the application name and version in the header"
assert_contains "${mapfile[$status_pty_base.header]:-}" 'project / main   fixture  fixture' "real curses displays project and branch before the server"
assert_contains "${mapfile[$status_pty_base.header]:-}" '● Working' "real curses displays a steady activity label"
assert_not_contains "$status_pty_output" 'Git: main' "real curses omits the old separate Git label"
assert_eq '1:1' "${mapfile[$status_pty_base.underlay]:-}" "tool phase changes leave the transcript and editor untouched"
zpty -w -n status-ui draft
status_pty_wait "$status_pty_base.draft" draft
assert_success "typing remains responsive during steady activity" $?
zpty -w -n status-ui $'\x07'
status_pty_wait "$status_pty_base.modal" 1
assert_success "an approval can take ownership during activity" $?
mapfile[$status_pty_base.notify]=1
status_pty_wait "$status_pty_base.notice" '1:1'
assert_success "an error during approval leaves the dialog open and its underlay untouched" $?
zpty -w -n status-ui n
status_pty_wait "$status_pty_base.answer" n
assert_success "status updates never change the user's approval decision" $?
status_pty_wait "$status_pty_base.visible" 'Error: Connection lost'
assert_success "closing the modal reveals the error above the current Ready status" $?
mapfile[$status_pty_base.expire]=1
status_pty_wait "$status_pty_base.visible" Ready
assert_success "the real event loop expires notices without a keystroke" $?
zpty -w -n status-ui $'\e'
status_pty_wait "$status_pty_base.done" 1
assert_success "status activity restores the terminal on cancellation" $?
zpty -d status-ui
unfunction status_pty_wait status_pty_run
