# TODO — next sessions

Open items, in the order they were raised. Each one lists what is known today so the work can
start without re-discovering it.

## 1. Install files from the laptop → new datasets on MVS

**Design agreed** (2026-12-03): see [`IMPORT.md`](IMPORT.md). Summary:

- one folder: the received files live in the mirror root (`mvs/`), so an upload keeps them
  tracked - no second folder, no `upload_root` key;
- the folder *is* the plan: directory name = dataset, file name = member, a root file whose name
  is a valid dataset = sequential dataset (D7);
- names must already be legal MVS — no case folding, no truncation, no prefixing; anything else
  is *unmapped* and never uploaded until mapped (D3), with a one-key suggestion in the panel;
- `.mvs-hold` (plain lines) parks files/datasets temporarily (D1), `.mvs-map` carries explicit
  target mappings and per-dataset DCB overrides;
- a name collision holds both rows and warns (D4); an existing dataset is reused with its own
  DCB and a warning (D5); an existing member is overwritten through the usual two-phase path
  with a backup (D6);
- DCB defaults by qualifier (JCL 80/3120, COBOL/ASM 80/27920, else 80/8000, `TRACKS(5,5)`,
  `DIR(10)`) (D8);
- CLI first (`mvs stage`, `mvs upload`), then the PowerShell port, then the `:MvsUpload` panel as
  a thin view (D9).

**Implemented (v0.9.0):** `mvs stage` / `mvs upload` (bash) with hold, map, collisions, DCB
planning and two-phase upload into existing datasets; offline tests in `test/import.sh`.

**Working (v0.9.1):** dataset creation, via a JCL job with `VOL=REF` (batch has no default
volume - that was the whole problem). Verified live: 3 datasets created and 4 files uploaded in
one `mvs upload`. Details in `docs/IMPORT.md` section 15.

**Next:** the `:MvsUpload` panel (a view over `stage`/`upload`: toggles write `.mvs-hold`,
`m` writes `.mvs-map`, `a` adds datasets from MVS, `<CR>` runs `upload --select`). No adopt
step: the panel does not invent dataset names, you create the folder and drop the files in.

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
