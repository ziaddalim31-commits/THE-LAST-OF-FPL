-- STAGE 4C: Harden forest_confirm_h2h_results idempotency
-- TEST ONLY — do not apply to Production without approval.
--
-- Changes:
--   1. Add optional p_idempotency_key parameter (defaults to null → deterministic key).
--   2. Store client-provided key in chapter_gameweek_finalizations.idempotency_key
--      when supplied; otherwise fall back to 'forest-gameweek:'||gameweek_id.
--   3. Add pg_advisory_xact_lock for extra concurrency safety on top of
--      existing FOR UPDATE locks.
--   4. Add idempotency check on the key itself: if a prior transaction stored
--      the same key with a different payload, raise FOREST_H2H_IDEMPOTENCY_KEY_CONFLICT.
--
-- No table structure changes. No data migration. Backward compatible:
--   existing callers that omit p_idempotency_key continue to work.

-- Drop old 4-argument signature to prevent PostgREST overload ambiguity.
DROP FUNCTION IF EXISTS public.forest_confirm_h2h_results(bigint, jsonb, uuid, text);

create or replace function public.forest_confirm_h2h_results(
  p_gameweek_id bigint,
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
  v_gw public.gameweeks%rowtype;
  v_final public.chapter_gameweek_finalizations%rowtype;
  v_match record;
  v_count integer;
  v_distinct integer;
  v_players integer;
  v_done integer := 0;
  v_key text;
  v_payload jsonb;
  v_existing_key text;
begin
  -- Advisory lock to serialize concurrent confirmations for the same gameweek.
  perform pg_advisory_xact_lock(hashtextextended('forest:h2h:'||p_gameweek_id::text, 0));

  select * into v_gw from public.gameweeks where id=p_gameweek_id for update;
  if not found or v_gw.chapter is distinct from 'CHAPTER III — THE FOREST'
     or v_gw.gw_number not between 15 and 22 or v_gw.status <> 'COMPLETED' then
    raise exception 'FOREST_INVALID_GAMEWEEK';
  end if;
  if jsonb_typeof(p_results) is distinct from 'array' or jsonb_array_length(p_results) <> 7 then
    raise exception 'FOREST_H2H_EXPECTED_SEVEN_RESULTS';
  end if;

  -- Resolve idempotency key: client-provided or deterministic fallback.
  if p_idempotency_key is not null and length(trim(p_idempotency_key)) > 0 then
    v_key := trim(p_idempotency_key);
  else
    v_key := 'forest-gameweek:'||p_gameweek_id;
  end if;

  insert into public.chapter_gameweek_finalizations(chapter_key,gameweek_id,idempotency_key)
  values ('CHAPTER_III_FOREST',p_gameweek_id,v_key)
  on conflict (gameweek_id) do nothing;
  select * into v_final from public.chapter_gameweek_finalizations
   where gameweek_id=p_gameweek_id for update;

  -- If a different key was already stored, reject.
  v_existing_key := v_final.idempotency_key;
  if v_existing_key is not null and v_existing_key is distinct from v_key then
    raise exception 'FOREST_H2H_IDEMPOTENCY_KEY_CONFLICT';
  end if;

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

  -- Update idempotency_key if client provided one (preserves original for retries).
  update public.chapter_gameweek_finalizations
     set h2h_confirmed_at=now(),
         idempotency_key=coalesce(nullif(trim(p_idempotency_key),''),idempotency_key),
         metadata=metadata || jsonb_build_object('h2h_results',v_payload,
           'h2h_actor',p_actor_label,'h2h_result_count',v_done),
         updated_at=now()
   where gameweek_id=p_gameweek_id;

  return jsonb_build_object('confirmed',true,'idempotent',false,'gameweek_id',p_gameweek_id,
                            'matches_processed',v_done);
end;
$function$;

-- Revoke from public; grant only to service_role (same as v4).
revoke all on function public.forest_confirm_h2h_results(bigint,jsonb,uuid,text,text) from public, anon, authenticated;
grant execute on function public.forest_confirm_h2h_results(bigint,jsonb,uuid,text,text) to service_role;
