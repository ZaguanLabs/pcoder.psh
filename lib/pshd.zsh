# One native process runtime per invocation. Forked workers use scoped clients.
typeset -g TOOL_PROCESS_OUTPUT='' TOOL_PROCESS_ERROR=''
typeset -gi TOOL_PROCESS_CANCELLED=0 TOOL_PROCESS_TIMED_OUT=0 TOOL_PROCESS_OUTPUT_TRUNCATED=0
typeset -gi TOOL_PSHD_OPEN=0 TOOL_PSHD_OWNER=0 TOOL_PSHD_BUSY=0

# One FIFO per resource. Keep binary payloads separate from metadata, and
# return byte credit only when the owning consumer takes the data. A slow
# stream is therefore bounded by its own credit window, even during a UI wait.
typeset -gA PSHD_FIRST=() PSHD_LAST=() PSHD_PENDING=() PSHD_DISCARD=()

_tool_pshd_reset() {
  PSHD_FIRST=() PSHD_LAST=() PSHD_PENDING=() PSHD_DISCARD=()
  (( $+functions[_mcp_pshd_reset] )) && _mcp_pshd_reset
  return 0
}

# These are the fields written by the module for pcoder's supported events.
# The list is local code. Neither field names nor shell code come from peers.
typeset -gA PSHD_FIELDS=(
  done 'JOB_ID EXIT BYTES TIMED_OUT TRUNCATED CANCELLED SPAWN_ERR OUTPUT STDERR'
  progress 'JOB_ID TRUNCATED TOTAL_BYTES BYTES OUTPUT'
  stream_data 'JOB_ID STREAM OUTPUT'
  http_head 'HTTP_ID HTTP_STATUS HTTP_HEADERS'
  http_data 'HTTP_ID OUTPUT'
  http_done 'HTTP_ID HTTP_STATUS BYTES TIMED_OUT TRUNCATED CANCELLED OUTPUT HTTP_HEADERS ERROR'
  timer 'TIMER_ID TIMER_FIRES TAG'
  watch 'WATCH_ID WATCH_PATH WATCH_NAME WATCH_MASK'
)

_tool_pshd_save() {
  local key field
  [[ -n "${PSHD_FIELDS[$PSHD_EVENT]:-}" ]] || return 1
  (( ++PSHD_LAST[$PSHD_ID] ))
  key="$PSHD_ID,$PSHD_LAST[$PSHD_ID]"
  PSHD_PENDING[$key]=$PSHD_EVENT
  for field in ${=PSHD_FIELDS[$PSHD_EVENT]}; do
    field=PSHD_$field
    PSHD_PENDING[$key,$field]=${(P)field}
  done
}

_tool_pshd_take() {
  local key field
  (( ++PSHD_FIRST[$1] ))
  key="$1,$PSHD_FIRST[$1]"
  PSHD_ID=$1 PSHD_EVENT=$PSHD_PENDING[$key]
  unset "PSHD_PENDING[$key]"
  for field in ${=PSHD_FIELDS[$PSHD_EVENT]}; do
    field=PSHD_$field
    printf -v "$field" '%s' "$PSHD_PENDING[$key,$field]"
    unset "PSHD_PENDING[$key,$field]"
  done
  if (( PSHD_FIRST[$1] == PSHD_LAST[$1] )); then
    unset "PSHD_FIRST[$1]" "PSHD_LAST[$1]"
  fi
}

# An abandoned stream may still have data in flight. Drop only its events,
# through its terminal event. Never auto-bootstrap a new daemon for cleanup.
tool_pshd_cancel() {
  local PSHD_EVENT PSHD_ID PSHD_OUTPUT
  setopt localoptions nomultibyte
  (( TOOL_PSHD_OPEN && TOOL_PSHD_OWNER == sysparams[pid] )) || return 0
  while [[ -n ${PSHD_LAST[$1]:-} ]]; do
    _tool_pshd_take "$1"
    [[ $PSHD_EVENT == (done|http_done) ]] && return 0
    if [[ $PSHD_EVENT == stream_data ]]; then
      pshd_credit "$1" "${#PSHD_OUTPUT}" || { tool_pshd_close; return 1; }
    fi
  done
  PSHD_DISCARD[$1]=1
  pshd_cancel "$1" || tool_pshd_close
}

_tool_pshd_open() {
  zmodload psh/pshd 2>/dev/null && (( ${+builtins[pshd_stream]} )) || return 1
  pshd_open 2>/dev/null || return 1
  TOOL_PSHD_OPEN=1 TOOL_PSHD_OWNER=$sysparams[pid]
}

tool_pshd_available() {
  [[ ${ZCODER_PROCESS_BACKEND:-auto} != legacy ]] || return 1
  (( ! TOOL_PSHD_BUSY )) || return 1
  if (( TOOL_PSHD_OPEN )); then
    (( TOOL_PSHD_OWNER == sysparams[pid] ))
  else
    # A fork must attach a scoped lease before using the parent's runtime.
    (( ! ZSH_SUBSHELL )) && _tool_pshd_open
  fi
}

tool_pshd_close() {
  (( TOOL_PSHD_OPEN && TOOL_PSHD_OWNER == sysparams[pid] )) || return 0
  TOOL_PSHD_OPEN=0 TOOL_PSHD_OWNER=0
  _tool_pshd_reset
  pshd_close
}

tool_pshd_lease() {
  local PSHD_LEASE_FD=''
  local -i lease_status=0
  REPLY=''
  tool_pshd_available || return 1
  pshd_lease || lease_status=$?
  (( lease_status == 2 )) && tool_pshd_close
  (( lease_status == 0 )) || return 1
  REPLY=$PSHD_LEASE_FD
}

