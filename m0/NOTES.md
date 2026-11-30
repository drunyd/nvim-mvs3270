# M0 findings — driving TK4- from s3270

Live notes from proving the plugin's transport assumptions against `192.168.1.142`.

## M0 RESULT: the pipeline is proven

`./spike.sh roundtrip` completes end to end against TK4-:

```
download HERC01.PRACTICE.JCL(HELLO)  -> 9 lines, all 80 bytes, cols 73-80 = 00010000..00090000
upload   HERC01.PRACTICE.JCL(M0TMP)  -> IND$FILE PUT ok
download it back                     -> ROUND TRIP BYTE-IDENTICAL (cmp)
delete   HERC01.PRACTICE.JCL(M0TMP)  -> "MEMBER M0TMP DELETED"
LOGOFF                               -> IEF126I HERC01 LOGGED OFF, $HASP250 PURGED
```

Two final gotchas found on the way:

- **PDS member names cannot contain a dot.** `HELLO.M0TMP` is invalid; IND$FILE silently never
  starts and x3270 reports `Transfer did not start within 30s`. Use `M0TMP`.
- **Never `Home()`/`EraseEOF()` before a transfer.** They move the cursor into a short field and
  Transfer fails with `Cannot begin transfer: input field too small`. The correct preparation is
  exactly `Clear` (blank screen) then `Enter` (TSO repaints READY *with a field*), nothing else.

## Paging: verified mechanics

A TSO listing writes one screenful, then a continuation marker on the last line and **unlocks the
keyboard without a READY prompt**. Each `Enter()` delivers the next page; the final page ends with
`READY` and no marker.

```
page 1:  ... IEBPTPCH / IEBUPDTE / ***
page 2:  IEFBR14 / IEHINITT / IEHLIST / ... / ***
page 3:  SPZAP003 / TAPEMAP / TESTALG / ... / ZAPDSCB / READY     <- done
```

Implementation (`page_loop()` in `spike.sh`): loop up to N pages, append the screen minus blanks,
the `READY` line, the `***` line and the command echo, press `Enter()` while a marker is present,
and stop when it disappears. Measured: `LISTDS 'SYS2.JCLLIB' MEMBERS` = 3 pages, 91 members.

## Listing commands that actually work

| Command | Result |
|---|---|
| `LISTC ENT('HERC01') ALL` | matches the **alias** `HERC01` in `SYS1.VMASTCAT` and stops — 6 lines, useless |
| `LISTC LEVEL('HERC01')` | **compact**: one `NONVSAM ------- NAME` + one `IN-CAT` line per dataset (2 lines each) |
| `LISTC LEVEL('HERC01') ALL` | full detail, ~9 lines/dataset, and detail lines **wrap past column 80** (`FSEQN---------` / `---------0`) |
| `LISTC ENT('HERC01.PRACTICE.JCL') ALL` | one dataset's detail block |
| `LISTDS 'DS'` | `--RECFM-LRECL-BLKSIZE-DSORG` block + `--VOLUMES--` |
| `LISTDS 'DS' MEMBERS` | attribute block, then `--MEMBERS--` list, paged |

Parser rules derived from the fixtures:

- dataset line: `^ *(NONVSAM|ALIAS|CLUSTER|GDG|PATH) +-+ +(\S+) *$`
- `LISTDS` attributes: `FB    80    3120    PO` under `--RECFM-LRECL-BLKSIZE-DSORG`, volume under
  `--VOLUMES--`
- member list: lines between `--MEMBERS--` and the end marker, each `^ *[A-Z$#@][A-Z0-9$#@]{0,7} *$`
- **do not** try to parse `ALL` detail output: it wraps mid-field

Cost model for the picker: one paged `LISTC LEVEL()` for names (~2 lines/dataset), one `LISTDS` per
dataset only when DCB attributes or members are actually needed.

Real values captured: `HERC01.PRACTICE.JCL` = `RECFM FB, LRECL 80, BLKSIZE 3120, DSORG PO`, volume
**MVSCAT** (not MVSRES); `SYS2.JCLLIB` = `FB 80 19040 PO` on `MVSRES`.

## What works

- `s3270 -scriptport 4000 192.168.1.142 3270` + `x3270if` (with `X3270PORT=4000`) is a clean
  control channel: `ascii`, `String(...)`, `Enter`, `Clear`, `Home`, `EraseEOF`, `PF(n)`, `Quit`,
  and `Transfer(...)` all behave.
- Logon sequence to the TK4- menu:
  1. connect → Hercules logo (first connection on a device) or the logon panel
  2. `Clear` → logon panel (`IKJ56700A ENTER USERID`)
  3. `String(USERID)` + `Enter` → `ENTER CURRENT PASSWORD FOR <user>-`
  4. `String(password)` + `Enter` → "Welcome to TSO" banner, fortune cookie
  5. press `Enter` through those panels until the screen contains **`TSO Applications`**
