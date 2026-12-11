-- ============================================================================
-- THE LAST OF FPL — v4.1.4 ACL MIGRATION — CONSOLIDATED READ-ONLY PRODUCTION PREFLIGHT
-- File: production_preflight.sql
-- Contents (verbatim, in order):
--   PREFLIGHT 0–5     (identity, tables, ACLs, sequences, legacy RPCs)
--   PREFLIGHT 6a–6b   (apply_gameweek identity, definer privilege/RLS/sequences)
--   PREFLIGHT 6c      (role existence, memberships, SET-ROLE write paths)
--   PREFLIGHT 7–9     (existing SELECT, schema USAGE, definition/sequence review)
--   PREFLIGHT 10      (consolidated readiness — never READY; manual review required)
-- READ-ONLY. SELECT / catalog inspection only. No SET/GRANT/REVOKE/DDL/DML,
-- temp objects, transaction changes, or application function execution.
-- Do NOT execute against Production from this session.
-- ============================================================================


-- ============================================================================
-- READ-ONLY PRODUCTION PREFLIGHT (SELECT only; no SET/GRANT/REVOKE/DDL/temp/txn)
-- GUC setup (connection-time, NOT via SQL):
--   PGOPTIONS="-c app.acl_expected_env=production -c app.acl_expected_db=<exact_db>" \
--     psql -h <host> -p <port> -U <role> -d <db> -f preflight.sql
-- If GUCs are unset, PREFLIGHT 0 returns INCONCLUSIVE.
-- ============================================================================

-- PREFLIGHT 0 — IDENTITY
select current_database() as db_name, current_user as exec_role,
       session_user as session_role,
       inet_server_addr() as host_addr, inet_server_port() as host_port,
       current_setting('app.acl_expected_env', true) as expected_env,
       current_setting('app.acl_expected_db',  true) as expected_db,
       case
         when current_setting('app.acl_expected_env', true) is null
           or current_setting('app.acl_expected_db', true) is null then 'INCONCLUSIVE'
         when current_database() = current_setting('app.acl_expected_db', true)
          and current_setting('app.acl_expected_env', true) = 'production' then 'PASS'
         else 'FAIL'
       end as status;

-- PREFLIGHT 1 — TABLES + REVOKE AUTH + missing + relkind
with expected(tbl) as (values ('players'),('gameweeks'),('matches'),('gameweek_byes'),('player_gameweek_history'))
select e.tbl,
       (c.oid is null) as missing,
       (c.oid is not null and c.relkind not in ('r','p')) as bad_relkind,
       c.relkind, c.relrowsecurity, c.relforcerowsecurity,
       c.relowner::regrole as table_owner, current_user::regrole as exec_role,
       (select rolsuper from pg_roles where rolname=current_user) as exec_role_is_superuser,
       (c.relowner=(select oid from pg_roles where rolname=current_user)) as exec_role_is_owner,
       pg_has_role(current_user,c.relowner,'USAGE') as member_of_owner,
       (c.oid is not null and ((select rolsuper from pg_roles where rolname=current_user)
         or c.relowner=(select oid from pg_roles where rolname=current_user))) as can_revoke_proven,
       (c.oid is not null and pg_has_role(current_user,c.relowner,'USAGE')
         and not ((select rolsuper from pg_roles where rolname=current_user)
           or c.relowner=(select oid from pg_roles where rolname=current_user))) as membership_needs_explicit_verification,
       case
         when c.oid is null then 'FAIL'
         when c.relkind not in ('r','p') then 'FAIL'
         when (select rolsuper from pg_roles where rolname=current_user)
           or c.relowner=(select oid from pg_roles where rolname=current_user) then 'PASS'
         when pg_has_role(current_user,c.relowner,'USAGE') then 'INCONCLUSIVE'
         else 'FAIL'
       end as status
  from expected e left join pg_class c on c.oid=to_regclass('public.'||e.tbl)
 order by e.tbl;

-- PREFLIGHT 2 — TABLE ACL snapshot (raw + effective + owner) — INFO only
select c.relname, c.relowner::regrole as owner, c.relacl as raw_relacl,
       coalesce(c.relacl, acldefault('r',c.relowner)) as effective_relacl,
       'INFO' as status
  from pg_class c join pg_namespace n on n.oid=c.relnamespace
 where n.nspname='public'
   and c.relname in ('players','gameweeks','matches','gameweek_byes','player_gameweek_history')
 order by c.relname;

-- PREFLIGHT 3 — COLUMN ACL snapshot (raw) — INFO only
select c.relname, a.attname, a.attacl as raw_attacl, 'INFO' as status
  from pg_attribute a
  join pg_class c on c.oid=a.attrelid
  join pg_namespace n on n.oid=c.relnamespace
 where n.nspname='public'
   and c.relname in ('players','gameweeks','matches','gameweek_byes','player_gameweek_history')
   and a.attnum>0 and not a.attisdropped
 order by c.relname, a.attnum;

-- PREFLIGHT 4 — SEQUENCES (id-column ownership) + auth + missing
with expected(tbl,seqname) as (
    values ('gameweek_byes','gameweek_byes_id_seq'),('gameweeks','gameweeks_id_seq'),
           ('matches','matches_id_seq'),('player_gameweek_history','player_gameweek_history_id_seq')
),
actual as (
    select s.relname as seqname, s.oid, n.nspname, s.relowner, s.relacl, d.refobjid as owner_oid, d.refobjsubid
      from pg_class s
      join pg_namespace n on n.oid=s.relnamespace
      join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass
       and d.refclassid='pg_class'::regclass
     where s.relkind='S' and n.nspname='public' and d.deptype in ('a','i')
       and d.refobjid in (to_regclass('public.players'),to_regclass('public.gameweeks'),
                          to_regclass('public.matches'),to_regclass('public.gameweek_byes'),
                          to_regclass('public.player_gameweek_history'))
)
select e.tbl as owner_tbl, e.seqname,
       (a.oid is null) as missing,
       exists (select 1 from actual a2 where a2.seqname=e.seqname
         and (a2.owner_oid is distinct from to_regclass('public.'||e.tbl)
           or a2.refobjsubid is distinct from (select att.attnum from pg_attribute att
             where att.attrelid=to_regclass('public.'||e.tbl) and att.attname='id'
               and att.attnum>0 and not att.attisdropped))) as owner_mismatch,
       a.nspname, a.relowner::regrole as owner, current_user::regrole as exec_role,
       (select rolsuper from pg_roles where rolname=current_user) as exec_role_is_superuser,
       (a.relowner=(select oid from pg_roles where rolname=current_user)) as exec_role_is_owner,
       pg_has_role(current_user,a.relowner,'USAGE') as member_of_owner,
       (a.oid is not null and ((select rolsuper from pg_roles where rolname=current_user)
         or a.relowner=(select oid from pg_roles where rolname=current_user))) as can_revoke_proven,
       (a.oid is not null and pg_has_role(current_user,a.relowner,'USAGE')
         and not ((select rolsuper from pg_roles where rolname=current_user)
           or a.relowner=(select oid from pg_roles where rolname=current_user))) as membership_needs_explicit_verification,
       a.relacl as raw_relacl, coalesce(a.relacl, acldefault('S',a.relowner)) as effective_relacl,
       case
         when a.oid is null then 'FAIL'
         when exists (select 1 from actual a2 where a2.seqname=e.seqname
           and (a2.owner_oid is distinct from to_regclass('public.'||e.tbl)
             or a2.refobjsubid is distinct from (select att.attnum from pg_attribute att
               where att.attrelid=to_regclass('public.'||e.tbl) and att.attname='id'
                 and att.attnum>0 and not att.attisdropped))) then 'FAIL'
         when (select rolsuper from pg_roles where rolname=current_user)
           or a.relowner=(select oid from pg_roles where rolname=current_user) then 'PASS'
         when pg_has_role(current_user,a.relowner,'USAGE') then 'INCONCLUSIVE'
         else 'FAIL'
       end as status
  from expected e
  left join actual a on a.seqname=e.seqname and a.owner_oid=to_regclass('public.'||e.tbl)
   and a.refobjsubid=(select att.attnum from pg_attribute att
     where att.attrelid=to_regclass('public.'||e.tbl) and att.attname='id'
       and att.attnum>0 and not att.attisdropped)
 order by e.tbl;

