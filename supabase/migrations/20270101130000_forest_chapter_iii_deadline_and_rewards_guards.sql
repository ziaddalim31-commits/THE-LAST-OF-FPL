-- CHAPTER III — THE FOREST: enforce challenge deadlines at the database boundary
-- and apply configured challenge rewards to every achiever (not only the competitive winner).
-- This migration changes function definitions only; it does not rewrite historical rows.

begin;

create or replace function public.forest_assert_challenge_deadlines_elapsed(
  p_gameweek_id bigint
) returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
begin
  select * into v_gw
    from public.gameweeks
   where id = p_gameweek_id;

  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22
     or v_gw.status <> 'COMPLETED' then
    raise exception 'FOREST_INVALID_GAMEWEEK_FOR_DEADLINE_CHECK';
  end if;

  if not exists (
    select 1 from public.forest_challenge_schedule s
     where s.gw_number = v_gw.gw_number
  ) then
    raise exception 'FOREST_CHALLENGE_SCHEDULE_MISSING';
  end if;

  if not exists (
    select 1 from public.forest_challenge_assignments a
     where a.gameweek_id = p_gameweek_id
  ) then
    raise exception 'FOREST_CHALLENGE_ASSIGNMENTS_MISSING';
  end if;

  if exists (
    select 1
      from public.forest_challenge_schedule s
      left join public.forest_challenge_assignments a
        on a.gameweek_id = p_gameweek_id
       and a.challenge_id = s.challenge_id
     where s.gw_number = v_gw.gw_number
       and a.id is null
  ) or exists (
    select 1
      from public.forest_challenge_assignments a
      left join public.forest_challenge_schedule s
        on s.gw_number = v_gw.gw_number
       and s.challenge_id = a.challenge_id
     where a.gameweek_id = p_gameweek_id
       and s.challenge_id is null
  ) then
    raise exception 'FOREST_CHALLENGE_ASSIGNMENTS_DO_NOT_MATCH_SCHEDULE';
  end if;

  if exists (
    select 1
      from public.forest_challenge_assignments a
     where a.gameweek_id = p_gameweek_id
       and (
         a.chapter_key is distinct from 'CHAPTER_III_FOREST'
         or a.deadline_at is null
         or clock_timestamp() < a.deadline_at
         or a.results_processed_at is null
         or jsonb_typeof(a.results_payload) is distinct from 'array'
         or case when jsonb_typeof(a.results_payload) = 'array'
                 then jsonb_array_length(a.results_payload)
                 else -1 end
              <> (select count(*) from public.forest_challenge_entries e where e.assignment_id = a.id)
         or (
           select count(distinct (x->>'entry_id')::bigint)
             from jsonb_array_elements(
               case when jsonb_typeof(a.results_payload) = 'array'
                    then a.results_payload else '[]'::jsonb end
             ) x
         ) <> case when jsonb_typeof(a.results_payload) = 'array'
                   then jsonb_array_length(a.results_payload) else -1 end
         or (
           select count(*)
             from jsonb_array_elements(
               case when jsonb_typeof(a.results_payload) = 'array'
                    then a.results_payload else '[]'::jsonb end
             ) x
            where (x->>'competitive_win')::boolean is true
         ) > 1
         or exists (
           select 1
             from jsonb_array_elements(
               case when jsonb_typeof(a.results_payload) = 'array'
                    then a.results_payload else '[]'::jsonb end
             ) x
            where (x->>'competitive_win')::boolean is true
              and (x->>'achieved')::boolean is not true
         )
         or (
           a.results_processed_at < a.deadline_at
           and not exists (
             select 1
               from public.forest_challenge_result_corrections c
              where c.assignment_id = a.id
                and c.correction_code = 'GW18_BENCH_OF_LEGENDS_TOTAL_POINTS_V1'
           )
         )
         or exists (
           select 1
             from jsonb_array_elements(
               case when jsonb_typeof(a.results_payload) = 'array'
                    then a.results_payload else '[]'::jsonb end
             ) x
             left join public.forest_challenge_entries e
               on e.id = (x->>'entry_id')::bigint
              and e.assignment_id = a.id
            where e.id is null
               or e.player_id <> (x->>'player_id')::bigint
               or e.entry_status is distinct from case when (x->>'achieved')::boolean then 'ACHIEVED' else 'FAILED' end
               or e.achieved is distinct from (x->>'achieved')::boolean
               or e.competitive_win is distinct from (x->>'competitive_win')::boolean
               or e.result_recorded_at is null
         )
         or exists (
           select 1 from public.forest_challenge_entries e
            where e.assignment_id = a.id
              and e.result_recorded_at is null
         )
       )
  ) then
    raise exception 'FOREST_CHALLENGE_DEADLINE_OR_PROCESSING_TIME_INVALID';
  end if;
