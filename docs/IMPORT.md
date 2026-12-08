# Importing local files (install material) onto MVS

**Status: implemented** - `mvs stage` / `mvs stage --go` (bash and PowerShell) and the `:MvsStage`
panel. See section 15 for what was verified live and section 10 for the panel. Decisions D1–D9 were taken in the design
discussion of 2026-12-03; D2 was simplified the same day: **there is only one folder** — the
project mirror.

Goal: take files that arrive on the laptop (unzipped install material, JCL, source, procs), drop
them into the project folder, and push them to MVS — creating datasets where needed — with a
visible plan and a way to park files you do not want to send yet.

## 1. Model: the folder *is* the plan

The mirror layout and the import layout are the same thing, so they are the same folder:

```
project/
  .mvs3270
  mvs/                              mirror_root (default "mvs"), the only content folder
    .mvs-mirror.json                what is synced (written by export/upload/put/sync)
    .mvs-hold                       parked paths (D1)
    .mvs-map                        explicit targets and DCB overrides
    HERC01.PRACTICE.JCL/FIRST       exported from MVS, tracked
    HERC01.INSTALL.JCL/HELLO        dropped in from the laptop, not in the manifest yet
    HERC01.LOAD.CNTL                a sequential dataset (file name = dataset name, D7)
    notes.txt                       invalid name -> unmapped, never uploaded until mapped
```

Three cheap inputs describe everything:

| input | where | purpose |
|---|---|---|
| the folder tree | `mvs/…` | what should be on the host |
| `.mvs-hold` | `mvs/.mvs-hold` | paths parked for now (your temporary deselect) — **D1** |
| `.mvs-map` | `mvs/.mvs-map` | explicit targets for local names that are not already valid |

Everything else is derived: the target dataset, the DCB, and whether a file is already synced
(the mirror manifest says so). Nothing can drift, `git diff` shows exactly what changed and what
was parked.

Anything whose name starts with `.` is skipped by the scan (the manifest and the two control
files, `.git`, `.DS_Store`, …). Empty directories are ignored.

Because it is the same folder, an upload is not a one-way trip: after it succeeds the file is an
ordinary mirror file, and `:w`, `:MvsSync`, `:MvsStatus`, `:MvsForget` keep working on it.

## 2. Naming: strict, refuse rather than guess (D3)

A path is uploadable only if its name is already legal MVS:

| item | rule |
|---|---|
| directory name | valid dataset name: 1–8 chars per qualifier, qualifiers separated by `.`, whole name ≤ 44, uppercase `A–Z 0–9 $ # @` |
| file inside a directory | member name = the file name **uppercased**; the extension is dropped when that is what makes it legal (`hello.jcl` → `HELLO`). The file is renamed to the member name **after a successful upload** (never before: a failed transfer must not leave an empty or half-moved file), so the folder becomes canonical |
| file at the root | valid dataset name with at least two qualifiers → sequential dataset |
| anything else | **unmapped**: shown as `[?]`, never uploaded, nothing is mangled |

**Dataset names are never guessed or constructed** - the containing directory is only validated
(and, for a root file, the file name). Only member names are transformed, and only in those two
ways (uppercase, drop an extension that makes the name illegal); nothing is truncated or
invented. A name that is still not legal after that (`notes.txt` at the top level, `a-very-long-
name` inside a PDS) is **unmapped**: shown, never uploaded, with a one-key suggestion the user can
accept into `.mvs-map`.

## 3. `.mvs-map` (explicit overrides)

Plain text, comments with `#`, two line types:

```ini
# local path (relative to the mirror root) = TARGET, or TARGET(MEMBER) for a PDS member
main.cbl                          = HERC01.INSTALL.COBOL(MAIN)
procs/build.jcl                   = HERC01.INSTALL.PROC(BUILD)

# per-dataset DCB override (only used when the dataset has to be created)
dcb HERC01.INSTALL.COBOL = FB 80 27920 DIR 10 TRACKS(10,10)
dcb HERC01.LOAD.CNTL     = FB 80 8000
```

`dcb` is needed only when the defaults (see §5) are wrong, e.g. a JCL library at
`LRECL=80 BLKSIZE=3120` versus a source library at `27920`.

## 4. `.mvs-hold` (deselect without deleting)

One relative path per line, `#` comments allowed. A directory name on its own parks the whole PDS
(`HERC01.INSTALL.COBOL`), a full path parks one member. Toggling a row in the panel just edits
this file, so the hold survives restarts, is diffable, and can be edited by hand.

