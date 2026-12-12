# pshd v4 silently drops an oversized HTTP line with partially depleted credit

**Fixed in [psh commit cf66ec5](https://github.com/ZaguanLabs/psh/commit/cf66ec56415e13970e1e214479ebaf4f94bee1fc).**
Verified with installed rc9 build `f5b2f1c4cf1e`. All three sizes below passed
three times in both modes. All 26 pshd suites passed, including the delayed
credit and unterminated final line cases.

**Severity — high, silent data loss.** With `pshd_http -l -m 65536`, a slow consumer receives only 22 of 1,200,034 bytes. The entire middle NDJSON record disappears. The first record and the final `{"done":true}` survive, so a client that validates JSON and checks the end marker can accept an incomplete response. The `http_done` event reports HTTP 200, the full body size, no error, and no truncation.

**Expected behavior** is byte-for-byte delivery in order across `http_data` events. If delivery fails, the client must receive an explicit failure. A successful `http_done` must agree with the number of body bytes delivered.

## Environment

Reproduced on Mageia 11, x86_64, Linux `6.18.60-desktop-1.mga10`, using the installed psh 1.0.0-rc9 (Zsh 5.9.2), `psh-config --build-id` = `02ff640d29a2`, and the paired `psh/pshd` module and daemon. Source reviewed at [v1.0.0-rc9, commit 24f7312](https://github.com/ZaguanLabs/psh/tree/24f73121c86c913f0a6ee66c5e9a6487f30eb936). Earlier releases were not bisected.

## Reproduction

Save the script below as `repro.psh` and run `psh -df repro.psh`. It serves the same HTTP response twice over a private Unix socket, first with raw chunks (`-s`), then in line mode (`-l`). It delays the first credit return by about 100 ms and subsequently returns the exact byte count of each event. No Ollama instance, external HTTP server, or network access is required.

Observed output on rc9, exit status 1

```text
-s HTTP=200 expected=1200034 reported=1200034 received=1200034 truncated=0
error='' cancelled=0 timed_out=0
-l HTTP=200 expected=1200034 reported=1200034 received=22 truncated=0
error='' cancelled=0 timed_out=0
$'{"n":1}\n{"done":true}\n'
```

### One-byte boundary

The argument controls the number of ASCII `x` bytes in the middle record. Its JSON wrapper and newline add 12 bytes. The other records contribute 8 and 14 bytes.

| Command | Middle record including LF | Raw bytes received | Line-mode bytes received | Exit |
| --- | ---: | ---: | ---: | ---: |
| `psh -df repro.psh 1048556` | 1,048,568 | 1,048,590 | 1,048,590 | 0 |
| `psh -df repro.psh 1048557` | 1,048,569 | 1,048,591 | 22 | 1 |
| `psh -df repro.psh` | 1,200,012 | 1,200,034 | 22 | 1 |

The cutoff applies when the pending line reaches the completion flush intact. Earlier credit returns can change the fragmentation and mask the problem.

## Source diagnosis

1. The first 8-byte record consumes part of the 65,536-byte window, leaving 65,528 credits. In [`flush_http_lines()`](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/src/pshd_http.c#L641-L657), a pending line larger than the available credit causes a break when credit is below `max_bytes`. The [write callback](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/src/pshd_http.c#L726-L745) still accepts more line-mode data while credit is positive. The pending buffer can grow beyond the configured window.
2. [`emit_http_done()`](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/src/pshd_http.c#L795-L819) calls `flush_http_lines(r, 1)`. The forced flush bypasses the credit check and attempts to emit the whole middle line in one frame.
3. [`emit_http_data()`](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/src/pshd_http.c#L616-L628) adds an 8-byte payload header for the request ID and data length. [`pshd_client_push_framev()`](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/src/pshd.c#L334-L344) rejects payloads larger than [`PSHD_MAX_FRAME`](https://github.com/ZaguanLabs/psh/blob/24f73121c86c913f0a6ee66c5e9a6487f30eb936/Pshd/include/pshd_proto.h#L21-L24). This leaves exactly **1,048,568 data bytes** per frame, matching the measured boundary.
4. `emit_http_data()` returns `void`. The caller unconditionally removes the attempted bytes from the buffer, even after enqueue failure. It then emits the short final record. The completion count comes from `r->total_bytes`, incremented on receipt from libcurl. The failed enqueue leaves the error and truncation flags clear.

## Suggested fix and regression coverage

- Bound the pending buffer and pause reads when a line cannot advance. Resume on returned credit. Split long lines into legal fragments, including during completion, or return an explicit error if the API requires indivisible lines.
- Propagate enqueue failures. Consume only bytes successfully queued and defer successful completion until all pending data has been delivered. Check the shared raw-chunk path for the same failure handling.
- Cover all three sizes in `Pshd/tests/test_pshd.py` with delayed credits. Also test a final line without LF and a connection that stays open while the reader returns credit. Compare the concatenated bytes, the reported total, and the terminal flags. With lossless fragmentation all three commands should exit 0.

**Downstream compatibility.** pcoder uses `pshd_http -l` by default. It retains
`-s` for packaged rc8 builds and the affected rc9 build `02ff640d29a2`.
The capability bits stayed the same across the fix, so pcoder recognizes those
packages by their release paths or the affected rc9 build ID. In either mode
it rejects a response if the delivered byte count differs from `PSHD_BYTES`.

## Standalone regression test

Exit 0 means both modes delivered the complete body. Exit 1 indicates a response mismatch or transfer error. Exit 2 indicates a setup or protocol failure.

```sh
#!/usr/bin/env psh
# Run with psh -df repro.psh [number-of-x-bytes].
emulate -R zsh
setopt nomultibyte
zmodload psh/pshd zsh/net/socket zsh/system zsh/files zsh/zselect zsh/datetime || exit 2
export no_proxy='*' NO_PROXY='*'
pshd_open || exit 2
work=$(mktemp -d /tmp/pshd-http.XXXXXXXX) || exit 2
trap 'pshd_close; zf_rm -f -- "$work/http.sock"; zf_rmdir "$work"' EXIT
zsocket -l "$work/http.sock" || exit 2
listener=$REPLY
# The short first line leaves fewer credits than the configured window.
n=${1:-1200000}
[[ $n == <1-2000000> ]] || exit 2
body=$'{"n":1}\n{"text":"'"${(l:$n::x:)}"$'"}\n{"done":true}\n'
serve_one() {
  trap - EXIT
  local peer line chunk
  local -i sent
  zselect -t 500 -r "$listener" || return 2
  zsocket -a "$listener" || return 2
  peer=$REPLY
  while IFS= read -r -t 5 -u "$peer" line; do
    [[ $line == $'\r' ]] && break
  done
  chunk=$'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Type: application/x-ndjson\r\nContent-Length: '"${#body}"$'\r\n\r\n'"$body"
  while [[ -n $chunk ]]; do
    syswrite -o "$peer" -c sent "$chunk" || return 2
    (( sent > 0 )) || return 2
    chunk=${chunk[sent+1,-1]}
  done
  exec {peer}>&-
}
integer failed=0
for mode in -s -l; do
  (serve_one) &
  worker=$!
  pshd_http "$mode" -m 65536 -t 5000 --unix-socket "$work/http.sock" http://localhost/ || exit 2
  id=$REPLY
  data=''
  # Delay the first grant even if SIGCHLD interrupts zselect.
  typeset -F resume=$(( EPOCHREALTIME + 0.1 ))
  while (( EPOCHREALTIME < resume )); do zselect -t 1; done
  while pshd_poll -t 6000; do
    [[ $PSHD_ID == $id ]] || exit 2
    case $PSHD_EVENT in
      http_head) ;;
      http_data)
        data+="$PSHD_OUTPUT"
        pshd_credit "$id" "${#PSHD_OUTPUT}" || exit 2 ;;
      http_done) break ;;
      *) exit 2 ;;
    esac
  done
  wait "$worker" || exit 2
  [[ $PSHD_EVENT == http_done ]] || exit 2
  print -r -- "$mode HTTP=$PSHD_HTTP_STATUS expected=${#body} reported=$PSHD_BYTES received=${#data} truncated=$PSHD_TRUNCATED"
  print -r -- "error=${(qq)PSHD_ERROR} cancelled=$PSHD_CANCELLED timed_out=$PSHD_TIMED_OUT"
  if (( ${#data} < 100 )); then print -r -- "${(qqqq)data}"; fi
  [[ $PSHD_HTTP_STATUS == 200 && -z $PSHD_ERROR && $data == "$body" ]] &&
    (( PSHD_BYTES == ${#body} && ! PSHD_TRUNCATED && ! PSHD_CANCELLED && ! PSHD_TIMED_OUT )) || failed=1
done
exit "$failed"
```
