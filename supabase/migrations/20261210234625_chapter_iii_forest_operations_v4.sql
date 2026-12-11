-- CHAPTER III — THE FOREST
-- Migration 2 draft: transactional operations and admin RPCs.
-- Target for validation: THE-LAST-OF-FPL-TEST only.
-- No player roster, Chapter III gameweek, fixture, or challenge is initialized here.

begin;

alter table public.forest_challenge_assignments
  add column if not exists results_processed_at timestamptz,
  add column if not exists results_payload jsonb,
  add column if not exists results_recorded_by uuid references auth.users(id) on delete set null,
  add column if not exists results_idempotency_key text;

create unique index if not exists forest_challenge_assignments_results_idempotency_key_key
  on public.forest_challenge_assignments(results_idempotency_key)
  where results_idempotency_key is not null;

drop trigger if exists trg_forest_challenge_type on public.forest_challenges;
create trigger trg_forest_challenge_type
before update on public.forest_challenges
for each row execute function public.forest_guard_challenge_type();
create or replace function public.forest_assert_chapter_iii_gameweek()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $function$
declare
  v_chapter text;
  v_gw smallint;
begin
  if tg_table_name='player_resource_transactions' and new.gameweek_id is null then
    return new;
  end if;
  select g.chapter,g.gw_number into v_chapter,v_gw
    from public.gameweeks g where g.id=new.gameweek_id;
  if not found then raise exception 'FOREST_GAMEWEEK_NOT_FOUND'; end if;
  if v_chapter is distinct from 'CHAPTER III — THE FOREST' or v_gw not between 15 and 22 then
    raise exception 'FOREST_INVALID_GAMEWEEK: expected CHAPTER III — THE FOREST, GW15..GW22';
  end if;
  if tg_table_name='chapter_player_gameweek_history' then
    if new.gw_number is distinct from v_gw then
      raise exception 'FOREST_GW_NUMBER_MISMATCH';
    end if;
  end if;
  return new;
end;
$function$;

create or replace function public.forest_guard_assignment_identity()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $function$
begin
  if exists (select 1 from public.forest_challenge_entries e where e.assignment_id=old.id) then
    if new.chapter_key is distinct from old.chapter_key
       or new.gameweek_id is distinct from old.gameweek_id
       or new.challenge_id is distinct from old.challenge_id then
      raise exception 'FOREST_ASSIGNMENT_IMMUTABLE_AFTER_ENTRY';
    end if;
    if new.opens_at is distinct from old.opens_at or new.deadline_at is distinct from old.deadline_at then
      raise exception 'FOREST_ASSIGNMENT_WINDOW_IMMUTABLE_AFTER_ENTRY';
    end if;
  end if;
  if old.results_processed_at is not null
     and (new.results_processed_at is distinct from old.results_processed_at
       or new.results_payload is distinct from old.results_payload
       or new.results_recorded_by is distinct from old.results_recorded_by
       or new.results_idempotency_key is distinct from old.results_idempotency_key) then
    raise exception 'FOREST_CHALLENGE_RESULTS_IMMUTABLE';
  end if;
  return new;
end;
$function$;

create or replace function public.forest_guard_challenge_type()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $function$
begin
  if exists (select 1 from public.forest_challenge_assignments a where a.challenge_id=old.id)
     and (new.challenge_code is distinct from old.challenge_code
       or new.title is distinct from old.title
       or new.description is distinct from old.description
       or new.challenge_type is distinct from old.challenge_type
       or new.reward_medkits is distinct from old.reward_medkits
       or new.reward_antidotes is distinct from old.reward_antidotes
       or new.reward_achievement_points is distinct from old.reward_achievement_points
       or new.reward_competitive_win_points is distinct from old.reward_competitive_win_points) then
    raise exception 'FOREST_CHALLENGE_CONFIG_IMMUTABLE_AFTER_ASSIGNMENT';
  end if;
  return new;
end;
$function$;

create or replace function public.forest_validate_challenge_entry()
returns trigger
language plpgsql
set search_path = pg_catalog, public
as $function$
declare
  v_challenge_type text;
  v_current_infection text;
begin
  if tg_op='UPDATE' then
    if new.chapter_key is distinct from old.chapter_key
       or new.assignment_id is distinct from old.assignment_id
       or new.gameweek_id is distinct from old.gameweek_id
       or new.player_id is distinct from old.player_id
       or new.eligibility_status_at_entry is distinct from old.eligibility_status_at_entry
       or new.entered_at is distinct from old.entered_at then
      raise exception 'FOREST_ENTRY_IDENTITY_IMMUTABLE';
    end if;
    if old.result_recorded_at is not null
       and (new.entry_status is distinct from old.entry_status
         or new.achieved is distinct from old.achieved
         or new.competitive_win is distinct from old.competitive_win
         or new.result_recorded_at is distinct from old.result_recorded_at
         or new.result_recorded_by is distinct from old.result_recorded_by
         or new.result_notes is distinct from old.result_notes) then
      raise exception 'FOREST_CHALLENGE_ENTRY_RESULT_IMMUTABLE';
    end if;
    return new;
  end if;

  select c.challenge_type into v_challenge_type
    from public.forest_challenge_assignments a
    join public.forest_challenges c on c.id=a.challenge_id
   where a.id=new.assignment_id and a.gameweek_id=new.gameweek_id and a.chapter_key=new.chapter_key;
  if not found then raise exception 'FOREST_CHALLENGE_ASSIGNMENT_INVALID'; end if;
  select s.infection_status into v_current_infection
    from public.chapter_player_state s
   where s.chapter_key=new.chapter_key and s.player_id=new.player_id;
  if not found then raise exception 'FOREST_PLAYER_STATE_NOT_FOUND'; end if;
  if new.eligibility_status_at_entry <> v_current_infection then
    raise exception 'FOREST_ENTRY_STATUS_MISMATCH';
  end if;
  if v_challenge_type='INFECTED_ONLY' and v_current_infection not in ('INFECTED','MUTATED') then
    raise exception 'FOREST_CHALLENGE_INELIGIBLE';
  end if;
  return new;
