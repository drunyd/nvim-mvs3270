# `mvs` CLI — interface specification

Reference implementation of everything the Neovim plugin needs, and the contract any other
implementation (Windows/PCOMM, a native TN3270 client, a test double) must satisfy.

- Implementations:
  [`bin/mvs`](../bin/mvs) (bash) + [`lib/session.sh`](../lib/session.sh) on Linux/macOS, and
  [`bin/mvs.ps1`](../bin/mvs.ps1) + [`lib/mvs3270-core.ps1`](../lib/mvs3270-core.ps1) on Windows
  (see [`WINDOWS.md`](WINDOWS.md))
- Proven against: TK4- 3.8j, Hercules 4.00, `c3270/s3270 4.5ga5`, see [`../m0/NOTES.md`](../m0/NOTES.md)
- Status: every command below has been exercised against the live system

---

## 1. Model

The CLI is **stateless and ephemeral**: one command = one emulator session = logon → work → logoff.
Measured cost: **~2 s per invocation** (logon 1.1-1.3 s, work 0.1 s, logoff ~0.5 s) with the
event-driven waits described below. An earlier sleep-based version took 14–23 s; see
`../m0/NOTES.md` for the breakdown. Ephemeral is the safest lifecycle; the sequences are the same
ones a persistent "worker" session would use (executed once instead of per command).

All host interaction goes through the emulator's **script protocol** (`s3270 -scriptport PORT`),
never through a terminal UI. `Transfer()` = IND$FILE for file movement, TSO screen scraping for
metadata.

## 2. Configuration

| Env | Flag | Default | Meaning |
|---|---|---|---|
| `MVS_HOST` | `--host` | `192.168.1.142` | host running Hercules |
| `MVS_PORT` | `--port` | `3270` | TN3270 port |
| `MVS_HTTP` | `--http` | `8038` | Hercules HTTP console port |
| `MVS_USER` | `--user` | `HERC01` | TSO userid |
| `MVS_PASS` | `--pass` | — | TSO password (prompted on a tty if unset) |
| `MVS_MODEL` | `--model` | `4` | 3270 model (4 = 80x43) |
| `MVS_SP` | `--scriptport` | random | script port for the emulator |
| `MVS_JSON` | `--json` | `0` | machine-readable output |
| `MVS_VERBOSE` | `--verbose` | `0` | progress on stderr |
| `MVS_QUIET` | `--quiet` | `0` | silence progress |
| `MVS_PAGE_DELAY` | — | unset | optional extra settle time after paging |
| `MVS_ATTACH` | `--attach` | — | script port of an existing emulator session to borrow |
| `MVS_HTTP_CHECK` | — | `auto` | `auto`/`on`/`off`: whether the 8038 console may be used |

`--config FILE` reads the same `key = value` file the plugin uses (`.mvs3270`): `host`, `port`,
`http`, `user`, `pass`, `pass_env`, `pass_cmd`, `model`, `backend` (parsed, only `scriptport`
exists today). Values override the environment.

Exit codes: `0` ok · `1` error · `2` usage · `3` auth or userid-in-use · `4` host unreachable ·
`5` transfer failed · `6` conflict (host copy changed since the client read it).

### 2.2 The HTTP console is optional

Only the 3270 port is required. Port 8038 is used for three things, all of which degrade gracefully:

| use | without 8038 |
|---|---|
| logoff verification (`IEF126I` in the console log) | verified from the screen instead (`Logon ===>` / TK4- logo), with a longer wait |
| hints on logon failures (`IKJ605I`, `IKT108I`) | omitted |
| `console "<cmd>"` | reports that the console is unreachable |

`MVS_HTTP_CHECK=auto` (default) probes once (2 s) and caches the answer; `off` skips the probe
entirely (pure 3270), `on` assumes it works. Measured with a 3270-only connection: `health` 2.1 s,
`list` 2.3 s, `read` 2.3 s — the same as with the console available.

### 2.0 Finding the project file

Without `--config`, `bin/mvs` walks up from the working directory looking for `.mvs3270`
(or `.mvs3270rc`) - the same rule the plugin uses. So inside a project folder the plain
`mvs export`, `mvs status`, `mvs sync` pick up host/user/pass/mask and the mirror keys
without arguments. `--config FILE` still wins when given.

