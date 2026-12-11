-- CHAPTER III — THE FOREST: support multiple challenges per gameweek.
-- TEST ONLY — do not apply to Production without approval.
--
-- Changes:
--   1. Drop UNIQUE(gameweek_id) on forest_challenge_assignments
--      (forest_challenge_assignments_one_per_gw); replace with
--      UNIQUE(gameweek_id, challenge_id) so the same challenge cannot be
--      assigned twice in one gameweek but different challenges can.
--   2. Drop UNIQUE(chapter_key, player_id, gameweek_id) on
--      forest_challenge_entries (forest_challenge_entries_one_per_player_gw);
--      replace with UNIQUE(chapter_key, player_id, assignment_id) so a
--      player may enter several challenges in one gameweek but never the
--      same assignment twice.
--   3. Add forest_create_challenge_assignment(): official, idempotent
--      creation of an assignment plus its participant entries in one
--      transaction. Eligibility (incl. INFECTED_ONLY) is validated here
--      and re-validated by the existing entry trigger.
--
-- No challenge definitions, assignments, entries, or rewards are seeded
-- by this migration. Rewards/idempotency of existing processing RPCs are
-- unchanged: they are already scoped per assignment.

begin;

alter table public.forest_challenge_assignments
  drop constraint if exists forest_challenge_assignments_one_per_gw;

alter table public.forest_challenge_assignments
  add constraint forest_challenge_assignments_gw_challenge_unique
  unique (gameweek_id, challenge_id);

alter table public.forest_challenge_entries
  drop constraint if exists forest_challenge_entries_one_per_player_gw;

alter table public.forest_challenge_entries
  add constraint forest_challenge_entries_one_per_player_assignment
  unique (chapter_key, player_id, assignment_id);

