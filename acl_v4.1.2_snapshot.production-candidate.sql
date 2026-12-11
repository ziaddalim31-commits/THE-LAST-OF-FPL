-- =============================================================================
-- THE LAST OF FPL — ACL v4.1.2 — RESTORABLE ACL SNAPSHOT (PRODUCTION CANDIDATE)
-- File: acl_v4.1.2_snapshot.production-candidate.sql
-- -----------------------------------------------------------------------------
-- STATUS: PRODUCTION CANDIDATE — REVIEW REQUIRED. Run BEFORE v4.1.2 ACL migration.
--         Writes two snapshot tables. Do NOT execute without explicit approval
--         AND a verified database backup / PITR snapshot.
-- Derived from acl_v4.1.2_snapshot.sql. The original snapshot file is preserved.
--
-- ENVIRONMENT GATE (fail closed):
--   app.acl_expected_env must be 'production'.
--   app.acl_expected_db must equal current_database().
-- =============================================================================
\set ON_ERROR_STOP on

do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
begin
    if v_env is null or v_env = '' then
        raise exception 'SNAPSHOT_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env <> 'production' then
        raise exception 'SNAPSHOT_REFUSE: environment "%" is not supported.', v_env;
    end if;
    if v_db is null or v_db = '' or v_db is distinct from current_database() then
        raise exception 'SNAPSHOT_REFUSE: production db mismatch (expected "%", found "%").',
            v_db, current_database();
    end if;
end
$$;

begin;

create table if not exists public._acl_v412_objects (
    id          bigserial primary key,
    kind        text not null,          -- TABLE | COLUMN | SEQUENCE | FUNCTION
    nsp         text not null,
    relname     text not null,          -- table/sequence name, or proname for FUNCTION
    colname     text,                   -- COLUMN only
    procsig     text,                   -- FUNCTION only (regprocedure text)
    owner       text not null,
    has_acl     boolean not null,       -- true when relacl/attacl/proacl was non-null
    captured_at timestamptz not null default now()
);

create table if not exists public._acl_v412_grants (
    id          bigserial primary key,
    object_id   bigint not null references public._acl_v412_objects(id) on delete cascade,
    grantee     text not null,          -- role name, or 'PUBLIC'
    grantor     text not null,
    privilege   text not null,
    is_grantable boolean not null
);

-- Idempotent re-run: clear previous capture.
delete from public._acl_v412_grants;
delete from public._acl_v412_objects;

do $$
declare
    v_tbl  text;
    v_rel  regclass;
    v_owner oid;
    v_col  record;
    v_seq  record;
    v_fn   record;
    v_obj  bigint;
begin
    -- ---- TABLES + COLUMNS ------------------------------------------------
    foreach v_tbl in array array[
        'players','gameweeks','matches','gameweek_byes','player_gameweek_history'
    ] loop
        v_rel := to_regclass('public.' || v_tbl);
        if v_rel is null then
            raise exception 'SNAPSHOT_MISSING_TABLE: public.%', v_tbl;
        end if;
        select relowner into v_owner from pg_class where oid = v_rel;

        insert into public._acl_v412_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('TABLE','public',v_tbl,null,null,
                (select rolname from pg_roles where oid = v_owner),
                (select relacl is not null from pg_class where oid = v_rel))
        returning id into v_obj;

        insert into public._acl_v412_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode(coalesce(
                   (select relacl from pg_class where oid = v_rel),
                   acldefault('r', v_owner))) a
         where a.grantee <> v_owner;

        for v_col in
            select attname, attacl
              from pg_attribute
             where attrelid = v_rel and attnum > 0 and not attisdropped
        loop
            insert into public._acl_v412_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
            values ('COLUMN','public',v_tbl,v_col.attname,null,
                    (select rolname from pg_roles where oid = v_owner),
                    v_col.attacl is not null)
            returning id into v_obj;

            if v_col.attacl is not null then
                insert into public._acl_v412_grants(object_id,grantee,grantor,privilege,is_grantable)
                select v_obj,
                       case when a.grantee = 0 then 'PUBLIC'
                            else (select rolname from pg_roles where oid = a.grantee) end,
                       (select rolname from pg_roles where oid = a.grantor),
                       a.privilege_type, a.is_grantable
                  from aclexplode(v_col.attacl) a
                 where a.grantee <> v_owner;
            end if;
        end loop;
    end loop;

    -- ---- SEQUENCES (identity sequences owned by the 5 tables) ------------
    for v_seq in
        select distinct s.oid, s.relname, n.nspname, s.relowner, s.relacl
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d
            on d.objid = s.oid
           and d.classid = 'pg_class'::regclass
           and d.refclassid = 'pg_class'::regclass
         where s.relkind = 'S'
           and d.refobjid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass)
    loop
        insert into public._acl_v412_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('SEQUENCE',v_seq.nspname,v_seq.relname,null,null,
                (select rolname from pg_roles where oid = v_seq.relowner),
                v_seq.relacl is not null)
        returning id into v_obj;

        insert into public._acl_v412_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode(coalesce(v_seq.relacl, acldefault('S', v_seq.relowner))) a
         where a.grantee <> v_seq.relowner;
    end loop;

    -- ---- FUNCTIONS (all overloads of the in-scope routines) --------------
    for v_fn in
        select p.oid, p.proname, p.oid::regprocedure::text as sig,
               p.proowner, p.proacl
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.prokind = 'f'
           and p.proname in (
               'apply_gameweek',
               'create_gameweek_preview_token',
               'save_gameweek_fixtures',
               'confirm_gameweek_results')
    loop
        insert into public._acl_v412_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('FUNCTION','public',v_fn.proname,null,v_fn.sig,
                (select rolname from pg_roles where oid = v_fn.proowner),
                v_fn.proacl is not null)
        returning id into v_obj;

        insert into public._acl_v412_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode(coalesce(v_fn.proacl, acldefault('f', v_fn.proowner))) a
         where a.grantee <> v_fn.proowner;
    end loop;
