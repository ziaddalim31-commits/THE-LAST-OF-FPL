\set ON_ERROR_STOP on
begin;

select public.hosted_test_assert();

do $$
begin
    if to_regclass('public.gameweeks') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweeks'; end if;
    if to_regclass('public.players') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.players'; end if;
    if to_regclass('public.matches') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.matches'; end if;
    if to_regclass('public.gameweek_byes') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.gameweek_byes'; end if;
    if to_regclass('public.player_gameweek_history') is null then raise exception 'PREFLIGHT_MISSING_TABLE: public.player_gameweek_history'; end if;
    if to_regnamespace('extensions') is null
       or not exists (
           select 1 from pg_extension e
           where e.extname = 'pgcrypto'
             and e.extnamespace = 'extensions'::regnamespace
       ) then
        raise exception 'PREFLIGHT_PGCRYPTO_SCHEMA: pgcrypto in extensions schema is required';
    end if;
end $$;

do $$
declare
    v_rel regclass;
    v_role text;
    v_acl record;
    v_seq record;
    v_signature text;
begin
    if current_setting('server_version_num')::integer < 160000 then
        raise exception 'HOSTED_APPLY_REQUIRES_POSTGRES_16';
    end if;
    foreach v_role in array array['anon','authenticated','service_role'] loop
        if not exists (select 1 from pg_roles where rolname = v_role) then
            raise exception 'HOSTED_APPLY_ROLE_MISSING: %', v_role;
        end if;
    end loop;

    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        execute format('revoke insert, update, delete, truncate, references, trigger on table %s from public, anon, authenticated, service_role', v_rel);
        for v_acl in
            select a.attname
              from pg_attribute a
             where a.attrelid = v_rel
               and a.attnum > 0
               and not a.attisdropped
        loop
            execute format('revoke insert (%I), update (%I), references (%I) on table %s from public, anon, authenticated, service_role', v_acl.attname, v_acl.attname, v_acl.attname, v_rel);
        end loop;
    end loop;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
          join pg_class c on c.oid = d.refobjid
         where s.relkind = 'S'
           and c.oid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass
           )
    loop
        execute format('revoke all on sequence %I.%I from public, anon, authenticated, service_role', v_seq.nspname, v_seq.relname);
    end loop;

    for v_signature in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_signature);
    end loop;
end $$;

-- API reads player_gameweek_history through service_role only.
revoke select on table public.player_gameweek_history from public, anon, authenticated;
grant select on table public.player_gameweek_history to service_role;

alter table public.gameweeks add column if not exists finalized_at timestamptz;
alter table public.gameweeks add column if not exists applied_preview_token text;

do $$
declare
    v_data_type text;
    v_is_generated text;
begin
    select data_type, is_generated into v_data_type, v_is_generated
      from information_schema.columns
     where table_schema = 'public'
       and table_name = 'gameweeks'
       and column_name = 'applied_preview_token';
    if v_data_type is distinct from 'text' or v_is_generated is distinct from 'NEVER' then
        raise exception 'PREFLIGHT_APPLIED_TOKEN_TYPE: public.gameweeks.applied_preview_token must be a writable text column';
    end if;
end $$;

create or replace function public.assert_gameweek_hold_passed(p_gameweek_id bigint)
returns timestamptz
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_finalized_at timestamptz;
    v_status text;
begin
    select finalized_at, upper(status) into v_finalized_at, v_status
      from public.gameweeks where id = p_gameweek_id;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_status = 'COMPLETED' then return null; end if;
    if v_finalized_at is null then
        raise exception 'HOLD_NOT_STARTED: finalized_at is null (no final snapshot stamped yet)';
    end if;
    if now() < v_finalized_at + interval '24 hours' then
        raise exception 'HOLD_ACTIVE: 24h post-gameweek hold in effect until %',
            (v_finalized_at + interval '24 hours');
    end if;
    return v_finalized_at + interval '24 hours';
end;
$$;

revoke all on function public.assert_gameweek_hold_passed(bigint) from public;
revoke all on function public.assert_gameweek_hold_passed(bigint) from anon;
revoke all on function public.assert_gameweek_hold_passed(bigint) from authenticated;
grant execute on function public.assert_gameweek_hold_passed(bigint) to service_role;

create or replace function public.create_gameweek_preview_token(p_payload jsonb)
returns text
language sql
security definer
set search_path = pg_catalog
as $$
    select encode(extensions.digest(p_payload::text, 'sha256'), 'hex')
$$;
revoke all on function public.create_gameweek_preview_token(jsonb) from public;
revoke all on function public.create_gameweek_preview_token(jsonb) from anon;
revoke all on function public.create_gameweek_preview_token(jsonb) from authenticated;
grant execute on function public.create_gameweek_preview_token(jsonb) to service_role;