### 2.0b TLS and the emulator argument

The emulator is started with `-port <port>` and **one** positional host:
`s3270 -scriptport P -model M -port 992 10.1.2.3=mainframe.example.com`. The `host=name` form is
x3270's way of saying "connect here, but verify the certificate against this name"; it must not be
split into two arguments. `tls_name` (or `host = ip=name`, which is split) provides the name. Port
992 selects TLS.

### 2.0a Logon route (`logon_route`, `ready_pattern`, `logon_enter_limit`)

Between "password accepted" and a TSO command prompt there is no fixed sequence: welcome text,
broadcast messages, a TK4-style menu, ISPF. The implementation walks it (PF3 out of ISPF/menus,
Enter through `***` paging and broadcast panels, error after N identical screens), and these keys
override the parts that are site-specific:

```
logon_route       = enter,enter,pf3    # executed right after the password, before the walk
ready_pattern     = READY              # regex that means "command prompt" (case-insensitive)
logon_enter_limit = 3                  # consecutive Enters with no screen change -> give up
```

Route tokens: `enter`, `pf1`..`pf24`, `pa1`, `pa2`, `clear`, `attn`, `tab`, `backtab`,
`wait` (500 ms), `wait:<ms>`, `type:<text>`. Unknown tokens are logged and skipped. The route stops
early when the prompt appears, so a partial route is safe.

Env equivalents: `MVS_LOGON_ROUTE`, `MVS_READY_PATTERN`, `MVS_LOGON_ENTER_LIMIT`.

Rules every implementation must keep:

- If the password was accepted, a TSO session exists. A failure to find the prompt must still log
  off - otherwise the userid is stranded (`IKT108I WAITING FOR RECONNECT`, then `IN USE` forever
  until TSO is restarted).
- Never press Enter blindly more than `logon_enter_limit` times on an unchanged screen: TSO counts
  failed logon attempts and locks the userid (`IKJ605I TOO MANY ATTEMPTS`).

### 2.1 Attach mode

`--attach PORT` (or `MVS_ATTACH=PORT`) drives an **existing** emulator session instead of logging on:

- the CLI connects to that script port; it never starts, quits or logs off anything
- it navigates your session to TSO READY (up to three `PF(3)` if you are inside an application,
  then `Clear` + `Enter`), and fails with exit 4 if READY cannot be reached
- no credentials are read or used
- the session is left logged on, at a fresh READY prompt

Why it exists: MVS permits only one TSO session per userid, so a second logon for the plugin is
impossible if you already have a session open. Autostarting/cron use is unaffected — worker mode is
still the default.

## 3. Commands

### `health`
Logon probe. Text: `HERC01@192.168.1.142:3270 model 4: ok (13s)`.
JSON: `{"host":…,"port":3270,"user":…,"model":4,"status":"ok","ms":13000}`

### `list [mask]`
Datasets matching `mask` (default: the userid). Two shapes:

- **literal prefix** (`HERC01`, `HERC01.PRACTICE`) → `LISTC LEVEL('prefix')`, everything below it.
- **mask** (`HERC01.*.JCL`, `HERC01.T*`, `HERC01.*.AS?`) → list everything under the longest literal
  qualifier (`HERC01`) and filter locally.

Mask semantics: `*` matches any run of characters (including dots), `%` and `?` match one character.
The mask must start with a literal qualifier; `*.JCL` is rejected with exit 2.

Why local filtering: TSO's `LISTC` only accepts `*` as a **whole qualifier** —
`LISTC ENT('HERC01.*.JCL')` works, `LISTC ENT('HERC01.CMD*')` answers
`INVALID DATA SET NAME`, and `LISTC LEVEL('HERC01.*')` answers `INVALID USE OF *`.
JSON: `[{"kind":"NONVSAM","name":"HERC01.PRACTICE.JCL"}, …]`

### `members <ds>`
Member names. Source: `LISTDS '<ds>' MEMBERS`, paged.
JSON: `[{"kind":"MEMBER","name":"HELLO"}]`

