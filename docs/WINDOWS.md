# Windows: PowerShell + s3270 + Neovim

The plugin itself is platform-neutral. Everything that touches the mainframe lives in a
**helper CLI** that owns the emulator session:

| Platform | CLI | Emulator family |
|---|---|---|
| Linux / macOS | `bin/mvs` (bash) + `lib/session.sh` | `s3270` (suite3270) |
| Windows | `bin/mvs.ps1` (PowerShell) + `lib/mvs3270-core.ps1` | `s3270.exe` / `wc3270.exe` (suite3270 Windows build) |

Both implement the same command surface and the same JSON, as specified in
[`CLI.md`](CLI.md). The plugin picks the right one automatically (`cli_kind = auto`): on Windows it
runs `powershell.exe -NoProfile -ExecutionPolicy Bypass -File <plugin>/bin/mvs.ps1`.

## 1. Install the pieces

1. **Neovim for Windows** (0.10+): `winget install Neovim.Neovim`.
2. **s3270 for Windows** — the suite3270 Windows build contains `s3270.exe`, `wc3270.exe`,
   `x3270if.exe`. Download from <https://x3270.bgp.nu/download.html> (the `suite3270-*-win64-*.zip`),
   unpack somewhere permanent, e.g. `C:\tools\suite3270\`, and add that directory to `PATH` so that
   `s3270.exe` is found. Verify in PowerShell:
   ```powershell
   s3270 -v
   ```
   `wc3270.exe` also works — set `emulator = wc3270` (or the full path) and the CLI will launch it
   with `-scriptport`, exactly like `s3270`.
3. **The plugin** — with lazy.nvim:
   ```lua
   { "drunyd/nvim-mvs3270", version = "^0.3", main = "mvs3270",
     cmd = { "MvsList", "MvsEdit", "MvsWrite", "MvsDiff", "MvsMessages", "MvsInfo",
             "MvsDelete", "MvsTso", "MvsSubmit", "MvsConsole", "MvsConfig", "MvsReload",
             "MvsHealth" },
     opts = {} }
   ```

## 2. Per-project configuration

Same `.mvs3270` file as on Linux (put it in the project folder, gitignore it — it may hold the
password):

```ini
host       = 192.168.1.142
user       = HERC01
pass       = secret          # or pass_env = MVS_PASS, or pass_cmd
mask       = HERC01.*.JCL
mode       = worker          # or attach (borrow a session you already have open)
emulator   = s3270           # or wc3270 / C:\tools\suite3270\wc3270.exe
cli_kind   = powershell      # only needed to force it; auto-detects on Windows
```

`:MvsConfig` shows the resolved CLI (`powershell ...\bin\mvs.ps1`), the emulator name and the
project file that was used.

## 3. Attach mode on Windows

MVS allows one TSO session per userid. If you keep a `wc3270`/`s3270` window logged on, either log it
off before using the plugin, or borrow it:

```powershell
wc3270 -scriptport 4000 192.168.1.142 3270
```

```ini
mode = attach
attach_port = 4000
```

No password is used in attach mode, the plugin never logs off and never quits your emulator, and it
leaves a fresh `READY` when done. Operations happen *inside that window*, so the screen jumps while
listings and transfers run.

## 4. What is verified where

| | bash CLI | PowerShell CLI |
|---|---|---|
| developed + exercised against a live TK4- host | yes (test suites in `test/`) | **yes** — run with portable `pwsh` 7 on Linux (all commands, transfers, hashes, exit codes) |
| run on Windows itself (PowerShell 5.1, `s3270.exe` hidden) | n/a | **no** — that is what §5 is for |
| logon/logoff sequence, paging, IND$FILE get/put, two-phase write, backups, conflict guard, diagnostics | yes | implemented identically, needs the first run |

The PowerShell script is deliberately written for **Windows PowerShell 5.1** (no `??`, no ternary
operator, `ConvertTo-Json` instead of 7-only helpers), so it runs with the `powershell.exe` that ships
with Windows.

## 4.5 If Hercules runs on the same Windows box

Then the host is local — use `host = 127.0.0.1` (and the HTTP console is `127.0.0.1:8038`):

```ini
host = 127.0.0.1
user = HERC01
pass = …
```

`s3270.exe` connecting to `127.0.0.1:3270` is a local TCP hop, so there is no network dependency at
all; attach mode works the same way (`wc3270 -scriptport 4000 127.0.0.1 3270`).

## 5. First-run checklist on Windows

Run these from the repository folder so you see raw errors:

```powershell
# 1. emulator present and able to open a script port
s3270 -v

# 2. CLI reaches the host and logs on (prompts for the password if MVS_PASS is unset)
$env:MVS_PASS = 'secret'
.\bin\mvs.ps1 health          # expect: HERC01@host:3270 model 4: ok (2s, worker)

