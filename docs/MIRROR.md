# Project mirror — local copy of MVS datasets

Goal: mirror a set of MVS datasets into the project folder so they can be browsed and edited as
plain files, then pushed back. One direction per action, metadata-driven.

**Status: implemented in bash and PowerShell** (`lib/mirror.sh` / `lib/mvs3270-mirror.ps1`,
`mvs export|status|sync|put|which|forget`, plugin commands and picker). Both write the same
manifest, so a project mirrored on one platform works on the other.

Offline tests: `test/mirror.sh` (bash, fake host), `test/mirror-ps.ps1` (PowerShell, fake
host), both driven by `test/run-offline.sh`.

## Layout mapping

| MVS object | local form |
|---|---|
| PDS (`DSORG=PO`) | directory named with the **full dotted name**; members are files inside |
| sequential (`DSORG=PS`) | a file named with the full dotted name |
| member names | file name as-is (1–8 chars, uppercase, no dots — no collisions possible) |

- Case is preserved exactly (MVS names are uppercase).
- PDS-folder vs SEQ-file with the same name cannot coexist locally → treat as an error (rare on MVS).
- Non-text datasets (`RECFM=U`, or names like `*.LOADLIB`, `*.OBJ`, `*.LOAD`) are **skipped** and
  recorded as skipped in the manifest.

## Manifest (metadata)

One file at the mirror root, e.g. `mvs/.mvs-mirror.json` — the source of truth for the mapping and
the download-time hashes. **Gitignored** (hashes churn); regenerable with `mvs export`.

```json
{
  "version": 1,
  "root": "mvs",
  "generated": "2026-12-02T15:00:00Z",
  "datasets": [
    {"name": "HERC01.PRACTICE.JCL", "kind": "PO", "recfm": "FB", "lrecl": "80", "blksize": "800", "volser": "TSO002"},
    {"name": "HERC01.PRACTICE.LOG", "kind": "PS", "recfm": "FB", "lrecl": "80", "blksize": "800", "volser": "TSO002"}
  ],
  "files": [
    {"id": "HERC01.PRACTICE.JCL/FIRST", "ds": "HERC01.PRACTICE.JCL", "member": "FIRST",
     "kind": "MEM", "sha256": "…", "bytes": 291, "synced_at": "…"},
    {"id": "HERC01.PRACTICE.LOG", "ds": "HERC01.PRACTICE.LOG", "member": "",
     "kind": "PS", "sha256": "…", "bytes": 84, "synced_at": "…"}
  ],
  "skipped": [
    {"skipped": "HERC01.TEST.LOADLIB", "reason": "recfm=U (not text)"}
  ],
  "ignored": [
    {"ignored": "HERC01.TEST.CNTL", "reason": "forgotten"}
  ]
}
```

One record per line so the bash side can parse it with fixed patterns (no `jq` on the CLI's
path). `files` and `skipped` deliberately use different keys (`id` vs `skipped`): a record type
is identified by its first key, so a skipped dataset can never be mistaken for a file that is
missing locally.

`sha256` = the existing convention (sha256sum of the LF-normalised file), so it matches
`bin/mvs hash` and the plugin's `vim.fn.sha256`.

## Commands

### CLI (`bin/mvs`, later `mvs.ps1`)

| command | what it does |
|---|---|
| `export [mask] [dest]` | **one logon**, then: `LISTC LEVEL(mask)` → per dataset `LISTDS` (kind + attrs, `MEMBERS` if PO) → create dirs → IND$FILE GET each member/SEQ → write manifest → report (got / skipped / failed) |
| `status [dest]` | compare local sha vs manifest sha ("dirty"), and with `--remote` also vs host hash ("stale/conflict"). No uploads. |
| `put <localpath>` | resolve the file via the manifest, two-phase upload + conflict guard, update the manifest sha |
| `forget <id\|path>` | remove from the mirror + remember the decision (`--keep-local`, `--no-ignore`) |
| `sync [dest]` | mass put-back of every dirty file; continue on error; report conflicts; `--force` to overwrite conflicts |

Single-file `read`/`write`/`hash` stay as they are for ad-hoc work.

### `forget <id|path>... [--keep-local] [--no-ignore] [--dry-run]`

Take something back out of the mirror. Local files are deleted (a whole PDS directory for a
dataset), the records are dropped, and the id is appended to the manifest's `ignored` list so a
later `export` with the same mask does not fetch it again. The host is never touched.

`--keep-local` leaves the files on disk (they are still ignored, so `sync` will not push a kept
member back); `--no-ignore` forgets without remembering, so the next export re-creates it.

### Plugin

| command | does |
|---|---|
| `:MvsExport [mask]` | dataset picker (multi-select) → export selected to the mirror |
| `:MvsStatus` | dirty/conflict summary in a scratch buffer |
| `:MvsSync` | run `sync` over the current mirror |
| `:MvsPut` | push the current local file |

`BufWriteCmd` autocmd on manifest-registered files makes plain `:w` upload (toggle in config).

## Selection: bulk get and bulk put are pickers, all-selected by default

Both bulk directions show a list with **everything selected**, and you toggle items before running.
Nothing uploads/downloads until you confirm.

### Get (`:MvsExport`)

Two-level list, expanded from the mask (collapsed summary is one line per dataset):

```
[✓] HERC01.PRACTICE.JCL          PO   4 members
      [✓] HELLO     [✓] LIST     [ ] NOPE     [ ] TST
[ ] HERC01.PRACTICE.LOG          PS
[✓] HERC01.PRACTICE.COBOL        PO   3 members
```

- toggle dataset, member, or whole tree (select-all / invert / filter-as-you-type)
- defaults: every dataset and member selected; binary/`U`/`VB` items arrive **unselected and marked
  skipped** (you can still force them with an explicit toggle)