### `info <ds>`
DCB + volume. Source: `LISTDS '<ds>'`.
JSON: `{"name":…,"recfm":"FB","lrecl":"80","blksize":"3120","dsorg":"PO","volser":"MVSCAT"}`

### `read <ds(member)> [outfile]`
IND$FILE GET to `outfile`, or stdout when omitted / `-`.

### `write <ds(member)> <file> [--expect-hash H] [--two-phase] [--force]`
Upload a member. Options:

| Option | Effect |
|---|---|
| `--expect-hash H` | download the host copy first; abort with exit **6** if its sha256 ≠ H |
| `--two-phase` | upload to a temp member, verify the bytes, rotate the old member to a backup member, `RENAME` the temp in, delete the backup (rollback on failure) |
| `--force` | skip the conflict guard |

Both flags are optional and independent; `--two-phase` alone is a "safe replace". Whenever the host
copy exists, it is copied to the local cache first:

```
~/.cache/mvs3270/backups/<host>/<user>/<DS>_<MEMBER>_.<UTC-ts>.<sha12>
```

### `healthcheck [--full] [--keep]`

Proves the configured setup: local checks (config, password source, emulator, mirror,
patterns, login script), the session (logon or attach, timing), TSO (`LISTC`, `LISTDS`), the
carrier PDS, then transfers (PS/PDS create, put/get, rename), backups (IEBCOPY/IEBGENER), and in
`--full` the mirror round trip, conflict guard, VSAM (DEFINE/backup/restore; skipped with the
IDCAMS reason when the host refuses) and restore. Scratch objects live under `<USER>.MVSCHK`
and are deleted unless `--keep`. JSON:
`{"ok":N,"skipped":N,"failed":N,"seconds":N,"full":bool,"verdict":"…","checks":[{"state","id","detail"}]}`.
Exit 0 when nothing failed, 7 otherwise.

### `backup` / `restore`

`backup DS[@TARGET]… [--suffix S] [--list DS] [--plan] [--dry-run]` copies whole datasets on the
host: PO via `IEBCOPY`, PS via `IEBGENER`, VSAM clusters (KSDS/ESDS/RRDS) via IDCAMS
`DEFINE CLUSTER(NAME(t) MODEL(s) VOLUMES(v))` + `REPRO`. The kind comes from `LISTCAT ENTRIES(x)
NAME` (`CLUSTER`/`NONVSAM`/`AIX`/`PATH`/`DATA`/`INDEX`); attributes for verification from
`LISTCAT ENTRIES(x) ALL` (KEYLEN, AVGLRECL, MAXLRECL, REC-TOTAL). `restore DS [--from B] [--name
T] [--replace] [--dry-run]` puts one back (VSAM: optional `DELETE … CLUSTER`, `DEFINE MODEL`,
`REPRO`), verifying the result the same way.

### `stage [--check | --go] [--select A,B/C] [--exclude A,B/C] [--to DIR] [--force] [--dry-run]`

The plan for the project folder (see `docs/IMPORT.md`): which local files would be written, to
which dataset, and which datasets would have to be created.

| form | session | what it decides |
|---|---|---|
| `stage` | **no** | the state from the folder + manifest only: `upload`, `modified`, `synced`, `held`, `ignored`, `binary`, `unmapped`, `collision`. `"dataset":"-"` = the host was not asked; DCB from `.mvs-map` or the per-qualifier default |
| `stage --check` | yes | adds the one `LISTDS` per target: `create` vs `exists` and the real DCB. A dataset the manifest calls `synced` but which is gone from the host goes back to `upload` |
| `stage --go` | yes | runs the check, creates what is missing (JCL with `VOL=REF`), then uploads each file two-phase. `--dry-run` reports and changes nothing |

`stage` deliberately needs no password: a client can show the plan instantly. `--go` with nothing
selected also returns immediately (`nothing to upload`) without opening a session.

### `export [mask] [--select A,B/C] [--exclude A,B/C] [--to DIR] [--force] [--list]`

Mirror datasets into the project folder (see `docs/MIRROR.md`): a PDS becomes a directory
named with its full dotted name, its members become files, a sequential dataset becomes a
file of the same name. **One session for the whole batch** — this is a bulk command, not a
loop over other commands.

