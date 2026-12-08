-- CHAPTER III — THE FOREST
-- Migration 3 v1 tested: Survival Ranking and TOP 7 vs BOTTOM 7 matchmaking.
-- TEST ONLY. Does not initialize the real roster or create any gameweek/fixtures.

begin;

create table if not exists public.chapter_player_gameweek_fpl_tiebreaks (
  id bigint generated always as identity primary key,
  chapter_key text not null default 'CHAPTER_III_FOREST' check (chapter_key='CHAPTER_III_FOREST'),
  gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
  player_id bigint not null references public.players(id) on delete restrict,
  vice_captain_points integer not null check (vice_captain_points >= 0),
  bench_points integer not null check (bench_points >= 0),
  recorded_by uuid references auth.users(id) on delete set null,
  actor_label text not null default 'ADMIN',
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (chapter_key, gameweek_id, player_id)
);

create table if not exists public.chapter_ranking_tie_resolutions (
  id bigint generated always as identity primary key,
  chapter_key text not null default 'CHAPTER_III_FOREST' check (chapter_key='CHAPTER_III_FOREST'),
  target_gameweek_id bigint not null unique references public.gameweeks(id) on delete restrict,
  top_player_id bigint not null references public.players(id) on delete restrict,
  bottom_player_id bigint not null references public.players(id) on delete restrict,
  reason text not null check (length(trim(reason)) > 0),
  recorded_by uuid references auth.users(id) on delete set null,
  actor_label text not null default 'ADMIN',
  created_at timestamptz not null default now(),
  check (top_player_id <> bottom_player_id)
);

create table if not exists public.chapter_survival_rankings (
  id bigint generated always as identity primary key,
  chapter_key text not null default 'CHAPTER_III_FOREST' check (chapter_key='CHAPTER_III_FOREST'),
  target_gameweek_id bigint not null references public.gameweeks(id) on delete restrict,
  player_id bigint not null references public.players(id) on delete restrict,
  rank_position smallint not null check (rank_position between 1 and 14),
  ranking_group text not null check (ranking_group in ('TOP7','BOTTOM7')),
  ranking_points integer not null,
  total_fpl_points integer not null check (total_fpl_points >= 0),
  vice_captain_points integer,
  bench_points integer,
  ranking_basis text not null check (ranking_basis in ('INITIAL_GW14_FPL','SURVIVAL_POINTS')),
  created_at timestamptz not null default now(),
  unique (chapter_key, target_gameweek_id, player_id),
  unique (chapter_key, target_gameweek_id, rank_position)
);

create table if not exists public.chapter_h2h_pairing_runs (
  id bigint generated always as identity primary key,
  chapter_key text not null default 'CHAPTER_III_FOREST' check (chapter_key='CHAPTER_III_FOREST'),
  gameweek_id bigint not null unique references public.gameweeks(id) on delete restrict,
  algorithm text not null default 'MINIMUM_REPEAT_OPPONENTS_V1',
  repeat_pair_count smallint not null check (repeat_pair_count >= 0),
  pairings jsonb not null check (jsonb_typeof(pairings)='array' and jsonb_array_length(pairings)=7),
  idempotency_key text not null unique,
  created_by uuid references auth.users(id) on delete set null,
  actor_label text not null default 'ADMIN',
  created_at timestamptz not null default now()
);

create index if not exists chapter_survival_rankings_target_rank_idx
  on public.chapter_survival_rankings(target_gameweek_id, rank_position);
create index if not exists chapter_fpl_tiebreaks_gameweek_idx
  on public.chapter_player_gameweek_fpl_tiebreaks(gameweek_id, player_id);

alter table public.chapter_player_gameweek_fpl_tiebreaks enable row level security;
alter table public.chapter_ranking_tie_resolutions enable row level security;
alter table public.chapter_survival_rankings enable row level security;
alter table public.chapter_h2h_pairing_runs enable row level security;

revoke all on public.chapter_player_gameweek_fpl_tiebreaks,
  public.chapter_ranking_tie_resolutions,
  public.chapter_survival_rankings,
  public.chapter_h2h_pairing_runs from public, anon, authenticated;
grant select, insert, update, delete on public.chapter_player_gameweek_fpl_tiebreaks,
  public.chapter_ranking_tie_resolutions,
  public.chapter_survival_rankings,
  public.chapter_h2h_pairing_runs to service_role;