- The TSO Applications panel **pre-fills `Option ===> 1`**. Pressing `Enter` on it launches RFE.
  So: detect the menu by its title and never press Enter there.
- `PF3` is not an action; the syntax is **`PF(3)`**. `PF3` returns an error (and killed the session
  in the first attempt).
- Exiting to READY = `PF(3)` once, from the menu.

## The orphan-session trap (important for the plugin)

`Quit`ting s3270 without logging off does **not** end the TSO session. The host logs:

```
IKT108I HERC01   RECEIVE ERROR,...,WAITING FOR RECONNECT CUU0C0
IKJ606I TSOLOGON REJECTED. USERID, HERC01,IN USE
```

and the userid stays unusable. Reconnecting does not resume it (Hercules hands out a fresh
device); the pending session keeps the userid. Consequences for design:

- The plugin **must** log off on every exit path (trap on error, on `VimLeave`, on session stop).
- The worker model (persistent session) is not just faster, it is *safer*: the session never
  detaches mid-flight.
- Ephemeral mode must be implemented as "logon → work → **LOGOFF** → quit", never as "quit".

## IND$FILE via the Transfer() action — the details that matter

Found the hard way, all reproducible:

1. **Option names are case-sensitive** (`Direction`, `HostFile`, `LocalFile`, `Mode`); lowercase gives
   `Transfer(): Missing 'LocalFile' option`.
2. **Any `option=value` containing parentheses must be quoted as a whole**:
   `"HostFile=HERC01.PRACTICE.JCL(HELLO)"`. Quoting only the value
   (`HostFile="..."`) still fails with `Missing 'LocalFile' option` — the parser splits at `(`.
3. **The host dataset must be quoted for TSO**: `"HostFile='HERC01.PRACTICE.JCL(HELLO)'"`, otherwise
   TSO prefixes the userid and IND$FILE quietly fails to start
   (`Transfer did not start within 30s`).
4. **`Clear` alone leaves an unformatted screen.** TSO does not repaint READY, so the cursor sits in no
   field at all and Transfer answers `Cannot begin transfer: input field too small`. The fix is
   `Clear` then `Enter`: TSO paints a fresh READY with a real input field.
5. **A timed-out transfer holds the session.** The screen goes blank while IND$FILE waits for the
   workstation half of the DDM protocol. Send `Attn` (PA1) to abort, then `Clear`, then `LOGOFF` —
   otherwise the client dies mid-transfer and the terminal device stays attached:
   `HHC01029E Connection rejected, no available 3270 device in the CUU0C1 group`, with the userid
   stranded in `IKT108I ... WAITING FOR RECONNECT`. Only an IPL clears that.
6. TK4- **does** have IND$FILE: `Free File Transfer Program, version 1.1.1, Compiled: Jan 10 2006`
   (Mike Rayborn). Usage: `IND$FILE {GET|PUT} 'dataset.name' options`.

## Console control channel on 8038 (bonus discovery)

The Hercules HTTP console at `:8038` forwards commands to the **MVS console** when prefixed with
`/`:

```sh
curl -s -X POST --data-urlencode 'command=/d a,l' http://192.168.1.142:8038/cgi-bin/tasks/syslog
```

Observed working: `/d a,l`, `/d net,id=cuu0c0,e`, `/cancel herc01`, `/$du`, `/$da`, `/v net,...`.
Without the `/` prefix the same channel is a Hercules command line (`ipl`, `quit`, `attach`, ...).

This is a second, non-screen-scraping channel and a candidate backend capability
(`caps.console`): console commands, JES2 queries, shutdown, IPL. Worth designing in.

## Cancel attempts that do NOT work (recorded so we stop retrying)

| Attempt | Result |
|---|---|
| `/cancel herc01` (MVS CANCEL) | `IEE341I HERC01 NOT ACTIVE` (yet logon says IN USE) |
| `/$c herc01`, `/$c 13`, `/$p herc01` | `$HASP000 ... INVALID OPERAND` |
| `/$du` | works: printer/punch/line device display |
| `/$da` | `NO ACTIVE JOBS` (TSUs are not "active jobs") |
| `/v net,inact,id=cuu0c0,f` | `IST600I VARY FAILED ... INVALID NODE` |
| `/v net,inact,id=tso0003,f` | same |

`/d net,id=cuu0c0,e` reports `DEVICE TYPE= 3277, ALLOC TO= TSO0003`, and `/d a,l` shows
`TSO TSO STEP1 ... 00003 ACTIVE 00040 MAX VTAM TSO USERS` — so the sessions exist in the TSO
subtask, and VTAM refuses to vary the terminal that holds them.