Holding is *only* about "do not upload now". It never deletes anything, locally or on MVS.

## 5. DCB for datasets that must be created (D8)

Defaults by the dataset's last qualifier:

| qualifier | RECFM / LRECL / BLKSIZE |
|---|---|
| `JCL`, `CNTL`, `CSD`, `JOB` | `FB 80 3120` |
| `COBOL`, `CBL`, `ASM`, `PLI`, `REXX`, `MACLIB` | `FB 80 27920` |
| anything else | `FB 80 8000` |
| sequential (root file) | `FB 80 8000` |

Space `TRACKS(5,5)`, PDS `DIR(10)`. Override per dataset in `.mvs-map` (`dcb …`).

**If the dataset already exists (D5):** read its DCB with `LISTDS` and use the host's values,
with a warning when they differ from the table/override. Never fail because of a DCB mismatch —
the host is the authority.

## 6. Collisions and existing members

- Two local files that would become the same member (only possible through `.mvs-map`, since
  strict naming already forbids the mangling that causes it) are both **held** and flagged; the
  panel shows the pair, nothing is chosen for you (**D4**).
- A member that already exists on the host is **overwritten through the normal two-phase path**
  (temp member → verify → rotate → `RENAME`), with the host version backed up first (**D6**).
- **Conflict guard**: a file that came from the host keeps its manifest hash as the expected
  value, so `upload` refuses it when the host copy changed (exit 7 for the batch, the file is
  reported and skipped) - exactly like `sync`. A brand-new local file has no expectation and is
  simply written. `--force` overrides the guard.
- **Forgotten stays forgotten**: a dataset or member that `:MvsForget` put in the manifest's
  `ignored` list is shown as `[ ] ignored` and is never uploaded, even if the folder is created
  again. Re-export it (or remove the `{"ignored": …}` line) to bring it back.
- Binary content is refused (same check as the mirror), as are files that fail to transfer.

## 7. Sequential datasets (D7)

A root-level file whose name is a valid dataset name is a sequential dataset:

```
HERC01.LOAD.CNTL   ->  ALLOCATE DATASET('HERC01.LOAD.CNTL') NEW CATALOG ... DSORG(PS) ...
                       then IND$FILE PUT
```

Same DCB table, `SPACE(5,5) TRACKS`. Overwrite of an existing PS dataset is direct (no two-phase
rotation — a PS dataset cannot be renamed into place), still with a backup of the host copy and
the same content check afterwards.

## 8. Upload semantics

One CLI invocation = one session = one logon. Order of operations:

1. scan the mirror root, apply `.mvs-hold`, `.mvs-map`, the naming rules and the collision check;
2. build the plan (this is exactly what `mvs stage` prints);
3. for every dataset in the plan: `LISTDS` → exists? use its DCB + warn on mismatch : `ALLOCATE`
   with the table/override DCB;
4. per file: two-phase `PUT` (members) or direct `PUT` (sequential), verify, backup;
5. update `.mvs-mirror.json`, so the uploaded files are normal mirror files afterwards;
6. report: uploaded / held / skipped / failed, exit code `7` if anything failed.

Interrupted runs are safe: allocation is idempotent (exists → reuse), each file is independently
verified, and the manifest is only updated for files that landed. Re-running uploads nothing
(those files are `synced` now).

## 9. CLI (bash first, then PowerShell)

```
mvs stage       [--to DIR] [--select LIST] [--exclude LIST] [--json]      local only
mvs stage --check [--to DIR] [--select LIST] [--exclude LIST] [--json]    + host facts
mvs stage --go  [--to DIR] [--select LIST] [--exclude LIST] [--dry-run] [--force]
```

`--to DIR` overrides the mirror root (same meaning as in `export`/`sync`), it is not a second
concept.

- `stage` reads the folder and the manifest and **nothing else**: no password, no session. That is
  what makes the panel open instantly. Rows carry `"dataset": "-"` (host not looked at) and the
  DCB from `.mvs-map` or the per-qualifier default.
- `stage --check` adds the one `LISTDS` per target that decides `create` vs `exists` and reports
  the real DCB.
- `stage --go` re-runs the host plan and executes it (create the datasets, then two-phase put per
  member).

`--select` takes dataset names and `DS/MEMBER` ids — the same ids the panel shows — so the plugin
can pass the picked rows only.

`--json` row shape:

```json
{ "root": "mvs", "rows": [
  { "local": "HERC01.INSTALL.JCL/HELLO", "target": "HERC01.INSTALL.JCL(HELLO)",
    "kind": "MEM", "state": "upload", "dataset": "exists", "dcb": "FB 80 3120" },
  { "local": "HERC01.INSTALL.COBOL/MAIN", "target": "HERC01.INSTALL.COBOL(MAIN)",
    "kind": "MEM", "state": "upload", "dataset": "create", "dcb": "FB 80 27920" },
  { "local": "HERC01.INSTALL.JCL/OLDPROC", "target": "HERC01.INSTALL.JCL(OLDPROC)",
    "kind": "MEM", "state": "held" },
  { "local": "HERC01.LOAD.CNTL", "target": "HERC01.LOAD.CNTL",
    "kind": "PS", "state": "upload", "dataset": "create", "dcb": "FB 80 8000" },
  { "local": "main.cbl", "target": "HERC01.INSTALL.COBOL(MAIN)",
    "kind": "MEM", "state": "upload", "mapped": true },
  { "local": "notes.txt", "target": "", "state": "unmapped", "suggest": "NOTESTXT" } ] }
```

States: `upload`, `held`, `synced` (hash matches the mirror), `unmapped`, `collision`, `binary`.

## 10. Panel (`:MvsStage`)

A scratch buffer over the mirror root, grouped by dataset. It opens from local information only;
`r` runs `stage --check` and fills in what the host knows:

```
 MVS upload — mvs/                          9 to upload · 1 held · 2 synced · 1 unmapped

 [x] HERC01.INSTALL.JCL/HELLO          upload   → exists              FB 80 3120
 [x] HERC01.INSTALL.JCL/LIST           upload   → exists
 [ ] HERC01.INSTALL.JCL/OLDPROC        held
 [x] HERC01.INSTALL.COBOL/MAIN         upload   → PDS will be created FB 80 27920
 [=] HERC01.PRACTICE.JCL/FIRST         synced
 [?] notes.txt                         unmapped (suggested: NOTESTXT)
```

| key | does |
|---|---|
| `<Space>` | pick / un-pick: screen only, nothing is written |
| `<Space>` on a dataset header | pick / un-pick its whole group |
| `a` | add from the host: mask prompt → existing dataset/member picker → `export --select` into the folder (immediate download; the rows then show as `synced`) |
| `i` | *(dropped: the panel does not invent dataset names - create the folder yourself and drop the files in)* |
| `m` | map the current row to `TARGET` / `TARGET(MEMBER)` (prefilled with the suggestion) → `.mvs-map` |
| `s` | apply the suggestions to every unmapped row, after showing them for confirmation |
| `D` | edit the DCB of the dataset under the cursor → `dcb …` line in `.mvs-map` |
| `u` | undo: drop the panel's own `m`/`D` line (or a hold) for this row/dataset |
| `z` | fold / unfold the dataset under the cursor |
| `/` | filter the visible rows |
| `r` | rescan **and** `stage --check`: host existence + real DCB |
| `<CR>` | save the intent to `.mvs-hold`, then one `mvs stage --go --select …` after a summary confirmation |
| `q` | close |

The panel holds no state of its own: toggles are `.mvs-hold` lines, mappings are `.mvs-map` lines,
`synced` comes from the mirror manifest. That is what keeps it small and fast. The summary line
before `<CR>` reads e.g. *"3 datasets (1 to create), 9 members, 1 conflict — upload?"*.

## 11. Relationship to the mirror

One folder, one manifest, one lifecycle:

1. a file appears in `mvs/` — dropped in by you, or downloaded with `:MvsExport` / the panel's `a`,
2. the first `upload` allocates what is missing and lands it; the manifest is updated → `synced`,
3. later edits go through `:w`, `:MvsSync`, `:MvsStatus`, `:MvsForget` exactly as before.

`upload` reuses `put`'s two-phase code path; it is not a second transfer engine.

## 12. Tests

Offline (fake host, like `test/mirror.sh` / `test/mirror-ps.ps1`):

- scan + plan: valid names upload, invalid unmapped with a suggestion, dotfiles ignored,
  empty dirs ignored, root file → sequential dataset;
- `.mvs-hold` parks a file and a whole directory, and the panel toggle edits the file;
- `.mvs-map` mapping and `dcb` override, and a bad map line is reported, not silently ignored;
- collision (from two mappings to one member) holds both rows and reports them;
- alloc: dataset created with the table DCB, existing dataset reused with its own DCB and a
  warning, PS dataset allocated as `DSORG(PS)`;
