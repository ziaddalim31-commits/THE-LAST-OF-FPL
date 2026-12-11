-- =============================================================================
-- THE LAST OF FPL — ACL v4.1.2 — RESTORABLE ACL SNAPSHOT (PRE-MIGRATION)
-- File: acl_v4.1.2_snapshot.sql
-- -----------------------------------------------------------------------------
-- STATUS: PREPARATORY / DRAFT. Run BEFORE applying the v4.1.2 ACL migration.
--         Read/write to the target database (creates two snapshot tables).
--         Do NOT run against production without explicit operator approval.
--
-- WHY THIS EXISTS
--   The read-only preflight (production_preflight.sql) only prints ACL state as
--   INFO. INFO output is NOT a restorable backup. This script captures a REAL,
--   restorable snapshot as normalized grant rows that the rollback script can
--   re-apply exactly (grantee / grantor / privilege / grantable per object).
--
-- WHAT IT CREATES (permanent, in the target DB)
--   public._acl_v412_objects  — one row per in-scope object
--   public._acl_v412_grants   — one row per explicit ACL entry (owner excluded)
--
-- IN-SCOPE OBJECTS (exactly what v4.1.2 touches)
--   TABLES   : players, gameweeks, matches, gameweek_byes, player_gameweek_history
--   COLUMNS  : every non-dropped column of those 5 tables
--   SEQUENCES: the identity sequences owned by those 5 tables
--   FUNCTIONS: apply_gameweek, create_gameweek_preview_token,
--              save_gameweek_fixtures, confirm_gameweek_results (all overloads)
--
-- AFTER RUNNING, DUMP THE SNAPSHOT OFF-BOX (do not rely on the live DB alone):
--   pg_dump -h <host> -p <port> -U <user> -d <db> \
--     -t public._acl_v412_objects -t public._acl_v412_grants \
--     -f acl_v412_snapshot_<db>.sql
--   Also take a full schema/data backup or PITR snapshot as required by the
--   production-candidate header.
-- =============================================================================
\set ON_ERROR_STOP on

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