-- PREFLIGHT 5 — LEGACY RPC ACL + auth + missing + unexpected overloads
with expected(label,sig) as (
    values ('save_gameweek_fixtures(bigint,jsonb,bigint)','public.save_gameweek_fixtures(bigint,jsonb,bigint)'),
           ('confirm_gameweek_results(bigint,jsonb,jsonb)','public.confirm_gameweek_results(bigint,jsonb,jsonb)')
),
exp_oid as (select label,sig,to_regprocedure(sig) as oid from expected),
actual as (
    select p.oid,p.proowner,p.prosecdef,p.proacl,p.proname from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     where n.nspname='public' and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results') and p.prokind='f'
),
overload_counts as (
    select proname, count(*)::int as n from actual group by proname
)
select e.label, e.sig, (a.oid is null) as missing, a.oid::regprocedure::text as resolved_sig,
       a.proowner::regrole as owner, current_user::regrole as exec_role,
       (select rolsuper from pg_roles where rolname=current_user) as exec_role_is_superuser,
       (a.proowner=(select oid from pg_roles where rolname=current_user)) as exec_role_is_owner,
       pg_has_role(current_user,a.proowner,'USAGE') as member_of_owner,
       (a.oid is not null and ((select rolsuper from pg_roles where rolname=current_user)
         or a.proowner=(select oid from pg_roles where rolname=current_user))) as can_revoke_proven,
       (a.oid is not null and pg_has_role(current_user,a.proowner,'USAGE')
         and not ((select rolsuper from pg_roles where rolname=current_user)
           or a.proowner=(select oid from pg_roles where rolname=current_user))) as membership_needs_explicit_verification,
       a.prosecdef, a.proacl as raw_proacl, coalesce(a.proacl, acldefault('f',a.proowner)) as effective_proacl,
       oc.n as total_overloads_for_name,
       (oc.n > 1) as unexpected_overloads,
       case
         when a.oid is null then 'FAIL'
         when oc.n > 1 then 'INCONCLUSIVE'
         when (select rolsuper from pg_roles where rolname=current_user)
           or a.proowner=(select oid from pg_roles where rolname=current_user) then 'PASS'
         when pg_has_role(current_user,a.proowner,'USAGE') then 'INCONCLUSIVE'
         else 'FAIL'
       end as status
  from exp_oid e
  left join actual a on a.oid=e.oid
  left join overload_counts oc on oc.proname = split_part(e.label,'(',1)
 order by e.label;


-- PREFLIGHT 6a — apply_gameweek identity + definer status
with target as (
    select to_regprocedure(
             'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)'
           ) as target_oid
),
exact_fn as (
    select p.oid,p.proowner,p.prosecdef from pg_proc p, target t
     where t.target_oid is not null and p.oid=t.target_oid
),
all_overloads as (
    select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     where n.nspname='public' and p.proname='apply_gameweek' and p.prokind='f'
),
o as (
    select (select target_oid from target) as target_oid,
           (select count(*)::int from exact_fn) as exact_count,
           (select count(*)::int from all_overloads) as overload_count,
           (select count(*)::int from all_overloads where oid is distinct from (select target_oid from target)) as other_overload_count,
           (select prosecdef from exact_fn limit 1) as exact_is_secdef,
           (select proowner from exact_fn limit 1) as owner
)
select o.target_oid::regprocedure::text as target_sig,
       o.exact_count, o.overload_count, o.other_overload_count,
       o.exact_is_secdef, o.owner::regrole as definer_owner, r.rolbypassrls, r.rolsuper,
       (o.target_oid is null) as target_missing,
       (o.exact_count = 0) as exact_missing,
       (o.exact_count > 1) as exact_unexpected,
       (o.exact_is_secdef is not true) as exact_not_secdef,
       (o.overload_count > 1) as overloads_present,
       case
         when o.target_oid is null or o.exact_count <> 1 then 'INCONCLUSIVE'
         when o.exact_is_secdef is not true then 'FAIL'
         when o.overload_count > 1 then 'INCONCLUSIVE'
         else 'PASS'
       end as status
  from o left join pg_roles r on r.oid=o.owner;