end $$;

commit;

-- ---- VERIFY (fail closed) -------------------------------------------------
do $$
declare
    v_tables integer;
    v_columns integer;
    v_sequences integer;
    v_functions integer;
    v_required_functions integer;
    v_bad_grants integer;
    v_duplicate_grants integer;
    v_grant_rows integer;
begin
    select count(*) into v_tables from public._acl_v412_objects where kind = 'TABLE';
    select count(*) into v_columns from public._acl_v412_objects where kind = 'COLUMN';
    select count(*) into v_sequences from public._acl_v412_objects where kind = 'SEQUENCE';
    select count(*) into v_functions from public._acl_v412_objects where kind = 'FUNCTION';

    select count(*) into v_required_functions
      from public._acl_v412_objects
     where kind = 'FUNCTION'
       and relname in ('apply_gameweek','create_gameweek_preview_token',
                       'save_gameweek_fixtures','confirm_gameweek_results');

    select count(*) into v_bad_grants
      from public._acl_v412_grants
     where grantee is null or btrim(grantee) = ''
        or grantor is null or btrim(grantor) = ''
        or privilege is null or btrim(privilege) = '';

    select count(*) into v_duplicate_grants
      from (
        select object_id, grantee, grantor, privilege, is_grantable
          from public._acl_v412_grants
         group by object_id, grantee, grantor, privilege, is_grantable
        having count(*) > 1
      ) d;

    select count(*) into v_grant_rows from public._acl_v412_grants;

    if v_tables <> 5 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: expected 5 TABLE objects, found %', v_tables;
    end if;
    if v_columns = 0 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: no COLUMN objects captured';
    end if;
    if v_sequences < 4 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: expected at least 4 SEQUENCE objects, found %', v_sequences;
    end if;
    if v_functions < 4 or v_required_functions <> 4 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: expected apply/token/legacy functions, found % (% required)',
            v_functions, v_required_functions;
    end if;
    if v_bad_grants <> 0 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: % malformed grant row(s)', v_bad_grants;
    end if;
    if v_duplicate_grants <> 0 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: % duplicate grant row(s)', v_duplicate_grants;
    end if;
    if v_grant_rows = 0 then
        raise exception 'SNAPSHOT_VERIFY_FAILED: snapshot contains zero grants';
    end if;
end
$$;

-- ---- SUMMARY (read-only) --------------------------------------------------
select kind,
       count(*) as objects,
       count(*) filter (where has_acl) as with_explicit_acl
  from public._acl_v412_objects
 group by kind
 order by kind;

select count(*) as grant_rows from public._acl_v412_grants;

\echo 'SNAPSHOT DONE: public._acl_v412_objects / public._acl_v412_grants populated.'
\echo 'NEXT: dump these two tables off-box (pg_dump -t ...) BEFORE applying v4.1.2.'