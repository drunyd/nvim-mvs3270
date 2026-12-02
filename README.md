# nvim-mvs3270

Edit MVS datasets from Neovim. Browses a catalog with mainframe-style masks, opens PDS members as
buffers, writes them back over **IND$FILE**, submits JCL and shows operator/job messages — all
through an `s3270`-family 3270 emulator, with no software to install on the mainframe.

Built and tested against **TK4- (MVS 3.8j under Hercules)** with `c3270`/`s3270` 4.5. The 3270 side
is behind a small documented interface, so a Windows/PCOMM backend (or a real z/OS system) can be
added without touching the plugin (`docs/CLI.md` §7).

## Features

- `:MvsList` — pick a dataset, then a member, and it opens in a buffer.
- Masks in the way you expect on a mainframe: `HERC01.*.JCL`, `HERC01.T*`, `HERC01.*.AS?`.
- `:w` uploads the buffer: sha256 conflict guard, verified two-phase write (temp member → verify →
  rotate → `RENAME`), local backup of what it replaced.
- `:MvsDiff` compares the buffer with the host copy; `:MvsWrite!` forces when you mean it.
- `:MvsMessages` — when an upload/download fails, the last screen, the command and the host console
  tail are one command away.
- `:MvsTso`, `:MvsSubmit` (3505 card reader), `:MvsConsole` (Hercules HTTP console).
- Per-folder `.mvs3270` config: which machine, which userid, which password, which mask.
- `bin/mvs` also works standalone from the shell (same JSON interface the plugin uses).

## Requirements

