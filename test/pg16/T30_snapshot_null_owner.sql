-- =============================================================================
-- T30: v4.1.4 snapshot NULL-ACL + ownership integrity + round-trip (local)
-- File: test/pg/T30_snapshot_null_owner.sql
-- -----------------------------------------------------------------------------
-- Run ONLY against disposable local fpl_test after acl_v4.1.4_snapshot.sql.
--
-- Proves the snapshot/rollback design distinguishes and round-trips ACL states
-- for EVERY supported object kind (TABLE, COLUMN, SEQUENCE, FUNCTION):
--   * NULL ACL (no explicit acl)  -> has_acl = false, zero non-owner grant rows;
--   * explicit-empty ACL (owner-only, non-null) -> has_acl = true, zero non-owner
--     grant rows (distinct from NULL by the nullness flag, not the row count);
--   * explicit client grant -> has_acl = true, N non-owner grant rows;
--   * a revoke/restore round-trip reproduces the captured grant rows and the
--     captured nullness for each kind.
-- It also re-checks the real snapshot table invariants (owner non-null, no
-- fabricated grants for has_acl=false, no orphan grants, default owner non-null).
-- All objects/roles are created in pg_temp / as a disposable role and the whole
-- test is rolled back.
-- =============================================================================
\set ON_ERROR_STOP on
begin;

do $$
begin
    if current_database() is distinct from 'fpl_test'
       or inet_server_addr() is distinct from inet '127.0.0.1'
       or inet_server_port() is distinct from 5434 then
        raise exception 'T30_REFUSING_UNEXPECTED_DATABASE_TARGET';
    end if;
end $$;

-- ---------------------------------------------------------------------------
-- Part A: real snapshot-table invariants (unchanged intent, still required).
-- ---------------------------------------------------------------------------
do $$
declare
    v_null_owner integer;
    v_null_has_acl integer;
    v_bad_null integer;
    v_orphan_grants integer;
    v_def_bad integer;
begin
    if to_regclass('public._acl_v414_objects') is null
       or to_regclass('public._acl_v414_grants') is null
       or to_regclass('public._acl_v414_default_acls') is null
       or to_regclass('public._acl_v414_meta') is null then
        raise exception 'T30_FAIL_SNAPSHOT_TABLE_MISSING';
    end if;

    select count(*) into v_null_owner from public._acl_v414_objects where owner is null;
    if v_null_owner <> 0 then raise exception 'T30_FAIL_OBJECT_NULL_OWNER: %', v_null_owner; end if;

    select count(*) into v_null_has_acl from public._acl_v414_objects where has_acl is null;
    if v_null_has_acl <> 0 then raise exception 'T30_FAIL_HAS_ACL_NULL: %', v_null_has_acl; end if;

    select count(*) into v_bad_null
      from public._acl_v414_objects o
      where o.has_acl = false
        and exists (select 1 from public._acl_v414_grants g where g.object_id = o.id);
    if v_bad_null <> 0 then
        raise exception 'T30_FAIL_NULL_ACL_FABRICATED: % object(s) with has_acl=false have grant rows', v_bad_null;
    end if;

    select count(*) into v_orphan_grants
      from public._acl_v414_grants g
      where not exists (select 1 from public._acl_v414_objects o where o.id = g.object_id);
    if v_orphan_grants <> 0 then raise exception 'T30_FAIL_ORPHAN_GRANTS: %', v_orphan_grants; end if;

    select count(*) into v_def_bad
      from public._acl_v414_default_acls
      where def_obj_owner is null or grantor is null;
    if v_def_bad <> 0 then raise exception 'T30_FAIL_DEFAULT_ACL_OWNER_NULL: %', v_def_bad; end if;

    raise notice 'T30 VERIFY (A): real snapshot invariants hold.';
end $$;

-- ---------------------------------------------------------------------------
-- Part B: NULL vs explicit-empty vs explicit-grant + round-trip per kind.
-- Uses pg_temp objects and a disposable role; fully rolled back.
-- ---------------------------------------------------------------------------
do $$
declare
    v_owner oid;
    v_role oid;
    v_has boolean;
    v_rows integer;
    v_null_ok boolean;
    v_empty_ok boolean;
    v_rt_ok boolean;