grant usage, select on sequence public.chapter_player_gameweek_fpl_tiebreaks_id_seq,
  public.chapter_ranking_tie_resolutions_id_seq, public.chapter_survival_rankings_id_seq,
  public.chapter_h2h_pairing_runs_id_seq to service_role;

create or replace function public.forest_guard_ranking_match()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_chapter text;
  v_gw integer;
  v_status text;
begin
  select g.chapter,g.gw_number,g.status into v_chapter,v_gw,v_status
    from public.gameweeks g where g.id=new.gameweek_id for update;
  if not found then raise exception 'FOREST_GAMEWEEK_NOT_FOUND'; end if;
  if v_chapter is distinct from 'CHAPTER III — THE FOREST' or v_gw not between 15 and 22 then
    if tg_op='UPDATE' and exists(select 1 from public.gameweeks oldg where oldg.id=old.gameweek_id and oldg.chapter='CHAPTER III — THE FOREST') then
      raise exception 'FOREST_MATCH_IDENTITY_IMMUTABLE';
    end if;
    return new;
  end if;
  if new.player_a_id=new.player_b_id then raise exception 'FOREST_MATCH_PLAYERS_MUST_DIFFER'; end if;
  if not exists(select 1 from public.chapter_player_state s where s.chapter_key='CHAPTER_III_FOREST' and s.player_id=new.player_a_id)
     or not exists(select 1 from public.chapter_player_state s where s.chapter_key='CHAPTER_III_FOREST' and s.player_id=new.player_b_id) then
    raise exception 'FOREST_MATCH_PLAYER_OUTSIDE_COHORT';
  end if;
  if tg_op='INSERT' and (v_status not in ('PENDING','IN_PROGRESS') or new.status<>'PENDING'
      or new.points_a is not null or new.points_b is not null
      or new.winner_id is not null or new.winner_method is not null) then
    raise exception 'FOREST_NEW_FIXTURE_MUST_START_PENDING';
  end if;
  if tg_op='UPDATE' then
    if new.gameweek_id is distinct from old.gameweek_id
       or new.player_a_id is distinct from old.player_a_id
       or new.player_b_id is distinct from old.player_b_id then
      raise exception 'FOREST_MATCH_IDENTITY_IMMUTABLE';
    end if;
    if old.status='PENDING' and new.status='COMPLETED' and (new.points_a is null or new.points_b is null
       or new.winner_method is distinct from 'FOREST_H2H') then
      raise exception 'FOREST_MATCH_COMPLETION_MUST_USE_H2H_RESULT_FLOW';
    end if;
    if old.status='COMPLETED' and (new.points_a is distinct from old.points_a
       or new.points_b is distinct from old.points_b or new.winner_id is distinct from old.winner_id
       or new.status is distinct from old.status or new.winner_method is distinct from old.winner_method
       or new.tiebreak is distinct from old.tiebreak) then
      raise exception 'FOREST_COMPLETED_MATCH_IMMUTABLE';
    end if;
  end if;
  if exists(select 1 from public.matches m
    where m.gameweek_id=new.gameweek_id and m.id is distinct from new.id
      and (m.player_a_id in (new.player_a_id,new.player_b_id) or m.player_b_id in (new.player_a_id,new.player_b_id))) then
    raise exception 'FOREST_PLAYER_ALREADY_HAS_MATCH_THIS_GAMEWEEK';
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_forest_ranking_match_guard on public.matches;
create trigger trg_forest_ranking_match_guard
before insert or update on public.matches
for each row execute function public.forest_guard_ranking_match();

create or replace function public.forest_reject_ranking_mutation()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  raise exception 'FOREST_RANKING_AUDIT_APPEND_ONLY';
end;
$function$;

drop trigger if exists trg_forest_ranking_snapshot_append_only on public.chapter_survival_rankings;
create trigger trg_forest_ranking_snapshot_append_only
before update or delete on public.chapter_survival_rankings
for each row execute function public.forest_reject_ranking_mutation();

drop trigger if exists trg_forest_pairing_run_append_only on public.chapter_h2h_pairing_runs;
create trigger trg_forest_pairing_run_append_only
before update or delete on public.chapter_h2h_pairing_runs
for each row execute function public.forest_reject_ranking_mutation();

