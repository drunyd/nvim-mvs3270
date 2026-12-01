# nvim-mvs3270 — Architecture

Neovim plugin that treats an MVS system (today: TK4- 3.8j under Hercules) as an editing source:
list catalogued datasets, pull members into Neovim buffers, write them back, submit JCL and read
spool — all through an existing 3270 emulator's own IND$FILE file transfer.

**Status: design only.** No code yet.

---

## 1. Goals / non-goals

Goals

- `:MvsList` → dataset/member browser inside Neovim (Telescope/picker friendly).
- `:MvsEdit DS(MEMBER)` → opens the member as a normal buffer; `:MvsWrite` pushes it back.
- Transfer through the emulator's IND$FILE implementation, not a host-side daemon.
- Pluggable backends: `c3270`/`s3270` now, PCOMM later, others optionally (see §8).
- Usable with the c3270 already installed on this machine, and with nothing extra on the host.

Non-goals (for now)

- Implementing TN3270 or the DDM/IND$FILE wire protocol ourselves.
- Full-screen 3270 UI emulation inside Neovim (we scrape, we don't render).
- Anything requiring host-side changes (no FTP daemon, no TSO/E REXX, no z/OSMF).
- Dataset *management* (allocate/delete/catalog) beyond what listing needs.

---

## 2. Environment constraints that shape the design

| Fact | Consequence |
|---|---|
| MVS 3.8j under TK4-; no TCP/IP stack in the base system (a later TK4- update adds "basic TCP/IP") | No FTP/SFTP path. The 3270 session **is** the API. |
| IND$FILE **is** installed in TK4- | File transfer can be delegated to the emulator's `Transfer()` action. |
| Only interface: a 3270 screen + TSO commands | Listing and any metadata must be produced by typing TSO commands and parsing the screen, or by a batch job whose output we then transfer. |
| RAKF is active | Every dataset op is authorised per userid; HERC01 is the admin account for practice. |
| Emulated 3270 terminal devices are a finite resource in `tk4-.cnf` | Each extra session (plugin worker) consumes a device. Count and plan accordingly. |
| Screen is single-threaded and modal | A transfer or command blocks the session; concurrent typing corrupts state. |
| Fixed-length records, EBCDIC, 80-column card image | Line handling needs explicit policy (§7). |
| TK4- logon lands on the "TSO Applications" menu | Session bootstrap must navigate to the TSO READY prompt before any command. |

---

## 3. Layering

```
┌──────────────────────────────────────────────────────────────┐
│ Neovim UI                                                    │
│  :MvsList picker · :MvsEdit buffers · statusline · notices    │
└───────────────▲──────────────────────────────────────────────┘
                │ Lua API (vim.fn / require("mvs3270").api)
┌───────────────┴──────────────────────────────────────────────┐
│ Core                                                         │
│  · dataset/member model (name, dsorg, recfm, lrecl, volser)   │
│  · transfer pipeline: decode → normalize → hash → cache       │
│  · safety: conflict detection, backup, two-phase write        │
│  · session manager: one serialized command queue per backend  │
└───────────────▲──────────────────────────────────────────────┘
                │ backend interface (§6)
┌───────────────┴──────────────────────────────────────────────┐
│ Backend adapters                                             │
│  scriptport (c3270/s3270/x3270/wc3270/wx3270)  │  pcomm  │ …  │
└───────────────▲──────────────────────────────────────────────┘
                │ emulator action protocol / COM / whatever
┌───────────────┴──────────────────────────────────────────────┐
│ Emulator process(es)                                         │
│  s3270 -scriptport N   or   user's interactive c3270 -socket  │
└──────────────────────────────────────────────────────────────┘
```

Invariants in the core:

1. **All host I/O is serialised.** One command at a time per session, with a lock; the UI shows
   "busy" rather than allowing interleaving.
2. **The backend never parses MVS output into domain objects.** Backends return raw screen text or
   raw file bytes; parsing lives in core so it can be unit-tested against captured fixtures.
3. **A session is never abandoned while logged on.** Dropping the emulator connection without
   `LOGOFF` leaves the userid stuck in `IKT108I ... WAITING FOR RECONNECT` / `IKJ606I LOGON
   REJECTED, USERID IN USE`, and that state could not be cleared from the console in M0 (see
   `m0/NOTES.md`). Every exit path — normal, error, `VimLeave`, SIGINT — must log off or keep the
   worker alive. This is the main argument for the persistent worker over ephemeral sessions.

---

## 4. Session strategy (the biggest decision)

Three viable models; the backend interface hides the choice, and `cfg.session.mode` selects it.

### A. Attach to the user's interactive emulator

`c3270 -scriptport 4000` (or `-socket`) started by the user; plugin connects to that port.

- Pros: no second session, no stored credentials, no extra 3270 device, you see exactly what the
  plugin does, works with a session you already logged on manually.
- Cons: the plugin **drives the screen you are looking at** (cursor jumps, enter storms, transfers
  take over the display); the user must not type during a job; requires launching the emulator with
  a flag; if the human navigates away from READY, the plugin loses its bearings.
- Good for: debugging, demos, occasional use.

### B. Dedicated persistent worker (recommended default)

Plugin spawns `s3270 -scriptport <port> -model 4 HOST 3270` itself, logs on with TSO credentials,
keeps it at READY, and reuses it.

- Pros: invisible, deterministic, human typing can't interfere; fastest per-op (session persists);
  screen state is always known; can be reused for submit/spool.
- Cons: consumes a 3270 device and a TSO session; needs credentials stored somewhere; a second
  logon needs RAKF/MAXUSER headroom; must handle timeouts/reconnects; TSO idle timeouts.
- Good for: daily editing.

### C. Ephemeral session per operation

Spawn `s3270`, log on, do one thing, exit.

- Pros: stateless, no stale locks, no leftover sessions, trivially correct after failures.
- Cons: ~3–6 s per op (connect + logon + menu navigation), wasteful for a file-write loop.
- Good for: fallback when B is unavailable (no device, credentials not stored) and for CI tests.

**Decision:** B (worker) is the default and **A (attach) is implemented** (`mode = attach`): it is
the only way to work when the userid may hold just one TSO session and you want to keep your own
emulator open. In attach mode the CLI never logs on, never logs off and never quits the emulator; it
only navigates the borrowed session to READY and runs the operation there. Attach is also the fastest
path (~0.8 s for a listing) because there is no session lifecycle at all.

---

## 5. Talking to the emulator: the script port protocol

All x3270-family emulators (c3270, s3270, x3270, wc3270, wx3270, b3270) expose the same action
interface. Two access paths:

| Path | Shape | Notes |
|---|---|---|
| `-scriptport PORT` (TCP) | line protocol over a socket | what the plugin should use; also `-socket` = unix socket at `/tmp/x3sck.PID` |
| `x3270if` | one-shot CLI wrapper | convenient for users/scripts, but one process per action; we can exec it or speak the protocol directly |
| `x3270if` env `X3270PORT` | connect to a specific port | handy for manual debugging |

Protocol essentials (line-oriented; results are `data:` lines then `ok`/`error`, and every action is
followed by a status line like `U F P C(host) I 4 24 80 0 0 0x0 0.128`):

- Send an action, e.g. `String("LISTC ENT('HERC01')")` then `Enter()`.
- Read until `ok`/`error`. The status line's first field is keyboard state (`U` unlocked,
  `L`/`X` locked); the trailing fields carry model, rows, cols, cursor row/col, timing.