create or replace function public.apply_gameweek(
    p_gameweek_id bigint,
    p_results jsonb,
    p_player_updates jsonb,
    p_fpl_final boolean,
    p_fpl_data_checked boolean,
    p_fpl_stale boolean,
    p_preview_token text,
    p_fpl_mapping jsonb default '{}'::jsonb,
    p_snapshot_meta jsonb default '{}'::jsonb,
    p_fixtures jsonb default null,
    p_bye_player_id bigint default null
)
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog
as $$
declare
    v_gw_number integer;
    v_gw_chapter text;
    v_status text;
    v_finalized_at timestamptz;
    v_hold_until timestamptz;
    v_match_count integer;
    v_result_count integer;
    v_player_count integer;
    v_expected_player_count integer;
    v_history_count integer;
    v_active_count integer;
    v_fixture_count integer;
    v_expected_fixtures integer;
    v_bye_count integer;
    v_inserted_count integer;
    v_next_gw_id bigint;
    v_next_gw_status text;
    v_next_gw_chapter text;
    v_token_hash text;
    v_current_match_count integer;
    v_post_result_active_count integer;
begin
    select gw_number, chapter, upper(status), finalized_at
      into v_gw_number, v_gw_chapter, v_status, v_finalized_at
      from public.gameweeks where id = p_gameweek_id for update;
    if not found then raise exception 'GAMEWEEK_NOT_FOUND'; end if;
    if v_gw_number is null then raise exception 'GAMEWEEK_NUMBER_REQUIRED'; end if;
    if v_gw_chapter is null or btrim(v_gw_chapter) = '' then raise exception 'GAMEWEEK_CHAPTER_REQUIRED'; end if;

    if v_status = 'COMPLETED' then
        if p_preview_token is not null and exists (
            select 1 from public.gameweeks
             where id = p_gameweek_id and applied_preview_token = p_preview_token
        ) then
            return jsonb_build_object('decision','ALREADY_APPLIED','gameweek_id',p_gameweek_id);
        end if;
        return jsonb_build_object('decision','REPLAY_TOKEN_MISMATCH','gameweek_id',p_gameweek_id);
    end if;
    if v_status is distinct from 'PENDING' then
        raise exception 'INVALID_STATE: gameweek status is %', v_status;
    end if;

    if jsonb_typeof(p_snapshot_meta) is distinct from 'object'
       or p_snapshot_meta->'final' is distinct from to_jsonb(p_fpl_final)
       or p_snapshot_meta->'data_checked' is distinct from to_jsonb(p_fpl_data_checked)
       or p_snapshot_meta->'stale' is distinct from to_jsonb(p_fpl_stale)
       or not (p_snapshot_meta ? 'updated_at')
       or (p_snapshot_meta->'updated_at' <> 'null'::jsonb
           and jsonb_typeof(p_snapshot_meta->'updated_at') is distinct from 'string') then
        raise exception 'SNAPSHOT_METADATA_MISMATCH';
    end if;

    if v_finalized_at is null then
        if p_fpl_final is true and p_fpl_data_checked is true and p_fpl_stale is false then
            update public.gameweeks set finalized_at = now()
             where id = p_gameweek_id and finalized_at is null;
            if not found then
                select finalized_at into v_finalized_at from public.gameweeks where id = p_gameweek_id;
            else
                v_finalized_at := now();
            end if;
            return jsonb_build_object('decision','HOLD_STARTED','gameweek_id',p_gameweek_id,
                'hold_until', v_finalized_at + interval '24 hours');
        else
            return jsonb_build_object('decision','NOT_FINAL','gameweek_id',p_gameweek_id);
        end if;
    end if;

    v_hold_until := v_finalized_at + interval '24 hours';
    if now() < v_hold_until then
        return jsonb_build_object('decision','IN_HOLD','gameweek_id',p_gameweek_id,'hold_until',v_hold_until);
    end if;

    if p_fpl_final is not true or p_fpl_data_checked is not true or p_fpl_stale is not false then
        return jsonb_build_object('decision','DATA_NOT_READY','gameweek_id',p_gameweek_id);
    end if;

    -- HOLD GUARD (restored): re-assert the real 24h hold on the apply path.
    -- HOLD_STARTED / IN_HOLD / DATA_NOT_READY already returned above, so this
    -- only raises HOLD_NOT_STARTED / HOLD_ACTIVE when the hold is not satisfied.
    perform public.assert_gameweek_hold_passed(p_gameweek_id);

    v_token_hash := encode(
        extensions.digest(
            jsonb_build_object(
                'gameweek_id', p_gameweek_id,
                'results', p_results,
                'player_updates', p_player_updates,
                'fpl_final', p_fpl_final,
                'fpl_data_checked', p_fpl_data_checked,
                'fpl_stale', p_fpl_stale,
                'fpl_mapping', p_fpl_mapping,
                'snapshot_meta', p_snapshot_meta,
                'fixtures', p_fixtures,
                'bye_player_id', p_bye_player_id
            )::text,
            'sha256'
        ), 'hex');
    if p_preview_token is null or p_preview_token <> v_token_hash then
        return jsonb_build_object('decision','PREVIEW_TOKEN_INVALID','gameweek_id',p_gameweek_id);
    end if;

    if jsonb_typeof(p_results) is distinct from 'array'
       or jsonb_typeof(p_player_updates) is distinct from 'array' then
        raise exception 'INVALID_CONFIRMATION_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_results) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'match_id' and e.elem ? 'points_a' and e.elem ? 'points_b' and e.elem ? 'winner_id' and e.elem ? 'winner_method') then true
                   when jsonb_typeof(e.elem->'match_id') is distinct from 'number' then true
                   when (e.elem->>'match_id')::numeric is distinct from trunc((e.elem->>'match_id')::numeric) then true
                   when (e.elem->>'match_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'points_a') is distinct from 'number' then true
                   when (e.elem->>'points_a')::numeric is distinct from trunc((e.elem->>'points_a')::numeric) then true
                   when (e.elem->>'points_a')::numeric < 0 then true
                   when jsonb_typeof(e.elem->'points_b') is distinct from 'number' then true
                   when (e.elem->>'points_b')::numeric is distinct from trunc((e.elem->>'points_b')::numeric) then true
                   when (e.elem->>'points_b')::numeric < 0 then true
                   when jsonb_typeof(e.elem->'winner_id') is distinct from 'number' then true
                   when (e.elem->>'winner_id')::numeric is distinct from trunc((e.elem->>'winner_id')::numeric) then true
                   when (e.elem->>'winner_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'winner_method') is distinct from 'string' then true
                   when e.elem->>'winner_method' is null then true
                   when e.elem ? 'tiebreak' and nullif(e.elem->'tiebreak','null'::jsonb) is not null
                        and jsonb_typeof(e.elem->'tiebreak') is distinct from 'object' then true
                   else false end
    ) then
        raise exception 'INVALID_MATCH_RESULT_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_array_elements(p_player_updates) with ordinality as e(elem, ord)
        where case when jsonb_typeof(e.elem) is distinct from 'object' then true
                   when not (e.elem ? 'player_id' and e.elem ? 'status' and e.elem ? 'hearts' and e.elem ? 'is_infected' and e.elem ? 'is_active' and e.elem ? 'before') then true
                   when jsonb_typeof(e.elem->'player_id') is distinct from 'number' then true
                   when (e.elem->>'player_id')::numeric is distinct from trunc((e.elem->>'player_id')::numeric) then true
                   when (e.elem->>'player_id')::numeric <= 0 then true
                   when jsonb_typeof(e.elem->'status') is distinct from 'string' then true
                   when (e.elem->>'status') not in ('SAFE','NORMAL','DANGER') then true
                   when jsonb_typeof(e.elem->'hearts') is distinct from 'number' then true
                   when (e.elem->>'hearts')::numeric is distinct from trunc((e.elem->>'hearts')::numeric) then true
                   when (e.elem->>'hearts')::numeric < 0 then true
                   when (e.elem->>'hearts')::numeric > 3 then true
                   when jsonb_typeof(e.elem->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'is_active') is distinct from 'boolean' then true
                   when jsonb_typeof(e.elem->'before') is distinct from 'object' then true
                   when not (e.elem->'before' ? 'status' and e.elem->'before' ? 'hearts' and e.elem->'before' ? 'is_infected' and e.elem->'before' ? 'is_active') then true
                   else false end
    ) then
        raise exception 'INVALID_PLAYER_UPDATE_PAYLOAD';
    end if;

    if exists (
        select 1 from jsonb_to_recordset(p_player_updates) as x(player_id bigint, "before" jsonb)
        where case when jsonb_typeof(x."before"->'status') is distinct from 'string' then true
                   when (x."before"->>'status') not in ('SAFE','NORMAL','DANGER','ELIMINATED') then true
                   when jsonb_typeof(x."before"->'hearts') is distinct from 'number' then true
                   when (x."before"->>'hearts')::numeric is distinct from trunc((x."before"->>'hearts')::numeric) then true
                   when (x."before"->>'hearts')::numeric < 0 or (x."before"->>'hearts')::numeric > 3 then true
                   when jsonb_typeof(x."before"->'is_infected') is distinct from 'boolean' then true
                   when jsonb_typeof(x."before"->'is_active') is distinct from 'boolean' then true
                   else false end
    ) then
        raise exception 'INVALID_BEFORE_STATE';
    end if;

    lock table public.players in share mode;
    perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
    select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
    select count(*) into v_current_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_bye_count from public.gameweek_byes where gameweek_id = p_gameweek_id;
    if v_active_count < 2 and v_gw_number < 14 then
        raise exception 'TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; no result changes were committed';
    end if;
    if v_active_count < 2 or v_current_match_count <> floor(v_active_count / 2.0)::integer
       or v_bye_count <> (v_active_count % 2) then
        raise exception 'CURRENT_FIXTURE_ROSTER_INVALID';
    end if;
    if exists (
        select 1 from (
            select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
        ) covered group by player_id having count(*) > 1
    ) then
        raise exception 'CURRENT_FIXTURE_DUPLICATE_PARTICIPATION';
    end if;
    if (select count(distinct player_id) from (
        select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
        union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
        union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
    ) covered) <> v_active_count
       or exists (
        select 1 from (
            select player_a_id as player_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union all select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id
        ) covered left join public.players p on p.id = covered.player_id
        where p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0
    ) then
        raise exception 'CURRENT_FIXTURE_ROSTER_INVALID';
    end if;

    perform 1 from public.players
     where id in (select player_a_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                  union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id)
     order by id for update;

    select count(*) into v_match_count from public.matches where gameweek_id = p_gameweek_id;
    select count(*) into v_result_count from jsonb_to_recordset(p_results) as x(match_id bigint);
    if v_match_count = 0 or v_result_count <> v_match_count then
        raise exception 'RESULT_MATCH_COUNT_MISMATCH';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
          left join public.matches m on m.id = x.match_id and m.gameweek_id = p_gameweek_id
         where m.id is null
            or upper(m.status) is distinct from 'PENDING'
            or x.points_a is null or x.points_a < 0
            or x.points_b is null or x.points_b < 0
            or x.winner_id is null
            or x.winner_id not in (m.player_a_id, m.player_b_id)
            or x.winner_method is null
            or (x.points_a > x.points_b and x.winner_id is distinct from m.player_a_id)
            or (x.points_a > x.points_b and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_a > x.points_b and x.tiebreak is not null)
            or (x.points_b > x.points_a and x.winner_id is distinct from m.player_b_id)
            or (x.points_b > x.points_a and x.winner_method is distinct from 'FPL_POINTS')
            or (x.points_b > x.points_a and x.tiebreak is not null)
            or (x.points_a = x.points_b and x.winner_method not in ('VICE_CAPTAIN_POINTS','BENCH_POINTS'))
            or (x.points_a = x.points_b and x.tiebreak is null)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true else not (x.tiebreak ? 'winner' and x.tiebreak ? 'method' and x.tiebreak ? 'values') end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'winner') is distinct from 'number' then true else (x.tiebreak->>'winner')::numeric is distinct from x.winner_id::numeric end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'method') is distinct from 'string' then true else (x.tiebreak->>'method') is distinct from x.winner_method end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true else not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) end)
            or (x.points_a = x.points_b and case when jsonb_typeof(x.tiebreak) is distinct from 'object' then true when jsonb_typeof(x.tiebreak->'values') is distinct from 'object' then true when not ((x.tiebreak->'values') ? m.player_a_id::text and (x.tiebreak->'values') ? m.player_b_id::text) then true when jsonb_typeof((x.tiebreak->'values')->(m.player_a_id::text)) is distinct from 'number' then true when jsonb_typeof((x.tiebreak->'values')->(m.player_b_id::text)) is distinct from 'number' then true when (x.tiebreak->'values'->>m.player_a_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_a_id::text)::numeric) then true when (x.tiebreak->'values'->>m.player_b_id::text)::numeric is distinct from trunc((x.tiebreak->'values'->>m.player_b_id::text)::numeric) then true else case when x.winner_id = m.player_a_id then (x.tiebreak->'values'->>m.player_a_id::text)::numeric <= (x.tiebreak->'values'->>m.player_b_id::text)::numeric else (x.tiebreak->'values'->>m.player_b_id::text)::numeric <= (x.tiebreak->'values'->>m.player_a_id::text)::numeric end end)
    ) then
        raise exception 'INVALID_MATCH_RESULT';
    end if;

    if (select count(distinct match_id) from jsonb_to_recordset(p_results) as x(match_id bigint)) <> v_result_count then
        raise exception 'DUPLICATE_MATCH_RESULT';
    end if;

    select count(distinct participant_id) into v_expected_player_count
      from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
            union select player_b_id from public.matches where gameweek_id = p_gameweek_id
            union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants;

    select count(*) into v_player_count
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint);
    if v_player_count <> v_expected_player_count then
        raise exception 'PLAYER_UPDATE_COUNT_MISMATCH';
    end if;
    if (select count(distinct player_id) from jsonb_to_recordset(p_player_updates) as x(player_id bigint)) <> v_player_count then
        raise exception 'DUPLICATE_PLAYER_UPDATE';
    end if;

    if exists (
        select 1
          from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
          left join public.players p on p.id = x.player_id
         where p.id is null
            or x."before" is null
            or (x."before"->>'status') is distinct from p.status
            or (x."before"->>'hearts')::numeric is distinct from p.hearts::numeric
            or (x."before"->>'is_infected')::boolean is distinct from p.is_infected
            or (x."before"->>'is_active')::boolean is distinct from p.is_active
    ) then
        raise exception 'PLAYER_STATE_CHANGED_SINCE_PREVIEW';
    end if;

    if exists (
        select 1 from (select player_a_id as participant_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_b_id from public.matches where gameweek_id = p_gameweek_id
                      union select player_id from public.gameweek_byes where gameweek_id = p_gameweek_id) participants
        left join jsonb_to_recordset(p_player_updates) as x(player_id bigint) on x.player_id = participants.participant_id
        where x.player_id is null
    ) then
        raise exception 'PLAYER_UPDATE_COVERAGE_INCOMPLETE';
    end if;

    if v_gw_number < 14 then
        select count(*) into v_post_result_active_count
          from jsonb_to_recordset(p_player_updates) as x(hearts integer, is_active boolean)
         where x.is_active is true and x.hearts > 0;
        if v_post_result_active_count < 2 then
            raise exception 'TERMINAL_TOURNAMENT_REQUIRES_RULES: fewer than two active players remain before GW14; no result changes were committed';
        end if;
    end if;

    insert into public.player_gameweek_history (gameweek_id, player_id, status_before, status_after, hearts_before, hearts_after, infected_before, infected_after, active_before, active_after)
    select p_gameweek_id, x.player_id,
           upper(x."before"->>'status'),
           case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           (x."before"->>'hearts')::integer, x.hearts,
           (x."before"->>'is_infected')::boolean, x.is_infected,
           (x."before"->>'is_active')::boolean, x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb);
    get diagnostics v_history_count = row_count;
    if v_history_count <> v_player_count then raise exception 'HISTORY_WRITE_INCOMPLETE'; end if;

    update public.matches m
       set points_a = x.points_a, points_b = x.points_b, winner_id = x.winner_id,
           winner_method = x.winner_method, tiebreak = x.tiebreak, status = 'COMPLETED'
      from jsonb_to_recordset(p_results) as x(match_id bigint, points_a integer, points_b integer, winner_id bigint, winner_method text, tiebreak jsonb)
     where m.id = x.match_id and m.gameweek_id = p_gameweek_id;

    update public.players p
       set status = case when x.is_active then upper(x.status) else 'ELIMINATED' end,
           hearts = x.hearts, is_infected = x.is_infected, is_active = x.is_active
      from jsonb_to_recordset(p_player_updates) as x(player_id bigint, status text, hearts integer, is_infected boolean, is_active boolean, "before" jsonb)
     where p.id = x.player_id;

    update public.gameweeks set status = 'COMPLETED', applied_preview_token = p_preview_token
     where id = p_gameweek_id and upper(status) is not distinct from 'PENDING';
    if not found then raise exception 'GAMEWEEK_CONFIRMATION_RACE'; end if;

    if v_gw_number < 14 then
        insert into public.gameweeks (gw_number, chapter, status)
        select v_gw_number + 1, v_gw_chapter, 'PENDING'
        where not exists (select 1 from public.gameweeks where gw_number = v_gw_number + 1)
        on conflict (gw_number) do nothing;

        select id into v_next_gw_id from public.gameweeks where gw_number = v_gw_number + 1;
        if v_next_gw_id is null then raise exception 'NEXT_GAMEWEEK_INCONSISTENT'; end if;
        select upper(status), chapter into v_next_gw_status, v_next_gw_chapter
          from public.gameweeks where id = v_next_gw_id;
        if v_next_gw_status is distinct from 'PENDING' or v_next_gw_chapter is distinct from v_gw_chapter then
            raise exception 'NEXT_GAMEWEEK_INCONSISTENT';
        end if;

        if exists (select 1 from public.matches where gameweek_id = v_next_gw_id)
           or exists (select 1 from public.gameweek_byes where gameweek_id = v_next_gw_id) then
            lock table public.players in share mode;
            perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
            select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
            select count(*) into v_fixture_count from public.matches where gameweek_id = v_next_gw_id;
            select count(*) into v_bye_count from public.gameweek_byes where gameweek_id = v_next_gw_id;
            v_expected_fixtures := floor(v_active_count / 2.0)::integer;
            if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if p_fixtures is null or p_fixtures is distinct from (
                select coalesce(jsonb_agg(jsonb_build_object('player_a_id', player_a_id, 'player_b_id', player_b_id) order by id), '[]'::jsonb)
                  from public.matches where gameweek_id = v_next_gw_id
            ) or p_bye_player_id is distinct from (
                select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id limit 1
            ) then
                raise exception 'FIXTURE_PREVIEW_STALE';
            end if;

            if exists (
                select 1 from public.matches m
                left join public.players a on a.id = m.player_a_id
                left join public.players b on b.id = m.player_b_id
                where m.gameweek_id = v_next_gw_id
                  and (upper(m.status) is distinct from 'PENDING'
                    or a.id is null or a.is_active is distinct from true or a.hearts is null or a.hearts <= 0
                    or b.id is null or b.is_active is distinct from true or b.hearts is null or b.hearts <= 0
                    or m.player_a_id = m.player_b_id)
            ) or exists (
                select 1 from public.gameweek_byes bye
                left join public.players p on p.id = bye.player_id
                where bye.gameweek_id = v_next_gw_id
                  and (p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0)
            ) then
                raise exception 'FIXTURE_PLAYER_INVALID';
            end if;

            if exists (
                select 1 from (
                    select player_a_id as pid from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) p group by pid having count(*) > 1
            ) then
                raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
            end if;

            if (select count(distinct player_id) from (
                select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
            ) covered) <> v_active_count then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if exists (
                select 1 from (
                    select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) covered left join public.players p on p.id = covered.player_id
                where p.id is null or p.is_active is distinct from true or p.hearts is null or p.hearts <= 0
            ) then raise exception 'INELIGIBLE_PLAYER_IN_FIXTURES'; end if;

            if exists (
                select 1 from public.matches a
                join public.matches b on b.gameweek_id = a.gameweek_id and b.id > a.id
                  and least(a.player_a_id,a.player_b_id) = least(b.player_a_id,b.player_b_id)
                  and greatest(a.player_a_id,a.player_b_id) = greatest(b.player_a_id,b.player_b_id)
                where a.gameweek_id = v_next_gw_id
            ) then raise exception 'DUPLICATE_FIXTURE'; end if;

            if exists (
                select 1 from (
                    select player_a_id as player_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_b_id from public.matches where gameweek_id = v_next_gw_id
                    union all select player_id from public.gameweek_byes where gameweek_id = v_next_gw_id
                ) covered group by player_id having count(*) > 1
            ) then raise exception 'PLAYER_IN_MULTIPLE_FIXTURES'; end if;

            if exists (
                select 1 from public.matches proposed
                join public.gameweeks old_gw on old_gw.gw_number < v_gw_number + 1
                  and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
                join public.matches old_match on old_match.gameweek_id = old_gw.id
                  and ((old_match.player_a_id = proposed.player_a_id and old_match.player_b_id = proposed.player_b_id)
                    or (old_match.player_a_id = proposed.player_b_id and old_match.player_b_id = proposed.player_a_id))
                where proposed.gameweek_id = v_next_gw_id
            ) then raise exception 'REMATCH_NOT_ALLOWED'; end if;
        else
            if p_fixtures is null then
                raise exception 'FIXTURES_REQUIRED: next gameweek fixtures must be supplied for GW < 14';
            end if;
            if jsonb_typeof(p_fixtures) is distinct from 'array' then
                raise exception 'INVALID_FIXTURE_PAYLOAD';
            end if;

            lock table public.players in share mode;
            perform 1 from public.players where is_active = true and hearts > 0 order by id for update;
            select count(*) into v_active_count from public.players where is_active = true and hearts > 0;
            select count(*) into v_fixture_count from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);

            v_expected_fixtures := floor(v_active_count / 2.0)::integer;
            v_bye_count := case when p_bye_player_id is null then 0 else 1 end;
            if v_active_count < 2 or v_fixture_count <> v_expected_fixtures or v_bye_count <> (v_active_count % 2) then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if exists (
                select 1 from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                left join public.players a on a.id = x.player_a_id
                left join public.players b on b.id = x.player_b_id
                where x.player_a_id is null or x.player_b_id is null
                   or x.player_a_id = x.player_b_id
                   or a.id is null or b.id is null
                   or a.hearts is null or a.hearts <= 0
                   or b.hearts is null or b.hearts <= 0
                   or a.is_active is distinct from true
                   or b.is_active is distinct from true
            ) then
                raise exception 'FIXTURE_PLAYER_INVALID';
            end if;

            if exists (
                select 1 from (
                    select least(player_a_id, player_b_id) as lo, greatest(player_a_id, player_b_id) as hi
                      from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                ) n group by lo, hi having count(*) > 1
            ) then
                raise exception 'DUPLICATE_FIXTURE';
            end if;

            if exists (
                select 1 from (
                    select player_a_id as pid from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                    union all
                    select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                ) p group by pid having count(*) > 1
            ) then
                raise exception 'PLAYER_IN_MULTIPLE_FIXTURES';
            end if;

            if (select count(distinct player_id) from (
                select player_a_id as player_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                union all
                select player_b_id from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                union all
                select p_bye_player_id where p_bye_player_id is not null
            ) covered) <> v_active_count then
                raise exception 'FIXTURE_ROSTER_COVERAGE_INVALID';
            end if;

            if p_bye_player_id is not null and not exists (
                select 1 from public.players where id = p_bye_player_id and is_active = true and hearts > 0
            ) then
                raise exception 'BYE_PLAYER_NOT_ACTIVE';
            end if;

            if exists (
                select 1
                  from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint)
                  join public.matches old_match on old_match.gameweek_id <> v_next_gw_id
                    and ((old_match.player_a_id = x.player_a_id and old_match.player_b_id = x.player_b_id)
                      or (old_match.player_a_id = x.player_b_id and old_match.player_b_id = x.player_a_id))
                  join public.gameweeks old_gw on old_gw.id = old_match.gameweek_id
                 where old_gw.gw_number < v_gw_number + 1
                   and upper(trim(coalesce(old_gw.chapter,''))) = upper(trim(coalesce(v_gw_chapter,'')))
            ) then
                raise exception 'REMATCH_NOT_ALLOWED';
            end if;

            insert into public.matches (gameweek_id, player_a_id, player_b_id, status)
            select v_next_gw_id, x.player_a_id, x.player_b_id, 'PENDING'
              from jsonb_to_recordset(p_fixtures) as x(player_a_id bigint, player_b_id bigint);
            get diagnostics v_inserted_count = row_count;
            if v_inserted_count <> v_fixture_count then raise exception 'FIXTURE_INSERT_INCOMPLETE'; end if;

            if p_bye_player_id is not null then
                insert into public.gameweek_byes (gameweek_id, player_id) values (v_next_gw_id, p_bye_player_id);
            end if;
        end if;
    end if;

    return jsonb_build_object(
        'decision','APPLIED','gameweek_id',p_gameweek_id,
        'matches_completed',v_match_count,'players_updated',v_player_count,
        'history_rows_created',v_history_count,
        'next_gameweek_created', (v_gw_number < 14));