| | |
|---|---|
| Neovim | 0.10+ (`vim.system`, `vim.ui.select`) |
| 3270 emulator | `s3270` from [suite3270](https://x3270.bgp.nu/) — Linux `s3270`/`x3270` package, Windows `s3270.exe`/`wc3270.exe` |
| Helper CLI | bundled: `bin/mvs` (bash + `curl`) on Linux/macOS, `bin/mvs.ps1` (PowerShell) on Windows |
| Host | anything with IND$FILE and TSO; developed against TK4- 3.8j |

The plugin picks the helper CLI by platform (`cli_kind = auto`); Windows setup is described in
[`docs/WINDOWS.md`](docs/WINDOWS.md).

Check with `:MvsHealth` — it reports `s3270 not found in PATH` rather than failing silently.

## Install

Minimal lazy.nvim spec — everything else can come from `.mvs3270`:

```lua
{
  "drunyd/nvim-mvs3270",
  version = "^0.3",              -- latest tag series; omit it to follow `main`
  main = "mvs3270",              -- -> require("mvs3270").setup(opts)
  opts = {},
}
```

Full spec with the command list and keymaps (the form used in a LazyVim config):

```lua
return {
  {
    "drunyd/nvim-mvs3270",
    version = "^0.3",            -- 0.3.x = Windows/PowerShell + 3270-only support
    main = "mvs3270",
    -- commands are stubbed by lazy and load the plugin on first use
    cmd = {
      "MvsList", "MvsEdit", "MvsWrite", "MvsDiff", "MvsMessages",
      "MvsInfo", "MvsDelete", "MvsTso", "MvsSubmit", "MvsConsole",
      "MvsConfig", "MvsReload", "MvsHealth",
    },
    keys = {
      { "<leader>m",  "",                     desc = "+mvs" },
      { "<leader>ml", "<cmd>MvsList<cr>",     desc = "List datasets (mask)" },
      { "<leader>me", "<cmd>MvsEdit<cr>",     desc = "Edit member" },
      { "<leader>mw", "<cmd>MvsWrite<cr>",    desc = "Write member to MVS" },
      { "<leader>md", "<cmd>MvsDiff<cr>",     desc = "Diff vs host copy" },
      { "<leader>mm", "<cmd>MvsMessages<cr>", desc = "Last operation messages" },
      { "<leader>mi", "<cmd>MvsInfo<cr>",     desc = "Dataset attributes" },
      { "<leader>mt", "<cmd>MvsTso<cr>",      desc = "Run TSO command" },
      { "<leader>mj", "<cmd>MvsSubmit<cr>",   desc = "Submit JCL deck" },
      { "<leader>mc", "<cmd>MvsConfig<cr>",   desc = "mvs3270 config" },
    },
    opts = {},                   -- == require("mvs3270").setup({})
  },
}
```

> **Pin the right series.** `version = "^0.2"` stops at 0.2.x, which has **no PowerShell CLI** — on
> Windows the plugin would fail with "cannot run". Use `^0.3` (or drop `version` entirely).

Developing locally, point lazy at the checkout instead:

```lua
{ dir = "~/projects/mainframe/nvim-mvs3270", name = "nvim-mvs3270", dev = true }
```

## Quick start

```lua
require("mvs3270").setup({
  host = "192.168.1.142",
  user = "HERC01",
  -- pass = "..."            -- or get prompted, or use .mvs3270
})
```

```
:MvsList HERC01.*.JCL       " pick dataset -> member
  ... edit ...
:w                          " hash-guarded, two-phase upload
:MvsMessages                " if anything went wrong
```

## Project configuration — `.mvs3270`

Put a `.mvs3270` file in a project folder; the plugin walks up from **the current buffer's directory**
(or the working directory when the buffer is not a file) and applies the nearest one, so each project
can point at a different machine and account without touching your Neovim config. Saving the file
applies it immediately; `:MvsConfig` shows which file was used and from where it looked.

```ini
backend   = scriptport      # only c3270/s3270 today; pcomm planned
mode      = worker          # or: attach  (borrow your own c3270 session, see below)
host      = 192.168.1.142
port      = 3270
http      = 8038
model     = 4
user      = HERC01
mask      = HERC01.*.JCL
pass      = secret          # or pass_env = MVS_PASS, or pass_cmd = pass show mvs/herc01
two_phase = true
backup    = true
```

Precedence: plugin defaults < `setup()` options < `.mvs3270`. Copy
[`.mvs3270.example`](.mvs3270.example) to start.

**Credentials:** `.mvs3270` may contain the password, which is why it is **gitignored by default**.
If you want the file in the repository, use `pass_env` or `pass_cmd` and keep the secret elsewhere.

`:MvsConfig` shows the effective values and which file supplied them; `:MvsReload` re-reads it.

## Two session modes — one TSO session per userid

MVS allows **one TSO session per userid**. So if you keep your own `c3270` session logged on as
`HERC01`, the plugin cannot log on as `HERC01` at the same time (and repeated attempts will lock the
userid with `IKJ605I TOO MANY ATTEMPTS`). Two ways to live with that:

**worker (default)** — the plugin owns its own short-lived session per operation. Use this when you
are not logged on interactively, or when you have a second userid for the plugin.

**attach** — the plugin borrows *your* logged-on session instead of logging on:

```sh
c3270 -scriptport 4000 192.168.1.142 3270      # start your session with a script port
```

```ini
# .mvs3270
mode = attach
attach_port = 4000
```

- no credentials anywhere, no second logon, no `IN USE`
- operations happen **inside your session**, so the screen jumps while the plugin types TSO
  commands (listings, transfers) — that is expected
- the plugin never logs off and never quits your emulator; it leaves a fresh `READY` when done
- if your session is inside an application, the plugin presses `PF3` until it reaches READY

Attach mode is also simply fast: `list` ≈ 0.8 s, `read` ≈ 0.6 s, because there is no logon at all.

## TK5 / ISPF

Tested against TK5 (Hercules 4.9.1) as well as TK4-. TK5 logs you into ISPF instead of a
TSO prompt, so logon and logoff walk out of ISPF first; a userid stranded by a closed
connection is cleared with `mvs recover` (stops and restarts TCAS on the console).
Details and the test recipe: `docs/TK5.md`. Typical ports: `port = 3271`, `http = 8039`.

## Project mirror (bulk get / bulk put)

Instead of opening one member at a time you can mirror a whole set of datasets into the
project folder:

```
mvs export 'HERC01.*.JCL'      # PDS -> folder, members -> files, SEQ -> file
mvs status                     # modified / new / missing / clean
mvs sync                       # push everything that changed, one session
mvs put mvs/HERC01.PRACTICE.JCL/HELLO   # push one file
```

The layout is plain files, so everything works with normal tools (`grep -r`, `git diff`):

```
mvs/
  .mvs-mirror.json          # hashes + DCB attributes (gitignored, regenerable)
  HERC01.PRACTICE.JCL/      # a PDS
    HELLO
    LIST
  HERC01.PRACTICE.LOG       # a sequential dataset
```

In Neovim: `:MvsExport` (pick datasets/members, everything preselected), `:MvsStatus`,
`:MvsSync` (pick which changed files to push), `:MvsPut`. Saving a file inside the mirror
with `:w` pushes it back automatically (`mirror_autosave`, default on).

## Commands

| Command | Does |
|---|---|
| `:MvsList [mask]` | dataset picker → member picker → opens a buffer |
| `:MvsEdit DS(MEMBER)` | open a member directly |
| `:MvsWrite` / `:w` | upload: conflict guard + two-phase + backup |
| `:MvsWrite!` | upload ignoring the conflict guard |
| `:MvsDiff` | unified diff of buffer vs host copy |
| `:MvsMessages` | diagnostics of the last operation + host console tail |
| `:MvsInfo DS` | RECFM / LRECL / BLKSIZE / DSORG / volume |
| `:MvsDelete DS(MEMBER)` | delete a member |
| `:MvsTso "CMD"` | run a TSO command, output in a scratch window |
| `:MvsSubmit [file]` | submit a JCL deck through the 3505 card reader |
| `:MvsConsole "/d a,l"` | MVS console command via the Hercules HTTP console |
| `:MvsConfig` | effective configuration and its source |
| `:MvsReload` | re-read `.mvs3270` |
| `:MvsHealth` | connection/logon check (reports `worker` or `attach` mode) |

## Masks

`*` matches any run of characters (dots included), `%` and `?` match one character. The mask must
start with a literal qualifier (`HERC01...`). This is broader than TSO's own `LISTC`, which only
accepts `*` as a whole qualifier — the CLI lists the literal prefix and filters locally.

## Write safety

1. `:MvsEdit` records the sha256 of what it downloaded (`b:mvs.sha`).
2. `:w` re-reads the host copy; if it changed, the write is refused (`:MvsDiff` / `:MvsWrite!`).
3. The host version is copied to `~/.cache/mvs3270/backups/<host>/<user>/` before anything is written.
4. Upload goes to a temp member (`M`+6 hex), is read back and **byte-verified**, then the old member is
   rotated to `B`+6 hex, the temp is `RENAME`d in, and the backup is deleted. A failed rename rolls
   back. (TSO `RENAME` refuses to overwrite, hence the rotation.)

## When logon fails

`:MvsHealth` and every command report the host's own words — `password rejected`, `userid IN USE
(stranded session - needs an IPL)`, `too many logon attempts`. The CLI stops at the first failure
panel instead of pressing Enter, because TSO counts those attempts and will otherwise lock the
userid (`IKJ605I … TOO MANY ATTEMPTS`).

If a logon did *not* happen, the plugin still disconnects, but skips `LOGOFF` — there is nothing to
log off, and no "may still be logged on" warning is issued.

### Recovering a wedged userid (no IPL needed)

`userid IN USE` now distinguishes the two causes: if the host log shows a session that was never
logged off, the message says so — *"already has a TSO session (logged on in another terminal?) - use
attach mode or log off that session"*; otherwise it says the session is stranded and how to clear it.

If you see `userid IN USE`, `TOO MANY ATTEMPTS`, `IKT108I WAITING FOR RECONNECT` or a terminal that
answers `INPUT NOT RECOGNIZED`, the TSO subtask is holding a session. Clear it from the MVS console
(the Hercules HTTP console on port 8038 takes `/`-prefixed MVS commands):

```sh
curl -s -X POST --data-urlencode 'command=/p tso' http://HOST:8038/cgi-bin/tasks/syslog
# wait for "ENDED", then
curl -s -X POST --data-urlencode 'command=/s tso' http://HOST:8038/cgi-bin/tasks/syslog
```

TCAS re-initialises, every TSO session and attempt counter is dropped, and the userid is usable
again in a few seconds. `P TSO` may ask `IKT012D ... SPECIFY 'U' OR 'DUMP'`; reply with
`/r 00,u`. This is a TSO restart, not a system restart: JES2, VTAM and running batch jobs are
untouched.

## Diagnostics

Every failed operation writes `~/.cache/mvs3270/last.log`: the command, the error, a snapshot of the
final 3270 screen (which panel did it die on) and the last host console messages. In Neovim:
`:MvsMessages`; from the shell: `bin/mvs log`.

## The `bin/mvs` CLI

The plugin is a thin layer over it — useful on its own, and the documented contract for other
backends:

```sh
bin/mvs health | list [mask] | members DS | info DS
bin/mvs read 'DS(MEM)' [file] | write 'DS(MEM)' file [--expect-hash H] [--two-phase] [--force]
bin/mvs hash 'DS(MEM)' | delete 'DS(MEM)'
bin/mvs tso "CMD" | submit deck.jcl | console "/d a,l" | log [lines]
--json on every command, --config FILE for a project file
```

One command = one emulator session (logon → work → verified logoff), ~2 s each. The full interface,
the exact action sequences and the platform gotchas are in [`docs/CLI.md`](docs/CLI.md).

## How it works, briefly

MVS 3.8j under TK4- has no TCP/IP stack, so there is no FTP/zOSMF surface: the 3270 session *is* the
API. TSO commands produce the metadata (screen-scraped, with paging), and file movement is IND$FILE
driven through the emulator's `Transfer()` action. TK4- ships IND$FILE, so nothing has to be installed
on the host. Design notes, measured timings and every trap hit on the way are in
[`ARCHITECTURE.md`](ARCHITECTURE.md) and [`m0/NOTES.md`](m0/NOTES.md).

## Tests

The tests run headless against a **real** host and create/delete temporary members:

```sh
export MVS_PASS=...            # TSO password
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/smoke.lua     # API: list/read/write/delete
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/buffer.lua    # edit -> :write -> read back
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/safety.lua    # hash guard, conflict, messages
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/safety2.lua   # buffer-level guard, force, diff
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/project.lua   # .mvs3270 + mask search
```

## Layout

```
plugin/mvs3270.lua      command registration
lua/mvs3270/init.lua    config, API, buffers, pickers
lua/mvs3270/cli.lua     bin/mvs --json subprocess wrapper
lua/mvs3270/buf.lua     member buffers (mvs://, filetype, :w via acwrite)
lua/mvs3270/project.lua .mvs3270 discovery/parsing
lua/mvs3270/config.lua  defaults, nested groups, per-platform CLI resolution
bin/mvs, lib/session.sh bash CLI + session primitives
bin/mvs.ps1, lib/mvs3270-core.ps1  PowerShell CLI + session primitives (Windows)
doc/mvs3270.txt         :help mvs3270
docs/CLI.md             interface spec for any implementation
docs/WINDOWS.md         Windows setup and first-run checklist
docs/INVENTORY.md       what exists and what is proven where
ARCHITECTURE.md         design, decisions, roadmap
m0/                     protocol research: spike script, notes, captured screens
test/                   headless tests against a live host
```

## License

MIT — see [LICENSE](LICENSE).
