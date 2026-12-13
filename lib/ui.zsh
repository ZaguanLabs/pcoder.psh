# Adaptive curses interface for chat, tools, and prompt editing.
(( ${+functions[zcoder_curses]} )) || source "${${(%):-%x}:A:h}/curses.zsh"
source "${${(%):-%x}:A:h}/drawing.zsh"
source "${${(%):-%x}:A:h}/diff.zsh"
source "${${(%):-%x}:A:h}/ui_preferences.zsh"
source "${${(%):-%x}:A:h}/markdown.zsh"
source "${${(%):-%x}:A:h}/markdown_native.zsh"
source "${${(%):-%x}:A:h}/selection.zsh"
source "${${(%):-%x}:A:h}/document_tabs.zsh"

typeset -gi UI_ACTIVE=0 UI_ACTIVITY_DEPTH=0
# 0: ordinary lifecycle; 1: retained zdraw session; 2: ended fallback session.
typeset -gi UI_SUSPENDED=0
typeset -gF UI_ACTIVITY_ESCAPE_AT=0.0
typeset -gi SCREEN_H=24 SCREEN_W=80 TOP_H=1 SIDE_W=0 INPUT_H=2 FOOT_H=1
typeset -gr INPUT_MAX_ROWS=4
# A pinned session list leaves at least 72 text cells and two margins.
typeset -gri UI_SIDEBAR_WIDTH=25
typeset -gri UI_SIDEBAR_MIN_COLS=$((UI_SIDEBAR_WIDTH+72+2))
typeset -gi UI_RESIZE_PENDING=0
# Keep the user's preference separate from automatic hiding on narrow terminals.
typeset -gi UI_SIDEBAR_HIDDEN=0 UI_COMPACT=0
typeset -gi UI_SLASH_ROWS=0 UI_SLASH_SELECTED=1
# -1 probes older modules once, 0 uses stty, 1 uses native geometry.
typeset -gi UI_NATIVE_GEOMETRY=-1
typeset -gF UI_NEXT_RESIZE_CHECK=0.0
typeset -grF UI_RESIZE_CHECK_INTERVAL=0.25
typeset -g UI_STATUS="Ready"
typeset -g UI_STATUS_KIND=success UI_STATUS_DISPLAY='' UI_STATUS_META='' UI_STATUS_ATTR='bold green/black'
typeset -g UI_NOTICE_TEXT='' UI_NOTICE_KIND=''
typeset -gF UI_NOTICE_UNTIL=0.0
typeset -gi UI_NOTICE_GENERATION=0
typeset -g UI_GIT_DISPLAY='' UI_GIT_WORKSPACE=''
typeset -gF UI_NEXT_GIT_CHECK=0.0
typeset -gi UI_SCROLL=0 UI_AUTO_SCROLL=1
typeset -g UI_FOCUS="input"
# Rendering the whole transcript is linear in its size, so scrolling and tool
# events must not re-render unchanged content. Session switches bump the
# generation; block changes invalidate the layout from their position onward.
# Plain appends render only new messages. Selection reuses the cached layout.
typeset -g UI_RENDER_CACHE_KEY=""
typeset -gi UI_RENDER_COUNT=0
typeset -gi UI_REVEAL_SELECTED=0
typeset -ga UI_MESSAGE_STARTS=() UI_MESSAGE_SEGMENT_STARTS=()
typeset -ga UI_ASSISTANT_GROUPS=()
typeset -ga UI_LINES=() UI_ATTRS=() UI_LINE_NATIVE=()
typeset -ga UI_LINE_SEGMENT_STARTS=() UI_LINE_SEGMENT_COUNTS=()
typeset -ga UI_SEGMENT_TEXTS=() UI_SEGMENT_ATTRS=()
typeset -g UI_PAINTED_INPUT=''
typeset -gA UI_WINDOW_KEYS=() UI_DIRTY_WINDOWS=() UI_PENDING_WINDOWS=()

# Each window key describes its geometry and display state.
# Transcript content is tracked by its existing generation/count/dirty cursor.
ui_invalidate() {
  local name=""
  local -a names=("$@")
  (( ${#names} )) || names=(header sidebar chat input footer)
  for name in "${names[@]}"; do UI_DIRTY_WINDOWS[$name]=1; done
}

_ui_window_key() {
  local -a fields=("$SCREEN_H" "$SCREEN_W" "$SIDE_W" "$INPUT_H" "$TOP_H" "$FOOT_H")
  case "$1" in
    header) fields+=("$UI_STATUS_DISPLAY" "$UI_STATUS_META" "$UI_STATUS_ATTR" "$UI_GIT_DISPLAY" "$ZCODER_NAME" "$ZCODER_VERSION" "$ZCODER_MODEL" "$OLLAMA_HOST" "$ZCODER_WORKSPACE" "${REMOTE_MODE:-local}" "$REMOTE_SERVER_NAME" "$REMOTE_ENDPOINT" "$ZCODER_PROFILE" "$ZCODER_COMMAND_POLICY" "${REMOTE_HANDSHAKE_PENDING:-0}" "${AGENT_TURN_ORIGIN:-user}") ;;
    sidebar) fields+=("$UI_FOCUS" "$ZCODER_PROFILE" "${#INSTRUCTION_SOURCES}" "$CURRENT_SESSION_ID"
      "${(j: :)${(@q)SESSION_IDS}}" "${(j: :)${(@q)SESSION_TITLES}}") ;;
    chat)
      fields+=("$UI_DOCUMENT_TAB" "$UI_DOCUMENT_GENERATION" "$UI_FOCUS")
      if (( UI_DOCUMENT_TAB > 3 )); then
        fields+=("${UI_DOCUMENT_SCROLLS[$UI_DOCUMENT_TAB]:-0}")
      else
        (( ${#UI_ROLES} )) || fields+=("$ZCODER_PROFILE" "$ZCODER_COMMAND_POLICY")
        fields+=("$UI_TRANSCRIPT_GENERATION" "${#UI_ROLES}" "$UI_RENDER_CACHE_KEY" "$ZCODER_MODEL" "$UI_SELECTED_EVENT" "$UI_SCROLL" "$UI_AUTO_SCROLL")
      fi
      ;;
    input)
      fields+=("$UI_FOCUS" "$(( ${#INPUT_QUEUE_TURN_ID} + ${#REMOTE_INPUT_TURN_ID} > 0 ))" "$INPUT_POS" "$INPUT_VIEW_TOP" "$(( UI_ACTIVITY_DEPTH > 0 ))" "$UI_SLASH_ROWS" "$UI_SLASH_SELECTED")
      (( UI_SLASH_ROWS )) && fields+=("${UI_SLASH_CACHE_KEY:-}")
      ;;
    footer)
      fields+=("$UI_FOCUS" "$UI_DOCUMENT_TAB" "$UI_SLASH_ROWS" "$(( ${#INPUT_QUEUE_TURN_ID} + ${#REMOTE_INPUT_TURN_ID} > 0 ))" "$(( UI_ACTIVITY_DEPTH > 0 ))" "${zdraw_text_selection[selected]:-0}")
      if (( $+functions[tasks_summary] )); then tasks_summary; fields+=("$REPLY"); fi
      ;;
  esac
  # Quoting each field preserves boundaries even in multiline titles.
  REPLY="${(j: :)${(@q)fields}}"
}

_ui_draw_window() {
  local name="$1"
  local -i defer_refresh=${2:-0} dirty=${UI_DIRTY_WINDOWS[$1]:-0}
  (( UI_ACTIVE )) || return 0
  [[ "$name" == header ]] && ui_status_update
  [[ "$name" == sidebar ]] && (( SIDE_W == 0 )) && return 0
  # Background status changes must not paint over the active modal.
  (( ${UI_MODAL_ACTIVE:-0} )) && { UI_DIRTY_WINDOWS[$name]=1; return 0; }
  if [[ $name == chat ]] && (( ${zdraw_text_selection[selected]:-0} )); then
    _ui_selection_view_key
    [[ $REPLY == "$UI_SELECTION_VIEW" ]] && return 0
    ui_selection_cancel
  fi
  [[ "$name" == chat ]] && (( UI_DOCUMENT_TAB == 3 && (UI_RENDER_DIRTY_FROM > 0 || UI_REVEAL_SELECTED) )) && dirty=1
  # Compare the draft verbatim so a cursor move never quotes the whole buffer.
  if [[ $name == input && $INPUT_BUF != "$UI_PAINTED_INPUT" ]]; then
    UI_PAINTED_INPUT=$INPUT_BUF
    dirty=1
  fi
  _ui_window_key "$name"
  if (( dirty )) || [[ "${UI_WINDOW_KEYS[$name]:-}" != "$REPLY" ]]; then
    "_ui_paint_${name}" 1
    _ui_window_key "$name"
    UI_WINDOW_KEYS[$name]="$REPLY"
    UI_DIRTY_WINDOWS[$name]=0
    UI_PENDING_WINDOWS[$name]=1
  fi
  (( defer_refresh )) || ui_flush
  return 0
}

ui_flush() {
  (( UI_ACTIVE && ! ${UI_MODAL_ACTIVE:-0} && ${#UI_PENDING_WINDOWS} )) || return 0
  local -a windows=()
  (( ${UI_PENDING_WINDOWS[header]:-0} )) && windows+=(top_win)
  (( ${UI_PENDING_WINDOWS[sidebar]:-0} && SIDE_W > 0 )) && windows+=(side_win)
  (( ${UI_PENDING_WINDOWS[chat]:-0} )) && windows+=(chat_win)
  (( ${UI_PENDING_WINDOWS[footer]:-0} )) && windows+=(foot_win)
  # Refreshing an unchanged input window restores its cursor without repainting
  # its contents. Keep it last in the one physical update.
  windows+=(input_win)
  terminal_refresh "${windows[@]}" || return $?
  UI_PENDING_WINDOWS=()
}

ui_draw_header() { _ui_draw_window header "${1:-0}"; }
ui_draw_sidebar() { _ui_draw_window sidebar "${1:-0}"; }
ui_draw_chat() { _ui_draw_window chat "${1:-0}"; }
ui_draw_input() { _ui_draw_window input "${1:-0}"; }
ui_draw_footer() { _ui_draw_window footer "${1:-0}"; }

# Keep the signal handler minimal. Geometry is queried and curses is rebuilt
# from the normal event loop, never asynchronously in the middle of a redraw.
TRAPWINCH() { UI_RESIZE_PENDING=1; }

# Existing local and remote status events share this presentation adapter.
# Detailed local/remote events remain available independently of the badge.
ui_set_status() {
  emulate -L zsh
  local kind=info value="$1"
  zcoder_terminal_safe "${value[1,256]}"; value="${REPLY//$'\n'/ }"
  zcoder_status_kind "$value"; kind="$REPLY"
  UI_STATUS="$value"; UI_STATUS_KIND="$kind"
  [[ "$kind" == error || "$kind" == warning ]] && ui_status_notice "$kind" "$value" 0
  return 0
}

# One bounded notice, with errors taking precedence over warnings. A brief
# generic status must not replace the detailed error already in the transcript.
ui_status_notice() {
  emulate -L zsh
  local kind="$1" value="$2"
  [[ "$kind" == error || "$kind" == warning ]] || return 1
  if (( EPOCHREALTIME < UI_NOTICE_UNTIL && UI_NOTICE_GENERATION == UI_TRANSCRIPT_GENERATION )); then
    [[ "$UI_NOTICE_KIND" == error && "$kind" == warning ]] && return 0
    [[ "$UI_NOTICE_KIND" == "$kind" && ${3:-1} == 0 ]] && return 0
  fi
  zcoder_terminal_safe "${value[1,256]}"
  UI_NOTICE_TEXT="${REPLY%%$'\n'*}"; UI_NOTICE_KIND="$kind"
  UI_NOTICE_UNTIL=$(( EPOCHREALTIME + 6.0 ))
  UI_NOTICE_GENERATION=$UI_TRANSCRIPT_GENERATION
}

# Maximum status content cells. Geometry sets the space reserved for the badge.
_ui_status_width() {
  # Let the diagnostic grow gradually once the identity has enough room.
  local -i limit=$(( SCREEN_W / 2 - 4 ))
  REPLY=$(( SCREEN_W-80 ))
  (( REPLY < 12 )) && REPLY=12
  (( REPLY > 32 )) && REPLY=32
  (( REPLY > limit )) && REPLY=$limit
  (( REPLY < 1 )) && REPLY=1
  return 0
}

ui_status_update() {
  emulate -L zsh
  ui_git_update
  local text="$UI_STATUS" kind="$UI_STATUS_KIND"
  local -i percent=0
  if (( EPOCHREALTIME >= UI_NOTICE_UNTIL || UI_NOTICE_GENERATION != UI_TRANSCRIPT_GENERATION )); then
    UI_NOTICE_TEXT=''; UI_NOTICE_KIND=''
  fi
  if [[ -n "$UI_NOTICE_TEXT" ]]; then
    text="$UI_NOTICE_TEXT"; kind="$UI_NOTICE_KIND"
  elif [[ "$kind" == busy ]]; then
    # Tool cards already expose individual steps. Keep the header still as
    # generation, tools, compaction and consultations alternate within a turn.
    zcoder_status_display_text "$text" "$kind"; text="$REPLY"
  fi
  case "$kind" in
    error)
      [[ "$text" == Error || "$text" == Error:* ]] || text="Error: ${text}"
      UI_STATUS_ATTR='bold red/black' ;;
    warning)
      [[ "$text" == Warning:* ]] || text="Warning: ${text}"
      UI_STATUS_ATTR='bold yellow/black' ;;
    success) UI_STATUS_ATTR='bold green/black' ;;
    busy) UI_STATUS_ATTR='bold magenta/black' ;;
    *) UI_STATUS_ATTR='bold white/black' ;;
  esac
  # Local estimates are secondary information. Keep the badge itself short.
  UI_STATUS_META=''
  if [[ "$kind" != busy && "$kind" != error && "$kind" != warning && ${REMOTE_MODE:-local} != client ]] && (( SCREEN_W >= 100 )); then
    if (( ${AGENT_CONTEXT_WINDOW:-0} > 0 )); then
      percent=$(( 100.0 * ${AGENT_ESTIMATED_TOKENS:-0} / AGENT_CONTEXT_WINDOW ))
      UI_STATUS_META="~${percent}% ctx"
    fi
    case "${GOAL_STATUS:-none}" in
      active|verifying|paused|blocked|complete)
        UI_STATUS_META+="${UI_STATUS_META:+ }goal:${GOAL_STATUS}" ;;
    esac
  fi
  UI_STATUS_DISPLAY="$text"
}

