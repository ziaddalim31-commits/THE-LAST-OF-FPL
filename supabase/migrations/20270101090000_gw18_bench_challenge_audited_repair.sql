begin;

create table if not exists public.forest_challenge_result_corrections (
  id bigint generated always as identity primary key,
  assignment_id bigint not null unique references public.forest_challenge_assignments(id),
  gameweek_id bigint not null references public.gameweeks(id),
  challenge_code text not null,
  correction_code text not null unique,
  original_results_processed_at timestamptz not null,
  original_results_payload jsonb not null,
  original_entries jsonb not null,
  corrected_results jsonb not null,
  reason text not null,
  actor_user_id uuid,
  actor_label text not null,
  created_at timestamptz not null default now(),
  constraint forest_challenge_result_corrections_gw18_code_ck
    check (correction_code = 'GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1')
);

alter table public.forest_challenge_result_corrections enable row level security;
revoke all on public.forest_challenge_result_corrections from public, anon, authenticated;
grant select on public.forest_challenge_result_corrections to service_role;

-- Audit records are immutable even for service_role; corrections are append-only.
create or replace function public.forest_reject_challenge_correction_mutation()
returns trigger
language plpgsql
set search_path to 'pg_catalog','public'
as $trigger$
begin
  raise exception 'FOREST_CHALLENGE_CORRECTION_AUDIT_IMMUTABLE';
end;
$trigger$;

revoke all on function public.forest_reject_challenge_correction_mutation() from public, anon, authenticated;

create trigger forest_challenge_result_corrections_no_update_delete
before update or delete on public.forest_challenge_result_corrections
for each row execute function public.forest_reject_challenge_correction_mutation();

create trigger forest_challenge_result_corrections_no_truncate
before truncate on public.forest_challenge_result_corrections
for each statement execute function public.forest_reject_challenge_correction_mutation();

