-- Audited, idempotent repair for the three verified Chapter III bonus-point shortfalls.
-- This migration only creates the correction mechanism. It does not execute it.
-- Resource shortfalls are recorded as proposals only; no Medkits are granted here.

begin;

create table if not exists public.forest_historical_challenge_bonus_corrections (
  id bigserial primary key,
  chapter_key text not null default 'CHAPTER_III_FOREST'
    check (chapter_key = 'CHAPTER_III_FOREST'),
  gameweek_id bigint not null references public.gameweeks(id),
  assignment_id bigint not null unique references public.forest_challenge_assignments(id),
  gw_number smallint not null check (gw_number between 15 and 17),
  challenge_code text not null,
  correction_code text not null
    check (correction_code = 'HISTORICAL_CHALLENGE_BONUS_ALL_ACHIEVERS_V1'),
  reason text not null check (length(trim(reason)) between 1 and 500),
  original_results_payload jsonb not null,
  original_entries jsonb not null,
  point_awards jsonb not null,
  resource_proposals jsonb not null default '[]'::jsonb,
  total_points_awarded integer not null check (total_points_awarded >= 0),
  players_awarded integer not null check (players_awarded >= 0),
  idempotency_key text not null unique,
  recorded_by uuid,
  actor_label text not null default 'ADMIN',
  created_at timestamptz not null default clock_timestamp()
);

create or replace function public.forest_reject_historical_challenge_bonus_correction_mutation()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  raise exception 'FOREST_HISTORICAL_CHALLENGE_CORRECTION_APPEND_ONLY';
end;
$function$;

drop trigger if exists trg_forest_historical_challenge_bonus_corrections_append_only
  on public.forest_historical_challenge_bonus_corrections;
create trigger trg_forest_historical_challenge_bonus_corrections_append_only
before update or delete on public.forest_historical_challenge_bonus_corrections
for each row execute function public.forest_reject_historical_challenge_bonus_correction_mutation();

revoke all on table public.forest_historical_challenge_bonus_corrections from public, anon, authenticated;
grant select, insert on table public.forest_historical_challenge_bonus_corrections to service_role;
grant usage, select on sequence public.forest_historical_challenge_bonus_corrections_id_seq to service_role;

