# ACL v4.1.4 — Remediation Draft

Status: **DRAFT / NOT EXECUTED**. v4.1.2 and v4.1.3 are untouched.
No production connection. No production SQL. No database was accessed.

## Files created or modified

| File | Change |
|------|--------|
| `player_gameweek_history.migration.v4.1.4-acl.draft.sql` | Remediated v4.1.4 draft: required RPC ACL, definer inventory, version-compatible role paths, safe RLS identity, snapshot prerequisite. |
| `player_gameweek_history.migration.v4.1.4-acl.draft.pre-remediation.sql` | Backup of the original v4.1.4 draft before remediation. |
| `acl_v4.1.4_snapshot.sql` | New v4.1.4 object + default ACL snapshot draft. |
| `player_gameweek_history.migration.v4.1.4-acl.rollback.draft.sql` | New dedicated v4.1.4 rollback draft with strict snapshot prerequisites. |
| `production_preflight.sql` | Added consolidated read-only PREFLIGHT 10; final status is BLOCKED or INCONCLUSIVE, never READY. |
| `test/pg/T22_required_rpc_acl.sql` | Required RPC ACL test. |
| `test/pg/T23_definer_inventory.sql` | SECURITY DEFINER inventory test. |
| `test/pg/T24_membership_matrix.sql` | PG11–17 membership matrix test. |
| `test/pg/T25_rls_allowlist_identity.sql` | Safe RLS policy-role identity test. |
| `test/pg/T26_default_acl_snapshot.sql` | Snapshot/default ACL capture test. |
| `test/pg/T27_v414_rollback_prereq.sql` | Rollback prerequisite test. |
| `test/pg/T28_granted_by_matrix.sql` | GRANTED BY compatibility test. |
| `test/pg/T29_pg11_17_matrix.sql` | PostgreSQL 11–17 catalog compatibility test. |
| `test/pg/T30_snapshot_null_owner.sql` | Snapshot NULL-ACL + ownership integrity test. |
| `test/pg/T31_version_gate.sql` | Major-version gate test incl PG17.12 (170012). |
| `test/pg/run-t22-t29.ps1` | Local PG11–17 matrix runner (T22–T31); prompts for password; never logs it. |
| `test/pg/README.md` | Documented T22–T31 and the matrix runner. |
| `ACL_v4.1.4_CHANGES_REPORT.md` | This report. |

## Implemented remediation

1. **Required RPC EXECUTE**
   - `apply_gameweek` and `create_gameweek_preview_token` are revoked from
     PUBLIC, anon, and authenticated, then granted to service_role.
   - Direct and inherited EXECUTE paths are asserted for required and legacy RPCs.

2. **SECURITY DEFINER inventory (all non-system schemas)**
   - Every SECURITY DEFINER function in any non-system schema is enumerated
     (`nspname !~ '^pg_' and nspname <> 'information_schema'`).
   - The allowlist is EXACT `regprocedure` signatures (not bare names), so an
     unexpected overload fails closed. The five known v4.1.1 definers are:
     `apply_gameweek`, `create_gameweek_preview_token`,
     `assert_gameweek_hold_passed`, `confirm_gameweek_results`,
     `save_gameweek_fixtures`.
   - The two legacy definers (`confirm_gameweek_results`,
     `save_gameweek_fixtures`) are kept as SECURITY DEFINER and exact-signature
     allowlisted (NOT converted to SECURITY INVOKER, because the ACL rollback
     restores ACLs only and could not reverse a prosecdef change); they remain
     fully EXECUTE-revoked from PUBLIC and all client roles.
   - No known definer may be owned by anon/authenticated/service_role.
   - Any unexpected definer or client-role owner raises and rolls back.
   - `extensions.digest(text,text)` is reviewed separately and is never added to
     the definer allowlist.

3. **Version-compatible role paths**
   - PG11–15 uses `pg_has_role(..., 'MEMBER')`.
   - PG16–17 uses `USAGE` or `SET`.
   - The migration uses temporary helper functions; no persistent helper objects.

4. **Safe RLS allowlist identity**
   - PUBLIC is recognized as OID 0 without calling `pg_has_role(..., 0)`.
   - Named policy roles are matched by OID through the version helper.
   - Permissive expressions use an explicit allowlist; unknown predicates fail closed.

5. **Default ACL snapshot/restoration (NULL-preserving)**
   - `acl_v4.1.4_snapshot.sql` captures object ACLs and `pg_default_acl`.
   - Only EXPLICIT ACL entries are captured (`aclexplode(NULL)` yields zero
     rows), so a NULL ACL is preserved as "no grant rows" instead of being
     fabricated from `acldefault`.
   - Object owner and default-ACL `def_obj_owner` are captured for rollback.
   - The dedicated rollback restores both and verifies both.

   **Default-ACL grantor limitation (distinct from Object ACL):** for default
   ACLs, the original grantor cannot always be reproduced. PostgreSQL attributes
   a default-ACL grant to `CURRENT_USER` unless `GRANTED BY` is available and the
   grantor is `CURRENT_USER`; therefore `GRANTED BY CURRENT_USER` is emitted only
   when the recorded grantor is `CURRENT_USER`. A different grantor is recorded as
   a grantor mismatch and exact restoration is not claimed. This limitation is
   specific to default ACLs; the Object ACL grantor rule is described separately
   under "GRANTED BY handling" below.

6. **Dedicated v4.1.4 rollback**
   - Requires the four v4.1.4 snapshot tables, matching database/version metadata,
     existing grantee roles, and existing objects.
   - Fails closed if any in-scope object changed owner or any default-ACL
     namespace changed `defaclrole` since the snapshot.
   - Requires superuser or ownership of every in-scope object/default-ACL namespace.
   - Fails closed on any verification difference.

