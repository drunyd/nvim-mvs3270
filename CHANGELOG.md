# Changelog

## 0.1.2

- Logon failures are detected instead of retried: wrong password, `userid IN USE`,
  `TOO MANY ATTEMPTS` and `LOGON REJECTED` abort immediately with exit 3 and the host's own
  message. Previously the logon loop kept pressing Enter, which TSO counts as further attempts and
  can lock the userid with `IKJ605I TSOLOGON TERMINATED`.
- No bogus "may still be logged on" warning when no session was ever established.
- Filetype is inferred from the dataset qualifier as well as the member suffix
  (`HERC01.TEST.COBOL(PAYROLL)` → `cobol`).

## 0.1.1

- Filetype inference from the dataset qualifier (see above).

## 0.1.0

First working version, developed against TK4- (MVS 3.8j, Hercules 4.00) with c3270/s3270 4.5.

- Browse catalogued datasets with masks (`HERC01.*.JCL`, `HERC01.T*`, `HERC01.*.AS?`).
- Open, edit and write back PDS members over IND$FILE.
- Write safety: sha256 conflict guard, two-phase upload (temp → verify → rotate → RENAME with
  rollback), local backups, `:MvsWrite!` to force.
- `:MvsDiff`, `:MvsInfo`, `:MvsDelete`, `:MvsTso`, `:MvsSubmit` (3505 card reader),
  `:MvsConsole` (Hercules HTTP console), `:MvsHealth`.
- Per-folder `.mvs3270` project configuration (host, userid, password source, default mask).
- Diagnostics: every failure leaves the command, error, final screen and host console tail;
  `:MvsMessages` / `bin/mvs log`.
- `bin/mvs` CLI with JSON output and the same operations for shell use.
- Event-driven waits: ~2 s per operation (fixed sleeps removed).
