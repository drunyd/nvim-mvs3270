# Changelog

## 0.3.2

PowerShell CLI fixes — found by actually running it (portable `pwsh` 7 on Linux) against a live
TK4- host, which is now part of the test routine:

- Fixed a **parse error** (`$params = @{ a = 1, b = 2 }` — hashtable literals need `;`/newlines).
- `[CmdletBinding()] param()` rejected positional arguments (`mvs.ps1 health`); removed.
- `Join-Path $env:TEMP` failed where `TEMP` is unset; the cache directory is now resolved
  portably (`MVS_CACHE` → `LOCALAPPDATA` → `TEMP` → `[IO.Path]::GetTempPath()`).
- `Start-Process -WindowStyle Hidden` is Windows-only; splatted conditionally.
- **Script protocol**: one TCP connection **per action**, like `x3270if`. Holding a socket open
  desynchronised the stream, so the second action found the port closed.
- `switch -Regex` executes *every* matching clause, so `--json` also matched the `-` catch-all and
  was reported as an unknown option; replaced with an `if/elseif` chain.
- Wildcard→regex conversion produced a pattern that matched nothing (`HERC01.*.JCL` returned no
  datasets); rebuilt character by character.
- Attach mode: `Start-Logon` checked the attach flag *before* attaching, so it ran the worker logon
  sequence against a borrowed session.
- `delete` treated `**MEMBER x NOT DELETED` as success (both CLIs); the check is now positive
  (`MEMBER … DELETED`) **and** negative (`NOT DELETED|NOT FOUND|LASTCC=n`).

Verified under `pwsh` 7 against TK4-: `health` (worker + attach), `list` with masks, `members`,
`info`, `read` (LF output), `write --two-phase`, sha256 parity with the bash CLI, conflict exit 6,
`delete` success/failure exit codes, `tso`, `console`, `submit` (job ran), `log`, `--config`.

## 0.3.1

- **3270-only connections.** The Hercules HTTP console (8038) is now genuinely optional: it is probed
  once (`MVS_HTTP_CHECK=auto|on|off`, new `.mvs3270` key `http_check`), and when it is unreachable the
  logoff is verified from the screen (TK4- logo / `Logon ===>` panel) with a longer wait, console hints
  are skipped, and `:MvsConsole` says why it cannot work. Measured with 8038 disabled: `health` 2.1 s,
  `list` 2.3 s, `read` 2.3 s — identical to the normal path, and no false "logoff could not be
  verified" warnings.
- Fixed the logoff screen check: it looked for `ENTER USERID`/`Hercules Version`, but TK4- returns to
  the logo screen with a `Logon ===>` prompt, so 3270-only setups waited for the timeout.
- Implemented for both the bash and the PowerShell CLI.

## 0.3.0

- **Windows support.** `bin/mvs.ps1` + `lib/mvs3270-core.ps1` implement the whole CLI surface
  (health/list/members/info/read/write/hash/delete/tso/submit/console/log, `--attach`, `--config`,
  two-phase writes, conflict guard, backups, diagnostics) for Windows PowerShell 5.1 driving
  `s3270.exe`/`wc3270.exe`. Same JSON, same sequences as the bash implementation.
- **Config restructure.** New `lua/mvs3270/config.lua`: nested groups
  (`connection`, `session`, `transfer`, `list`, `cli`, `emulator`, `ui`) are flattened onto the flat
  `.mvs3270` keys, so both styles work. New keys: `cli_kind`, `cli_path`, `cli_command`, `emulator`,
  `log_lines`, `pass_env`, `pass_cmd`.
- **Platform-aware CLI resolution.** `cli_kind = auto` picks bash on Unix and PowerShell on Windows;
  `:MvsConfig` shows the resolved command, the CLI kind and the emulator.
- Docs: `docs/WINDOWS.md` (setup + first-run checklist), `docs/INVENTORY.md` (what is proven where).

## 0.2.4

- **`:MvsDiff` was reporting "no differences" for every diff.** It used
  `vim.diff(a, b, {result_type="unified", ctx=3})`, and `ctx` is an invalid option for that call, so
  the pcall failed — and the failure branch printed the same text as "identical". The diff is now
  produced with `diff -u` (works everywhere, gives real context), the buffer header shows both
  sha256 values, and a failure says `(diff failed: …)` instead of pretending the files match.