# Poll only the tiny repository metadata once a second; the window key prevents
# unchanged results from repainting. Workspace switches bypass the timer.
ui_git_update() {
  emulate -L zsh
  if [[ "${REMOTE_MODE:-local}" == client ]]; then
    UI_GIT_DISPLAY="${REMOTE_GIT_STATUS:-Git: unavailable}"
    UI_GIT_WORKSPACE=''
  elif [[ "$UI_GIT_WORKSPACE" != "$ZCODER_WORKSPACE" ]] || (( EPOCHREALTIME >= UI_NEXT_GIT_CHECK )); then
    zcoder_git_status "$ZCODER_WORKSPACE"
    UI_GIT_DISPLAY="$REPLY"
    UI_GIT_WORKSPACE="$ZCODER_WORKSPACE"
    UI_NEXT_GIT_CHECK=$(( EPOCHREALTIME + 1.0 ))
  fi
}

ui_destroy_windows() {
  ui_selection_cancel
  if (( ${UI_SELECTION_SURFACE:-0} )); then
    zcoder_curses delwin selection_win 2>/dev/null || true
    UI_SELECTION_SURFACE=0
  fi
  # delwin accepts exactly one window name. Passing the whole set leaves
  # names registered, so the next addwin fails during a resize.
  zcoder_curses delwin top_win 2>/dev/null || true
  zcoder_curses delwin side_win 2>/dev/null || true
  zcoder_curses delwin chat_win 2>/dev/null || true
  zcoder_curses delwin input_win 2>/dev/null || true
  zcoder_curses delwin foot_win 2>/dev/null || true
}

ui_input_width() {
  REPLY=$(( SCREEN_W - 6 ))
  (( REPLY < 1 )) && REPLY=1
}

ui_calculate_input_height() {
  (( $+functions[ui_slash_update] )) && ui_slash_update
  local -i max_rows=$INPUT_MAX_ROWS
  # Header and prompt each have one label and the same number of rules.
  # Keep the transcript title and at least one content row visible.
  local -i available=$(( SCREEN_H - 2*TOP_H - FOOT_H - 2 - UI_SLASH_ROWS ))
  (( available < 1 )) && available=1
  (( max_rows > available )) && max_rows=$available
  ui_input_width
  input_layout "$REPLY" "$max_rows"
  INPUT_H=$(( INPUT_VISIBLE_ROWS + UI_SLASH_ROWS + TOP_H ))
}

ui_setup_windows() {
  ui_destroy_windows
  UI_PENDING_WINDOWS=()
  ui_invalidate
  # A page scroll may have intentionally left the selected heading offscreen.
  local -i selected=${UI_MESSAGE_STARTS[UI_SELECTED_EVENT]:-0}
  if [[ $UI_FOCUS == chat ]] && (( selected > UI_SCROLL &&
      selected <= UI_SCROLL + SCREEN_H - TOP_H - INPUT_H - FOOT_H - 1 )); then
    UI_REVEAL_SELECTED=1
  fi
  local -a pos=()
  zcoder_curses position stdscr pos 2>/dev/null
  # A failed size query can leave both shell dimensions at zero. Retain the
  # last usable geometry until the next successful resize.
  local -i height=${pos[5]:-${LINES:-0}} width=${pos[6]:-${COLUMNS:-0}}
  (( height > 0 && width > 0 )) && { SCREEN_H=$height; SCREEN_W=$width; }
  # Add the inner rules when six transcript rows fit, then the outer
  # edges when eight fit. Growing a draft never changes the frame or gaps.
  TOP_H=$(( 1 + (SCREEN_H >= 13) + (SCREEN_H >= 17) ))
  UI_COMPACT=$(( SCREEN_H - 2*TOP_H - FOOT_H - 2 < 12 ))
  SIDE_W=0
  if (( ! UI_SIDEBAR_HIDDEN && SCREEN_W >= UI_SIDEBAR_MIN_COLS )); then
    SIDE_W=$UI_SIDEBAR_WIDTH
    (( SCREEN_W > 120 )) && (( SIDE_W += (SCREEN_W-120)/2 ))
    (( SIDE_W > 36 )) && SIDE_W=36
  fi
  (( SIDE_W == 0 )) && [[ "$UI_FOCUS" == sidebar ]] && UI_FOCUS=input
  ui_calculate_input_height
  local -i main_h=$(( SCREEN_H - TOP_H - INPUT_H - FOOT_H ))
  (( main_h < 2 )) && main_h=2
  local -i chat_w=$(( SCREEN_W - SIDE_W )) input_y=$(( TOP_H + main_h ))
  zcoder_curses addwin top_win $TOP_H $SCREEN_W 0 0 2>/dev/null
  (( SIDE_W > 0 )) && zcoder_curses addwin side_win $main_h $SIDE_W $TOP_H 0 2>/dev/null
  zcoder_curses addwin chat_win $main_h $chat_w $TOP_H $SIDE_W 2>/dev/null
  zcoder_curses addwin input_win $INPUT_H $SCREEN_W $input_y 0 2>/dev/null
  zcoder_curses addwin foot_win $FOOT_H $SCREEN_W $(( SCREEN_H - FOOT_H )) 0 2>/dev/null
  local window
  for window in top_win chat_win input_win foot_win; do ui_window_background "$window"; done
  (( SIDE_W > 0 )) && ui_window_background side_win
  return 0
}

ui_toggle_sidebar() {
  emulate -L zsh
  (( UI_ACTIVE && ! ${UI_MODAL_ACTIVE:-0} )) || return 0
  UI_SIDEBAR_HIDDEN=$(( ! UI_SIDEBAR_HIDDEN ))
  ui_setup_windows
  ui_preferences_save || ui_status_notice warning 'Could not save the sidebar preference.'
  ui_refresh_all
}

ui_focus_panel() {
  emulate -L zsh
  (( UI_ACTIVE && ! ${UI_MODAL_ACTIVE:-0} )) || return 0
  case $1 in
    1|sessions)
      if (( UI_ACTIVITY_DEPTH > 0 )); then
        ui_status_notice warning 'Sessions cannot be changed while work is running.'
        ui_draw_header
        return 0
      fi
      if [[ ${REMOTE_MODE:-local} == client ]] && (( ! ${REMOTE_SESSIONS_SUPPORTED:-0} )); then
        ui_status_notice warning 'Server does not support saved sessions.'
        ui_draw_header
        return 0
      fi
      if (( SCREEN_W < UI_SIDEBAR_MIN_COLS )); then
        ui_choose_session
        return 0
      fi
      UI_FOCUS=sidebar
      if (( UI_SIDEBAR_HIDDEN || SIDE_W == 0 )); then
        UI_SIDEBAR_HIDDEN=0
        ui_setup_windows
        ui_preferences_save || ui_status_notice warning 'Could not save the sidebar preference.'
      fi
      ;;
    2|prompt) UI_DOCUMENT_TAB=3; UI_FOCUS=input ;;
    *) return 1 ;;
  esac
  ui_refresh_all
}

ui_detect_geometry() {
  emulate -L zsh
  # An enabled discovery parameter distinguishes compiled support from a
  # transient terminal-query failure. Older modules retain the one-time probe.
  UI_NATIVE_GEOMETRY=-1
  local -a reply=()
  if zcoder_curses_features; then
    UI_NATIVE_GEOMETRY=0
    (( ${reply[(Ie)geometry]} )) && UI_NATIVE_GEOMETRY=1
  fi
  return 0
}

ui_init() {
  # Curses otherwise waits about a second to distinguish Escape from a key
  # sequence. Scope the default to initialization; honor a user's longer wait
  # for slow terminal links without changing their shell environment.
  ESCDELAY=${ESCDELAY:-100} zcoder_curses init || return 1
  ui_preferences_load
  ui_detect_geometry
  ui_theme_init
  ui_markdown_init
  UI_ACTIVE=1
  terminal_start
  ui_selection_start
  input_detect_boundaries
  ui_setup_windows
  ui_refresh_all
}

ui_end() {
  (( UI_ACTIVE || UI_SUSPENDED )) || return 0
  (( $+functions[agent_context_discovery_cancel] )) && agent_context_discovery_cancel
  UI_ACTIVE=0
  # Suspended zdraw accepts end but rejects individual window mutations.
  (( UI_SUSPENDED )) || ui_destroy_windows
  UI_SUSPENDED=0
  terminal_end
  zcoder_curses end 2>/dev/null
  print -rn -- "${terminfo[cnorm]}" 2>/dev/null
}

ui_suspend() {
  emulate -L zsh
  local -i suspend_result
  (( UI_ACTIVE && ! UI_SUSPENDED && ! ${UI_MODAL_ACTIVE:-0} )) || return 1
  ui_selection_cancel
  if terminal_suspend; then
    UI_SUSPENDED=1
    UI_ACTIVE=0
  else
    suspend_result=$?
    (( suspend_result == 2 )) || return "$suspend_result"
    ui_end
    UI_SUSPENDED=2
  fi
  return 0
}

ui_resume() {
  emulate -L zsh
  local -i rebuild_notice=0
  local -a dimensions=()
  (( UI_SUSPENDED )) || return 1
  if (( UI_SUSPENDED == 1 )); then
    if terminal_resume; then
      UI_SUSPENDED=0; UI_ACTIVE=1
      # zdraw already updated stdscr and repainted its retained frame. Rebuild
      # layout only if the dimensions changed; keep prepared rows and styles.
      if zcoder_curses position stdscr dimensions &&
         (( dimensions[5] != SCREEN_H || dimensions[6] != SCREEN_W )); then
        ui_setup_windows
      fi
      UI_RESIZE_PENDING=1
      ui_refresh_all
      return 0
    fi
    # A failed native restoration must not leave the event loop using a
    # suspended session. Release it and attempt the ordinary initialization path.
    ui_end
    rebuild_notice=1
  else
    UI_SUSPENDED=0
  fi
  if ! ui_init; then
    ui_end
    print -u2 -r -- 'Error: could not restore the terminal UI after copy view.'
    return 1
  fi
  UI_RESIZE_PENDING=1
  ui_poll_resize
  (( rebuild_notice )) && ui_status_notice warning 'Could not resume the retained UI; rebuilt the screen.'
  return 0
}