-- PREFLIGHT 6b — definer privilege + RLS + sequence usage (exact name/OID/column match)
with target as (
    select to_regprocedure(
             'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)'
           ) as target_oid
),
exact_fn as (
    select p.oid,p.proowner,p.prosecdef from pg_proc p, target t
     where t.target_oid is not null and p.oid=t.target_oid
),
all_overloads as (
    select p.oid from pg_proc p join pg_namespace n on n.oid=p.pronamespace
     where n.nspname='public' and p.proname='apply_gameweek' and p.prokind='f'
),
o as (
    select (select target_oid from target) as target_oid,
           (select count(*)::int from exact_fn) as exact_count,
           (select count(*)::int from all_overloads) as overload_count,
           (select prosecdef from exact_fn limit 1) as exact_is_secdef,
           (select proowner from exact_fn limit 1) as owner
),
sel_req(tbl,col) as (
    values
      ('gameweeks','id'),('gameweeks','gw_number'),('gameweeks','chapter'),
      ('gameweeks','status'),('gameweeks','finalized_at'),('gameweeks','applied_preview_token'),
      ('players','id'),('players','is_active'),('players','hearts'),('players','status'),('players','is_infected'),
      ('matches','id'),('matches','gameweek_id'),('matches','player_a_id'),('matches','player_b_id'),('matches','status'),
      ('gameweek_byes','gameweek_id'),('gameweek_byes','player_id')
),
upd_req(tbl,col) as (
    values ('gameweeks','id'),('gameweeks','finalized_at'),('gameweeks','status'),
           ('matches','id'),('matches','gameweek_id'),('players','id')
),
wr_req(tbl,cmd,col) as (
    values
      ('player_gameweek_history','INSERT','gameweek_id'),('player_gameweek_history','INSERT','player_id'),
      ('player_gameweek_history','INSERT','status_before'),('player_gameweek_history','INSERT','status_after'),
      ('player_gameweek_history','INSERT','hearts_before'),('player_gameweek_history','INSERT','hearts_after'),
      ('player_gameweek_history','INSERT','infected_before'),('player_gameweek_history','INSERT','infected_after'),
      ('player_gameweek_history','INSERT','active_before'),('player_gameweek_history','INSERT','active_after'),
      ('gameweeks','INSERT','gw_number'),('gameweeks','INSERT','chapter'),('gameweeks','INSERT','status'),
      ('matches','INSERT','gameweek_id'),('matches','INSERT','player_a_id'),('matches','INSERT','player_b_id'),('matches','INSERT','status'),
      ('gameweek_byes','INSERT','gameweek_id'),('gameweek_byes','INSERT','player_id'),
      ('gameweeks','UPDATE','finalized_at'),('gameweeks','UPDATE','status'),('gameweeks','UPDATE','applied_preview_token'),
      ('matches','UPDATE','points_a'),('matches','UPDATE','points_b'),('matches','UPDATE','winner_id'),
      ('matches','UPDATE','winner_method'),('matches','UPDATE','tiebreak'),('matches','UPDATE','status'),
      ('players','UPDATE','status'),('players','UPDATE','hearts'),('players','UPDATE','is_infected'),('players','UPDATE','is_active')
),
tbl_req(tbl,cmd) as (
    values ('players','SELECT'),('players','UPDATE'),
           ('gameweeks','SELECT'),('gameweeks','INSERT'),('gameweeks','UPDATE'),
           ('matches','SELECT'),('matches','INSERT'),('matches','UPDATE'),
           ('gameweek_byes','SELECT'),('gameweek_byes','INSERT'),
           ('player_gameweek_history','INSERT')
),
seq_expected(tbl,seqname) as (
    values ('players','players_id_seq'),('gameweeks','gameweeks_id_seq'),('matches','matches_id_seq'),
           ('gameweek_byes','gameweek_byes_id_seq'),('player_gameweek_history','player_gameweek_history_id_seq')
),
seq_name_exists as (
    select e.tbl,e.seqname,
           exists (select 1 from pg_class s join pg_namespace n on n.oid=s.relnamespace
                    where s.relname=e.seqname and s.relkind='S' and n.nspname='public') as name_exists
      from seq_expected e
),
seq_actual as (
    select s.relname as seqname,s.oid,s.relowner,d.refobjid as owner_oid,d.refobjsubid
      from pg_class s
      join pg_namespace n on n.oid=s.relnamespace
      join pg_depend d on d.objid=s.oid and d.classid='pg_class'::regclass
       and d.refclassid='pg_class'::regclass and d.deptype in ('a','i')
     where s.relkind='S' and n.nspname='public'
),
seq_check as (
    select e.tbl,e.seqname,
           (not ne.name_exists) as seq_missing,
           ne.name_exists,
           (ne.name_exists and a.oid is not null
             and a.owner_oid=to_regclass('public.'||e.tbl)
             and a.refobjsubid=(select att.attnum from pg_attribute att
                where att.attrelid=to_regclass('public.'||e.tbl)
                  and att.attname='id' and att.attnum>0 and not att.attisdropped)) as seq_attached_ok,
           (a.oid is not null
             and (has_sequence_privilege(o.owner,a.oid,'USAGE')
                  or has_sequence_privilege(o.owner,a.oid,'UPDATE'))) as seq_priv_ok
      from seq_expected e
      cross join o
      left join seq_name_exists ne on ne.tbl=e.tbl and ne.seqname=e.seqname
      left join seq_actual a
        on a.seqname=e.seqname
       and a.owner_oid=to_regclass('public.'||e.tbl)
       and a.refobjsubid=(select att.attnum from pg_attribute att
                where att.attrelid=to_regclass('public.'||e.tbl)
                  and att.attname='id' and att.attnum>0 and not att.attisdropped)
),
seq_summary as (
    select (bool_or(seq_missing)) as seq_missing_any,
           (bool_or(name_exists and not seq_attached_ok)) as seq_attachment_bad_any,
           (bool_or(seq_attached_ok and not seq_priv_ok)) as seq_privilege_bad_any,
           (bool_and(seq_attached_ok and seq_priv_ok) and not bool_or(seq_missing)) as sequences_ok
      from seq_check
),
col_check as (
    select tr.tbl,tr.cmd,
           exists (select 1 from sel_req sr where sr.tbl=tr.tbl
             and not exists (select 1 from pg_attribute a
               where a.attrelid=to_regclass('public.'||tr.tbl) and a.attname=sr.col
                 and a.attnum>0 and not a.attisdropped))
        or exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd=tr.cmd
             and not exists (select 1 from pg_attribute a
               where a.attrelid=to_regclass('public.'||tr.tbl) and a.attname=wr.col
                 and a.attnum>0 and not a.attisdropped))
        or (tr.cmd='UPDATE' and exists (select 1 from upd_req ur where ur.tbl=tr.tbl
             and not exists (select 1 from pg_attribute a
               where a.attrelid=to_regclass('public.'||tr.tbl) and a.attname=ur.col
                 and a.attnum>0 and not a.attisdropped)))
        as missing_columns
    from tbl_req tr
),
detail as (
    select tr.tbl,tr.cmd,
           (c.oid is null) as table_missing,
           o.exact_count,o.overload_count,
           (o.target_oid is null) as target_missing,
           (o.exact_count=0) as exact_missing,
           (o.exact_is_secdef is not true) as exact_not_secdef,
           (o.overload_count>1) as overloads_present,
           cc.missing_columns, ss.seq_missing_any, ss.seq_attachment_bad_any,
           ss.seq_privilege_bad_any, ss.sequences_ok,
           case
             when c.oid is null or o.target_oid is null or o.exact_count<>1
                  or o.exact_is_secdef is not true or o.overload_count<>1
                  or cc.missing_columns then false
             when tr.cmd='SELECT' then
               has_table_privilege(o.owner,c.oid,'SELECT')
               or not exists (select 1 from sel_req sr where sr.tbl=tr.tbl
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=sr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,sr.col,'SELECT')))
             when tr.cmd='UPDATE' then
               (has_table_privilege(o.owner,c.oid,'UPDATE')
                or not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd='UPDATE'
                     and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,'UPDATE'))))
               and (has_table_privilege(o.owner,c.oid,'SELECT')
                or not exists (select 1 from upd_req ur where ur.tbl=tr.tbl
                     and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=ur.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,ur.col,'SELECT'))))
             else
               has_table_privilege(o.owner,c.oid,tr.cmd)
               or not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd=tr.cmd
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,tr.cmd)))
           end as sql_privilege_ok,
           case
             when c.oid is null or o.target_oid is null or o.exact_count<>1
                  or o.exact_is_secdef is not true or o.overload_count<>1
                  or cc.missing_columns then false
             when tr.cmd='SELECT' then
               not exists (select 1 from sel_req sr where sr.tbl=tr.tbl
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=sr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,sr.col,'SELECT')))
             when tr.cmd='UPDATE' then
               (not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd='UPDATE'
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,'UPDATE'))))
               and (not exists (select 1 from upd_req ur where ur.tbl=tr.tbl
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=ur.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,ur.col,'SELECT'))))
             else
               not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd=tr.cmd
                    and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,tr.cmd)))
           end as column_sql_privilege_ok,
           case
             when c.oid is null or o.target_oid is null or o.exact_count<>1
                  or o.exact_is_secdef is not true or o.overload_count<>1 then false
             when not c.relrowsecurity then true
             when (select rolsuper from pg_roles where oid=o.owner) then true
             when (select rolbypassrls from pg_roles where oid=o.owner) then true
             when (c.relowner=o.owner and not c.relforcerowsecurity) then true
             else (
               (tr.cmd<>'UPDATE'
                or exists (select 1 from pg_policy pol
                   where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('r','*')
                     and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                         where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                     and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')))
               and (tr.cmd<>'UPDATE'
                or not exists (select 1 from pg_policy pol
                   where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('r','*')
                     and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                         where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                     and not (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')))
               and (case tr.cmd
                   when 'INSERT' then
                     exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('a','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and (COALESCE(pol.polwithcheck,pol.polqual) is null
                              or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                     and not exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('a','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and not (COALESCE(pol.polwithcheck,pol.polqual) is null
                                  or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                   when 'UPDATE' then
                     exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('w','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')
                         and (COALESCE(pol.polwithcheck,pol.polqual) is null
                              or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                     and not exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('w','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and not ((pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')
                                  and (COALESCE(pol.polwithcheck,pol.polqual) is null
                                       or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true')))
                   when 'SELECT' then
                     exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('r','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true'))
                     and not exists (select 1 from pg_policy pol
                       where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('r','*')
                         and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                             where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                         and not (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true'))
                 end)
             )
           end as rls_access_ok,
           (c.oid is not null and o.target_oid is not null and o.exact_count=1
             and o.exact_is_secdef is true and o.overload_count=1
             and not cc.missing_columns and ss.sequences_ok
             and case
                   when tr.cmd='SELECT' then
                     has_table_privilege(o.owner,c.oid,'SELECT')
                     or not exists (select 1 from sel_req sr where sr.tbl=tr.tbl
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=sr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,sr.col,'SELECT')))
                   when tr.cmd='UPDATE' then
                     (has_table_privilege(o.owner,c.oid,'UPDATE')
                      or not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd='UPDATE'
                           and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,'UPDATE'))))
                     and (has_table_privilege(o.owner,c.oid,'SELECT')
                      or not exists (select 1 from upd_req ur where ur.tbl=tr.tbl
                           and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=ur.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,ur.col,'SELECT'))))
                   else
                     has_table_privilege(o.owner,c.oid,tr.cmd)
                     or not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd=tr.cmd
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,tr.cmd)))
                 end
             and case
                   when tr.cmd='SELECT' then
                     not exists (select 1 from sel_req sr where sr.tbl=tr.tbl
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=sr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,sr.col,'SELECT')))
                   when tr.cmd='UPDATE' then
                     (not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd='UPDATE'
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,'UPDATE'))))
                     and (not exists (select 1 from upd_req ur where ur.tbl=tr.tbl
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=ur.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,ur.col,'SELECT'))))
                   else
                     not exists (select 1 from wr_req wr where wr.tbl=tr.tbl and wr.cmd=tr.cmd
                          and not (exists (select 1 from pg_attribute a where a.attrelid=c.oid and a.attname=wr.col and a.attnum>0 and not a.attisdropped) and has_column_privilege(o.owner,c.oid,wr.col,tr.cmd)))
                 end
             and (not c.relrowsecurity
                  or (select rolsuper from pg_roles where oid=o.owner)
                  or (select rolbypassrls from pg_roles where oid=o.owner)
                  or (c.relowner=o.owner and not c.relforcerowsecurity)
                  or ((tr.cmd<>'UPDATE'
                       or exists (select 1 from pg_policy pol
                         where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('r','*')
                           and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                               where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                           and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')))
                      and (tr.cmd<>'UPDATE'
                       or not exists (select 1 from pg_policy pol
                         where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('r','*')
                           and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid)
                               where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                           and not (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')))
                      and (case tr.cmd
                        when 'INSERT' then
                          exists (select 1 from pg_policy pol where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('a','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and (COALESCE(pol.polwithcheck,pol.polqual) is null or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                          and not exists (select 1 from pg_policy pol where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('a','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and not (COALESCE(pol.polwithcheck,pol.polqual) is null or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                        when 'UPDATE' then
                          exists (select 1 from pg_policy pol where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('w','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true')
                            and (COALESCE(pol.polwithcheck,pol.polqual) is null or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true'))
                          and not exists (select 1 from pg_policy pol where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('w','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and not ((pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true') and (COALESCE(pol.polwithcheck,pol.polqual) is null or pg_get_expr(COALESCE(pol.polwithcheck,pol.polqual),pol.polrelid)='true')))
                        when 'SELECT' then
                          exists (select 1 from pg_policy pol where pol.polrelid=c.oid and pol.polpermissive and pol.polcmd in ('r','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true'))
                          and not exists (select 1 from pg_policy pol where pol.polrelid=c.oid and not pol.polpermissive and pol.polcmd in ('r','*')
                            and (0=ANY(pol.polroles) or exists (select 1 from unnest(pol.polroles) rr(oid) where rr.oid<>0 and pg_has_role(o.owner,rr.oid,'USAGE')))
                            and not (pol.polqual is null or pg_get_expr(pol.polqual,pol.polrelid)='true'))
                      end)))
           ) as row_pass
      from tbl_req tr
      cross join o
      cross join col_check cc
      cross join seq_summary ss
      left join pg_class c on c.oid=to_regclass('public.'||tr.tbl)
     where cc.tbl=tr.tbl and cc.cmd=tr.cmd
)
select tbl,cmd,table_missing,target_missing,exact_missing,exact_not_secdef,
       overloads_present,missing_columns,seq_missing_any,seq_attachment_bad_any,
       seq_privilege_bad_any,sequences_ok,sql_privilege_ok,column_sql_privilege_ok,
       rls_access_ok,row_pass,
       case when row_pass then 'PASS'
            when target_missing or exact_missing then 'INCONCLUSIVE'
            else 'FAIL' end as status
  from detail
union all
select '__SUMMARY__'::text,''::text,
       bool_or(table_missing),bool_or(target_missing),bool_or(exact_missing),
       bool_or(exact_not_secdef),bool_or(overloads_present),bool_or(missing_columns),
       bool_or(seq_missing_any),bool_or(seq_attachment_bad_any),
       bool_or(seq_privilege_bad_any),bool_and(sequences_ok),
       bool_and(sql_privilege_ok),bool_and(column_sql_privilege_ok),
       bool_and(rls_access_ok),
       (count(*)=11 and bool_and(row_pass)) as row_pass,
       case when (count(*)=11 and bool_and(row_pass)) then 'PASS'
            when bool_or(target_missing or exact_missing) then 'INCONCLUSIVE'
            else 'FAIL' end as status
  from detail
 order by tbl,cmd;


-- =============================================================================
-- THE LAST OF FPL — v4.1.4 ACL MIGRATION — CONSOLIDATED READ-ONLY PREFLIGHT
-- PREFLIGHT 6c–10  (complements PREFLIGHT 0–5 and PREFLIGHT 6a–6b above)
-- -----------------------------------------------------------------------------
-- READ-ONLY. SELECT / catalog functions only.
-- NO SET, GRANT, REVOKE, CREATE, ALTER, temp objects, txn changes, or app calls.
-- Missing roles yield FAIL rows (never abort) via oid-based privilege functions.
-- PREFLIGHT 9 is CONSERVATIVE: regex inspection is NON-AUTHORITATIVE and never
-- yields PASS; identity-omission must be confirmed by manual review of 9.1.
-- Do NOT run against production from this session; run manually as a
-- superuser / direct owner so has_*_privilege() is authoritative.
-- =============================================================================


-- =============================================================================
-- PREFLIGHT 6c — ROLE EXISTENCE, MEMBERSHIPS & INHERITANCE ASSUMPTIONS
-- =============================================================================

-- 6c.1 — Role existence and attributes
select
    e.role,
    (r.oid is not null)        as role_exists,
    coalesce(r.rolsuper,false) as is_superuser,
    coalesce(r.rolbypassrls,false) as bypassrls,
    coalesce(r.rolinherit,false)   as inherit_default,
    case when r.oid is null then 'FAIL' else 'PASS' end as status,
    case when r.oid is null
         then 'role missing: migration GRANT/REVOKE will error'
         else 'role present' end as note
from (values ('anon'),('authenticated'),('service_role')) as e(role)
left join pg_roles r on r.rolname = e.role
order by e.role;


-- 6c.2 — Direct membership edges + effective membership/SET-ROLE path (oid-guarded)
-- SET-ROLE ability is version-specific: PG16+ uses 'SET', PG11-15 uses 'MEMBER'.
-- 'USAGE' is reported separately as inherited-privilege evidence, NOT as SET-ROLE.
select
    e.role as target_role,
    (r.oid is not null) as role_exists,
    m.roleid::regrole::text as directly_member_of,
    m.admin_option,
    case when m.roleid is null then false
         else pg_has_role(r.oid, m.roleid, 'USAGE') end as effective_usage_inherited,
    case when m.roleid is null then false
         when (current_setting('server_version_num')::integer / 10000) >= 16
         then pg_has_role(r.oid, m.roleid, 'SET')
         else pg_has_role(r.oid, m.roleid, 'MEMBER')
    end as effective_member_or_set_role
from (values ('anon'),('authenticated'),('service_role')) as e(role)
left join pg_roles r on r.rolname = e.role
left join pg_auth_members m on m.member = r.oid
order by e.role, directly_member_of nulls first;


-- 6c.3 — SET-ROLE path into any role that holds WRITE on a target table
-- WARN = the Section 4/7 inherited-write assertions are load-bearing.
with tgt(role) as (
    values ('anon'::text),('authenticated'),('service_role')
),
roleinfo as (
    select role, (select oid from pg_roles where rolname = tgt.role) as oid from tgt
),
tbl(tname, relid) as (
    select v.tname, to_regclass(v.tname)
    from (values ('public.players'),('public.gameweeks'),('public.matches'),
                 ('public.gameweek_byes'),('public.player_gameweek_history')) as v(tname)
),
settable as (
    select ri.role, x.oid as can_set_to_oid, x.rolname as can_set_to
    from roleinfo ri
    join pg_roles x on x.rolname <> ri.role
    where ri.oid is not null
      and (case when (current_setting('server_version_num')::integer / 10000) >= 16
                then pg_has_role(ri.oid, x.oid, 'SET')
                else pg_has_role(ri.oid, x.oid, 'MEMBER') end)
),
-- column-level write paths are enumerated from pg_attribute below
table_writer_paths as (
    select distinct st.role, st.can_set_to, tb.tname as table_with_write,
           null::text as col, null::text as cmd, 'TABLE'::text as kind
    from settable st
    cross join tbl tb
    where tb.relid is not null
      and (has_table_privilege(st.can_set_to_oid, tb.relid, 'INSERT')
        or has_table_privilege(st.can_set_to_oid, tb.relid, 'UPDATE')
        or has_table_privilege(st.can_set_to_oid, tb.relid, 'DELETE')
        or has_table_privilege(st.can_set_to_oid, tb.relid, 'TRUNCATE'))
),
col_writer_paths as (
    select distinct st.role, st.can_set_to, tb.tname as table_with_write,
           a.attname as col, x.cmd as cmd, 'COLUMN'::text as kind
    from settable st
    cross join tbl tb
    cross join pg_attribute a
    cross join (values ('INSERT'),('UPDATE')) as x(cmd)
    where tb.relid is not null
      and a.attrelid = tb.relid
      and a.attnum > 0 and not a.attisdropped
      and has_column_privilege(st.can_set_to_oid, tb.relid, a.attname, x.cmd)
),
writer_paths as (
    select role, can_set_to, table_with_write, col, cmd, kind from table_writer_paths
    union
    select role, can_set_to, table_with_write, col, cmd, kind from col_writer_paths
),
missing as (
    select
        (select count(*) from tbl where relid is null)                    as missing_tables,
        (select coalesce(string_agg(distinct tname, ', '), '(none)')
           from tbl where relid is null)                                 as missing_table_names
)
select
    ri.role,
    (ri.oid is not null) as role_exists,
    m.missing_tables,
    m.missing_table_names,
    count(w.table_with_write) as inherited_write_paths,
    case
        when ri.oid is null then 'FAIL'
        when m.missing_tables > 0 then 'FAIL'
        when count(w.table_with_write) = 0 then 'PASS'
        else 'WARN'
    end as status,
    coalesce(string_agg(distinct
        w.can_set_to || '->' || w.table_with_write ||
        case when w.kind = 'COLUMN'
             then '.' || w.col || ' [' || w.cmd || ']'
             else ' [' || w.kind || ']' end,
        ', '), '(none)') as detail
from roleinfo ri
cross join missing m
left join writer_paths w on w.role = ri.role
group by ri.role, ri.oid, m.missing_tables, m.missing_table_names
order by ri.role;


-- =============================================================================
-- PREFLIGHT 7 — EXISTING SELECT ON 5 TARGET TABLES
-- Reports direct table-level, PUBLIC table-level, inherited table-level, and
-- column-level split into PUBLIC vs inherited (role membership) vs direct.
-- Status uses EFFECTIVE select incl. inherited:
--   PASS = effective table-level SELECT (direct/PUBLIC/inherited)
--   WARN = only column-level SELECT (migration Section 7 asserts table-level)
--   FAIL = no effective SELECT path, or role missing
-- =============================================================================
with roles(role) as (
    values ('anon'::text),('authenticated'),('service_role')
),
roleinfo as (
    select role, (select oid from pg_roles where rolname = roles.role) as oid from roles
),
tbl as (
    select c.relname as tname, c.oid as relid, c.relowner, c.relacl
    from pg_class c
    join pg_namespace n on n.oid = c.relnamespace
    where n.nspname = 'public' and c.relkind in ('r','p')
      and c.relname in ('players','gameweeks','matches','gameweek_byes','player_gameweek_history')
),
tbl_sel_direct as (
    select ro.role, t.tname
    from roleinfo ro
    join tbl t on true
    cross join lateral aclexplode(coalesce(t.relacl, acldefault('r', t.relowner))) a
    where ro.oid is not null and a.grantee = ro.oid and a.privilege_type = 'SELECT'
),
tbl_sel_public as (
    select t.tname
    from tbl t
    cross join lateral aclexplode(coalesce(t.relacl, acldefault('r', t.relowner))) a
    where a.grantee = 0 and a.privilege_type = 'SELECT'
),
tbl_sel_inherited as (
    select ro.role, t.tname
    from roleinfo ro
    join tbl t on true
    cross join lateral aclexplode(coalesce(t.relacl, acldefault('r', t.relowner))) a
    where a.privilege_type = 'SELECT'
      and ro.oid is not null and a.grantee <> 0 and a.grantee <> ro.oid
      and pg_has_role(ro.oid, a.grantee, 'USAGE')
),
col_sel_direct as (
    select ro.role, t.tname, count(distinct ca.attname) as col_cnt
    from roleinfo ro
    join tbl t on true
    join pg_attribute ca
      on ca.attrelid = t.relid and ca.attnum > 0 and not ca.attisdropped and ca.attacl is not null
    cross join lateral aclexplode(ca.attacl) a
    where ro.oid is not null and a.grantee = ro.oid and a.privilege_type = 'SELECT'
    group by ro.role, t.tname
),
col_sel_public as (
    select ro.role, t.tname, count(distinct ca.attname) as col_cnt
    from roleinfo ro
    join tbl t on true
    join pg_attribute ca
      on ca.attrelid = t.relid and ca.attnum > 0 and not ca.attisdropped and ca.attacl is not null
    cross join lateral aclexplode(ca.attacl) a
    where ro.oid is not null and a.grantee = 0 and a.privilege_type = 'SELECT'
    group by ro.role, t.tname
),
col_sel_inherited as (
    select ro.role, t.tname, count(distinct ca.attname) as col_cnt
    from roleinfo ro
    join tbl t on true
    join pg_attribute ca
      on ca.attrelid = t.relid and ca.attnum > 0 and not ca.attisdropped and ca.attacl is not null
    cross join lateral aclexplode(ca.attacl) a
    where ro.oid is not null
      and a.grantee <> 0 and a.grantee <> ro.oid
      and a.privilege_type = 'SELECT'
      and pg_has_role(ro.oid, a.grantee, 'USAGE')
    group by ro.role, t.tname
)
select
    ro.role,
    (ro.oid is not null)        as role_exists,
    t.tname                     as table_name,
    (td.role is not null)       as table_select_direct,
    (tp.tname is not null)      as table_select_via_public,
    (ti.role is not null)       as table_select_inherited,
    coalesce(cd.col_cnt, 0)     as column_select_direct_count,
    coalesce(cp.col_cnt, 0)     as column_select_public_count,
    coalesce(ci.col_cnt, 0)     as column_select_inherited_count,
    case when ro.oid is null then null
         else has_table_privilege(ro.oid, t.relid, 'SELECT') end as effective_table_select,
    case when ro.oid is null then false
         else (has_table_privilege(ro.oid, t.relid, 'SELECT')
               or coalesce(cd.col_cnt, 0) > 0
               or coalesce(cp.col_cnt, 0) > 0
               or coalesce(ci.col_cnt, 0) > 0)
    end as effective_select,
    case
        when ro.oid is null then 'FAIL'
        when has_table_privilege(ro.oid, t.relid, 'SELECT') then 'PASS'
        when coalesce(cd.col_cnt, 0) > 0
          or coalesce(cp.col_cnt, 0) > 0
          or coalesce(ci.col_cnt, 0) > 0 then 'WARN'
        else 'FAIL'
    end as status
from roleinfo ro
cross join tbl t
left join tbl_sel_direct     td on td.role = ro.role and td.tname = t.tname
left join tbl_sel_public     tp on tp.tname = t.tname
left join tbl_sel_inherited  ti on ti.role = ro.role and ti.tname = t.tname
left join col_sel_direct     cd on cd.role = ro.role and cd.tname = t.tname
left join col_sel_public     cp on cp.role = ro.role and cp.tname = t.tname
left join col_sel_inherited  ci on ci.role = ro.role and ci.tname = t.tname
order by ro.role, t.tname;


-- =============================================================================
-- PREFLIGHT 8 — USAGE ON SCHEMA public (oid-guarded; missing role => FAIL)
-- =============================================================================
with roleinfo as (
    select v.role, (select oid from pg_roles where rolname = v.role) as oid
    from (values ('anon'),('authenticated'),('service_role')) as v(role)
)
select
    role,
    (oid is not null) as role_exists,
    case when oid is null then null else has_schema_privilege(oid, 'public', 'USAGE')  end as schema_usage,
    case when oid is null then null else has_schema_privilege(oid, 'public', 'CREATE') end as schema_create_info,
    case when oid is null then 'FAIL'
         when has_schema_privilege(oid, 'public', 'USAGE') then 'PASS'
         else 'FAIL' end as status
from roleinfo
order by role;


-- =============================================================================
-- PREFLIGHT 9 — apply_gameweek DEFINITION & SEQUENCE USAGE (static, CONSERVATIVE)
-- pg_get_functiondef() is read-only; it does NOT execute the function.
-- Regex inspection is NON-AUTHORITATIVE: it cannot reliably handle quoted
-- identifiers ("id"), multiple INSERTs per table, or INSERT-like text inside
-- comments/string literals. Therefore 9.3 NEVER returns PASS and requires
-- manual inspection of the full 9.1 output.
-- =============================================================================

-- 9.0 — Identity sequences attached to the 4 INSERT targets (deptype 'i') [INFO]
select
    c.relname as table_name,
    s.relname as identity_sequence,
    c.relacl  as table_relacl,
    s.relacl  as sequence_relacl
from pg_class c
join pg_namespace n on n.oid = c.relnamespace
join pg_depend d
  on d.refobjid = c.oid and d.classid = 'pg_class'::regclass
 and d.refclassid = 'pg_class'::regclass and d.deptype = 'i'
join pg_class s on s.oid = d.objid and s.relkind = 'S'
where n.nspname = 'public'
  and c.relname in ('gameweeks','matches','gameweek_byes','player_gameweek_history')
order by c.relname;


-- 9.1 — Full deployed definition of every apply_gameweek overload [INFO — AUTHORITATIVE]
select
    p.oid::regprocedure::text      as signature,
    p.prosecdef                    as security_definer,
    p.proowner::regrole::text      as owner,
    l.lanname                       as language,
    pg_get_functiondef(p.oid)      as definition
from pg_proc p
join pg_namespace n on n.oid = p.pronamespace
join pg_language l on l.oid = p.prolang
where n.nspname = 'public' and p.proname = 'apply_gameweek' and p.prokind = 'f'
order by signature;


-- 9.2 — NON-AUTHORITATIVE regex hints per overload x table (never a verdict)
-- Provided only to focus manual review; `authoritative` is always false.
with fn as (
    select p.oid, p.oid::regprocedure::text as signature,
           pg_get_functiondef(p.oid) as def
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'apply_gameweek' and p.prokind = 'f'
),
tbl(tname) as (
    values ('gameweeks'),('matches'),('gameweek_byes'),('player_gameweek_history')
)
select
    fn.signature,
    t.tname as target_table,
    false as authoritative,
    (fn.def ~* ('insert\s+into\s+public\.' || t.tname || '\y'))                    as hint_insert_present,
    (fn.def ~* ('insert\s+into\s+public\.' || t.tname || '\s*\('))                 as hint_has_column_list,
    (fn.def ~* ('insert\s+into\s+public\.' || t.tname || '\s+values\y'))           as hint_values_form,
    (fn.def ~* ('insert\s+into\s+public\.' || t.tname || '\s+select\y'))           as hint_select_form_no_list,
    (fn.def ~* ('insert\s+into\s+public\.' || t.tname || '\s*\([^)]*\yid\y'))      as hint_id_in_column_list,
    (fn.def ~* 'nextval')                                                          as hint_nextval_anywhere,
    (fn.def ~* '\mexecute\m')                                                      as hint_dynamic_sql_anywhere
from fn cross join tbl t
order by fn.signature, t.tname;


-- 9.3 — Per-overload verdict: ALWAYS INCONCLUSIVE (manual review required)
-- Regex cannot prove that EVERY INSERT to each table omits the identity column.
with fn as (
    select p.oid::regprocedure::text as signature,
           p.proowner::regrole::text as owner,
           pg_get_functiondef(p.oid) as def
    from pg_proc p
    join pg_namespace n on n.oid = p.pronamespace
    where n.nspname = 'public' and p.proname = 'apply_gameweek' and p.prokind = 'f'
)
select
    signature,
    owner,
    (def ~* 'nextval')     as hint_nextval_anywhere,
    (def ~* '\mexecute\m') as hint_dynamic_sql_anywhere,
    'INCONCLUSIVE'::text   as status,
    'Regex is non-authoritative (quoted "id", multiple INSERTs per table, and INSERT-like text in comments/strings can mislead). Manually inspect the full pg_get_functiondef() output in 9.1 and confirm EVERY INSERT into gameweeks/matches/gameweek_byes/player_gameweek_history omits the identity column and uses no nextval().'::text as note
from fn
order by signature;


-- =============================================================================
-- PREFLIGHT 10 — CONSOLIDATED READINESS (read-only)
-- This query recomputes the cross-part go/no-go facts in one place. It never
-- returns READY: PREFLIGHT 9.3 is non-authoritative and always requires manual
-- review of the full pg_get_functiondef() output. The final status is BLOCKED
-- when any automated check fails, otherwise INCONCLUSIVE.
-- =============================================================================
-- Snapshot metadata is read ONLY when the snapshot tables exist. Existence is
-- checked with to_regclass (catalog-only, never errors). When the snapshot is
-- absent, sentinel values are used so the snapshot checks below report FAIL
-- (never a SQL error). The only statements sent to the server are SELECTs;
-- \gset / \if are psql client-side and change no database state.
select
    case when to_regclass('public._acl_v414_meta') is not null
          and to_regclass('public._acl_v414_objects') is not null
          and to_regclass('public._acl_v414_grants') is not null
          and to_regclass('public._acl_v414_default_acls') is not null
         then '1' else '0' end as snap_present
\gset
\if :snap_present
select
    coalesce((select value from public._acl_v414_meta where key='snapshot_version'), '') as snap_version,
    coalesce((select value from public._acl_v414_meta where key='database_name'), '')   as snap_db,
    coalesce((select value from public._acl_v414_meta where key='server_version_num'), '') as snap_pg,
    (select count(*) from public._acl_v414_objects)                       as snap_objects,
    case when to_regclass('public._acl_v414_default_acls') is not null then '1' else '0' end as snap_defacl
\gset
\else
select
    '' as snap_version,
    '' as snap_db,
    '' as snap_pg,
    0  as snap_objects,
    '0' as snap_defacl
\gset
\endif
with
ver as (
    select current_setting('server_version_num')::integer as pg_version,
           current_setting('server_version_num')::integer / 10000 as pg_major
),
env as (
    select current_setting('app.acl_expected_env', true) as expected_env,
           current_setting('app.acl_expected_db', true) as expected_db,
           current_database() as db_name
),
role_list(role) as (
    values ('anon'::text),('authenticated'),('service_role')
),
role_info as (
    select rl.role, r.oid, r.rolsuper, r.rolbypassrls
      from role_list rl
      left join pg_roles r on r.rolname = rl.role
),
table_list(tname) as (
    values ('players'),('gameweeks'),('matches'),('gameweek_byes'),('player_gameweek_history')
),
table_info as (
    select tl.tname,
           c.oid as relid,
           c.relkind,
           c.relrowsecurity,
           c.relforcerowsecurity,
           c.relowner
      from table_list tl
      left join pg_class c on c.oid = to_regclass('public.' || tl.tname)
),
func_info as (
    select p.oid,
           p.proname,
           p.prosecdef,
           p.proowner,
           p.proacl,
           p.oid::regprocedure::text as sig
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
     where n.nspname = 'public'
       and p.prokind = 'f'
       and p.proname in (
           'apply_gameweek','create_gameweek_preview_token',
           'assert_gameweek_hold_passed','save_gameweek_fixtures',
           'confirm_gameweek_results')
),
-- Definer inventory spans ALL non-system schemas (pg_catalog, pg_toast*,
-- pg_temp* and information_schema excluded). Allowlist is EXACT overloads.
-- C2 FIX: identity is by function OID (search_path-independent). to_regprocedure
-- with a schema-qualified literal resolves the exact overload regardless of the
-- session search_path; comparing OIDs avoids regprocedure::text qualification
-- differences. NULLs (missing functions) are filtered out.
known_oid as (
    select x
      from (values
        (to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)')),
        (to_regprocedure('public.create_gameweek_preview_token(jsonb)')),
        (to_regprocedure('public.assert_gameweek_hold_passed(bigint)')),
        (to_regprocedure('public.confirm_gameweek_results(bigint,jsonb,jsonb)')),
        (to_regprocedure('public.save_gameweek_fixtures(bigint,jsonb,bigint)'))
      ) as t(x)
     where x is not null
),
definer_scan as (
    select p.oid,
           p.prosecdef,
           n.nspname,
           r.rolname as owner
      from pg_proc p
      join pg_namespace n on n.oid = p.pronamespace
      left join pg_roles r on r.oid = p.proowner
     where n.nspname !~ '^pg_'
       and n.nspname <> 'information_schema'
       and p.prokind = 'f'
       and p.prosecdef
),
definer_info as (
    select
        count(*) as definer_count,
        count(*) filter (
            where not exists (select 1 from known_oid k where k.x = ds.oid)
              and ds.nspname not in ('pgbouncer','storage','vault')
              and ds.oid <> to_regprocedure('public.is_site_admin()')
        ) as unexpected_count,
        string_agg(ds.oid::regprocedure::text, ', ') filter (
            where not exists (select 1 from known_oid k where k.x = ds.oid)
              and ds.nspname not in ('pgbouncer','storage','vault')
              and ds.oid <> to_regprocedure('public.is_site_admin()')
        ) as unexpected,
        count(*) filter (
            where ds.nspname in ('pgbouncer','storage','vault')
        ) as platform_count,
        count(*) filter (
            where ds.oid = to_regprocedure('public.is_site_admin()')
        ) as manual_count,
        count(*) filter (
            where ds.owner in ('anon','authenticated','service_role')
        ) as client_owner_count
      from definer_scan ds
),
required_sig as (
    select
        to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') as apply_oid,
        to_regprocedure('public.create_gameweek_preview_token(jsonb)') as preview_oid,
        to_regprocedure('public.assert_gameweek_hold_passed(bigint)') as hold_oid,
        to_regprocedure('extensions.digest(text,text)') as digest_oid
),
seq_info as (
    select count(*) as identity_sequence_count
      from pg_class s
      join pg_namespace n on n.oid = s.relnamespace
      join pg_depend d
        on d.objid = s.oid
       and d.classid = 'pg_class'::regclass
       and d.refclassid = 'pg_class'::regclass
     where s.relkind = 'S'
       and d.deptype = 'i'
       and n.nspname = 'public'
       and d.refobjid in (
           to_regclass('public.players'),to_regclass('public.gameweeks'),
           to_regclass('public.matches'),to_regclass('public.gameweek_byes'),
           to_regclass('public.player_gameweek_history'))
),
checks(check_name, status, detail) as (
    select 'pg_version',
           case when v.pg_major >= 11 and v.pg_major <= 17 then 'PASS' else 'FAIL' end,
           format('server_version_num=%s major=%s (supported major 11..17)', v.pg_version, v.pg_major)
      from ver v

    union all
    select 'identity',
           case
               when e.expected_env = 'production'
                and e.expected_db is not null
                and e.expected_db = e.db_name then 'PASS'
               else 'FAIL'
           end,
           format('env=%s db=%s expected_db=%s', coalesce(e.expected_env,'NULL'), e.db_name, coalesce(e.expected_db,'NULL'))
      from env e

    union all
    select 'roles',
           case when (select count(*) from role_info where oid is not null) = 3 then 'PASS' else 'FAIL' end,
           format('roles_present=%s',
                  (select count(*) from role_info where oid is not null))
      from ver

    union all
    select 'roles_not_superuser',
           case when not exists (select 1 from role_info where oid is not null and rolsuper) then 'PASS' else 'FAIL' end,
           format('superuser_client_roles=%s',
                  (select count(*) from role_info where oid is not null and rolsuper))
      from ver

    union all
    select 'tables',
           case
               when (select count(*) from table_info where relid is not null) = 5
                and not exists (select 1 from table_info where relid is not null and relkind not in ('r','p'))
               then 'PASS' else 'FAIL'
           end,
           format('tables_present=%s missing_or_bad=%s',
                  (select count(*) from table_info where relid is not null),
                  (select count(*) from table_info where relid is null or relkind not in ('r','p')))
      from ver

    union all
    select 'required_functions',
           case
               when (select apply_oid from required_sig) is not null
                and (select preview_oid from required_sig) is not null
                and (select hold_oid from required_sig) is not null
                and (select digest_oid from required_sig) is not null
               then 'PASS' else 'FAIL'
           end,
           format('apply=%s preview=%s hold=%s digest=%s',
                  (select apply_oid from required_sig),
                  (select preview_oid from required_sig),
                  (select hold_oid from required_sig),
                  (select digest_oid from required_sig))
      from ver

    union all
    select 'definer_inventory',
           case
               when (select unexpected_count from definer_info) <> 0
                 or (select client_owner_count from definer_info) <> 0
               then 'FAIL'
               when (select manual_count from definer_info) > 0
               then 'INCONCLUSIVE'
               else 'PASS'
           end,
           format('definers=%s platform=%s manual=%s unexpected=%s client_owner=%s (%s)',
                  (select definer_count from definer_info),
                  (select platform_count from definer_info),
                  (select manual_count from definer_info),
                  (select unexpected_count from definer_info),
                  (select client_owner_count from definer_info),
                  coalesce((select unexpected from definer_info),'(none)'))
      from ver

    union all
    select 'required_rpc_acl',
           case
               when (select count(*) from role_info
                      where role in ('anon','authenticated','service_role')
                        and oid is not null) < 3 then 'FAIL'
               when has_function_privilege((select oid from role_info where role='service_role'), (select apply_oid from required_sig), 'EXECUTE')
                and has_function_privilege((select oid from role_info where role='service_role'), (select preview_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='anon'), (select apply_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='anon'), (select preview_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='authenticated'), (select apply_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='authenticated'), (select preview_oid from required_sig), 'EXECUTE')
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                     where f.oid in ((select apply_oid from required_sig),
                                     (select preview_oid from required_sig))
                       and a.grantee = 0
                       and a.privilege_type = 'EXECUTE'
                )
                -- P1.4: catch NOINHERIT members that can still SET ROLE to a
                -- grantee (has_function_privilege misses SET-only paths).
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                      join role_info ri on ri.oid is not null
                     where f.oid in ((select apply_oid from required_sig),
                                     (select preview_oid from required_sig))
                       and a.grantee <> 0
                       and a.privilege_type = 'EXECUTE'
                       and (case when (select pg_major from ver) >= 16
                                 then pg_has_role(ri.oid, a.grantee, 'SET')
                                 else pg_has_role(ri.oid, a.grantee, 'MEMBER') end)
                )
               then 'PASS' else 'FAIL'
           end,
           'service_role EXECUTE present; anon/authenticated denied (direct+inherited+SET); PUBLIC EXECUTE absent'
      from ver

    union all
    select 'hold_rpc_acl',
           case
               when (select count(*) from role_info
                      where role in ('anon','authenticated','service_role')
                        and oid is not null) < 3 then 'FAIL'
               when has_function_privilege((select oid from role_info where role='service_role'), (select hold_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='anon'), (select hold_oid from required_sig), 'EXECUTE')
                and not has_function_privilege((select oid from role_info where role='authenticated'), (select hold_oid from required_sig), 'EXECUTE')
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                     where f.oid = (select hold_oid from required_sig)
                       and a.grantee = 0
                       and a.privilege_type = 'EXECUTE'
                )
                -- P1.4: NOINHERIT SET-ROLE path to the hold helper.
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                      join role_info ri on ri.oid is not null
                     where f.oid = (select hold_oid from required_sig)
                       and a.grantee <> 0
                       and a.privilege_type = 'EXECUTE'
                       and (case when (select pg_major from ver) >= 16
                                 then pg_has_role(ri.oid, a.grantee, 'SET')
                                 else pg_has_role(ri.oid, a.grantee, 'MEMBER') end)
                )
               then 'PASS' else 'FAIL'
           end,
           'assert_gameweek_hold_passed: service_role EXECUTE present; anon/authenticated/PUBLIC denied (direct+inherited+SET)'
      from ver

    union all
    select 'legacy_rpc_acl',
           case
               when (select count(*) from role_info
                      where role in ('anon','authenticated','service_role')
                        and oid is not null) < 3 then 'FAIL'
               when not exists (
                    select 1
                      from func_info f
                     where f.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
                       and (
                            has_function_privilege((select oid from role_info where role='anon'), f.oid, 'EXECUTE')
                         or has_function_privilege((select oid from role_info where role='authenticated'), f.oid, 'EXECUTE')
                         or has_function_privilege((select oid from role_info where role='service_role'), f.oid, 'EXECUTE')
                       )
                )
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                     where f.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
                       and a.privilege_type = 'EXECUTE'
                       and a.grantee = 0
                )
                -- P1.4: NOINHERIT SET-ROLE path to a legacy RPC.
                and not exists (
                    select 1
                      from func_info f
                      cross join lateral aclexplode(coalesce(f.proacl, acldefault('f', f.proowner))) a
                      join role_info ri on ri.oid is not null
                     where f.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
                       and a.grantee <> 0
                       and a.privilege_type = 'EXECUTE'
                       and (case when (select pg_major from ver) >= 16
                                 then pg_has_role(ri.oid, a.grantee, 'SET')
                                 else pg_has_role(ri.oid, a.grantee, 'MEMBER') end)
                )
               then 'PASS' else 'FAIL'
           end,
           'legacy RPC EXECUTE absent for PUBLIC and client roles (effective privilege incl SET-ROLE)'
      from ver

    union all
    select 'table_select',
           case
               when not exists (
                    select 1
                      from role_info ri
                      cross join table_info ti
                     where ri.oid is not null
                       and ti.relid is not null
                       and not has_table_privilege(ri.oid, ti.relid, 'SELECT')
               )
               then 'PASS' else 'FAIL'
           end,
           'all client roles retain table-level SELECT'
      from ver

    union all
    select 'schema_usage',
           case
               when not exists (
                    select 1 from role_info
                     where oid is not null
                       and not has_schema_privilege(oid, 'public', 'USAGE')
               )
               then 'PASS' else 'FAIL'
           end,
           'all client roles retain USAGE on schema public'
      from ver

    union all
    select 'identity_sequences',
           case when (select identity_sequence_count from seq_info) = 5 then 'PASS' else 'FAIL' end,
           format('identity_sequence_count=%s',
                  (select identity_sequence_count from seq_info))
      from ver

    union all
    select 'snapshot',
           case
               when :'snap_present' = '1'
                and NULLIF(:'snap_version','') = '4.1.4'
                and NULLIF(:'snap_db','') = current_database()
                and (case when NULLIF(:'snap_pg','') ~ '^[0-9]+$' then NULLIF(:'snap_pg','')::integer else null end) = (select pg_version from ver)
                and NULLIF(:'snap_objects','')::bigint > 0
               then 'PASS' else 'FAIL'
           end,
           'v4.1.4 snapshot present AND metadata (version/database/server_version) valid AND objects captured'
      from ver

    union all
    select 'default_acl_snapshot',
           case
               when :'snap_defacl' = '1'
                and NULLIF(:'snap_version','') = '4.1.4'
               then 'PASS' else 'FAIL'
           end,
           'v4.1.4 default ACL snapshot table present AND snapshot metadata valid'
      from ver

    union all
    select 'preflight_9_3_manual_review',
           'INCONCLUSIVE',
           'regex inspection is non-authoritative; manually inspect PREFLIGHT 9.1 for every INSERT'
      from ver
)
select check_name, status, detail
  from checks
union all
select 'FINAL_MIGRATION_READINESS',
       case
           when bool_or(status = 'FAIL') then 'BLOCKED'
           else 'INCONCLUSIVE'
       end,
       'Automated checks are necessary but not sufficient; PREFLIGHT 9.3 requires manual review. Never READY from this query.'
  from checks
order by check_name;