**Recovery that works:** an IPL (`ipl 148` from the 8038 console, or a Hercules restart on the
box). The practical lesson is to never leave a session behind.

### Cause #2 of stranded sessions: paged output has no READY prompt

The first "always log off" fix gated the logoff on `scrn | grep READY`. `LISTDS ... MEMBERS` on a
big library pages, and the last page ends with a `***` continuation marker and **no READY prompt**.
So the guard skipped the logoff and HERC02 (and later HERC01) were stranded again.

Fix (in `spike.sh`): `logoff()` never gates on READY. It presses PF(3) twice if a full-screen
application is up, then `Clear` (which also cancels a paged listing), then
`Home`+`EraseEOF`+`String("LOGOFF")`+`Enter`, verifies the logon panel, and retries once.

Corollary for the plugin: "are we at READY?" cannot be answered by looking for the word READY.
The reliable test is `Clear` → wait for READY, i.e. *force* a known state before every command and
before every logoff.

### M0 incident: `Z NET,QUICK` halted VTAM (do not repeat)

While probing for a way to clear an orphaned TSO session I ran `Z NET,QUICK` through the 8038
console. That is a VTAM **halt**, not a query. Result:

```
IST672I ATTEMPT TO ABANDON ANSWER MODE ON ID= N11LA FAILED
IST141I NODE N11 NOW DORMANT
IEF404I TSO - ENDED            <- TSO subtask gone
00000 TIME SHARING USERS
```

and VTAM would not restart because applications were still up:

```
STC 101 IST127I SNASOL STILL ACTIVE- VTAM TERMINATION WAITING
STC 101 IST127I JRP    STILL ACTIVE- VTAM TERMINATION WAITING
IKT003D TCAS UNABLE TO ACCEPT LOGONS, REASON CODE=0082 REPLY 'RETRY' OR 'TERM'
```

`Z NET,START` is not valid here (`IST039I HALT FAILED- UNIDENTIFIABLE KEYWORD`), `S NET` just ends
the NET task, and `S TSO` starts TSO into a state where it cannot accept logons. Only a re-IPL (or
a Hercules restart) restored service.

Rules for this project:

- Never run `Z` / `HALT` / `FORCE` / `CANCEL` style commands against VTAM while probing. Cancel
  attempts stay at `D`/`DISPLAY` level.
- Confirm the effect of an operator command before sending it; `/d net,id=...` is a display, `/z` is
  a halt.
- The recovery path for a wedged VTAM is an IPL, which also clears all orphaned TSO sessions.

## Environment facts confirmed

- Device assigned to our connections: `CUU0C0` (VTAM type 3277), i.e. TK4- exposes a single
  visible 3270 terminal address; extra connections appear as `0:00C0`, `0:00C1`, ... on the
  Hercules side.
- `RAKF0004 INVALID ATTEMPT TO ACCESS SYSTEM: USER:HERC04` — HERC04's password was rejected, so the
  TK4- default passwords have been changed on this box for the regular users (or RAKF differs).
  HERC01 and HERC02's passwords both accepted earlier.
- JES2 spool and TSO activity are readable from the syslog frame:
  `http://192.168.1.142:8038/cgi-bin/tasks/syslog` (strip NULs before grepping).

## Next actions

1. Free `HERC01`/`HERC02` (restart MVS, or wait out the TSO sessions).
2. Re-run `spike.sh` with the fixed flow (it always logs off now).
3. Then: `LISTC` parsing, `LISTDS ... MEMBERS`, and the IND$FILE round trip.

## Cost breakdown: why an ephemeral CLI costs 8-23 s

Two measurement scripts are kept here: `timing-sleeps.sh` (how `bin/mvs` behaves today: fixed
sleeps as safety margins) and `timing-eventdriven.sh` (same steps, but every wait is a 50 ms screen
poll, no fixed sleeps). Measured against TK4- as HERC01:

| step | fixed sleeps | event-driven |
|---|---|---|
| emulator spawn + connect | 0.27 s | 0.27 s |
| logon panel → userid → password | 6.22 s | 0.10 s |
| password → TSO Applications menu | 4.05 s | 0.82 s |
| menu → READY (PF3) | 2.04 s | 0.10 s |
| **logon total** | **12.58 s** | **1.28 s** |
| `ready()` (Clear + Enter) | 3.04 s | 0.33 s |
| the actual work (`LISTC`) | 2.56 s | 0.08 s |
| LOGOFF | 5.28 s | 6.19 s |
| **whole operation** | **23.47 s** | **7.88 s** |

Conclusions:

- The work itself is milliseconds. Everything else is session lifecycle.
- Fixed sleeps are most of the difference (23 s vs 8 s) — a cheap win available *now*.
- `LOGOFF` is the largest single recurring cost (~6 s): MVS logout, spool close and job purge.
  In a worker session that cost is paid once, at teardown.
- Therefore: worker session ≈ logon(1.3) + logoff(6.2) + spawn(0.3) removed → ~1 s per operation.

## Fast path: fixed sleeps removed (measured)

`lib/session.sh` no longer sleeps; every wait is either the emulator's own `Wait(n,Unlock)` or a
50 ms screen poll, and LOGOFF is verified from the host log instead of by waiting for a screen.
End-to-end `bin/mvs` timings, three repetitions each:

| command | before | after |
|---|---|---|
| `health` | 14.5 s | **1.76 s** |
| `list` | 14.7 s | **2.0 s** |
| `members` (3 pages) | 14.7 s | **2.0 s** |
| `read` (member, 9 records) | ~14 s | **1.9 s** |

Breakdown of the remaining 2 s: logon 1.1-1.3 s (host round trips through welcome/fortune/menu),
`ready()` ~0.1 s, the work 0.07-0.1 s, LOGOFF ~0.5 s.

### Two traps found while doing this

- **Do not wait for a pattern that only exists later.** After the password the host shows the
  *welcome banner*, which matches neither `PASSWORD` nor `TSO Applications`, so a 10 s
  `_wait_pat` burnt 10 s on every logon. Correct: settle briefly (`Welcome|BROADCAST|IKJ`, 3 s cap)
  then `Enter` every 250 ms until the menu appears.
- **The 8038 syslog page is a rolling window, not a log.** Counting `IEF126I <user>` lines is
  unreliable (old lines scroll out, so the count can stay the same even when a new logoff line
  arrived) and the page can be served stale. Verify by **timestamp**: remember the time at logon
  (`date +%H.%M.%S`) and require a `IEF126I <user>` line whose time is >= that. Screen-based
  detection (`ENTER USERID` / Hercules logo) is only a fallback — after LOGOFF the screen may sit
  blank for seconds while MVS finishes the logout.

## TSO RENAME cannot overwrite a member

```
RENAME 'HERC01.PRACTICE.JCL(M515787)' 'HERC01.PRACTICE.JCL(HELLO)'
  MEMBER HELLO ALREADY EXISTS
```

So a two-phase write cannot simply rename the temp member over the target. The working sequence
(implemented in `bin/mvs write --two-phase`) is: upload to `M<n>` → verify bytes → `RENAME target`
→ `B<n>` → `RENAME M<n>` → target → `DELETE B<n>`, with a rollback rename if the middle step fails.

Member-name constraints that forced those names: 1–8 characters, **no dots**.

## LISTC wildcard rules (measured)

| form | result |
|---|---|
| `LISTC ENT('HERC01.*.JCL')` | works — `*` as a whole qualifier |
| `LISTC ENT('HERC01.*')` | works, but `*` = **one** qualifier, so only 2-qualifier names (`HERC01.CMDPROC`) |
| `LISTC ENT('HERC01.CMD*')` | `INVALID DATA SET NAME, 'HERC01.CMD*'` |
| `LISTC ENT('HERC01.?MDPROC')` | invalid |
| `LISTC ENT('*')` | `INVALID 'ENTRIES' NAME - '*'` |
| `LISTC LEVEL('HERC01.*')` | `HERC01.* INVALID USE OF *` |

So masks like `HERC01.CMD*` or `HERC01.*.J*` cannot be given to TSO. The CLI lists everything under
the literal prefix (`LISTC LEVEL`) and filters locally with a glob — which also gives `*` the more
useful "any run of characters, dots included" meaning.

## Clearing a wedged TSO userid without an IPL (found the hard way)

Symptoms: `IKJ606I ... IN USE`, `IKJ605I TSOLOGON TERMINATED. TOO MANY ATTEMPTS`, `IKT108I ...
WAITING FOR RECONNECT`, and a terminal that answers `INPUT NOT RECOGNIZED` instead of showing the
logon panel.

Recovery from the MVS console (the 8038 channel takes `/`-prefixed commands):

```
/p tso        -> "IKT012D TCAS TERMINATION IN PROGRESS - SPECIFY 'U' OR 'DUMP'" (reply /r 00,u)
/s tso        -> "IKT007I TCAS ACCEPTING LOGONS", "IKT005I TCAS IS INITIALIZED"
```

That drops every TSO session and resets the attempt counters; no IPL, no JES2/VTAM impact. Verified:
after `P TSO` + `S TSO`, a logon that had been failing with `IKJ605I` succeeded in ~1 s.

Also: the Hercules syslog CGI returns only the last ~22 lines by default. Post `msgcount=400` to see
more — that is how the CLI now checks for logon failures.