-- ---------------------------------------------------------------------
-- Official assignment creation: assignment + bulk entries, atomically.
-- Idempotency scope is (gameweek_id, challenge_id): replaying the same
-- player set returns the existing assignment with idempotent=true;
-- a different player set raises FOREST_ASSIGNMENT_ALREADY_EXISTS.
-- ---------------------------------------------------------------------
create or replace function public.forest_create_challenge_assignment(
  p_gameweek_id bigint,
  p_challenge_id bigint,
  p_player_ids bigint[],
  p_opens_at timestamptz default null,
  p_deadline_at timestamptz default null,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN',
  p_idempotency_key text default null
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_gw public.gameweeks%rowtype;
  v_challenge public.forest_challenges%rowtype;
  v_assignment_id bigint;
  v_existing_ids bigint[];
  v_current_status text;
  v_player bigint;
  v_created integer := 0;
begin
  if p_gameweek_id is null or p_challenge_id is null then
    raise exception 'FOREST_CREATE_ASSIGNMENT_MISSING_IDS';
  end if;
  if p_idempotency_key is not null and length(trim(p_idempotency_key)) = 0 then
    raise exception 'FOREST_IDEMPOTENCY_KEY_INVALID';
  end if;
  if p_opens_at is not null and p_deadline_at is not null and p_deadline_at <= p_opens_at then
    raise exception 'FOREST_INVALID_ASSIGNMENT_WINDOW';
  end if;
  if p_player_ids is null or coalesce(array_length(p_player_ids, 1), 0) = 0 then
    raise exception 'FOREST_CREATE_ASSIGNMENT_NO_PLAYERS';
  end if;
  if exists (
    select 1 from unnest(p_player_ids) as x(player_id)
    group by player_id having count(*) > 1
  ) then
    raise exception 'FOREST_CREATE_ASSIGNMENT_DUPLICATE_PLAYER';
  end if;

  -- Serialize concurrent creation for the same (gameweek, challenge).
  perform pg_advisory_xact_lock(
    hashtextextended('forest:create-assignment:' || p_gameweek_id || ':' || p_challenge_id, 0)
  );

  select * into v_gw from public.gameweeks where id = p_gameweek_id;
  if not found then raise exception 'FOREST_GAMEWEEK_NOT_FOUND'; end if;
  if v_gw.chapter <> 'CHAPTER III — THE FOREST' or v_gw.gw_number not between 15 and 22 then
    raise exception 'FOREST_INVALID_GAMEWEEK: expected CHAPTER III — THE FOREST, GW15..GW22';
  end if;

  select * into v_challenge from public.forest_challenges where id = p_challenge_id;
  if not found then raise exception 'FOREST_CHALLENGE_NOT_FOUND'; end if;
  if not v_challenge.is_active then raise exception 'FOREST_CHALLENGE_INACTIVE'; end if;

  -- Validate every player against current Chapter III state (eligibility
  -- is frozen into the entry row at insert and re-checked by trigger).
  foreach v_player in array p_player_ids loop
    select s.infection_status into v_current_status
      from public.chapter_player_state s
     where s.chapter_key = 'CHAPTER_III_FOREST' and s.player_id = v_player;
    if not found then
      raise exception 'FOREST_PLAYER_STATE_NOT_FOUND: player %', v_player;
    end if;
    if v_challenge.challenge_type = 'INFECTED_ONLY'
       and v_current_status not in ('INFECTED', 'MUTATED') then
      raise exception 'FOREST_CHALLENGE_INELIGIBLE: player % is %', v_player, v_current_status;
    end if;
  end loop;

  -- Idempotent replay: same (gameweek, challenge) already assigned.
  select a.id into v_assignment_id
    from public.forest_challenge_assignments a
   where a.gameweek_id = p_gameweek_id and a.challenge_id = p_challenge_id;
  if v_assignment_id is not null then
    select coalesce(array_agg(e.player_id order by e.player_id), '{}'::bigint[])
      into v_existing_ids
      from public.forest_challenge_entries e
     where e.assignment_id = v_assignment_id;
    if v_existing_ids = (select coalesce(array_agg(x order by x), '{}'::bigint[]) from unnest(p_player_ids) x) then
      return jsonb_build_object(
        'assignment_id', v_assignment_id,
        'gameweek_id', p_gameweek_id,
        'challenge_id', p_challenge_id,
        'entries_created', 0,
        'idempotent', true
      );
    end if;
    raise exception 'FOREST_ASSIGNMENT_ALREADY_EXISTS_WITH_DIFFERENT_PLAYERS';
  end if;

  insert into public.forest_challenge_assignments(
    chapter_key, gameweek_id, challenge_id, opens_at, deadline_at, assigned_by
  ) values (
    'CHAPTER_III_FOREST', p_gameweek_id, p_challenge_id, p_opens_at, p_deadline_at, p_actor_user_id
  )
  returning id into v_assignment_id;

  foreach v_player in array p_player_ids loop
    select s.infection_status into v_current_status
      from public.chapter_player_state s
     where s.chapter_key = 'CHAPTER_III_FOREST' and s.player_id = v_player;

    insert into public.forest_challenge_entries(
      chapter_key, assignment_id, gameweek_id, player_id,
      eligibility_status_at_entry, idempotency_key
    ) values (
      'CHAPTER_III_FOREST', v_assignment_id, p_gameweek_id, v_player,
      v_current_status,
      'forest:assignment:' || v_assignment_id || ':player:' || v_player
    );
    v_created := v_created + 1;
  end loop;

  return jsonb_build_object(
    'assignment_id', v_assignment_id,
    'gameweek_id', p_gameweek_id,
    'challenge_id', p_challenge_id,
    'entries_created', v_created,
    'idempotent', false
  );
end;
$function$;

revoke all on function public.forest_create_challenge_assignment(bigint,bigint,bigint[],timestamptz,timestamptz,uuid,text,text) from public, anon, authenticated;
grant execute on function public.forest_create_challenge_assignment(bigint,bigint,bigint[],timestamptz,timestamptz,uuid,text,text) to service_role;

commit;