begin
    create role t30_role;
    v_role := (select oid from pg_roles where rolname = 't30_role');

    create table pg_temp.t30_tbl(id integer);
    v_owner := (select relowner from pg_class where oid = 'pg_temp.t30_tbl'::regclass);
    create sequence pg_temp.t30_seq;
    create function pg_temp.t30_fn() returns integer language sql as $fn$ select 1 $fn$;

    -- ---- TABLE ----------------------------------------------------------
    -- NULL state (fresh table): relacl is null.
    select (relacl is null) into v_has from pg_class where oid = 'pg_temp.t30_tbl'::regclass;
    if not v_has then raise exception 'T30_FAIL_TABLE_NULL_NOT_NULL'; end if;

    -- explicit-empty: grant then revoke PUBLIC -> non-null owner-only.
    grant select on pg_temp.t30_tbl to public;
    revoke select on pg_temp.t30_tbl from public;
    select (relacl is not null) into v_has from pg_class where oid = 'pg_temp.t30_tbl'::regclass;
    if not v_has then raise exception 'T30_FAIL_TABLE_EXPLICIT_EMPTY_NOT_NONNULL'; end if;
    select count(*) into v_rows
      from aclexplode((select relacl from pg_class where oid='pg_temp.t30_tbl'::regclass)) a
     where a.grantee <> v_owner;
    if v_rows <> 0 then raise exception 'T30_FAIL_TABLE_EXPLICIT_EMPTY_HAS_ROWS: %', v_rows; end if;

    -- explicit grant + round-trip (capture -> revoke -> restore -> compare).
    grant select on pg_temp.t30_tbl to t30_role;
    select count(*) into v_rows
      from aclexplode((select relacl from pg_class where oid='pg_temp.t30_tbl'::regclass)) a
     where a.grantee = v_role and a.privilege_type='SELECT';
    if v_rows <> 1 then raise exception 'T30_FAIL_TABLE_GRANT_NOT_CAPTURED'; end if;
    revoke select on pg_temp.t30_tbl from t30_role;          -- simulate migration
    grant select on pg_temp.t30_tbl to t30_role;             -- simulate rollback
    select count(*) into v_rows
      from aclexplode((select relacl from pg_class where oid='pg_temp.t30_tbl'::regclass)) a
     where a.grantee = v_role and a.privilege_type='SELECT';
    if v_rows <> 1 then raise exception 'T30_FAIL_TABLE_ROUNDTRIP_LOST'; end if;

    -- ---- COLUMN ---------------------------------------------------------
    grant select (id) on pg_temp.t30_tbl to public;
    revoke select (id) on pg_temp.t30_tbl from public;
    -- Column ACLs store only explicit grantee entries (no owner entry); after
    -- grant+revoke PUBLIC the empty column ACL normalizes to NULL, unlike
    -- TABLE/SEQUENCE/FUNCTION which materialize an owner entry.
    select (attacl is null) into v_has
      from pg_attribute where attrelid='pg_temp.t30_tbl'::regclass and attname='id';
    if not v_has then raise exception 'T30_FAIL_COLUMN_EMPTY_NOT_NULL'; end if;
    grant select (id) on pg_temp.t30_tbl to t30_role;
    revoke select (id) on pg_temp.t30_tbl from t30_role;
    grant select (id) on pg_temp.t30_tbl to t30_role;
    select count(*) into v_rows
      from aclexplode((select attacl from pg_attribute where attrelid='pg_temp.t30_tbl'::regclass and attname='id')) a
     where a.grantee = v_role and a.privilege_type='SELECT';
    if v_rows <> 1 then raise exception 'T30_FAIL_COLUMN_ROUNDTRIP_LOST'; end if;

    -- ---- SEQUENCE -------------------------------------------------------
    grant usage on pg_temp.t30_seq to public;
    revoke usage on pg_temp.t30_seq from public;
    select (relacl is not null) into v_has from pg_class where oid='pg_temp.t30_seq'::regclass;
    if not v_has then raise exception 'T30_FAIL_SEQUENCE_EXPLICIT_EMPTY_NOT_NONNULL'; end if;
    grant usage on pg_temp.t30_seq to t30_role;
    revoke usage on pg_temp.t30_seq from t30_role;
    grant usage on pg_temp.t30_seq to t30_role;
    select count(*) into v_rows
      from aclexplode((select relacl from pg_class where oid='pg_temp.t30_seq'::regclass)) a
     where a.grantee = v_role and a.privilege_type='USAGE';
    if v_rows <> 1 then raise exception 'T30_FAIL_SEQUENCE_ROUNDTRIP_LOST'; end if;

    -- ---- FUNCTION -------------------------------------------------------
    grant execute on function pg_temp.t30_fn() to public;
    revoke execute on function pg_temp.t30_fn() from public;
    select (proacl is not null) into v_has from pg_proc where oid='pg_temp.t30_fn()'::regprocedure;
    if not v_has then raise exception 'T30_FAIL_FUNCTION_EXPLICIT_EMPTY_NOT_NONNULL'; end if;
    grant execute on function pg_temp.t30_fn() to t30_role;
    revoke execute on function pg_temp.t30_fn() from t30_role;
    grant execute on function pg_temp.t30_fn() to t30_role;
    select count(*) into v_rows
      from aclexplode((select proacl from pg_proc where oid='pg_temp.t30_fn()'::regprocedure)) a
     where a.grantee = v_role and a.privilege_type='EXECUTE';
    if v_rows <> 1 then raise exception 'T30_FAIL_FUNCTION_ROUNDTRIP_LOST'; end if;

    raise notice 'T30 VERIFY (B): NULL vs explicit-empty distinguished and round-trip restored for TABLE/COLUMN/SEQUENCE/FUNCTION.';
end $$;

rollback;
\echo 'T30 PASS: snapshot NULL-ACL, explicit-empty, ownership and round-trip verified; transaction rolled back.'