```
LISTC LEVEL(<literal prefix>)     names            (1 TSO command)
LISTDS '<ds>' MEMBERS             kind/recfm/members (1 command per dataset)
IND$FILE GET                      one per member / sequential dataset
```

`--list` stops before any transfer and reports the same detail (kind, recfm, members), so a
picker can be built from one logon. Binary datasets (`RECFM=U`, `VB`) are recorded as skipped.
Existing files are downloaded again only when their content differs (or with `--force`), and
an overwritten local file is backed up under `$XDG_CACHE_HOME/mvs3270/backups/local/`.

Exit codes: `0` ok, `7` some items failed (the rest were still transferred), `130` cancelled on
request (see §4.10).

### `status [--remote] [--select …] [--exclude …]`

Compare the mirror with the manifest: `clean`, `modified`, `missing`, `new` (a local file the
manifest does not know about, i.e. a new member in a mirrored PDS). No uploads, no logon
unless `--remote` is given (that would be one download per dirty file to compare hashes).

### `which <path>`

Map a local file to its MVS name (`{id, ds, member, kind, tracked}`). This is what the
plugin's "save means upload" hook calls instead of re-implementing the layout rules.
Exit `3` when the path is not part of the mirror.

### `put <path> [--force] [--dry-run]`

Upload one mirror file, using the manifest hash as the conflict guard (exit `6` if the host
copy changed), then update the manifest. This is the single-file form of `sync`.

### `sync [--select …] [--exclude …] [--force] [--remote] [--dry-run]`

Push every changed file back in **one session**. Files are uploaded through the same
two-phase path as `write` (temp member → verify → rotate → rename), conflicts are skipped and
counted, and the manifest is updated per successful file. Exit `7` if anything failed, `6` if
a conflict stopped a file.

Note: on a sequential dataset the two-phase trick does not apply (a PS dataset cannot be
temperature-renamed), so `sync`/`put` upload it directly, still guarded by the hash.

### `alloc <ds> [--like DS] [--recfm R] [--lrecl N] [--blksize N] [--dir N] [--space "1,1"] [--unit TRACKS] [--dry-run]`

Catalog a new dataset with a TSO `ALLOCATE ... NEW CATALOG` (a PDS: `DSORG(PO)` with `DIR`).
`--like DS` copies RECFM/LRECL/BLKSIZE from an existing dataset, which is what you want when
cloning one. `--dry-run` prints the command and touches nothing, so it needs no session.

Why this exists: `put`/`sync` write into existing datasets only, and the JCL route (`IEFBR14`)
is rejected by RAKF on the tested systems, so allocation has to go through TSO.

```
ALLOCATE DATASET('X') NEW CATALOG SPACE(1,1) TRACKS DSORG(PO) RECFM(FB) LRECL(80)
         BLKSIZE(800) DIR(10)
```

### `hash <ds(member)>`
sha256 of the host copy, plus its size. JSON: `{"name":…,"sha256":…,"bytes":…}`.
The value matches `sha256sum` of the downloaded file, i.e. lines joined with LF **plus a trailing
LF** — the same value a client computes from its buffer.

### `log [lines]`
Diagnostics of the **previous** run (`~/.cache/mvs3270/last.log` rotated to `last.log.prev`): the
command line, host/user, any error text, the emulator's message, a **snapshot of the final screen**
(so you can see on which panel an upload/download stopped) and the last console messages. Then it
appends a live console tail. Every failed run writes this automatically and prints
`details: mvs log` on stderr.

### `delete <ds(member)>`
`DELETE '<ds(member)>'` via TSO; fails unless the host reports `DELETED`.

### `tso "<command>"`
Run any TSO command, print its paged output.

### `submit <file.jcl>`
Card reader: `{ cat file; printf '/*EOF\n'; } > /dev/tcp/HOST/3505`. **No TSO session** and no
emulator at all — the cheapest way to run a job.

### `console "<command>"`
MVS console via the Hercules HTTP console. `"/"`-prefix = guest OS (`/d a,l`, `/$du`), no prefix =
Hercules command (`ipl`, `quit`).

---

## 4. Wire behaviour every implementation must reproduce

These are the exact steps. They are not stylistic — each one exists because the alternative failed
on the real system (see `../m0/NOTES.md` for the failure messages).

