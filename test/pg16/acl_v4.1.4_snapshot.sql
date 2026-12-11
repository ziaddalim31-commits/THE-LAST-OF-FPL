-- =============================================================================
-- THE LAST OF FPL — ACL v4.1.4 — RESTORABLE ACL + DEFAULT ACL SNAPSHOT
-- File: acl_v4.1.4_snapshot.sql
-- -----------------------------------------------------------------------------
-- STATUS: PREPARATORY / DRAFT. Run BEFORE applying the v4.1.4 ACL migration.
--         This file writes four snapshot tables in the target database.
--         Do NOT run against production without explicit operator approval.
--
-- WHAT IT CREATES
--   public._acl_v414_meta          — snapshot identity/version metadata
--   public._acl_v414_objects       — one row per in-scope object
--   public._acl_v414_grants        — one row per explicit object ACL entry
--   public._acl_v414_default_acls  — one row per default ACL entry
--
-- IN-SCOPE OBJECTS
--   TABLES   : players, gameweeks, matches, gameweek_byes, player_gameweek_history
--   COLUMNS  : every non-dropped column of those 5 tables
--   SEQUENCES: identity sequences owned by those 5 tables (deptype = 'i')
--   FUNCTIONS: apply_gameweek, create_gameweek_preview_token,
--              assert_gameweek_hold_passed, save_gameweek_fixtures,
--              confirm_gameweek_results (all overloads)
--
-- DEFAULT ACLs are captured because v4.1.4 revokes object privileges and a
-- rollback must also restore default privileges for future objects.
--
-- ENVIRONMENT GATE (fail closed)
--   app.acl_expected_env must be 'local_test' or 'production'.
--   local_test  => fpl_test @ 127.0.0.1:5434
--   production  => app.acl_expected_db must equal current_database()
--
-- LIMITATIONS
--   * Role OIDs are not portable; snapshot stores role NAMES.
--   * Default-ACL grantor restoration is limited by PostgreSQL: a grant is
--     attributed to CURRENT_USER unless GRANTED BY is available and the grantor
--     is CURRENT_USER. The rollback reports grantor mismatches and fails closed.
--   * Run pg_dump on the four snapshot tables off-box after this script.
-- =============================================================================
\set ON_ERROR_STOP on

begin;

-- ---- Environment gate (fail closed) --------------------------------------
do $$
declare
    v_env text := current_setting('app.acl_expected_env', true);
    v_db  text := current_setting('app.acl_expected_db', true);
    v_pg_version integer := current_setting('server_version_num')::integer;
    v_pg_major integer;
begin
    v_pg_major := v_pg_version / 10000;
    if v_env is null or v_env = '' then
        raise exception 'SNAPSHOT_REFUSE: app.acl_expected_env is not set (fail closed).';
    end if;
    if v_env = 'local_test' then
        if current_database() is distinct from 'fpl_test'
           or inet_server_addr() is distinct from inet '127.0.0.1'
           or inet_server_port() is distinct from 5434 then
            raise exception 'SNAPSHOT_REFUSE: local_test requires fpl_test @ 127.0.0.1:5434 (found % @ %:%)',
                current_database(), inet_server_addr(), inet_server_port();
        end if;
    elsif v_env = 'production' then
        if v_db is null or v_db = '' or v_db is distinct from current_database() then
            raise exception 'SNAPSHOT_REFUSE: production requires app.acl_expected_db = current_database() (found % / expected %)',
                current_database(), v_db;
        end if;
    else
        raise exception 'SNAPSHOT_REFUSE: environment "%" is not supported.', v_env;
    end if;
    if v_pg_major < 11 or v_pg_major > 17 then
        raise exception 'SNAPSHOT_REFUSE: unsupported PostgreSQL major version % (server_version_num %, expected major 11..17)', v_pg_major, v_pg_version;
    end if;
end $$;

create table if not exists public._acl_v414_meta (
    key   text primary key,
    value text not null
);

