# psh and pshd integration findings, December 13, 2026

**All three findings are resolved.** On December 13, 2026, I ran the
same scripts against both installed packages on Linux x86-64 (Zsh 5.9.2,
`LC_ALL=C.UTF-8`). They reproduced the original behavior on
`1.0.0-rc9-a02a6807df02` and confirmed the fixes on
`1.0.0-rc9-d5c495768b1e`. The fixes are in psh commit `05a6949`.

The original source references use psh commit `35687d8`. The earlier rc9 package
`f5b2f1c4cf1e` lacked these builtins. The release number alone cannot
identify the affected package. Use `psh-config --build-id`.

Save each block as a separate script and run it with `psh -df script.psh`.
The examples use the locally installed modules and require no Ollama server.

## 1. pshd_exec can report a signal for a successful command

**Fixed.** The new build returned 0 for all three invocations below
and 1 for all three runs with `/usr/bin/false`. Separate checks returned
42 for an explicit exit, 143 for SIGTERM and 124 for a timeout with
`PSHD_TIMED_OUT=1`. A timer queued before these jobs was still delivered.

```sh
zmodload psh/pshd || exit 1
pshd_open || exit 2
trap 'pshd_close' EXIT
for n in 0 15 0; do
  PSHD_SIGNAL=$n
  pshd_exec -t 5000 -- /usr/bin/true
  print -r -- "signal=$n status=$? exit=$PSHD_EXIT event=$PSHD_EVENT"
done
```

The affected build returned 143 when the shell variable `PSHD_SIGNAL`
was 15, even though the command succeeded.

```text
signal=0 status=0 exit=0 event=done
signal=15 status=143 exit=0 event=done
signal=0 status=0 exit=0 event=done
```

With `/usr/bin/false` the affected build returned 1, 143, 1 while
`PSHD_EXIT` stays 1.

**Cause and fix.** The daemon already converts a terminating
signal into `128 + WTERMSIG(st)` in `Pshd/src/pshd.c:1047–1048`. The
completion decoder in `Src/Modules/psh_pshd.c:512–536` sets `PSHD_EXIT`
and leaves `PSHD_SIGNAL` untouched. The old `bin_pshd_exec` gave that
variable precedence. It now uses the decoded exit code and timeout flag.

pcoder continues to use submit and wait for headless jobs and polling
for interactive jobs. Neither path uses this status override.

## 2. Numeric psh/util builtins can corrupt the next string result

**Fixed.** All three cases below returned `status=0 type=scalar value=YWJj`
on the new build. I also verified that both numeric builtins preserve
integer variables explicitly passed with `-v`.

```sh
zmodload psh/util || exit 1
for first in clean clock width; do
  unset REPLY
  case $first in
    clock) psh_monons ;;
    width) psh_strwidth -- hello ;;
  esac
  psh_b64enc -- abc
  print -r -- "$first status=$? type=${(t)REPLY} value=$REPLY"
done
```

On the affected build the last two cases silently returned 0 as the
encoded value.

```text
clean status=0 type=scalar value=YWJj
clock status=0 type=integer value=0
width status=0 type=integer value=0
```

**Cause and fix.** In `Src/Modules/psh_util.c`, the two numeric builtins
used `setiparam` for an unset `REPLY`. Subsequent string assignments
then used arithmetic semantics. The new `psh_util_set_int` helper writes
decimal text to the default scalar output.

**Compatibility with older builds.** Use `local -i stamp` with `psh_monons -v stamp` for
elapsed time and a separate local scalar for string results. pcoder's
clipboard copy function scopes its own scalar `REPLY`.

## 3. psh_b64dec accepts inconsistent trailing padding

**Fixed.** The new decoder accepted both `YQ` and `YQ==` as `a`.
It rejected `YQ=`, `YQ===`, `====` and `ab=c` with status 1 and left
the output unchanged. All 24 round trips using standard and URL-safe
alphabets, with and without padding, passed.

```sh
zmodload psh/util || exit 1
for data in 'YQ' 'YQ=' 'YQ==' 'YQ===' '====' 'ab=c'; do
  REPLY=unset
  psh_b64dec -- "$data"
  print -r -- "$data status=$? value=${(qq)REPLY}"
done
```

**Cause and fix.** On the affected build, the first four inputs decoded
to `a`, the fifth decoded to an empty value, and only the last failed.
In `Src/Modules/psh_util.c:149–188`, `seen_pad` recorded only whether
padding had started. The new decoder counts data and padding characters
and validates the final group. pcoder's clipboard path uses only the encoder.