### 4.1 Bootstrap (logon)

```
connect(HOST, PORT, model=4)
Clear
String("<userid>") ; Enter ; wait 2s
if screen contains "PASSWORD": String("<password>") ; Enter ; wait 3s
if screen contains "PASSWORD NOT AUTHORIZED"      -> error 3 (auth)
if screen contains "IN USE"                       -> error 3 (stranded session)
loop up to 8x:
    if screen contains "TSO Applications"  -> done
    if screen is a failure panel (below)   -> abort with exit 3, do NOT press Enter
    if two Enters produced no screen change -> abort with exit 4
    Enter ; wait 0.4s
PF(3)                                             -> TSO READY
```

**Never press Enter on a failure panel.** TSO counts logon attempts; a blind Enter loop turns a
wrong password or an `IN USE` state into `IKJ605I TSOLOGON TERMINATED. TOO MANY ATTEMPTS` and the
userid becomes unusable until it is cleared. The panels to abort on:

| screen contains | meaning | exit |
|---|---|---|
| `PASSWORD NOT AUTHORIZED`, `NOT AUTHORIZED TO USE TSO` | wrong password / RAKF denies | 3 |
| `IN USE`, `IKJ606I` | userid already has a session: either you are logged on elsewhere (use attach mode) or it is stranded (`P TSO` + `S TSO`) | 3 |
| `TOO MANY ATTEMPTS`, `IKJ605I` | userid locked by repeated attempts | 3 |
| `LOGON REJECTED`, `IKJ56425I` | logon refused | 3 |
| `ENTER LOGON OR LOGOFF` | TSO dropped back to the prompt | 3 |

If logon never succeeded, the CLI still disconnects but **skips** `LOGOFF` and its verification —
there is no session to end and no `IEF126I` line will ever appear.

When the screen is inconclusive (e.g. `INPUT NOT RECOGNIZED`) the CLI also greps the host console log
for `IKJ605I … TOO MANY ATTEMPTS` / `IKT108I … WAITING FOR RECONNECT` and appends the finding plus
the recovery hint. The log is fetched with `msgcount=400` because the syslog page otherwise returns
only the last ~22 lines.

Recovery without an IPL: issue `/p tso` and `/s tso` on the MVS console (restarts the TSO subtask,
dropping every TSO session and attempt counter).

Note: the TSO Applications panel **pre-fills `Option ===> 1`**; pressing Enter on it launches RFE.
Detect the panel by its title and never press Enter there.

### 4.2 READY (before every command and every transfer)

```
Clear ; wait 1.2s
Enter ; wait 1.8s        # TSO repaints READY *with a formatted input field*
```

`Clear` alone leaves an unformatted screen: `Transfer()` then fails with
`Cannot begin transfer: input field too small`. Do **not** call `Home()` or `EraseEOF()` after this —
`Home` moves the cursor into a short field and breaks transfers the same way.

### 4.3 TSO command with paging

```
String("<command>") ; Enter ; wait 2.5s
loop up to 60:
    capture screen
    drop blank lines, "READY", the "***" marker and the echoed command
    append the rest to the output
    if no line matches /^ *\*\*\* *$/ -> done
    Enter ; wait MVS_PAGE_DELAY
```

A TSO list writes one screenful, then `***`, and unlocks the keyboard **without a READY prompt**.

### 4.4 Download (IND$FILE GET)

```
ready()
Transfer(Direction=receive,"HostFile='<DS(MEM)>'",LocalFile=<path>,Mode=ascii,Cr=remove,Exist=replace)
```

### 4.5 Upload (IND$FILE PUT)

```
ready()
Transfer(Direction=send,"HostFile='<DS(MEM)>'",LocalFile=<path>,Mode=ascii,Cr=remove,Exist=replace)
```

**Two-phase variant** (default in the plugin):

```
1. ready(); PUT to <DS(TEMP)>          TEMP = "M" + 6 hex, always 7 chars (PDS members are 1-8)
2. GET <DS(TEMP)>; compare sha256 with the local file  -> mismatch: DELETE TEMP, fail
3. if the target exists:
     RENAME '<DS(MEM)>'  to '<DS(BAK)>'      BAK = "B" + 6 hex
4. RENAME '<DS(TEMP)>' to '<DS(MEM)>'       fail -> RENAME BAK back (rollback), DELETE TEMP
5. if a backup was made: DELETE '<DS(BAK)>'
```