7. **GRANTED BY handling**
   - PG11–13: no object `GRANTED BY` is emitted.
   - PG14+: `GRANTED BY CURRENT_USER` only when grantor is CURRENT_USER.
   - Other grantors are reported as mismatches; exact restoration is not claimed.

8. **Consolidated preflight**
   - `PREFLIGHT 10` recomputes: server MAJOR version (11..17, so 17.12 passes),
     identity, roles, client-role SUPERUSER rejection, tables, functions,
     all-schema definer inventory (exact signatures, no client owner),
     required/hold/legacy RPC ACLs using EFFECTIVE `has_function_privilege`,
     SELECT, schema USAGE, sequences, snapshot metadata (version/database/
     server_version + non-empty), and default ACL snapshot metadata.
   - Final status is `BLOCKED` on any failed check, otherwise `INCONCLUSIVE`.
   - PREFLIGHT 9.3 remains non-authoritative and requires manual review.
   - The snapshot checks read `public._acl_v414_*`; PREFLIGHT 10 is intended to
     run only after `acl_v4.1.4_snapshot.sql` has been applied.

## Tests created but NOT executed

T22, T23, T24, T25, T26, T27, T28, T29, T30, T31 and `run-t22-t29.ps1` are
drafts. No test was run. No PASS is claimed.

## Static validation

See the final implementation report for the non-SQL static checks performed.
No SQL parser or database connection was used.

## Key references (by section; line numbers shifted after remediation)

- `player_gameweek_history.migration.v4.1.4-acl.draft.sql`
  - Version-compatible helpers and environment/version gate (Section 0)
  - Required/legacy RPC ACL (Section 5) and `assert_gameweek_hold_passed` ACL (Section 5d)
  - SECURITY DEFINER inventory across all non-system schemas (Section 6)
  - RLS/superuser checks (Section 6c) and final assertions (Section 7)
- `acl_v4.1.4_snapshot.sql`
  - Snapshot tables and explicit-ACL-only capture (NULL-preserving)
  - Default ACL capture with `def_obj_owner`
- `player_gameweek_history.migration.v4.1.4-acl.rollback.draft.sql`
  - Strict prerequisites incl object/default-ACL ownership fail-closed
  - Object ACL restore, default ACL restore, verification
  - GRANTED BY rule
- `production_preflight.sql`
  - Consolidated PREFLIGHT 10
- `test/pg/run-t22-t29.ps1`
  - Matrix runner (T22–T31)

## Round 3 corrections (Static Audit follow-up)

- **C1 (pg_temp helpers):** the three `pg_temp._v414_*` helpers are now created
  with an explicit `pg_temp.` schema qualifier in the `CREATE FUNCTION`
  statement, so creation-time resolution matches the `pg_temp.`-qualified call
  sites regardless of the session `search_path` (and the temp schema is
  initialized by the qualified CREATE). The `SET search_path = pg_catalog`
  clauses remain inside the bodies only.
- **C2 (exact-signature allowlist):** §6, T23, and PREFLIGHT 10 `definer_scan`/
  `definer_info` now identify the five known definers by **function OID**
  (`to_regprocedure` with schema-qualified literals), compared with `= any` /
  `<> all` on an `oid[]` (NULLs filtered, coalesced to `'{}'`). This is
  search_path-independent and still fails closed on unexpected overloads and
  unknown SECURITY DEFINER functions.
- **P1.1:** rollback verification now also compares live ACL **nullness**
  (`relacl`/`attacl`/`proacl IS NULL`) against the captured `has_acl`.
- **P1.2:** T30 now covers NULL vs explicit-empty ACL and a revoke/restore
  round-trip for TABLE, COLUMN, SEQUENCE, and FUNCTION.
- **P1.3:** PREFLIGHT 10 reads snapshot metadata through a guarded session-local
  temp table (`_v414_pre_meta`); a missing/invalid snapshot yields an explicit
  FAIL → BLOCKED instead of a query error.
- **P1.4:** PREFLIGHT 10 required/hold/legacy RPC checks now also detect
  NOINHERIT members with a SET-ROLE path (MEMBER always; USAGE/SET on PG16+).
- **P1.5:** T31 is labeled a LOGIC-MIRROR; the authoritative check is
  `Assert-VersionGateStatic` in the runner, which greps the real v4.1.4 files for
  the `/ 10000` + `v_pg_major < 11` / `> 17` gate.
- **P1.6 (support policy):** the FULL local matrix (v4.1.1 harness + T18 +
  T22–T31) is supported on **PostgreSQL 16–17 only**. PG11–15 pass the version
  gate but are not runnable end-to-end (v4.1.1 baseline and T18 require PG16+).

## Static validation performed

- PowerShell parser: `RUNNER PARSE OK` for `test/pg/run-t22-t29.ps1`.
- Lexical balance check (dollar quotes, quotes, comments, parentheses): `OK` for
  all 12 new/modified SQL files.
- Protected-file SHA-256 comparison: v4.1.2 draft, v4.1.2 rollback, v4.1.2
  production candidate, v4.1.2 snapshot, and v4.1.3 draft are unchanged.
- No SQL parser was installed, so no full SQL grammar parse was performed.
- No SQL was executed and no database connection was attempted.

## Safety confirmation

- No SQL was executed.
- No database was accessed.
- Production was not accessed or modified.
- No roles, permissions, Supabase settings, or database state were changed.
- No password or secret was requested, displayed, or stored.

## Status

- v4.1.4 migration: **NOT TESTED**.
- T22–T31: **NOT TESTED**.
- Production readiness: **NOT ESTABLISHED**.
- This draft is **not production-ready**.