create or replace function public.forest_record_fpl_tiebreak_stats(
  p_gameweek_id bigint,
  p_stats jsonb,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_count integer;
  v_distinct integer;
  v_payload jsonb;
begin
  select * into v_gw from public.gameweeks where id=p_gameweek_id for update;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 21 or v_gw.status <> 'COMPLETED' then
    raise exception 'FOREST_INVALID_FPL_STATS_GAMEWEEK';
  end if;
  select * into v_final from public.chapter_gameweek_finalizations where gameweek_id=p_gameweek_id;
  if not found or v_final.h2h_confirmed_at is null then raise exception 'FOREST_FPL_STATS_REQUIRE_CONFIRMED_H2H'; end if;
  if jsonb_typeof(p_stats) is distinct from 'array' or jsonb_array_length(p_stats)<>14 then
    raise exception 'FOREST_FPL_STATS_EXPECTED_FOURTEEN_ROWS';
  end if;
  if exists(select 1 from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer)
      where player_id is null or vice_captain_points is null or bench_points is null
        or vice_captain_points<0 or bench_points<0) then
    raise exception 'FOREST_FPL_STATS_INVALID_VALUES';
  end if;
  select count(distinct x.player_id) into v_distinct
    from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer);
  if v_distinct<>14 then raise exception 'FOREST_FPL_STATS_DUPLICATE_PLAYERS'; end if;
  if exists(select 1 from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer)
      left join public.chapter_player_state s on s.chapter_key='CHAPTER_III_FOREST' and s.player_id=x.player_id
      where s.player_id is null) then raise exception 'FOREST_FPL_STATS_PLAYER_OUTSIDE_COHORT'; end if;
  if exists(select 1 from public.chapter_survival_rankings r
      join public.gameweeks target on target.id=r.target_gameweek_id
      where target.gw_number=v_gw.gw_number+1) then
    raise exception 'FOREST_FPL_STATS_LOCKED_AFTER_NEXT_RANKING';
  end if;
  select jsonb_agg(jsonb_build_object('player_id',x.player_id,'vice_captain_points',x.vice_captain_points,'bench_points',x.bench_points)
                   order by x.player_id) into v_payload
    from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer);
  select count(*) into v_count from public.chapter_player_gameweek_fpl_tiebreaks where gameweek_id=p_gameweek_id;
  if v_count=14 then
    select jsonb_agg(jsonb_build_object('player_id',t.player_id,'vice_captain_points',t.vice_captain_points,'bench_points',t.bench_points)
                     order by t.player_id) into v_payload
      from public.chapter_player_gameweek_fpl_tiebreaks t where t.gameweek_id=p_gameweek_id;
    if v_payload=(select jsonb_agg(jsonb_build_object('player_id',x.player_id,'vice_captain_points',x.vice_captain_points,'bench_points',x.bench_points)
                                    order by x.player_id)
       from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer)) then
      return jsonb_build_object('recorded',true,'idempotent',true,'rows',14);
    end if;
  end if;
  delete from public.chapter_player_gameweek_fpl_tiebreaks where gameweek_id=p_gameweek_id;
  insert into public.chapter_player_gameweek_fpl_tiebreaks(
    chapter_key,gameweek_id,player_id,vice_captain_points,bench_points,recorded_by,actor_label
  )
  select 'CHAPTER_III_FOREST',p_gameweek_id,x.player_id,x.vice_captain_points,x.bench_points,p_actor_user_id,p_actor_label
    from jsonb_to_recordset(p_stats) as x(player_id bigint,vice_captain_points integer,bench_points integer);
  return jsonb_build_object('recorded',true,'idempotent',false,'rows',14);
end;
$function$;