tool_pshd_attach() {
  local lease_fd="$1"
  _tool_pshd_reset
  if ! pshd_attach "$lease_fd"; then
    exec {lease_fd}<&-
    return 1
  fi
  TOOL_PSHD_OPEN=1 TOOL_PSHD_OWNER=$sysparams[pid]
}

# Poll once for the requested ID. A deferred event returns 4 so the caller
# can service cancellation, resize and deadlines before reading another.
_tool_pshd_poll() {
  local wanted=$1
  local -i wait_ms=${2:-100} input_status=0 poll_status=0
  (( TOOL_PSHD_OPEN && TOOL_PSHD_OWNER == sysparams[pid] )) || return 2
  local -a input_poll=()
  if (( ${UI_ACTIVE:-0} )); then
    if (( ${TERMINAL_EVENT_POLL:-0} && ${TERMINAL_INPUT_FD:--1} >= 0 )); then
      input_poll=(-i "$TERMINAL_INPUT_FD")
      wait_ms=${TERMINAL_WAIT_MS:-20}
      ui_poll_activity 0
    else
      wait_ms=20
      ui_poll_activity 0
    fi
    input_status=$?
    (( input_status == 0 )) || return "$input_status"
  fi
  if [[ -n ${PSHD_LAST[$wanted]:-} ]]; then
    _tool_pshd_take "$wanted"
    return 0
  fi
  pshd_poll "${input_poll[@]}" -t "$wait_ms" || poll_status=$?
  (( poll_status == 0 )) || return "$poll_status"
  if [[ -n ${PSHD_DISCARD[$PSHD_ID]:-} ]]; then
    case $PSHD_EVENT in
      done|http_done) unset "PSHD_DISCARD[$PSHD_ID]" ;;
      stream_data)
        # A cancelled child may still have a full pipe to drain before EOF.
        setopt localoptions nomultibyte
        pshd_credit "$PSHD_ID" "${#PSHD_OUTPUT}" || return 2 ;;
    esac
  elif [[ $PSHD_ID == "$wanted" ]]; then
    return 0
  else
    _tool_pshd_save || return 1
  fi
  return 4
}

# Trusted executable argv. Approved shell source uses its existing runner,
# whose child inherits the caller's environment.
tool_pshd_run() {
  emulate -L zsh
  local -i TOOL_PSHD_BUSY=1
  local cwd="$1" job_id='' REPLY='' PSHD_EVENT='' PSHD_OUTPUT=''
  local -i timeout_ms=$(( $2 * 1000 )) poll_status=0
  local -i PSHD_JOB_ID=0 PSHD_EXIT=0 PSHD_CANCELLED=0 PSHD_TIMED_OUT=0
  local -i PSHD_SPAWN_ERR=0 PSHD_TRUNCATED=0
  local -F deadline=0
  shift 2
  TOOL_PROCESS_OUTPUT=''; TOOL_PROCESS_ERROR=''; TOOL_PROCESS_CANCELLED=0
  TOOL_PROCESS_TIMED_OUT=0; TOOL_PROCESS_OUTPUT_TRUNCATED=0
  pshd_submit -c "$cwd" -t "$timeout_ms" -m 131072 -- "$@"
  poll_status=$?
  if (( poll_status != 0 )); then
    (( poll_status == 2 )) && tool_pshd_close
    TOOL_PROCESS_ERROR='Could not submit the job to pshd.'
    return 1
  fi
  job_id=$REPLY
  deadline=$(( EPOCHREALTIME + timeout_ms / 1000.0 + 1.0 ))
  (( ${UI_ACTIVE:-0} )) && ui_activity_begin
  {
    while true; do
      if (( ! ${UI_ACTIVE:-0} && $+builtins[pshd_wait] )); then
        # A non-streaming headless job needs only its terminal event.
        pshd_wait "$job_id" -t 100
      else
        _tool_pshd_poll "$job_id"
      fi
      poll_status=$?
      case $poll_status in
        0) [[ "$PSHD_EVENT" == done && "$PSHD_JOB_ID" == "$job_id" ]] && break ;;
        3|4) ;;
        130) TOOL_PROCESS_CANCELLED=1; return 130 ;;
        2)
          tool_pshd_close
          job_id=''
          TOOL_PROCESS_ERROR='Lost the pshd job connection.'
          return 1 ;;
        *) TOOL_PROCESS_ERROR='Could not wait for the pshd job.'; return 1 ;;
      esac
      if (( EPOCHREALTIME >= deadline )); then
        TOOL_PROCESS_TIMED_OUT=1
        return 124
      fi
    done
    job_id=''
    TOOL_PROCESS_CANCELLED=$PSHD_CANCELLED
    TOOL_PROCESS_TIMED_OUT=$PSHD_TIMED_OUT
    zcoder_truncate_head_tail "$PSHD_OUTPUT" "$ZCODER_MAX_TOOL_OUTPUT"
    TOOL_PROCESS_OUTPUT=$REPLY
    (( PSHD_TRUNCATED || ${#PSHD_OUTPUT} > ZCODER_MAX_TOOL_OUTPUT )) && TOOL_PROCESS_OUTPUT_TRUNCATED=1
    (( PSHD_TIMED_OUT )) && return 124
    if (( PSHD_SPAWN_ERR )); then
      TOOL_PROCESS_ERROR='pshd could not start the job.'
      return 1
    fi
    return "$PSHD_EXIT"
  } always {
    if [[ -n "$job_id" ]]; then
      tool_pshd_cancel "$job_id"
    fi
    (( ${UI_ACTIVE:-0} )) && ui_activity_end
  }
}
