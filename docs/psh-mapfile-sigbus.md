# psh 1.0.0-rc5 crashes with SIGBUS reading a file through `mapfile` during a concurrent rewrite

A `psh` process running pcoder’s background-task test terminated with signal 7 while evaluating a `mapfile` lookup. The core dump identifies the faulting mapping as `tui.draft`, a regular file updated by a second process as it handles terminal input. The parent test runner recorded exit status 135. This occurred once and was the only failed assertion in that 3,930-assertion run.

**Expected behavior.** A concurrent update may change the contents a reader observes. Reading the file should return a value or a recoverable read error and leave the interpreter running.

## Affected environment

| Component | Observed value |
| --- | --- |
| psh | `1.0.0-rc5`, revision `ec3db5a4b2aa` |
| psh ELF build ID | `9dbb03cc10c037c1735bfe91fd8e39e9787ceb88` |
| `zsh/mapfile` ELF build ID | `e0c3366fca2c8fc2f35d590d29a86503d81e1380` |
| System | Mageia 11, x86_64, Linux `6.18.60-desktop-1.mga10` |
| Test environment | `LC_ALL=C.UTF-8`, `TMPDIR=/run/user/1000` on tmpfs |
| Downstream revision | [ZaguanLabs/pcoder.psh at 0d7c656](https://github.com/ZaguanLabs/pcoder.psh/tree/0d7c65642c2d19d4d7eb20d2cabe226966077db6) |

## Where it occurred

The observed invocation was `make test` after `make compile`, with the rc5 binary first on `PATH`. The child that crashed was `psh -df tests/tasks.zsh`. Its parent recorded the failure as assertion 2696, “background tasks preserve approvals, scheduling, and process ownership.”

The test had just sent draft text to its terminal fixture. It was polling for the expected contents of `tui.draft` through `mapfile`, after checking that the file was nonempty. The fixture rewrites that same file in place after editor input. [Reader](https://github.com/ZaguanLabs/pcoder.psh/blob/0d7c65642c2d19d4d7eb20d2cabe226966077db6/tests/tasks.zsh#L153-L159) · [Call site](https://github.com/ZaguanLabs/pcoder.psh/blob/0d7c65642c2d19d4d7eb20d2cabe226966077db6/tests/tasks.zsh#L173-L179) · [Writer](https://github.com/ZaguanLabs/pcoder.psh/blob/0d7c65642c2d19d4d7eb20d2cabe226966077db6/tests/fixtures/tasks_ui.zsh#L58-L62)

## Core evidence

```text
Signal       SIGBUS (7), si_code 2 (BUS_ADRERR)
Fault        0x7fded9b60000
Mapping      0x7fded9b60000–0x7fded9b61000  offset 0  …/tui.draft

#0  metafy        psh + 0x12364
#1  get_contents  mapfile.so + 0x15b6
#2  ??            psh + 0x9e9a1
#3  getindex      psh + 0xa1681
#4  fetchvalue    psh + 0xa1dc9
```

The fault address is the first byte of the draft file’s mapping. One explanation consistent with the core is that the writer truncated the file while `get_contents` was reading from the mapping. The core establishes which file and call path faulted. The exact ordering of the read and write remains unverified.

The reporting host recorded the core on 2026-11-30 at 17:24:01 CET. Retrieve its metadata and backtrace with `coredumpctl info 486615`.

## Release history

The same background-task assertion passed in separate disk-backed runs on rc3 (`9cb81e1e9294`), rc4 (`56b6acab2e71`), and rc5. A subsequent full rc5 run with the same short tmpfs path passed all 3,930 assertions. The first affected release and the failure rate are unknown.

## Fix verified in rc6

Verified on 2026-11-30 with installed release `1.0.0-rc6-f8f739a8e179`. The loaded `mapfile.so` matched the packaged module by SHA-256. The packaged reader source matched psh fix commit `6a04a16`, which reads file contents into a private buffer before calling `metafy`.

Both upstream `mapfile` regression cases passed. A syscall trace of the installed module showed `read(3, "draft", 5) = 5` and no mapping of the file. This verifies the change in the code path that faulted in rc5.

On the original pcoder revision, with `LC_ALL=C.UTF-8` and `TMPDIR=/run/user/1000`, compilation and all 3,930 assertions passed. The background-task test that previously crashed also passed five additional consecutive runs.