end;
$function$;


create or replace function public.forest_reject_snapshot_mutation()
returns trigger
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
begin
  raise exception 'FOREST_SNAPSHOT_APPEND_ONLY: finalized gameweek history cannot be changed';
end;
$function$;

drop trigger if exists trg_forest_snapshot_append_only on public.chapter_player_gameweek_history;
create trigger trg_forest_snapshot_append_only
before update or delete on public.chapter_player_gameweek_history
for each row execute function public.forest_reject_snapshot_mutation();

-- Internal resource award helper. Inventory and immutable audit ledger move atomically.
create or replace function public.forest_award_resource(
  p_player_id bigint,
  p_resource_type text,
  p_quantity integer,
  p_source_type text,
  p_source_id bigint,
  p_gameweek_id bigint,
  p_idempotency_prefix text,
  p_actor_user_id uuid default null,
  p_actor_label text default 'SYSTEM'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_state public.chapter_player_state%rowtype;
  v_actual integer := 0;
  v_pending integer := 0;
  v_excess integer := 0;
  v_i integer;
begin
  if p_idempotency_prefix is null or length(trim(p_idempotency_prefix))=0 then
    raise exception 'FOREST_IDEMPOTENCY_PREFIX_REQUIRED';
  end if;
  if p_quantity is null or p_quantity <= 0 then
    raise exception 'FOREST_INVALID_RESOURCE_QUANTITY';
  end if;
  if p_resource_type not in ('MEDKIT','ANTIDOTE') then
    raise exception 'FOREST_INVALID_RESOURCE_TYPE';
  end if;
  if p_source_type not in ('H2H_STREAK','FOREST_CHALLENGE','ADMIN_CORRECTION','SYSTEM') then
    raise exception 'FOREST_INVALID_RESOURCE_SOURCE';
  end if;
  if p_resource_type='ANTIDOTE' and p_source_type <> 'FOREST_CHALLENGE' then
    raise exception 'FOREST_ANTIDOTE_CHALLENGE_ONLY';
  end if;
  if exists (select 1 from public.player_resource_transactions t
              where left(t.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':'
                and (t.player_id<>p_player_id or t.resource_type<>p_resource_type))
     or exists (select 1 from public.survival_points_ledger l
              where left(l.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':'
                and (l.player_id<>p_player_id or l.event_type<>'EXCESS_MEDKIT')) then
    raise exception 'FOREST_RESOURCE_IDEMPOTENCY_PREFIX_CONFLICT';
  end if;
  if exists (select 1 from public.player_resource_transactions t
              where left(t.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':')
     or exists (select 1 from public.survival_points_ledger l
              where left(l.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':') then
    return jsonb_build_object('resource_type',p_resource_type,'idempotent',true);
  end if;

  select * into v_state
    from public.chapter_player_state
   where chapter_key = 'CHAPTER_III_FOREST' and player_id = p_player_id
   for update;
  if not found then raise exception 'FOREST_PLAYER_STATE_NOT_FOUND'; end if;

  if p_resource_type = 'MEDKIT' then
    v_actual := least(p_quantity, 2 - v_state.medkits);
    v_excess := p_quantity - v_actual;
    if v_actual > 0 then
      update public.chapter_player_state
         set medkits = medkits + v_actual, updated_at = now()
       where chapter_key = 'CHAPTER_III_FOREST' and player_id = p_player_id;
      insert into public.player_resource_transactions(
        chapter_key,player_id,gameweek_id,resource_type,transaction_type,
        inventory_bucket,quantity,inventory_direction,source_type,source_id,
        reason,idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'MEDKIT','EARNED',
        'ACTUAL',v_actual,'INCREASE',p_source_type,p_source_id,
        'Medkit reward',p_idempotency_prefix || ':medkit:actual',p_actor_user_id,p_actor_label,
        jsonb_build_object('requested',p_quantity,'accepted',v_actual)
      ) on conflict (idempotency_key) do nothing;
    end if;
    if v_excess > 0 then
      for v_i in 1..v_excess loop
        insert into public.survival_points_ledger(
          chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
          idempotency_key,actor_user_id,actor_label,metadata
        ) values (
          'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'EXCESS_MEDKIT',4,
          p_source_type,p_source_id,p_idempotency_prefix || ':medkit:excess:' || v_i,
          p_actor_user_id,p_actor_label,jsonb_build_object('reason','Medkit inventory full')
        ) on conflict (idempotency_key) do nothing;
      end loop;
    end if;
  else
    v_actual := least(p_quantity, 1 - v_state.antidotes);
    v_pending := p_quantity - v_actual;
    update public.chapter_player_state
       set antidotes = antidotes + v_actual,
           pending_antidotes = pending_antidotes + v_pending,
           updated_at = now()
     where chapter_key = 'CHAPTER_III_FOREST' and player_id = p_player_id;
    if v_actual > 0 then
      insert into public.player_resource_transactions(
        chapter_key,player_id,gameweek_id,resource_type,transaction_type,
        inventory_bucket,quantity,inventory_direction,source_type,source_id,
        reason,idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','EARNED',
        'ACTUAL',v_actual,'INCREASE',p_source_type,p_source_id,
        'Antidote reward',p_idempotency_prefix || ':antidote:actual',p_actor_user_id,p_actor_label,
        jsonb_build_object('requested',p_quantity,'accepted',v_actual)
      ) on conflict (idempotency_key) do nothing;
    end if;
    if v_pending > 0 then
      insert into public.player_resource_transactions(
        chapter_key,player_id,gameweek_id,resource_type,transaction_type,
        inventory_bucket,quantity,inventory_direction,source_type,source_id,
        reason,idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','PENDING_EARNED',
        'PENDING',v_pending,'INCREASE',p_source_type,p_source_id,
        'Pending Antidote reward',p_idempotency_prefix || ':antidote:pending',p_actor_user_id,p_actor_label,
        jsonb_build_object('requested',p_quantity,'queued',v_pending)
      ) on conflict (idempotency_key) do nothing;
    end if;
  end if;

  return jsonb_build_object('resource_type',p_resource_type,'actual_added',v_actual,
                            'pending_added',v_pending,'excess_converted',v_excess,
                            'excess_points',v_excess * 4);
end;
$function$;

-- Initialize the immutable 14-player cohort. This does not create gameweeks or fixtures.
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

-- Apply one player's H2H outcome, including Hearts, CRITICAL progress, infection,
-- win-streak Medkits, and Survival Points. Called only by forest_confirm_h2h_results.
create or replace function public.forest_apply_h2h_player(
  p_gameweek_id bigint,
  p_match_id bigint,
  p_player_id bigint,
  p_outcome text,
  p_actor_user_id uuid,
  p_actor_label text
) returns void
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_state public.chapter_player_state%rowtype;
  v_hearts integer;
  v_survival_status text;
  v_critical_wins integer;
  v_streak integer;
  v_losses integer;
  v_infection text;
begin
  select * into v_state from public.chapter_player_state
   where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id for update;
  if not found then raise exception 'FOREST_PLAYER_STATE_NOT_FOUND'; end if;

  v_hearts := v_state.hearts;
  v_survival_status := v_state.survival_status;
  v_critical_wins := v_state.critical_h2h_wins;
  v_streak := v_state.win_streak_wins;
  v_losses := v_state.consecutive_losses;
  v_infection := v_state.infection_status;

  if p_outcome = 'WIN' then
    v_hearts := least(3,v_hearts+1);
    if v_survival_status = 'CRITICAL' then
      v_critical_wins := least(3,v_critical_wins+1);
    end if;
    v_streak := v_streak+1;
    v_losses := 0;
  elsif p_outcome = 'LOSS' then
    v_hearts := greatest(0,v_hearts-1);
    v_streak := 0;
    if v_infection = 'INFECTED' then
      if v_losses >= 1 then
        v_infection := 'MUTATED';
        v_losses := 0;
      else
        v_losses := 1;
      end if;
    else
      v_losses := 0;
    end if;
  elsif p_outcome = 'DRAW' then
    -- A draw pauses both streaks; it does not reset either one.
    null;
  else
    raise exception 'FOREST_INVALID_H2H_OUTCOME';
  end if;

  if v_survival_status = 'STABLE' and v_hearts = 0 then
    v_survival_status := 'CRITICAL';
    v_critical_wins := 0;
  end if;

  update public.chapter_player_state
     set hearts=v_hearts,
         survival_status=v_survival_status,
         infection_status=v_infection,
         critical_h2h_wins=v_critical_wins,
         win_streak_wins=v_streak,
         consecutive_losses=v_losses,
         updated_at=now()
   where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;

  if p_outcome = 'WIN' then
    insert into public.survival_points_ledger(
      chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
      idempotency_key,actor_user_id,actor_label,metadata
    ) values (
      'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'H2H_WIN',3,'matches',p_match_id,
      'forest:h2h:'||p_gameweek_id||':'||p_match_id||':'||p_player_id||':win',
      p_actor_user_id,p_actor_label,'{}'::jsonb
    ) on conflict (idempotency_key) do nothing;
    if v_streak = 2 then
      perform public.forest_award_resource(p_player_id,'MEDKIT',1,'H2H_STREAK',p_match_id,
        p_gameweek_id,'forest:h2h:'||p_gameweek_id||':'||p_match_id||':'||p_player_id||':streak2',
        p_actor_user_id,p_actor_label);
    elsif v_streak = 3 then
      perform public.forest_award_resource(p_player_id,'MEDKIT',1,'H2H_STREAK',p_match_id,
        p_gameweek_id,'forest:h2h:'||p_gameweek_id||':'||p_match_id||':'||p_player_id||':streak3',
        p_actor_user_id,p_actor_label);
    end if;
  elsif p_outcome = 'DRAW' then
    insert into public.survival_points_ledger(
      chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
      idempotency_key,actor_user_id,actor_label,metadata
    ) values (
      'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'H2H_DRAW',1,'matches',p_match_id,
      'forest:h2h:'||p_gameweek_id||':'||p_match_id||':'||p_player_id||':draw',
      p_actor_user_id,p_actor_label,'{}'::jsonb
    ) on conflict (idempotency_key) do nothing;
  end if;
end;
$function$;

-- Confirm all seven Chapter III H2H matches in one atomic operation. Draws are valid.
create or replace function public.forest_confirm_h2h_results(
  p_gameweek_id bigint,
  p_results jsonb,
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
  v_match record;
  v_count integer;
  v_distinct integer;
  v_players integer;
  v_done integer := 0;
  v_key text;
  v_payload jsonb;
begin
  select * into v_gw from public.gameweeks where id=p_gameweek_id for update;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22 or v_gw.status <> 'COMPLETED' then
    raise exception 'FOREST_INVALID_GAMEWEEK';
  end if;
  if jsonb_typeof(p_results) is distinct from 'array' or jsonb_array_length(p_results) <> 7 then
    raise exception 'FOREST_H2H_EXPECTED_SEVEN_RESULTS';
  end if;

  v_key := 'forest-gameweek:'||p_gameweek_id;
  insert into public.chapter_gameweek_finalizations(chapter_key,gameweek_id,idempotency_key)
  values ('CHAPTER_III_FOREST',p_gameweek_id,v_key)
  on conflict (gameweek_id) do nothing;
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=p_gameweek_id for update;

  select jsonb_agg(jsonb_build_object('match_id',x.match_id,'points_a',x.points_a,'points_b',x.points_b)
                   order by x.match_id)
    into v_payload
    from jsonb_to_recordset(p_results) as x(match_id bigint,points_a integer,points_b integer);
  if v_final.h2h_confirmed_at is not null then
    if v_final.metadata->'h2h_results' = v_payload then
      return jsonb_build_object('confirmed',true,'idempotent',true,'gameweek_id',p_gameweek_id);
    end if;
    raise exception 'FOREST_H2H_ALREADY_CONFIRMED_WITH_DIFFERENT_RESULTS';
  end if;
  if v_final.status <> 'OPEN' then raise exception 'FOREST_TREATMENT_ALREADY_CLOSED'; end if;

  select count(*) into v_count from public.matches where gameweek_id=p_gameweek_id;
  if v_count <> 7 then raise exception 'FOREST_H2H_FIXTURE_COUNT_INVALID'; end if;
  select count(distinct x.match_id) into v_distinct
    from jsonb_to_recordset(p_results) as x(match_id bigint,points_a integer,points_b integer);
  if v_distinct <> 7 then raise exception 'FOREST_H2H_DUPLICATE_MATCH_RESULT'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_results) as x(match_id bigint,points_a integer,points_b integer)
    where x.match_id is null or x.points_a is null or x.points_b is null
       or x.points_a < 0 or x.points_b < 0
  ) then raise exception 'FOREST_H2H_INVALID_POINTS'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_results) as x(match_id bigint,points_a integer,points_b integer)
    left join public.matches m on m.id=x.match_id and m.gameweek_id=p_gameweek_id
    where m.id is null or m.status <> 'PENDING'
  ) then raise exception 'FOREST_H2H_MATCH_NOT_PENDING_OR_NOT_FOUND'; end if;
  select count(*) into v_players from (
    select player_a_id as player_id from public.matches where gameweek_id=p_gameweek_id
    union all
    select player_b_id as player_id from public.matches where gameweek_id=p_gameweek_id
  ) q;
  if v_players <> 14 or (select count(distinct player_id) from (
    select player_a_id as player_id from public.matches where gameweek_id=p_gameweek_id
    union all select player_b_id from public.matches where gameweek_id=p_gameweek_id
  ) z) <> 14 then raise exception 'FOREST_H2H_EXPECTED_FOURTEEN_UNIQUE_PLAYERS'; end if;
  if (select count(*) from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST') <> 14 then
    raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES';
  end if;
  if exists (
    select 1 from (
      select player_a_id as player_id from public.matches where gameweek_id=p_gameweek_id
      union all select player_b_id from public.matches where gameweek_id=p_gameweek_id
    ) m left join public.chapter_player_state s
      on s.chapter_key='CHAPTER_III_FOREST' and s.player_id=m.player_id
    where s.player_id is null
  ) then raise exception 'FOREST_H2H_FIXTURE_PLAYER_WITHOUT_STATE'; end if;

  for v_match in
    select m.id,m.player_a_id,m.player_b_id,x.points_a,x.points_b
      from jsonb_to_recordset(p_results) as x(match_id bigint,points_a integer,points_b integer)
      join public.matches m on m.id=x.match_id and m.gameweek_id=p_gameweek_id
     order by m.id
  loop
    update public.matches
       set points_a=v_match.points_a,
           points_b=v_match.points_b,
           winner_id=case when v_match.points_a>v_match.points_b then v_match.player_a_id
                          when v_match.points_b>v_match.points_a then v_match.player_b_id else null end,
           status='COMPLETED',winner_method='FOREST_H2H',
           tiebreak=jsonb_build_object('chapter','CHAPTER III — THE FOREST','draw',v_match.points_a=v_match.points_b)
     where id=v_match.id;

    if v_match.points_a > v_match.points_b then
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_a_id,'WIN',p_actor_user_id,p_actor_label);
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_b_id,'LOSS',p_actor_user_id,p_actor_label);
    elsif v_match.points_b > v_match.points_a then
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_a_id,'LOSS',p_actor_user_id,p_actor_label);
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_b_id,'WIN',p_actor_user_id,p_actor_label);
    else
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_a_id,'DRAW',p_actor_user_id,p_actor_label);
      perform public.forest_apply_h2h_player(p_gameweek_id,v_match.id,v_match.player_b_id,'DRAW',p_actor_user_id,p_actor_label);
    end if;
    v_done := v_done+1;
  end loop;

  update public.chapter_gameweek_finalizations
     set h2h_confirmed_at=now(),
         metadata=metadata || jsonb_build_object('h2h_results',v_payload,
           'h2h_actor',p_actor_label,'h2h_result_count',v_done),
         updated_at=now()
   where gameweek_id=p_gameweek_id;

  return jsonb_build_object('confirmed',true,'idempotent',false,'gameweek_id',p_gameweek_id,
                            'matches_processed',v_done);
