# Native multiline editor with prompt history and terminal event decoding.

typeset -g INPUT_BUF=""
typeset -gi INPUT_POS=0
typeset -ga INPUT_HISTORY=()
typeset -gi INPUT_HISTORY_POS=0
typeset -g INPUT_DRAFT=""
typeset -g INPUT_SUBMITTED=""
typeset -ga INPUT_VISUAL_LINES=() INPUT_VISUAL_STARTS=() INPUT_VISUAL_LENGTHS=()
typeset -gi INPUT_CURSOR_ROW=1 INPUT_CURSOR_COL=0 INPUT_VIEW_TOP=1 INPUT_VISIBLE_ROWS=1
typeset -gi INPUT_GOAL_COL=-1
typeset -g INPUT_TERM_STATE="normal" INPUT_ESCAPE_BUF="" INPUT_PASTE_BUF=""
typeset -gF INPUT_ESCAPE_AT=0.0
typeset -ga INPUT_PASTE_CHUNKS=()
typeset -g INPUT_LAYOUT_BUFFER=""
typeset -gi INPUT_LAYOUT_WIDTH=-1 INPUT_LAYOUT_POS=-1 INPUT_LAYOUT_ROWS=0
typeset -g INPUT_EVENT_ACTION="" INPUT_EVENT_TEXT=""
typeset -gi INPUT_GRAPHEME=0 INPUT_WORD_BOUNDARIES=0

# Headless-safe discovery: only an already selected drawing backend can opt in.
input_detect_boundaries() {
  INPUT_GRAPHEME=0 INPUT_WORD_BOUNDARIES=0
  [[ -o multibyte ]] || return 0
  local -a reply=()
  local -A input_probe=()
  (( $+functions[zcoder_curses_features] )) && zcoder_curses_features || return 0
  if (( ${reply[(Ie)grapheme_boundaries]} )) &&
      zcoder_curses textpos input_probe x byte 0 grapheme 2>/dev/null; then
    INPUT_GRAPHEME=1
  fi
  if (( ${reply[(Ie)word_boundaries]} )) &&
      zcoder_curses textword input_probe x 0 2>/dev/null; then
    INPUT_WORD_BOUNDARIES=1
  fi
  return 0
}