Why the rotate step: **TSO `RENAME` refuses to overwrite**. `RENAME 'DS(A)' 'DS(B)'` where `B`
exists answers `MEMBER B ALREADY EXISTS` and does nothing (verified on TK4-). Dots are also illegal
in member names, so `MEM.NEW` is not an option.

Failure window: between steps 3 and 4 the member briefly exists only as `BAK`. A crash there leaves
`DS(BAK)` and a log entry; the next write of that member will recreate it normally, and the log
names the leftover backup so it can be deleted by hand.

### 4.6 Logoff (mandatory, on every exit path)

```
Attn                     # PA1: aborts a pending IND$FILE left by a failed transfer
Clear ; String("LOGOFF") ; Enter
sleep 0.3
verify: a "IEF126I <userid>" line in the host log whose TIMESTAMP >= the time of our logon
        (fallback, if the log says nothing: screen shows ENTER USERID / TK4 logo, 2 s)
retry the LOGOFF once if neither signal arrives
```

Verification details that matter:

- The 8038 `cgi-bin/tasks/syslog` page is a **rolling window**, not an append-only log: counting
  `IEF126I <user>` lines gives false negatives (old lines scroll out) and the page can be served
  stale. Compare **times**, not counts, and cache-bust the URL (`?ts=...`).
- The screen is a poor signal: after LOGOFF the terminal can sit blank for seconds while MVS
  finishes the logout. Use it only as a fallback.
- Add an optional `Attn` + `Clear` retry; never `kill -9` the emulator while logged on — that is
  what strands a userid in `IKT108I … WAITING FOR RECONNECT` (only an IPL clears it).

### 4.8 Waiting: no fixed sleeps

Every wait is either the emulator's own `Wait(n,Unlock)` (host released the keyboard) or a 50 ms
screen poll with a cap. Fixed `sleep`s are the difference between 14–23 s and ~2 s per command.
`MVS_PAGE_DELAY` exists as an opt-in settle time after paging and defaults to unset.

### 4.7 Action syntax rules (x3270 family)

| Rule | Evidence |
|---|---|
| Action parameters with spaces/parens must be double-quoted | `String("LISTC ENT('HERC01') ALL")` |
| `Transfer()` option names are case-sensitive (`Direction`, `HostFile`, `LocalFile`, `Mode`) | lowercase → `Missing 'LocalFile' option` |
| Any `option=value` containing parentheses must be quoted **as a whole** | `"HostFile=DS(MEM)"`; quoting only the value fails |
| The host dataset name needs TSO quotes inside | `"HostFile='DS(MEM)'"`, else IND$FILE never starts (`Transfer did not start within 30s`) |
| PDS member names are 1–8 chars, **no dots** | `HELLO.M0TMP` → transfer never starts |
| `Receive` needs `Exist=replace` when the local file already exists | else `Transfer(): File exists` |
| After a timed-out transfer the session is mid-DDM; `Attn` then `Clear` before `LOGOFF` | else the device stays attached and the userid is stranded |

## 4.9 Hash convention