- `Wait(0,x)` / `Wait(1,x)` / `Wait(Unlock)` gate on keyboard state — the primitive for "wait until
  the host finished".
- `Ascii()` dumps the whole screen as text — the scraping primitive.
- `Transfer(...)` runs IND$FILE with the cursor in a command-accepting field.
- `Script(...)`, `Key(...)`, `PF(n)`, `PA(n)`, `Clear()`, `Home()`, `MoveCursor(r,c)` complete the
  toolbox. `Query(...)`/`Show(...)` expose configuration.

Because this protocol is identical across the family, "c3270 support" and "wc3270/wx3270 support"
fall out of the same adapter. PCOMM is the first genuinely different backend.

---

## 6. Backend interface (Lua contract)

```lua
--- @class MvsBackend
--- @field name string
--- @field caps { list: boolean, members: boolean, read: boolean, write: boolean,
---               submit: boolean, spool: boolean, attach: boolean }
local B = {}

function B.setup(cfg) end          -- validate config, locate binary, build session
function B.start() end             -- spawn/attach, logon, reach READY
function B.stop() end              -- logoff / kill child / disconnect socket
function B.alive() end             -- health check + optional re-login

function B.run_tso(cmd) end        -- type a TSO command at READY, return screen text
function B.list_datasets(prefix, opts) end  -- -> { {name, dsorg, recfm, lrecl, blksize, volser} }
function B.list_members(dsname) end         -- -> { {name, size, changed} }
function B.read(ds_member, tmpfile) end     -- IND$FILE receive -> local path
function B.write(ds_member, tmpfile, opts) end -- IND$FILE send (Exist=replace etc.)
function B.submit(local_jcl) end            -- -> jobid (string) if discoverable
function B.spool(jobid) end                 -- -> raw listing text

-- optional capability: an out-of-band console channel (see below)
function B.console(cmd) end                 -- -> console command output text
```

