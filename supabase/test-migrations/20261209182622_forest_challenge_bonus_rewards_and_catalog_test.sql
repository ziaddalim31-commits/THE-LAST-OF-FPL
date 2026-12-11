begin;
alter table public.forest_challenges add column reward_bonus_points smallint not null default 0;
alter table public.forest_challenges add constraint forest_challenges_reward_bonus_points_check check (reward_bonus_points in (0,2,4));
alter table public.survival_points_ledger drop constraint survival_points_ledger_event_type_check, drop constraint survival_points_ledger_event_points_ck;
alter table public.survival_points_ledger add constraint survival_points_ledger_event_type_check check (event_type = any (array['H2H_WIN'::text,'H2H_DRAW'::text,'CHALLENGE_ACHIEVEMENT'::text,'CHALLENGE_COMPETITIVE_WIN'::text,'CHALLENGE_COMPETITIVE_BONUS'::text,'EXCESS_MEDKIT'::text,'ADMIN_CORRECTION'::text]));
alter table public.survival_points_ledger add constraint survival_points_ledger_event_points_ck check (
 ((event_type='H2H_WIN') and points=3) or ((event_type='H2H_DRAW') and points=1) or
 ((event_type='CHALLENGE_ACHIEVEMENT') and points=2) or ((event_type='CHALLENGE_COMPETITIVE_WIN') and points=3) or
 ((event_type='CHALLENGE_COMPETITIVE_BONUS') and points in (2,4)) or
 ((event_type='EXCESS_MEDKIT') and points=4) or ((event_type='ADMIN_CORRECTION') and points<>0));
create or replace function public.forest_guard_challenge_type()
returns trigger language plpgsql set search_path to 'pg_catalog','public' as $function$
begin
 if exists(select 1 from public.forest_challenge_assignments a where a.challenge_id=old.id)
 and (new.challenge_code is distinct from old.challenge_code or new.title is distinct from old.title
 or new.description is distinct from old.description or new.challenge_type is distinct from old.challenge_type
 or new.reward_medkits is distinct from old.reward_medkits or new.reward_antidotes is distinct from old.reward_antidotes
 or new.reward_bonus_points is distinct from old.reward_bonus_points
 or new.reward_achievement_points is distinct from old.reward_achievement_points
 or new.reward_competitive_win_points is distinct from old.reward_competitive_win_points) then
 raise exception 'FOREST_CHALLENGE_CONFIG_IMMUTABLE_AFTER_ASSIGNMENT';
 end if;
 return new;
end;
$function$;
create or replace function public.forest_process_challenge_results(
 p_assignment_id bigint,p_results jsonb,p_actor_user_id uuid default null::uuid,
 p_actor_label text default 'ADMIN'::text,p_idempotency_key text default null::text)
returns jsonb language plpgsql set search_path to 'pg_catalog','public' as $function$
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
  end if;
  if v_item.competitive_win then
   insert into public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,idempotency_key,actor_user_id,actor_label,metadata)
   values('CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_COMPETITIVE_WIN',3,'forest_challenge_entries',v_item.id,
    'forest:challenge:'||p_assignment_id||':entry:'||v_item.id||':competitive-win',p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id))
   on conflict(idempotency_key) do nothing;
   if v_challenge.reward_bonus_points>0 then
    insert into public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,idempotency_key,actor_user_id,actor_label,metadata)
    values('CHAPTER_III_FOREST',v_item.player_id,v_assignment.gameweek_id,'CHALLENGE_COMPETITIVE_BONUS',v_challenge.reward_bonus_points,
     'forest_challenge_assignments',p_assignment_id,'forest:challenge:'||p_assignment_id||':winner:'||v_item.player_id||':bonus-points',
     p_actor_user_id,p_actor_label,jsonb_build_object('assignment_id',p_assignment_id,'challenge_id',v_challenge.id,'challenge_code',v_challenge.challenge_code,'bonus_points',v_challenge.reward_bonus_points))
    on conflict(idempotency_key) do nothing;
   end if;
   if v_challenge.reward_medkits>0 then
    v_resource_result:=public.forest_award_resource(v_item.player_id,'MEDKIT',v_challenge.reward_medkits,'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
     'forest:challenge:'||p_assignment_id||':winner:'||v_item.player_id||':medkit',p_actor_user_id,p_actor_label);
   end if;
   if v_challenge.reward_antidotes>0 then
    v_resource_result:=public.forest_award_resource(v_item.player_id,'ANTIDOTE',v_challenge.reward_antidotes,'FOREST_CHALLENGE',p_assignment_id,v_assignment.gameweek_id,
     'forest:challenge:'||p_assignment_id||':winner:'||v_item.player_id||':antidote',p_actor_user_id,p_actor_label);
   end if;
  end if;
  v_processed:=v_processed+1;
 end loop;
 update public.forest_challenge_assignments set results_processed_at=now(),results_payload=p_results,results_recorded_by=p_actor_user_id,results_idempotency_key=v_key where id=p_assignment_id;
 return jsonb_build_object('processed',true,'idempotent',false,'assignment_id',p_assignment_id,'entries_processed',v_processed,'competitive_winners',v_winners);
end;
$function$;
insert into public.forest_challenges
 (challenge_code,title,description,challenge_type,reward_medkits,reward_antidotes,reward_bonus_points,reward_achievement_points,reward_competitive_win_points,is_active)
values
 ('THE_PERFECT_HUNT','THE PERFECT HUNT','At least one starting XI player scores 10 or more FPL points.','ALL_SURVIVORS',0,0,4,2,3,true),
 ('THE_INFECTED_ASSIST','THE INFECTED ASSIST','The Vice-Captain contributes to a goal with a goal or an assist.','INFECTED_ONLY',1,0,0,2,3,true),
 ('THE_DOUBLE_CLEANSE','THE DOUBLE CLEANSE','The starting goalkeeper and at least one starting defender achieve a Clean Sheet.','ALL_SURVIVORS',1,0,0,2,3,true),
 ('THE_PLAYMAKER','THE PLAYMAKER','At least one starting XI player records one or more assists.','ALL_SURVIVORS',0,0,2,2,3,true),
 ('THE_CAPTAINS_DOMINANCE','THE CAPTAIN''S DOMINANCE','The captain scores at least 14 FPL points.','ALL_SURVIVORS',1,0,0,2,3,true),
 ('INFECTED_HUNT','INFECTED HUNT','At least one starting XI player scores 12 or more FPL points.','INFECTED_ONLY',0,0,4,2,3,true),
 ('THE_BENCH_OF_LEGENDS','THE BENCH OF LEGENDS','All four bench players score at least 7 FPL points each.','ALL_SURVIVORS',0,1,0,2,3,true),
 ('THE_BLOODLINE','THE BLOODLINE','At least one defender contributes to a goal with a goal or an assist.','INFECTED_ONLY',0,0,4,2,3,true),
 ('THE_LAST_STAND','THE LAST STAND','The starting XI total reaches 70 or more FPL points.','ALL_SURVIVORS',1,0,0,2,3,true),
 ('THE_PENALTY_HUNTER','THE PENALTY HUNTER','A starting XI player successfully scores a penalty.','ALL_SURVIVORS',0,0,4,2,3,true),
 ('THE_DOUBLE_IMPACT','THE DOUBLE IMPACT','At least one starting XI player scores 15 or more FPL points.','ALL_SURVIVORS',0,1,0,2,3,true),
 ('THE_FINAL_PREDATOR','THE FINAL PREDATOR','The eligible participant with the highest total FPL points wins this challenge.','INFECTED_ONLY',1,1,0,2,3,true);
commit;