ui_poll_resize() {
  (( ${UI_ACTIVE:-0} && $+functions[agent_context_discovery_poll] )) && agent_context_discovery_poll
  # The existing idle/activity/modal loops drive notices and animation. Cached
  # header keys cap repainting at four frames per second during activity; an
  # idle screen stays still. Modal ownership continues to suppress underlays.
  (( UI_ACTIVE )) && ui_draw_header
  local -F now=$EPOCHREALTIME
  if (( ! UI_RESIZE_PENDING && now < UI_NEXT_RESIZE_CHECK )); then
    return 0
  fi
  UI_RESIZE_PENDING=0
  UI_NEXT_RESIZE_CHECK=$(( now + UI_RESIZE_CHECK_INTERVAL ))

  # Query the controlling terminal, not curses' cached window dimensions.
  # Advertised native support survives even a failed first query; retry on the
  # next poll. With older modules, a successful query selects the native path,
  # while an unsuccessful first probe selects stty until the next ui_init.
  local size=""
  local -a dimensions=()
  if (( UI_NATIVE_GEOMETRY != 0 )); then
    if zcoder_curses geometry dimensions 2>/dev/null; then
      UI_NATIVE_GEOMETRY=1
    elif (( UI_NATIVE_GEOMETRY == 1 )); then
      return 0
    else
      UI_NATIVE_GEOMETRY=0
    fi
  fi
  if (( UI_NATIVE_GEOMETRY == 0 )); then
    size="$(command stty size </dev/tty 2>/dev/null)" || return 0
    dimensions=(${=size})
  fi
  (( ${#dimensions} == 2 )) || return 0
  [[ "${dimensions[1]}" == <1-> && "${dimensions[2]}" == <1-> ]] || return 0
  local -i h=${dimensions[1]} w=${dimensions[2]}
  (( h > 0 && w > 0 )) || return 0
  (( h == SCREEN_H && w == SCREEN_W )) && return 0
  zcoder_curses resize "$h" "$w" endwin 2>/dev/null || return 0
  ui_setup_windows
  ui_refresh_all
}

# Only presentation uses these labels. Command execution and approvals remain
# owned by the active profile and command policy.
ui_shell_policy() {
  if (( ${REMOTE_HANDSHAKE_PENDING:-0} )); then REPLY='…'; return 0; fi
  case ${ZCODER_COMMAND_POLICY:-ask} in
    deny) REPLY=deny ;;
    *) if [[ ${ZCODER_PROFILE:-coding} == sysadmin ]]; then REPLY=per-command
       elif [[ ${AGENT_TURN_ORIGIN:-user} == relay && -n ${TOOL_SESSION_GRANT_POLICY:-} ]]; then REPLY=ask
       elif [[ ${ZCODER_COMMAND_POLICY:-ask} == allow ]]; then REPLY=allow
       else REPLY=ask; fi ;;
  esac
}

_ui_paint_header() {
  (( UI_ACTIVE )) || return 0
  local -i defer_refresh=${1:-0} status_limit policy_x width remote=0
  local -i row=$(( TOP_H == 3 ))
  local -i inset=$(( 1 + row ))
  local badge policy policy_attr='accent/surface' workspace="${ZCODER_WORKSPACE:t}" field style endpoint=$OLLAMA_HOST
  local -a fields=() spans=()
  [[ ${REMOTE_MODE:-local} == client ]] && remote=1
  ui_shell_policy; policy="Shell $REPLY"
  case $REPLY in
    allow) policy_attr='bold warning/surface' ;;
    deny) policy_attr='bold error/surface' ;;
  esac
  _ui_status_width; status_limit=$REPLY
  # Keep the identity budget stable as the status changes, leaving room for
  # the remote marker even when the server and model names are long.
  (( SCREEN_W < 48 )) && [[ $policy == 'Shell per-command' ]] && policy='Shell ask'
  (( SCREEN_W < 40 )) && policy="${policy#Shell }"
  # A remote policy is a connection-time snapshot, including session grants.
  (( remote && ! ${REMOTE_HANDSHAKE_PENDING:-0} )) && policy+='*'
  (( status_limit > SCREEN_W - ${#policy} - 12 - 2*inset )) && status_limit=$(( SCREEN_W - ${#policy} - 12 - 2*inset ))
  (( status_limit < 1 )) && status_limit=1
  local -i identity_width=$(( SCREEN_W - status_limit - ${#policy} - 6 - 2*inset ))
  width=$identity_width
  local branch='' brand="⚡ $ZCODER_NAME v$ZCODER_VERSION"
  if [[ $UI_GIT_DISPLAY == 'Git: '?* && $UI_GIT_DISPLAY != 'Git: unavailable' &&
        $UI_GIT_DISPLAY != 'Git: detached '* ]]; then
    branch=" / ${UI_GIT_DISPLAY#Git: }"
  fi
  if (( remote )); then
    fields+=('bold header/surface' 'REMOTE ' 'bold accent/surface' "${REMOTE_SERVER_NAME:-remote}  ")
    endpoint=$REMOTE_ENDPOINT
  else
    # In a split layout align the masthead with the session column. The
    # compact mark leaves room for long workspace names and model IDs.
    local -i brand_width=$(( SIDE_W > 0 ? SIDE_W-inset : ${(m)#brand} ))
    if (( ${(m)#brand} <= brand_width &&
          brand_width+3+${(m)#workspace}+${(m)#branch}+15 <= width )); then
      zcoder_pad "$brand" "$brand_width"
      fields+=('bold accent/surface' "$REPLY   ")
    else
      fields+=('bold accent/surface' '⚡ ')
    fi
  fi
  fields+=('bold accent/surface' "${workspace:-/}")
  [[ -n $branch ]] && fields+=('muted/surface' "$branch")
  fields+=('bold warning/surface' "   $ZCODER_MODEL")
  for style field in "${fields[@]}"; do
    (( width > 0 )) || break
    zcoder_terminal_safe "$field"; field="${REPLY//$'\n'/ }"
    if (( ${(m)#field} > width )); then
      [[ $field == ' '* ]] && (( width < 7 )) && break
      zcoder_clip "$field" $((width-1)); field="$REPLY…"
    fi
    spans+=("$style" "$field")
    (( width -= ${(m)#field} ))
  done
  badge=$UI_STATUS_DISPLAY
  if (( ${(m)#badge} > status_limit )); then
    zcoder_clip "$badge" $((status_limit-1)); badge="$REPLY…"
  fi
  # Reserve eight cells for Ready and Working. A long diagnostic can
  # reclaim the space normally used by accounting, never the project name.
  local -i badge_width=${(m)#badge}
  (( badge_width < 8 && status_limit >= 8 )) && badge_width=8
  policy_x=$(( SCREEN_W - badge_width - ${#policy} - 4 - inset ))
  local -i meta_x=$(( policy_x - ${#UI_STATUS_META} - 2 ))
  local -i used=$((identity_width-width)) end=$((policy_x-inset-2))
  if [[ -n $UI_STATUS_META ]] && (( meta_x >= used+inset+2 )); then
    end=$((meta_x-inset-2))
  fi
  # The endpoint can use the space left by a short badge. Keep it whole.
  if [[ -n $endpoint ]] && (( width > 0 && end-used >= ${(m)#endpoint}+2 )); then
    zcoder_terminal_safe "$endpoint"; field="  ${REPLY//$'\n'/ }"
    (( end-used >= ${(m)#field} )) && spans+=('muted/surface' "$field")
  fi
  zcoder_curses clear top_win
  _ui_frame top_win "$SCREEN_W" "$TOP_H"
  (( ${#spans} )) && ui_draw_row top_win "$row" "$inset" "$end" "${spans[@]}"
  if [[ -n $UI_STATUS_META ]] && (( meta_x >= used+inset+2 )); then
    ui_draw_row top_win "$row" "$meta_x" "${#UI_STATUS_META}" 'muted/surface' "$UI_STATUS_META"
  fi
  (( policy_x >= inset )) && ui_draw_row top_win "$row" "$policy_x" "${#policy}" "$policy_attr" "$policy"
  local -i badge_x=$((SCREEN_W-${(m)#badge}-2-inset))
  (( badge_x >= inset )) && ui_draw_row top_win "$row" "$badge_x" "$((SCREEN_W-badge_x-inset))" "$UI_STATUS_ATTR" "● $badge"
  (( defer_refresh )) || terminal_refresh top_win
}

# One owner per edge. The header and editor own the horizontal rules and
# the transcript owns the shared vertical with Sessions. Keep text off rules.
_ui_frame() {
  (( TOP_H > 1 )) || return 0
  local window=$1 line joint
  local -i width=$2 height=$3 row=0
  ui_attr "$window" -reverse -bold -dim frame/surface
  if [[ $window == chat_win ]]; then
    if [[ $UI_BORDER_MODE == rounded ]] &&
       zcoder_curses border "$window" '│' '│' ' ' ' ' '│' '│' '│' '│' 2>/dev/null; then
      return 0
    fi
    # Stock curses has fixed border characters. Clear the two horizontal edges.
    zcoder_curses border "$window"
    line="│${(pl:$((width-2)):: :)}│"
    for row in 0 $((height-1)); do
      zcoder_curses move "$window" "$row" 0
      zcoder_curses string "$window" "$line"
    done
  else
    local left=├ right=┤
    if [[ $window == top_win ]]; then row=$((height-1)); joint=┬
    else joint=┴; fi
    if (( TOP_H == 3 )); then
      ui_border "$window"
    elif [[ $window == top_win ]]; then
      left=┌; right=┐
      [[ $UI_BORDER_MODE == rounded ]] && { left=╭; right=╮; }
    else
      left=└; right=┘
      [[ $UI_BORDER_MODE == rounded ]] && { left=╰; right=╯; }
    fi
    line="$left${(pl:$((width-2))::─:)}$right"
    (( SIDE_W )) && line[SIDE_W+1]=$joint
    zcoder_curses move "$window" "$row" 0
    zcoder_curses string "$window" "$line"
  fi
  return 0
}

_ui_paint_sidebar() {
  (( UI_ACTIVE && SIDE_W > 0 )) || return 0
  local -i defer_refresh=${1:-0} height=$((SCREEN_H-TOP_H-INPUT_H-FOOT_H))
  local -i i row current=${SESSION_IDS[(Ie)$CURRENT_SESSION_ID]} first=1
  local -i start=$(( 1 + !UI_COMPACT ))
  local -i rows=$(( height-start )) meta=0 label_width=$(( SIDE_W-6 ))
  local label style='bold accent/surface'
  local guides="${#INSTRUCTION_SOURCES} guides" profile=${ZCODER_PROFILE:-coding}
  (( ${#INSTRUCTION_SOURCES} == 1 )) && guides='1 guide'
  # Leave a gap before workspace details without pushing sessions offscreen.
  if (( rows >= 12 && rows >= ${#SESSION_IDS}+4 )); then meta=3
  elif (( rows > 4 && rows >= ${#SESSION_IDS}+2 )); then meta=1; fi
  (( rows-=meta ))
  if (( current > rows )); then first=$((current-rows+1)); fi

  zcoder_curses clear side_win
  [[ $UI_FOCUS == sidebar ]] && style='reverse bold accent/surface'
  if (( TOP_H > 1 )); then
    ui_attr side_win -reverse -bold -dim frame/surface
    for (( row=0; row<height; row++ )); do
      zcoder_curses move side_win "$row" 0
      zcoder_curses string side_win '│'
    done
  fi
  ui_draw_row side_win 0 2 "$((SIDE_W-3))" "$style" " [1] Sessions (${#SESSION_IDS}) "
  for (( i=first, row=start; i<=${#SESSION_IDS} && row<start+rows; i++,row++ )); do
    label="${SESSION_TITLES[i]:-Untitled}"
    zcoder_terminal_safe "${label//$'\n'/ }"
    if (( ${(m)#REPLY} > label_width )); then
      zcoder_clip "$REPLY" "$((label_width-1))"; REPLY+=…
    fi
    if [[ "${SESSION_IDS[i]}" == "$CURRENT_SESSION_ID" ]]; then
      zcoder_pad "$REPLY" "$label_width"
      local current_style='bold success/surface'
      [[ $UI_FOCUS == sidebar ]] && current_style='bold reverse accent/surface'
      ui_draw_row side_win "$row" 1 "$((SIDE_W-2))" "$current_style" " ▶ $REPLY"
    else
      ui_draw_row side_win "$row" 4 "$label_width" 'text/surface' "$REPLY"
    fi
  done
  if (( meta )); then
    if (( meta == 3 )); then
      ui_draw_row side_win "$((height-3))" 3 "$((SIDE_W-4))" 'bold accent/surface' 'Workspace'
      ui_draw_row side_win "$((height-1))" 3 "$((SIDE_W-4))" 'accent/surface' '/tools   /context'
    fi
    zcoder_terminal_safe "$profile · $guides"
    ui_draw_row side_win "$((height-1-(meta==3)))" 3 "$((SIDE_W-4))" 'text/surface' "${REPLY//$'\n'/ }"
  fi
  (( defer_refresh )) || terminal_refresh side_win
}

# Consecutive assistant responses and their tools share a visual conversation
# block. Keep event IDs and storage intact for streaming, replay, and selection.
# The previous owner is passed in so full and incremental rendering stay linear.
_ui_assistant_group() {
  emulate -L zsh
  local -i index=$1 previous=${2:-0}
  case "${UI_ROLES[index]}" in
    assistant) REPLY=$(( previous > 0 ? previous : index )) ;;
    tool) REPLY=$previous ;;
    *) REPLY=0 ;;
  esac
}

ui_plain_transcript() {
  local output="" label="" role="" content="" thinking="" time=""
  local -i i group=0 continuation=0
  for (( i=1; i<=${#UI_ROLES}; i++ )); do
    _ui_assistant_group "$i" "$group"; group=$REPLY
    continuation=$(( group > 0 && group != i ))
    (( continuation && ! ${UI_BLOCK_OPEN[group]:-1} )) && continue
    role="${UI_ROLES[i]}"
    content="${UI_CONTENTS[i]}"
    thinking="${UI_THINKINGS[i]}"
    time="${UI_TIMES[i]}"
    case "$role" in
      user) label="You" ;;
      assistant) label="Assistant" ;;
      tool) label="Tool activity" ;;
      claude) label="Claude consultant" ;;
      codex) label="Codex consultant" ;;
      agy) label="Antigravity consultant" ;;
      opencode) label="OpenCode consultant" ;;
      claude_worker) label="Claude worker" ;;
      codex_worker) label="Codex worker" ;;
      agy_worker) label="Antigravity worker" ;;
      opencode_worker) label="OpenCode worker" ;;
      relay) label="Agent relay" ;;
      error) label="Error" ;;
      *) label="${role:u}" ;;
    esac
    if [[ "$role" == tool && -n "${UI_TOOL_NAMES[i]:-}" ]]; then
      label+=" · ${UI_TOOL_SUMMARIES[i]:-${UI_TOOL_NAMES[i]}} · ${UI_TOOL_STATES[i]}"
      if [[ "${UI_BLOCK_OPEN[i]:-1}" == 1 ]]; then
        if [[ ( "${UI_TOOL_NAMES[i]}" == write_file || "${UI_TOOL_NAMES[i]}" == apply_patch ) &&
              ( "${UI_TOOL_STATES[i]}" == completed || "${UI_TOOL_STATES[i]}" == failed ) ]]; then
          : # The stored preview includes the edit and its outcome.
        else
          content=$'Arguments:\n'"${UI_TOOL_ARGS[i]}"$'\n\nResult:\n'"${UI_TOOL_RESULTS[i]:-(No result yet.)}"
        fi
      fi
    fi
    [[ -n "$output" ]] && output+=$'\n'
    if [[ "$role" != assistant ]] || (( ! continuation )); then
      output+="=== ${label}${time:+  ${time}} ==="$'\n'
    fi
    if (( group == i && ! ${UI_BLOCK_OPEN[i]:-1} )); then
      output+=$'[collapsed]\n'
      continue
    fi
    if [[ -n "$thinking" ]] && (( ${UI_REASONING_OPEN[i]:-0} )); then
      output+=$'Reasoning:\n'"$thinking"$'\n\n'
    fi
    if [[ "$role" != assistant && "${UI_BLOCK_OPEN[i]:-1}" == 0 ]]; then
      output+=$'[collapsed]\n'
    elif [[ -n "$content" ]]; then
      output+="$content"$'\n'
    fi
  done
  [[ -n "$output" ]] || output="(No transcript events yet.)"$'\n'
  REPLY="$output"
}

# Leave curses temporarily and print a stable plain-text transcript. While the
# screen is not being repainted, the terminal's native mouse selection and
# clipboard shortcuts work normally without adding a clipboard dependency.
ui_copy_view() {
  emulate -L zsh
  setopt localtraps
  local transcript=""
  local -i copy_result=0 restore_result=0 copy_interrupted=0
  # Zsh can run always before EXIT cleanup. Release ownership first on exit
  # signals so restoration cannot briefly reopen the screen during shutdown.
  # The foreground helper temporarily replaces INT with its return-to-UI trap.
  trap 'ui_end; exit 130' INT
  trap 'ui_end; exit 143' TERM
  trap 'ui_end; exit 129' HUP
  (( UI_ACTIVE )) || return 1
  (( $+functions[state_save_session] )) && state_save_session
  if (( $# )); then transcript=$1
  elif (( UI_DOCUMENT_TAB > 3 )); then transcript=${UI_DOCUMENT_TEXTS[$UI_DOCUMENT_TAB]}
  else ui_plain_transcript; transcript="$REPLY"; fi
  zcoder_terminal_safe "$transcript"; transcript="$REPLY"
  if ! ui_suspend; then
    ui_status_notice warning 'Could not release the terminal for copy view.'
    return 1
  fi
  {
    _ui_copy_transcript "$transcript"
    copy_result=$?
    (( copy_interrupted )) && copy_result=130
  } always {
    # Exit cleanup clears UI_SUSPENDED: never reopen a terminating session.
    if (( UI_SUSPENDED )); then
      ui_resume || restore_result=$?
    fi
  }
  (( restore_result == 0 )) || return "$restore_result"
  return "$copy_result"
}

# A fixed internal foreground action; no command string or model tool is run.
_ui_copy_transcript() {
  emulate -L zsh
  setopt localtraps
  local ignored=''
  local -i read_result=0
  # The caller owns this flag: an interrupted read can return 1 even when the
  # trap returns 130, and can leave this helper before its following commands.
  trap 'copy_interrupted=1; return 130' INT
  {
    print -rn -- $'\e[2J\e[H'
    print -r -- "pcoder.psh transcript copy view"
    print -r -- "Select text with the terminal mouse and use its normal copy shortcut. Scroll as needed."
    print -r -- "Press Enter or Ctrl-C when finished to return to zcoder."
    print -r -- ""
    print -r -- "$1"
    print -r -- ""
    print -rn -- "Press Enter to return: "
  } > /dev/tty || return 1
  (( copy_interrupted )) && return 130
  IFS= read -r ignored < /dev/tty
  read_result=$?
  (( copy_interrupted )) && return 130
  return "$read_result"
}

_ui_add_line() {
  UI_LINE_NATIVE[${#UI_LINES}+1]=0
  UI_COPY_TEXTS+=(""); UI_COPY_COLUMNS+=(-1); UI_COPY_GAPS+=($'\n')
  UI_LINES+=("$1")
  UI_ATTRS+=("${2:-white/black}")
  UI_LINE_SEGMENT_STARTS+=(0)
  UI_LINE_SEGMENT_COUNTS+=(0)
}

_ui_add_segment() {
  local text="$1" attr="${2:-white/black}"
  [[ -n "$text" ]] || return 0
  local -i line_index=${#UI_LINES}
  if (( UI_LINE_SEGMENT_COUNTS[line_index] == 0 )); then
    UI_LINE_SEGMENT_STARTS[line_index]=$(( ${#UI_SEGMENT_TEXTS} + 1 ))
  fi
  UI_SEGMENT_TEXTS+=("$text")
  UI_SEGMENT_ATTRS+=("$attr")
  (( UI_LINE_SEGMENT_COUNTS[line_index]++ ))
}

_ui_language_for_path() {
  local path="${1:l}" name="${1:t:l}" extension="${1:e:l}"
  case "$name" in
    makefile|gnumakefile) REPLY="make"; return ;;
    dockerfile|containerfile) REPLY="shell"; return ;;
  esac
  case "$extension" in
    zsh|sh|bash) REPLY="shell" ;;
    py|pyw) REPLY="python" ;;
    js|jsx|mjs|cjs) REPLY="javascript" ;;
    ts|tsx|mts|cts) REPLY="typescript" ;;
    rs) REPLY="rust" ;;
    go) REPLY="go" ;;
    c|h|cc|cpp|cxx|hpp|hxx) REPLY="c" ;;
    java|kt|kts|swift|cs) REPLY="c-like" ;;
    rb) REPLY="ruby" ;;
    lua) REPLY="lua" ;;
    sql) REPLY="sql" ;;
    json|jsonc) REPLY="json" ;;
    yaml|yml) REPLY="yaml" ;;
    toml) REPLY="toml" ;;
    html|htm|xml|svg) REPLY="markup" ;;
    css|scss|sass|less) REPLY="css" ;;
    md|markdown) REPLY="markdown" ;;
    *) REPLY="plain" ;;
  esac
}

_ui_keywords_for_language() {
  case "$1" in
    shell|make)
      REPLY="if then elif else fi for while until do done case esac in function select time coproc local typeset export readonly return break continue source exec command builtin"
      ;;
    python)
      REPLY="and as assert async await break class continue def del elif else except finally for from global if import in is lambda nonlocal not or pass raise return try while with yield match case"
      ;;
    javascript|typescript)
      REPLY="async await break case catch class const continue debugger default delete do else export extends finally for from function get if import in instanceof interface let new of package private protected public return set static super switch throw try typeof var void while with yield implements enum type namespace declare readonly abstract"
      ;;
    rust)
      REPLY="as async await break const continue crate dyn else enum extern false fn for if impl in let loop match mod move mut pub ref return self Self static struct super trait true type unsafe use where while"
      ;;
    go)
      REPLY="break case chan const continue default defer else fallthrough for func go goto if import interface map package range return select struct switch type var"
      ;;
    c|c-like)
      REPLY="alignas alignof asm auto bool break case catch char class const constexpr continue default delete do double else enum explicit export extern false float for friend goto if inline int interface long namespace new nullptr operator private protected public register return short signed sizeof static struct switch template this throw true try typedef typename union unsigned using virtual void volatile while"
      ;;
    ruby)
      REPLY="alias and begin break case class def defined do else elsif end ensure false for if in module next nil not or redo rescue retry return self super then true undef unless until when while yield"
      ;;
    lua)
      REPLY="and break do else elseif end false for function goto if in local nil not or repeat return then true until while"
      ;;
    sql)
      REPLY="select from where join inner left right full on as and or not null insert into values update set delete create alter drop table index view group by order having limit offset union all distinct case when then else end"
      ;;
    *) REPLY="" ;;
  esac
}

# Lightweight, dependency-free lexer for edit previews. It intentionally
# highlights broad token classes rather than trying to parse a full language
# grammar inside the curses renderer.
_ui_add_syntax_line() {
  local line="$1" language="${2:-plain}" prefix="${3:-  }"
  _ui_add_line "${prefix}${line}" "white/black"
  _ui_add_segment "$prefix" "dim white/black"
  [[ "$language" == plain ]] && { _ui_add_segment "$line" "white/black"; return 0; }

  if [[ "$language" == markdown && "$line" == [[:space:]]#\#* ]]; then
    _ui_add_segment "$line" "bold magenta/black"
    return 0
  fi

  _ui_keywords_for_language "$language"
  local keywords=" $REPLY " token="" ch="" pair="" quote="" next=""
  local -i index=1 start length=${#line} escaped=0
  while (( index <= length )); do
    ch="${line[index]}"
    pair="${line[index,$(( index + 1 ))]}"

    if [[ "$ch" == [[:space:]] ]]; then
      start=$index
      while (( index <= length )) && [[ "${line[index]}" == [[:space:]] ]]; do (( index++ )); done
      _ui_add_segment "${line[start,$(( index - 1 ))]}" "white/black"
      continue
    fi

    case "$language" in
      shell|make|python|ruby|yaml|toml)
        if [[ "$ch" == \# ]]; then _ui_add_segment "${line[index,-1]}" "dim green/black"; break; fi
        ;;
      javascript|typescript|rust|go|c|c-like|css)
        if [[ "$pair" == "//" || "$pair" == "/*" ]]; then _ui_add_segment "${line[index,-1]}" "dim green/black"; break; fi
        ;;
      lua|sql)
        if [[ "$pair" == "--" ]]; then _ui_add_segment "${line[index,-1]}" "dim green/black"; break; fi
        ;;
      markup)
        if [[ "${line[index,$(( index + 3 ))]}" == "<!--" ]]; then _ui_add_segment "${line[index,-1]}" "dim green/black"; break; fi
        ;;
    esac

    if [[ "$ch" == \" || "$ch" == "'" || "$ch" == \` ]]; then
      quote="$ch"; start=$index; (( index++ )); escaped=0
      while (( index <= length )); do
        ch="${line[index]}"
        if (( escaped )); then
          escaped=0
        elif [[ "$ch" == \\ ]]; then
          escaped=1
        elif [[ "$ch" == "$quote" ]]; then
          (( index++ ))
          break
        fi
        (( index++ ))
      done
      _ui_add_segment "${line[start,$(( index - 1 ))]}" "yellow/black"
      continue
    fi

    if [[ "$ch" == \$ ]]; then
      start=$index; (( index++ ))
      if (( index <= length )) && [[ "${line[index]}" == \{ ]]; then
        while (( index <= length )) && [[ "${line[index]}" != \} ]]; do (( index++ )); done
        (( index <= length )) && (( index++ ))
      else
        while (( index <= length )) && [[ "${line[index]}" == [[:alnum:]_] ]]; do (( index++ )); done
      fi
      _ui_add_segment "${line[start,$(( index - 1 ))]}" "bold cyan/black"
      continue
    fi

    if [[ "$ch" == [[:digit:]] ]]; then
      start=$index
      while (( index <= length )) && [[ "${line[index]}" == [[:alnum:]_.] ]]; do (( index++ )); done
      _ui_add_segment "${line[start,$(( index - 1 ))]}" "cyan/black"
      continue
    fi

    if [[ "$ch" == [[:alpha:]_] ]]; then
      start=$index
      while (( index <= length )) && [[ "${line[index]}" == [[:alnum:]_] ]]; do (( index++ )); done
      token="${line[start,$(( index - 1 ))]}"
      next="${line[index]:-}"
      if [[ "$keywords" == *" $token "* ]]; then
        _ui_add_segment "$token" "bold magenta/black"
      elif [[ "$token" == true || "$token" == false || "$token" == null || "$token" == nil || "$token" == None ]]; then
        _ui_add_segment "$token" "bold cyan/black"
      elif [[ "$next" == "(" ]]; then
        _ui_add_segment "$token" "bold cyan/black"
      else
        _ui_add_segment "$token" "white/black"
      fi
      continue
    fi

    if [[ "$ch" == [\{\}\[\]\(\):\;,\.\=\+\-\*\/\%\<\>\!\&\|] ]]; then
      _ui_add_segment "$ch" "cyan/black"
    else
      _ui_add_segment "$ch" "white/black"
    fi
    (( index++ ))
  done
}

# Both preview renderers use the same cell boundaries as the editor.
_ui_add_hard_wrapped() {
  local content="$1" prefix="${3:-  }" attr="${4:-white/black}" line part gap
  local -i available=$(( $2 - ${(m)#prefix} ))
  (( available < 1 )) && available=1
  for line in "${(@ps:\n:)content}"; do
    zcoder_hard_wrap "$line" "$available"
    gap=$'\n'
    for part in "${ZCODER_WRAPPED[@]}"; do
      _ui_add_line "${prefix}${part}" "$attr"
      _ui_copy_row "$prefix" "$part" "$gap"
      gap=''
    done
  done
}

_ui_add_syntax_wrapped() {
  local content="$1" prefix="${3:-  }" language="${4:-plain}" line part gap
  local -i available=$(( $2 - ${(m)#prefix} ))
  (( available < 1 )) && available=1
  for line in "${(@ps:\n:)content}"; do
    zcoder_hard_wrap "$line" "$available"
    gap=$'\n'
    for part in "${ZCODER_WRAPPED[@]}"; do
      _ui_add_syntax_line "$part" "$language" "$prefix"
      _ui_copy_row "$prefix" "$part" "$gap"
      gap=''
    done
  done
}

_ui_diff_attr() {
  case "$1" in
    'diff --git '*|'index '*) REPLY="bold cyan/black" ;;
    '--- '*|'+++ '*) REPLY="bold cyan/black" ;;
    '@@'*) REPLY="bold magenta/black" ;;
    '+'*) REPLY="green/black" ;;
    '-'*) REPLY="red/black" ;;
    '!'*) REPLY="yellow/black" ;;
    *) REPLY="dim white/black" ;;
  esac
}

_ui_add_tool_content() {
  local content="$1" width="$2" path="" language="plain" attr=""
  local -a lines=("${(@f)content}")
  local -i count=${#lines} index
  (( count > 0 )) || return 0

  if [[ "${lines[1]}" == "Write File("* && "${lines[1]}" == *")" ]]; then
    path="${lines[1][12,-2]}"
    _ui_language_for_path "$path"; language="$REPLY"
    _ui_add_hard_wrapped "${lines[1]}" "$width" "  " "bold cyan/black"
    for (( index=2; index<count; index++ )); do
      _ui_add_syntax_wrapped "${lines[index]}" "$width" "  " "$language"
    done
  elif [[ "${lines[1]}" == "Apply Patch" ]]; then
    _ui_add_hard_wrapped "${lines[1]}" "$width" "  " "bold cyan/black"
    for (( index=2; index<count; index++ )); do
      _ui_diff_attr "${lines[index]}"; attr="$REPLY"
      _ui_add_hard_wrapped "${lines[index]}" "$width" "  " "$attr"
    done
  elif [[ "${lines[1]}" == "Calling "* ]]; then
    _ui_add_hard_wrapped "${lines[1]}" "$width" "  " "bold yellow/black"
    return 0
  else
    _ui_add_wrapped "$content" "$width" "  " "white/black"
    return 0
  fi

  if (( count > 1 )); then
    [[ "${lines[count]}" == '✓'* ]] && attr="bold green/black" || attr="bold red/black"
    _ui_add_hard_wrapped "${lines[count]}" "$width" "  " "$attr"
  fi
}

_ui_add_wrapped() {
  local content="$1" width="$2" prefix="${3:-  }" attr="${4:-white/black}" line wrapped gap
  local -i offset used row
  for line in "${(@ps:\n:)content}"; do
    zcoder_wrap "$line" $(( width - ${(m)#prefix} ))
    gap=$'\n'; offset=0; row=0
    for wrapped in "${ZCODER_WRAPPED[@]}"; do
      (( row++ ))
      _ui_add_line "${prefix}${wrapped}" "$attr"
      _ui_copy_row "$prefix" "$wrapped" "$gap"
      used=$ZCODER_WRAPPED_LENGTHS[row]
      gap=${line[offset+${#wrapped}+1,offset+used]}
      (( offset+=used ))
    done
  done
}

# Keep the outcome visible even if the target has to be elided. Preserve
# argument/result text and the full transcript's transport-independent labels.
_ui_tool_heading() {
  local -i i=$1 width=$2 room tail
  local time=$3
  local outcome=${UI_TOOL_STATES[i]} style='muted/surface' mark='▶' stamp=''
  local summary="${UI_TOOL_SUMMARIES[i]:-${UI_TOOL_NAMES[i]}}" label target='' prefix
  case $outcome in
    completed) outcome=done; style='success/surface' ;;
    failed) style='bold error/surface' ;;
    interrupted|pending) style='bold warning/surface' ;;
    running) style='bold accent/surface' ;;
  esac
  (( ${UI_BLOCK_OPEN[i]:-1} )) && mark='▼'
  zcoder_terminal_safe "$summary"; summary="${REPLY//$'\n'/ }"
  label=$summary
  if [[ $summary == *'('*')' ]]; then
    label=${summary%%\(*}
    target="${summary#*\(}"; target="${target%\)}"
  fi
  prefix="  $mark ${(r:7:)outcome}  "
  [[ $outcome == interrupted ]] && prefix="  $mark interrupted  "
  (( width < 46 )) && prefix="$mark $outcome "
  if [[ -n $target ]]; then
    label+='  '
    room=$(( width-${(m)#prefix}-${(m)#label} ))
    if (( room > 0 && ${(m)#target} > room )); then
      tail=0
      case ${UI_TOOL_NAMES[i]} in
        read_file|read_file_range|list_files|replace_text|write_file|read_skill_resource)
          tail=$(( (room-1)*2/3 )) ;;
      esac
      # m counts display cells. Left padding keeps the filename end when a
      # path is too wide, right padding retains the beginning of a command.
      zcoder_clip "$target" "$((room-tail-1))"
      if (( tail )); then target="$REPLY…${(ml:$tail:)target}"
      else target="$REPLY…"; fi
    fi
  fi
  if (( ${UI_BLOCK_OPEN[i]:-1} )) &&
     (( ${(m)#prefix}+${(m)#label}+${(m)#target}+${(m)#time}+2 <= width )); then
    stamp="  $time"
  fi
  _ui_add_line "$prefix$label$target$stamp" "$style"
  _ui_add_segment "$prefix" "$style"
  _ui_add_segment "$label" 'bold accent/surface'
  _ui_add_segment "$target" 'text/surface'
  _ui_add_segment "$stamp" 'muted/surface'
}

_ui_render_one_message() {
  local -i i=$1 width=$2 think_lines group continuation
  local role content thinking time attr=white/black title
  local -a thinking_lines=()
  UI_MESSAGE_STARTS[i]=$(( ${#UI_LINES} + 1 ))
  UI_MESSAGE_SEGMENT_STARTS[i]=$(( ${#UI_SEGMENT_TEXTS} + 1 ))
  _ui_assistant_group "$i" "${UI_ASSISTANT_GROUPS[i-1]:-0}"
  group=$REPLY; UI_ASSISTANT_GROUPS[i]=$group
  continuation=$(( group > 0 && group != i ))
  (( continuation && ! ${UI_BLOCK_OPEN[group]:-1} )) && return 0
  role="${UI_ROLES[i]}"; content="${UI_CONTENTS[i]}"; thinking="${UI_THINKINGS[i]}"; time="${UI_TIMES[i]}"
  # Leading gaps belong to the incoming event. Appending a folded tool
  # never needs to modify the already cached event above it.
  if (( ! UI_COMPACT )) &&
     [[ $i == 1 || ( -n ${UI_LINES[-1]} && ! ( $role == tool && ${UI_ROLES[i-1]} == tool &&
       ${UI_BLOCK_OPEN[i-1]:-1} == 0 && ${UI_BLOCK_OPEN[i]:-1} == 0 ) ) ]]; then
    _ui_add_line '' default/default
    UI_LINE_NATIVE[-1]=gap
    (( UI_MESSAGE_STARTS[i]++ ))
  fi
  # Assistant continuations share their first heading. Avoid allocating or
  # formatting another one on every update of the streaming suffix.
  if [[ $role != assistant ]] || (( ! continuation || i == UI_STREAM_INDEX )); then
    if [[ $time == *[^0-9:]* ]]; then
      zcoder_terminal_safe "$time"; time="${REPLY//$'\n'/ }"
    fi
    if [[ $role == tool && -n ${UI_TOOL_NAMES[i]:-} ]]; then
      _ui_tool_heading "$i" "$width" "$time"
    elif [[ $role == assistant ]] && (( continuation )); then
      _ui_add_line "  receiving · $time" "dim $attr"
    else
      case "$role" in
        user) title='🧑 You'; attr='success/surface' ;;
        assistant) title='🤖 Assistant'; attr='accent/surface' ;;
        tool) title="⚙ Tool activity"; attr="muted/surface" ;;
        claude) title="◇ Claude consultant"; attr="cyan/black" ;;
        codex) title="◇ Codex consultant"; attr="cyan/black" ;;
        agy) title="◇ Antigravity consultant"; attr="cyan/black" ;;
        opencode) title="◇ OpenCode consultant"; attr="cyan/black" ;;
        claude_worker) title="◆ Claude worker"; attr="green/black" ;;
        codex_worker) title="◆ Codex worker"; attr="green/black" ;;
        agy_worker) title="◆ Antigravity worker"; attr="green/black" ;;
        opencode_worker) title="◆ OpenCode worker"; attr="green/black" ;;
        relay) title="↪ Agent relay"; attr="magenta/black" ;;
        error) title="⚠ Error"; attr="red/black" ;;
        *) title="ℹ ${role}"; attr="magenta/black" ;;
      esac
      if [[ -n $content || $role == assistant ]]; then
        [[ "${UI_BLOCK_OPEN[i]:-1}" == 0 ]] && title=" ▶ $title" || title=" ▼ $title"
      fi
      if (( i == UI_STREAM_INDEX )); then
        time+=" · receiving"
        (( ${(m)#title}+2+${(m)#time} > width )) && time=receiving
        (( ${(m)#title}+2+${(m)#time} > width )) && { title="▼ receiving"; time=''; }
      fi
      if [[ -n $time ]] && (( ${(m)#title}+2+${(m)#time} <= width )); then
        _ui_add_line "$title  $time" "bold $attr"
        _ui_add_segment "$title" "bold $attr"
        _ui_add_segment "  $time" "muted/surface"
      else
        _ui_add_line "$title" "bold $attr"
      fi
    fi
  fi
  [[ $role == assistant ]] && attr=white/black
  (( group == i && ! ${UI_BLOCK_OPEN[i]:-1} )) && return 0
  if [[ -n "$thinking" ]]; then
    thinking_lines=("${(@f)thinking}")
    think_lines=${#thinking_lines}
    if (( ${UI_REASONING_OPEN[i]:-0} )); then
      _ui_add_line "  ▼ Reasoning (${think_lines} lines)" "bold magenta/black"
      _ui_add_wrapped "$thinking" "$width" "    " "dim magenta/black"
    else
      _ui_add_line "  ▶ Reasoning (${think_lines} lines) [^R to expand]" "dim magenta/black"
    fi
  fi
  if [[ "$role" != assistant && "${UI_BLOCK_OPEN[i]:-1}" == 0 ]]; then
    : # Keep the role and independently foldable reasoning visible.
  elif [[ "$role" == tool && -n "${UI_TOOL_NAMES[i]:-}" ]]; then
    if [[ "${UI_TOOL_STATES[i]}" == completed && -n "${UI_TOOL_DIFFS[i]:-}" ]]; then
      ui_add_diff "$i" "$width" || _ui_add_wrapped "${UI_TOOL_DIFFS[i]}" "$width" '  ' 'white/black'
      _ui_add_wrapped "${UI_TOOL_RESULTS[i]}" "$width" '  ' 'dim white/black'
    elif [[ ( "${UI_TOOL_NAMES[i]}" == write_file || "${UI_TOOL_NAMES[i]}" == apply_patch ) &&
          ( "${UI_TOOL_STATES[i]}" == completed || "${UI_TOOL_STATES[i]}" == failed ) ]]; then
      zcoder_terminal_safe "$content"
      _ui_add_tool_content "$REPLY" "$width"
    else
      _ui_add_line "  Arguments" "dim cyan/black"
      zcoder_terminal_safe "${UI_TOOL_ARGS[i]}"
      _ui_add_wrapped "$REPLY" "$width" "    " "dim white/black"
      _ui_add_line "  Result" "dim cyan/black"
      zcoder_terminal_safe "${UI_TOOL_RESULTS[i]:-(No result yet.)}"
      _ui_add_wrapped "$REPLY" "$width" "    " "white/black"
    fi
  elif [[ "$role" == tool ]]; then
    _ui_add_tool_content "$content" "$width"
  elif [[ -n "$content" ]]; then
    case "$role" in
      user)
        zcoder_terminal_safe "$content"
        _ui_add_markdown "$REPLY" "$width" "white/black" newline
        ;;
      assistant|claude|codex|agy|opencode|*_worker)
        zcoder_terminal_safe "$content"
        _ui_add_markdown "$REPLY" "$width" "$attr"
        ;;
      *) _ui_add_wrapped "$content" "$width" "  " "$attr" ;;
    esac
  fi
  return 0
}

_ui_welcome() {
  local -i width=$1
  local shell='' label=Shell
  ui_shell_policy
  case $REPLY in
    …) shell='Waiting for server policy' ;;
    ask) shell='Ask before running commands' ;;
    per-command) shell='Ask for each command' ;;
    allow) shell='Commands allowed without prompting' ;;
    deny) shell='Commands disabled' ;;
  esac
  if [[ ${REMOTE_MODE:-local} == client && $REPLY != … ]]; then label='Shell at connection'; fi
  (( UI_COMPACT )) || _ui_add_line '' default/default
  _ui_add_line "  👋 Welcome to pcoder.psh" 'bold accent/surface'
  (( UI_COMPACT )) || _ui_add_line '' default/default
  if [[ ${ZCODER_PROFILE:-coding} == coding ]] && (( ! UI_COMPACT && width >= 58 )); then
    _ui_add_wrapped 'Ask me to explain code, fix a bug, or run the tests.' "$width" '  ' 'text/surface'
  else
    _ui_add_wrapped 'What should we work on?' "$width" '  ' 'text/surface'
  fi
  _ui_add_wrapped "$label · $shell" "$width" '  ' 'text/surface'
  (( UI_COMPACT )) || _ui_add_line '' default/default
  local -a shortcuts=(/sessions 'Resume a session' /tools 'Inspect tools' /help 'Browse shortcuts')
  if (( ! UI_COMPACT )) && [[ ${REMOTE_MODE:-local} != client ]]; then
    shortcuts=(/model 'Switch models' "${shortcuts[@]}")
  fi
  local command_name description
  for command_name description in "${shortcuts[@]}"; do
    _ui_add_line "  ${(r:12:)command_name}$description" 'text/surface'
    _ui_add_segment "  ${(r:12:)command_name}" 'bold accent/surface'
    _ui_add_segment "$description" 'text/surface'
  done
}

ui_render_messages() {
  local -i width=$1 count=${#UI_ROLES} i
  UI_LINES=(); UI_ATTRS=(); UI_LINE_NATIVE=()
  UI_COPY_TEXTS=(); UI_COPY_COLUMNS=(); UI_COPY_GAPS=()
  UI_LINE_SEGMENT_STARTS=(); UI_LINE_SEGMENT_COUNTS=()
  UI_SEGMENT_TEXTS=(); UI_SEGMENT_ATTRS=()
  UI_MESSAGE_STARTS=(); UI_MESSAGE_SEGMENT_STARTS=()
  UI_ASSISTANT_GROUPS=()
  UI_RENDER_DIRTY_FROM=0
  if (( count == 0 )); then
    UI_RENDER_COUNT=0
    UI_RENDER_CACHE_KEY=''
    _ui_welcome "$width"
    return 0
  fi
  for (( i=1; i<=count; i++ )); do
    _ui_render_one_message "$i" "$width"
  done
  UI_RENDER_CACHE_KEY="${UI_TRANSCRIPT_GENERATION}:${width}:${ZCODER_MODEL}:${UI_MARKDOWN_BACKEND}:${UI_COMPACT}"
  UI_RENDER_COUNT=$count
}

_ui_paint_chat() {
  (( UI_ACTIVE )) || return 0
  if (( UI_DOCUMENT_TAB > 3 )); then _ui_document_tab_draw; return 0; fi
  local -i defer_refresh="${1:-0}"
  local -i inner_w=$(( SCREEN_W - SIDE_W - 2 )) inner_h=$(( SCREEN_H - TOP_H - INPUT_H - FOOT_H - 1 ))
  local -i total row idx max_scroll segment_start segment_count segment_index selected=0
  local attr="" padding="${(pl:inner_w:: :)}" cache_key="${UI_TRANSCRIPT_GENERATION}:${inner_w}:${ZCODER_MODEL}:${UI_MARKDOWN_BACKEND}:${UI_COMPACT}"
  local -a row_spans=()
  local -i message_count=${#UI_ROLES} render_index
  if [[ "$cache_key" != "$UI_RENDER_CACHE_KEY" ]] || \
     (( message_count < UI_RENDER_COUNT )) || (( UI_RENDER_COUNT == 0 && message_count > 0 )); then
    # Anchor a manual scroll to the same event across rewraps and density
    # changes. This lookup runs only when replacing the whole cached layout.
    local -i anchor=0 offset=0 lo=1 hi=$UI_RENDER_COUNT mid
    if (( ! UI_AUTO_SCROLL && UI_SCROLL > 0 && hi <= message_count )) &&
       [[ $UI_RENDER_CACHE_KEY == "${UI_TRANSCRIPT_GENERATION}:"* ]]; then
      while (( lo <= hi )); do
        mid=$(( (lo+hi)/2 ))
        if (( UI_MESSAGE_STARTS[mid] <= UI_SCROLL+1 )); then
          anchor=$mid; lo=$(( mid+1 ))
        else hi=$(( mid-1 )); fi
      done
      (( anchor )) && offset=$(( UI_SCROLL+1-UI_MESSAGE_STARTS[anchor] ))
    fi
    ui_render_messages "$inner_w"
    if (( anchor )); then
      UI_SCROLL=$(( UI_MESSAGE_STARTS[anchor]-1+offset ))
      if (( anchor < message_count && UI_SCROLL >= UI_MESSAGE_STARTS[anchor+1]-1 )); then
        UI_SCROLL=$(( UI_MESSAGE_STARTS[anchor+1]-2 ))
      fi
    fi
  else
    if (( UI_RENDER_DIRTY_FROM > 0 && UI_RENDER_DIRTY_FROM <= UI_RENDER_COUNT )); then
      # Discard only the stale suffix. Expanding the retained prefix of every
      # array copies the entire transcript on each streamed update.
      local -i first_line=$(( UI_MESSAGE_STARTS[UI_RENDER_DIRTY_FROM] ))
      [[ ${UI_LINE_NATIVE[first_line-1]:-} == gap ]] && (( first_line-- ))
      local -i first_segment=$(( UI_MESSAGE_SEGMENT_STARTS[UI_RENDER_DIRTY_FROM] ))
      UI_LINES[first_line,-1]=()
      UI_ATTRS[first_line,-1]=()
      UI_LINE_NATIVE[first_line,-1]=()
      UI_COPY_TEXTS[first_line,-1]=()
      UI_COPY_COLUMNS[first_line,-1]=()
      UI_COPY_GAPS[first_line,-1]=()
      UI_LINE_SEGMENT_STARTS[first_line,-1]=()
      UI_LINE_SEGMENT_COUNTS[first_line,-1]=()
      UI_SEGMENT_TEXTS[first_segment,-1]=()
      UI_SEGMENT_ATTRS[first_segment,-1]=()
      UI_RENDER_COUNT=$(( UI_RENDER_DIRTY_FROM - 1 ))
    fi
    for (( render_index=UI_RENDER_COUNT+1; render_index<=message_count; render_index++ )); do
      _ui_render_one_message "$render_index" "$inner_w"
    done
    UI_RENDER_COUNT=$message_count
    UI_RENDER_DIRTY_FROM=0
  fi
  UI_RENDER_DIRTY_FROM=0
  total=${#UI_LINES}; max_scroll=$(( total - inner_h )); (( max_scroll < 0 )) && max_scroll=0
  (( UI_AUTO_SCROLL )) && UI_SCROLL=$max_scroll
  if [[ "$UI_FOCUS" == chat ]] && (( message_count > 0 )); then
    (( UI_SELECTED_EVENT > 0 && UI_SELECTED_EVENT <= message_count )) || UI_SELECTED_EVENT=$message_count
    local -i selected_group=${UI_ASSISTANT_GROUPS[UI_SELECTED_EVENT]:-0}
    if (( selected_group > 0 && ! ${UI_BLOCK_OPEN[selected_group]:-1} )); then
      UI_SELECTED_EVENT=$selected_group
    fi
    selected=${UI_MESSAGE_STARTS[UI_SELECTED_EVENT]:-1}
    if (( UI_REVEAL_SELECTED )); then
      local -i selected_line=$selected
      if (( selected_line <= UI_SCROLL )); then
        UI_SCROLL=$(( selected_line - 1 ))
      elif (( selected_line > UI_SCROLL + inner_h )); then
        UI_SCROLL=$(( selected_line - inner_h ))
      fi
    fi
  fi
  UI_REVEAL_SELECTED=0
  (( UI_SCROLL > max_scroll )) && UI_SCROLL=$max_scroll
  (( UI_SCROLL < 0 )) && UI_SCROLL=0
  ui_selection_cancel
  zcoder_curses clear chat_win
  _ui_frame chat_win "$((inner_w+2))" "$((inner_h+1))"
  if (( ${#UI_DOCUMENT_PATHS} )); then
    _ui_document_tabs_draw
  else
    local heading=" Agent Transcript (${#UI_ROLES} events) " heading_style='bold accent/surface'
    (( ${#UI_ROLES} == 1 )) && heading=' Agent Transcript (1 event) '
    (( inner_w < ${#heading}+2 )) && heading=' Transcript '
    [[ $UI_FOCUS == chat ]] && heading_style='reverse bold accent/surface'
    ui_draw_row chat_win 0 2 "$((inner_w-2))" "$heading_style" "$heading"
  fi
  for (( row=1; row<=inner_h; row++ )); do
    idx=$(( UI_SCROLL + row ))
    (( idx <= total )) || break
    [[ ${UI_LINE_NATIVE[idx]:-} == gap ]] && continue
    if [[ "${UI_LINE_NATIVE[idx]:-0}" == diff:* ]]; then
      local diff_position="${UI_LINE_NATIVE[idx]#diff:}" diff_event='' diff_first=''
      local -i diff_height=1
      diff_event="${diff_position%%:*}"; diff_first="${diff_position##*:}"
      while (( row+diff_height <= inner_h && idx+diff_height <= total )) &&
          [[ "${UI_LINE_NATIVE[idx+diff_height]}" == "diff:$diff_event:"* ]]; do (( diff_height++ )); done
      if ui_draw_diff chat_win "$row" 1 "$diff_height" "$inner_w" "$diff_event" "$(( diff_first+1 ))" "$idx"; then
        (( row += diff_height-1 ))
        continue
      fi
    fi
    row_spans=()
    segment_count=${UI_LINE_SEGMENT_COUNTS[idx]:-0}
    if (( idx == selected )); then
      row_spans+=("${UI_ATTRS[idx]} reverse bold" "${UI_LINES[idx]}$padding")
    elif (( segment_count > 0 )); then
      segment_start=${UI_LINE_SEGMENT_STARTS[idx]}
      for (( segment_index=segment_start; segment_index<segment_start+segment_count; segment_index++ )); do
        row_spans+=("${UI_SEGMENT_ATTRS[segment_index]}" "${UI_SEGMENT_TEXTS[segment_index]}")
      done
      row_spans+=("default/default" "$padding")
    else
      attr="${UI_ATTRS[idx]}"
      row_spans+=("$attr" "${UI_LINES[idx]}$padding")
    fi
    if [[ "${UI_LINE_NATIVE[idx]:-0}" == 1 ]]; then
      ui_markdown_draw_row chat_win "$row" 1 "$inner_w" "${row_spans[@]}"
    else
      (( ${#row_spans} )) && ui_draw_row chat_win "$row" 1 "$inner_w" "${row_spans[@]}"
    fi
  done

  (( defer_refresh )) || terminal_refresh chat_win
}

_ui_paint_input() {
  (( UI_ACTIVE )) || return 0
  local -i defer_refresh="${1:-0}"
  local -i title_row=$(( TOP_H > 1 ))
  local -i max_rows=$(( INPUT_H - UI_SLASH_ROWS - TOP_H )) row visual_row cursor_y cursor_x total
  local visible="" marker="" title=" [2] Prompt " hint=" Alt+Enter newline "
  ui_input_width
  input_layout "$REPLY" "$max_rows"
  if (( UI_ACTIVITY_DEPTH > 0 )); then
    hint=" Draft only · send when work finishes "
    if [[ -n "${INPUT_QUEUE_TURN_ID:-}${REMOTE_INPUT_TURN_ID:-}" ]]; then
      hint=" Enter steer · Ctrl+G follow-up "
      (( SCREEN_W < 48 )) && hint=" Enter steer "
    elif (( SCREEN_W < 54 )); then
      hint=" Draft only "
    fi
  fi
  total=${#INPUT_VISUAL_LINES}
  zcoder_curses clear input_win
  if (( total > INPUT_VISIBLE_ROWS && UI_ACTIVITY_DEPTH == 0 )); then
    hint=" ${INPUT_VIEW_TOP}-$(( INPUT_VIEW_TOP + INPUT_VISIBLE_ROWS - 1 ))/${total} · Alt+Enter newline "
  fi
  (( UI_SLASH_ROWS > 0 )) && hint=" Slash commands "
  _ui_frame input_win "$SCREEN_W" "$INPUT_H"
  zcoder_curses move input_win "$title_row" 2
  if [[ $UI_FOCUS == input ]]; then ui_attr input_win bold accent/surface
  else ui_attr input_win muted/surface; fi
  zcoder_clip "$title" "$((SCREEN_W-3))"
  zcoder_curses string input_win "$REPLY"
  local -i hint_x=$((SCREEN_W-${(m)#hint}-2))
  if (( hint_x > ${#title}+2 )); then
    zcoder_curses move input_win "$title_row" "$hint_x"
    ui_attr input_win -bold muted/surface
    zcoder_curses string input_win "$hint"
  fi
  for (( row=1; row<=INPUT_VISIBLE_ROWS; row++ )); do
    visual_row=$(( INPUT_VIEW_TOP + row - 1 ))
    visible="${INPUT_VISUAL_LINES[visual_row]}"
    marker="│"
    (( visual_row == 1 )) && marker="❯"
    (( row == 1 && INPUT_VIEW_TOP > 1 )) && marker="↑"
    (( row == INPUT_VISIBLE_ROWS && visual_row < total )) && marker="↓"
    zcoder_curses move input_win "$((row+title_row))" 2
    ui_attr input_win -dim bold accent/surface
    zcoder_curses string input_win "$marker "
    ui_attr input_win -bold text/surface
    zcoder_curses string input_win "$visible"
  done
  (( UI_SLASH_ROWS > 0 )) && ui_slash_draw
  cursor_y=$(( INPUT_CURSOR_ROW - INPUT_VIEW_TOP + 1 ))
  cursor_x=$(( 4 + INPUT_CURSOR_COL ))
  (( cursor_y < 1 )) && cursor_y=1
  (( cursor_y > INPUT_VISIBLE_ROWS )) && cursor_y=$INPUT_VISIBLE_ROWS
  (( cursor_x < 4 )) && cursor_x=4
  (( cursor_x > SCREEN_W - 2 )) && cursor_x=$(( SCREEN_W - 2 ))
  zcoder_curses move input_win "$((cursor_y+title_row))" $cursor_x
  (( defer_refresh )) || terminal_refresh input_win
}

# Rebuild only when the editor crosses a visual-row boundary. Keeping the
# footer anchored at the bottom makes each added prompt row grow upward.
ui_input_changed() {
  (( UI_ACTIVE )) || return 0
  local -i previous_height=$INPUT_H
  ui_calculate_input_height
  if (( INPUT_H != previous_height )); then
    ui_setup_windows
    ui_refresh_all
  else
    ui_draw_input
  fi
}

_ui_paint_footer() {
  (( UI_ACTIVE )) || return 0
  local -i defer_refresh="${1:-0}" remaining=$((SCREEN_W-6))
  local key label tasks='' hint=''
  local -a hints=() spans=()
  # Pack complete key/action pairs by priority. A task count must never push
  # Stop or the way out of the current mode off a short line.
  if (( ${zdraw_text_selection[selected]:-0} )); then
    hints=(Esc clear '^Y' copy '' 'Chat paused')
  elif (( UI_DOCUMENT_TAB > 3 )); then
    (( UI_ACTIVITY_DEPTH > 0 )) && hints+=(Esc stop)
    hints+=(x close Alt+3 coding ↑/↓ scroll r reload PgUp/PgDn page)
  elif (( UI_ACTIVITY_DEPTH > 0 )); then
    hints=(Esc stop)
    if (( SCREEN_W < 48 )) && [[ -n "${INPUT_QUEUE_TURN_ID:-}${REMOTE_INPUT_TURN_ID:-}" ]]; then
      hints+=('^G' follow-up)
    fi
    hints+=(Tab focus)
  elif [[ $UI_FOCUS == chat ]]; then
    hints=(↑/↓ select Enter fold Tab prompt '^R' reasoning)
  elif [[ $UI_FOCUS == sidebar ]]; then
    hints=(↑/↓ resume Enter prompt Tab transcript '^B' hide)
  elif (( UI_SLASH_ROWS )); then
    hints=(Esc close Tab complete ↑/↓ select)
  else
    hints=(Enter send Tab focus '^Q' quit)
  fi
  if (( $+functions[tasks_summary] )); then
    tasks_summary; tasks=$REPLY
    [[ -n $tasks ]] && hints+=(/tasks "$tasks")
  fi
  if [[ $UI_FOCUS == input ]] && (( ! UI_ACTIVITY_DEPTH && ! UI_SLASH_ROWS &&
      ! ${zdraw_text_selection[selected]:-0} && UI_DOCUMENT_TAB == 3 )); then
    (( SIDE_W )) && hints+=('^B' sidebar) || hints+=(Alt+1 sessions)
    hints+=('^P' commands)
  fi
  (( UI_SELECTION_ENABLED && ! ${zdraw_text_selection[selected]:-0} && UI_DOCUMENT_TAB == 3 )) && hints+=(Drag select)
  (( remaining >= 34 )) && { hint=' /help '; (( remaining-=9 )); }
  for key label in "${hints[@]}"; do
    (( ${(m)#key}+${(m)#label}+1 <= remaining )) || continue
    spans+=('bold accent/surface' " $key" 'text/surface' " $label  ")
    (( remaining-=${(m)#key}+${(m)#label}+4 ))
  done
  zcoder_curses clear foot_win
  (( ${#spans} )) && ui_draw_row foot_win 0 2 "$((SCREEN_W-4-${#hint}))" "${spans[@]}"
  [[ -n $hint ]] && ui_draw_row foot_win 0 "$((SCREEN_W-9))" 7 'bold accent/surface' "$hint"
  (( defer_refresh )) || terminal_refresh foot_win
}

ui_refresh_all() {
  (( UI_ACTIVE )) || return 0
  [[ $UI_FOCUS == document ]] || UI_DOCUMENT_TAB=3
  # Focus and activity transitions can open/close inline completion too.
  if (( ! ${UI_MODAL_ACTIVE:-0} && $+functions[ui_slash_update] )); then
    local -i previous_slash_rows=$UI_SLASH_ROWS
    ui_slash_update
    (( UI_SLASH_ROWS != previous_slash_rows )) && ui_setup_windows
  fi
  ui_draw_header 1
  (( SIDE_W > 0 )) && ui_draw_sidebar 1
  ui_draw_chat 1
  ui_draw_input 1
  ui_draw_footer 1
  ui_flush
}

# Editing is shared by the idle loop and activity polling. Sending a prompt,
# changing sessions/models, and running slash commands stay with the idle loop.
ui_editor_input() {
  local ch="$1" key="$2"
  if [[ "$key" == BACKSPACE || "$ch" == $'\x7f' || "$ch" == $'\b' ]]; then input_backspace
  elif [[ "$key" == DC || "$key" == DELETE ]]; then input_delete
  elif [[ "$key" == LEFT ]]; then input_left
  elif [[ "$key" == RIGHT ]]; then input_right
  elif [[ "$key" == WORD_LEFT ]]; then input_move_word -1
  elif [[ "$key" == WORD_RIGHT ]]; then input_move_word 1
  elif [[ "$key" == HOME || "$ch" == $'\x01' ]]; then input_home
  elif [[ "$key" == END || "$ch" == $'\x05' ]]; then input_end
  elif [[ "$ch" == $'\x15' || "$ch" == $'\x03' ]]; then input_clear
  elif [[ "$ch" == $'\x17' ]]; then input_kill_word
  elif [[ "$key" == UP ]]; then
    ui_input_width
    input_move_vertical -1 "$REPLY" "$INPUT_VISIBLE_ROWS" || input_history_previous
  elif [[ "$key" == DOWN ]]; then
    ui_input_width
    input_move_vertical 1 "$REPLY" "$INPUT_VISIBLE_ROWS" || input_history_next
  elif [[ -n "$ch" && "$ch" == [[:print:]] ]]; then input_insert "$ch"
  else return 1
  fi
  ui_input_changed
  return 0
}

ui_activity_begin() {
  (( UI_ACTIVITY_DEPTH++ ))
  if [[ "$UI_FOCUS" == sidebar ]] && (( ! ${UI_PRESERVE_SESSION_FOCUS:-0} )); then
    UI_FOCUS=input
  fi
  ui_refresh_all
}

ui_activity_end() {
  (( UI_ACTIVITY_DEPTH > 0 )) && (( UI_ACTIVITY_DEPTH-- ))
  ui_refresh_all
}

ui_activity_input() {
  local ch="$1" key="$2"
  if [[ "$key" == RESIZE ]]; then
    UI_RESIZE_PENDING=1; ui_poll_resize; return 0
  fi
  # Distinguish a bare Escape from bracketed paste and enhanced newline keys.
  if [[ -z "$ch" && -z "$key" ]]; then
    if [[ "$INPUT_TERM_STATE" == escape && "$INPUT_ESCAPE_BUF" == $'\e' ]] && (( EPOCHREALTIME - UI_ACTIVITY_ESCAPE_AT >= 0.05 )); then
      INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=""
      [[ -n "${INPUT_QUEUE_TURN_ID:-}" ]] && INPUT_QUEUE_INTERRUPT=1
      return 130
    fi
    return 0
  fi
  if [[ "$INPUT_TERM_STATE" == normal && "$ch" == $'\e' ]]; then UI_ACTIVITY_ESCAPE_AT=$EPOCHREALTIME; fi
  if input_decode_terminal_event "$ch" "$key"; then
    if [[ "$INPUT_EVENT_ACTION" == focus_sessions || "$INPUT_EVENT_ACTION" == focus_prompt ]]; then ui_focus_panel "${INPUT_EVENT_ACTION#focus_}"
    elif [[ "$INPUT_EVENT_ACTION" == focus_tab ]]; then ui_document_select "$INPUT_EVENT_TEXT"
    elif [[ "$INPUT_EVENT_ACTION" == newline && $UI_FOCUS != document ]]; then input_insert $'\n'; ui_input_changed
    elif [[ "$INPUT_EVENT_ACTION" == paste && -n "$INPUT_EVENT_TEXT" && $UI_FOCUS != document ]]; then input_insert "$INPUT_EVENT_TEXT"; ui_input_changed
    elif [[ "$INPUT_EVENT_ACTION" == paste_rejected ]]; then ui_status_notice warning "$INPUT_EVENT_TEXT"
    fi
  elif [[ $UI_FOCUS != input && -z $key && $ch == (1|2) ]]; then ui_focus_panel "$ch"
  elif ui_document_input "$ch" "$key"; then :
  elif [[ "$ch" == $'\x02' ]]; then ui_toggle_sidebar
  elif [[ $UI_FOCUS == input && $INPUT_BUF == (/open|/open\ *) &&
          ( $ch == $'\r' || $ch == $'\n' || $key == ENTER || $key == PADENTER ) ]]; then
    input_submit; ui_input_changed
    handle_slash_command "$INPUT_SUBMITTED"
  elif [[ "$UI_FOCUS" == input && -n "${INPUT_QUEUE_TURN_ID:-}${REMOTE_INPUT_TURN_ID:-}" &&
          ( "$ch" == $'\r' || "$ch" == $'\n' || "$key" == ENTER || "$key" == PADENTER || "$ch" == $'\x07' ) ]] && (( $+functions[input_queue_ui_submit] )); then
    if [[ "$ch" == $'\x07' ]]; then input_queue_ui_submit follow_up || return $?
    else input_queue_ui_submit steer || return $?
    fi
  elif [[ "$ch" == $'\t' || "$key" == TAB ]]; then
    [[ "$UI_FOCUS" == input ]] && UI_FOCUS=chat || UI_FOCUS=input
    [[ "$UI_FOCUS" == chat ]] && { UI_AUTO_SCROLL=0; UI_REVEAL_SELECTED=1; }
    ui_refresh_all
  elif [[ "$ch" == $'\x12' ]]; then ui_toggle_reasoning
  elif [[ "$key" == PPAGE ]]; then
    UI_AUTO_SCROLL=0; (( UI_SCROLL-=6 )); (( UI_SCROLL < 0 )) && UI_SCROLL=0
    ui_draw_chat
  elif [[ "$key" == NPAGE ]]; then
    (( UI_SCROLL+=6 )); ui_draw_chat
  elif [[ "$UI_FOCUS" == chat ]]; then ui_chat_input "$ch" "$key" || true
  elif [[ $UI_FOCUS == input ]]; then ui_editor_input "$ch" "$key" || true
  fi
  return 0
}

ui_poll_activity() {
  local ch="" key="" mouse=""
  (( $+functions[tasks_poll] )) && tasks_poll
  ui_poll_resize
  if (( TERMINAL_EVENT_POLL )); then
    local -i count result
    for (( count=0; count<32; count++ )); do
      terminal_read_event input_win ch key mouse poll
      ui_activity_input "$ch" "$key"
      result=$?
      (( result == 0 )) || return "$result"
      [[ -n $ch$key$mouse ]] || break
      (( TERMINAL_EVENT_POLL )) || break
    done
    (( count == 0 && TERMINAL_EVENT_POLL )) && terminal_wait_input "${1:-50}"
    return 0
  fi
  zcoder_curses timeout input_win "${1:-50}"
  terminal_read_event input_win ch key mouse
  ui_activity_input "$ch" "$key"
}

_ui_wait_for_activity() {
  local ready="$1" expired="${2:-}" poll_interval="${3:-50}"
  local -i poll_status=0
  ui_activity_begin
  {
    while ! "$ready"; do
      if [[ -n "$expired" ]] && "$expired"; then return 124; fi
      ui_poll_activity "$poll_interval"
      poll_status=$?
      (( poll_status == 0 )) || return "$poll_status"
    done
  } always {
    ui_activity_end
  }
  return 0
}

ui_wait_for_generation() {
  if [[ -n "${HTTP_ASYNC_STREAM_FD:-}" ]] && (( $+functions[agent_stream_ready] )); then
    _ui_wait_for_activity agent_stream_ready
  else _ui_wait_for_activity http_async_ready
  fi
}
ui_wait_for_delegate() { _ui_wait_for_activity delegate_async_ready delegate_async_timed_out; }
ui_wait_for_models() { _ui_wait_for_activity http_async_ready ollama_model_discovery_expired; }
ui_wait_for_context() { _ui_wait_for_activity agent_context_discovery_ready; }
ui_wait_for_tool_process() { _ui_wait_for_activity tool_process_ready tool_process_expired; }
ui_wait_for_mcp_request() { _ui_wait_for_activity _mcp_request_ready _mcp_request_expired; }
ui_wait_for_mcp_start() { _ui_wait_for_activity _mcp_start_ready _mcp_request_expired; }
# Remote events require one HTTP exchange apiece; avoid adding the generation
# wait's 50 ms input timeout to each event in a burst.
ui_wait_for_remote_request() { _ui_wait_for_activity http_async_ready remote_client_request_expired 10; }
ui_poll_remote_turn() { ui_poll_activity "${1:-50}"; }

ui_chat_select() {
  ui_selection_cancel
  emulate -L zsh
  setopt extendedglob
  local -i delta=$1 count=${#UI_ROLES} group
  (( count > 0 )) || return 0
  (( UI_SELECTED_EVENT > 0 && UI_SELECTED_EVENT <= count )) || UI_SELECTED_EVENT=$count
  (( UI_SELECTED_EVENT += delta ))
  (( UI_SELECTED_EVENT < 1 )) && UI_SELECTED_EVENT=1
  (( UI_SELECTED_EVENT > count )) && UI_SELECTED_EVENT=$count
  group=${UI_ASSISTANT_GROUPS[UI_SELECTED_EVENT]:-0}
  if (( group > 0 && group != UI_SELECTED_EVENT && ! ${UI_BLOCK_OPEN[group]:-1} )); then
    if (( delta > 0 )); then
      while (( UI_SELECTED_EVENT < count && ${UI_ASSISTANT_GROUPS[UI_SELECTED_EVENT+1]:-0} == group )); do
        (( UI_SELECTED_EVENT++ ))
      done
      (( UI_SELECTED_EVENT < count )) && (( UI_SELECTED_EVENT++ )) || UI_SELECTED_EVENT=$group
    else
      UI_SELECTED_EVENT=$group
    fi
  fi
  UI_AUTO_SCROLL=0
  UI_REVEAL_SELECTED=1
  ui_draw_chat
}

ui_toggle_block() {
  ui_selection_cancel
  emulate -L zsh
  setopt extendedglob
  local -i i=$UI_SELECTED_EVENT
  (( i > 0 && i <= ${#UI_ROLES} )) || return 0
  if [[ "${UI_ROLES[i]}" == assistant ]]; then
    i=${UI_ASSISTANT_GROUPS[i]:-$i}
    UI_SELECTED_EVENT=$i
  elif [[ -z "${UI_CONTENTS[i]}" && -n "${UI_THINKINGS[i]}" ]]; then
    ui_toggle_reasoning
    return 0
  fi
  UI_BLOCK_OPEN[i]=$(( ! ${UI_BLOCK_OPEN[i]:-1} ))
  transcript_changed "$i"
  UI_AUTO_SCROLL=0; UI_REVEAL_SELECTED=1
  [[ "${UI_BLOCK_OPEN[i]}" == 1 ]] && UI_SCROLL=$(( ${UI_MESSAGE_STARTS[i]:-1} - 1 ))
  (( $+functions[state_save_session] )) && state_save_session
  ui_draw_chat
}

ui_chat_input() {
  emulate -L zsh
  setopt extendedglob
  local ch="$1" key="$2"
  if [[ "$key" == UP || "$ch" == k ]]; then ui_chat_select -1
  elif [[ "$key" == DOWN || "$ch" == j ]]; then ui_chat_select 1
  elif [[ "$key" == HOME ]]; then ui_chat_select -${#UI_ROLES}
  elif [[ "$key" == END ]]; then ui_chat_select ${#UI_ROLES}
  elif [[ "$key" == ENTER || "$key" == PADENTER || "$ch" == $'\n' || "$ch" == $'\r' || "$ch" == ' ' ]]; then ui_toggle_block
  else return 1
  fi
  return 0
}

ui_toggle_reasoning() {
  ui_selection_cancel
  local -i i first=${#UI_ROLES} last=1
  if [[ "$UI_FOCUS" == chat ]]; then
    first=$UI_SELECTED_EVENT; last=$UI_SELECTED_EVENT
    (( first > 0 && first <= ${#UI_ROLES} )) || return 0
  fi
  for (( i=first; i>=last; i-- )); do
    if [[ "${UI_ROLES[i]}" == assistant && -n "${UI_THINKINGS[i]}" ]]; then
      UI_REASONING_OPEN[i]=$(( ! ${UI_REASONING_OPEN[i]:-0} ))
      transcript_changed "$i"
      [[ "$UI_FOCUS" == chat ]] && { UI_AUTO_SCROLL=0; UI_REVEAL_SELECTED=1; }
      break
    fi
  done
  (( $+functions[state_save_and_refresh] )) && state_save_and_refresh
  ui_draw_chat
}