### The console channel (`caps.console`)

Found during M0: the Hercules HTTP server on port **8038** forwards commands to the MVS console when
prefixed with `/`:

```sh
curl -s -X POST --data-urlencode 'command=/d a,l' http://HOST:8038/cgi-bin/tasks/syslog
```

Verified: `/d a,l`, `/d net,id=...,e`, `/$du`, `/cancel`. Without the `/` prefix the same endpoint is
a Hercules command line (`ipl`, `quit`, `attach`, ...).

Why it matters: it is a *non-scraping* channel for things the 3270 screen does badly — job status,
terminal/device state, shutdown, IPL. It is emulator-specific (Hercules HTTP server), so it sits
behind `caps.console` rather than in core, and the plugin degrades gracefully when absent (PCOMM,
a real z/OS host).

Rules

- No backend returns parsed domain objects except the shallow tuples above; core owns validation.
- Every method may raise a structured error `{kind = "auth"|"host"|"protocol"|"timeout"|"io"}`.
- `caps` is authoritative: UI hides features a backend can't do (e.g. `attach` for PCOMM = false).

### First implementations

1. `scriptport` — spawn `s3270`, attach to a port, or use the user's `c3270 -scriptport`;
   covers the whole x3270 family today.
2. `pcomm` — Windows only; PCOMM exposes file transfer through its HLLAPI/COM automation. Design
   already accounts for it: the "read/write" pair is IND$FILE in both cases, only the access route
   differs. `attach` capability = true (it drives the user's PCOMM window), `submit`/`spool` =
   probably false (no scripting surface), so those go through IND$FILE + a batch job instead.
3. `native` (future) — raw TN3270 + DDM implemented in-process (or in a sidecar), no emulator at
   all. Pros: headless, fast, concurrent sessions. Cons: reimplements what the emulator already
   does, and non-TN3270E hosts like TK4- need the same trickery IND$FILE has always needed.

---

## 7. Transfer pipeline and fidelity

### Read (download)

```
Transfer(Direction=receive, HostFile=DS(MEMBER), LocalFile=/tmp/xxx, Mode=ascii)
  → read bytes → normalize → compute sha256 → cache → open buffer
```

Normalization policy (configurable, defaults below):

- Strip CR (the emulator writes CRLF or LF depending on platform; we force LF internally).
- Trailing blanks are kept **only** if `keep_trailing_ws`; JCL is truncated at column 72 in practice,
  so trimming is safe and avoids noisy diffs.
- Sequence numbers in columns 73–80: default `keep` on read (they are part of the source on MVS);
  `strip` is available. Must round-trip losslessly if `keep`.
- **No** EBCDIC conversion in the plugin: `Mode=ascii` makes the emulator do it, and this is the
  same code path PCOMM would use. `Mode=binary` is available for load modules and non-text data.
- Non-representable characters: after receive, validate the byte set; warn if the buffer contains
  characters that cannot go back (ASCII→EBCDIC lossy set), because that's a silent-corruption source.

### Write (upload) — implemented

Guard + two-phase, both in `bin/mvs` (`docs/CLI.md` §4.5):

1. **Conflict guard.** Re-download the member, sha256 it, compare with the hash the client captured
   at read time. Mismatch → exit 6, nothing is written (`:MvsDiff` / `:MvsWrite!` in the plugin).
2. **Backup.** The host version is copied to `~/.cache/mvs3270/backups/<host>/<user>/…` before any
   upload.
3. **Two-phase upload.** PUT to `TEMP` (member name `M`+6 hex, because PDS members are 1–8 chars and
   dots are illegal), GET it back and verify the bytes, rotate the existing member to `BAK`
   (`B`+6 hex), `RENAME TEMP` → member, delete `BAK`. On rename failure the backup is renamed back.
   TSO `RENAME` cannot overwrite (`MEMBER … ALREADY EXISTS`), hence the rotation; the residual risk
   window is the two renames, and the log records the `BAK` name if a run dies there.

Hash convention shared by client and CLI: sha256 over the file bytes as downloaded — lines joined
with LF plus a trailing LF — so `vim.fn.sha256(concat(lines,"\n").."\n")` equals
`sha256sum` of the transferred file (tested).

Options always set explicitly rather than relying on emulator defaults:

`Mode=ascii`, `Cr=remove`, `Exist=replace`, and for new datasets `Recfm=fixed Lrecl=80 Blksize=<n>`.

### Concurrency

- Within the plugin: one global lock per backend session, held for the whole read/write.
- Against humans: `session.mode = attach` warns on first use; `worker` is isolated by design.
- Against other users: the read-back hash check is the guard; last-writer-wins is the default
  after an explicit `!`.

---

## 8. Listing datasets — three approaches

IND$FILE moves files, it does not enumerate the catalog. Enumeration must be produced another way.

### L1. Scrape `LISTC`

Verified on TK4- (see `m0/NOTES.md` for raw output):

- `LISTC LEVEL('HERC01')` (compact, no `ALL`) = **one `NONVSAM ------- NAME` line + one `IN-CAT` line
  per dataset** — the cheapest source of names.
- `LISTC LEVEL('prefix') ALL` = full detail, ~9 lines per dataset, and detail lines **wrap past
  column 80** (`FSEQN---------` / `---------0`), so it should not be parsed.
- `LISTC ENT('HERC01') ALL` is a trap: `HERC01` is an **alias** in `SYS1.VMASTCAT`, so the report
  stops at the alias and lists no datasets at all.
- Paging: one screenful, then a `***` marker on the last line with the keyboard unlocked and **no
  READY**; each `Enter()` advances one page; the final page ends with `READY` and no marker.
- DCB attributes (RECFM/LRECL/BLKSIZE/DSORG) and the volume come only from `LISTDS '<ds>'`, i.e. one
  round trip per dataset — so fetch them lazily, per selection, not for the whole list.


`LISTC ENT('HERC01') ALL` at READY, then read `Ascii()`, page with `Enter`/`PF8` while a
"***" continuation marker is present.

- Output is columnar and stable for a given MVS release: `NONVSAM ---- NAME VOLSER ...`.
- Pros: fast (one TSO command), no JES, no writes, works everywhere TSO does.
- Cons: fragile against message text and wrapping; paging logic is host-specific; member lists need
  `LISTDS 'DS' MEMBERS`; the screen only holds ~20 lines per page, so a big report needs many round
  trips (a `LISTC` of 500 datasets ≈ 25 screens).
- Mitigation: parse with anchored regexes, capture fixtures from the real host, fall back to
  "unknown rows → report to user" instead of silently dropping.

### L2. Scrape RPF/RFE DSLIST

Panels list datasets with more metadata (DSORG/RECFM/LRECL/volser) and scrolling.

- Pros: nicer data, member list included.
- Cons: depends on the RPF/RFE release and panel layout; more fragile than plain TSO output; the
  panel is affected by model/screen size (a 3270 screen-size issue, see `m0/NOTES.md`).

### L3. Batch job → member → IND$FILE

Submit a job that runs `LISTC` (or IEHLIST/IDCAMS), writing the report to `HERC01.MVSLIST`, then
download that member with IND$FILE.

- Pros: complete, unpaginated, deterministic, no screen scraping, can be scheduled.
- Cons: JES turnaround per refresh (seconds to tens of seconds), needs a spare dataset and write
  access, spool error handling if the job fails.

**Decision:** L1 as the interactive default (fast, no side effects), L3 as "full inventory" mode and
as the test harness for the parser (compare L1 vs L3 outputs). L2 only if we later want richer
metadata with less typing.

---

## 9. Neovim UX

Commands

| Command | Behaviour |
|---|---|
| `:MvsList [pattern]` | picker of datasets (and `Tab`/`Enter` drills into members) |
| `:MvsEdit DS(MEMBER)` | open remote member in a buffer |
| `:MvsWrite` / `:MvsWrite!` | push buffer; `!` skips the conflict check |
| `:MvsDiff` | download fresh copy, diff against buffer |
| `:MvsSubmit [file]` | submit JCL deck (TSO SUBMIT or card reader) |
| `:MvsJobs` | recent spool jobs for the user |
| `:MvsOut [job]` | view spool listing in a scratch buffer |
| `:MvsSession` | show/reconnect/stop the worker, switch backend |
| `:MvsHealth` | binary present, port open, logon state, device/READY state |

Buffer behaviour

- `filetype` from member suffix: `.jcl`→`jcl`, `.cbl`→`cobol`, `.asm`→`asm`, `.pl1`, `.rexx`.
- Set `tabstop`/`textwidth`/`colorcolumn=72` for JCL, `fileformat=unix`, `nofixendofline` off.
- Buffer variable `b.mvs = {ds=..., member=..., sha=..., downloaded_at=...}` drives commands and
  the statusline (`HERC01.PRACTICE.JCL(HELLO) [+/-]`).
- `BufWritePost` optional auto-push (`cfg.write_on_save = false` by default — explicit is safer on a
  mainframe where a broken upload can break a PDS member used by a running job).
- Local cache mirror `~/.cache/nvim-mvs3270/<host>/<ds>/<member>` so diffs and undo survive restarts.

Editing a member also has to answer: what happens to columns 73–80, what to do when the buffer
contains a line longer than 80 (refuse, or wrap-with-warning — JCL ignores 73+, Cobol doesn't).

---

## 10. Configuration (draft)

Multiple machines, accounts and emulators are expected, so config is a set of named
**profiles**, exactly one active. Everything below lives inside a profile; `:MvsProfile` switches
and the choice can be pinned per project directory.

```lua
require("mvs3270").setup({
  default_profile = "tk4-local",
  profiles = {
    ["tk4-local"] = {
      backend = "scriptport",      -- "scriptport" | "pcomm" | ...
      host = "192.168.1.142",
      port = 3270,
      model = 4,                   -- 3270 model: 4 = 80x43
      auth = { user = "HERC01" },  -- password prompted per session
      list = { engine = "listc" },
    },
    ["pcomm-prod"] = {
      backend = "pcomm",
      profile = "A",               -- PCOMM workstation profile name
      auth = { user = "TSOUSER" },
    },
  },
  -- shared defaults, merged into every profile
  session = {
    mode = "worker",               -- "worker" | "attach" | "ephemeral"
    scriptport = 4000,             -- plugin's socket for the worker
    attach = { socket = "/tmp/x3sck.1234" }, -- or port, for mode="attach"
    keepalive = 600,
  },
  auth = {
    secret = "prompt",             -- "prompt" (default) | "file:/path" | "cmd:<cmd>"
    cache_in_session = true,       -- ask once per Neovim session, not per operation
  },
  transfer = {
    charset = "bracket",           -- host code page; TK4- default
    keep_seq_cols = true,          -- preserve columns 73-80
    trim_trailing_blanks = false,
    two_phase_write = true,
    backup_on_write = true,
  },
  list = { engine = "listc", page_timeout_ms = 5000 },
  picker = "telescope",            -- "telescope" | "snacks" | "native"
  notify = { level = "info" },
})
```

No password in a Lua file. Default is **prompt once per Neovim session** (`vim.ui.input` with
masking), kept in memory only, cleared on `:MvsSession stop` and on exit. Other sources are opt-in
per profile: a `0600` file, an `age`/`gpg` decrypt command, or the desktop keyring. Secrets are never
logged; screen dumps on error are redacted before reaching `:messages`.

---

## 11. Failure modes and mitigations

| Failure | Detection | Mitigation |
|---|---|---|
| Emulator binary missing / port closed | `:MvsHealth`, spawn error | clear message with install hint |
| Logon rejected / RAKF denies | screen text after logon | typed error `auth`, no retry loop |
| Terminal device exhausted (no LU) | connection refused/abrupt close | switch to `attach` or ephemeral, explain |
| Keyboard locked, host slow | status field stays `L` | `Wait(Unlock)` with timeout, then `Reset()` |
| Screen state unexpected (e.g. user navigated) | parser can't find READY prompt | re-bootstrap: `Clear()`, `PF3`, back to READY |
| IND$FILE unavailable on host | Transfer returns error text | report + suggest card reader (3505) for submit-only |
| Transfer truncated | compare received size/hash to expectation; check `SYSPRINT`-style messages | abort, keep local copy, report |
| Member too large | emulator/session limits, timeouts | stream in chunks or refuse above a configured cap |
| Local/remote divergence | hash mismatch on write | refuse, `:MvsDiff`, allow `:MvsWrite!` |
| Special characters lost in EBCDIC round trip | byte-set validation after read | warn at download time, not at upload time |
| Host copy changed since download | sha256 mismatch on write | exit 6, `:MvsDiff`, `:MvsWrite!` |
| Upload half-written / member lost | two-phase verify + rotate/rename | rollback, backup member name in the log |
| Unclear failure (which panel? which message?) | screen snapshot + console tail | `:MvsMessages` / `mvs log` |
| User types in the attached session | shared-session detection (cursor/lock changes we didn't cause) | abort op, tell them |

---

## 11.4 Per-project configuration (decided)

One `.mvs3270` file per project folder, discovered by walking up from the working directory
(`backend`, `host`, `port`, `http`, `model`, `user`, `pass`/`pass_env`/`pass_cmd`, `mask`,
`two_phase`, `backup`). Precedence: defaults < `setup()` < project file — the folder decides the
account and machine, so working on two hosts does not mean editing the Neovim config. Implemented in
`lua/mvs3270/project.lua`; `:MvsConfig` shows the effective values and the file used, `:MvsReload`
re-reads it.

This supersedes the "profiles" sketch in §10 for the common case: a profile is now simply the
`.mvs3270` of the folder. Named profiles remain useful only for switching without changing directory.

## 11.45 Helper CLIs (per platform)

The plugin is deliberately thin: it calls a helper CLI that owns the emulator session and does the
IND$FILE work. There are two implementations of the same interface (`docs/CLI.md`):

| Platform | CLI | State |
|---|---|---|
| Linux/macOS | `bin/mvs` + `lib/session.sh` | exercised against a live TK4- host |
| Windows | `bin/mvs.ps1` + `lib/mvs3270-core.ps1` | written to mirror the bash steps; first run pending |

`lua/mvs3270/config.lua` resolves which one to run (`cli_kind = auto` by platform, or `bash` /
`powershell` / an explicit `cli_command`), so nothing platform-specific leaks into the Lua API — a
third backend (PCOMM) would only need to satisfy the same command surface.

## 11.5 Reference implementation: `bin/mvs`

Before the plugin existed, the proven sequences were wrapped into a stateless CLI
([`bin/mvs`](bin/mvs) + [`lib/session.sh`](lib/session.sh)) whose interface is specified in
[`docs/CLI.md`](docs/CLI.md). It is intentionally the *same* interface the plugin will use, so the
Lua layer never contains screen-scraping logic:

```sh
bin/mvs health | list [prefix] | members DS | info DS
bin/mvs read 'DS(MEM)' [file] | write 'DS(MEM)' file | delete 'DS(MEM)'
bin/mvs tso "CMD" | submit deck.jcl | console "/d a,l"
--json on every command for machine consumption
```

Consequences for the design:

- The plugin can start as a thin consumer of this CLI (process per action, ~13 s), then move to a
  persistent worker by reusing `lib/session.sh`'s sequences over a long-lived `s3270 -scriptport`.
- A second platform (Windows `wc3270`, or PCOMM) only has to satisfy the capability table in
  `docs/CLI.md` §7.3 to back the same plugin.

## 12. Milestones

- **M0 — spike (no plugin).** From a shell: `s3270 -scriptport` + `x3270if`, log on, reach READY,
  `LISTC` → dump screen, `Transfer` a member down, edit, `Transfer` it back, verify byte-identical
  round trip for a JCL member and a Cobol member. Capture fixtures. **Everything downstream depends
  on this working; do it before writing Lua.**
- **M1 — reference CLI.** `bin/mvs` + `lib/session.sh` — **done** (stateless: logon → work → logoff
  per invocation; spec in `docs/CLI.md`).
- **M1a — fast transport.** Fixed sleeps removed from `lib/session.sh` (emulator `Wait()` + 50 ms
  screen polls, logoff verified from the host log by timestamp): 14–23 s → **~2 s** per operation.
  **Done.**
- **M1b — plugin skeleton.** `plugin/mvs3270.lua` + `lua/mvs3270/*` — **done**: `setup()`, commands,
  dataset/member pickers (`vim.ui.select`), member buffers with `acwrite`, write-back, TSO/console/
  submit. It shells out to `bin/mvs --json`; headless smoke + buffer round-trip tests pass.
- **M2 — read path.** **done**: `LISTC`/`LISTDS` parsing with paging, `:MvsList` (mask search),
  `:MvsEdit`, `dotfiles`-style `.mvs3270` project config.
- **M3 — write path.** **done**: sha256 conflict guard, two-phase write (temp → verify → rotate →
  RENAME, with rollback), local backups in `~/.cache/mvs3270/backups/`, `:MvsWrite!`.
- **M4 — picker & polish.** **mostly done**: `vim.ui.select` pickers (works with telescope/snacks UI
  select), `:MvsDiff`, `:MvsConfig`, `:MvsReload`, `:MvsMessages` diagnostics with a screen snapshot.
- **M5 — jobs.** `:MvsSubmit` (TSO SUBMIT and 3505 reader), `:MvsJobs`, `:MvsOut`.
- **M6 — second backend.** PCOMM on Windows; validate that the interface held.
- **Later.** `native` DDM backend; z/OS FTP/zowe backend for real systems.

---

## 13. Decisions (settled)

| # | Question | Decision |
|---|---|---|
| 1 | Session mode | **`worker`** — plugin-owned `s3270 -scriptport`, logged on, parked at READY. `attach` and `ephemeral` remain available modes. |
| 2 | 3270 devices / MAXUSER headroom | Not a constraint in practice; worker is the default. Still worth recording how many devices `tk4-.cnf` defines, for the error path. |
| 3 | Write trigger | **Explicit `:MvsWrite` only.** No `BufWritePost` auto-push. |
| 4 | Dataset scope | **Arbitrary patterns** (`HERC01.*`, `SYS1.PROCLIB`, ...). RAKF decides what is readable; the plugin must surface `NOT AUTHORIZED` cleanly, and treat anything matching `SYS*`/`*.LINKLIB` as read-only by policy. |
| 5 | Credentials | **Prompt per session**, cached in memory only. `file:`/`cmd:` sources are planned but opt-in per profile. |
| 6 | Columns 73–80 | Open — see §13.1. |

### 13.1 Sequence numbers in columns 73–80

Classic fixed-format card images put an 8-digit sequence number in columns 73–80 (`00010000`,
`00020000`, ...). It is *not* program text: JCL ignores it, COBOL's fixed format calls it the
identification area, Assembler keeps it out of the statement. It exists for card decks and for
humans eyeballing a listing.

The problem: download a member that has them, insert a line in Neovim, and the numbers no longer
match the line order. Nothing breaks, but the file looks wrong and any tool that *does* care (some
old utilities, source-comparison workflow) is confused.

Options, all cheap to implement:

| Policy | Read | Write | Effect |
|---|---|---|---|
| `keep` (lossless default) | show as-is | paste back untouched | byte-identical round trip; numbers go stale after edits |
| `strip` | hide cols 73–80 | blank cols 73–80 | clean buffer, no stale numbers, not byte-identical |
| `renumber` | hide | regenerate `00010000`-style in order | looks "proper" on the host, guaranteed non-identical |
| `per_filetype` | cheap rule, e.g. JCL/Cobol → `strip`, everything else → `keep` | | |

Related hazard: if a line grows past column 72 while sequence numbers are present, the new text
collides with them. The plugin should flag lines > 72 chars on JCL buffers regardless of policy.

**Proposal:** default `keep` for M2 (so the round-trip test is a true byte comparison), then add
`strip`/`renumber` and switch the default to `strip` for `jcl`/`cobol` once writing is proven.