# 3. listing, read, write round trip
.\bin\mvs.ps1 list HERC01.*.JCL
.\bin\mvs.ps1 read 'HERC01.PRACTICE.JCL(HELLO)' hello.jcl
.\bin\mvs.ps1 write 'HERC01.PRACTICE.JCL(TEST1)' hello.jcl --two-phase --force
.\bin\mvs.ps1 read 'HERC01.PRACTICE.JCL(TEST1)' test1.out
fc.exe /b hello.jcl test1.out        # must be identical
.\bin\mvs.ps1 delete 'HERC01.PRACTICE.JCL(TEST1)'

# 4. diagnostics if anything fails
.\bin\mvs.ps1 log 40
```

Then, in Neovim: `:MvsHealth`, `:MvsList HERC01.*.JCL`, edit, `:w`.

## 5.5 3270-only connections

If the box is reachable only on 3270, add `http_check = off` to `.mvs3270` (or set
`$env:MVS_HTTP_CHECK='off'`). The CLI then does no HTTP at all: logoff is verified from the screen
(`Logon ===>` panel), console hints are skipped, and `console` reports that the console is
unreachable. Everything else — listings, transfers, two-phase writes, attach mode — is unaffected.

## 5.6 Antivirus quarantines a library file

Some scanners delete `lib/*.ps1` from a freshly cloned repo — the old name `session.ps1` is a classic
infostealer filename, so it gets matched by heuristics while `bin/mvs.ps1` survives. Consequences are
visible as `The term 'session.ps1' is not recognized` or `mvs.ps1: cannot find the session library`.

The library is therefore called **`lib/mvs3270-core.ps1`** (the old names are still accepted by the
loader). If a scanner still removes it after `git pull`:

```powershell
# what was quarantined?
Get-MpThreatDetection | Sort-Object InitialDetectionTime -Descending | Select-Object -First 5 InitialDetectionTime, Resources

# exclude the development folder (admin PowerShell), then restore the file
Add-MpPreference -ExclusionPath 'C:\Users\<you>\projects\nvim-mvs3270'
git -C C:\Users\<you>\projects\nvim-mvs3270 checkout -- .
```

## 5.7 What the PowerShell CLI supports

`bin/mvs.ps1` is at parity with `bin/mvs` (v0.7.0). Same commands, same JSON, same exit
codes, same manifest file - a mirror created by one can be used by the other:

| area | commands |
|---|---|
| connection / diagnostics | `health`, `log` |
| datasets | `list`, `members`, `info`, `read`, `write`, `hash`, `delete`, `tso`, `submit`, `console` |
| project mirror | `export`, `status`, `sync`, `put`, `which`, `forget` |
| recovery | `recover` |
| dataset management | `alloc` (TSO ALLOCATE, JCL fallback, `--like`/`--dry-run`) |
| local import | `stage`, `upload` (`--select`/`--exclude`/`--to`/`--dry-run`/`--force`) |
| logon shaping | `logon_route`, `ready_pattern`, `logon_enter_limit` (config keys and env vars) |

The mirror lives in `lib/mvs3270-mirror.ps1` (the counterpart of `lib/mirror.sh`), the
session library in `lib/mvs3270-core.ps1`. Offline tests: `test/mirror-ps.ps1` (fake host,
no credentials).

One platform difference worth knowing: on Windows the emulator is `s3270.exe`/`wc3270.exe`
started with `Start-Process -WindowStyle Hidden`; the session logic above it is the same
code that runs on Linux.

## 5.8 Line endings

`s3270.exe` may write **CRLF** into a downloaded file, and Neovim then saves it as `dos`
fileformat. Nothing breaks: uploads strip CR (`Cr=remove`), and hashes are computed over the
canonical text (LF, trailing spaces dropped, trailing LF) on both sides (`docs/CLI.md` §4.9).
If an older checkout wrote CRLF or trailing-blank hashes into a manifest, `mvs export` once
refreshes them - files whose content did not change are reported as "same" and not
re-downloaded.

## 6. Windows-specific notes

- **Line endings.** `mvs.ps1` normalises everything to LF and drops trailing spaces before hashing
  or uploading (IND$FILE can hand back CRLF, and MVS fixed records drop trailing blanks), and writes
  `read` output as raw LF bytes, so the sha256 values match the plugin's `vim.fn.sha256(...)` and
  the bash CLI byte for byte.
- **Where state lives.** `%LOCALAPPDATA%\mvs3270\last.log` (diagnostics, rotated to `last.log.prev`)
  and `%LOCALAPPDATA%\mvs3270\backups\<host>\<user>\…` (a copy of every member before it is
  overwritten). Override with `MVS_CACHE`.
- **Emulator window.** `s3270.exe` is launched hidden with `Start-Process -WindowStyle Hidden`; only
  the script port is used.
- **Execution policy.** The plugin invokes PowerShell with `-ExecutionPolicy Bypass` for the child
  process only, so no machine-wide policy change is needed.
- **If `s3270.exe` is not on `PATH`** the CLI fails with `s3270 not found in PATH - install suite3270
  for Windows (s3270.exe)`; put it on `PATH` or use `--emulator C:\path\s3270.exe`.
