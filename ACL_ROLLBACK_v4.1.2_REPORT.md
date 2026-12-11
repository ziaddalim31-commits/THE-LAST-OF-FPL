# ACL v4.1.2 — Rollback / Restore Package (DRAFT)

Status: **PREPARATORY / DRAFT**. No migration file was modified. No SQL was executed.
No connection to production was made.

## Files created

| File | Purpose |
|------|---------|
| `acl_v4.1.2_snapshot.sql` | Captures a **real, restorable** ACL snapshot (normalized grant rows) into `public._acl_v412_objects` / `public._acl_v412_grants`. Run **before** the migration. |
| `player_gameweek_history.migration.v4.1.2-acl.rollback.sql` | Standalone rollback: restores the ACL from the snapshot and verifies exact equality. |
| `test/pg/T19_acl_restore.sql` | Local transactional test: pre-state → snapshot → simulated lockdown → restore → assert equality → rollback. |
| `test/pg/run-t19.ps1` | Local runner for T19 (`00_setup` → `01_apply_v4_1_1` → `T19`). |
| `ACL_ROLLBACK_v4.1.2_REPORT.md` | This report. |

## Why the preflight INFO is not enough

`production_preflight.sql` prints ACL state as INFO only. It is not restorable.
A real snapshot must store, per object, each explicit ACL entry as
**grantee / grantor / privilege / grantable**, plus the object inventory
(table, column, sequence, function). `acl_v4.1.2_snapshot.sql` does exactly that.

## Procedure

1. **Before migration** (target DB, with approval):
   ```powershell
   psql -h <host> -p <port> -U <user> -d <db> -v ON_ERROR_STOP=1 -f .\acl_v4.1.2_snapshot.sql
   pg_dump -h <host> -p <port> -U <user> -d <db> `
     -t public._acl_v412_objects -t public._acl_v412_grants `
     -f acl_v412_snapshot_<db>.sql
   ```
   Also take a full backup / PITR snapshot (required by the candidate header).
2. **Apply** the v4.1.2 migration (separate, approved step).
3. **Rollback if needed** (target DB, with approval):
   ```powershell
   $env:PGOPTIONS = "-c app.acl_expected_env=production -c app.acl_expected_db=<db>"
   psql -h <host> -p <port> -U <user> -d <db> -v ON_ERROR_STOP=1 `
     -f .\player_gameweek_history.migration.v4.1.2-acl.rollback.sql
   Remove-Item Env:\PGOPTIONS -ErrorAction SilentlyContinue
   ```
   For local: `app.acl_expected_env=local_test` (requires `fpl_test @ 127.0.0.1:5433`).

## Test report

### Static verification (performed)
- Read the migration (`player_gameweek_history.migration.v4.1.2-acl.draft.sql`),
  `00_setup.sql`, `T18_acl_lockdown.sql`, and both runners to align scope:
  5 tables, all columns, identity sequences, and overloads of
  `apply_gameweek`, `create_gameweek_preview_token`, `save_gameweek_fixtures`,
  `confirm_gameweek_results`.
- Confirmed the local target is PostgreSQL 17.12 and that `127.0.0.1:5433` is listening.
- Confirmed the new rollback/test files are self-contained and do not `\i` the
  migration (so they cannot accidentally apply it).

### Execution (ATTEMPTED — BLOCKED, NOT PASS)
The runner now uses a secure interactive password flow (private random temp
`pgpass` file with an owner-only ACL, `PGPASSFILE` for the run only, deleted in
`finally`; the password is never stored in the repo, never placed on the command
line, and never printed). `T19` legacy-function grants are conditional on
`to_regprocedure`, so the test does not fail when the legacy overloads are absent.

Actual execution was attempted and is **blocked**:
- `pg_hba.conf` requires `scram-sha-256` for `127.0.0.1/32` (no `trust`).
- No `pgpass.conf` exists in `%APPDATA%\postgresql` or `%USERPROFILE%`.
- An empty password is rejected (`fe_sendauth: no password supplied`).
- The interactive `Read-Host` prompt cannot be answered from this non-interactive
  execution context, so the run stops before any SQL is sent.

Therefore T19 has **not** been executed and is **not** reported as PASS.
Run it in an interactive PowerShell terminal (local `fpl_test` only):
```powershell
Set-Location 'C:\Users\LENOVO\Desktop\ZIAD\THE-LAST-OF-FPL ACTIVE'
powershell -ExecutionPolicy Bypass -File .\test\pg\run-t19.ps1
```
Expected final line:
```
T19 PASS: ACL restore returned live ACL to the pre-migration snapshot; transaction rolled back.
```

## Limitations preventing 100% identical restore

1. **Grantor identity** — `GRANTED BY` (PG16+) is used only when the snapshot
   grantor differs from the executing role. If the restore is run by a role that
   cannot act as the recorded grantor, the grantor may differ from the original.
2. **Role OIDs are not portable** — restore resolves roles by **name**. A role
   missing on the target makes that entry unrestorable (the script raises).
3. **Role memberships** (`pg_auth_members`, INHERIT/SET) are **not** object ACLs
   and are not restored here. The v4.1.2 migration does not change them, so this
   is not a gap for this migration, but it is a gap for a general ACL restore.
4. **Default ACLs** — a NULL `relacl`/`attacl`/`proacl` is restored by removing
   all explicit grants, which yields the owner default. If the owner default was
   altered (e.g. `ALTER DEFAULT PRIVILEGES`), that is not captured.
5. **Owner / object existence** — restore assumes the 5 tables, their columns,
   sequences, and functions still exist with the same names/signatures.
6. **Concurrent grants** — any ACL change made after the snapshot and before the
   rollback is reverted (by design); this is exact restore, not a merge.

## What still blocks approval of v4.1.2

1. No executed, passing T19 report (blocked on local DB password).
2. No off-box dump of the snapshot tables in the repo (procedure documented, not run).
3. No full backup / PITR evidence attached (required by the candidate header).
4. Production `apply_gameweek` body is not independently verified (known residual).
5. PREFLIGHT 9.1 manual `pg_get_functiondef` review not yet recorded.
6. Grantor/`GRANTED BY` behavior on the actual target role set is unverified.

## Safety

- No migration file was modified.
- No SQL was executed.
- No production connection was made.
- The only DB interaction was a read-only local reachability/version check.