end;
$function$;

-- Admin-only resource use during the post-GW treatment window.
create or replace function public.forest_administer_resource(
  p_gameweek_id bigint,
  p_player_id bigint,
  p_resource_type text,
  p_use_case text,
  p_quantity integer,
  p_idempotency_key text,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_state public.chapter_player_state%rowtype;
  v_used integer;
  v_required integer;
  v_existing_transaction public.player_resource_transactions%rowtype;
begin
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=p_gameweek_id for update;
  if not found or v_final.status <> 'OPEN' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_TREATMENT_WINDOW_NOT_OPEN';
  end if;
  if not exists (select 1 from public.gameweeks g where g.id=p_gameweek_id
                  and g.chapter='CHAPTER III — THE FOREST' and g.status='COMPLETED') then
    raise exception 'FOREST_GAMEWEEK_NOT_COMPLETED';
  end if;
  if exists (
    select 1 from public.forest_challenge_assignments a
     where a.gameweek_id=p_gameweek_id and a.results_processed_at is null
  ) then raise exception 'FOREST_CHALLENGE_RESULTS_NOT_PROCESSED'; end if;
  select * into v_state from public.chapter_player_state
   where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id for update;
  if not found then raise exception 'FOREST_PLAYER_STATE_NOT_FOUND'; end if;

  select * into v_existing_transaction from public.player_resource_transactions
   where idempotency_key=p_idempotency_key;
  if found then
    if v_existing_transaction.player_id=p_player_id
       and v_existing_transaction.resource_type=p_resource_type
       and v_existing_transaction.transaction_type='USED'
       and v_existing_transaction.reason=p_use_case
       and (p_resource_type='ANTIDOTE'
         or v_existing_transaction.metadata->>'requested_quantity'=p_quantity::text) then
      return jsonb_build_object('applied',true,'idempotent',true,'player_id',p_player_id);
    end if;
    raise exception 'FOREST_RESOURCE_IDEMPOTENCY_KEY_CONFLICT';
  end if;

  if p_idempotency_key is null or length(trim(p_idempotency_key))=0 then
    raise exception 'FOREST_IDEMPOTENCY_KEY_REQUIRED';
  end if;
  if p_quantity is null or p_quantity <= 0 then raise exception 'FOREST_INVALID_RESOURCE_QUANTITY'; end if;
  if p_resource_type='MEDKIT' then
    if v_state.medkits < 1 then raise exception 'FOREST_NOT_ENOUGH_MEDKITS'; end if;
    if p_use_case='HEART_RECOVERY' then
      if p_quantity not between 1 and 2 then raise exception 'FOREST_INVALID_HEART_RECOVERY_QUANTITY'; end if;
      v_used := least(p_quantity,3-v_state.hearts);
      if v_used <= 0 then raise exception 'FOREST_HEARTS_ALREADY_FULL'; end if;
      if v_state.medkits < v_used then raise exception 'FOREST_NOT_ENOUGH_MEDKITS'; end if;
      update public.chapter_player_state set hearts=hearts+v_used,medkits=medkits-v_used,updated_at=now()
       where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
    elsif p_use_case='CURE_INFECTION' then
      if v_state.infection_status='INFECTED' then v_required:=1;
      elsif v_state.infection_status='MUTATED' then v_required:=2;
      else raise exception 'FOREST_PLAYER_ALREADY_CLEAN'; end if;
      if p_quantity <> v_required or v_state.medkits < v_required then
        raise exception 'FOREST_CURE_MEDKIT_REQUIREMENT_NOT_MET';
      end if;
      v_used:=v_required;
      update public.chapter_player_state set infection_status='CLEAN',medkits=medkits-v_used,
        consecutive_losses=0,updated_at=now()
       where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
    elsif p_use_case='EXIT_CRITICAL' then
      if v_state.survival_status <> 'CRITICAL' or v_state.critical_h2h_wins < 3 then
        raise exception 'FOREST_CRITICAL_EXIT_NOT_ELIGIBLE';
      end if;
      if p_quantity <> 1 then raise exception 'FOREST_CRITICAL_EXIT_REQUIRES_ONE_MEDKIT'; end if;
      v_used:=1;
      update public.chapter_player_state set survival_status='STABLE',
        hearts=case when hearts<3 then hearts+1 else hearts end,
        critical_h2h_wins=0,medkits=medkits-1,updated_at=now()
       where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
    else
      raise exception 'FOREST_INVALID_MEDKIT_USE_CASE';
    end if;

    insert into public.player_resource_transactions(
      chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,
      quantity,inventory_direction,source_type,reason,idempotency_key,actor_user_id,actor_label,metadata
    ) values (
      'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'MEDKIT','USED','ACTUAL',v_used,'DECREASE',
      'SYSTEM',p_use_case,p_idempotency_key,p_actor_user_id,p_actor_label,
      jsonb_build_object('requested_quantity',p_quantity,'use_case',p_use_case)
    );
  elsif p_resource_type='ANTIDOTE' then
    if p_use_case <> 'CURE_MUTATED' or v_state.infection_status <> 'MUTATED' then
      raise exception 'FOREST_ANTIDOTE_ONLY_CURES_MUTATED';
    end if;
    if p_quantity <> 1 or v_state.antidotes < 1 then raise exception 'FOREST_NOT_ENOUGH_ANTIDOTES'; end if;
    v_used:=1;
    update public.chapter_player_state set infection_status='CLEAN',antidotes=0,
      consecutive_losses=0,updated_at=now()
     where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
    insert into public.player_resource_transactions(
      chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,
      quantity,inventory_direction,source_type,reason,idempotency_key,actor_user_id,actor_label,metadata
    ) values (
      'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','USED','ACTUAL',1,'DECREASE',
      'SYSTEM','CURE_MUTATED',p_idempotency_key,p_actor_user_id,p_actor_label,'{}'::jsonb
    );
    if v_state.pending_antidotes > 0 then
      update public.chapter_player_state set antidotes=1,pending_antidotes=pending_antidotes-1,updated_at=now()
       where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
      insert into public.player_resource_transactions(
        chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,
        quantity,inventory_direction,source_type,reason,idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','PENDING_PROMOTED','PENDING',1,'DECREASE',
        'SYSTEM','Promote next pending Antidote',p_idempotency_key||':pending-promoted',p_actor_user_id,p_actor_label,
        jsonb_build_object('triggered_by',p_idempotency_key)
      );
      insert into public.player_resource_transactions(
        chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,
        quantity,inventory_direction,source_type,reason,idempotency_key,related_transaction_id,
        actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','EARNED','ACTUAL',1,'INCREASE',
        'SYSTEM','Promoted from pending queue',p_idempotency_key||':actual-promoted',
        (select id from public.player_resource_transactions where idempotency_key=p_idempotency_key||':pending-promoted'),
        p_actor_user_id,p_actor_label,jsonb_build_object('triggered_by',p_idempotency_key)
      );
    end if;
  else
    raise exception 'FOREST_INVALID_RESOURCE_TYPE';
  end if;

  return jsonb_build_object('applied',true,'idempotent',false,'player_id',p_player_id,
                            'resource_type',p_resource_type,'quantity_used',v_used,
                            'use_case',p_use_case);
end;
$function$;

-- Record all entrants' challenge results atomically. Every achiever gets +2;
-- the single competitive winner gets +3 and the physical challenge reward.
create or replace function public.forest_process_challenge_results(
  p_assignment_id bigint,
  p_results jsonb,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN',
  p_idempotency_key text default null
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
  select * into v_assignment from public.forest_challenge_assignments
   where id=p_assignment_id for update;
  if not found then raise exception 'FOREST_ASSIGNMENT_NOT_FOUND'; end if;
  select * into v_challenge from public.forest_challenges where id=v_assignment.challenge_id;
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=v_assignment.gameweek_id for update;
  if not found or v_final.status <> 'OPEN' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_CHALLENGE_PROCESSING_WINDOW_NOT_OPEN';
  end if;
  if not exists (select 1 from public.gameweeks g where g.id=v_assignment.gameweek_id
                  and g.chapter='CHAPTER III — THE FOREST' and g.status='COMPLETED') then
    raise exception 'FOREST_GAMEWEEK_NOT_COMPLETED';
  end if;
  if jsonb_typeof(p_results) is distinct from 'array' then raise exception 'FOREST_CHALLENGE_RESULTS_EXPECTED_ARRAY'; end if;
  if p_idempotency_key is not null and length(trim(p_idempotency_key))=0 then
    raise exception 'FOREST_IDEMPOTENCY_KEY_INVALID';
  end if;
  v_key:=coalesce(p_idempotency_key,'forest:challenge:'||p_assignment_id||':results');
  if v_assignment.results_processed_at is not null then
    if v_assignment.results_payload=p_results then
      return jsonb_build_object('processed',true,'idempotent',true,'assignment_id',p_assignment_id);
    end if;
    raise exception 'FOREST_CHALLENGE_ALREADY_PROCESSED_WITH_DIFFERENT_RESULTS';
  end if;

  select count(*) into v_count from public.forest_challenge_entries where assignment_id=p_assignment_id;
  if jsonb_array_length(p_results) <> v_count then
    raise exception 'FOREST_CHALLENGE_RESULT_COUNT_MISMATCH';
  end if;
  select count(*) into v_winners from jsonb_to_recordset(p_results)
    as x(entry_id bigint,achieved boolean,competitive_win boolean)
   where competitive_win is true;
  if v_winners > 1 then raise exception 'FOREST_CHALLENGE_MULTIPLE_COMPETITIVE_WINNERS'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_results)
      as x(entry_id bigint,achieved boolean,competitive_win boolean)
    where entry_id is null or achieved is null or competitive_win is null
       or (competitive_win and not achieved)
  ) then raise exception 'FOREST_CHALLENGE_INVALID_RESULT'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_results)
      as x(entry_id bigint,achieved boolean,competitive_win boolean)
    group by entry_id having count(*)>1
  ) then raise exception 'FOREST_CHALLENGE_DUPLICATE_ENTRY_RESULT'; end if;
  if exists (
    select 1 from jsonb_to_recordset(p_results)
      as x(entry_id bigint,achieved boolean,competitive_win boolean)
    left join public.forest_challenge_entries e
      on e.id=x.entry_id and e.assignment_id=p_assignment_id
    where e.id is null
  ) then raise exception 'FOREST_CHALLENGE_ENTRY_NOT_FOUND'; end if;

  for v_item in
    select e.id,e.player_id,x.achieved,x.competitive_win
      from jsonb_to_recordset(p_results)
        as x(entry_id bigint,achieved boolean,competitive_win boolean)
      join public.forest_challenge_entries e on e.id=x.entry_id
     order by e.id
  loop
    update public.forest_challenge_entries
       set entry_status=case when v_item.achieved then 'ACHIEVED' else 'FAILED' end,
           achieved=v_item.achieved,competitive_win=v_item.competitive_win,
           result_recorded_at=now(),result_recorded_by=p_actor_user_id,
           result_notes=null,updated_at=now()
     where id=v_item.id;

    if v_item.achieved then
      insert into public.survival_points_ledger(
        chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
        idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_ACHIEVEMENT',2,
        'forest_challenge_entries',v_item.id,
        'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':achievement',
        p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id)
      ) on conflict (idempotency_key) do nothing;
    end if;
    if v_item.competitive_win then
      insert into public.survival_points_ledger(
        chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
        idempotency_key,actor_user_id,actor_label,metadata
      ) values (
        'CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_COMPETITIVE_WIN',3,
        'forest_challenge_entries',v_item.id,
        'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':competitive-win',
        p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id)
      ) on conflict (idempotency_key) do nothing;
      if v_challenge.reward_medkits > 0 then
        v_resource_result:=public.forest_award_resource(v_item.player_id,'MEDKIT',v_challenge.reward_medkits,
          'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
          'forest:challenge:'||p_assignment_id||':winner:'||v_item.player_id||':medkit',
          p_actor_user_id,p_actor_label);
      end if;
      if v_challenge.reward_antidotes > 0 then
        v_resource_result:=public.forest_award_resource(v_item.player_id,'ANTIDOTE',v_challenge.reward_antidotes,
          'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
          'forest:challenge:'||p_assignment_id||':winner:'||v_item.player_id||':antidote',
          p_actor_user_id,p_actor_label);
      end if;
    end if;
    v_processed:=v_processed+1;
  end loop;

  update public.forest_challenge_assignments
     set results_processed_at=now(),results_payload=p_results,
         results_recorded_by=p_actor_user_id,results_idempotency_key=v_key
   where id=p_assignment_id;

  return jsonb_build_object('processed',true,'idempotent',false,
                            'assignment_id',p_assignment_id,'entries_processed',v_processed,
                            'competitive_winners',v_winners);