Every hash in this interface (manifest, `hash`, `--expect-hash`, the plugin's conflict guard)
is the **sha256 of the canonical text**: CRLF and lone CR are converted to LF, **trailing
spaces are dropped from every line**, and the content ends with a trailing LF.

That is why the two implementations agree although the bash side sees LF files only: s3270 on
Windows can write CRLF into the downloaded file, and an editor may write it back, but the
upload itself strips CR (`Cr=remove`), so the host content is identical. Trailing blanks are
also not significant on MVS fixed-length records: IND$FILE GET drops the blank padding, so a
local line ending in spaces would otherwise verify differently right after upload. Hashing raw
bytes on one platform and normalised bytes on the other turned a good two-phase write into
"uploaded copy does not match" (v0.7.2); the same happened with trailing spaces (v0.19.2).

## 4.10 Progress events and cancellation

A client that wants to show what is happening sets `MVS_PROGRESS=1`; the CLI then writes
progress lines to **stderr**, one per line:

```
#session connect 192.168.1.142:3271
#logon HERC01
#dataset 1/1 HERC01.PRACTICE.JCL
#tso LISTDS 'HERC01.PRACTICE.JCL' MEMBERS
#file 1/3 HERC01.PRACTICE.JCL/FIRST
#get HERC01.PRACTICE.JCL(FIRST)
#logoff HERC01
```

Rule: **a line starting with `#` is a progress event** (`#<event> <text>`); every other stderr
line is a warning or an error and must be shown as such. Events are additive — adding
`#progress 12 42` later breaks nothing.

Cancellation is a file, not a signal: the client sets `MVS_CANCEL_FILE=<path>` and creates that
file to ask for a stop. Bulk commands (export, sync, upload) check it **between two items**,
never during a transfer, so:

- the current item finishes or is cleanly abandoned before anything else starts,
- the session is still logged off (the normal exit path runs),
- the exit code is `130`, and already-finished items stay recorded in the manifest.

`sudo kill`/SIGTERM also works on Unix (the trap logs off), but the file is what works on both
platforms and cannot leave a half-written member.

## 5. JSON output schemas

```jsonc
// list
[ { "kind": "NONVSAM", "name": "HERC01.PRACTICE.JCL" } ]

// members
[ { "kind": "MEMBER", "name": "HELLO" } ]

// info
{ "name": "HERC01.PRACTICE.JCL", "recfm": "FB", "lrecl": "80",
  "blksize": "3120", "dsorg": "PO", "volser": "MVSCAT" }

// export
{ "mask": "HERC01.*.JCL", "root": "mvs", "got": 3, "same": 1, "skipped": 1, "failed": 0,
  "manifest": "mvs/.mvs-mirror.json" }

// export --list  (detail for a picker; one session, no transfers)
{ "mask": "HERC01.*.JCL", "datasets": [
  { "name": "HERC01.PRACTICE.JCL", "kind": "PO", "recfm": "FB",
    "skipped": false, "members": ["HELLO", "LIST"] } ] }

// status
{ "clean": 5, "modified": 1, "missing": 0, "new": 1,
  "files": [ { "state": "modified", "id": "HERC01.PRACTICE.JCL/HELLO" } ] }

// which
{ "id": "HERC01.PRACTICE.JCL/HELLO", "ds": "HERC01.PRACTICE.JCL",
  "member": "HELLO", "kind": "MEM", "tracked": true }

// put / sync
{ "put": "HERC01.PRACTICE.JCL/HELLO", "from": "/p/mvs/.../HELLO", "bytes": 729,
  "sha256": "…", "mode": "two-phase" }
{ "pushed": 2, "failed": 0, "conflicts": 0 }

// write / delete / health
{ "written": "DS(MEM)", "from": "/path", "bytes": 729 }
{ "deleted": "DS(MEM)" }
{ "host": "192.168.1.142", "port": 3270, "user": "HERC01", "model": 4, "status": "ok", "ms": 13000 }
```

Values are strings where the host reports strings (LRECL/BLKSIZE arrive as text). Consumers must not
assume numeric types for DCB fields.

## 6. Parser rules (from the captured fixtures)

```
dataset      ^ *(NONVSAM|ALIAS|CLUSTER|GDG|PATH) +-+ +(\S+) *$
attrs        line after /--RECFM-LRECL-BLKSIZE-DSORG/:  FB    80    3120    PO
volume       first non-blank line after /--VOLUMES--/
members      lines after /--MEMBERS--/ matching ^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$
```

Do **not** parse `LISTC … ALL` detail blocks: fields wrap past column 80 (`FSEQN---------` /
`---------0` on the next line). Use the compact form for names and `LISTDS` for attributes.

Also: `LISTC ENT('HERC01') ALL` is a trap — `HERC01` is an **alias** in `SYS1.VMASTCAT`, so the
report stops at the alias and lists no datasets. Use `LISTC LEVEL('HERC01')`.

## 7. Windows implementation plan (later)

The interface above is deliberately transport-neutral. Two viable backends:

### 7.0 Already implemented: PowerShell + s3270/wc3270

Status (v0.7.0): **full parity** - every command in this document, including the mirror
(`export`, `status`, `sync`, `put`, `which`, `forget`), `recover`, the ISPF-aware
logon/logoff and the logon route. The mirror file format is shared, so a project mirrored
with the bash CLI can be pushed from Windows and the other way round.

`bin/mvs.ps1` + `lib/mvs3270-core.ps1` implement this whole specification for Windows PowerShell 5.1:
same commands, same JSON, same sequences as §4, launched by the plugin with
`powershell.exe -NoProfile -ExecutionPolicy Bypass -File bin/mvs.ps1`. It has not yet been executed
against a host; `docs/WINDOWS.md` §5 is the acceptance checklist.

### 7.1 wc3270 / s3270 for Windows — recommended first

- The Windows build of suite3270 ships `wc3270.exe`, `s3270.exe` and `x3270if.exe`, and they speak
  the **identical** script protocol and action set.
- Port = re-implement the CLI driver in PowerShell or C#: same action strings, same waits, same
  parsing. Everything in §4 applies verbatim.
- Watch for: `Mode=ascii` line endings (`Cr=remove` still right), the `-scriptport` syntax, and
  console code page for EBCDIC translation (`-charset bracket`).

### 7.2 IBM Personal Communications (PCOMM) — second backend

Needs verification on a real Windows/PCOMM box; the shape is known but the exact API must be pinned
down there:

- Emulator control: PCOMM's COM automation objects (`PCOMM.autECLPS` for the presentation space,
  `autECLOIA` for keyboard-lock state, `autECLConnList` for sessions). Rough equivalence:
  - `String(cmd)` → `autECLPS.SendKeys(cmd)`
  - `Enter` → `autECLPS.SendKeys("[enter]")`
  - `Clear` → `autECLPS.SendKeys("[clear]")`
  - `Attn` → `[attn]` / `ATTN` key
  - screen scrape → `autECLPS.GetText()` with row/col bounds (PCOMM exposes the same 24/43x80 plane)
  - keyboard lock → `autECLOIA.WaitForInputReady(timeout)`