end;
$function$;

revoke all on function public.forest_assert_challenge_deadlines_elapsed(bigint) from public, anon, authenticated;
grant execute on function public.forest_assert_challenge_deadlines_elapsed(bigint) to service_role;

-- Direct table writes must obey the same deadline checks as the RPC.
create or replace function public.forest_guard_assignment_results_deadline()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_now timestamptz := clock_timestamp();
begin
  if new.chapter_key is distinct from old.chapter_key
     or new.gameweek_id is distinct from old.gameweek_id
     or new.challenge_id is distinct from old.challenge_id then
    raise exception 'FOREST_CHALLENGE_ASSIGNMENT_IDENTITY_IMMUTABLE';
  end if;

  -- The assignment deadline is the authoritative deadline captured when the
  -- assignment is created. Never allow it to be moved forward or backward,
  -- even before results are processed; otherwise an early result could be
  -- made to look timely by changing deadline_at.
  if new.deadline_at is distinct from old.deadline_at then
    raise exception 'FOREST_CHALLENGE_DEADLINE_IMMUTABLE';
  end if;

  if old.results_processed_at is not null and (
       new.results_processed_at is distinct from old.results_processed_at
       or new.results_payload is distinct from old.results_payload
       or new.results_recorded_by is distinct from old.results_recorded_by
       or new.results_idempotency_key is distinct from old.results_idempotency_key
     ) then
    raise exception 'FOREST_CHALLENGE_RESULTS_IMMUTABLE';
  end if;

  if new.results_processed_at is distinct from old.results_processed_at
     or new.results_payload is distinct from old.results_payload
     or new.results_recorded_by is distinct from old.results_recorded_by
     or new.results_idempotency_key is distinct from old.results_idempotency_key then
    if new.results_processed_at is null
       or jsonb_typeof(new.results_payload) is distinct from 'array' then
      raise exception 'FOREST_CHALLENGE_RESULTS_PAYLOAD_REQUIRED';
    end if;
    if new.deadline_at is null
       or v_now < new.deadline_at
       or new.results_processed_at < new.deadline_at
       or new.results_processed_at > v_now then
      raise exception 'FOREST_CHALLENGE_DEADLINE_NOT_REACHED';
    end if;
  end if;
  return new;
end;
$function$;

drop trigger if exists trg_forest_assignment_results_deadline on public.forest_challenge_assignments;
create trigger trg_forest_assignment_results_deadline
before update of chapter_key, gameweek_id, challenge_id, deadline_at,
  results_processed_at, results_payload, results_recorded_by, results_idempotency_key
on public.forest_challenge_assignments
for each row execute function public.forest_guard_assignment_results_deadline();

