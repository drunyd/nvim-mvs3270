# Changelog

## 0.19.3

- LRECL validation on upload is now lazy per file but cached per dataset for the run, and
  uses the manifest DCB when it already knows the dataset (falling back to one LISTDS).
  An over-long member is skipped with a clear message while the other valid files in the
  same upload still proceed; the command exits non-zero with the partial summary.

## 0.19.2

- fix: uploading a member whose lines have trailing spaces failed two-phase verify
  ("uploaded copy does not match") because MVS fixed records are blank-padded and IND$FILE
  GET drops trailing blanks. The hash convention is now the sha256 of the canonical text:
  CRLF/lone CR normalised to LF, trailing spaces dropped per line, trailing LF. Updated in
  the PowerShell and bash CLIs and the plugin's buffer hash.
- fix: a member line longer than the PDS LRECL is rejected before upload with the line
  number, length and LRECL (MVS silently truncates longer records).

## 0.19.1

- fix: `mvs.ps1 --json healthcheck --full` emitted check lines / a plain-text report instead
  of JSON when the VSAM probe was skipped. Check output and the final report now follow the
  JSON mode the command was started in, independent of the temporary `$script:Json` switches
  used around in-process calls.
- fix: uploading a brand-new local member (exported PDS + new file, `sync` / `stage --go`)
  tried to receive-transfer the non-existent host member first and waited for the transfer
  timeout. The upload guard now checks the catalog (`LISTDS ... MEMBERS`) before fetching;
  same check added to the bash implementation.
- fix: PowerShell `Transfer-Put` retry deleted the local source file before resending it.

## 0.19.0

- **`:MvsHealthCheck`** (quick) and **`:MvsHealthCheckVerbose`** (full), CLI `mvs healthcheck
  [--full] [--keep]`: proves the configured setup layer by layer — config, password source,
  emulator, mirror, patterns, login script; session (logon timing, or attach when
  `mode = attach`); TSO (LISTC authorization, LISTDS attributes, the configured mask); carrier
  PDS; console; PS/PDS creation, put/get round trip, RENAME, two-phase; IEBCOPY/IEBGENER
  backups; and in `--full` a zero-byte member, a whole mirror round trip (export, status,
  stage --go, conflict guard exit 6, --force, forget), VSAM DEFINE/backup/restore (a host that
  refuses VSAM is reported as *skip* with the IDCAMS message) and PO restore. Everything is
  created under `<USER>.MVSCHK` and removed at the end (`--keep` leaves it); exit 7 on a failed
  check. `vsam_volume` key / `MVS_VSAM_VOLUME` names the volume for the VSAM probe.
- PowerShell parity for the above; `--to` is now accepted by `status`/`put`/`forget` there too
  (it was bash-only), and `Invoke-MirrorPut`/`Invoke-MirrorSync` return their code in-process
  instead of exiting when `NoExit` is set.

## 0.18.0

- **VSAM backups.** KSDS, ESDS and RRDS clusters are backed up as real VSAM clusters:
  `IDCAMS DEFINE CLUSTER (NAME(new) MODEL(old) VOLUMES(vol))` then `REPRO`. Verified afterwards by
  comparing the `LISTCAT` attributes and `REC-TOTAL` with the source. AIX clusters, PATHs and
  DATA/INDEX components are recognised (`LISTCAT … NAME`) and skipped with a reason; LDS is not
  supported.
- **Restore**: `mvs restore <ds> [--from <backup>] [--name <target>] [--replace] [--dry-run]` and
  `:MvsRestore`, plus **`R`** on a line in the `:MvsBackup` history view. VSAM: `DELETE … CLUSTER`
  (only with `--replace`), `DEFINE MODEL(backup)`, `REPRO`; PO/PS: the same copy steps as a
  backup. The backup is never deleted; the result is verified like a backup.