create table if not exists public._acl_v414_objects (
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

create table if not exists public._acl_v414_grants (
    id          bigserial primary key,
    object_id   bigint not null references public._acl_v414_objects(id) on delete cascade,
    grantee     text not null,          -- role name, or 'PUBLIC'
    grantor     text not null,
    privilege   text not null,
    is_grantable boolean not null
);

create table if not exists public._acl_v414_default_acls (
    id             bigserial primary key,
    def_obj_type   text not null,       -- r | S | f | T | n
    def_obj_schema text not null,       -- schema name, or 'GLOBAL'
    def_obj_owner  text not null,
    grantee        text not null,       -- role name, or 'PUBLIC'
    grantor        text not null,
    privilege      text not null,
    is_grantable   boolean not null,
    raw_defaclacl  text not null
);

-- Idempotent re-run: clear previous capture.
delete from public._acl_v414_grants;
delete from public._acl_v414_default_acls;
delete from public._acl_v414_objects;
delete from public._acl_v414_meta;

insert into public._acl_v414_meta(key, value)
values
    ('snapshot_version', '4.1.4'),
    ('database_name', current_database()),
    ('server_version_num', current_setting('server_version_num')),
    ('captured_at', now()::text),
    ('captured_by', current_user),
    ('environment', current_setting('app.acl_expected_env', true));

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

        insert into public._acl_v414_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('TABLE','public',v_tbl,null,null,
                (select rolname from pg_roles where oid = v_owner),
                (select relacl is not null from pg_class where oid = v_rel))
        returning id into v_obj;

        -- Capture ONLY explicit ACL entries. aclexplode(NULL) yields zero rows,
        -- so a NULL relacl (no explicit ACL) is preserved as "no grant rows"
        -- and has_acl=false. Coalescing with acldefault() would fabricate the
        -- defaults as explicit grants and corrupt the NULL round-trip.
        insert into public._acl_v414_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode((select relacl from pg_class where oid = v_rel)) a
         where a.grantee <> v_owner;

        for v_col in
            select attname, attacl
              from pg_attribute
             where attrelid = v_rel and attnum > 0 and not attisdropped
        loop
            insert into public._acl_v414_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
            values ('COLUMN','public',v_tbl,v_col.attname,null,
                    (select rolname from pg_roles where oid = v_owner),
                    v_col.attacl is not null)
            returning id into v_obj;

            if v_col.attacl is not null then
                insert into public._acl_v414_grants(object_id,grantee,grantor,privilege,is_grantable)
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

    -- ---- IDENTITY SEQUENCES ----------------------------------------------
    for v_seq in
        select distinct s.oid, s.relname, n.nspname, s.relowner, s.relacl
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d
            on d.objid = s.oid
           and d.classid = 'pg_class'::regclass
           and d.refclassid = 'pg_class'::regclass
          where s.relkind = 'S'
            and d.deptype = 'i'
            and d.refobjid in (
                'public.players'::regclass,
                'public.gameweeks'::regclass,
                'public.matches'::regclass,
                'public.gameweek_byes'::regclass,
                'public.player_gameweek_history'::regclass)
    loop
        insert into public._acl_v414_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('SEQUENCE',v_seq.nspname,v_seq.relname,null,null,
                (select rolname from pg_roles where oid = v_seq.relowner),
                v_seq.relacl is not null)
        returning id into v_obj;

        insert into public._acl_v414_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode(v_seq.relacl) a
         where a.grantee <> v_seq.relowner;
    end loop;

    -- ---- FUNCTIONS --------------------------------------------------------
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
               'assert_gameweek_hold_passed',
               'save_gameweek_fixtures',
               'confirm_gameweek_results')
    loop
        insert into public._acl_v414_objects(kind,nsp,relname,colname,procsig,owner,has_acl)
        values ('FUNCTION','public',v_fn.proname,null,v_fn.sig,
                (select rolname from pg_roles where oid = v_fn.proowner),
                v_fn.proacl is not null)
        returning id into v_obj;

        insert into public._acl_v414_grants(object_id,grantee,grantor,privilege,is_grantable)
        select v_obj,
               case when a.grantee = 0 then 'PUBLIC'
                    else (select rolname from pg_roles where oid = a.grantee) end,
               (select rolname from pg_roles where oid = a.grantor),
               a.privilege_type, a.is_grantable
          from aclexplode(v_fn.proacl) a
         where a.grantee <> v_fn.proowner;
    end loop;

    -- ---- DEFAULT ACLs -----------------------------------------------------
    insert into public._acl_v414_default_acls(
        def_obj_type, def_obj_schema, def_obj_owner,
        grantee, grantor, privilege, is_grantable, raw_defaclacl)
    select d.defaclobjtype::text,
           case when d.defaclnamespace = 0 then 'GLOBAL'
                else d.defaclnamespace::regnamespace::text end,
           (select rolname from pg_roles where oid = d.defaclrole),
           case when a.grantee = 0 then 'PUBLIC'
                else (select rolname from pg_roles where oid = a.grantee) end,
           (select rolname from pg_roles where oid = a.grantor),
           a.privilege_type,
           a.is_grantable,
           d.defaclacl::text
      from pg_default_acl d
      cross join lateral aclexplode(d.defaclacl) a;
end $$;

commit;

-- ---- SUMMARY (read-only) --------------------------------------------------
select kind,
       count(*) as objects,
       count(*) filter (where has_acl) as with_explicit_acl
  from public._acl_v414_objects
 group by kind
 order by kind;

select count(*) as grant_rows from public._acl_v414_grants;
select count(*) as default_acl_rows from public._acl_v414_default_acls;

\echo 'SNAPSHOT DONE: public._acl_v414_meta / _objects / _grants / _default_acls populated.'
\echo 'NEXT: dump these four tables off-box (pg_dump -t ...) BEFORE applying v4.1.4.'