-- =============================================================================
-- T27: v4.1.4 rollback strict prerequisites (local, transactional)
-- File: test/pg/T27_v414_rollback_prereq.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test after the v4.1.4 snapshot.
--
-- This test does NOT execute the rollback. It proves the rollback's documented
-- fail-closed prerequisites are present:
--   * snapshot metadata matches database/version;
--   * snapshot grantee roles exist;
--   * snapshot objects still exist with the same kind/signature.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T27_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

do $$
declare
    v_version text;
    v_db text;
    v_pg text;
    v_missing_roles integer;
    v_missing_objects integer;
begin
    if to_regclass('public._acl_v414_objects') is null
       or to_regclass('public._acl_v414_grants') is null
       or to_regclass('public._acl_v414_default_acls') is null
       or to_regclass('public._acl_v414_meta') is null then
        raise exception 'T27_FAIL_SNAPSHOT_TABLE_MISSING';
    end if;

    select value into v_version from public._acl_v414_meta where key = 'snapshot_version';
    select value into v_db from public._acl_v414_meta where key = 'database_name';
    select value into v_pg from public._acl_v414_meta where key = 'server_version_num';

    if v_version is distinct from '4.1.4' then
        raise exception 'T27_FAIL_VERSION: %', coalesce(v_version,'NULL');
    end if;
    if v_db is distinct from current_database() then
        raise exception 'T27_FAIL_DB: %', coalesce(v_db,'NULL');
    end if;
    if v_pg is distinct from current_setting('server_version_num') then
        raise exception 'T27_FAIL_PG_VERSION: snapshot=% live=%',
            coalesce(v_pg,'NULL'), current_setting('server_version_num');
    end if;

    select count(*) into v_missing_roles
      from public._acl_v414_grants g
     where g.grantee <> 'PUBLIC'
       and not exists (select 1 from pg_roles r where r.rolname = g.grantee);
    if v_missing_roles > 0 then
        raise exception 'T27_FAIL_MISSING_GRANTEE_ROLES: %', v_missing_roles;
    end if;

    select count(*) into v_missing_objects
      from public._acl_v414_objects o
     where (o.kind = 'TABLE' and to_regclass(o.nsp || '.' || o.relname) is null)
        or (o.kind = 'COLUMN' and not exists (
                select 1 from pg_attribute a
                join pg_class c on c.oid = a.attrelid
                join pg_namespace n on n.oid = c.relnamespace
               where n.nspname = o.nsp and c.relname = o.relname
                 and a.attname = o.colname and a.attnum > 0 and not a.attisdropped))
        or (o.kind = 'SEQUENCE' and to_regclass(o.nsp || '.' || o.relname) is null)
        or (o.kind = 'FUNCTION' and to_regprocedure(o.procsig) is null);
    if v_missing_objects > 0 then
        raise exception 'T27_FAIL_MISSING_OBJECTS: %', v_missing_objects;
    end if;

    raise notice 'T27 VERIFY: rollback prerequisites satisfied (version=% db=% pg=%).',
        v_version, v_db, v_pg;
end $$;

rollback;
\echo 'T27 PASS: v4.1.4 rollback prerequisites verified; transaction rolled back.'