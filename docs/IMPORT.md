# Importing local files (install material) onto MVS

**Status: agreed design, nothing implemented yet.** Decisions below are locked (D1–D9);
they came out of the design discussion of 2026-12-03.

Goal: take files that arrive on the laptop (unzipped install material, JCL, source, procs),
drop them in the project folder, and push them to MVS — creating datasets where needed —
with a visible plan and a way to park files you do not want to send yet.

## 1. Model: the folder *is* the plan

The mirror layout and the import layout are already the same thing: a directory named with a
full dataset name holds members as files; a file named with a dataset name is a sequential
dataset. So there is **no second folder format and no plan database**. Three cheap inputs
describe everything:

| input | where | purpose |
|---|---|---|
| the folder tree | `<root>/…` | what should be on the host |
| `.mvs-hold` | `<root>/.mvs-hold` | paths parked for now (your temporary deselect) — **D1** |
| `.mvs-map` | `<root>/.mvs-map` | explicit targets for local names that are not already valid |

Everything else is derived: the target dataset, the DCB, and whether a file is already synced
(the existing mirror manifest says so). Nothing can drift, `git diff` shows exactly what
changed and what was parked.

```
incoming/                          upload_root (D2)
  HERC01.INSTALL.JCL/              dataset (directory name, must be valid as-is - D3)
    HELLO                          member (file name, must be valid as-is - D3)
    LIST
  HERC01.LOAD.CNTL                 sequential dataset (file name = dataset name, D7)
  notes.txt                        invalid name -> unmapped, never uploaded until mapped
  .mvs-hold
  .mvs-map
```

Dotfiles are never uploaded and are skipped by the scan. The scan ignores empty directories.

## 2. Naming: strict, refuse rather than guess (D3)

A path is uploadable only if its name is already legal MVS:

| item | rule |
|---|---|
| directory name | valid dataset name: 1–8 chars per qualifier, qualifiers separated by `.`, whole name ≤ 44, uppercase `A–Z 0–9 $ # @` |
| file inside a directory | valid PDS member: 1–8 chars, same alphabet, no dots |
| file at the root | valid dataset name with at least two qualifiers → sequential dataset |
| anything else | **unmapped**: shown as `[?]`, never uploaded, nothing is mangled |

No case folding, no extension stripping, no truncation, no HLQ prefixing. A file called
`main.cbl` is not uploadable; it has to be mapped. To keep that from being tedious the panel
offers a **suggestion** for every unmapped row (`main.cbl` → `MAIN`, `idcams.jcl` →
`IDCAMS`), accepted with one key and written to `.mvs-map`; `s` applies the suggestions to all
unmapped rows at once after showing the list.

`notes.txt` stays unmapped forever unless mapped — which is exactly right for files that are
not meant for MVS.

## 3. `.mvs-map` (explicit overrides)

Plain text, comments with `#`, two line types:

```ini
# local path (relative to the root) = TARGET, or TARGET(MEMBER) for a PDS member
main.cbl                          = HERC01.INSTALL.COBOL(MAIN)
incoming/procs/build.jcl          = HERC01.INSTALL.PROC(BUILD)

# per-dataset DCB override (only used when the dataset has to be created)
dcb HERC01.INSTALL.COBOL = FB 80 27920 DIR 10 TRACKS(10,10)
dcb HERC01.LOAD.CNTL     = FB 80 8000
```

`dcb` is needed only when the defaults (see §5) are wrong, e.g. a JCL library with
`LRECL=80 BLKSIZE=3120` versus a source library at `27920`.

## 4. `.mvs-hold` (deselect without deleting)

One relative path per line, `#` comments allowed. A directory name on its own parks the whole
PDS (`HERC01.INSTALL.COBOL`), a full path parks one member. Toggling a row in the panel just
edits this file, so the hold survives restarts, is diffable, and can be edited by hand.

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

