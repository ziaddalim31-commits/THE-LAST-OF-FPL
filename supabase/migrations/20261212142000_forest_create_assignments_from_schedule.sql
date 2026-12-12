-- Chapter III: create all scheduled challenge assignments for a gameweek.
-- Invoked by the protected automation runner using the service_role only.
create or replace function public.forest_create_assignments_from_schedule(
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
  v_schedule record;
  v_assignment_result jsonb;
  v_eligible_players bigint[];
  v_total_challenges integer := 0;
  v_created_assignments integer := 0;
  v_skipped_assignments integer := 0;
  v_total_entries_created integer := 0;
  v_errors text[] := '{}';
  v_challenge_summary jsonb[] := '{}';
begin
  select * into v_gw from public.gameweeks where id = p_gameweek_id;
  if not found then raise exception 'FOREST_GAMEWEEK_NOT_FOUND'; end if;
  if v_gw.chapter <> 'CHAPTER III — THE FOREST' or v_gw.gw_number not between 15 and 22 then
    raise exception 'FOREST_INVALID_GAMEWEEK: expected CHAPTER III — THE FOREST, GW15..GW22';
  end if;

  perform pg_advisory_xact_lock(
    hashtextextended('forest:create-assignments-from-schedule:' || p_gameweek_id, 0)
  );

  if (select count(*) from public.chapter_player_state where chapter_key = 'CHAPTER_III_FOREST') <> 14 then
    raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES';
  end if;

  for v_schedule in
    select s.challenge_id, s.opens_at, s.deadline_at, c.challenge_code, c.title, c.challenge_type
    from public.forest_challenge_schedule s
    join public.forest_challenges c on c.id = s.challenge_id
    where s.gw_number = v_gw.gw_number
    order by s.id
  loop
    v_total_challenges := v_total_challenges + 1;

    if v_schedule.challenge_type = 'ALL_SURVIVORS' then
      select array_agg(player_id order by player_id) into v_eligible_players
      from public.chapter_player_state
      where chapter_key = 'CHAPTER_III_FOREST';
    elsif v_schedule.challenge_type = 'INFECTED_ONLY' then
      select array_agg(player_id order by player_id) into v_eligible_players
      from public.chapter_player_state
      where chapter_key = 'CHAPTER_III_FOREST'
        and infection_status in ('INFECTED', 'MUTATED');
    else
      v_errors := v_errors || format('Challenge %s: unsupported challenge type %s',
        v_schedule.challenge_code, v_schedule.challenge_type);
      v_challenge_summary := v_challenge_summary || jsonb_build_object(
        'challenge_code', v_schedule.challenge_code,
        'challenge_type', v_schedule.challenge_type,
        'assignment_id', null,
        'entries_created', 0,
        'status', 'ERROR_UNSUPPORTED_CHALLENGE_TYPE'
      );
      continue;
    end if;

    if v_eligible_players is null or array_length(v_eligible_players, 1) = 0 then
      v_errors := v_errors || format('Challenge %s (%s): no eligible players',
        v_schedule.challenge_code, v_schedule.challenge_type);
      v_challenge_summary := v_challenge_summary || jsonb_build_object(
        'challenge_code', v_schedule.challenge_code,
        'challenge_type', v_schedule.challenge_type,
        'assignment_id', null,
        'entries_created', 0,
        'status', 'SKIPPED_NO_ELIGIBLE_PLAYERS'
      );
      continue;
    end if;

    begin
      v_assignment_result := public.forest_create_challenge_assignment(
        p_gameweek_id := p_gameweek_id,
        p_challenge_id := v_schedule.challenge_id,
        p_player_ids := v_eligible_players,
        p_opens_at := v_schedule.opens_at,
        p_deadline_at := v_schedule.deadline_at,
        p_actor_user_id := p_actor_user_id,
        p_actor_label := p_actor_label,
        p_idempotency_key := 'forest:schedule-assign:' || p_gameweek_id || ':' || v_schedule.challenge_id
      );
    exception when sqlstate 'P0001' then
      if sql_err_msg like '%FOREST_ASSIGNMENT_ALREADY_EXISTS_WITH_DIFFERENT_PLAYERS%' then
        v_errors := v_errors || format('Challenge %s: assignment exists with different players',
          v_schedule.challenge_code);
        v_challenge_summary := v_challenge_summary || jsonb_build_object(
          'challenge_code', v_schedule.challenge_code,
          'challenge_type', v_schedule.challenge_type,
          'assignment_id', null,
          'entries_created', 0,
          'status', 'ERROR_DIFFERENT_PLAYERS'
        );
        continue;
      else
        v_errors := v_errors || format('Challenge %s: %s', v_schedule.challenge_code, sql_err_msg);
        v_challenge_summary := v_challenge_summary || jsonb_build_object(
          'challenge_code', v_schedule.challenge_code,
          'challenge_type', v_schedule.challenge_type,
          'assignment_id', null,
          'entries_created', 0,
          'status', 'ERROR'
        );
        continue;
      end if;
    end;

    if v_assignment_result->>'idempotent' = 'true' then
      v_skipped_assignments := v_skipped_assignments + 1;
      v_challenge_summary := v_challenge_summary || jsonb_build_object(
        'challenge_code', v_schedule.challenge_code,
        'challenge_type', v_schedule.challenge_type,
        'assignment_id', (v_assignment_result->>'assignment_id')::bigint,
        'entries_created', 0,
        'status', 'SKIPPED_ALREADY_EXISTS'
      );
    else
      v_created_assignments := v_created_assignments + 1;
      v_total_entries_created := v_total_entries_created + (v_assignment_result->>'entries_created')::integer;
      v_challenge_summary := v_challenge_summary || jsonb_build_object(
        'challenge_code', v_schedule.challenge_code,
        'challenge_type', v_schedule.challenge_type,
        'assignment_id', (v_assignment_result->>'assignment_id')::bigint,
        'entries_created', (v_assignment_result->>'entries_created')::integer,
        'eligible_players', array_length(v_eligible_players, 1),
        'status', 'CREATED'
      );
    end if;
  end loop;

  if v_total_challenges = 0 then
    raise exception 'FOREST_NO_SCHEDULED_CHALLENGES: no challenges scheduled for GW%', v_gw.gw_number;
  end if;

  return jsonb_build_object(
    'success', true,
    'gameweek_id', p_gameweek_id,
    'gameweek_number', v_gw.gw_number,
    'summary', jsonb_build_object(
      'scheduled_challenges', v_total_challenges,
      'assignments_created', v_created_assignments,
      'assignments_skipped', v_skipped_assignments,
      'total_entries_created', v_total_entries_created,
      'errors', v_errors
    ),
    'challenges', v_challenge_summary
  );
end;
$function$;

revoke all on function public.forest_create_assignments_from_schedule(bigint, uuid, text)
  from public, anon, authenticated;
grant execute on function public.forest_create_assignments_from_schedule(bigint, uuid, text)
  to service_role;
