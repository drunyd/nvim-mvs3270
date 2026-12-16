# nvim-mvs3270

Edit MVS datasets from Neovim. Browses a catalog with mainframe-style masks, opens PDS members as
buffers, writes them back over **IND$FILE**, submits JCL and shows operator/job messages — all
through an `s3270`-family 3270 emulator, with no software to install on the mainframe.

Built and tested against **TK4-** and **TK5** (MVS 3.8j under Hercules) with `c3270`/`s3270` 4.5. The 3270 side
is behind a small documented interface, so a Windows/PCOMM backend (or a real z/OS system) can be
added without touching the plugin (`docs/CLI.md` §7).

## Features

**One member at a time**

- `:MvsList` — pick a dataset, then a member, and it opens in a buffer.
- Masks in the way you expect on a mainframe: `HERC01.*.JCL`, `HERC01.T*`, `HERC01.*.AS?`.
- `:w` uploads the buffer: sha256 conflict guard, verified two-phase write (temp member → verify →
  rotate → `RENAME`), local backup of what it replaced.
- `:MvsDiff` compares the buffer with the host copy; `:MvsWrite!` forces when you mean it.
- `:MvsMessages` — when an upload/download fails, the last screen, the command and the host console
  tail are one command away.
- `:MvsTso`, `:MvsSubmit` (3505 card reader), `:MvsConsole` (Hercules HTTP console).

**Whole datasets, as plain files** (the *project mirror*)

- `:MvsExport HERC01.*` — pick datasets and members from a list (everything preselected) and
  download them: a PDS becomes a folder, its members become files, a sequential dataset becomes a
  file.
- `:MvsStatus` — which local files are modified / new / missing.
- `:MvsSync` — pick the changed files and push them back **in one session**; `:MvsPut` pushes just
  the current file. Saving a mirrored file with `:w` pushes it automatically.
- `grep -r`, `git diff`, `rg`, LSP, formatters — everything works, because they are ordinary files.

**Files from the laptop → MVS**

