# v4.1.4 Production Candidate Report

## Scope
- Prepared independent v4.1.4 production candidates from the preserved DRAFTs.
- No DRAFT file was modified.
- No production DDL/DML/GRANT/REVOKE was executed.
- Production was not connected during this package run.

## Files Created
- `acl_v4.1.4_snapshot.production-candidate.sql`
- `player_gameweek_history.migration.v4.1.4-acl.production-candidate.sql`
- `player_gameweek_history.migration.v4.1.4-acl.rollback.production-candidate.sql`
- `test/scratch/05_verify_v414_snapshot.sql`
- `test/scratch/06_verify_v414_acl.sql`
- `test/scratch/07_verify_v414_rollback.sql`
- `test/scratch/08_setup_manual_definer.sql`
- `test/scratch/run-scratch-v414-test.ps1`

## Files Modified
- `production_preflight.sql`
  - `identity_sequences` expected count corrected from 4 to 5.
  - `seq_expected` now includes `players_id_seq`.
  - `definer_inventory` now classifies Supabase platform definers separately.
  - `public.is_site_admin()` remains `INCONCLUSIVE` for manual security review.
  - Guarded column-privilege checks so missing columns fail as missing-column findings instead of aborting the preflight.
- `test/scratch/00_setup.sql`
  - `players.id` is now an identity column, matching production shape.

## Candidate Safety Changes
- Snapshot candidate:
  - Production-only environment gate.
  - Requires `app.acl_expected_env=production` and matching `app.acl_expected_db`.
  - Post-capture verification of metadata, object counts, and malformed rows.
- Migration candidate:
  - Production-only environment gate.
  - Requires a populated v4.1.4 snapshot.
  - SECURITY DEFINER classification:
    - exact v4.1.1 workflow definers allowed;
    - `pgbouncer`, `storage`, `vault` platform definers allowed and counted;
    - `public.is_site_admin()` allowed only with `app.allow_v414_manual_definers=true`;
    - unknown definers fail closed.
- Rollback candidate:
  - Production-only environment gate.
  - Restores the ACL state captured by the v4.1.4 snapshot.

## Scratch Test Evidence
Runner: `test/scratch/run-scratch-v414-test.ps1`

Final scratch DB: `fpl_scratch_v414_20261201_181147`

All steps passed:

- `v414_00_create_db`
- `v414_01_setup`
- `v414_02_v411_candidate`
- `v414_03_v412_snapshot`
- `v414_04_v412_acl`
- `v414_05_manual_definer`
- `v414_06_snapshot`
- `v414_07_verify_snapshot`
- `v414_08_preflight`
- `v414_09_migration`
- `v414_10_verify_acl`
- `v414_11_rollback`
- `v414_12_verify_rollback`

Result: `ALL_V414_SCRATCH_TESTS_PASS`

Regression runner: `test/scratch/run-scratch-test.ps1`

Final regression scratch DB: `fpl_scratch_v411_20261201_181008`

Result: `ALL_SCRATCH_TESTS_PASS`

## Compatibility
- v4.1.4 snapshot captured 5 tables, 41 columns, 5 identity sequences, and 5 functions.
- v4.1.4 migration ran after v4.1.1 and v4.1.2.
- v4.1.4 rollback restored the captured v4.1.2-era ACL state.
- v4.1.1/v4.1.2 scratch regression remained green.

## Production Readiness
- Status: **NO-GO**.
- No GO is issued by this report.
- Production preflight was not rerun after the read-only preflight edits.
- Required before any production execution:
  - operator review of this report;
  - fresh verified backup / PITR snapshot;
  - manual security review of `public.is_site_admin()`;
  - explicit approval to run the production candidates.