end;
$function$;

-- Close treatment only after H2H and any assigned challenge results are complete.
create or replace function public.forest_close_treatment_window(
  p_gameweek_id bigint,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_final public.chapter_gameweek_finalizations%rowtype;
begin
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=p_gameweek_id for update;
  if not found then raise exception 'FOREST_FINALIZATION_NOT_FOUND'; end if;
  if v_final.status='TREATMENT_CLOSED' or v_final.status='SNAPSHOTTED' then
    return jsonb_build_object('closed',true,'idempotent',true,'gameweek_id',p_gameweek_id);
  end if;
  if v_final.status <> 'OPEN' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_CANNOT_CLOSE_TREATMENT_BEFORE_H2H';
  end if;
  if exists (select 1 from public.forest_challenge_assignments a
              where a.gameweek_id=p_gameweek_id and a.results_processed_at is null) then
    raise exception 'FOREST_CHALLENGE_RESULTS_NOT_PROCESSED';
  end if;
  update public.chapter_gameweek_finalizations
     set status='TREATMENT_CLOSED',treatment_closed_at=now(),closed_by=p_actor_user_id,
         metadata=metadata||jsonb_build_object('treatment_closed_by',p_actor_label),updated_at=now()
   where gameweek_id=p_gameweek_id;
  return jsonb_build_object('closed',true,'idempotent',false,'gameweek_id',p_gameweek_id);
end;
$function$;

-- Create exactly one immutable end-of-GW snapshot for each of the 14 players.
create or replace function public.forest_finalize_gameweek_snapshot(
  p_gameweek_id bigint,
  p_actor_user_id uuid default null,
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
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=p_gameweek_id for update;
  if not found then raise exception 'FOREST_FINALIZATION_NOT_FOUND'; end if;
  if v_final.status='SNAPSHOTTED' then
    select count(*) into v_rows from public.chapter_player_gameweek_history where gameweek_id=p_gameweek_id;
    if v_rows=14 then return jsonb_build_object('finalized',true,'idempotent',true,'gameweek_id',p_gameweek_id,'players',14); end if;
    raise exception 'FOREST_SNAPSHOT_MARKED_BUT_INCOMPLETE';
  end if;
  if v_final.status <> 'TREATMENT_CLOSED' or v_final.h2h_confirmed_at is null then
    raise exception 'FOREST_TREATMENT_NOT_CLOSED';
  end if;
  select * into v_gw from public.gameweeks where id=p_gameweek_id;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22 or v_gw.status <> 'COMPLETED' then raise exception 'FOREST_INVALID_GAMEWEEK'; end if;
  select count(*) into v_states from public.chapter_player_state where chapter_key='CHAPTER_III_FOREST';
  if v_states <> 14 then raise exception 'FOREST_EXPECTED_FOURTEEN_PLAYER_STATES'; end if;
  if exists (select 1 from public.forest_challenge_assignments a
              where a.gameweek_id=p_gameweek_id and a.results_processed_at is null) then
    raise exception 'FOREST_CHALLENGE_RESULTS_NOT_PROCESSED';
  end if;

  insert into public.chapter_player_gameweek_history(
    chapter_key,player_id,gameweek_id,gw_number,survival_status,infection_status,
    entered_infected,hearts,medkits,antidotes,pending_antidotes,critical_h2h_wins,
    win_streak_wins,consecutive_losses,survival_points_total,snapshot_at
  )
  select s.chapter_key,s.player_id,p_gameweek_id,v_gw.gw_number,s.survival_status,s.infection_status,
         s.entered_infected,s.hearts,s.medkits,s.antidotes,s.pending_antidotes,
         s.critical_h2h_wins,s.win_streak_wins,s.consecutive_losses,
         greatest(0,coalesce((select sum(l.points) from public.survival_points_ledger l
                    where l.chapter_key=s.chapter_key and l.player_id=s.player_id),0)),now()
    from public.chapter_player_state s
   where s.chapter_key='CHAPTER_III_FOREST'
   order by s.player_id;

  get diagnostics v_rows = row_count;
  if v_rows <> 14 then raise exception 'FOREST_SNAPSHOT_INSERT_COUNT_INVALID'; end if;

  update public.chapter_gameweek_finalizations
     set status='SNAPSHOTTED',snapshot_at=now(),finalized_by=p_actor_user_id,
         metadata=metadata||jsonb_build_object('snapshot_player_count',v_rows,
           'snapshot_finalized_by',p_actor_label),updated_at=now()
   where gameweek_id=p_gameweek_id;
  return jsonb_build_object('finalized',true,'idempotent',false,'gameweek_id',p_gameweek_id,'players',v_rows);
end;
$function$;

-- Explicit, auditable inventory correction. Corrections never trigger reward conversion.
create or replace function public.forest_record_resource_correction(
  p_player_id bigint,
  p_resource_type text,
  p_inventory_bucket text,
  p_direction text,
  p_quantity integer,
  p_reason text,
  p_idempotency_key text,
  p_gameweek_id bigint default null,
  p_actor_user_id uuid default null,
  p_actor_label text default 'ADMIN'
) returns jsonb
language plpgsql
security invoker
set search_path = pg_catalog, public
as $function$
declare
  v_state public.chapter_player_state%rowtype;
  v_current integer;
  v_next integer;
begin
  if p_idempotency_key is null or length(trim(p_idempotency_key))=0
     or p_reason is null or length(trim(p_reason))=0 then
    raise exception 'FOREST_CORRECTION_REASON_AND_IDEMPOTENCY_REQUIRED';
  end if;
  if p_quantity is null or p_quantity<=0 then raise exception 'FOREST_INVALID_RESOURCE_QUANTITY'; end if;
  if p_resource_type is null or p_inventory_bucket is null or p_direction is null
     or p_resource_type not in ('MEDKIT','ANTIDOTE')
     or p_inventory_bucket not in ('ACTUAL','PENDING')
     or p_direction not in ('INCREASE','DECREASE') then
    raise exception 'FOREST_INVALID_CORRECTION_ARGUMENTS';
  end if;
  if p_resource_type='MEDKIT' and p_inventory_bucket<>'ACTUAL' then
    raise exception 'FOREST_MEDKIT_HAS_NO_PENDING_BUCKET';
  end if;
  if exists(select 1 from public.player_resource_transactions t where t.idempotency_key=p_idempotency_key) then
    if exists(select 1 from public.player_resource_transactions t
      where t.idempotency_key=p_idempotency_key and t.player_id=p_player_id
        and t.resource_type=p_resource_type and t.inventory_bucket=p_inventory_bucket
        and t.inventory_direction=p_direction and t.quantity=p_quantity and t.reason=p_reason
        and t.gameweek_id is not distinct from p_gameweek_id) then
      return jsonb_build_object('corrected',true,'idempotent',true,'player_id',p_player_id);
    end if;
    raise exception 'FOREST_CORRECTION_IDEMPOTENCY_KEY_CONFLICT';
  end if;
  if p_gameweek_id is not null and exists(
    select 1 from public.chapter_gameweek_finalizations f
     where f.gameweek_id=p_gameweek_id and f.status<>'OPEN'
  ) then raise exception 'FOREST_CORRECTION_WINDOW_CLOSED'; end if;

  select * into v_state from public.chapter_player_state
   where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id for update;
  if not found then raise exception 'FOREST_PLAYER_STATE_NOT_FOUND'; end if;
  if p_resource_type='MEDKIT' then v_current:=v_state.medkits;
  elsif p_inventory_bucket='ACTUAL' then v_current:=v_state.antidotes;
  else v_current:=v_state.pending_antidotes;
  end if;
  if p_direction='INCREASE' then v_next:=v_current+p_quantity;
  else v_next:=v_current-p_quantity; end if;
  if v_next<0 then raise exception 'FOREST_CORRECTION_WOULD_MAKE_INVENTORY_NEGATIVE'; end if;
  if p_resource_type='MEDKIT' and v_next>2 then raise exception 'FOREST_MEDKIT_INVENTORY_CAP_EXCEEDED'; end if;
  if p_resource_type='ANTIDOTE' and p_inventory_bucket='ACTUAL' and v_next>1 then
    raise exception 'FOREST_ANTIDOTE_ACTUAL_CAP_EXCEEDED_USE_PENDING_BUCKET';
  end if;

  if p_resource_type='MEDKIT' then
    update public.chapter_player_state set medkits=v_next,updated_at=now()
     where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
  elsif p_inventory_bucket='ACTUAL' then
    update public.chapter_player_state set antidotes=v_next,updated_at=now()
     where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
  else
    update public.chapter_player_state set pending_antidotes=v_next,updated_at=now()
     where chapter_key='CHAPTER_III_FOREST' and player_id=p_player_id;
  end if;

  insert into public.player_resource_transactions(
    chapter_key,player_id,gameweek_id,resource_type,transaction_type,inventory_bucket,
    quantity,inventory_direction,source_type,reason,idempotency_key,actor_user_id,actor_label,metadata
  ) values (
    'CHAPTER_III_FOREST',p_player_id,p_gameweek_id,p_resource_type,'CORRECTION',p_inventory_bucket,
    p_quantity,p_direction,'ADMIN_CORRECTION',p_reason,p_idempotency_key,p_actor_user_id,p_actor_label,
    jsonb_build_object('previous_quantity',v_current,'new_quantity',v_next)
  );
  return jsonb_build_object('corrected',true,'idempotent',false,'player_id',p_player_id,
    'resource_type',p_resource_type,'inventory_bucket',p_inventory_bucket,
    'direction',p_direction,'quantity',p_quantity,'new_quantity',v_next);
end;
$function$;

-- Privileged RPCs are callable only by the server-side service_role.
revoke all on function public.forest_reject_snapshot_mutation() from public, anon, authenticated;
revoke all on function public.forest_record_resource_correction(bigint,text,text,text,integer,text,text,bigint,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_award_resource(bigint,text,integer,text,bigint,bigint,text,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_initialize_chapter_iii(jsonb,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_apply_h2h_player(bigint,bigint,bigint,text,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_confirm_h2h_results(bigint,jsonb,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_administer_resource(bigint,bigint,text,text,integer,text,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_process_challenge_results(bigint,jsonb,uuid,text,text) from public, anon, authenticated;
revoke all on function public.forest_close_treatment_window(bigint,uuid,text) from public, anon, authenticated;
revoke all on function public.forest_finalize_gameweek_snapshot(bigint,uuid,text) from public, anon, authenticated;

grant execute on function public.forest_record_resource_correction(bigint,text,text,text,integer,text,text,bigint,uuid,text) to service_role;
grant execute on function public.forest_award_resource(bigint,text,integer,text,bigint,bigint,text,uuid,text) to service_role;
grant execute on function public.forest_initialize_chapter_iii(jsonb,uuid,text) to service_role;
grant execute on function public.forest_apply_h2h_player(bigint,bigint,bigint,text,uuid,text) to service_role;
grant execute on function public.forest_confirm_h2h_results(bigint,jsonb,uuid,text) to service_role;
grant execute on function public.forest_administer_resource(bigint,bigint,text,text,integer,text,uuid,text) to service_role;
grant execute on function public.forest_process_challenge_results(bigint,jsonb,uuid,text,text) to service_role;
grant execute on function public.forest_close_treatment_window(bigint,uuid,text) to service_role;
grant execute on function public.forest_finalize_gameweek_snapshot(bigint,uuid,text) to service_role;

commit;