- `mvs stage` / `mvs stage --go` — drop the files you received into a folder named like the dataset and
  push them; the datasets are created for you (TSO `ALLOCATE`, or a JCL job where TSO refuses the
  DCB). Member names are uppercased, dataset names are taken literally. See
  [Importing local files](#importing-local-files).

**General**

- `:MvsTasks` — a live task log in a split at the bottom: session, logon, each dataset and file,
  transfers, logoff, and a summary. `x` cancels between items, so your userid is never stranded.
  A one-line status is available for the statusline too.
- Per-folder `.mvs3270` config: which machine, which userid, which password, which mask.
- Describes the **login path** when a system is unusual: a login script (VTAM `LOGON APPLID(...)`,
  one panel with several fields, …) or a profile, see
  [When connecting lands on a general logon screen](#when-connecting-lands-on-a-general-logon-screen).
- `bin/mvs` also works standalone from the shell (same JSON interface the plugin uses).

## Requirements

| | |
|---|---|
| Neovim | 0.10+ (`vim.system`, `vim.ui.select`) |
| 3270 emulator | `s3270` from [suite3270](https://x3270.bgp.nu/) — Linux `s3270`/`x3270` package, Windows `s3270.exe`/`wc3270.exe` |
| Helper CLI | bundled: `bin/mvs` (bash + `curl`) on Linux/macOS, `bin/mvs.ps1` (PowerShell 5.1+) on Windows, same interface and features |
| Host | anything with IND$FILE and TSO; verified on TK4- and TK5 (MVS 3.8j), and TN3270E over TLS (port 992) |

The plugin picks the helper CLI by platform (`cli_kind = auto`); Windows setup is described in
[`docs/WINDOWS.md`](docs/WINDOWS.md). Both implementations are at parity (same JSON, same exit
codes, same events) including the project mirror, `recover` and the logon route - and they share
the manifest format, so a project mirrored on Linux can be pushed from Windows.

Check with `:MvsHealth` — it reports `s3270 not found in PATH` rather than failing silently.

## Install

One spec, no version pin, no command list:

```lua
{
  "drunyd/nvim-mvs3270",
  lazy = false,                 -- load at startup: every :Mvs* command just exists
  main = "mvs3270",             -- -> require("mvs3270").setup(opts)
  opts = {},                    -- host/user/pass and everything else: .mvs3270
}
```

Why it is this small, and why it does not need editing when a command is added:

- **No `version`** — you follow `main`, so you always get the newest releases.
- **No `cmd = { … }`** — that list is exactly what goes stale. The plugin ships its commands in
  `plugin/mvs3270.lua`; with `lazy = false` lazy.nvim sources it at startup, so *all* commands
  (including ones added later) are registered without naming them anywhere.
- **No `keys = { … }`** either. Adding one is fine, but keep it in your own config: a keymap is
  your preference, not an install step, and the plugin's commands never depend on it.

`opts = {}` is enough for a project with a `.mvs3270` file (see [Configuration](#configuration)).
Everything is lazy-safe: the commands do the work on demand, and bulk operations open
`:MvsTasks` by themselves.

Developing against a checkout instead:

```lua
{ dir = "~/projects/mainframe/nvim-mvs3270", name = "nvim-mvs3270", dev = true, lazy = false }
```

### Optional: keymaps

If you want keymaps, put them next to the spec. They are the only part that mentions a command
name — and only because you chose the key:

```lua
{
  "drunyd/nvim-mvs3270",
  lazy = false,
  main = "mvs3270",
  opts = {},
  keys = {
    { "<leader>ml", "<cmd>MvsList<cr>",   desc = "MVS: list datasets" },
    { "<leader>mg", "<cmd>MvsExport<cr>", desc = "MVS: bulk get" },
    { "<leader>mp", "<cmd>MvsPush<cr>",   desc = "MVS: save + push this file" },
    { "<leader>mP", "<cmd>MvsPush!<cr>",  desc = "MVS: save + force push" },
    { "<leader>mS", "<cmd>MvsSync<cr>",   desc = "MVS: push changes (picker)" },
    { "<leader>ms", "<cmd>MvsStage<cr>",  desc = "MVS: stage panel" },
    { "<leader>mb", "<cmd>MvsBackup<cr>", desc = "MVS: backup panel (host copies)" },
    { "<leader>mT", "<cmd>MvsTasks<cr>",  desc = "MVS: task log" },
  },
}
```

`:MvsConfig` lists the resolved settings and the plugin version, and `:MvsTasks` shows what is
running — neither needs setup.

### Statusline (lualine)

The plugin appends a one-line task status to the default `statusline`. With **lualine**
(LazyVim's default) the global statusline is replaced, so add the same function as a component:

```lua
-- lua/plugins/lualine.lua  (or wherever lualine is configured)
return {
  "nvim-lualine/lualine.nvim",
  opts = function(_, opts)
    opts.sections = opts.sections or {}
    opts.sections.lualine_x = opts.sections.lualine_x or {}
    table.insert(opts.sections.lualine_x, 1, function()
      return require("mvs3270").status_line()   -- "" when idle
    end)
  end,
}
```

### Plain `vim.pack` / `:packadd`

```lua
vim.pack.add({ "https://github.com/drunyd/nvim-mvs3270" })
require("mvs3270").setup({})        -- optional: .mvs3270 covers the usual cases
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

Or work on whole datasets as files:

```
:MvsExport HERC01.*         " picker (all selected) -> mvs/HERC01.PRACTICE.JCL/FIRST ...
  ... edit any file ...
:w                          " pushes that file back (two-phase, conflict-guarded)
:MvsStatus                  " what changed locally
:MvsSync                    " push the selected changed files in one session
```

While any of those run, a split at the bottom shows the stages (`:MvsTasks` reopens it):

```
 MVS tasks — export HERC01.*   running · 4s
 17:34:39  file     2/3 HERC01.PRACTICE.JCL/PSNEW
 17:34:39  get      HERC01.PRACTICE.JCL(PSNEW)
```

And pushing files you received on the laptop (shell):

```
mkdir mvs\HERC01.NEW.JCL           " folder name = dataset name (taken literally)
copy hello.jcl mvs\HERC01.NEW.JCL\ " file name = member (uppercased; .jcl dropped -> HELLO)
mvs stage                          " the plan: what goes where, which datasets get created
mvs stage --go                     " create + push in one session
```

## Project configuration — `.mvs3270`

Put a `.mvs3270` file in a project folder; the plugin walks up from **the current buffer's directory**
(or the working directory when the buffer is not a file) and applies the nearest one, so each project
can point at a different machine and account without touching your Neovim config. Saving the file
applies it immediately; `:MvsConfig` shows which file was used and from where it looked.

```ini
# --- connection ---------------------------------------------------------
host      = 192.168.1.142
port      = 3271            # TK5: 3271 | TK4-: 3270
http      = 8039            # Hercules console: TK5 8039 | TK4- 8038 (optional)
http_check = auto           # auto | on | off  (off = 3270 only, no console traffic)
model     = 4               # 2=80x24, 3=80x32, 4=80x43, 5=132x27
user      = HERC01
mask      = HERC01.*.JCL    # default for :MvsList and :MvsExport

# --- credentials: exactly one of these ----------------------------------
pass      = secret          # simplest; this file is gitignored
# pass_env = MVS_PASS
# pass_cmd = pass show mvs/herc01

# --- session ------------------------------------------------------------
mode      = worker          # worker = own short session | attach = borrow c3270
# attach_port = 4000

# --- writes -------------------------------------------------------------
two_phase = true            # temp member -> verify -> rotate -> RENAME
backup    = true            # keep the host version before overwriting

# --- project mirror (bulk get / put) ------------------------------------
mirror_root         = mvs   # folder that holds the mirror
mirror_autosave     = false # opt in: :w on a mirrored file would push it back
mirror_check_remote = false # also compare hashes with the host on :MvsSync
filetype_detect     = true  # give mirrored files a filetype from the dataset name

# --- logoff (only if your system differs) -------------------------------
# logged_off_pattern = Velliv|Computing Centre|==>   # what the terminal shows after LOGOFF
# logoff_command     = LOGOFF                        # the command to send
tasks_open          = true  # show the :MvsTasks split while anything runs
tasks_height        = 8     # its height

# --- TLS / TN3270E ------------------------------------------------------
# Most systems: plain TN3270 on 3270 (TK4-/TK5) or 23. Some serve TN3270E over TLS on 992,
# and the certificate name is not the address you connect to:
#   port      = 992
#   tls_name  = host.example.com        # becomes "ip=host.example.com" for the emulator
# "host = 10.1.2.3=host.example.com" is accepted too (it is split for you).

# --- logon path (only if your system is unusual) -------------------------
# login_script    = .mvs-login   # one action per line, see docs/LOGIN.md
# login_profile   = tk5          # tk4 | tk5 | vtam_applid
# applid          = TSOX         # ${APPLID} in a script
# login_timeout   = 10000        # ms per wait: step
# filetypes = { SOMEQUAL = "jcl" }   # extra qualifier -> filetype

# --- logon (only if your system needs it) -------------------------------
# logon_route     = enter,enter,pf3  # steps from password to a TSO prompt
# ready_pattern   = READY            # what counts as the prompt
# logon_enter_limit = 3              # Enters with no screen change before giving up
```

Precedence: plugin defaults < `setup()` options < `.mvs3270`. Copy
[`.mvs3270.example`](.mvs3270.example) to start.

**Credentials:** `.mvs3270` may contain the password, which is why it is **gitignored by default**.
If you want the file in the repository, use `pass_env` or `pass_cmd` and keep the secret elsewhere.

`:MvsConfig` shows the effective values and which file supplied them; `:MvsReload` re-reads it.

**Nothing is cached.** Every `mvs` run re-reads the nearest `.mvs3270` (or the one given with
`--config`), so the last saved value always wins: change `mirror_root`, `mask`, `user` or a DCB
override, and the next `stage`/`upload`/`:MvsExport` uses it. The plugin re-reads the file on
`BufEnter`, on a directory change and when you save the file itself. The mirror commands are also
given the resolved mirror folder explicitly (`--to <mirror_dir>`), so the plugin and the CLI cannot
disagree about *which* folder is the mirror even when the CLI's working directory differs.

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

## When logon does not land on a TSO prompt

Systems differ after the password: a welcome panel that needs one Enter, a broadcast message, a menu,
ISPF. The plugin walks that automatically (`PF(3)` out of ISPF/menus, Enter through paging and
broadcast panels), but two knobs cover the rest:

```ini
# .mvs3270 - the exact sequence your system wants, executed after the password is accepted
logon_route = enter,enter,pf3
```

Tokens: `enter`, `pf1`…`pf24`, `pa1`, `pa2`, `clear`, `attn`, `tab`, `wait` / `wait:1500` (ms),
`type:TEXT`. After each step it settles briefly and stops as soon as a prompt appears; unknown tokens
are logged and skipped. The route runs **before** the automatic walk, so a route that only covers the
first panels is fine.

Two more knobs for odd systems:

```ini
ready_pattern      = READY          # what counts as a command prompt (regex, case-insensitive)
logon_enter_limit  = 3              # Enters without a screen change before giving up
```

`ready_pattern` is worth knowing on a non-English system (`BEREIT`), and `logon_enter_limit` when a
system needs more Enters than the default. If logon still fails, the message now says which pattern
it was looking for and suggests `logon_route`.

Env equivalents for the CLI: `MVS_LOGON_ROUTE`, `MVS_READY_PATTERN`, `MVS_LOGON_ENTER_LIMIT`.

```
:MvsConfig          " shows the route in effect ("(automatic)" when unset)
```

## TN3270E over TLS (port 992)

If the host serves the 3270 session over TLS, point the plugin at the address and give it the
name on the certificate:

```ini
# .mvs3270
host     = 10.1.2.3
port     = 992                    # x3270 uses TLS on 992
tls_name = mainframe.example.com  # the name to verify, when it is not the address
```

The emulator is then started the way you would start it by hand — `wc3270 -port 992
10.1.2.3=mainframe.example.com`:

```
s3270 -scriptport <free port> -model 4 -port 992 10.1.2.3=mainframe.example.com
```

`host = 10.1.2.3=mainframe.example.com` works as well (it is split into `host` + `tls_name`),
but the separate key is better: the host is also used for the Hercules HTTP console URL and the
card-reader address, and those want the plain address.

If the connection fails, the error now carries the emulator's own words and the path of its log
(`~/.cache/mvs3270/emulator-<port>.log`, `%LOCALAPPDATA%\mvs3270\emulator-<port>.err` on
Windows) — usually `Connection refused` for a wrong port or a TLS complaint for a certificate
mismatch.

## When connecting lands on a general logon screen

The built-in flow assumes the terminal lands on a TSO logon panel: userid, password, then walk to
READY. Plenty of systems do not. Some show a **VTAM/USS general logon screen** where you have to
start TSO yourself:

```
LOGON APPLID(TSOX)
```

Others show USERID and PASSWORD on one panel, so the cursor has to move between fields. A **login
script** replaces the built-in flow from the moment the terminal connects:

```ini
# .mvs3270
login_script  = .mvs-login     # path relative to the project file (or absolute)
applid        = TSOX           # ${APPLID}
login_timeout = 10000          # ms a single wait: step may take
# login_profile = tk5          # tk4 | tk5 | vtam_applid - used when there is no script
```

One action per line. **The text after the first `:` is the argument**, so
`type:LOGON APPLID(TSOX)` needs no quoting. `#` starts a comment.

```
# .mvs-login — VTAM screen first, TSO started with an APPLID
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

```
# .mvs-login — USERID and PASSWORD on one panel (your Tab goes to the password field)
wait:TSO/E LOGON ===>
type:${USER}
tab
type:${PASS}
enter
wait:READY|ISPF
```

```
# ...and if Tab goes somewhere unexpected, place the cursor instead
field:4,16:${USER}
field:5,16:${PASS}
enter
wait:READY|ISPF
```

| action | meaning |
|---|---|
| `wait:<regex>` / `wait:<regex>:<ms>` | wait until the screen matches (default `login_timeout`) |
| `wait:<ms>` / `sleep:<ms>` | plain pause |
| `type:<text>` | type into the current field |
| `field:<row>,<col>:<text>` | put the cursor there, then type |
| `enter`, `pf1`…`pf24`, `pa1`/`attn`, `pa2`, `clear`, `tab`, `backtab` | keys |

Substitutions: `${USER}` / `${USERID}`, `${PASS}` / `${PASSWORD}`, `${APPLID}`, `${HOST}`.

What the engine guarantees:

- the script runs **right after the terminal connects** — before the built-in flow, which is what
  makes a VTAM screen work at all; it is skipped in **attach** mode (a session is already logged on);
- **only the unusual part has to be written**: if the script does not end at `ready_pattern`, the
  built-in walk continues from wherever it is (PF3 out of ISPF, Enter through broadcasts), so a
  script that stops after `wait:ISPF` is perfectly fine;
- a failing step stops the logon with the **step number and the pattern it waited for**
  (`login script step 3: nothing matched /PASSWORD/ within 10000ms`), and the screen at that moment
  is in `mvs log` / `:MvsMessages`;
- `${PASS}` marks the session as logged on, so a failure *after* the password is still logged off —
  that is what keeps a userid from being stranded;
- `login_profile` picks a built-in script instead of a file: `tk4`, `tk5` (plain TSO logon) or
  `vtam_applid` (the VTAM screen plus `LOGON APPLID(${APPLID})`). A profile is a starting point —
  copy the lines into `.mvs-login` and adapt them;
- `:MvsConfig` shows which script/profile is in effect.

Env equivalents for the CLI: `MVS_LOGIN_SCRIPT`, `MVS_LOGIN_PROFILE`, `MVS_APPLID`,
`MVS_LOGIN_TIMEOUT`. Full format, more examples and the profiles:
[`docs/LOGIN.md`](docs/LOGIN.md); copy-ready sample: [`.mvs-login.example`](.mvs-login.example).

## TK5 / ISPF

Tested against TK5 (Hercules 4.9.1) as well as TK4-. TK5 logs you into ISPF instead of a
TSO prompt, so logon and logoff walk out of ISPF first; a userid stranded by a closed
connection is cleared with `mvs recover` (stops and restarts TCAS on the console).
Details and the test recipe: `docs/TK5.md`. Typical ports: `port = 3271`, `http = 8039`.

## Project mirror (bulk get / bulk put)

Instead of opening one member at a time, mirror a whole set of datasets into the project folder.
The mapping is deliberately boring: **a PDS is a directory, a member is a file, a sequential
dataset is a file.**

```
mvs/
  .mvs-mirror.json          # sha256 + DCB attributes per file (gitignored, regenerable)
  HERC01.PRACTICE.JCL/      # a PDS
    FIRST
    LIST
  HERC01.TEST.CNTL/         # an empty PDS: the directory is recorded in the manifest
  HERC01.PRACTICE.LOG       # a sequential dataset
```

Everything else then works: `grep -r`, `git diff`, `rg`, LSP, formatters, your own scripts.

### Get: `:MvsExport [mask]`

```
:MvsExport                  " uses `mask` from .mvs3270
:MvsExport HERC01.*         " explicit mask
```

One logon lists the mask (`LISTC` + one `LISTDS … MEMBERS` per dataset), then a picker opens with
**everything already selected**:

```
[x] HERC01.PRACTICE.JCL          PO FB
      [x] FIRST
      [x] LIST
[x] HERC01.TEST.CNTL             PO FB
[ ] HERC01.TEST.LOADLIB          PO U   (not text - skipped by default)
```

Picker keys: `<Space>` toggle (on a dataset row: all its members), `a` all, `n` none, `i` invert,
`<CR>` download the selection, `q`/`<Esc>` cancel. Downloading happens in the same session as the
listing; unchanged files are not re-fetched unless you pass `--force` on the CLI.

### Work locally

Edit any file in `mvs/` with any tool. `:MvsStatus` compares each file with the hash recorded at
download time and prints `modified` / `new` / `missing` / `clean` in a scratch buffer.

### Put back: `:MvsSync`, `:MvsPut`, or just `:w`

| how | what it pushes |
|---|---|
| `:MvsPush` (`<leader>mp`) | save the buffer, then push that one file — and say "already in sync" instead of pushing nothing useful |
| `:MvsPush!` (`<leader>mP`) | the same, ignoring a changed host copy |
| `:w` on a file in the mirror | only when you opt in with `mirror_autosave = true` |
| `:MvsPut [file]` | that one file (useful with autosave off) |
| `:MvsSync` | picker over the **changed** files only, all selected → push the selection |
| `:MvsSync!` / `:MvsPut!` | same, ignoring a conflict (host copy changed) |

`:MvsSync` is a single CLI invocation, so a 10-file push is one logon, not ten. Each file goes
through the same two-phase path as `:MvsWrite` (temp member → byte-verify → rotate → `RENAME`) and
is guarded by the hash from the manifest, so a member someone else changed on the host stops with
`conflict` (exit 6) instead of being overwritten.

Binary members never travel: `RECFM=U`/`VB` datasets, and *any* member whose content has NULs or a
high share of non-printable bytes (ISPF profiles are `RECFM=FB` and binary), are recorded as
`skipped` in the manifest and cannot be uploaded by accident.

### Syntax highlighting of mirrored files

Exported files carry no `.jcl` extension, so the plugin sets the **filetype** for them and your
syntax plugin (a JCL/COBOL/REXX syntax file) takes over from there. Three rules, in order:

1. `filetypes` from your config — an explicit map wins;
2. the dataset's last qualifier: `*.JCL`/`*.CNTL` → `jcl`, `*.COBOL`/`*.CBL` → `cobol`,
   `*.ASM` → `asm`, `*.REXX`/`*.EXEC` → `rexx`, `*.PLI` → `pl1`, `*.FORT` → `fortran`;
3. the content of the first lines: `//NAME JOB`, `//STEP EXEC PGM=`, `//DD DD …` → `jcl`,
   `/* REXX */` → `rexx`, `NAME CSECT` → `asm`.

Files outside the mirror, and files whose extension Neovim already recognised, are never touched.
`mvs://` buffers (`:MvsEdit`) use the same rules.

```lua
require("mvs3270").setup({
  filetype_detect = true,                        -- default; false turns it all off
  filetypes = {                                  -- extra qualifiers -> filetype
    jcl = "jcl", cntl = "jcl", myproc = "jcl",
    cbl = "cobol", rexx = "rexx",
  },
})
```

Because the filetype is what your syntax file keys on, no per-file modelines are needed — and
modelines would be uploaded back to MVS, which is exactly what you don't want.

### Creating a dataset (before `put`/`sync` can write into it)

`put`/`sync` only write into datasets that already exist, so a new one has to be catalogued
first. The only path that works through RAKF here is a TSO `ALLOCATE` (a `IEFBR14` job is
rejected). Once it exists, `export` registers it in the mirror and you can put files into it:

```sh
mvs alloc HERC01.NEW.PDS --like HERC01.PRACTICE.JCL    # DCB copied from an existing dataset
mvs export HERC01.NEW.PDS        # registers the empty PDS -> mvs/HERC01.NEW.PDS/
cp some/local/file.jcl mvs/HERC01.NEW.PDS/ONE           # add what you want in it
mvs status                       # shows up as "new"
mvs sync                         # one session, two-phase per member
```

`mvs alloc` options: `--like DS` (RECFM/LRECL/BLKSIZE from an existing dataset), `--recfm`,
`--lrecl`, `--blksize`, `--dir`, `--space`, `--unit`, `--dry-run` (prints the `ALLOCATE` it
would issue, needs no host). Owner and catalog come from the userid, so the name has to start
with an HLQ that userid is allowed to create. Creating a dataset is deliberately **not** a
plugin command — and importing a whole tree of local files into new datasets is still the open
TODO ([`docs/TODO.md`](docs/TODO.md) item 1).

### Changing your mind: `:MvsForget`

`export` is not a commitment. To take something back out of the project:

```
:MvsForget                       " pick from the files currently mirrored
:MvsForget HERC01.TEST.CNTL      " a whole dataset
:MvsForget mvs/HERC01.PRACTICE.JCL/FIRST   " one member (or :MvsForget in that buffer)
```

It deletes the local copy, drops the record from the manifest and adds the id to the
manifest's `ignored` list — so a later `:MvsExport` with the same mask does **not** download it
again. Nothing is deleted on the MVS side; the dataset is still there for `:MvsList` and
`:MvsEdit`.

```sh
mvs forget HERC01.TEST.CNTL        # same thing from the shell
mvs forget HERC01.TEST.CNTL --keep-local   # keep the files, just stop tracking them
mvs forget HERC01.TEST.CNTL --no-ignore    # forget, but allow a later export to fetch it
mvs forget HERC01.TEST.CNTL --dry-run
```

To bring a forgotten item back, remove its `{"ignored": …}` line from `mvs/.mvs-mirror.json`
and export again (`--force` alone is not enough: the ignore list wins over the mask).

### From the shell

```sh
mvs export 'HERC01.*.JCL'                 # or: mvs export   (uses `mask`)
mvs export 'HERC01.*' --select DS.A,DS.B/M1 --exclude DS.C
mvs export 'HERC01.*' --list              # detail only, no transfers
mvs status                                # clean/modified/new/missing
mvs sync --dry-run                        # what would be pushed
mvs sync --select DS.A/M1                 # subset
mvs put mvs/HERC01.PRACTICE.JCL/FIRST     # one file
mvs which mvs/HERC01.PRACTICE.JCL/FIRST   # -> DS/member (or "new")
mvs forget HERC01.TEST.CNTL               # remove locally, skip on later exports
```

The CLI finds `.mvs3270` by walking up from the working directory, so inside a project folder none of
these need `--config`. Exit code `7` means "bulk operation finished with some failures".

## Importing local files

Files arrive on the laptop (install material, JCL, source) and have to end up as datasets on MVS.
The rule is the mirror's rule, so there is only one folder:

```
mvs/                                mirror_root, the only content folder
  HERC01.NEW.JCL/                   directory name = dataset (must already be legal MVS)
    hello.jcl                       file name = member (uppercased, extension dropped if needed)
    second
  HERC01.LOAD.CNTL                  a root file whose name is a dataset = sequential dataset
  notes.txt                         not a dataset name -> "unmapped", never uploaded
  .mvs-hold                         paths parked for now (one per line)
  .mvs-map                          explicit targets and DCB overrides
```

```sh
mvs stage                       # the plan, no uploads
mvs stage --json | jq           # same, machine readable
mvs stage --go --dry-run        # what would be created and sent
mvs stage --go                  # one session: datasets first, then two-phase put per member
mvs stage --go --select HERC01.NEW.JCL/SECOND
```

What `stage` shows:

```
[x] HERC01.NEW.JCL/hello.jcl   HERC01.NEW.JCL(HELLO)   -> create FB 80 3120 DIR 10 TRACKS(5,5) (renamed from hello.jcl)
[x] HERC01.NEW.JCL/second      HERC01.NEW.JCL(SECOND)  -> create FB 80 3120 DIR 10 TRACKS(5,5)
[=] HERC01.PRACTICE.JCL/FIRST  HERC01.PRACTICE.JCL(FIRST)  synced
[?] notes.txt                  notes.txt               unmapped (suggested: NOTES)  [file name is not a valid dataset name]
    2 to upload (1 dataset(s) to create), 0 held, 1 synced, 1 blocked
```

Rules, short:

| | |
|---|---|
| dataset | the directory name, **taken literally** — never guessed, never built from an HLQ. A directory that is not a legal dataset name is `unmapped` (its files are listed individually so you can map them) |
| member | the file name uppercased; if that is still illegal, the extension is dropped (`hello.jcl` → `HELLO`). The file is renamed on upload so the folder stays canonical |
| sequential | a file in the mirror root whose name is a dataset name (`HERC01.LOAD.CNTL`) |
| collisions | two files resolving to the same member are both held and reported, nothing is chosen for you |
| binary | `RECFM=U`/`VB` and any file with NULs is refused |
| parking | `.mvs-hold`: one path per line, or a bare dataset name to park the whole PDS |
| overrides | `.mvs-map`: `path = TARGET(MEMBER)` and `dcb DATASET = FB 80 3120 DIR 10 TRACKS(5,5)` |
| DCB | by last qualifier: `JCL`/`CNTL` → `FB 80 3120`, `COBOL`/`ASM`/`PLI`/`REXX` → `FB 80 27920`, else `FB 80 8000`; sequential `FB 80 8000` |
| existing dataset | its own DCB is used (with a warning if it differs) |
| existing member | overwritten through the normal two-phase path, host version backed up |
| conflict guard | a file that came from MVS keeps its manifest hash: if the host copy changed, `upload` refuses it (like `:MvsSync`) and reports it; `--force` overrides |
| forgotten | a dataset parked with `:MvsForget` shows as `[ ] ignored` and is never uploaded, even if the folder reappears |

Datasets are created with a TSO `ALLOCATE` when that fits and the host accepts the DCB keywords,
otherwise with a `IEFBR14` job (which needs `VOL=REF`, because a batch job has no default volume).
A `VOL=REF` is also how the new dataset lands on the volume you expect. The JCL is submitted from a
carrier PDS (`MVS_ALLOC_CARRIER`, else the first PDS of the mirror, else `<user>.PRACTICE.JCL`).

After a successful upload the files are ordinary mirror files: `:w`, `:MvsSync`, `:MvsStatus`,
`:MvsDiff`, `:MvsForget` all apply.

### The panel: `:MvsStage`

```
 MVS stage — /home/me/proj/mvs    2 to upload (1 create) · 0 held · 4 synced · 0 needs you · host not checked (r)
 <Space> pick   <CR> upload the picked   r check host   m map   D dcb   u undo   a add   z fold   / filter   q close

 * ▾ HERC01.NEW.JCL                  PO  FB 80 3120       2 file(s), host?
 *     HERC01.NEW.JCL/hello.jcl      HERC01.NEW.JCL(HELLO)     upload
 -     HERC01.NEW.JCL/second.jcl     HERC01.NEW.JCL(SECOND)    upload
   ▾ HERC01.PRACTICE.JCL             PO  FB 80 3120       2 file(s), exists
       HERC01.PRACTICE.JCL/FIRST     HERC01.PRACTICE.JCL(FIRST)   synced
 !     notes.txt                     -                     no target - press m
```

It is a **view over `mvs stage`**, and that command reads **your folder and the manifest only** —
no session, no `LISTDS`, so the panel opens instantly even on a big library. What only the host
knows (`create` vs `exists`, the real DCB) appears after **`r`**, which runs `mvs stage --check`.

`<Space>` only changes the screen. `<CR>` is the commit: it saves what you parked to
`mvs/.mvs-hold`, then runs one `mvs stage --go --select …` for everything marked, after a
confirmation.

| key | does |
|---|---|
| `<Space>` | pick / un-pick a row — or a whole dataset, on its header line |
| `z` | fold / unfold that dataset |
| `/` | filter the visible rows |
| `m` | map the row to `DATASET` or `DATASET(MEMBER)` → a line in `mvs/.mvs-map` |
| `D` | edit the DCB that would be used for that dataset → a `dcb …` line in `.mvs-map` |
| `u` | undo: removes that `m`/`D` line (or a hold) for the row/dataset under the cursor |
| `a` | add datasets from MVS: mask → picker → downloads into the folder (they show as `synced`) |
| `r` | rescan **and** ask the host (`stage --check`): existence, real DCB, `create` |
| `<CR>` | save `.mvs-hold`, then one `mvs stage --go --select …` after a confirmation |
| `q` | close |

Because the panel edits files (`.mvs-hold`, `.mvs-map`) and the CLI re-derives everything from
them, the next run — from the panel, the shell, or a script — does exactly what the panel showed.
`.mvs-hold` / `.mvs-map` are plain text: `git diff` shows what you parked, and hand-editing is fine.

Design and decisions: [`docs/IMPORT.md`](docs/IMPORT.md).

## Backing up datasets on the host: `:MvsBackup`

The data never leaves MVS. A backup is a **host-side copy**, made by one job:

| dataset | how |
|---|---|
| PO (PDS/PDSE, load libraries, program objects) | `IEBCOPY` |
| PS (sequential) | `IEBGENER` |
| VSAM cluster — **KSDS, ESDS, RRDS** | `IDCAMS`: `DEFINE CLUSTER (NAME(new) MODEL(old) VOLUMES(vol))` + `REPRO INFILE(IN) OUTFILE(OUT)` — the copy is a real cluster with the same attributes and the same records |

Nothing is downloaded, and an existing target is never overwritten. A VSAM **AIX**, a **PATH** or a
DATA/INDEX component is not a backup source: the row says so and is skipped (`BLDINDEX` rebuilds
an alternate index from its base cluster). LDS is not supported.

A VSAM backup is a *cluster*: restoring it is a plain delete + `DEFINE MODEL(backup)` + `REPRO`
(see `:MvsRestore` below), so a backup made today is a complete, self-contained copy — no DCB
list to keep. Note that the copy's DATA/INDEX component names are generated by AMS
(`VSAMDSET.…` on TK5) — on MVS 3.8j IDCAMS rejects explicit `DATA(...)`/`INDEX(...)`
sub-entries (`IDC3211I KEYWORD 'DATA' IS IMPROPER`), so the tool leaves them to the system
everywhere. `DEFINE` needs a volume: the source cluster's volume is taken from `LISTCAT` (MVS
3.8j has no SMS; on z/OS that is still accepted unless your ACS rejects it).

The panel opens from **local information only** — the datasets that already have a recorded
backup, plus the list last saved with `r`. No session, no host call: it appears instantly, and it
is simply empty until there is something to show (or until you add something with `a`).

```
 MVS backup — mvs     suffix D261208     2 to back up · 1 done · 0 blocked · host checked 17:11
 a add by mask   space pick   n name   s suffix   l history   r check + save   <CR> back up   q close

 *  HERC01.LOADLIB            PO -> HERC01.LOADLIB.D261208        last HERC01.LOADLIB.D261205
 *  HERC01.PRACTICE.JCL       PO -> HERC01.PRACTICE.JCL.D261208
 =  HERC01.TEST.LOADLIB       PO -> HERC01.TEST.LOADLIB.D261208   last HERC01.TEST.LOADLIB.D261208
 !  HERC01.WORK.LOADLIB       PO -> HERC01.WORK.LOADLIB.D261208
      target exists on the host - press n to rename
```

| key | does |
|---|---|
| `a` | add datasets by mask (dataset level only — a backup is a whole dataset, never a member) |
| `<Space>` | pick / un-pick the row (screen only) |
| `n` | edit the target for this row — the default is only a suggestion |
| `s` | change the suffix for the run (default `D%y%m%d`, max 8 chars, `strftime`) |
| `l` | history of this dataset: the manifest's records *and* a `LISTC` below it, matched against the suffix; **`R`** restores the backup under the cursor over the dataset (asks first) |
| `r` | compare the list with the host **and save it** — closing and reopening shows the same rows (only the picked ones are remembered) |
| `<CR>` | submit one job for the picked rows whose target does not exist yet |

**What `<CR>` does per row**, in the order it decides:

1. the same target already recorded locally as a backup today → `=` "already backed up", nothing happens;
2. the target exists on the host (found by `r`, or right before submitting) → `!` with the reason, so you can rename it with `n`;
3. otherwise → it goes into the job. Rows that are not picked are simply not submitted.

`l` shows the history in the same panel (`h` back):

```
 ✓  HERC01.LOADLIB.D261208    261208 14:31  JOB00123
 ✓  HERC01.LOADLIB.D261201    261201 18:44  (host only)
 ✗  HERC01.LOADLIB.D261130    261130 07:10  JOB00740
```

Two sources, because neither alone is complete: the manifest knows every backup this tool made
(however you named it), the `LISTC` finds ones made by ISPF or by somebody else — but only those
that sit *below* the dataset. A backup stored as `HERC01.D261208.LOADLIB` is in the manifest, not
in the scan; that is why both are shown.

After the job each target is checked with `LISTDS` (exists, same RECFM/BLKSIZE, same member count
for a PDS) and, when the Hercules console is available, with the job's `$D J` messages. The tasks
log carries `#backup`, `#job`, `#ok`/`#fail` per dataset, and the manifest records every backup
(`"backups": [{id, to, at, job, ok}]`) and the saved list (`"backup_plan": [{id, target, want,
at, exists}]`).

### Restoring: `mvs restore` / `R` in the history

```sh
mvs restore HERC01.MY.KSDS                       # newest recorded backup -> back over the dataset
mvs restore HERC01.MY.KSDS --replace             # ... the dataset exists, so say so explicitly
mvs restore HERC01.MY.KSDS --from HERC01.MY.KSDS.D261205 --name HERC01.MY.KSDS.COPY
```

- VSAM: `DELETE <target> CLUSTER` (only with `--replace`), `DEFINE CLUSTER (NAME(target)
  MODEL(backup) VOLUMES(…))`, `REPRO backup → target` — one job, verified afterwards by
  comparing the `LISTCAT` attributes and `REC-TOTAL`.
- PO/PS: the same `IEBCOPY`/`IEBGENER` steps as a backup, from the backup onto a fresh dataset
  (`--replace` deletes the old one first).
- The backup itself is **never** deleted or overwritten by a restore.
- `:MvsBackup` → `l` → `R` does the same for the line under the cursor, after a confirmation
  that says what is replaced.
- A VSAM restore needs free VSAM space on the volume (`IDC3025I INSUFFICIENT SUBALLOCATION DATA
  SPACE` when it is full — the backup existing is not enough).

From the shell — `--dry-run` prints the exact JCL, the safest first step on a new host:

```sh
mvs backup --plan                       # the panel's list, locally
mvs backup --plan --check --save         # what the panel's r does
mvs backup HERC01.LOADLIB --dry-run
mvs backup HERC01.LOADLIB HERC01.PROD.JCL
mvs backup HERC01.LOADLIB@HERC01.LOADLIB.D261208   # explicit target
mvs backup --list HERC01.LOADLIB                    # backups found on the host
```

Config keys: `backup_suffix = D%y%m%d`, `backup_job_card = "//MVSBKP JOB (ACCT),'…',CLASS=A,MSGCLASS=X"`.

`B` in any dataset picker (`:MvsList`, `:MvsExport`, `a` in `:MvsStage`) opens the panel with
those datasets already picked.

## Proving the setup: `:MvsHealthCheck` / `:MvsHealthCheckVerbose`

After writing `.mvs3270`, run **`:MvsHealthCheck`** (quick) or **`:MvsHealthCheckVerbose`**
(full). It works through every layer in order and reports `ok` / `skip` / `FAIL` per check,
with a verdict line — so "can I work on this host?" has an answer in about 20–30 seconds.

Everything it creates lives under `<USER>.MVSCHK` and is **deleted at the end**
(`mvs healthcheck --keep` leaves it for inspection). A `skip` is a host or policy limit (no VSAM
space, no console) — not a failure of the tool. Exit code 7 when a check failed.

| what | quick | full |
|---|---|---|
| config file, password source, emulator binary, mirror root + manifest, `ready_pattern`, `backup_suffix`, login-script syntax | ✔ | ✔ |
| session: connect (TLS), emulator script port, logon → READY (timed), or attach to an existing session when `mode = attach` | ✔ | ✔ |
| TSO command works (`LISTC LEVEL(<user>)` = authorization), `mask` from the config matches something, `LISTDS` attributes | ✔ | ✔ |
| carrier PDS usable (`PO/FB/80`), Hercules console (when enabled) | ✔ | ✔ |
| create a PS, put + get round trip (sha/byte compare) | ✔ | ✔ |
| create a PDS, member upload + download, `RENAME` | ✔ | ✔ |
| backup of the PDS (IEBCOPY) and of the PS (IEBGENER) | ✔ | ✔ |
| zero-byte member round trip | | ✔ |
| mirror round trip in a temp mirror: `export --select`, `status` clean, local edit → `stage --go` → host updated, stale `put` refused (exit 6), `--force` accepted, `forget` | | ✔ |
| VSAM: can the host `DEFINE CLUSTER` here (tries the carrier's volume; `IDC3025I`/`IDC3033I` → **skip** with the IDCAMS message), then VSAM backup + restore, and PO restore | | ✔ |
| cleanup of everything under `USER.MVSCHK.*`, logoff verified (host log `IEF126I` or the logon screen) | ✔ | ✔ |

From the shell:

```sh
mvs healthcheck                 # quick
mvs healthcheck --full          # everything above
mvs healthcheck --keep          # leave <USER>.MVSCHK.* for inspection
mvs --json healthcheck --full   # {"ok":…,"skipped":…,"failed":…,"verdict":…,"checks":[…]}
```

Notes: with `mode = attach` the whole run goes against the borrowed session (no logon, no
logoff check, the session is left logged on). The scratch VSAM volume can be named with
`vsam_volume = TSO001` in `.mvs3270` (or `MVS_VSAM_VOLUME`); without it the carrier's volume is
tried and then plain `DEFINE` (SMS hosts allocate it themselves). Paging of a multi-screen TSO
command is not exercised — the commands the tool runs return in one screen or the pager walked
them; it is not a check of its own.

## Seeing what is running: `:MvsTasks`

Every command shows a task log in a split at the bottom while it runs — `:MvsList`, `:MvsEdit`,
`:MvsInfo`, `:MvsHealth`, `:MvsTso`, the exports and pushes alike — and the log keeps growing
across commands instead of resetting:

```
 MVS tasks — export HERC01.PRACTICE.JCL   done
 q close   c clear   f follow   x cancel the running command
 17:34:36  session  connect 192.168.1.142:3271
 17:34:38  logon    HERC01
 17:34:38  dataset  1/1 HERC01.PRACTICE.JCL
 17:34:39  file     1/3 HERC01.PRACTICE.JCL/FIRST
 17:34:39  get      HERC01.PRACTICE.JCL(FIRST)
 ...
 17:34:40  logoff   HERC01
 17:34:41  ✓ 3 downloaded
```

The lines come from the CLI (`MVS_PROGRESS=1`), which writes `#<event> <text>` to stderr between
every step: session, logon, each dataset, each file, each transfer, logoff. Anything on stderr
that is not an event shows as `! warning`, so a problem is visible where it happened.

| key | does |
|---|---|
| `q` | close the window (the log is kept) |
| `c` | clear it |
| `f` | toggle follow (auto-scroll) |
| `x` | **cancel** the running command |

The split opens **without taking the cursor**: you keep working in whatever buffer you were in. It
stays where it is once opened, and each new command adds a `── command …` separator followed by its
stages, so it doubles as a session history. `c` clears it, `q` closes it (the next command reopens
it), and `tasks_open = false` in `setup()` (or `tasks_open = false` in `.mvs3270`) keeps it closed
until you ask with `:MvsTasks`.

Cancelling is safe by construction: the plugin drops a file, the CLI checks it **between two
items** — never during a transfer — so the current file finishes, the session is logged off
normally (your userid is never left stranded), finished items stay in the manifest, and the
command exits with code 130.

`:MvsTasks` reopens the window at any time. The same state is available as a one-line
statusline item:

```lua
-- Lualine
{ function() return require("mvs3270").status_line() end }
-- or plain
vim.o.statusline = vim.o.statusline .. "%{v:lua.require'mvs3270'.status_line()}"
```

The plugin appends that item to the default `statusline` by itself (`statusline = false` in
`setup()` disables it); with lualine/heirline you add the component instead.

## Commands

Run **`:MvsConfig`** to see the list this build actually registers (`commands : N - Mvs…`). That
is the authoritative answer and it never goes stale; the table below is just orientation.

| Command | Does |
|---|---|
| `:MvsList [mask]` | dataset picker → member picker → opens a buffer |
| `:MvsEdit DS(MEMBER)` | open a member directly |
| `:MvsWrite` / `:w` | upload: conflict guard + two-phase + backup (`!` ignores the guard) |
| `:MvsDiff` | unified diff of buffer vs host copy |
| `:MvsMessages` | diagnostics of the last operation + host console tail |
| `:MvsInfo DS` | RECFM / LRECL / BLKSIZE / DSORG / volume |
| `:MvsDelete DS(MEMBER)` | delete a member |
| `:MvsTso "CMD"` | run a TSO command, output in a scratch window |
| `:MvsSubmit [file]` | submit a JCL deck through the 3505 card reader |
| `:MvsConsole "/d a,l"` | MVS console command via the Hercules HTTP console |
| `:MvsExport [mask]` | bulk get: pick datasets (`l` = into a PDS), download into the mirror |
| `:MvsStatus` | local mirror vs manifest (modified / new / missing / clean) |
| `:MvsSync` / `:MvsSync!` | bulk put: pick changed files, push in one session |
| `:MvsPush` / `:MvsPush!` | save this buffer, then push it (nothing to do if the host already matches) |
| `:MvsPut [file]` / `:MvsPut!` | push one mirrored file without saving anything |
| `:MvsForget [file\|id]` | drop a file/dataset from the mirror (local only, remembered) |
| `:MvsStage` | stage panel: the plan from your folder, `r` checks the host, one `<CR>` to push |
| `:MvsBackup [ds…]` | host-side copies of whole datasets (IEBCOPY/IEBGENER/IDCAMS); `l` history, `R` restore |
| `:MvsHealthCheck` / `:MvsHealthCheckVerbose` | prove the setup end to end (scratch under `USER.MVSCHK`, cleaned up) |
| `:MvsTasks` | task log: what is running, at which stage; `x` cancels safely |
| `:MvsConfig` | effective configuration, mirror root, and the commands this build has |
| `:MvsReload` | re-read `.mvs3270` |
| `:MvsHealth` | connection/logon check (`ok (2000ms)`) |

Creating a dataset is deliberately **not** a plugin command: `mvs alloc HERC01.NEW.PDS --like
HERC01.PRACTICE.JCL` catalogues it (TSO `ALLOCATE … NEW CATALOG`), then `mvs export` registers it
in the mirror — or just drop a folder named like the dataset into the mirror and use `:MvsStage`.

## Keybindings

There are no default mappings — the plugin only defines commands, so nothing collides with your
config. A suggested `<leader>m` set (the same one as in the lazy spec above):

```lua
vim.keymap.set("n", "<leader>ml", "<cmd>MvsList<cr>",   { desc = "MVS: list datasets" })
vim.keymap.set("n", "<leader>me", "<cmd>MvsEdit<cr>",   { desc = "MVS: edit member" })
vim.keymap.set("n", "<leader>mw", "<cmd>MvsWrite<cr>",  { desc = "MVS: write member" })
vim.keymap.set("n", "<leader>mD", "<cmd>MvsDiff<cr>",   { desc = "MVS: diff vs host" })

vim.keymap.set("n", "<leader>mg", "<cmd>MvsExport<cr>", { desc = "MVS: bulk get" })
vim.keymap.set("n", "<leader>mS", "<cmd>MvsSync<cr>",   { desc = "MVS: bulk put (picker)" })
vim.keymap.set("n", "<leader>mp", "<cmd>MvsPush<cr>",   { desc = "MVS: save + push this file" })
vim.keymap.set("n", "<leader>mP", "<cmd>MvsPush!<cr>",  { desc = "MVS: save + force push" })
vim.keymap.set("n", "<leader>mu", "<cmd>MvsPut<cr>",    { desc = "MVS: push this file" })
vim.keymap.set("n", "<leader>mF", "<cmd>MvsForget<cr>", { desc = "MVS: forget a mirrored item" })
vim.keymap.set("n", "<leader>ms", "<cmd>MvsStage<cr>", { desc = "MVS: stage panel" })
vim.keymap.set("n", "<leader>mb", "<cmd>MvsBackup<cr>",{ desc = "MVS: backup panel" })
vim.keymap.set("n", "<leader>mX", "<cmd>MvsDelete<cr>", { desc = "MVS: delete a member" })
vim.keymap.set("n", "<leader>mO", "<cmd>MvsConsole<cr>",{ desc = "MVS: console command" })
vim.keymap.set("n", "<leader>mr", "<cmd>MvsReload<cr>", { desc = "MVS: reload .mvs3270" })

vim.keymap.set("n", "<leader>mm", "<cmd>MvsMessages<cr>", { desc = "MVS: last messages" })
vim.keymap.set("n", "<leader>mh", "<cmd>MvsHealth<cr>",   { desc = "MVS: connection check" })
vim.keymap.set("n", "<leader>mT", "<cmd>MvsTasks<cr>",    { desc = "MVS: task log" })
vim.keymap.set("n", "<leader>mc", "<cmd>MvsConfig<cr>",   { desc = "MVS: config" })
```

Inside a picker (`:MvsExport`, `:MvsSync`):

| key | does |
|---|---|
| `<Space>` | toggle the row (on a dataset: all its members) |
| `j` / `k`, `<Tab>` / `<S-Tab>` | move |
| `a` / `n` | select all / none |
| `i` | invert |
| `<CR>` | run with the selection |
| `q`, `<Esc>` | cancel |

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

`userid IN USE` distinguishes the two causes: if the host log shows a session that was never logged
off, the message says so — *"already has a TSO session (logged on in another terminal?) - use attach
mode or log off that session"*; otherwise it says the session is stranded.

If you see `userid IN USE`, `TOO MANY ATTEMPTS`, `IKT108I WAITING FOR RECONNECT` or a terminal that
answers `INPUT NOT RECOGNIZED`, the TSO address space is holding the session and JES2 cannot cancel
it (`$C … NON-CANCELABLE`). Restart TCAS from the console:

```sh
bin/mvs recover          # drives the Hercules HTTP console for you
```

```
P TSO      -> IKT010D  n USERS ACTIVE, REPLY 'SIC' OR 'FSTOP'
R nn,SIC   -> sessions ended (may ask again: IKT012D — reply 'U')
S TSO      -> IKT007I TCAS ACCEPTING LOGONS
```

Logoff is checked against the *screen* too, so a system without a Hercules console still gets a
verified logoff: set `logged_off_pattern` to what your terminal shows after LOGOFF (for a vendor
VTAM host that is its first screen, e.g. `logged_off_pattern = Velliv|Computing Centre|==>`).
Before sending the command the plugin now escapes whatever panel is on screen (PF3 out of menus,
Clear for a REENTER prompt, Enter as a last resort) and retries once — a failed transfer used to
leave a panel behind, and `LOGOFF` typed into a panel is silently ignored. If the logoff still
cannot be confirmed you get a `✗ fail` line in `:MvsTasks` and a warning notification, because a
userid left logged on matters.

### A member that takes the session down

If a member makes the host drop the connection mid-transfer (`tls: recv: error 10054 …
forcibly closed`, `disconnected`), s3270 is gone and every later transfer fails with a bare
`error`. The export handles it: it records

```
✗ fail   DS(MEMBER): the host dropped the connection while sending it - skipped
note     reconnecting after the connection was dropped
```

reconnects, and carries on with the remaining members. Three such drops stop the run. To stop
trying that member at all:

```sh
mvs forget 'DS(MEMBER)'
```

### When transfers start failing one after another

A run stops by itself after three consecutive transfer failures
(`MVS_MAX_XFER_FAILS`, default 3) — a session in that state fails everything, and grinding
through 200 members only buries the first real error. The manifest is left intact: members that
were already exported keep their hash, so `status` stays truthful and the next export only tries
what is actually missing.

### When a transfer fails and the screen says nothing

```
set MVS_EMULATOR_TRACE=1            # Windows: $env:MVS_EMULATOR_TRACE = '1'
```

restarts the session with `-trace -tracefile`, so s3270 records the IND$FILE exchange. Every
transfer failure also writes a block like this into the log (`mvs log`, or
`%LOCALAPPDATA%\mvs3270\last.log`):

```
--- transfer failure (2026-02-11 14:03:22) ---
action: Transfer(Direction=receive,HostFile='HERC01.PRACTICE.JCL(MYJOB)',LocalFile=C:\…\mvs1f2a.tmp,…)
screen:
 READY  IND$FILE GET 'HERC01.PRACTICE.JCL(MYJOB)' ASCII CRLF
 IND$FILE ended with RC=12
emulator err (…\emulator-4517.err):
trace (last 40):
```

That `action:` line is the exact host file name we asked for — the usual culprit when the same
few members fail every time (a member name the host does not have in that form).

`recover` needs the HTTP console (`http = 8039` on TK5, `8038` on TK4-) and ends **all** TSO
sessions on the system. It is a TSO restart, not a system restart: JES2, VTAM and running batch jobs
are untouched. The manual equivalent is in [`docs/TK5.md`](docs/TK5.md).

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

# project mirror (one session per batch, not one per file)
bin/mvs export [mask] [--select A,B/C] [--exclude A,B/C] [--to DIR] [--force] [--list]
bin/mvs status [--remote] | sync [--select …] [--exclude …] [--force] [--dry-run]
bin/mvs put <path> [--force] | which <path>
bin/mvs forget <id|path>... [--keep-local] [--no-ignore] [--dry-run]

bin/mvs alloc DS [--like DS] [--recfm …] [--lrecl …] [--dir …] [--ps] [--dry-run]

# local files -> MVS (docs/IMPORT.md)
bin/mvs stage  [--to DIR] [--select …] [--exclude …] [--json]
bin/mvs stage [--check | --go] [--to DIR] [--select …] [--exclude …] [--dry-run] [--force]
bin/mvs recover | --json on every command | --config FILE (else .mvs3270 is found upward)
```

One command = one emulator session (logon → work → verified logoff), ~2 s each; bulk commands do the
whole batch inside a single session. The full interface, the exact action sequences and the platform
gotchas are in [`docs/CLI.md`](docs/CLI.md), the mirror in [`docs/MIRROR.md`](docs/MIRROR.md).

## How it works, briefly

MVS 3.8j under TK4- has no TCP/IP stack, so there is no FTP/zOSMF surface: the 3270 session *is* the
API. TSO commands produce the metadata (screen-scraped, with paging), and file movement is IND$FILE
driven through the emulator's `Transfer()` action. TK4- ships IND$FILE, so nothing has to be installed
on the host. Design notes, measured timings and every trap hit on the way are in
[`ARCHITECTURE.md`](ARCHITECTURE.md) and [`m0/NOTES.md`](m0/NOTES.md).

## Roadmap

Open work is tracked in [`docs/TODO.md`](docs/TODO.md): a panel over `mvs stage` (planned), exporting
from libraries with 100+ members without a scrolling picker, and dotted `DS.MEMBER` specs (only
`DS(MEMBER)` works today).

## Tests

Two suites, no configuration needed beyond a host:

```sh
# offline: fake MVS host + fake CLI, no credentials, ~5 s
./test/run-offline.sh

# live: needs a reachable system; creates and deletes temp members
MVS_HOST=192.168.1.142 MVS_PORT=3271 MVS_HTTP=8039 \
MVS_USER=HERC01 MVS_PASS=... ./test/run-live.sh
```

`run-offline.sh` covers the mirror logic (including two-phase rotation and conflict detection against
a simulated host), the plugin's CLI wiring and the picker key handling. `run-live.sh` runs
`smoke` (API list/read/write/delete), `buffer` (`:MvsEdit` → `:w` → read back), `safety` +
`safety2` (hash guard, conflict, force, diff), `diff`, `project` (`.mvs3270` + mask search) and then
a small mirror smoke test. Individual tests:

```sh
nvim --headless --clean --cmd "set rtp+=$PWD" -l test/smoke.lua
```

## Layout

```
plugin/mvs3270.lua         command registration
lua/mvs3270/init.lua       config, API, buffers, mirror flows, autosave
lua/mvs3270/cli.lua        bin/mvs --json subprocess wrapper
lua/mvs3270/buf.lua        member buffers (mvs://, filetype, :w via acwrite)
lua/mvs3270/picker.lua     multi-select picker (datasets/members, changed files)
lua/mvs3270/project.lua    .mvs3270 discovery/parsing
lua/mvs3270/config.lua     defaults, nested groups, per-platform CLI resolution
bin/mvs, lib/session.sh   bash CLI + session primitives (logon, panels, transfers)
lib/mirror.sh             export/status/which/put/sync + the manifest
bin/mvs.ps1, lib/mvs3270-core.ps1  PowerShell CLI + session primitives (Windows)
doc/mvs3270.txt            :help mvs3270
docs/CLI.md                interface spec for any implementation
docs/MIRROR.md             project mirror: layout, manifest, selection
docs/TK5.md                TK5/ISPF logon+logoff, stranded userid recovery, ports
docs/WINDOWS.md            Windows setup and first-run checklist
docs/INVENTORY.md          what exists and what is proven where
ARCHITECTURE.md            design, decisions, roadmap
m0/                        protocol research: spike script, notes, captured screens
test/run-offline.sh        fake host + fake CLI (no credentials)
test/run-live.sh           the whole suite against a real system
```

## License

MIT — see [LICENSE](LICENSE).
