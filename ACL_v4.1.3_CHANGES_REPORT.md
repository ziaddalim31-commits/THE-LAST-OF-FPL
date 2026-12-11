# ACL v4.1.3 — Review Draft & Local Test Package

Status: **DRAFT / NOT EXECUTED**. Original v4.1.2 files are untouched.
No production connection. No production SQL.

## Files created

| File | Purpose |
|------|---------|
| `player_gameweek_history.migration.v4.1.3-acl.draft.sql` | New review draft based on v4.1.2 with 6a/6b/6c gap fixes. |
| `test/pg/T20_acl_owner_gaps.sql` | Predicate-level local test for the new owner checks. |
| `test/pg/run-t19-t20.ps1` | Secure local runner: `00_setup` → `01_apply_v4_1_1` → `T19` → `T20`. |
| `ACL_v4.1.3_CHANGES_REPORT.md` | This report. |

## Changes (v4.1.3)

### 6a — schema USAGE
`player_gameweek_history.migration.v4.1.3-acl.draft.sql:398-400`
```sql
if not has_schema_privilege('service_role', 'public', 'USAGE') then
    raise exception 'ACL_FAIL_REQUIRED_SERVICE_SCHEMA_USAGE';
end if;
```
Fails closed if `service_role` cannot reach `public`.

### 6b — owner SELECT / LOCK / digest
`:462-503`
- `SELECT` on `players`, `gameweeks`, `matches`, `gameweek_byes` (covers
  `SELECT ... FOR UPDATE` on `players`). `player_gameweek_history` stays
  INSERT-only.
- `LOCK TABLE public.players`: PostgreSQL has **no grantable `LOCK` privilege**
  and `has_table_privilege(...,'LOCK')` is not valid. The check proves ownership
  or membership:
  ```sql
  v_owner = relowner
  or pg_has_role(v_owner, relowner, 'USAGE')
  or rolsuper
  ```
- `extensions.digest(text,text)` must exist and the owner must have `EXECUTE`.

### 6c — no blind skip when RLS is off
`:616-625`
```sql
if not v_rls then
    if v_tbl <> 'player_gameweek_history'
       and not has_table_privilege(v_owner, v_rel, 'SELECT') then
        raise exception 'ACL_FAIL_NO_RLS_SELECT_MISSING: ...';
    end if;
    continue;
end if;
```
SELECT is still proven when RLS is disabled.

Fail-closed behavior is preserved: every unprovable condition raises.

## Local test design (T20)

`T20_acl_owner_gaps.sql` creates a low-privilege SECURITY DEFINER owner
`t20_low`, strips schema USAGE, table SELECT, sequence privileges, and
`extensions.digest` EXECUTE, then asserts each new predicate detects the gap.
It then grants the privileges and asserts the positive case passes. LOCK is
asserted **false for a non-owner** (by design) and **true for the table owner**
(`postgres`). Everything is in one transaction and rolled back.

## Execution status

**Not executed.** Local `psql` requires an interactive password and no
non-interactive credential is available in this context. Therefore:
- T19/T20 are **not** reported as PASS.
- No SQL was sent to any database.
- No production connection was made.

Run locally (interactive terminal, disposable `fpl_test` only):
```powershell
Set-Location 'C:\Users\LENOVO\Desktop\ZIAD\THE-LAST-OF-FPL ACTIVE'
powershell -ExecutionPolicy Bypass -File .\test\pg\run-t19-t20.ps1
```
Expected markers:
```
T19 VERIFY ... T19 PASS ...
T20 POSITIVE CASES PASS ... T20 PASS ...
```

Previous suites (run separately, local only):
```powershell
powershell -ExecutionPolicy Bypass -File .\test\pg\run-remaining-tests.ps1
powershell -ExecutionPolicy Bypass -File .\test\pg\run-isolated-test.ps1 T18
```
(`run-isolated-test.ps1` accepts T2–T17; T18 is in `run-remaining-tests.ps1`.)

## What still needs production verification (cannot be proven locally)

1. Actual `pg_get_functiondef()` / overload count (PREFLIGHT 9.1).
2. Real owner identity and table ownership.
3. RLS/FORCE RLS and policy expressions.
4. `service_role` schema USAGE and function EXECUTE.
5. `extensions.digest` EXECUTE for the owner.
6. PostgreSQL >= 16 (for `GRANTED BY` in the rollback).
7. Grantor role membership for restore.

## T20 fix (after first run)

- Error: `T20_FAIL_DIGEST_UNEXPECTEDLY_PRESENT` at `T20_acl_owner_gaps.sql:110`.
- Cause: pgcrypto grants `EXECUTE` on `extensions.digest(text,text)` to `PUBLIC`
  by default. Revoking only from `t20_low` leaves the `PUBLIC` path, so
  `has_function_privilege('t20_low', ...)` is still true.
- Fix: T20 now also runs
  `revoke execute on function extensions.digest(text,text) from public;`
  in its transactional setup. The v4.1.3 preflight check is unchanged and
  correct (it tests effective privilege, including PUBLIC).
- Execution: still not run in this context (interactive password required);
  no PASS is claimed.

## Compatibility notes

- `GRANTED BY` is not used by the migration; only the rollback uses it
  (`player_gameweek_history.migration.v4.1.2-acl.rollback.sql:198-201`).
- `LOCK` is intentionally not a privilege string; ownership/membership is used.
- The v4.1.3 draft keeps the same Section 0 local-only gate and the same
  revoke/grant sections as v4.1.2.