- Two local files that would become the same member (`MAIN` and `main`, or `ABCDEFGH1` and
  `ABCDEFGH2` truncated by nothing — really: `MAIN` + `Main`) are both **held** and flagged;
  the panel shows the pair, nothing is chosen for you (**D4**).
- A member that already exists on the host is **overwritten through the normal two-phase path**
  (temp member → verify → rotate → `RENAME`), with the host version backed up first (**D6**).
  The import has no "expected hash", so this is an intentional overwrite; the backup is the
  safety net, and `.mvs-hold` is where you park something you are not sure about.
- Binary content is refused (same check as the mirror), as are files that fail to transfer.

## 7. Sequential datasets (D7)

A root-level file whose name is a valid dataset name is a sequential dataset:

```
HERC01.LOAD.CNTL   ->  ALLOCATE DATASET('HERC01.LOAD.CNTL') NEW CATALOG ... DSORG(PS) ...
                       then IND$FILE PUT
```

Same DCB table; `SPACE(5,5) TRACKS`. Overwrite of an existing PS dataset is direct (no two-phase
rotation — a PS dataset cannot be renamed into place), still with a backup of the host copy and
the same content check afterwards.

## 8. Upload semantics

One CLI invocation = one session = one logon. Order of operations:

1. scan the folder, apply `.mvs-hold`, `.mvs-map`, the naming rules and the collision check;
2. build the plan (this is exactly what `mvs stage` prints);
3. for every dataset in the plan: `LISTDS` → exists? use its DCB + warn on mismatch : `ALLOCATE`
   with the table/override DCB;
4. per file: two-phase `PUT` (members) or direct `PUT` (sequential), verify, backup;
5. update the mirror manifest, so the uploaded files are normal mirror files afterwards:
   `:MvsStatus` shows them clean, `:w` and `:MvsSync` work on them from then on;
6. report: uploaded / held / skipped / failed, and exit code `7` if anything failed.

Interrupted runs are safe: allocation is idempotent (exists → reuse), each file is independently
verified, and the manifest is only updated for files that landed.

## 9. CLI (bash first, then PowerShell)

```
mvs stage  [dir] [--select LIST] [--exclude LIST] [--all] [--json]
mvs upload [dir] [--select LIST] [--exclude LIST] [--dry-run] [--force]
```

`stage` never touches the host beyond the `LISTDS` used to report existing DCBs; `upload`
re-runs the same plan and executes it. `--select` takes dataset names and `DS/MEMBER` ids, the
same ids the panel shows, so the plugin can call it with the checked rows only.

`--json` row shape:

```json
{ "root": "incoming", "rows": [
  { "local": "HERC01.INSTALL.JCL/HELLO", "target": "HERC01.INSTALL.JCL(HELLO)",
    "kind": "MEM", "state": "upload", "dataset": "exists", "dcb": "FB 80 3120" },
  { "local": "HERC01.INSTALL.COBOL/MAIN", "target": "HERC01.INSTALL.COBOL(MAIN)",
    "kind": "MEM", "state": "upload", "dataset": "create", "dcb": "FB 80 27920" },
  { "local": "HERC01.INSTALL.JCL/OLDPROC", "target": "HERC01.INSTALL.JCL(OLDPROC)",
    "kind": "MEM", "state": "held" },
  { "local": "main.cbl", "target": "HERC01.INSTALL.COBOL(MAIN)",
    "kind": "MEM", "state": "upload", "mapped": true },
  { "local": "notes.txt", "target": "", "state": "unmapped",
    "suggest": "NOTESTXT" } ] }
```

States: `upload`, `held`, `synced` (hash matches the mirror), `unmapped`, `collision`, `binary`.

## 10. Panel (`:MvsUpload [dir]`)

A scratch buffer, one row per candidate file, re-scanned with `r`:

```
 MVS upload — incoming/                    9 to upload · 1 held · 2 synced · 1 unmapped

 [x] HERC01.INSTALL.JCL/HELLO          upload   → exists            FB 80 3120
 [x] HERC01.INSTALL.JCL/LIST           upload   → exists
 [ ] HERC01.INSTALL.JCL/OLDPROC        held
 [x] HERC01.INSTALL.COBOL/MAIN         upload   → PDS will be created   FB 80 27920
 [=] HERC01.PRACTICE.JCL/FIRST         synced
 [?] notes.txt                         unmapped (suggested: NOTESTXT)
```

| key | does |
|---|---|
| `<Space>` | toggle: `upload` ↔ `held` (edits `.mvs-hold`) |
| `a` | add from the host: mask prompt → existing dataset/member picker → `export --select` into the folder (immediate download; the rows then show as `synced`) |
| `m` | map the current row to `TARGET` / `TARGET(MEMBER)` (prefilled with the suggestion) → `.mvs-map` |
| `s` | apply the suggestions to every unmapped row, after showing them for confirmation |
| `D` | edit the DCB of the dataset under the cursor → `dcb …` line in `.mvs-map` |
| `r` | rescan |
| `<CR>` | upload the `[x]` rows: one `mvs upload --select …` call, after a summary confirmation |
| `q` | close (everything is already on disk) |

The panel holds no state of its own: toggles are `.mvs-hold` lines, mappings are `.mvs-map`
lines, `synced` comes from the mirror manifest. That is what keeps it small and fast.

## 11. Relationship to the mirror

Importing and mirroring write the same layout and the same manifest, so a file has one life:

1. dropped into the folder (or downloaded with `a` / `:MvsExport`),
2. first `upload` allocates what is missing and lands it, manifest updated → `synced`,
3. later edits go through `:w`, `:MvsSync`, `:MvsStatus`, `:MvsForget` exactly as before.

`upload` therefore reuses `put`'s two-phase code path; it is not a second transfer engine.

## 12. Tests

Offline (fake host, like `test/mirror.sh` / `test/mirror-ps.ps1`):

- scan + plan: valid names upload, invalid unmapped with a suggestion, dotfiles ignored,
  empty dirs ignored, root file → sequential dataset;
- `.mvs-hold` parks a file and a whole directory, and the panel toggle edits the file;
- `.mvs-map` mapping and `dcb` override, and a bad map line is reported not silently ignored;
- collision holds both rows and reports them;
- alloc: dataset created with the table DCB, existing dataset reused with its own DCB and a
  warning, PS dataset allocated as `DSORG(PS)`;
- upload: two-phase per member, backup of the replaced host copy, manifest updated, partial
  failure exits 7, binary file refused;
- re-run after success: everything is `synced` and nothing is uploaded twice.

Live (TK5): one folder with 2 datasets (one existing, one to create), 5 members, one sequential
dataset, one held file, one unmapped file; verify with `LISTDS`/`LISTC` and `mvs read`.

## 13. Phasing

1. **CLI `stage` + `upload`** (bash), incl. alloc-on-demand, hold/map parsing, manifest update,
   offline tests. This is the whole engine.
2. **PowerShell port** of the same two commands, checked against the same offline cases.
3. **`:MvsUpload` panel** as a thin view over `stage`/`upload` (`lua/mvs3270/picker.lua` gains
   a list-with-states variant).
4. Polish: bulk suggestions, DCB editor, `--keep-going`, maybe a `:MvsImport` alias.

## 14. Open points (not blocking phase 1)

- `upload_root` default: the mirror root (one folder, files stay tracked) — a separate
  `incoming/` would mean uploaded files are not tracked for later `:w` unless the manifest
  learns an explicit `local` path per record. Recommendation: keep them the same for now,
  allow `upload_root` as a config key later.
- After a successful upload the local file stays in the folder (it is a mirror copy now). If you
  want the folder to behave like an "outbox" (delete on success), that is a `--move`/`--remove`
  flag to add later, not in v1.
- Whether `upload` should also treat files that are merely *modified* relative to the mirror as
  `upload` rows (it can, they are the same path) — yes, same as `sync`, but keep the panel row
  state `modified` so it is obvious what changed.