-- Protect the finalization table itself, not just the admin RPCs.
create or replace function public.forest_guard_finalization_transition()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_rows integer;
begin
  if new.chapter_key is distinct from old.chapter_key
     or new.gameweek_id is distinct from old.gameweek_id
     or new.expected_player_count is distinct from old.expected_player_count then
    raise exception 'FOREST_FINALIZATION_IDENTITY_IMMUTABLE';
  end if;

  if old.h2h_confirmed_at is not null
     and new.h2h_confirmed_at is distinct from old.h2h_confirmed_at then
    raise exception 'FOREST_H2H_CONFIRMATION_IMMUTABLE';
  end if;
  if old.treatment_closed_at is not null
     and new.treatment_closed_at is distinct from old.treatment_closed_at then
    raise exception 'FOREST_TREATMENT_CLOSED_TIMESTAMP_IMMUTABLE';
  end if;
  if old.snapshot_at is not null
     and new.snapshot_at is distinct from old.snapshot_at then
    raise exception 'FOREST_SNAPSHOT_TIMESTAMP_IMMUTABLE';
  end if;

  if new.status = old.status then
    if (new.status = 'OPEN' and
        (new.treatment_closed_at is not null or new.snapshot_at is not null))
       or (new.status = 'TREATMENT_CLOSED' and new.snapshot_at is not null)
       or (new.status = 'SNAPSHOTTED' and
        (new.treatment_closed_at is null or new.snapshot_at is null)) then
      raise exception 'FOREST_FINALIZATION_TIMESTAMP_STATUS_MISMATCH';
    end if;
  end if;

  if new.status is distinct from old.status then
    if not (
      (old.status = 'OPEN' and new.status = 'TREATMENT_CLOSED')
      or (old.status = 'TREATMENT_CLOSED' and new.status = 'SNAPSHOTTED')
    ) then
      raise exception 'FOREST_INVALID_FINALIZATION_TRANSITION';
    end if;

    if new.h2h_confirmed_at is null then
      raise exception 'FOREST_CANNOT_FINALIZE_BEFORE_H2H';
    end if;

    perform public.forest_assert_challenge_deadlines_elapsed(new.gameweek_id);

    if new.status = 'TREATMENT_CLOSED' and new.treatment_closed_at is null then
      raise exception 'FOREST_TREATMENT_CLOSED_TIMESTAMP_REQUIRED';
    end if;

    if new.status = 'SNAPSHOTTED' then
      if new.snapshot_at is null then
        raise exception 'FOREST_SNAPSHOT_TIMESTAMP_REQUIRED';
      end if;
      select count(*) into v_rows
        from public.chapter_player_gameweek_history
       where gameweek_id = new.gameweek_id;
      if v_rows <> 14 then
        raise exception 'FOREST_SNAPSHOT_INSERT_COUNT_INVALID';
      end if;
    end if;
  end if;
  return new;
end;
$function$;

