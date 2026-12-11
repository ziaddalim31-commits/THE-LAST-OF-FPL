-- =============================================================================
-- T31: v4.1.4 version-gate arithmetic incl PG17.12 (local, transactional)
-- File: test/pg/T31_version_gate.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test.
--
-- LOGIC-MIRROR TEST: this file re-implements the major-version formula
-- (floor(server_version_num/10000) in 11..17) and asserts it accepts 17.12
-- (170012) and rejects PG18/PG10. It does NOT read the migration file, so it
-- cannot detect a regression in the real gate. The authoritative check against
-- the actual migration is the static assertion Assert-VersionGateStatic in
-- test/pg/run-t22-t29.ps1, which greps the real v4.1.4 files for the
-- `/ 10000` + `>= 11` / `> 17` gate and fails if it is missing or altered.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5433 then
        raise exception 'T31_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_case record;
    v_major integer;
    v_supported boolean;
    v_bad integer := 0;
begin
    -- Representative server_version_num values across the supported matrix.
    for v_case in
        select * from (values
            (110000, true),   -- PG11.0
            (150010, true),   -- PG15.10
            (160000, true),   -- PG16.0
            (160005, true),   -- PG16.5
            (170000, true),   -- PG17.0
            (170012, true),   -- PG17.12 (the regression case)
            (180000, false),  -- PG18 (out of matrix)
            (100000, false)   -- PG10 (out of matrix)
        ) as t(server_version_num, expected_supported)
    loop
        v_major := v_case.server_version_num / 10000;
        v_supported := v_major >= 11 and v_major <= 17;
        if v_supported is distinct from v_case.expected_supported then
            v_bad := v_bad + 1;
            raise notice 'T31_CASE_FAIL: server_version_num=% major=% supported=% expected=%',
                v_case.server_version_num, v_major, v_supported, v_case.expected_supported;
        end if;
    end loop;

    if v_bad <> 0 then
        raise exception 'T31_FAIL_VERSION_GATE: % case(s) mismatched', v_bad;
    end if;

    raise notice 'T31 VERIFY: major-version gate accepts PG11..17 including 17.12 (170012).';
end $$;

rollback;
\echo 'T31 PASS: version gate accepts PG11..17 incl 17.12; transaction rolled back.'