create or replace function public.forest_apply_historical_challenge_bonus_correction(
  p_assignment_id bigint,
  p_reason text,
  p_actor_user_id uuid default null::uuid,
  p_actor_label text default 'ADMIN'::text
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_assignment public.forest_challenge_assignments%rowtype;
  v_challenge public.forest_challenges%rowtype;
  v_gameweek public.gameweeks%rowtype;
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_existing public.forest_historical_challenge_bonus_corrections%rowtype;
  v_expected_points integer;
  v_expected_achievers integer;
  v_entry_count integer;
  v_payload_count integer;
  v_unique_payload_count integer;
  v_history_rows integer;
  v_achievers integer;
  v_winners integer;
  v_winner_player_id bigint;
  v_existing_bonus_rows integer;
  v_existing_bonus_player_id bigint;
  v_existing_bonus_points integer;
  v_existing_bonus_source_table text;
  v_existing_bonus_source_id bigint;
  v_payload_winner_entry_id bigint;
  v_audit_winner_entry_id bigint;
  v_awards jsonb;
  v_resource_proposals jsonb;
  v_original_entries jsonb;
  v_total_points integer;
  v_players_awarded integer;
  v_correction_id bigint;
  v_idempotency_key text;
  v_item record;
begin
  if p_assignment_id is null or p_assignment_id <= 0 then
    raise exception 'FOREST_HISTORICAL_CORRECTION_ASSIGNMENT_INVALID';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 or length(trim(p_reason)) > 500 then
    raise exception 'FOREST_HISTORICAL_CORRECTION_REASON_REQUIRED';
  end if;

  select * into v_assignment
    from public.forest_challenge_assignments
   where id = p_assignment_id
   for update;
  if not found then raise exception 'FOREST_ASSIGNMENT_NOT_FOUND'; end if;

  select * into v_gameweek
    from public.gameweeks
   where id = v_assignment.gameweek_id;
  if not found or v_gameweek.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gameweek.status <> 'COMPLETED' then
    raise exception 'FOREST_HISTORICAL_CORRECTION_GAMEWEEK_INVALID';
  end if;

  select * into v_challenge
    from public.forest_challenges
   where id = v_assignment.challenge_id;
  if not found then raise exception 'FOREST_CHALLENGE_NOT_FOUND'; end if;

  if v_gameweek.gw_number = 15 and v_challenge.challenge_code = 'THE_PERFECT_HUNT' then
    v_expected_points := 4;
    v_expected_achievers := 14;
  elsif v_gameweek.gw_number = 16 and v_challenge.challenge_code = 'THE_PLAYMAKER' then
    v_expected_points := 2;
    v_expected_achievers := 12;
  elsif v_gameweek.gw_number = 17 and v_challenge.challenge_code = 'INFECTED_HUNT' then
    v_expected_points := 4;
    v_expected_achievers := 9;
  else
    raise exception 'FOREST_HISTORICAL_CORRECTION_ASSIGNMENT_NOT_ALLOWLISTED';
  end if;

  if v_challenge.reward_bonus_points <> v_expected_points then
    raise exception 'FOREST_HISTORICAL_CORRECTION_REWARD_CONFIG_MISMATCH';
  end if;

  select * into v_final
    from public.chapter_gameweek_finalizations
   where gameweek_id = v_assignment.gameweek_id
   for update;
  if not found or v_final.status <> 'SNAPSHOTTED' or v_final.snapshot_at is null then
    raise exception 'FOREST_HISTORICAL_CORRECTION_REQUIRES_SNAPSHOT';
  end if;
  select count(*) into v_history_rows
    from public.chapter_player_gameweek_history
   where gameweek_id = v_assignment.gameweek_id;
  if v_history_rows <> 14 then
    raise exception 'FOREST_HISTORICAL_CORRECTION_SNAPSHOT_INCOMPLETE';
  end if;

  select * into v_existing
    from public.forest_historical_challenge_bonus_corrections
   where assignment_id = p_assignment_id;
  if found then
    return jsonb_build_object(
      'success', true,
      'idempotent', true,
      'correction_id', v_existing.id,
      'assignment_id', p_assignment_id,
      'awarded_players', v_existing.players_awarded,
      'awarded_points', v_existing.total_points_awarded,
      'resource_proposals', v_existing.resource_proposals
    );
  end if;

  if v_assignment.results_processed_at is null
     or jsonb_typeof(v_assignment.results_payload) is distinct from 'array' then
    raise exception 'FOREST_HISTORICAL_CORRECTION_RESULTS_MISSING';
  end if;

  select count(*) into v_entry_count
    from public.forest_challenge_entries
   where assignment_id = p_assignment_id;
  select jsonb_array_length(v_assignment.results_payload) into v_payload_count;
  select count(distinct (x->>'entry_id')::bigint) into v_unique_payload_count
    from jsonb_array_elements(v_assignment.results_payload) x;
  if v_entry_count <> v_payload_count or v_entry_count <> v_unique_payload_count then
    raise exception 'FOREST_HISTORICAL_CORRECTION_RESULT_COUNT_MISMATCH';
  end if;
  if exists (
    select 1 from public.forest_challenge_entries
     where assignment_id = p_assignment_id
     group by player_id having count(*) > 1
  ) then
    raise exception 'FOREST_HISTORICAL_CORRECTION_DUPLICATE_PLAYER_ENTRY';
  end if;

  if exists (
    select 1
      from jsonb_array_elements(v_assignment.results_payload) x
     where nullif(x->>'entry_id','') is null
        or nullif(x->>'player_id','') is null
        or jsonb_typeof(x->'achieved') is distinct from 'boolean'
        or jsonb_typeof(x->'competitive_win') is distinct from 'boolean'
        or coalesce(x->'evaluation_audit'->>'competitive_resolution','') <> 'RESOLVED'
        or coalesce(x->'evaluation_audit'->'exception','null'::jsonb) <> 'null'::jsonb
  ) then
    raise exception 'FOREST_HISTORICAL_CORRECTION_EVALUATION_AUDIT_INVALID';
  end if;

  if exists (
    select 1
      from jsonb_array_elements(v_assignment.results_payload) x
      left join public.forest_challenge_entries e
        on e.id = (x->>'entry_id')::bigint
       and e.assignment_id = p_assignment_id
     where e.id is null
        or e.player_id <> (x->>'player_id')::bigint
        or e.achieved is distinct from (x->>'achieved')::boolean
        or e.competitive_win is distinct from (x->>'competitive_win')::boolean
        or e.result_recorded_at is null
  ) then
    raise exception 'FOREST_HISTORICAL_CORRECTION_ENTRY_MISMATCH';
  end if;

  select count(*) into v_achievers
    from public.forest_challenge_entries
   where assignment_id = p_assignment_id and achieved is true;
  select count(*), max(player_id) into v_winners, v_winner_player_id
    from public.forest_challenge_entries
   where assignment_id = p_assignment_id and competitive_win is true and achieved is true;

  select (x->>'entry_id')::bigint into v_payload_winner_entry_id
    from jsonb_array_elements(v_assignment.results_payload) x
   where (x->>'competitive_win')::boolean is true;
  select (x->'evaluation_audit'->>'competitive_winner_entry_id')::bigint
    into v_audit_winner_entry_id
    from jsonb_array_elements(v_assignment.results_payload) x
   limit 1;

  select count(*), max(l.player_id), coalesce(sum(l.points),0),
         max(l.source_table), max(l.source_id)
    into v_existing_bonus_rows, v_existing_bonus_player_id, v_existing_bonus_points,
         v_existing_bonus_source_table, v_existing_bonus_source_id
    from public.survival_points_ledger l
   where l.gameweek_id = v_assignment.gameweek_id
     and l.event_type = 'CHALLENGE_COMPETITIVE_BONUS'
     and l.metadata->>'assignment_id' = p_assignment_id::text;

  if v_achievers <> v_expected_achievers or v_winners <> 1
     or v_payload_winner_entry_id is null
     or v_payload_winner_entry_id <> v_audit_winner_entry_id
     or v_existing_bonus_rows <> 1
     or v_existing_bonus_player_id <> v_winner_player_id
     or v_existing_bonus_points <> v_expected_points
     or v_existing_bonus_source_table <> 'forest_challenge_assignments'
     or v_existing_bonus_source_id <> p_assignment_id then
    raise exception 'FOREST_HISTORICAL_CORRECTION_OUTCOME_MISMATCH';
  end if;

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'entry_id', e.id,
      'player_id', e.player_id,
      'points', v_challenge.reward_bonus_points
    ) order by e.id
  ), '[]'::jsonb)
  into v_awards
  from public.forest_challenge_entries e
  where e.assignment_id = p_assignment_id
    and e.achieved is true
    and not exists (
      select 1
        from public.survival_points_ledger l
       where l.gameweek_id = v_assignment.gameweek_id
         and l.player_id = e.player_id
         and l.event_type = 'CHALLENGE_COMPETITIVE_BONUS'
         and l.metadata->>'assignment_id' = p_assignment_id::text
    );

  select coalesce(jsonb_agg(
    jsonb_build_object(
      'player_id', e.player_id,
      'player_name', p.name,
      'resource_type', 'MEDKIT',
      'quantity', c.reward_medkits,
      'gameweek_number', v_gameweek.gw_number,
      'challenge_code', c.challenge_code
    ) order by e.player_id
  ), '[]'::jsonb)
  into v_resource_proposals
  from public.forest_challenge_assignments ra
  join public.forest_challenges c on c.id = ra.challenge_id
  join public.forest_challenge_entries e on e.assignment_id = ra.id and e.achieved is true
  join public.players p on p.id = e.player_id
  where ra.gameweek_id = v_assignment.gameweek_id
    and c.reward_medkits > 0
    and not exists (
      select 1
        from public.player_resource_transactions rt
       where rt.gameweek_id = ra.gameweek_id
         and rt.player_id = e.player_id
         and rt.source_type = 'FOREST_CHALLENGE'
         and rt.source_id = ra.id
         and rt.resource_type = 'MEDKIT'
    )
    and not exists (
      select 1
        from public.survival_points_ledger l
       where l.gameweek_id = ra.gameweek_id
         and l.player_id = e.player_id
         and l.event_type = 'EXCESS_MEDKIT'
         and l.source_id = ra.id
    );

  select coalesce(jsonb_agg(
    jsonb_build_object('entry_id',e.id,'player_id',e.player_id,'achieved',e.achieved,
      'competitive_win',e.competitive_win,'result_recorded_at',e.result_recorded_at)
    order by e.id
  ), '[]'::jsonb)
  into v_original_entries
  from public.forest_challenge_entries e
  where e.assignment_id = p_assignment_id;

  select coalesce(sum((x->>'points')::integer),0), count(*)
    into v_total_points, v_players_awarded
    from jsonb_array_elements(v_awards) x;

  if (v_gameweek.gw_number = 15 and v_total_points <> 52)
     or (v_gameweek.gw_number = 16 and v_total_points <> 22)
     or (v_gameweek.gw_number = 17 and v_total_points <> 32) then
    raise exception 'FOREST_HISTORICAL_CORRECTION_EXPECTED_TOTAL_MISMATCH';
  end if;

  v_idempotency_key := 'forest:historical-challenge-bonus-correction:' || p_assignment_id || ':v1';

  insert into public.forest_historical_challenge_bonus_corrections(
    gameweek_id, assignment_id, gw_number, challenge_code, correction_code,
    reason, original_results_payload, original_entries, point_awards,
    resource_proposals, total_points_awarded, players_awarded,
    idempotency_key, recorded_by, actor_label
  ) values (
    v_assignment.gameweek_id, p_assignment_id, v_gameweek.gw_number, v_challenge.challenge_code,
    'HISTORICAL_CHALLENGE_BONUS_ALL_ACHIEVERS_V1',
    trim(p_reason), v_assignment.results_payload, v_original_entries, v_awards,
    v_resource_proposals, v_total_points, v_players_awarded,
    v_idempotency_key, p_actor_user_id, coalesce(nullif(trim(p_actor_label),''),'ADMIN')
  ) returning id into v_correction_id;

  for v_item in
    select (x->>'entry_id')::bigint as entry_id,
           (x->>'player_id')::bigint as player_id,
           (x->>'points')::integer as points
      from jsonb_array_elements(v_awards) x
     order by (x->>'entry_id')::bigint
  loop
    insert into public.survival_points_ledger(
      chapter_key, player_id, gameweek_id, event_type, points, source_table, source_id,
      idempotency_key, actor_user_id, actor_label, metadata
    ) values (
      'CHAPTER_III_FOREST', v_item.player_id, v_assignment.gameweek_id,
      'CHALLENGE_COMPETITIVE_BONUS', v_item.points,
      'forest_challenge_entries', v_item.entry_id,
      v_idempotency_key || ':entry:' || v_item.entry_id,
      p_actor_user_id, coalesce(nullif(trim(p_actor_label),''),'ADMIN'),
      jsonb_build_object(
        'assignment_id', p_assignment_id,
        'challenge_id', v_challenge.id,
        'challenge_code', v_challenge.challenge_code,
        'correction_id', v_correction_id,
        'correction_code', 'HISTORICAL_CHALLENGE_BONUS_ALL_ACHIEVERS_V1',
        'reason', trim(p_reason)
      )
    );
  end loop;

  return jsonb_build_object(
    'success', true,
    'idempotent', false,
    'correction_id', v_correction_id,
    'assignment_id', p_assignment_id,
    'gameweek_number', v_gameweek.gw_number,
    'challenge_code', v_challenge.challenge_code,
    'awarded_players', v_players_awarded,
    'awarded_points', v_total_points,
    'resource_proposals', v_resource_proposals,
    'note', 'Historical snapshots, player state, completed fixtures, and Medkit inventory were not changed.'
  );
end;
$function$;



drop trigger if exists trg_forest_historical_challenge_bonus_corrections_append_only
  on public.forest_historical_challenge_bonus_corrections;
create trigger trg_forest_historical_challenge_bonus_corrections_append_only
before update or delete on public.forest_historical_challenge_bonus_corrections
for each row execute function public.forest_reject_historical_challenge_bonus_correction_mutation();

revoke all on function public.forest_apply_historical_challenge_bonus_correction(bigint,text,uuid,text) from public, anon, authenticated;
grant execute on function public.forest_apply_historical_challenge_bonus_correction(bigint,text,uuid,text) to service_role;
revoke all on function public.forest_reject_historical_challenge_bonus_correction_mutation() from public, anon, authenticated;
grant execute on function public.forest_reject_historical_challenge_bonus_correction_mutation() to service_role;

commit;