# Return the containing unit as character offsets, even though the native API
# uses bytes. Query only the logical line: newlines remain individual units.
_input_grapheme_bounds() {
  (( INPUT_GRAPHEME )) && [[ -o multibyte ]] || return 1
  emulate -L zsh
  local -i at=$1 line_start=0 byte_offset unit_start unit_end
  (( at >= 0 && at < ${#INPUT_BUF} )) || return 1
  [[ ${INPUT_BUF[at+1]} != $'\n' ]] || return 1
  if [[ ${INPUT_BUF[at+1]} == [\ -~] ]] &&
     { (( at == 0 )) || [[ ${INPUT_BUF[at]} == [\ -~] ]]; } &&
     { (( at+1 == ${#INPUT_BUF} )) || [[ ${INPUT_BUF[at+2]} == [\ -~] ]]; }; then
    return 1
  fi
  local prefix="${INPUT_BUF[1,at]}" line="$INPUT_BUF"
  if [[ $line == *$'\n'* ]]; then
    local suffix="${INPUT_BUF[at+1,-1]}"
    prefix=${prefix##*$'\n'}
    line_start=$(( at - ${#prefix} ))
    line="$prefix${suffix%%$'\n'*}"
  fi
  # ASCII keystrokes need no native query. A space sentinel gives leading
  # combining marks a printable base without changing the original buffer.
  [[ $line == *[^\ -~]* ]] || return 1
  prefix=" $prefix"; line=" $line"
  setopt nomultibyte
  byte_offset=${#prefix}
  setopt multibyte
  local -A input_hit=()
  zcoder_curses textpos input_hit "$line" byte "$byte_offset" grapheme 2>/dev/null || return 1
  unit_start=$(( line_start + ${#input_hit[prefix]} - 1 ))
  unit_end=$(( unit_start + ${#input_hit[text]} ))
  (( unit_start < line_start )) && unit_start=$line_start
  reply=("$unit_start" "$unit_end")
  return 0
}

# A splice can join units across the caret (for example, removing a newline
# between a letter and a combining mark). Keep the caret after the joined unit.
_input_snap_forward() {
  local -a reply=()
  if _input_grapheme_bounds "$INPUT_POS" && (( reply[1] < INPUT_POS )); then
    INPUT_POS=$reply[2]
  fi
  return 0
}

_input_remove_range() {
  local -i first=$1 last=$2
  INPUT_BUF[first+1,last]=""
  INPUT_POS=$first
  _input_snap_forward
  INPUT_GOAL_COL=-1
}

input_reset() {
  INPUT_BUF=""
  INPUT_POS=0
  INPUT_HISTORY_POS=0
  INPUT_DRAFT=""
  INPUT_SUBMITTED=""
  INPUT_GOAL_COL=-1
  INPUT_TERM_STATE="normal"
  INPUT_ESCAPE_BUF=""
  INPUT_PASTE_BUF=""
  INPUT_PASTE_CHUNKS=()
  INPUT_LAYOUT_WIDTH=-1
  INPUT_LAYOUT_BUFFER=""
  INPUT_EVENT_ACTION=""
  INPUT_EVENT_TEXT=""
}

input_insert() {
  local ch="$1"
  [[ -n "$ch" ]] || return 0
  if (( INPUT_POS == 0 )); then
    INPUT_BUF="${ch}${INPUT_BUF}"
  elif (( INPUT_POS >= ${#INPUT_BUF} )); then
    INPUT_BUF+="$ch"
  else
    # Assign to the empty character range at the caret.
    INPUT_BUF[INPUT_POS+1,INPUT_POS]=$ch
  fi
  (( INPUT_POS += ${#ch} ))
  _input_snap_forward
  INPUT_GOAL_COL=-1
}

input_backspace() {
  (( INPUT_POS > 0 )) || return 0
  local -a reply=()
  if _input_grapheme_bounds "$(( INPUT_POS-1 ))"; then
    _input_remove_range "$reply[1]" "$reply[2]"
  else
    _input_remove_range "$(( INPUT_POS-1 ))" "$INPUT_POS"
  fi
}

input_delete() {
  (( INPUT_POS < ${#INPUT_BUF} )) || return 0
  local -a reply=()
  if _input_grapheme_bounds "$INPUT_POS"; then
    _input_remove_range "$reply[1]" "$reply[2]"
  else
    _input_remove_range "$INPUT_POS" "$(( INPUT_POS+1 ))"
  fi
}

input_left() {
  local -a reply=()
  if (( INPUT_POS > 0 )); then
    if _input_grapheme_bounds "$(( INPUT_POS-1 ))"; then INPUT_POS=$reply[1]
    else (( INPUT_POS-- )); fi
  fi
  INPUT_GOAL_COL=-1
  return 0
}
input_right() {
  local -a reply=()
  if (( INPUT_POS < ${#INPUT_BUF} )); then
    if _input_grapheme_bounds "$INPUT_POS"; then INPUT_POS=$reply[2]
    else (( INPUT_POS++ )); fi
  fi
  INPUT_GOAL_COL=-1
  return 0
}
input_home() { INPUT_POS=0; INPUT_GOAL_COL=-1; }
input_end() { INPUT_POS=${#INPUT_BUF}; INPUT_GOAL_COL=-1; }
input_clear() { INPUT_BUF=""; INPUT_POS=0; INPUT_GOAL_COL=-1; }

# zdraw reports UTF-8 bytes. Keep the query on the logical line, and return
# the resulting character offset relative to the entire prompt.
_input_word_boundary() {
  emulate -L zsh
  local -i at=$1 direction=$2
  local prefix="${INPUT_BUF[1,at]}" suffix="${INPUT_BUF[at+1,-1]}"
  prefix=${prefix##*$'\n'}
  suffix=${suffix%%$'\n'*}
  local line="$prefix$suffix"
  local -i line_start=$(( at - ${#prefix} )) byte_offset edge
  local -A boundaries=()
  setopt nomultibyte
  byte_offset=${#prefix}
  setopt multibyte
  zcoder_curses textword boundaries "$line" "$byte_offset" 2>/dev/null || return 1
  if (( direction < 0 )); then edge=$boundaries[previous_byte]
  else edge=$boundaries[next_byte]
  fi
  setopt nomultibyte
  prefix=${line[1,edge]}
  setopt multibyte
  REPLY=$(( line_start + ${#prefix} ))
}

input_move_word() {
  emulate -L zsh
  setopt extendedglob
  local -i direction=$1 at target total=${#INPUT_BUF}
  local side REPLY
  local -a match mbegin mend reply=()
  # Capture the text past adjacent whitespace in one match, even for large
  # pastes. Greedy substring removal can retry at every character offset.
  if (( direction < 0 )); then
    side=${INPUT_BUF[1,INPUT_POS]}
    if [[ $side == (#b)(*[^[:space:]])[[:space:]]# ]]; then side=$match[1]
    else side=''
    fi
    at=${#side}
  else
    side=${INPUT_BUF[INPUT_POS+1,-1]}
    [[ $side == (#b)[[:space:]]#(*) ]]
    side=$match[1]
    at=$(( total - ${#side} ))
  fi
  if (( INPUT_WORD_BOUNDARIES )) && [[ -n "$side" ]] && _input_word_boundary "$at" "$direction"; then
    target=$REPLY
  elif (( direction < 0 )); then
    target=0
    [[ $side == (#b)(*[[:space:]])[^[:space:]]# ]] && target=${#match[1]}
  else
    [[ $side == (#b)[^[:space:]]#(*) ]]
    target=$(( total - ${#match[1]} ))
  fi
  if _input_grapheme_bounds "$target" && (( reply[1] < target )); then
    if (( direction < 0 )); then target=$reply[1]
    else target=$reply[2]
    fi
  fi
  INPUT_POS=$target
  INPUT_GOAL_COL=-1
  return 0
}

input_kill_word() {
  emulate -L zsh
  setopt extendedglob
  local left
  local -a reply=()
  local -i first last=$INPUT_POS
  (( INPUT_POS > 0 )) || return 0
  left="${INPUT_BUF[1,INPUT_POS]}"
  left="${left%%[[:space:]]#}"
  left="${left%%[^[:space:]]#}"
  first=${#left}
  if _input_grapheme_bounds "$first"; then first=$reply[1]; fi
  if _input_grapheme_bounds "$(( last-1 ))"; then last=$reply[2]; fi
  _input_remove_range "$first" "$last"
}

# Split the buffer into terminal-width visual rows. Starts are zero-based
# character offsets, matching INPUT_POS, so cursor movement stays independent
# of curses and can be tested without a terminal.
input_layout() {
  local -i width=${1:-1} max_rows=${2:-4}
  (( width < 1 )) && width=1
  (( max_rows < 1 )) && max_rows=1

  if (( width != INPUT_LAYOUT_WIDTH )) || [[ "$INPUT_BUF" != "$INPUT_LAYOUT_BUFFER" ]]; then
    _input_wrap_buffer "$width"
  fi
  if (( INPUT_POS != INPUT_LAYOUT_POS )); then
    _input_place_cursor
  fi
  _input_layout_viewport "$max_rows"
  return 0
}

_input_wrap_buffer() {
  local -i width=$1 offset=0 segment_length first_row=$(( INPUT_CURSOR_ROW - 1 ))
  local line text
  if (( width == INPUT_LAYOUT_WIDTH && first_row > 1 )); then
    # Start one row before the previous caret. A deletion or narrower glyph
    # at a soft wrap can move text onto the preceding row.
    offset=$(( INPUT_VISUAL_STARTS[first_row] ))
    # Drafts can also be replaced directly. Check through the first character
    # of the proposed row so the wrap *into* that row is still valid.
    [[ "${INPUT_BUF[1,offset+1]}" == "${INPUT_LAYOUT_BUFFER[1,offset+1]}" ]] || offset=0
  fi
  if (( offset > 0 )); then
    INPUT_VISUAL_LINES[first_row,-1]=()
    INPUT_VISUAL_STARTS[first_row,-1]=()
    INPUT_VISUAL_LENGTHS[first_row,-1]=()
    text=${INPUT_BUF[offset+1,-1]}
  else
    INPUT_VISUAL_LINES=(); INPUT_VISUAL_STARTS=(); INPUT_VISUAL_LENGTHS=()
    text=$INPUT_BUF
  fi
  for line in "${(@ps:\n:)text}"; do
    # Most source lines already fit. Record their geometry directly.
    if (( ${(m)#line} <= width )); then
      segment_length=${#line}
      INPUT_VISUAL_LINES+=("$line"); INPUT_VISUAL_STARTS+=("$offset")
      INPUT_VISUAL_LENGTHS+=("$segment_length")
      (( offset += segment_length + 1 ))
      continue
    fi
    zcoder_hard_wrap "$line" "$width"
    INPUT_VISUAL_LINES+=("${ZCODER_WRAPPED[@]}")
    INPUT_VISUAL_LENGTHS+=("${ZCODER_WRAPPED_LENGTHS[@]}")
    for segment_length in "${ZCODER_WRAPPED_LENGTHS[@]}"; do
      INPUT_VISUAL_STARTS+=("$offset")
      (( offset += segment_length ))
    done
    (( offset++ )) # A logical newline occupies one original character.
  done
  INPUT_LAYOUT_BUFFER=$INPUT_BUF; INPUT_LAYOUT_WIDTH=$width
  INPUT_LAYOUT_ROWS=${#INPUT_VISUAL_LINES}; INPUT_LAYOUT_POS=-1
}

_input_place_cursor() {
  local -i first=1 last=$INPUT_LAYOUT_ROWS mid chars
  local segment prefix
  # At a soft-wrap boundary the next row owns the caret. A hard newline
  # leaves one character between successive starts, so it stays on its row.
  while (( first < last )); do
    mid=$(( (first + last + 1) / 2 ))
    if (( INPUT_VISUAL_STARTS[mid] <= INPUT_POS )); then first=$mid
    else last=$(( mid - 1 )); fi
  done
  chars=$(( INPUT_POS - INPUT_VISUAL_STARTS[first] ))
  segment=${INPUT_VISUAL_LINES[first]}
  prefix=${segment[1,chars]}
  INPUT_CURSOR_ROW=$first; INPUT_CURSOR_COL=${(m)#prefix}
  # Only an end caret on a full final row needs a temporary blank row.
  if (( first == INPUT_LAYOUT_ROWS && chars == INPUT_VISUAL_LENGTHS[first] &&
        INPUT_CURSOR_COL == INPUT_LAYOUT_WIDTH )); then
    INPUT_VISUAL_LINES+=(""); INPUT_VISUAL_STARTS+=("$INPUT_POS"); INPUT_VISUAL_LENGTHS+=(0)
    (( INPUT_CURSOR_ROW++ )); INPUT_CURSOR_COL=0
  elif (( ${#INPUT_VISUAL_LINES} > INPUT_LAYOUT_ROWS )); then
    INPUT_VISUAL_LINES[-1]=(); INPUT_VISUAL_STARTS[-1]=(); INPUT_VISUAL_LENGTHS[-1]=()
  fi
  INPUT_LAYOUT_POS=$INPUT_POS
}

# A height-only change reuses wrapping and cursor geometry.
_input_layout_viewport() {
  local -i max_rows=$1 total=${#INPUT_VISUAL_LINES}
  INPUT_VISIBLE_ROWS=$total
  (( INPUT_VISIBLE_ROWS > max_rows )) && INPUT_VISIBLE_ROWS=$max_rows
  INPUT_VIEW_TOP=1
  if (( INPUT_CURSOR_ROW > max_rows )); then
    INPUT_VIEW_TOP=$(( INPUT_CURSOR_ROW - max_rows + 1 ))
  fi
  if (( INPUT_VIEW_TOP + INPUT_VISIBLE_ROWS - 1 > total )); then
    INPUT_VIEW_TOP=$(( total - INPUT_VISIBLE_ROWS + 1 ))
  fi
  (( INPUT_VIEW_TOP < 1 )) && INPUT_VIEW_TOP=1
}

input_move_vertical() {
  local -i direction=$1 width=${2:-1} max_rows=${3:-4}
  input_layout "$width" "$max_rows"
  local -i target=$(( INPUT_CURSOR_ROW + direction ))
  (( target >= 1 && target <= ${#INPUT_VISUAL_LINES} )) || return 1
  (( INPUT_GOAL_COL < 0 )) && INPUT_GOAL_COL=$INPUT_CURSOR_COL
  local -i target_col=$INPUT_GOAL_COL
  zcoder_clip "${INPUT_VISUAL_LINES[target]}" "$target_col"
  INPUT_POS=$(( INPUT_VISUAL_STARTS[target] + ${#REPLY} ))
  # Cell-based layout may hit the middle of a joined emoji. Choose its start
  # while retaining the requested column for the next vertical move.
  local -a reply=()
  if _input_grapheme_bounds "$INPUT_POS"; then INPUT_POS=$reply[1]; fi
  return 0
}

# Consume terminal sequences which curses does not identify as named keys.
# Shift-Return has no distinct encoding in traditional terminal mode, but the
# two common extended-key protocols are recognized. Alt-Return is a portable
# fallback. Bracketed paste keeps embedded newlines in the prompt.
input_decode_terminal_event() {
  local ch="${1:-}" key="${2:-}"
  INPUT_EVENT_ACTION=""
  INPUT_EVENT_TEXT=""

  case "$key" in
    PASTE_BEGIN|PASTE_PENDING|PASTE_REJECTED|PASTE)
      INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
      if [[ $key == PASTE ]]; then
        zjson_utf8_repair "${TERMINAL_EVENT_TEXT:-}"
        # Split/join processes all separators in one pass per normalization.
        # Quoted (@) preserves empty fields at the edges and between tabs.
        INPUT_EVENT_TEXT=$REPLY
        if [[ $INPUT_EVENT_TEXT == *$'\r'* ]]; then
          INPUT_EVENT_TEXT="${(pj:\n:)${(@ps:\r\n:)INPUT_EVENT_TEXT}}"
          INPUT_EVENT_TEXT="${(pj:\n:)${(@ps:\r:)INPUT_EVENT_TEXT}}"
        fi
        if [[ $INPUT_EVENT_TEXT == *$'\t'* ]]; then
          INPUT_EVENT_TEXT="${(j:    :)${(@ps:\t:)INPUT_EVENT_TEXT}}"
        fi
        # Prompt text may contain newlines, but no other terminal controls.
        INPUT_EVENT_TEXT=${INPUT_EVENT_TEXT//[$'\x00'-$'\x09'$'\x0b'-$'\x1f'$'\x7f']/}
        INPUT_EVENT_ACTION=paste
      elif [[ $key == PASTE_REJECTED ]]; then
        INPUT_EVENT_ACTION=paste_rejected
        INPUT_EVENT_TEXT='Paste exceeds the 1 MiB limit; nothing was inserted.'
      fi
      return 0
      ;;
  esac

  if [[ "$key" == SENTER ]]; then
    INPUT_EVENT_ACTION="newline"
    return 0
  fi

  if [[ "$INPUT_TERM_STATE" != normal && -z "$ch" && ( "$key" == ENTER || "$key" == PADENTER ) ]]; then
    ch=$'\n'
  fi

  if [[ "$INPUT_TERM_STATE" == paste ]]; then
    INPUT_PASTE_BUF+="$ch"
    if [[ "${INPUT_PASTE_BUF[-6,-1]}" == $'\e[201~' ]]; then
      INPUT_EVENT_TEXT="${(j::)INPUT_PASTE_CHUNKS}${INPUT_PASTE_BUF%$'\e[201~'}"
      INPUT_PASTE_CHUNKS=()
      INPUT_EVENT_TEXT="${(pj:\n:)${(@ps:\r\n:)INPUT_EVENT_TEXT}}"
      INPUT_EVENT_TEXT="${(pj:\n:)${(@ps:\r:)INPUT_EVENT_TEXT}}"
      INPUT_PASTE_BUF=""
      INPUT_TERM_STATE="normal"
      INPUT_EVENT_ACTION="paste"
    elif (( ${#INPUT_PASTE_BUF} >= 262 )); then
      # Keep the delimiter tail together across chunk boundaries.
      INPUT_PASTE_CHUNKS+=("${INPUT_PASTE_BUF[1,-7]}")
      INPUT_PASTE_BUF="${INPUT_PASTE_BUF[-6,-1]}"
    fi
    return 0
  fi

  if [[ "$INPUT_TERM_STATE" == escape ]]; then
    # A digit typed after a separate, older Escape remains ordinary input.
    if [[ $INPUT_ESCAPE_BUF == $'\e' && $ch == [1-7] ]] &&
       (( EPOCHREALTIME - INPUT_ESCAPE_AT > 0.2 )); then
      INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
      return 1
    fi
    INPUT_ESCAPE_BUF+="$ch"
    case "$INPUT_ESCAPE_BUF" in
      $'\e1'|$'\e[49;3u'|$'\e[27;3;49~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_sessions
        ;;
      $'\e2'|$'\e[50;3u'|$'\e[27;3;50~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_prompt
        ;;
      $'\e3'|$'\e[51;3u'|$'\e[27;3;51~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_tab; INPUT_EVENT_TEXT=3
        ;;
      $'\e4'|$'\e[52;3u'|$'\e[27;3;52~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_tab; INPUT_EVENT_TEXT=4
        ;;
      $'\e5'|$'\e[53;3u'|$'\e[27;3;53~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_tab; INPUT_EVENT_TEXT=5
        ;;
      $'\e6'|$'\e[54;3u'|$'\e[27;3;54~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_tab; INPUT_EVENT_TEXT=6
        ;;
      $'\e7'|$'\e[55;3u'|$'\e[27;3;55~')
        INPUT_TERM_STATE=normal; INPUT_ESCAPE_BUF=''
        INPUT_EVENT_ACTION=focus_tab; INPUT_EVENT_TEXT=7
        ;;
      $'\e[200~')
        INPUT_TERM_STATE="paste"
        INPUT_ESCAPE_BUF=""
        INPUT_PASTE_BUF=""
        INPUT_PASTE_CHUNKS=()
        ;;
      $'\e[13;2u'|$'\e[13;2~'|$'\e[27;2;13~'|$'\e\n'|$'\e\r')
        INPUT_TERM_STATE="normal"
        INPUT_ESCAPE_BUF=""
        INPUT_EVENT_ACTION="newline"
        ;;
      *)
        local -a known=(
          $'\e[200~' $'\e[13;2u' $'\e[13;2~' $'\e[27;2;13~'
          $'\e\n' $'\e\r'
          $'\e1' $'\e2' $'\e[49;3u' $'\e[50;3u'
          $'\e[27;3;49~' $'\e[27;3;50~'
          $'\e3' $'\e[51;3u' $'\e[27;3;51~'
          $'\e4' $'\e[52;3u' $'\e[27;3;52~'
          $'\e5' $'\e[53;3u' $'\e[27;3;53~'
          $'\e6' $'\e[54;3u' $'\e[27;3;54~'
          $'\e7' $'\e[55;3u' $'\e[27;3;55~'
        )
        local candidate=""
        local -i is_prefix=0
        for candidate in "${known[@]}"; do
          [[ "$candidate" == "$INPUT_ESCAPE_BUF"* ]] && { is_prefix=1; break; }
        done
        if (( ! is_prefix )); then
          INPUT_TERM_STATE="normal"
          INPUT_ESCAPE_BUF=""
        fi
        ;;
    esac
    return 0
  fi

  if [[ "$ch" == $'\e' ]]; then
    INPUT_TERM_STATE="escape"
    INPUT_ESCAPE_BUF="$ch"
    INPUT_ESCAPE_AT=$EPOCHREALTIME
    return 0
  fi
  return 1
}

input_history_previous() {
  local -i total=${#INPUT_HISTORY}
  (( total > 0 )) || return 0
  if (( INPUT_HISTORY_POS == 0 )); then
    INPUT_DRAFT="$INPUT_BUF"
    INPUT_HISTORY_POS=$total
  elif (( INPUT_HISTORY_POS > 1 )); then
    (( INPUT_HISTORY_POS-- ))
  fi
  INPUT_BUF="${INPUT_HISTORY[INPUT_HISTORY_POS]}"
  INPUT_POS=${#INPUT_BUF}
  INPUT_GOAL_COL=-1
}

input_history_next() {
  local -i total=${#INPUT_HISTORY}
  (( total > 0 && INPUT_HISTORY_POS > 0 )) || return 0
  if (( INPUT_HISTORY_POS < total )); then
    (( INPUT_HISTORY_POS++ ))
    INPUT_BUF="${INPUT_HISTORY[INPUT_HISTORY_POS]}"
  else
    INPUT_HISTORY_POS=0
    INPUT_BUF="$INPUT_DRAFT"
  fi
  INPUT_POS=${#INPUT_BUF}
  INPUT_GOAL_COL=-1
}

input_submit() {
  INPUT_SUBMITTED="$INPUT_BUF"
  [[ -n "$INPUT_SUBMITTED" ]] && INPUT_HISTORY+=("$INPUT_SUBMITTED")
  INPUT_BUF=""
  INPUT_POS=0
  INPUT_HISTORY_POS=0
  INPUT_DRAFT=""
  INPUT_GOAL_COL=-1
}