end;
$$;

revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from public;
revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from anon;
revoke all on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) from authenticated;
grant execute on function public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint) to service_role;

-- ACL / RLS lockdown verification (restored): verify ownership, SECURITY DEFINER,
-- forced RLS, residual privileges and PUBLIC ACLs instead of trusting REVOKE alone.
do $$
declare
    v_rel regclass;
    v_owner oid;
    v_apply_owner oid;
    v_seq record;
    v_role text;
    v_priv text;
    v_signature text;
    v_bad text[] := '{}';
begin
    if to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)') is null
       or to_regprocedure('public.create_gameweek_preview_token(jsonb)') is null
       or to_regprocedure('public.assert_gameweek_hold_passed(bigint)') is null then
        raise exception 'ACL_LOCKDOWN_REQUIRED_RPC_MISSING';
    end if;

    select proowner into v_apply_owner
      from pg_proc
     where oid = to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)');

    if not exists (
        select 1 from pg_proc
         where oid = to_regprocedure('public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)')
           and prosecdef
    ) then
        raise exception 'APPLY_GAMEWEEK_MUST_BE_SECURITY_DEFINER';
    end if;
    if not exists (
        select 1 from pg_proc
         where oid = to_regprocedure('public.create_gameweek_preview_token(jsonb)')
           and prosecdef
    ) then
        raise exception 'PREVIEW_TOKEN_MUST_BE_SECURITY_DEFINER';
    end if;

    foreach v_rel in array array[
        'public.players'::regclass,
        'public.gameweeks'::regclass,
        'public.matches'::regclass,
        'public.gameweek_byes'::regclass,
        'public.player_gameweek_history'::regclass
    ] loop
        select c.relowner into v_owner from pg_class c where c.oid = v_rel;
        if v_owner in (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) then
            v_bad := array_append(v_bad, 'target_role_owns:' || v_rel::text);
        end if;
        if not (has_table_privilege(v_apply_owner, v_rel::text, 'INSERT')
            and has_table_privilege(v_apply_owner, v_rel::text, 'UPDATE')
            and has_table_privilege(v_apply_owner, v_rel::text, 'DELETE')) then
            v_bad := array_append(v_bad, 'apply_owner_lacks_table_write:' || v_rel::text);
        end if;
        if (select relforcerowsecurity from pg_class where oid = v_rel)
           and not (select rolbypassrls from pg_roles where oid = v_apply_owner) then
            v_bad := array_append(v_bad, 'apply_owner_blocked_by_forced_rls:' || v_rel::text);
        end if;

        foreach v_role in array array['anon','authenticated','service_role'] loop
            foreach v_priv in array array['INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER'] loop
                if has_table_privilege(v_role, v_rel::text, v_priv) then
                    v_bad := array_append(v_bad, 'residual_table_privilege:' || v_role || ':' || v_rel::text || ':' || v_priv);
                end if;
            end loop;
            if exists (
                select 1 from pg_attribute a
                cross join unnest(array['INSERT','UPDATE','REFERENCES']) p(priv)
                 where a.attrelid = v_rel and a.attnum > 0 and not a.attisdropped
                   and has_column_privilege(v_role, v_rel::text, a.attname, p.priv)
            ) then
                v_bad := array_append(v_bad, 'residual_column_privilege:' || v_role || ':' || v_rel::text);
            end if;
        end loop;

        if exists (
            select 1 from aclexplode(coalesce((select relacl from pg_class where oid = v_rel), acldefault('r', v_owner))) x
             where x.grantee = 0 and x.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
        ) then
            v_bad := array_append(v_bad, 'public_table_write_acl:' || v_rel::text);
        end if;
        if exists (
            select 1 from aclexplode(coalesce((select relacl from pg_class where oid = v_rel), acldefault('r', v_owner))) x
            cross join (select oid, rolname from pg_roles where rolname in ('anon','authenticated','service_role')) target
             where x.grantee <> 0 and x.privilege_type in ('INSERT','UPDATE','DELETE','TRUNCATE','REFERENCES','TRIGGER')
               and (pg_has_role(target.oid, x.grantee, 'USAGE') or pg_has_role(target.oid, x.grantee, 'SET'))
        ) then
            v_bad := array_append(v_bad, 'inherited_table_write_acl:' || v_rel::text);
        end if;
        if exists (
            select 1 from pg_attribute a
            cross join lateral aclexplode(a.attacl) as x
             where a.attrelid = v_rel
               and a.attacl is not null
               and array_length(a.attacl, 1) > 0
               and x.grantee = 0
               and x.privilege_type in ('INSERT','UPDATE','REFERENCES')
        ) then
            v_bad := array_append(v_bad, 'public_column_write_acl:' || v_rel::text);
        end if;
    end loop;

    for v_seq in
        select distinct s.oid, s.relname, n.nspname, c.relowner
          from pg_class s
          join pg_namespace n on n.oid = s.relnamespace
          join pg_depend d on d.objid = s.oid and d.classid = 'pg_class'::regclass and d.refclassid = 'pg_class'::regclass
          join pg_class c on c.oid = d.refobjid
         where s.relkind = 'S'
           and c.oid in (
               'public.players'::regclass,
               'public.gameweeks'::regclass,
               'public.matches'::regclass,
               'public.gameweek_byes'::regclass,
               'public.player_gameweek_history'::regclass
           )
    loop
        if not has_sequence_privilege(v_apply_owner, v_seq.nspname || '.' || v_seq.relname, 'USAGE')
           and not has_sequence_privilege(v_apply_owner, v_seq.nspname || '.' || v_seq.relname, 'UPDATE') then
            v_bad := array_append(v_bad, 'apply_owner_lacks_sequence_privilege:' || v_seq.nspname || '.' || v_seq.relname);
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_sequence_privilege(v_role, v_seq.nspname || '.' || v_seq.relname, 'USAGE')
               or has_sequence_privilege(v_role, v_seq.nspname || '.' || v_seq.relname, 'SELECT')
               or has_sequence_privilege(v_role, v_seq.nspname || '.' || v_seq.relname, 'UPDATE') then
                v_bad := array_append(v_bad, 'residual_sequence_privilege:' || v_role || ':' || v_seq.nspname || '.' || v_seq.relname);
            end if;
        end loop;
        if exists (
            select 1 from aclexplode(coalesce((select relacl from pg_class where oid = v_seq.oid), acldefault('S', v_seq.relowner))) x
             where x.grantee = 0 and x.privilege_type in ('USAGE','SELECT','UPDATE')
        ) then
            v_bad := array_append(v_bad, 'public_sequence_privilege:' || v_seq.nspname || '.' || v_seq.relname);
        end if;
        if exists (
            select 1 from aclexplode(coalesce((select relacl from pg_class where oid = v_seq.oid), acldefault('S', v_seq.relowner))) x
            cross join (select oid from pg_roles where rolname in ('anon','authenticated','service_role')) target
             where x.grantee <> 0 and x.privilege_type in ('USAGE','SELECT','UPDATE')
               and (pg_has_role(target.oid, x.grantee, 'USAGE') or pg_has_role(target.oid, x.grantee, 'SET'))
        ) then
            v_bad := array_append(v_bad, 'inherited_sequence_privilege:' || v_seq.nspname || '.' || v_seq.relname);
        end if;
    end loop;

    for v_signature in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('save_gameweek_fixtures','confirm_gameweek_results')
           and p.prokind = 'f'
    loop
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
             where p.oid = v_signature::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE'
        ) then
            v_bad := array_append(v_bad, 'public_can_execute_legacy_rpc:' || v_signature);
        end if;
        foreach v_role in array array['anon','authenticated','service_role'] loop
            if has_function_privilege(v_role, v_signature, 'EXECUTE') then
                v_bad := array_append(v_bad, 'role_can_execute_legacy_rpc:' || v_role || ':' || v_signature);
            end if;
        end loop;
    end loop;

    if not has_function_privilege('service_role', 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE')
       or not has_function_privilege('service_role', 'public.create_gameweek_preview_token(jsonb)', 'EXECUTE')
       or not has_function_privilege('service_role', 'public.assert_gameweek_hold_passed(bigint)', 'EXECUTE') then
        v_bad := array_append(v_bad, 'service_role_required_rpc_execute_missing');
    end if;

    if not has_table_privilege('service_role', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'service_role_history_select_missing');
    end if;
    if has_table_privilege('anon', 'public.player_gameweek_history', 'SELECT')
       or has_table_privilege('authenticated', 'public.player_gameweek_history', 'SELECT') then
        v_bad := array_append(v_bad, 'anon_or_authenticated_history_select_remains');
    end if;
    if exists (
        select 1 from aclexplode(coalesce((select relacl from pg_class where oid = 'public.player_gameweek_history'::regclass), acldefault('r', (select relowner from pg_class where oid = 'public.player_gameweek_history'::regclass)))) x
         where x.grantee = 0 and x.privilege_type = 'SELECT'
    ) then
        v_bad := array_append(v_bad, 'public_history_select_acl_remains');
    end if;

    if array_length(v_bad, 1) > 0 then
        raise exception 'HOSTED_ACL_LOCKDOWN_FAILED: %', array_to_string(v_bad, ',');
    end if;
end $$;

do $$
declare
    v_signature text;
    v_bad text[] := '{}';
begin
    for v_signature in
        select p.oid::regprocedure::text
          from pg_proc p
          join pg_namespace n on n.oid = p.pronamespace
         where n.nspname = 'public'
           and p.proname in ('confirm_gameweek_results','save_gameweek_fixtures')
           and p.prokind = 'f'
    loop
        execute format('revoke all on function %s from public, anon, authenticated, service_role', v_signature);
        if exists (
            select 1 from pg_proc p
            cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
             where p.oid = v_signature::regprocedure and x.grantee = 0 and x.privilege_type = 'EXECUTE'
        ) or has_function_privilege('anon', v_signature, 'EXECUTE')
           or has_function_privilege('authenticated', v_signature, 'EXECUTE')
           or has_function_privilege('service_role', v_signature, 'EXECUTE') then
            v_bad := array_append(v_bad, v_signature);
        end if;
    end loop;
    if array_length(v_bad, 1) > 0 then
        raise exception 'HOSTED_LEGACY_RPC_EXECUTE_REMAINS: %', array_to_string(v_bad, ',');
    end if;
    if not has_function_privilege('service_role', 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE')
       or not has_function_privilege('service_role', 'public.create_gameweek_preview_token(jsonb)', 'EXECUTE') then
        raise exception 'HOSTED_REQUIRED_RPC_EXECUTE_MISSING';
    end if;
    if exists (
        select 1 from pg_proc p
        cross join lateral aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) x
         where p.oid = 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)'::regprocedure
           and x.grantee = 0 and x.privilege_type = 'EXECUTE'
    ) or has_function_privilege('anon', 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE')
       or has_function_privilege('authenticated', 'public.apply_gameweek(bigint,jsonb,jsonb,boolean,boolean,boolean,text,jsonb,jsonb,jsonb,bigint)', 'EXECUTE') then
        raise exception 'HOSTED_APPLY_RPC_PUBLIC_EXECUTE_REMAINS';
    end if;
end $$;

commit;