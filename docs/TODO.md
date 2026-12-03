# TODO — next sessions

Open items, in the order they were raised. Each one lists what is known today so the work can
start without re-discovering it.

## 1. Install files from the laptop → new datasets on MVS

**Want:** unpack files shipped as plain text on the laptop (install material: JCL, source,
procs), put them in a project folder, and push them to MVS as **new datasets under a chosen
HLQ**, without creating every dataset by hand on the host.

**Why it is not just `sync`:** `sync`/`put` only write to things that already exist (a member of
a known PDS, or a sequential dataset). Allocating a *catalogued* dataset is a host operation:
TSO `ALLOC` creates a dataset, but only the first allocation; the current code never issues
`ALLOC`, and JCL `IEFBR14` jobs are blocked by RAKF on TK4-/TK5 (proven earlier for
`:MvsSubmit`), so the TSO `ALLOCATE` path is the one to explore.

**Done for the common case (v0.8.0):** `:MvsClone SRC DST` in Neovim, `mvs alloc` in both
CLIs. What remains open is the *bulk* case below (importing an arbitrary tree of files that
does not come from an existing dataset).

**Partially done (v0.7.3):** `mvs alloc <ds> [--like DS] [--dry-run]` catalogues a dataset
with a TSO `ALLOCATE`, which was the missing half - the other half (writing a whole tree of
local files into it) is the recipe in the README: `alloc`, `export` the empty dataset to
register it, copy files in, `sync`.

**Shape to decide (still open):**

- a small declarative manifest in the folder, e.g. `mvs-upload.toml` / `.mvsimport`:
  ```ini
  hlq = HERC01.INSTALL
  [[dataset]]
  local = "jcl/*.jcl"        # or a directory -> one member per file
  name  = "{hlq}.JCL"        # PDS, RECFM=FB LRECL=80
  ```
- or infer: a local directory `HERC01.INSTALL.JCL/` → PDS with that name, one member per file.
- commands to design: `mvs import <dir>` (dry-run first: show the ALLOC commands and the
  members), `--hlq`, `--recfm/--lrecl/--blksize`, `--replace`.
- questions: line ending / trailing spaces (JCL columns 73–80), what to do when the dataset
  exists (fail / merge / replace member by member), and whether to reuse the two-phase write for
  members of an existing PDS.
- the same machinery is what `export` of a *new* dataset would need in reverse (`mvs alloc <ds>`).

## 2. Exporting from libraries with 100+ members

**Want:** choosing what to export from a big PDS should not be a 100-row scroll-and-toggle.

**Today:** `:MvsExport` lists every dataset and expands every member, all selected. It works, but
with ~100 members per PDS it is slow to read and painful to prune.

**Ideas to pick from (in likely order of value):**

1. **Filter-as-you-type inside the picker** (`/` narrows the visible rows) — cheapest, helps most.
2. **Collapse PDS rows by default** when the member count is above a threshold
   (`mirror_expand_limit = 40`): the dataset row is one line with `[+] 128 members`; `<Space>`
   or `zo` expands, and expansion does not change the selection.
3. **Pattern based selection** in the picker and on the CLI (`--include 'HERC01.BIG.*'`,
   `--exclude '*/TEST*'`), which also covers the "I only want the JCL members" case.
4. **Unit-based extras**: `--select-new` (members not yet mirrored), `--select-changed`
   (mirror hash differs from the host), `--only-after 2024-01-01` if LISTDS gives a date.
5. Only then: paging/virtualised list (probably unnecessary if filtering exists).

The picker is `lua/mvs3270/picker.lua` (plain buffer + keymaps, no dependency), so filtering and
folding live there; the CLI side needs `--select` to accept globs (`_selected` in `lib/mirror.sh`
currently does exact matching only).

**Also worth measuring:** `export` issues one `LISTDS … MEMBERS` per dataset. For a library with
100+ members that is one command, fine; but `--list` on 50 datasets is 50 TSO commands — worth
checking whether `LISTDS ('A','B','C')` batches, or reading member lists from `LISTC … ALL`.

## 3. `JCL.SAMPLE(HELLO)` style specs in the `:Mvs*` commands

**Checked (v0.6.3):**

| input | result |
|---|---|
| `:MvsEdit HERC01.PRACTICE.JCL(FIRST)` | works, opens `mvs://HERC01.PRACTICE.JCL(FIRST)` |
| `mvs read/hash/write/delete 'HERC01.PRACTICE.JCL(FIRST)'` | works |
| `:MvsEdit HERC01.PRACTICE.JCL.FIRST` (dotted) | **fails**: "cannot read HERC01.PRACTICE.JCL.FIRST" |
| `:MvsInfo`, `:MvsSubmit` args | dataset/file paths only, no member syntax |

So the parenthesised form is fully supported (including in the plugin, `<Space>`-quoted or not);
a **dotted** `DS.MEMBER` is not. It is genuinely ambiguous (a dataset can be called
`A.B.C.D`), so the rule should be a lookup, not a split:

- if the exact name exists as a dataset → treat it as one (current behaviour),
- else split at the last dot and, if the prefix is a PDS that contains that member, use it,
- else fail with both interpretations mentioned.

Also worth doing at the same time: member-aware completion for `:MvsEdit`/`:MvsInfo`/`:MvsDelete`
(complete dataset names, then members), and accepting `'quoted'` specs, because TSO users copy
paste them.

## 4. PowerShell parity — done (v0.7.0)

`bin/mvs.ps1` now matches `bin/mvs`: mirror commands (`export`, `status`, `sync`, `put`,
`which`, `forget`), `recover`, ISPF-aware logon/logoff and the logon route, plus the same
manifest format (a mirror created by one implementation works in the other).

Verified with portable pwsh 7 on Linux against the live TK5: export (6 downloaded, 7
skipped - same as bash), status, put (two-phase), sync with a new member, conflict exit 6,
`--force`, `forget` + ignored list surviving a re-export, `which`, `recover`, and a
cross-implementation test (bash export -> PowerShell put -> bash status clean).

Still to check on the Windows box itself: `s3270.exe`/`wc3270.exe` startup
(`Start-Process -WindowStyle Hidden`), Windows PowerShell 5.1 behaviour, and a path with
spaces/backslashes in a real project folder.

## Known gaps not yet scheduled

- long TSO commands wrap at column 80 (`mvs_tso` does not split them),
- no persistent worker session (`serve`), so bulk work pays one logon per invocation,
- `VB` datasets are skipped rather than round-tripped,
- `:MvsSubmit` cannot allocate through RAKF, so card-reader submit is unusable on this host.