- upload: two-phase per member, backup of the replaced host copy, manifest updated, partial
  failure exits 7, binary file refused;
- re-run after success: everything is `synced` and nothing is uploaded twice.

Live (TK5): one mirror with 2 datasets (one existing, one to create), 5 members, one sequential
dataset, one held file, one unmapped file; verify with `LISTDS`/`LISTC` and `mvs read`.

## 13. Phasing

1. **CLI `stage` + `upload`** (bash), incl. alloc-on-demand, hold/map parsing, manifest update,
   offline tests. This is the whole engine.
2. **PowerShell port** of the same two commands, checked against the same offline cases.
3. **`:MvsStage` panel** as a thin view over `stage` (`lua/mvs3270/picker.lua` gains a
   list-with-states variant).
4. Polish: bulk suggestions, DCB editor, `--keep-going`.

## 15. Implementation status and live findings

Implemented (bash): `lib/import.sh`, commands `mvs stage` / `mvs stage --go`, offline tests in
`test/import.sh` (36 assertions against a fake host, part of `test/run-offline.sh`).

Verified live on TK5, end to end:

- scan -> plan -> **create the missing datasets** -> two-phase upload per member -> manifest
  updated (`status` shows the files as clean afterwards);
- strict naming with suggestions, `.mvs-hold`, `.mvs-map` (`path = TARGET(MEMBER)` and
  `dcb DS = ...`), collisions, binary refusal, `--select`, `--dry-run`, `--to`;
- a dataset deleted on the host makes its files `upload` again instead of `synced`.

### How dataset creation works now

TSO cannot do it here, and that is not a TK5 quirk - it is how the interface works:

| attempt | result |
|---|---|
| `ALLOCATE ... RECFM(FB)` / `LRECL(80)` / `LIKE(...)` / `DSORG(PO)` on TK5 | `INVALID KEYWORD` - that TSO accepts only `SPACE`, `TRACKS`, `DIR`, `BLKSIZE` |
| `ALLOCATE ... DIR(10) BLKSIZE(3120)` | accepted, but the dataset comes out with `RECFM=**` and IND$FILE cannot write into it |
| any ALLOCATE with a DCB | does not fit the ~78-character command line, and TSO cannot continue a command (a trailing `+` or a second line are taken as new commands) |
| **JCL job with `IEFBR14` + `VOL=REF=<existing ds>`** | **works**: correct DCB, on the reference volume, writable |

The missing piece was the volume: a batch job has **no default unit/volume**, so a `NEW` dataset
without `VOL=REF` dies at allocation time (`IEF453I`, listing purged immediately, which is why it
looked unexplainable). `VOL=REF` also puts the new dataset on the same volume as the carrier,
which is what you want anyway.

So `mvs alloc` is layered:

1. a plain TSO `ALLOCATE` - works on a system whose TSO accepts the DCB keywords and whose
   command fits (short names, model 5 terminal);
2. a reduced `ALLOCATE` (`SPACE`/`DIR`/`BLKSIZE`) - for a TSO like TK5's, then verified;
3. **a JCL job** - the reliable path: write the JCL as a member of a *carrier* PDS, `SUBMIT`,
   wait for the job's `IEF404I`, `DELETE` the member, verify with `LISTDS`.

The carrier is, in order: `MVS_ALLOC_CARRIER` (env or `.mvs3270`), the first PDS of the mirror
manifest that still exists, or `HERC01.PRACTICE.JCL` / `<user>.PRACTICE.JCL` / `<user>.JCL`.
`MVS_ALLOC_VOLREF` overrides the volume reference (default: the carrier's own dataset).

Every attempt is verified with `LISTDS` (a dataset with `RECFM=**` is considered a failure and is
deleted), so a "successful" TSO command that produced something unusable never reaches the upload.

## 14. Settled and deferred

- **One folder (settled).** The received files live in the mirror root, so an upload keeps them
  tracked. No `upload_root` config key; `--to DIR` already covers the odd case of pointing a single
  run at another folder (then those files are one-way, as with `export --to`).
- Files stay in the folder after a successful upload (they are mirror copies now). An "outbox"
  mode that deletes on success would be a later `--remove` flag, not v1.
- Files that are *modified* relative to the manifest are `upload` rows too (same path), but the
  panel labels them `modified` so it is obvious what changed rather than added.