- File transfer: PCOMM does IND$FILE through its own transfer engine, not through `SendKeys`.
  Two candidate routes: (a) the PCOMM file-transfer API/utility if present on the machine,
  (b) drive the transfer dialog with `SendKeys` and poll the OIA. Verify before designing further;
  this is the one genuine unknown in the Windows path.
- Differences that will bite: PCOMM's presentation space is 24x80 unless the session model is
  changed; `***` paging behaviour is the same MVS behaviour but the key that pages is the session's
  own Enter; and error text comes back as OIA messages rather than the emulator's `Transfer(): …`
  strings, so error mapping must be rewritten.

### 7.3 Contract a backend must satisfy

| Capability | Requirement |
|---|---|
| `connect` / `disconnect` | reach HOST:PORT with a 3270 terminal, model 4 by default |
| `login` | drive userid + password + the TK4- "TSO Applications" panel to READY |
| `ready` | produce a screen state where a TSO command can be typed and submitted |
| `command` | type a TSO command, submit, collect paged output |
| `get` / `put` | IND$FILE transfer of a PDS member as fixed 80-byte records, EBCDIC↔ASCII |
| `logout` | end the TSO session so the userid is immediately reusable |
| `console` (optional) | issue MVS console commands out of band |
| `submit` (optional) | submit a job deck without a TSO session |

Any backend that satisfies the table can back the same Neovim plugin, with the same commands and
JSON payloads.

## 7.4 Project mirror (implemented, bash)

`export`, `status`, `which`, `put` and `sync` live in `lib/mirror.sh`; the PowerShell
implementation is a straight port of the same commands (same JSON, same manifest). Bulk
commands open one session and loop inside it — see `docs/MIRROR.md`.

## 8. Known gaps (by design, for now)

- No persistent/worker session — every command pays a full logon.
- No write-safety: `write` replaces unconditionally. The plugin will add a hash guard and a
  two-phase write (`DS(MEM.NEW)` + `RENAME`), per `../ARCHITECTURE.md`.
- No spool reading (`QUEUE`/`OUTPUT`) and no `submit`-via-TSO; only the card reader path.
- Sequence numbers in columns 73–80 are passed through untouched (`keep` policy).
