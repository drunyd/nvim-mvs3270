# Inventory — what exists, and what is proven where

Snapshot of the components and their state. Keep this current when a piece changes platform status.

## Components

| Path | What it is | Proven |
|---|---|---|
| `plugin/mvs3270.lua` | command registration (`:MvsList`, `:MvsEdit`, `:MvsWrite`, …) | Linux + Neovim 0.12 (headless tests) |
| `lua/mvs3270/init.lua` | API, buffers, pickers, write guard, diff, messages | Linux |
| `lua/mvs3270/config.lua` | defaults, nested-groups flattening, CLI resolution per platform | Linux (unit-checked) |
| `lua/mvs3270/cli.lua` | runs the helper CLI, decodes JSON | Linux |
| `lua/mvs3270/buf.lua` | `mvs://` member buffers, filetype, `:w` via `acwrite` | Linux |
| `lua/mvs3270/project.lua` | `.mvs3270` discovery/parsing | Linux |
| `bin/mvs` + `lib/session.sh` | bash CLI: logon, paging, IND$FILE, two-phase write, backups, diagnostics | **yes**, live TK4- host |
| `bin/mvs.ps1` + `lib/mvs3270-core.ps1` | PowerShell CLI, same interface and behaviour | **yes** — exercised with portable `pwsh` 7 on Linux against a live TK4- host; Windows-only bits (PowerShell 5.1, `s3270.exe` launched hidden) still need a first run on Windows |
| `test/*.lua`, `test/attach.sh` | headless tests against a live host | Linux (bash CLI) |
| `m0/` | protocol research, measured timings, captured panels | Linux |
| `docs/CLI.md` | interface spec for any implementation | written |
| `docs/WINDOWS.md` | Windows setup, first-run checklist, PowerShell parity table | written |
| `docs/LOGIN.md` | login scripts and profiles (VTAM screen, multi-field panels) | implemented |
| `docs/TK5.md` | TK5/ISPF logon + logoff, stranded userid recovery, ports | live-verified |
| `docs/TODO.md` | open items: install-file import, big-library export, dotted specs | note |
| `docs/IMPORT.md` | agreed design for importing local files (hold/map/alloc/stage/upload) | **design only** |
| `docs/MIRROR.md` | project mirror: bulk get/save-back, manifest, selection | implemented (bash) |
| `lib/mirror.sh` | export/status/which/put/sync/forget + manifest (bash) | implemented, offline-tested |
| `lib/mvs3270-mirror.ps1` | the same for PowerShell | implemented, offline-tested |
| `bin/mvs.ps1` | PowerShell CLI at parity (mirror, recover, logon route) | implemented, live-tested via pwsh on Linux |
| `lua/mvs3270/picker.lua` | multi-select picker (all preselected) | implemented, offline-tested |
| `docs/INVENTORY.md` | this file | — |

## Feature status

| Feature | bash CLI | PowerShell CLI | Plugin |
|---|---|---|---|
| logon → READY (worker mode) | yes | yes (unverified) | — |
| attach mode (borrow an emulator) | yes | yes (unverified) | yes |
| `LISTC`/`LISTDS` with paging | yes | yes (unverified) | yes |
| mask search (`HERC01.*.JCL`) | yes | yes (unverified) | yes |
| IND$FILE get / put | yes | yes (unverified) | yes |
| sha256 conflict guard | yes | yes (unverified) | yes |
| two-phase write (temp → verify → rotate → RENAME) | yes | yes (unverified) | yes |
| local backups | yes | yes (unverified) | — |
| diagnostics log + `:MvsMessages` | yes | yes (unverified) | yes |
| `:MvsDiff` (diff -u) | yes | n/a (plugin side) | yes |
| card-reader submit | yes | yes (unverified) | yes |
| console commands (8038 `/`) | yes | yes (unverified) | yes |
| works with a 3270-only connection | yes (`http_check = off`) | yes | yes |

## Known gaps

- PowerShell CLI: verified with `pwsh` 7 on Linux (protocol, transfers, hashes, exit codes). What is
  still unverified is Windows itself: PowerShell 5.1 behaviour and `s3270.exe` started with
  `Start-Process -WindowStyle Hidden` (`docs/WINDOWS.md` §5).
- Card-reader jobs run as `PROD` under RAKF and cannot allocate datasets; jobs that need user
  authority must be submitted from TSO. A `submit --tso` path is not implemented.
- No worker/persistent session yet: each operation is one emulator session (~2 s with the bash CLI,
  ~0.8 s in attach mode).
- Long TSO commands wrap at column 80; allocation-style commands need JCL instead.
