# The login path: scripts and profiles

Connecting to a system does not always land on a TSO logon panel. Some systems show a **VTAM/USS
general logon screen** first, where you have to start TSO yourself:

```
LOGON APPLID(TSOX)
```

and only then appear the usual panels. Others show USERID and PASSWORD side by side on one
panel, so the cursor has to be moved between fields.

The built-in flow (`userid`, `password`, then walk to READY) covers the plain case. A **login
script** replaces it entirely when the path is different.

## Config keys (`.mvs3270`)

```ini
# a script file, relative to the project file (or absolute)
login_script = .mvs-login

# or a built-in profile, when there is no script: tk4 | tk5 | vtam_applid | none
login_profile = vtam_applid

applid        = TSOX        # ${APPLID}
login_timeout = 10000       # ms a single wait: step may take
```

`login_script` wins over `login_profile`; with neither, the built-in flow runs. Env equivalents:
`MVS_LOGIN_SCRIPT`, `MVS_LOGIN_PROFILE`, `MVS_APPLID`, `MVS_LOGIN_TIMEOUT`.

## Script format

One action per line. The text after the **first `:`** is the argument, so
`type:LOGON APPLID(TSOX)` needs no quoting. `#` starts a comment, blank lines are ignored.

| action | meaning |
|---|---|
| `wait:<regex>` / `wait:<regex>:<ms>` | wait until the screen matches (default `login_timeout`) |
| `wait:<ms>` / `sleep:<ms>` | plain pause |
| `type:<text>` | type into the current field |
| `field:<row>,<col>:<text>` | put the cursor there, then type |
| `enter` | Enter |
| `pf1` … `pf24` | a PF key |
| `pa1` / `attn`, `pa2` | attention keys (PA1 aborts a pending transfer) |
| `clear` | Clear |
| `tab`, `backtab` | move between fields |

Substitutions: `${USER}` / `${USERID}`, `${PASS}` / `${PASSWORD}`, `${APPLID}`, `${HOST}`.

## Example: VTAM screen, TSO started with an APPLID

```
wait:VTAM|Logon ===>|USS
type:LOGON APPLID(${APPLID})
enter
wait:IKJ56700A|ENTER USERID
type:${USER}
enter
wait:PASSWORD
type:${PASS}
enter
wait:READY|ISPF|TSO Applications|BROADCAST
```

## Example: USERID and PASSWORD on one panel

```
wait:TSO/E LOGON ===>
type:${USER}
tab
type:${PASS}
enter
wait:READY|ISPF
```

If the cursor does not move where you expect, use positions instead:

```
field:4,16:${USER}
field:5,16:${PASS}
enter
```

## Behaviour worth knowing

- **The script runs right after the terminal connects** — before anything else. It is skipped in
  attach mode, where a session is already logged on.
- **Only the unusual part is needed.** If the script does not end at `ready_pattern`, the built-in
  walk continues from wherever it is (PF3 out of ISPF, Enter through broadcasts), so a script that
  stops after `wait:ISPF` still works.
- **A failing step stops the logon** with the step number and the pattern it waited for:
  `login script step 3: nothing matched /PASSWORD/ within 10000ms`, plus the final screen in
  `mvs log` / `:MvsMessages`. That is far more useful than "did not reach TSO READY".
- **`${PASS}` marks the session as logged on.** If a later step fails, the session is still logged
  off, so the userid cannot be stranded.
- **Profiles** are the scripts above with the credential steps included: `tk4`/`tk5` (plain TSO
  logon) and `vtam_applid` (the VTAM screen plus `LOGON APPLID(${APPLID})`). A profile is only a
  starting point; copy one into `.mvs-login` and adapt it.
- `:MvsConfig` shows which script/profile is in effect.

## Writing one for a new system

1. Set `login_timeout` to something generous (e.g. `20000`) while experimenting.
2. Start with just `wait:` steps and the keys you press by hand; run `mvs health` after each
   change — the failure message tells you which step did not match and the screen at that moment
   is in `mvs log`.
3. Once the logon works, `mvs export`/`upload` will use the same script.
