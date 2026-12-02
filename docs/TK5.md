# TK5 / ISPF notes

TK5 (and any system whose logon proc ends in ISPF, e.g. `PROC ISPLOGON`) behaves
differently from TK4 in three ways that the CLI has to know about. All three are handled
since v0.5.0; this page records why the code looks the way it does.

## 1. Logon lands in ISPF, not on a READY prompt

```
USERID   : HERC01
 Option  ===>                                      PANEL    : ISP@PRIM
 S  SDSF      ...
 X  EXIT      Terminate ISPF using log and list defaults
```

`mvs_login` therefore hands off to `_reach_ready`, which walks panels instead of pressing
Enter blindly:

| screen | action |
|---|---|
| `READY` | done |
| ISPF primary / `PANEL : ISP…` | `PF(3)` - leaves ISPF and lands on READY |
| TK4 `TSO Applications` menu | `PF(3)` |
| a `***` paging marker (welcome, broadcast, fortune cookie) | Enter |
| anything else | Enter, but three identical screens in a row is an error |

## 2. LOGOFF from ISPF strands the userid

Typing `LOGOFF` into an ISPF panel puts it in the **Option** field ("INVALID OPTION
SELECTED") and logs nothing off. Close the connection after that and TSO waits for the
terminal forever:

```
IKT108I HERC01 RECEIVE ERROR,...,WAITING FOR RECONNECT CUU0C0
IKJ606I TSOLOGON REJECTED. USERID, HERC01,IN USE
```

So `mvs_logoff` leaves ISPF first (`PF(3)` until READY) and only then sends `LOGOFF`.
The old failure mode was silent: the run reported success and the userid was dead until
the next TSO restart.

## 3. A stranded userid cannot be cancelled from JES2

```
$C TSU=5   -> $HASP000 HERC01   NON-CANCELABLE
```

The only way back is to stop and restart TCAS:

```
mvs recover
```

which drives the Hercules HTTP console:

```
/P TSO      -> IKT010D  n USERS ACTIVE, REPLY 'SIC' OR 'FSTOP'
/R nn,SIC   -> sessions ended (may ask again: IKT012D - reply 'U')
/S TSO      -> IKT007I TCAS ACCEPTING LOGONS
```

`recover` needs the HTTP console (`http` in `.mvs3270`); it ends **all** TSO sessions on
the system, so it is a last resort, not part of the normal flow.

## Ports

TK5 commonly serves TN3270 on **3271** and the Hercules console on **8039**:

```ini
host = 192.168.1.142
port = 3271
http = 8039
```

## Binary "text" members

TK5's ISPF profile PDS (`HERC01.ISP.PROF`) is `RECFM=FB` but holds NULs and high-bit
bytes. An ASCII IND$FILE transfer mangles it, which showed up as a failed two-phase
verify ("uploaded copy does not match"). The mirror now decides on content: NUL bytes or
more than ~2% non-printable characters means "binary", so those members are recorded as
skipped and never uploaded. The same check refuses to overwrite a binary host copy.

## Verified on TK5 (Hercules 4.9.1.0, MVS 3.8j, SYSTEMID TK5R)

| operation | result |
|---|---|
| `health` | ok, ~2 s |
| `list`, `info`, `members` | ok |
| `read` (IND$FILE GET) | ok |
| `write --two-phase` | ok, content identical after the round trip |
| `put`, `sync`, conflict exit 6 | ok |
| `export` (mask, 8 datasets / 11 members) | 6 files mirrored, 7 skipped (2 binary datasets, 5 profile members) |
| `:MvsExport`, `:MvsSync`, autosave `:w` | ok |
| `recover` | restarted TSO, logon worked afterwards |

## Running the test suite against it

```bash
MVS_HOST=192.168.1.142 MVS_PORT=3271 MVS_HTTP=8039 MVS_USER=HERC01 MVS_PASS=... \
  ./test/run-live.sh
```

`./test/run-offline.sh` needs no host at all (fake MVS host + fake CLI).