create or replace function public.forest_repair_gw18_bench_challenge(
  p_assignment_id bigint,
  p_results jsonb,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security definer
set search_path to 'pg_catalog','public'
as $function$
declare
  v_assignment public.forest_challenge_assignments%rowtype;
  v_gameweek public.gameweeks%rowtype;
  v_challenge public.forest_challenges%rowtype;
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_count integer;
  v_achievers integer;
  v_winners integer;
  v_existing public.forest_challenge_result_corrections%rowtype;
  v_entry record;
  v_original_entries jsonb;
  v_resource_result jsonb;
  v_resource_results jsonb := '[]'::jsonb;
begin
  if p_assignment_id is null or jsonb_typeof(p_results) is distinct from 'array' then
    raise exception 'GW18_REPAIR_INVALID_INPUT';
  end if;
  if length(trim(coalesce(p_actor_label,'')))=0 then
    raise exception 'GW18_REPAIR_ACTOR_REQUIRED';
  end if;

  perform pg_advisory_xact_lock(hashtextextended('forest:gw18:bench-of-legends:repair:v1',0));

  select * into v_assignment
    from public.forest_challenge_assignments
   where id=p_assignment_id for update;
  if not found then raise exception 'GW18_REPAIR_ASSIGNMENT_NOT_FOUND'; end if;

  select * into v_gameweek from public.gameweeks where id=v_assignment.gameweek_id;
  select * into v_challenge from public.forest_challenges where id=v_assignment.challenge_id;

  if v_gameweek.gw_number <> 18
     or v_gameweek.chapter not in ('CHAPTER III — THE FOREST','CHAPTER_III_FOREST')
     or v_gameweek.status <> 'COMPLETED'
     or v_challenge.challenge_code <> 'THE_BENCH_OF_LEGENDS'
     or v_assignment.chapter_key <> 'CHAPTER_III_FOREST' then
    raise exception 'GW18_REPAIR_SCOPE_MISMATCH';
  end if;

  select * into v_existing
    from public.forest_challenge_result_corrections
   where assignment_id=p_assignment_id;
  if found then
    if v_existing.corrected_results=p_results then
      return jsonb_build_object('success',true,'idempotent',true,
        'assignment_id',p_assignment_id,'correction_id',v_existing.id);
    end if;
    raise exception 'GW18_REPAIR_ALREADY_APPLIED_WITH_DIFFERENT_RESULTS';
  end if;

  if v_assignment.results_processed_at is null
     or v_assignment.deadline_at is null
     or v_assignment.results_processed_at >= v_assignment.deadline_at then
    raise exception 'GW18_REPAIR_EARLY_PROCESSING_EVIDENCE_MISSING';
  end if;
  if clock_timestamp() < v_assignment.deadline_at then
    raise exception 'GW18_REPAIR_DEADLINE_NOT_REACHED';
  end if;

  select * into v_final
    from public.chapter_gameweek_finalizations
   where gameweek_id=v_assignment.gameweek_id for update;
  if not found or v_final.status <> 'OPEN' or v_final.snapshot_at is not null then
    raise exception 'GW18_REPAIR_FINALIZATION_NOT_OPEN';
  end if;

  if exists(select 1 from public.chapter_player_gameweek_history
             where gameweek_id=v_assignment.gameweek_id)
     or exists(select 1 from public.chapter_player_gameweek_fpl_tiebreaks
                where gameweek_id=v_assignment.gameweek_id) then
    raise exception 'GW18_REPAIR_SNAPSHOT_DATA_ALREADY_EXISTS';
  end if;

  select count(*) into v_count
    from public.forest_challenge_entries where assignment_id=p_assignment_id;
  if v_count <> 14 or jsonb_array_length(p_results) <> 14 then
    raise exception 'GW18_REPAIR_EXPECTED_FOURTEEN_ENTRIES';
  end if;

  -- Lock this repair to the audited GW18 entry set; never accept a different
  -- fourteen-player assignment that happens to reuse the same challenge code.
  if exists (
    select expected.player_id
      from (values (1),(2),(3),(4),(5),(6),(9),(11),(12),(13),(15),(21),(22),(24)) as expected(player_id)
    except
    select e.player_id
      from public.forest_challenge_entries e
     where e.assignment_id=p_assignment_id
  ) or exists (
    select e.id
      from public.forest_challenge_entries e
     where e.assignment_id=p_assignment_id
    except
    select expected.player_id
      from (values (1),(2),(3),(4),(5),(6),(9),(11),(12),(13),(15),(21),(22),(24)) as expected(player_id)
  ) then
    raise exception 'GW18_REPAIR_ENTRY_SET_NOT_CANONICAL';
  end if;

  if exists(
    select 1
      from jsonb_to_recordset(p_results) as x(player_id bigint, achieved boolean, competitive_win boolean)
     where player_id is null or achieved is null or competitive_win is null
  ) or
  (select count(distinct x.player_id)
     from jsonb_to_recordset(p_results) as x(player_id bigint, achieved boolean, competitive_win boolean)) <> 14 then
    raise exception 'GW18_REPAIR_INVALID_OR_DUPLICATE_RESULTS';
  end if;

  if exists(
    select 1 from public.forest_challenge_entries e
    full join jsonb_to_recordset(p_results) as x(player_id bigint, achieved boolean, competitive_win boolean)
      on x.player_id=e.player_id and e.assignment_id=p_assignment_id
   where (e.assignment_id=p_assignment_id and x.player_id is null)
      or (x.player_id is not null and e.id is null)
  ) then
    raise exception 'GW18_REPAIR_RESULT_ENTRY_SET_MISMATCH';
  end if;

  select count(*) filter (where achieved),
         count(*) filter (where competitive_win)
    into v_achievers,v_winners
    from jsonb_to_recordset(p_results) as x(player_id bigint, achieved boolean, competitive_win boolean);
  if v_achievers <> 12 or v_winners <> 1
     or not exists(select 1 from jsonb_to_recordset(p_results)
                    as x(player_id bigint, achieved boolean, competitive_win boolean)
                   where player_id=22 and achieved and competitive_win)
     or exists(select 1 from jsonb_to_recordset(p_results)
                as x(player_id bigint, achieved boolean, competitive_win boolean)
               where competitive_win and not achieved)
     or exists(select 1 from jsonb_to_recordset(p_results)
                as x(player_id bigint, achieved boolean, competitive_win boolean)
               where (player_id in (4,15) and achieved is distinct from false)
                  or (player_id not in (4,15) and achieved is distinct from true)) then
    raise exception 'GW18_REPAIR_EXPECTED_OUTCOME_MISMATCH';
  end if;

  if exists(select 1 from public.forest_challenge_entries
             where assignment_id=p_assignment_id
               and (entry_status <> 'FAILED' or achieved or competitive_win or result_recorded_at is null)) then
    raise exception 'GW18_REPAIR_SOURCE_ENTRY_STATE_MISMATCH';
  end if;

  if exists(select 1 from public.survival_points_ledger
             where gameweek_id=v_assignment.gameweek_id
               and event_type in ('CHALLENGE_ACHIEVEMENT','CHALLENGE_COMPETITIVE_WIN','CHALLENGE_COMPETITIVE_BONUS'))
     or exists(select 1 from public.player_resource_transactions
                where gameweek_id=v_assignment.gameweek_id
                  and source_type='FOREST_CHALLENGE') then
    raise exception 'GW18_REPAIR_REWARD_ALREADY_EXISTS';
  end if;

  select coalesce(jsonb_agg(jsonb_build_object(
           'entry_id',e.id,'player_id',e.player_id,'entry_status',e.entry_status,
           'achieved',e.achieved,'competitive_win',e.competitive_win,
           'result_recorded_at',e.result_recorded_at,'result_recorded_by',e.result_recorded_by,
           'result_notes',e.result_notes
         ) order by e.id),'[]'::jsonb)
    into v_original_entries
    from public.forest_challenge_entries e where e.assignment_id=p_assignment_id;

  insert into public.forest_challenge_result_corrections(
    assignment_id,gameweek_id,challenge_code,correction_code,
    original_results_processed_at,original_results_payload,original_entries,
    corrected_results,reason,actor_user_id,actor_label
  ) values (
    p_assignment_id,v_assignment.gameweek_id,v_challenge.challenge_code,
    'GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1',
    v_assignment.results_processed_at,v_assignment.results_payload,v_original_entries,
    p_results,
    'Corrected THE_BENCH_OF_LEGENDS to use the combined points of all four bench players; threshold >= 7.',
    p_actor_user_id,p_actor_label
  );

  for v_entry in
    select e.id as entry_id,e.player_id,x.achieved,x.competitive_win
      from jsonb_to_recordset(p_results)
        as x(player_id bigint,achieved boolean,competitive_win boolean)
      join public.forest_challenge_entries e on e.player_id=x.player_id
     where e.assignment_id=p_assignment_id order by e.id
  loop
    if v_entry.achieved then
      insert into public.survival_points_ledger(
        chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
        idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',v_entry.player_id,v_assignment.gameweek_id,
        'CHALLENGE_ACHIEVEMENT',v_challenge.reward_achievement_points,
        'forest_challenge_entries',v_entry.entry_id,
        'forest:gw18:bench-repair:v1:entry:'||v_entry.entry_id||':achievement',
        p_actor_user_id,p_actor_label,
        jsonb_build_object('assignment_id',p_assignment_id,'correction_code','GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1')
      );
      -- Challenge-specific resource rewards apply to every achiever, matching
      -- forest_process_challenge_results(), not only the competitive winner.
      if v_challenge.reward_antidotes > 0 then
        v_resource_result:=public.forest_award_resource(
          v_entry.player_id,'ANTIDOTE',v_challenge.reward_antidotes,
          'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
          'forest:gw18:bench-repair:v1:entry:'||v_entry.entry_id,
          p_actor_user_id,p_actor_label
        );
        v_resource_results:=v_resource_results || jsonb_build_array(
          jsonb_build_object('player_id',v_entry.player_id,'result',v_resource_result)
        );
      end if;
    end if;
    if v_entry.competitive_win then
      insert into public.survival_points_ledger(
        chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
        idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',v_entry.player_id,v_assignment.gameweek_id,
        'CHALLENGE_COMPETITIVE_WIN',v_challenge.reward_competitive_win_points,
        'forest_challenge_entries',v_entry.entry_id,
        'forest:gw18:bench-repair:v1:entry:'||v_entry.entry_id||':competitive-win',
        p_actor_user_id,p_actor_label,
        jsonb_build_object('assignment_id',p_assignment_id,'correction_code','GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1')
      );
    end if;
  end loop;

  return jsonb_build_object('success',true,'idempotent',false,
    'assignment_id',p_assignment_id,'correction_code','GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1',
    'achievers',v_achievers,'competitive_winners',v_winners,
    'achievement_points',v_achievers*v_challenge.reward_achievement_points,
    'competitive_win_points',v_challenge.reward_competitive_win_points,
    'resource_results',v_resource_results);
end;
$function$;

revoke all on function public.forest_repair_gw18_bench_challenge(bigint,jsonb,uuid,text) from public,anon,authenticated;
grant execute on function public.forest_repair_gw18_bench_challenge(bigint,jsonb,uuid,text) to service_role;

commit;