- `diff_buffer(buf, cb)` hands the scratch buffer to a callback (the read is async), which makes it
  testable.
- New `test/diff.lua`: identical content must say so, differing content must contain a hunk, the added
  line and the removed line.

## 0.2.3

- **Fixed: a successful write left the recorded hash stale.** `vim.b[buf].mvs` hands back a copy, so
  `info.sha = ...` never persisted. The next `:w` then compared the host against the *original* hash
  and reported a conflict even though the content matched — with `:MvsDiff` correctly showing
  "(no differences)". The hash is now written back (`buf.update`), and a conflict whose host copy
  already equals the buffer is resolved as "already matches the buffer" instead of nagging.
- `:MvsDiff` says "(no differences - the buffer is identical to the host copy)".
- `test/buffer.lua` covers the second-write-after-success case.

## 0.2.2

- `.mvs3270` is now discovered from the **current buffer's directory**, not only from the working
  directory — editing a file in a project while Neovim was started elsewhere now picks up that
  project's config (`:MvsConfig` prints where it looked).
- Saving a `.mvs3270` re-reads it immediately (no `:MvsReload` needed).
- `:MvsConfig` gained a `looked from:` line and shows the session mode/port.

## 0.2.1

- `userid IN USE` is now diagnosed: if the host log shows an unfinished session the message points at
  attach mode ("logged on in another terminal?"); if no session looks active it reports a stranded
  session and the `P TSO` + `S TSO` recovery.

## 0.2.0

- **Attach mode** (`mode = attach`, `attach_port`, `--attach PORT`): borrow an existing
  `c3270 -scriptport` session instead of logging on. Needed because MVS allows one TSO session per
  userid, so the plugin cannot log on while you are logged on interactively. No credentials are
  used; the session is never logged off or quit, and operations run inside your screen.
  Measured with attach: `list` ≈ 0.8 s, `read` ≈ 0.6 s.
- `test/attach.sh` + `test/attach.lua` cover the borrowed-session path.

## 0.1.3

- Recognise `INPUT NOT RECOGNIZED` as a wedged terminal and say what to do about it.
- On logon failure, consult the host console log (`msgcount=400`; the page shows only ~22 lines by
  default) for `IKJ605I TOO MANY ATTEMPTS` / `IKT108I WAITING FOR RECONNECT` and append the finding.
- Logoff verification also reads the console log with `msgcount=400`, so a busy system no longer
  pushes the `IEF126I` line out of the window.
- README: recovering a wedged userid with `P TSO` + `S TSO` instead of an IPL.

## 0.1.2

- Logon failures are detected instead of retried: wrong password, `userid IN USE`,
  `TOO MANY ATTEMPTS` and `LOGON REJECTED` abort immediately with exit 3 and the host's own
  message. Previously the logon loop kept pressing Enter, which TSO counts as further attempts and
  can lock the userid with `IKJ605I TSOLOGON TERMINATED`.
- No bogus "may still be logged on" warning when no session was ever established.
- Filetype is inferred from the dataset qualifier as well as the member suffix
  (`HERC01.TEST.COBOL(PAYROLL)` → `cobol`).

## 0.1.1

- Filetype inference from the dataset qualifier (see above).

## 0.1.0

First working version, developed against TK4- (MVS 3.8j, Hercules 4.00) with c3270/s3270 4.5.

- Browse catalogued datasets with masks (`HERC01.*.JCL`, `HERC01.T*`, `HERC01.*.AS?`).
- Open, edit and write back PDS members over IND$FILE.
- Write safety: sha256 conflict guard, two-phase upload (temp → verify → rotate → RENAME with
  rollback), local backups, `:MvsWrite!` to force.
- `:MvsDiff`, `:MvsInfo`, `:MvsDelete`, `:MvsTso`, `:MvsSubmit` (3505 card reader),
  `:MvsConsole` (Hercules HTTP console), `:MvsHealth`.
- Per-folder `.mvs3270` project configuration (host, userid, password source, default mask).
- Diagnostics: every failure leaves the command, error, final screen and host console tail;
  `:MvsMessages` / `bin/mvs log`.
- `bin/mvs` CLI with JSON output and the same operations for shell use.
- Event-driven waits: ~2 s per operation (fixed sleeps removed).