create or replace function public.forest_process_challenge_results(
 p_assignment_id bigint,
 p_results jsonb,
 p_actor_user_id uuid default null::uuid,
 p_actor_label text default 'ADMIN'::text,
 p_idempotency_key text default null::text
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
 v_assignment public.forest_challenge_assignments%rowtype;
 v_challenge public.forest_challenges%rowtype;
 v_final public.chapter_gameweek_finalizations%rowtype;
 v_count integer;
 v_winners integer;
 v_processed integer := 0;
 v_item record;
 v_key text;
 v_resource_result jsonb;
begin
 select * into v_assignment
   from public.forest_challenge_assignments
  where id = p_assignment_id
  for update;
 if not found then raise exception 'FOREST_ASSIGNMENT_NOT_FOUND'; end if;

 select * into v_challenge
   from public.forest_challenges
  where id = v_assignment.challenge_id;

 select * into v_final
   from public.chapter_gameweek_finalizations
  where gameweek_id = v_assignment.gameweek_id
  for update;
 if not found or v_final.status <> 'OPEN' or v_final.h2h_confirmed_at is null then
   raise exception 'FOREST_CHALLENGE_PROCESSING_WINDOW_NOT_OPEN';
 end if;

 if not exists (
   select 1 from public.gameweeks g
    where g.id = v_assignment.gameweek_id
      and g.chapter = 'CHAPTER III — THE FOREST'
      and g.status = 'COMPLETED'
 ) then
   raise exception 'FOREST_GAMEWEEK_NOT_COMPLETED';
 end if;

 if jsonb_typeof(p_results) is distinct from 'array' then
   raise exception 'FOREST_CHALLENGE_RESULTS_EXPECTED_ARRAY';
 end if;
 if p_idempotency_key is not null and length(trim(p_idempotency_key)) = 0 then
   raise exception 'FOREST_IDEMPOTENCY_KEY_INVALID';
 end if;

 v_key := coalesce(p_idempotency_key, 'forest:challenge:' || p_assignment_id || ':results');

 if v_assignment.results_processed_at is not null then
   if v_assignment.results_payload = p_results then
     return jsonb_build_object('processed', true, 'idempotent', true, 'assignment_id', p_assignment_id);
   end if;
   raise exception 'FOREST_CHALLENGE_ALREADY_PROCESSED_WITH_DIFFERENT_RESULTS';
 end if;

 if v_assignment.deadline_at is null or clock_timestamp() < v_assignment.deadline_at then
   raise exception 'FOREST_CHALLENGE_DEADLINE_NOT_REACHED';
 end if;

 select count(*) into v_count
   from public.forest_challenge_entries
  where assignment_id = p_assignment_id;
 if jsonb_array_length(p_results) <> v_count then
   raise exception 'FOREST_CHALLENGE_RESULT_COUNT_MISMATCH';
 end if;

 select count(*) into v_winners
   from jsonb_to_recordset(p_results) as x(entry_id bigint, achieved boolean, competitive_win boolean)
  where competitive_win is true;
 if v_winners > 1 then raise exception 'FOREST_CHALLENGE_MULTIPLE_COMPETITIVE_WINNERS'; end if;

 if exists (
   select 1
     from jsonb_to_recordset(p_results) as x(entry_id bigint, achieved boolean, competitive_win boolean)
    where entry_id is null or achieved is null or competitive_win is null
       or (competitive_win and not achieved)
 ) then
   raise exception 'FOREST_CHALLENGE_INVALID_RESULT';
 end if;

 if exists (
   select 1
     from jsonb_to_recordset(p_results) as x(entry_id bigint, achieved boolean, competitive_win boolean)
    group by entry_id having count(*) > 1
 ) then
   raise exception 'FOREST_CHALLENGE_DUPLICATE_ENTRY_RESULT';
 end if;

 if exists (
   select 1
     from jsonb_to_recordset(p_results) as x(entry_id bigint, achieved boolean, competitive_win boolean)
     left join public.forest_challenge_entries e
       on e.id = x.entry_id and e.assignment_id = p_assignment_id
    where e.id is null
 ) then
   raise exception 'FOREST_CHALLENGE_ENTRY_NOT_FOUND';
 end if;

 for v_item in
   select e.id, e.player_id, x.achieved, x.competitive_win
     from jsonb_to_recordset(p_results) as x(entry_id bigint, achieved boolean, competitive_win boolean)
     join public.forest_challenge_entries e on e.id = x.entry_id
    order by e.id
 loop
   update public.forest_challenge_entries
      set entry_status = case when v_item.achieved then 'ACHIEVED' else 'FAILED' end,
          achieved = v_item.achieved,
          competitive_win = v_item.competitive_win,
          result_recorded_at = clock_timestamp(),
          result_recorded_by = p_actor_user_id,
          result_notes = null,
          updated_at = clock_timestamp()
    where id = v_item.id;

   if v_item.achieved then
     insert into public.survival_points_ledger(
       chapter_key, player_id, gameweek_id, event_type, points, source_table, source_id,
       idempotency_key, actor_user_id, actor_label, metadata
     ) values (
       'CHAPTER_III_FOREST', v_item.player_id, v_assignment.gameweek_id, 'CHALLENGE_ACHIEVEMENT', v_challenge.reward_achievement_points,
       'forest_challenge_entries', v_item.id,
       'forest:challenge:' || p_assignment_id || ':entry:' || v_item.id || ':achievement',
       p_actor_user_id, p_actor_label, jsonb_build_object('assignment_id', p_assignment_id)
     ) on conflict (idempotency_key) do nothing;

     -- Configured bonus points and resources belong to every achiever.
     if v_challenge.reward_bonus_points > 0 then
       insert into public.survival_points_ledger(
         chapter_key, player_id, gameweek_id, event_type, points, source_table, source_id,
         idempotency_key, actor_user_id, actor_label, metadata
       ) values (
         'CHAPTER_III_FOREST', v_item.player_id, v_assignment.gameweek_id,
         'CHALLENGE_COMPETITIVE_BONUS', v_challenge.reward_bonus_points,
         'forest_challenge_entries', v_item.id,
         'forest:challenge:' || p_assignment_id || ':entry:' || v_item.id || ':challenge-bonus-points',
         p_actor_user_id, p_actor_label,
         jsonb_build_object('assignment_id', p_assignment_id, 'challenge_id', v_challenge.id,
           'challenge_code', v_challenge.challenge_code, 'bonus_points', v_challenge.reward_bonus_points)
       ) on conflict (idempotency_key) do nothing;
     end if;

     if v_challenge.reward_medkits > 0 then
       v_resource_result := public.forest_award_resource(
         v_item.player_id, 'MEDKIT', v_challenge.reward_medkits, 'FOREST_CHALLENGE',
         p_assignment_id, v_assignment.gameweek_id,
         'forest:challenge:' || p_assignment_id || ':entry:' || v_item.id || ':medkit',
         p_actor_user_id, p_actor_label
       );
     end if;

     if v_challenge.reward_antidotes > 0 then
       v_resource_result := public.forest_award_resource(
         v_item.player_id, 'ANTIDOTE', v_challenge.reward_antidotes, 'FOREST_CHALLENGE',
         p_assignment_id, v_assignment.gameweek_id,
         'forest:challenge:' || p_assignment_id || ':entry:' || v_item.id || ':antidote',
         p_actor_user_id, p_actor_label
       );
     end if;
   end if;

   if v_item.competitive_win then
     insert into public.survival_points_ledger(
       chapter_key, player_id, gameweek_id, event_type, points, source_table, source_id,
       idempotency_key, actor_user_id, actor_label, metadata
     ) values (
       'CHAPTER_III_FOREST', v_item.player_id, v_assignment.gameweek_id, 'CHALLENGE_COMPETITIVE_WIN', v_challenge.reward_competitive_win_points,
       'forest_challenge_entries', v_item.id,
       'forest:challenge:' || p_assignment_id || ':entry:' || v_item.id || ':competitive-win',
       p_actor_user_id, p_actor_label, jsonb_build_object('assignment_id', p_assignment_id)
     ) on conflict (idempotency_key) do nothing;
   end if;

   v_processed := v_processed + 1;
 end loop;

 update public.forest_challenge_assignments
    set results_processed_at = clock_timestamp(),
        results_payload = p_results,
        results_recorded_by = p_actor_user_id,
        results_idempotency_key = v_key
  where id = p_assignment_id;

 return jsonb_build_object(
   'processed', true, 'idempotent', false, 'assignment_id', p_assignment_id,
   'entries_processed', v_processed, 'competitive_winners', v_winners
 );
end;
$function$;

create or replace function public.forest_close_treatment_window(
  p_gameweek_id bigint,
  p_actor_user_id uuid default null::uuid,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_final public.chapter_gameweek_finalizations%rowtype;
begin
  select * into v_final
    from public.chapter_gameweek_finalizations
   where gameweek_id = p_gameweek_id
   for update;
  if not found then raise exception 'FOREST_FINALIZATION_NOT_FOUND'; end if;

  if v_final.status = 'TREATMENT_CLOSED' or v_final.status = 'SNAPSHOTTED' then
    return jsonb_build_object('closed', true, 'idempotent', true, 'gameweek_id', p_gameweek_id);
  end if;

  if v_final.status <> 'OPEN' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_CANNOT_CLOSE_TREATMENT_BEFORE_H2H';
  end if;

  perform public.forest_assert_challenge_deadlines_elapsed(p_gameweek_id);

  update public.chapter_gameweek_finalizations
     set status = 'TREATMENT_CLOSED',
         treatment_closed_at = clock_timestamp(),
         closed_by = p_actor_user_id,
         metadata = metadata || jsonb_build_object('treatment_closed_by', p_actor_label),
         updated_at = clock_timestamp()
   where gameweek_id = p_gameweek_id;

  return jsonb_build_object('closed', true, 'idempotent', false, 'gameweek_id', p_gameweek_id);
end;
$function$;

create or replace function public.forest_finalize_gameweek_snapshot(
  p_gameweek_id bigint,
  p_actor_user_id uuid default null::uuid,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_gw public.gameweeks%rowtype;
  v_states integer;
  v_rows integer;
begin
  select * into v_final
    from public.chapter_gameweek_finalizations
   where gameweek_id = p_gameweek_id
   for update;
  if not found then raise exception 'FOREST_FINALIZATION_NOT_FOUND'; end if;

  if v_final.status = 'SNAPSHOTTED' then
    select count(*) into v_rows
      from public.chapter_player_gameweek_history
     where gameweek_id = p_gameweek_id;
    if v_rows = 14 then
      return jsonb_build_object('finalized', true, 'idempotent', true, 'gameweek_id', p_gameweek_id, 'players', 14);
    end if;
    raise exception 'FOREST_SNAPSHOT_MARKED_BUT_INCOMPLETE';
  end if;

  if v_final.status <> 'TREATMENT_CLOSED' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_TREATMENT_NOT_CLOSED';
  end if;

  select * into v_gw from public.gameweeks where id = p_gameweek_id;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22 or v_gw.status <> 'COMPLETED' then
    raise exception 'FOREST_INVALID_GAMEWEEK';
  end if;

  perform public.forest_assert_challenge_deadlines_elapsed(p_gameweek_id);

  select count(*) into v_states
    from public.chapter_player_state
   where chapter_key = 'CHAPTER_III_FOREST';
  if v_states <> 14 then raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES'; end if;

  insert into public.chapter_player_gameweek_history(
    chapter_key, player_id, gameweek_id, gw_number, survival_status, infection_status,
    entered_infected, hearts, medkits, antidotes, pending_antidotes, critical_h2h_wins,
    win_streak_wins, consecutive_losses, survival_points_total, snapshot_at
  )
  select s.chapter_key, s.player_id, p_gameweek_id, v_gw.gw_number,
         s.survival_status, s.infection_status, s.entered_infected, s.hearts, s.medkits,
         s.antidotes, s.pending_antidotes, s.critical_h2h_wins, s.win_streak_wins,
         s.consecutive_losses,
         greatest(0, coalesce((
           select sum(l.points) from public.survival_points_ledger l
            where l.chapter_key = s.chapter_key and l.player_id = s.player_id
         ), 0)),
         clock_timestamp()
    from public.chapter_player_state s
   where s.chapter_key = 'CHAPTER_III_FOREST'
   order by s.player_id;

  get diagnostics v_rows = row_count;
  if v_rows <> 14 then raise exception 'FOREST_SNAPSHOT_INSERT_COUNT_INVALID'; end if;

  update public.chapter_gameweek_finalizations
     set status = 'SNAPSHOTTED',
         snapshot_at = clock_timestamp(),
         finalized_by = p_actor_user_id,
         metadata = metadata || jsonb_build_object(
           'snapshot_player_count', v_rows,
           'snapshot_finalized_by', p_actor_label
         ),
         updated_at = clock_timestamp()
   where gameweek_id = p_gameweek_id;

  return jsonb_build_object('finalized', true, 'idempotent', false, 'gameweek_id', p_gameweek_id, 'players', v_rows);
end;
$function$;

revoke all on function public.forest_guard_assignment_results_deadline() from public, anon, authenticated;
revoke all on function public.forest_guard_finalization_transition() from public, anon, authenticated;
grant execute on function public.forest_guard_assignment_results_deadline() to service_role;
grant execute on function public.forest_guard_finalization_transition() to service_role;

revoke all on function public.forest_process_challenge_results(bigint,jsonb,uuid,text,text) from public, anon, authenticated;
revoke all on function public.forest_close_treatment_window(bigint,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_finalize_gameweek_snapshot(bigint,uuid,text) from public, anon, authenticated;
grant execute on function public.forest_process_challenge_results(bigint,jsonb,uuid,text,text) to service_role;
grant execute on function public.forest_close_treatment_window(bigint,uuid,text) to service_role;
grant execute on function public.forest_finalize_gameweek_snapshot(bigint,uuid,text) to service_role;

commit;