- already-mirrored-and-identical items show as `=` (still selected; re-download is a no-op unless `--force`)

### Put (`:MvsSync`)

List is derived from `status` — one row per **changed** local file (that is the interesting set), with
all rows selected:

```
[✓] HERC01.PRACTICE.JCL/HELLO      modified
[✓] HERC01.PRACTICE.JCL/LIST       modified
[ ] HERC01.PRACTICE.LOG            conflict (remote changed)  --remote
[✓] HERC01.PRACTICE.COBOL/NEW      new
```

Deselect what you do not want pushed, confirm, and only the selected files are uploaded (still
two-phase, still conflict-guarded, still continuing past individual failures).

### Where the picker lives

- **Plugin**: native picker (fzf/dressing-style window or a buffer with keymaps) — the primary UI.
  Rows carry an ID; the plugin passes the final list to the CLI, it does not loop itself.
- **CLI**: non-interactive by default so it stays scriptable —
  `mvs export 'MASK' --select A,B/C --exclude X` and `mvs sync --select path1,path2`.
  Plus a minimal built-in `--pick` mode (numbered stdin menu, no extras) for people not using Neovim.
- **Contract**: selection is a plain list of dataset names / `DATASET/MEMBER` ids passed to a
  *single* CLI invocation, which then runs the whole batch in one session.

## Performance model (the thing that decides everything)

Each CLI invocation today is one ~2 s session. A mirror of 20 PDS × 10 members is ~200 transfers,
so **all bulk work must run inside a single session**. Therefore `export`/`sync` are single CLI
processes that log on once and loop internally — the plugin calls them once, never per file.

Cost: `LISTC LEVEL` (1 paged command) + `LISTDS` per dataset (N) + one IND$FILE GET per member/SEQ.
This is still N+1 for metadata, so hundreds of datasets get slow; the optimisation path is to read
DCB attributes from `LISTC LEVEL(...) ALL` instead of `LISTDS` if it proves to carry DSORG (to be
verified), or a single IDCAMS `LISTCAT` job. Not needed for v1.

## Implementation notes (bash)

- `lib/mirror.sh`; the single-file upload path is shared with `write` (`mirror_put_one`), so
  two-phase, the conflict guard and the host backups behave identically.
- The manifest is line-oriented JSON written by us and parsed with fixed patterns — no `jq`
  dependency on the CLI side.
- Empty TSV fields are written as `-`: a tab is IFS whitespace, so `read` collapses adjacent
  empty fields and shifts every column. (Cost one debugging session; do not "clean it up".)
- `export --list` produces picker detail (kind, recfm, members) in the same session.
- `which` exists so the plugin does not re-implement path→MVS-name mapping.
- Binary (`RECFM=U`/`VB`) datasets are recorded in `skipped`, never transferred.

## Fidelity rules (inherited from the existing CLI)

- LF normalisation, CRLF stripped; sha256 as above.
- sequence numbers in columns 73–80 kept (existing `keep` policy).
- two-phase write + conflict guard + local backup on every `put`.
- FB records only for v1; `VB` flagged and skipped (round-trip not yet proven).

## Decisions (locked)

1. **Mirror root**: configurable subfolder, default `mvs/` (`mirror_root = "mvs"`).
1b. **`forget` only ever touches the mirror.** The argument is resolved to a dataset or
   `DS/MEMBER` id and validated as one; `../x`, an absolute path or a symlinked directory that
   points outside the mirror is refused with exit 2, before anything is deleted or recorded.
   A path *inside* the mirror is still accepted (that is what `:MvsForget` on a buffer passes).

2. **Auto-save (opt in)**: `mirror_autosave = true` makes `:w` on a mirrored file upload it. The
   default is `false`: saving is local, and pushing is explicit — `:MvsPush` (`<leader>mp`, or
   `:MvsPush!` to force), which saves the buffer first and skips the transfer when the manifest
   says the host copy is already identical.
3. **Overwrite on export**: overwrite when the local file differs, keeping a local backup.
4. **Binary members**: skip and record as skipped in the manifest.
5. **Manifest**: gitignored (`mvs/.mvs-mirror.json`), regenerable.
6. **Remote-conflict check on `sync`**: off by default; `--remote` opt-in.
7. **`VB` datasets**: deferred — v1 mirrors `FB` only and records `VB`/`U` as skipped.

## Connection & config — `.mvs3270` is unchanged and reused

The mirror adds **no new connection mechanism**. It uses the existing `.mvs3270` exactly as today:
`host`, `port`, `http`, `http_check`, `user`, `pass`/`pass_env`/`pass_cmd`, `model`, and
`mode = worker | attach` + `attach_port`.

- `worker` (standalone dedicated connection) — the bulk `export`/`sync` CLI logs on itself and loops
  inside that one session. The recommended mode for large mirrors (nothing else is disturbed).
- `attach` — the bulk command borrows your existing emulator session for its whole run; your c3270
  window is driven for the duration (fine for small mirrors, tedious for big ones).

The only additions are **mirror-scoped** keys, which sit alongside the connection keys in the same
file (no second config file):

```ini
mirror_root      = mvs      # where datasets are mirrored
mirror_autosave  = false    # opt in: :w on a mirrored file uploads
mirror_check_remote = false # per-file remote hash on :MvsSync (--remote equivalent)
```

## Resolved during planning (no input needed)

- manifest schema and location (above)
- DSORG discovery: `LISTC LEVEL` for names + `LISTDS` per dataset, one session
- continue-on-error with a per-item report for `export`/`sync`
- uppercase preservation; no `.gitkeep` for empty PDS (the manifest records them)
- exit code `7` = "completed with some failures" for bulk commands
- PowerShell parity: same commands/JSON, implemented after the bash version