- Classification is one probe, `LISTCAT ENTRIES(x) NAME`, which sees VSAM and non-VSAM alike
  (LISTDS prints `**` for a cluster, so it could not tell VSAM from absent).
- The backup panel's `r` shows the kind (`KSDS`, `ESDS`, `RRDS`, `PO`, `PS`) and finds targets
  that `LISTC LEVEL(<user>)` does not list (a VSAM cluster in another HLQ or the master catalog).
- TK5 notes: `DEFINE … MODEL` works; `DATA(...)`/`INDEX(...)` sub-entries are rejected by 3.8j
  IDCAMS (`IDC3211I`), so component names are left to AMS; the source's volume is used for
  `VOLUMES(...)`; the TSO user catalog only has a VSAM volume record for TSO001, so a cluster
  under a non-aliased HLQ (the master catalog) is the way to test on TK5.
- Tests: VSAM sections in `test/backup.sh` and `test/backup-ps.ps1`.

## 0.17.6

- **PowerShell attach mode reaches TSO READY like bash** (`PF(3)` out of a menu, then Clear+Enter
  for a `***` welcome screen) and says *"attached session is not at TSO READY …"*; before, it
  sent `PF(3)` twice, which on TK5's exit panel logged the borrowed session off, and one attempt
  hung for 332 s.
- **No 5-minute hangs**: `Transfer(...)` keeps 300 s, `Wait(...)` 45 s, everything else fails
  after 15 s.
- **No spurious `#logon` / `#logoff`** in attach mode.
- **`Connect-ExistingSession`** waits 8 s (bash parity); an answered port with a blank screen is
  attachable; only a dead port says "cannot talk to the emulator's script port".
- **Bash**: `mode = attach` without `attach_port` says "attach mode needs a port"; 8 s attach
  wait; blank screen accepted.
