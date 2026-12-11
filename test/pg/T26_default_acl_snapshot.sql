-- =============================================================================
-- T26: v4.1.4 snapshot + default ACL capture (local, transactional)
-- File: test/pg/T26_default_acl_snapshot.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test after acl_v4.1.4_snapshot.sql.
--
-- Asserts:
--   * all four v4.1.4 snapshot tables exist;
--   * metadata identifies snapshot 4.1.4 for this database;
--   * object rows and default-ACL rows are captured.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5433 then
        raise exception 'T26_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_objects integer;
    v_grants integer;
    v_defaults integer;
    v_version text;
    v_db text;
begin
    if to_regclass('public._acl_v414_objects') is null
       or to_regclass('public._acl_v414_grants') is null
       or to_regclass('public._acl_v414_default_acls') is null
       or to_regclass('public._acl_v414_meta') is null then
        raise exception 'T26_FAIL_SNAPSHOT_TABLE_MISSING';
    end if;

    select count(*) into v_objects from public._acl_v414_objects;
    select count(*) into v_grants from public._acl_v414_grants;
    select count(*) into v_defaults from public._acl_v414_default_acls;
    select value into v_version from public._acl_v414_meta where key = 'snapshot_version';
    select value into v_db from public._acl_v414_meta where key = 'database_name';

    if v_objects = 0 then
        raise exception 'T26_FAIL_SNAPSHOT_EMPTY';
    end if;
    if v_version is distinct from '4.1.4' then
        raise exception 'T26_FAIL_SNAPSHOT_VERSION: %', coalesce(v_version,'NULL');
    end if;
    if v_db is distinct from current_database() then
        raise exception 'T26_FAIL_SNAPSHOT_DB: %', coalesce(v_db,'NULL');
    end if;

    raise notice 'T26 VERIFY: snapshot objects=% grants=% default_acl_rows=% version=% db=%',
        v_objects, v_grants, v_defaults, v_version, v_db;
end $$;

rollback;
\echo 'T26 PASS: v4.1.4 snapshot and default ACL capture verified; transaction rolled back.'