create or replace function public.forest_record_ranking_tie_resolution(
  p_target_gameweek_id bigint,
  p_top_player_id bigint,
  p_bottom_player_id bigint,
  p_reason text,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
begin
  select * into v_gw from public.gameweeks where id=p_target_gameweek_id for update;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST' or v_gw.gw_number not between 15 and 22 then
    raise exception 'FOREST_INVALID_RANKING_TARGET_GAMEWEEK';
  end if;
  if p_top_player_id=p_bottom_player_id or nullif(trim(p_reason),'') is null then
    raise exception 'FOREST_INVALID_RANKING_TIE_RESOLUTION';
  end if;
  if not exists(select 1 from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST' and player_id=p_top_player_id)
     or not exists(select 1 from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST' and player_id=p_bottom_player_id) then
    raise exception 'FOREST_TIE_RESOLUTION_PLAYER_OUTSIDE_COHORT';
  end if;
  if exists(select 1 from public.chapter_h2h_pairing_runs where gameweek_id=p_target_gameweek_id) then
    raise exception 'FOREST_RANKING_ALREADY_LOCKED_BY_FIXTURES';
  end if;
  insert into public.chapter_ranking_tie_resolutions(
    chapter_key,target_gameweek_id,top_player_id,bottom_player_id,reason,recorded_by,actor_label
  ) values ('CHAPTER_III_FOREST',p_target_gameweek_id,p_top_player_id,p_bottom_player_id,trim(p_reason),p_actor_user_id,p_actor_label)
  on conflict (target_gameweek_id) do update set top_player_id=excluded.top_player_id,
    bottom_player_id=excluded.bottom_player_id,reason=excluded.reason,recorded_by=excluded.recorded_by,
    actor_label=excluded.actor_label,created_at=now();
  return jsonb_build_object('recorded',true,'target_gameweek_id',p_target_gameweek_id,
    'top_player_id',p_top_player_id,'bottom_player_id',p_bottom_player_id);
end;
$function$;

create or replace function public.forest_preview_survival_ranking(p_gameweek_id bigint)
returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
  v_rows jsonb;
  v_tie boolean;
begin
  select * into v_gw from public.gameweeks where id=p_gameweek_id;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST' or v_gw.gw_number not between 15 and 22 then
    raise exception 'FOREST_INVALID_RANKING_TARGET_GAMEWEEK';
  end if;
  if (select count(*) from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST')<>14 then
    raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES';
  end if;
  with scores as (
    select s.player_id,p.name,
      case when v_gw.gw_number=15 then s.initial_gw14_fpl_points
           else coalesce((select sum(l.points) from public.survival_points_ledger l
                          left join public.gameweeks lg on lg.id=l.gameweek_id
                          where l.chapter_key=s.chapter_key and l.player_id=s.player_id
                            and (l.gameweek_id is null or (lg.chapter='CHAPTER III — THE FOREST' and lg.gw_number<v_gw.gw_number))),0)::integer end as ranking_points,
      case when v_gw.gw_number=15 then s.initial_gw14_fpl_points
           else coalesce((select sum(case when m.player_a_id=s.player_id then m.points_a else m.points_b end)
             from public.matches m join public.gameweeks g on g.id=m.gameweek_id
             where g.chapter='CHAPTER III — THE FOREST' and g.gw_number<v_gw.gw_number and m.status='COMPLETED'
               and s.player_id in (m.player_a_id,m.player_b_id)),0) end as total_fpl_points
    from public.chapter_player_state s join public.players p on p.id=s.player_id
    where s.chapter_key='CHAPTER_III_FOREST'
  ), ordered as (
    select *,row_number() over(order by ranking_points desc,player_id) as preliminary_rank from scores
  )
  select jsonb_agg(jsonb_build_object('player_id',player_id,'player_name',name,'preliminary_rank',preliminary_rank,
    'group',case when preliminary_rank<=7 then 'TOP7' else 'BOTTOM7' end,
    'ranking_points',ranking_points,'total_fpl_points',total_fpl_points) order by preliminary_rank),
    max(case when preliminary_rank=7 then ranking_points end)=max(case when preliminary_rank=8 then ranking_points end)
  into v_rows,v_tie from ordered;
  return jsonb_build_object('gameweek_id',p_gameweek_id,'gameweek_number',v_gw.gw_number,
    'ranking_basis',case when v_gw.gw_number=15 then 'INITIAL_GW14_FPL' else 'SURVIVAL_POINTS' end,
    'boundary_tie_on_primary_points',coalesce(v_tie,false),'players',v_rows);
end;
$function$;

create or replace function public.forest_generate_h2h_fixtures(
  p_gameweek_id bigint,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
  v_prev_final public.chapter_gameweek_finalizations%rowtype;
  v_existing public.chapter_h2h_pairing_runs%rowtype;
  v_ranked_ids bigint[];
  v_top_ids bigint[];
  v_bottom_ids bigint[];
  v_best_bottom_ids bigint[];
  v_pairings jsonb := '[]'::jsonb;
  v_repeat_count integer := 0;
  v_i integer;
  v_match_id bigint;
  v_top_id bigint;
  v_bottom_id bigint;
  v_rank7_points integer;
  v_rank8_points integer;
  v_rank7_fpl integer;
  v_rank8_fpl integer;
  v_rank7_vc integer;
  v_rank8_vc integer;
  v_rank7_bench integer;
  v_rank8_bench integer;
  v_resolution public.chapter_ranking_tie_resolutions%rowtype;
  v_expected_stats integer;
  v_actual_stats integer;
  v_payload jsonb;
begin
  select * into v_gw from public.gameweeks where id=p_gameweek_id for update;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22 or v_gw.status not in ('PENDING','IN_PROGRESS') then
    raise exception 'FOREST_INVALID_FIXTURE_TARGET_GAMEWEEK';
  end if;
  select * into v_existing from public.chapter_h2h_pairing_runs where gameweek_id=p_gameweek_id;
  if found then
    select jsonb_agg(jsonb_build_object('match_id',m.id,'player_a_id',m.player_a_id,'player_b_id',m.player_b_id)
                     order by m.id) into v_payload from public.matches m where m.gameweek_id=p_gameweek_id;
    return jsonb_build_object('generated',true,'idempotent',true,'gameweek_id',p_gameweek_id,
      'repeat_pair_count',v_existing.repeat_pair_count,'pairings',v_payload);
  end if;
  if exists(select 1 from public.matches where gameweek_id=p_gameweek_id)
     or exists(select 1 from public.chapter_survival_rankings where target_gameweek_id=p_gameweek_id) then
    raise exception 'FOREST_PARTIAL_FIXTURE_STATE_DETECTED';
  end if;
  if (select count(*) from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST')<>14 then
    raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES';
  end if;
  perform 1 from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST' order by player_id for update;
  if v_gw.gw_number>15 then
    select f.* into v_prev_final from public.chapter_gameweek_finalizations f
      join public.gameweeks g on g.id=f.gameweek_id
      where g.chapter='CHAPTER III — THE FOREST' and g.gw_number=v_gw.gw_number-1;
    if not found or v_prev_final.status<>'SNAPSHOTTED' then
      raise exception 'FOREST_PREVIOUS_GAMEWEEK_NOT_FINALIZED';
    end if;
  end if;

  create temporary table if not exists pg_temp.forest_rank_work(
    player_id bigint primary key, ranking_points integer not null, total_fpl_points integer not null,
    vice_captain_points integer, bench_points integer
  ) on commit drop;
  truncate pg_temp.forest_rank_work;
  insert into pg_temp.forest_rank_work(player_id,ranking_points,total_fpl_points,vice_captain_points,bench_points)
  select s.player_id,
    case when v_gw.gw_number=15 then s.initial_gw14_fpl_points
         else coalesce((select sum(l.points) from public.survival_points_ledger l
             left join public.gameweeks lg on lg.id=l.gameweek_id
             where l.chapter_key=s.chapter_key and l.player_id=s.player_id
               and (l.gameweek_id is null or (lg.chapter='CHAPTER III — THE FOREST' and lg.gw_number<v_gw.gw_number))),0)::integer end,
    case when v_gw.gw_number=15 then s.initial_gw14_fpl_points
         else coalesce((select sum(case when m.player_a_id=s.player_id then m.points_a else m.points_b end)
             from public.matches m join public.gameweeks g on g.id=m.gameweek_id
             where g.chapter='CHAPTER III — THE FOREST' and g.gw_number<v_gw.gw_number
               and m.status='COMPLETED' and s.player_id in (m.player_a_id,m.player_b_id)),0)::integer end,
    case when v_gw.gw_number=15 then null else
      (select sum(t.vice_captain_points)::integer from public.chapter_player_gameweek_fpl_tiebreaks t
       join public.gameweeks g on g.id=t.gameweek_id
       where g.chapter='CHAPTER III — THE FOREST' and g.gw_number<v_gw.gw_number and t.player_id=s.player_id) end,
    case when v_gw.gw_number=15 then null else
      (select sum(t.bench_points)::integer from public.chapter_player_gameweek_fpl_tiebreaks t
       join public.gameweeks g on g.id=t.gameweek_id
       where g.chapter='CHAPTER III — THE FOREST' and g.gw_number<v_gw.gw_number and t.player_id=s.player_id) end
  from public.chapter_player_state s where s.chapter_key='CHAPTER_III_FOREST';
  if (select count(*) from pg_temp.forest_rank_work)<>14
     or exists(select 1 from pg_temp.forest_rank_work where ranking_points is null or total_fpl_points is null) then
    raise exception 'FOREST_RANKING_INPUTS_INCOMPLETE';
  end if;

  select array_agg(player_id order by ranking_points desc,player_id) into v_ranked_ids from pg_temp.forest_rank_work;
  select ranking_points,total_fpl_points into v_rank7_points,v_rank7_fpl from pg_temp.forest_rank_work where player_id=v_ranked_ids[7];
  select ranking_points,total_fpl_points into v_rank8_points,v_rank8_fpl from pg_temp.forest_rank_work where player_id=v_ranked_ids[8];
  if v_rank7_points=v_rank8_points then
    if v_rank7_fpl=v_rank8_fpl and v_gw.gw_number>15 then
      v_expected_stats:=(v_gw.gw_number-15)*14;
      select count(*) into v_actual_stats from public.chapter_player_gameweek_fpl_tiebreaks t
        join public.gameweeks g on g.id=t.gameweek_id
        where g.chapter='CHAPTER III — THE FOREST' and g.gw_number between 15 and v_gw.gw_number-1;
      if v_actual_stats<>v_expected_stats then raise exception 'FOREST_TIEBREAK_STATS_INCOMPLETE'; end if;
      select vice_captain_points,bench_points into v_rank7_vc,v_rank7_bench from pg_temp.forest_rank_work where player_id=v_ranked_ids[7];
      select vice_captain_points,bench_points into v_rank8_vc,v_rank8_bench from pg_temp.forest_rank_work where player_id=v_ranked_ids[8];
      if v_rank7_vc is distinct from v_rank8_vc or v_rank7_bench is distinct from v_rank8_bench then
        if coalesce(v_rank8_vc,-1)>coalesce(v_rank7_vc,-1)
           or (v_rank8_vc=v_rank7_vc and coalesce(v_rank8_bench,-1)>coalesce(v_rank7_bench,-1)) then
          v_top_id:=v_ranked_ids[8]; v_ranked_ids[8]:=v_ranked_ids[7]; v_ranked_ids[7]:=v_top_id;
        end if;
      else
        select * into v_resolution from public.chapter_ranking_tie_resolutions where target_gameweek_id=p_gameweek_id;
        if not found or not ((v_resolution.top_player_id=v_ranked_ids[7] and v_resolution.bottom_player_id=v_ranked_ids[8])
          or (v_resolution.top_player_id=v_ranked_ids[8] and v_resolution.bottom_player_id=v_ranked_ids[7])) then
          raise exception 'FOREST_ADMIN_TIE_RESOLUTION_REQUIRED';
        end if;
        if v_resolution.top_player_id=v_ranked_ids[8] then
          v_top_id:=v_ranked_ids[8]; v_ranked_ids[8]:=v_ranked_ids[7]; v_ranked_ids[7]:=v_top_id;
        end if;
      end if;
    elsif v_rank7_fpl is distinct from v_rank8_fpl then
      if v_rank8_fpl>v_rank7_fpl then
        v_top_id:=v_ranked_ids[8]; v_ranked_ids[8]:=v_ranked_ids[7]; v_ranked_ids[7]:=v_top_id;
      end if;
    else
      select * into v_resolution from public.chapter_ranking_tie_resolutions where target_gameweek_id=p_gameweek_id;
      if not found or not ((v_resolution.top_player_id=v_ranked_ids[7] and v_resolution.bottom_player_id=v_ranked_ids[8])
        or (v_resolution.top_player_id=v_ranked_ids[8] and v_resolution.bottom_player_id=v_ranked_ids[7])) then
        raise exception 'FOREST_ADMIN_TIE_RESOLUTION_REQUIRED';
      end if;
      if v_resolution.top_player_id=v_ranked_ids[8] then
        v_top_id:=v_ranked_ids[8]; v_ranked_ids[8]:=v_ranked_ids[7]; v_ranked_ids[7]:=v_top_id;
      end if;
    end if;
  end if;

  insert into public.chapter_survival_rankings(
    chapter_key,target_gameweek_id,player_id,rank_position,ranking_group,ranking_points,
    total_fpl_points,vice_captain_points,bench_points,ranking_basis
  )
  select 'CHAPTER_III_FOREST',p_gameweek_id,w.player_id,u.ordinality::smallint,
    case when u.ordinality<=7 then 'TOP7' else 'BOTTOM7' end,
    w.ranking_points,w.total_fpl_points,w.vice_captain_points,w.bench_points,
    case when v_gw.gw_number=15 then 'INITIAL_GW14_FPL' else 'SURVIVAL_POINTS' end
  from unnest(v_ranked_ids) with ordinality u(player_id,ordinality)
  join pg_temp.forest_rank_work w on w.player_id=u.player_id;

  select array_agg(player_id order by rank_position) into v_top_ids
    from public.chapter_survival_rankings where target_gameweek_id=p_gameweek_id and rank_position<=7;
  select array_agg(player_id order by rank_position) into v_bottom_ids
    from public.chapter_survival_rankings where target_gameweek_id=p_gameweek_id and rank_position>7;

  with recursive permutations(arr,used,depth) as (
    select array[]::bigint[],array[]::bigint[],0
    union all
    select p.arr||b.player_id,p.used||b.player_id,p.depth+1
    from permutations p cross join unnest(v_bottom_ids) b(player_id)
    where p.depth<7 and not (b.player_id=any(p.used))
  ), scored as (
    select p.arr,
      (select count(*) from unnest(v_top_ids) with ordinality t(player_id,ord)
        join unnest(p.arr) with ordinality b(player_id,ord) using(ord)
        join public.matches oldm on
          ((oldm.player_a_id=t.player_id and oldm.player_b_id=b.player_id)
           or (oldm.player_a_id=b.player_id and oldm.player_b_id=t.player_id))
        join public.gameweeks oldg on oldg.id=oldm.gameweek_id
        where oldg.chapter='CHAPTER III — THE FOREST' and oldg.gw_number<v_gw.gw_number) as repeats
    from permutations p where p.depth=7
  )
  select arr,repeats into v_best_bottom_ids,v_repeat_count
  from scored order by repeats,random() limit 1;
  if v_best_bottom_ids is null then raise exception 'FOREST_PAIRING_OPTIMIZER_FAILED'; end if;

  for v_i in 1..7 loop
    insert into public.matches(gameweek_id,player_a_id,player_b_id,status)
    values(p_gameweek_id,v_top_ids[v_i],v_best_bottom_ids[v_i],'PENDING') returning id into v_match_id;
    v_pairings:=v_pairings||jsonb_build_array(jsonb_build_object(
      'match_id',v_match_id,'player_a_id',v_top_ids[v_i],'player_b_id',v_best_bottom_ids[v_i],
      'top_rank',v_i,'bottom_rank',7+v_i));
  end loop;
  insert into public.chapter_h2h_pairing_runs(
    chapter_key,gameweek_id,repeat_pair_count,pairings,idempotency_key,created_by,actor_label
  ) values('CHAPTER_III_FOREST',p_gameweek_id,v_repeat_count,v_pairings,
    'forest:pairings:'||p_gameweek_id,p_actor_user_id,p_actor_label);
  return jsonb_build_object('generated',true,'idempotent',false,'gameweek_id',p_gameweek_id,
    'ranking_basis',case when v_gw.gw_number=15 then 'INITIAL_GW14_FPL' else 'SURVIVAL_POINTS' end,
    'repeat_pair_count',v_repeat_count,'pairings',v_pairings);
end;
$function$;

revoke all on function public.forest_guard_ranking_match() from public,anon,authenticated;
revoke all on function public.forest_reject_ranking_mutation() from public,anon,authenticated;
revoke all on function public.forest_record_fpl_tiebreak_stats(bigint,jsonb,uuid,text) from public,anon,authenticated;
revoke all on function public.forest_record_ranking_tie_resolution(bigint,bigint,bigint,text,uuid,text) from public,anon,authenticated;
revoke all on function public.forest_preview_survival_ranking(bigint) from public,anon,authenticated;
revoke all on function public.forest_generate_h2h_fixtures(bigint,uuid,text) from public,anon,authenticated;
grant execute on function public.forest_record_fpl_tiebreak_stats(bigint,jsonb,uuid,text) to service_role;
grant execute on function public.forest_record_ranking_tie_resolution(bigint,bigint,bigint,text,uuid,text) to service_role;
grant execute on function public.forest_preview_survival_ranking(bigint) to service_role;
grant execute on function public.forest_generate_h2h_fixtures(bigint,uuid,text) to service_role;

commit;