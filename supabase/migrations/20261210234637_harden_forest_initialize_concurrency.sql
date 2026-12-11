-- STAGE 4F: Harden forest_initialize_chapter_iii concurrency
-- TEST ONLY — do not apply to Production without approval.
--
-- Changes:
--   1. Add pg_advisory_xact_lock to serialize concurrent initialization requests.
--   2. Prevents raw unique-constraint violation on concurrent calls.
--   3. Second concurrent request waits for lock, then sees initialized state
--      and returns idempotent success.
--
-- No table structure changes. No data migration. Backward compatible.

create or replace function public.forest_initialize_chapter_iii(
  p_players jsonb,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_existing integer;
  v_total integer;
  v_infected integer;
  v_clean integer;
  v_missing integer;
begin
  -- Advisory lock to serialize concurrent initialization requests.
  perform pg_advisory_xact_lock(hashtextextended('CHAPTER_III_FOREST:initialize', 0));

  if jsonb_typeof(p_players) is distinct from 'array' then
    raise exception 'FOREST_INIT_EXPECTED_ARRAY';
  end if;
  select count(*) into v_total from jsonb_to_recordset(p_players)
    as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer);
  select count(*) into v_infected from jsonb_to_recordset(p_players)
    as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
   where entered_infected is true;
  select count(*) into v_clean from jsonb_to_recordset(p_players)
    as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
   where entered_infected is false;
  if v_total <> 14 or v_infected <> 9 or v_clean <> 5 then
    raise exception 'FOREST_INIT_COHORT_INVALID: expected 14 total, 9 infected, 5 clean';
  end if;
  if exists (
    select 1 from jsonb_to_recordset(p_players)
      as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
    group by player_name having count(*) <> 1 or player_name is null
  ) then raise exception 'FOREST_INIT_DUPLICATE_OR_NULL_PLAYER'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_players)
      as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
    where entered_infected is null or hearts not between 0 and 3
       or initial_gw14_fpl_points is null or initial_gw14_fpl_points < 0
  ) then raise exception 'FOREST_INIT_INVALID_PLAYER_VALUES'; end if;

  select count(*) into v_missing
    from jsonb_to_recordset(p_players)
      as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
    left join public.players p on p.name = x.player_name
   where p.id is null;
  if v_missing > 0 then raise exception 'FOREST_INIT_PLAYER_NOT_FOUND'; end if;

  select count(*) into v_existing from public.chapter_player_state
   where chapter_key = 'CHAPTER_III_FOREST';
  if v_existing > 0 then
    if v_existing <> 14 or exists (
      select 1
        from jsonb_to_recordset(p_players)
          as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
        join public.players p on p.name = x.player_name
        left join public.chapter_player_state s
          on s.chapter_key = 'CHAPTER_III_FOREST' and s.player_id = p.id
       where s.player_id is null
          or s.entered_infected is distinct from x.entered_infected
          or s.hearts is distinct from x.hearts
          or s.initial_gw14_fpl_points is distinct from x.initial_gw14_fpl_points
    ) then raise exception 'FOREST_INIT_ALREADY_DONE_WITH_DIFFERENT_ROSTER'; end if;
    return jsonb_build_object('initialized',true,'idempotent',true,'players',14);
  end if;

  insert into public.chapter_player_state(
    chapter_key,player_id,entered_infected,survival_status,infection_status,
    hearts,medkits,antidotes,pending_antidotes,critical_h2h_wins,
    win_streak_wins,consecutive_losses,initial_gw14_fpl_points
  )
  select 'CHAPTER_III_FOREST',p.id,x.entered_infected,
         case when x.hearts = 0 then 'CRITICAL' else 'STABLE' end,
         case when x.entered_infected then 'INFECTED' else 'CLEAN' end,
         x.hearts,0,0,0,0,0,0,x.initial_gw14_fpl_points
    from jsonb_to_recordset(p_players)
      as x(player_name text, entered_infected boolean, hearts integer, initial_gw14_fpl_points integer)
    join public.players p on p.name = x.player_name;

  return jsonb_build_object('initialized',true,'idempotent',false,'players',14,
                            'infected',9,'clean',5,'actor',p_actor_label);
end;
$function$;