- **`Transfer-Put`**: a local file held open by another process is a note, not "transfer failed".
- **`test/attach.sh`** works again (TN1270 port from `MVS_PORT`, session prepared through the
  CLI's own logon).

## 0.17.5

- **A fresh project (config, nothing mirrored) no longer produces errors.** PowerShell could not
  bind an unset flag to a `[bool]` parameter (`Cannot convert value "" to type System.Boolean`):
  the stage/backup flags now start as real booleans.
- **An absent manifest is an empty mirror**: `status`, `stage` and `backup --plan` create an
  empty `.mvs-mirror.json` instead of failing with "no manifest … run export first".
- The PowerShell CLI now loads `lib/mvs3270-backup.ps1` (the `backup` command was missing there),
  and the plan section of the manifest is read before the file section (both start with `{"id"`).
- An empty `backup_suffix` falls back to `D%y%m%d`.

## 0.17.4

- **`:MvsStage` (and `:MvsBackup`) failed in a project with no `.mvs3270`**: both panels are local
  but went through the "ensure a password" wrapper, so they asked for a password and, on an empty
  answer, died with "no password supplied". Only the steps that really talk to the host ask now.
- Same treatment for `mvs status` (local unless `--remote`). New test `test/empty_project.lua`.

## 0.17.3

- **Security: `mvs forget` could delete files outside the mirror** (found in review). The argument
  was uppercased and used as a path without validation, so `mvs forget ../VICTIM` deleted a file
  one level above the mirror, and on Windows `[IO.Path]::Combine` let a rooted id delete anything.
  The id must now match the dataset/`DS/MEMBER` rule and the directory must resolve inside the
  mirror (also catches a symlinked directory pointing out).

## 0.17.2

- **`a` lists backup-looking names instead of hiding them.** A dataset whose last qualifier looks
  like a suffix (`D261208`) is added un-picked, with the reason, so an old backup can still be
  snapshotted on purpose.

## 0.17.1

- **A row added by mask and left un-picked is not remembered.** `r` (and `<CR>`) save only the
  picked rows into `"backup_plan"`, so the next `:MvsBackup` shows exactly the datasets you chose
  to back up — the others come back only when you add them by mask again.
- `a` marks datasets whose last qualifier looks like a backup suffix (`D261208`, `D######`) as
  **un-picked** with the reason (`looks like a backup of HERC01.OLDBAK - space picks it if you
  mean it`). They are still listed, so an old backup on the host can be snapshotted on purpose —
  it just never sneaks into a run by default.

## 0.17.0

- **The backup panel starts from local data only**: the datasets that already have a recorded
  backup, plus the list last saved with `r`. No session, instant, and empty when there is nothing
  to show. Adding is explicit (`a`, dataset level only — a backup is always a whole dataset).
- **`r` checks the host *and saves the list*** (`"backup_plan"` in the manifest), so closing and
  reopening the panel shows the same rows even if `<CR>` was never pressed.
- **`<CR>` per row**: same target already recorded today → `=` "already backed up", nothing
  happens; target exists on the host → `!` with the reason (rename it with `n`); otherwise it is
  submitted. Un-picked rows are not submitted.
- `mvs backup --plan [--check] [--save] [--include ID[@TARGET][=w|=n],…]` — the panel's commands;
  bash and PowerShell.

## 0.16.0

- **`:MvsBackup`** — host-side copies of whole datasets: `IEBCOPY` for partitioned data (load
  libraries, program objects), `IEBGENER` for sequential. The data never leaves MVS, nothing is
  deleted, an existing target is never overwritten. One job, one step per dataset, submitted
  through the carrier PDS; the tasks log and the manifest record every backup.
- **Target names are proposals**: default `<ds>.<suffix>` (`backup_suffix`, default `D%y%m%d`,
  max 8 chars), `n` edits one row, `s` changes the suffix for the run.
- **`l` shows the backup history** of a dataset: the manifest's records *and* a `LISTC` below the
  dataset matched against the suffix, with entries that are gone from the host marked `✗`.
- **`B` in the dataset picker** (`:MvsList`, `:MvsExport`, `a` in `:MvsStage`) opens the panel
  with those datasets picked.
- Verification after the job: `LISTDS` per target (exists, same RECFM/BLKSIZE, same member count
  for a PDS) — which caught a stray carrier member on a live run.
- `mvs backup DS[@TARGET]… [--suffix S] [--list DS] [--plan] [--dry-run]`, bash and PowerShell.
- The carrier PDS must be able to hold 80-byte JCL (`PO`, `RECFM=FB`, `LRECL=80`): a load library
  is not one, and a backup that used one failed with `RECORD LENGTH … NOT 80`.

## 0.15.0

- **`mirror_autosave` is now `false` by default.** Saving is local; pushing is explicit. Set
  `mirror_autosave = true` to get the old "` :w` pushes the file back" behaviour.
- **`:MvsPush` (`<leader>mp`)** — saves the buffer, then pushes that one file (two-phase, guarded
  by the manifest hash). When the manifest says the host copy already has exactly this content it
  says `"<id> is already in sync with the host - nothing pushed"` and transfers nothing.
  **`:MvsPush!`** (`<leader>mP`) does the same, ignoring a host copy that changed since the export.
- `mvs which --json` now carries `"sha"` (the hash the manifest recorded), which is what both
  "already in sync" and the put guard use. Both CLIs.
- Our own save inside `:MvsPush` does not trigger the autosave hook.
- Test `test/push.lua` (9 assertions): saved first, in-sync skipped, change pushed, `--force`
  passed, a file outside the mirror refused.

## 0.14.4

- **Fixed: toggling in the picker jumped to the top of the list**, which made `<Space>` look like
  it did nothing (the mark changed on a row you were no longer looking at). Every redraw reset the
  cursor to line 1; the cursor is now kept where it is, and only `l`/`h` (drill/back) and a filter
  change move it deliberately.

## 0.14.3

- **Fixed: the `*` mark could not be turned off.** The toggle read
  `st.want[name] = (st.want[name] == true) and false or true` — in Lua `false or true` is `true`,
  so it always re-picked the row. In the picker (`a` in `:MvsStage`, `:MvsExport`), `<Space>` and
  `t` looked dead: every dataset stayed `*`.
- The picker's footer now explains the marks: `* picked (whole dataset)  - some members  space: not
  picked  t: toggle`.
- **`t` is a second toggle**, for configs where `<Space>` is the leader key, and the keys are
  re-asserted on each redraw so a plugin mapping cannot silently take `<Space>` away.
- The floating window is resized with `vim.schedule` (resizing a float recreates the window and
  used to swallow keys typed in one burst, e.g. `<Space><Space>`).

## 0.14.2

- **Fixed: the mask picker said "(nothing matches)" for every mask.** `mvs list --json` is a bare
  array, while `export --list --json` wraps it in `{"datasets":[…]}`; the picker only looked at
  `.datasets`. It now accepts both shapes. This is why `a` in `:MvsStage` → `<CR>` on `HERC01.*`
  came back empty while `:MvsExport` worked.
- **Fixed: `l` refused to drill into a PDS.** It required `kind == "PO"`, but `list` reports
  `NONVSAM` for every dataset (that is the catalog entry type, not the DSORG). It now simply asks
  for the members and says `"<ds> has no members"` for a sequential dataset.
- **Fixed: the task log crashed when a command started from a floating window**
  (`Cannot split a floating window`) — e.g. listing from the picker. It now splits from the last
  normal window, and does nothing at all when there is none (the log still records everything).
- New test `test/pick_from_host.lua` pins the bare-array shape, the drill-in and the accept.

## 0.14.1

- README install is now one generic lazy.nvim spec: `lazy = false`, `main = "mvs3270"`,
  `opts = {}` — no `version` pin and no `cmd` list, so a command added later needs no README
  change. Keymaps are an optional block.
- `:MvsConfig` ends with `commands : N - Mvs…`, read from the commands actually registered:
  the authoritative list can never go stale.

## 0.14.0

Rename `:MvsUpload` to `:MvsStage`; the panel opens from local information only (`r` adds the host check); grouped by dataset with one intent mark; `<CR>` commits; `u` undoes a mapping; two-level dataset/member picker (`l` in, `h` back).

## 0.13.8

A member that makes the host drop the connection (`tls: recv: error 10054 ... forcibly closed`) is skipped, the session is re-established, and the rest of the export continues; three drops stop the run.

## 0.13.7

A failed run no longer damages the manifest: a transfer failure for a file we already have keeps its record and hash, the merge of untouched records is unconditional, and a run stops after three consecutive transfer failures.

## 0.13.6

A failed transfer dumps everything into the log (action string, whole screen, both emulator logs), and `MVS_EMULATOR_TRACE=1` records the IND$FILE exchange. Reads of a fresh download retry for 20 s.

## 0.13.5

Transfers say why they failed (screen + emulator log), retry once after escaping to the prompt, and the action timeout is 5 minutes.

## 0.13.4

Windows: a download the emulator still holds open is not a failure — `Wait-FileReady` and a retrying read; the bash side waits for the size to settle.

## 0.13.3

The task log can no longer break on a multi-line message; the manifest records the emulator's reason for a failed transfer; a failed logoff writes the screen into the log.

## 0.13.2

Regression fix: restore the session primitives (mvs_ready, mvs_tso, xfer_get, ...) that 0.13.1 deleted.

## 0.13.1

Logoff escapes any panel first, verifies from the configured screen pattern, retries once, and reports an unconfirmed logoff loudly; per-item `#fail` events; an empty member is not a transfer failure.

## 0.13.0

Every command is visible in `:MvsTasks` (even list/info), the log accumulates with command separators, and the split never steals the cursor.

## 0.12.4

The plugin surfaces CLI errors (stderr is accumulated), every mirror command gets `--to`/`--config`, and `mvs which` learned `--to`.

## 0.12.3

A partial export keeps the rest of the manifest (matched by id) instead of rewriting it with only the visited rows.

## 0.12.2

`--select` drives the dataset list: one `LISTDS` for the member you picked, not for the whole mask.

## 0.12.1

README: install specs for minimal/LazyVim setups and a lualine component.

## 0.12.0

`:MvsTasks`: a live task log with progress events and a cancel file checked between items (exit 130).

## 0.11.6

`list`/`export` with an exact dataset name take it as given — `LISTC LEVEL` never returns the level itself — and `LISTDS` decides.

## 0.11.5

TN3270E over TLS: `tls_name` (or `host=ip=name`), and the emulator is invoked with one positional `host[=name]`.

## 0.11.4

An emulator that fails to start reports s3270's own output and the log path.

## 0.11.3

Login script `wait:` is case-insensitive.

## 0.11.2

README covers login scripts properly.

## 0.11.1

Version constant in step with the tags.

## 0.11.0

Login scripts: describe the path from connection to TSO (`wait:`, `type:`, `field:`, `enter`, `pf<n>`, substitutions for user/password/applid/host), with `login_profile` presets.

## 0.10.2

Import renames the local file only after a successful upload (a failed upload used to leave an empty renamed file).

## 0.10.1

Upload guards `modified` mirror files with the manifest hash, and never uploads forgotten rows.

## 0.10.0

`:MvsUpload`: the panel over `mvs stage` — hold, map, dcb, add from MVS, one `<CR>` to push.

## 0.9.3

README covers the import workflow.

## 0.9.2

PowerShell `stage`/`upload`; member names are uppercased, the extension is dropped only when needed, and files are renamed after upload.

## 0.9.1

Dataset creation works: batch allocation needs `VOL=REF` (else `IEF453I`); layered TSO → reduced → JCL via the carrier PDS (`MVS_ALLOC_CARRIER`).

## 0.9.0

`mvs stage` and `mvs upload`: the folder is the plan — folders become PDS, files become members, `.mvs-hold` and `.mvs-map` steer it.

## 0.8.5

Import works on the mirror root: one folder, no second concept.

## 0.8.4

Agreed design for importing local files (`docs/IMPORT.md`).

## 0.8.3

`:MvsClone` reverted; `mvs alloc` (and `M.alloc`) stay.

## 0.8.2

The plugin reports its version in `:MvsConfig` and `:MvsHealth`.

## 0.8.1

README covers `:MvsClone`, keymaps and the lazy spec.

## 0.8.0

`:MvsClone`: back up a dataset in one command.

## 0.7.3

`mvs alloc`: catalog a dataset (TSO ALLOCATE, layered), so a PDS can be created and pushed back.

## 0.7.2

PowerShell hashes the LF-normalised content, which fixes `:w` on Windows.

## 0.7.1

PowerShell: fix `:MvsExport` (member-only selection) and `status --json`.

## 0.7.0

PowerShell reaches parity with the bash CLI: same JSON, same exit codes, same logoff.

## 0.6.3

`logon_route`: spell out the panels between password and TSO prompt.

## 0.6.2

Filetype of mirrored files comes from the dataset name, then the content.

## 0.6.1

README: stub `:MvsForget` in the lazy spec.

## 0.6.0

`:MvsForget` and the manifest's ignore list: take something out of the mirror without deleting it on the host.

## 0.5.3

README reorganised around the two workflows, with keymaps and samples.

## 0.5.2

`bin/mvs` discovers `.mvs3270` the way the plugin does (walks up).

## 0.5.1

`setup()` no longer resets the config; an absolute plugin root; live test suite for TK5.

## 0.5.0

TK5/ISPF support, `mvs recover`, and content-based binary detection.

## 0.4.0

The project mirror: bulk get and bulk put driven by plain files, with a manifest of hashes.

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
