CREATE OR REPLACE FUNCTION public.forest_process_challenge_results(
 p_assignment_id bigint,
 p_results jsonb,
 p_actor_user_id uuid DEFAULT NULL::uuid,
 p_actor_label text DEFAULT 'ADMIN'::text,
 p_idempotency_key text DEFAULT NULL::text
)
RETURNS jsonb LANGUAGE plpgsql SET search_path TO 'pg_catalog', 'public'
AS $function$
declare
 v_assignment public.forest_challenge_assignments%rowtype;
 v_challenge public.forest_challenges%rowtype;
 v_final public.chapter_gameweek_finalizations%rowtype;
 v_count integer; v_winners integer; v_processed integer:=0;
 v_item record; v_key text; v_resource_result jsonb;
begin
 select * into v_assignment from public.forest_challenge_assignments where id=p_assignment_id for update;
 if not found then raise exception 'FOREST_ASSIGNMENT_NOT_FOUND'; end if;
 select * into v_challenge from public.forest_challenges where id=v_assignment.challenge_id;
 select * into v_final from public.chapter_gameweek_finalizations where gameweek_id=v_assignment.gameweek_id for update;
 if not found or v_final.status<>'OPEN' or v_final.h2h_confirmed_at is null then raise exception 'FOREST_CHALLENGE_PROCESSING_WINDOW_NOT_OPEN'; end if;
 if not exists(select 1 from public.gameweeks g where g.id=v_assignment.gameweek_id and g.chapter='CHAPTER III — THE FOREST' and g.status='COMPLETED') then raise exception 'FOREST_GAMEWEEK_NOT_COMPLETED'; end if;
 if jsonb_typeof(p_results) is distinct from 'array' then raise exception 'FOREST_CHALLENGE_RESULTS_EXPECTED_ARRAY'; end if;
 if p_idempotency_key is not null and length(trim(p_idempotency_key))=0 then raise exception 'FOREST_IDEMPOTENCY_KEY_INVALID'; end if;
 v_key:=coalesce(p_idempotency_key,'forest:challenge:'||p_assignment_id||':results');
 if v_assignment.results_processed_at is not null then
  if v_assignment.results_payload=p_results then return jsonb_build_object('processed',true,'idempotent',true,'assignment_id',p_assignment_id); end if;
  raise exception 'FOREST_CHALLENGE_ALREADY_PROCESSED_WITH_DIFFERENT_RESULTS';
 end if;
 select count(*) into v_count from public.forest_challenge_entries where assignment_id=p_assignment_id;
 if jsonb_array_length(p_results)<>v_count then raise exception 'FOREST_CHALLENGE_RESULT_COUNT_MISMATCH'; end if;
 select count(*) into v_winners from jsonb_to_recordset(p_results) as x(entry_id bigint,achieved boolean,competitive_win boolean) where competitive_win is true;
 if v_winners>1 then raise exception 'FOREST_CHALLENGE_MULTIPLE_COMPETITIVE_WINNERS'; end if;
 if exists(select 1 from jsonb_to_recordset(p_results) as x(entry_id bigint,achieved boolean,competitive_win boolean) where entry_id is null or achieved is null or competitive_win is null or (competitive_win and not achieved)) then raise exception 'FOREST_CHALLENGE_INVALID_RESULT'; end if;
 if exists(select 1 from jsonb_to_recordset(p_results) as x(entry_id bigint,achieved boolean,competitive_win boolean) group by entry_id having count(*)>1) then raise exception 'FOREST_CHALLENGE_DUPLICATE_ENTRY_RESULT'; end if;
 if exists(select 1 from jsonb_to_recordset(p_results) as x(entry_id bigint,achieved boolean,competitive_win boolean)
   left join public.forest_challenge_entries e on e.id=x.entry_id and e.assignment_id=p_assignment_id where e.id is null) then raise exception 'FOREST_CHALLENGE_ENTRY_NOT_FOUND'; end if;
 for v_item in
  select e.id,e.player_id,x.achieved,x.competitive_win from jsonb_to_recordset(p_results) as x(entry_id bigint,achieved boolean,competitive_win boolean)
  join public.forest_challenge_entries e on e.id=x.entry_id order by e.id
 loop
  update public.forest_challenge_entries set entry_status=case when v_item.achieved then 'ACHIEVED' else 'FAILED' end,
   achieved=v_item.achieved,competitive_win=v_item.competitive_win,result_recorded_at=now(),result_recorded_by=p_actor_user_id,
   result_notes=null,updated_at=now() where id=v_item.id;
  if v_item.achieved then
   insert into public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,idempotency_key,actor_user_id,actor_label,metadata)
   values('CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_ACHIEVEMENT',2,'forest_challenge_entries',v_item.id,
    'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':achievement',p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id))
   on conflict(idempotency_key) do nothing;
   -- Each achiever receives the special reward defined on this challenge.
   if v_challenge.reward_bonus_points>0 then
    insert into public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,idempotency_key,actor_user_id,actor_label,metadata)
    values('CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_COMPETITIVE_BONUS',v_challenge.reward_bonus_points,
     'forest_challenge_entries',v_item.id,'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':challenge-bonus-points',
     p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id,'challenge_id',v_challenge.id,'challenge_code',v_challenge.challenge_code,'bonus_points',v_challenge.reward_bonus_points))
    on conflict(idempotency_key) do nothing;
   end if;
   if v_challenge.reward_medkits>0 then
    v_resource_result:=public.forest_award_resource(v_item.player_id,'MEDKIT',v_challenge.reward_medkits,'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
     'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':medkit',p_actor_user_id,p_actor_label);
   end if;
   if v_challenge.reward_antidotes>0 then
    v_resource_result:=public.forest_award_resource(v_item.player_id,'ANTIDOTE',v_challenge.reward_antidotes,'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
     'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':antidote',p_actor_user_id,p_actor_label);
   end if;
  end if;
  if v_item.competitive_win then
   insert into public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,idempotency_key,actor_user_id,actor_label,metadata)
   values('CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_COMPETITIVE_WIN',3,'forest_challenge_entries',v_item.id,
    'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':competitive-win',p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id))
   on conflict(idempotency_key) do nothing;
  end if;
  v_processed:=v_processed+1;
 end loop;
 update public.forest_challenge_assignments set results_processed_at=now(),results_payload=p_results,results_recorded_by=p_actor_user_id,results_idempotency_key=v_key where id=p_assignment_id;
 return jsonb_build_object('processed',true,'idempotent',false,'assignment_id',p_assignment_id,'entries_processed',v_processed,'competitive_winners',v_winners);
end;
$function$;