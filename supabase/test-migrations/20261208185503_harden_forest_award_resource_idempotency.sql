CREATE OR REPLACE FUNCTION public.forest_award_resource(
 p_player_id bigint,p_resource_type text,p_quantity integer,p_source_type text,
 p_source_id bigint,p_gameweek_id bigint,p_idempotency_prefix text,
 p_actor_user_id uuid DEFAULT NULL::uuid,p_actor_label text DEFAULT 'SYSTEM'::text
) RETURNS jsonb LANGUAGE plpgsql SET search_path TO 'pg_catalog','public'
AS $function$
DECLARE
 v_state public.chapter_player_state%rowtype;
 v_actual integer:=0; v_pending integer:=0; v_excess integer:=0; v_i integer;
 v_request jsonb; v_has_prior boolean:=false; v_conflict boolean:=false;
BEGIN
 IF p_idempotency_prefix IS NULL OR length(trim(p_idempotency_prefix))=0 THEN RAISE EXCEPTION 'FOREST_IDEMPOTENCY_PREFIX_REQUIRED'; END IF;
 IF p_quantity IS NULL OR p_quantity<=0 THEN RAISE EXCEPTION 'FOREST_INVALID_RESOURCE_QUANTITY'; END IF;
 IF p_resource_type NOT IN ('MEDKIT','ANTIDOTE') THEN RAISE EXCEPTION 'FOREST_INVALID_RESOURCE_TYPE'; END IF;
 IF p_source_type NOT IN ('H2H_STREAK','FOREST_CHALLENGE','ADMIN_CORRECTION','SYSTEM') THEN RAISE EXCEPTION 'FOREST_INVALID_RESOURCE_SOURCE'; END IF;
 IF p_resource_type='ANTIDOTE' AND p_source_type<>'FOREST_CHALLENGE' THEN RAISE EXCEPTION 'FOREST_ANTIDOTE_CHALLENGE_ONLY'; END IF;

 v_request:=jsonb_build_object('player_id',p_player_id,'resource_type',p_resource_type,
  'quantity',p_quantity,'source_type',p_source_type,'source_id',p_source_id,'gameweek_id',p_gameweek_id);

 -- Serialize all calls sharing this idempotency prefix before checking or changing state.
 PERFORM pg_advisory_xact_lock(hashtextextended(p_idempotency_prefix,0));

 SELECT EXISTS(SELECT 1 FROM public.player_resource_transactions t
   WHERE left(t.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':')
     OR EXISTS(SELECT 1 FROM public.survival_points_ledger l
   WHERE left(l.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':')
 INTO v_has_prior;

 IF v_has_prior THEN
  SELECT EXISTS(SELECT 1 FROM public.player_resource_transactions t
    WHERE left(t.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':'
      AND coalesce(t.metadata->'request','null'::jsonb)<>v_request)
      OR EXISTS(SELECT 1 FROM public.survival_points_ledger l
    WHERE left(l.idempotency_key,length(p_idempotency_prefix)+1)=p_idempotency_prefix||':'
      AND coalesce(l.metadata->'request','null'::jsonb)<>v_request)
  INTO v_conflict;
  IF v_conflict THEN RAISE EXCEPTION 'FOREST_RESOURCE_IDEMPOTENCY_PREFIX_CONFLICT'; END IF;
  RETURN jsonb_build_object('resource_type',p_resource_type,'idempotent',true);
 END IF;

 SELECT * INTO v_state FROM public.chapter_player_state
 WHERE chapter_key='CHAPTER_III_FOREST' AND player_id=p_player_id FOR UPDATE;
 IF NOT FOUND THEN RAISE EXCEPTION 'FOREST_PLAYER_STATE_NOT_FOUND'; END IF;

 IF p_resource_type='MEDKIT' THEN
  v_actual:=least(p_quantity,2-v_state.medkits); v_excess:=p_quantity-v_actual;
  IF v_actual>0 THEN
   UPDATE public.chapter_player_state SET medkits=medkits+v_actual,updated_at=now()
   WHERE chapter_key='CHAPTER_III_FOREST' AND player_id=p_player_id;
   INSERT INTO public.player_resource_transactions(chapter_key,player_id,gameweek_id,resource_type,transaction_type,
    inventory_bucket,quantity,inventory_direction,source_type,source_id,reason,idempotency_key,actor_user_id,actor_label,metadata)
   VALUES('CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'MEDKIT','EARNED','ACTUAL',v_actual,'INCREASE',
    p_source_type,p_source_id,'Medkit reward',p_idempotency_prefix||':medkit:actual',p_actor_user_id,p_actor_label,
    jsonb_build_object('requested',p_quantity,'accepted',v_actual,'request',v_request));
  END IF;
  IF v_excess>0 THEN
   FOR v_i IN 1..v_excess LOOP
    INSERT INTO public.survival_points_ledger(chapter_key,player_id,gameweek_id,event_type,points,source_table,source_id,
     idempotency_key,actor_user_id,actor_label,metadata)
    VALUES('CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'EXCESS_MEDKIT',4,p_source_type,p_source_id,
     p_idempotency_prefix||':medkit:excess:'||v_i,p_actor_user_id,p_actor_label,
     jsonb_build_object('reason','Medkit inventory full','request',v_request));
   END LOOP;
  END IF;
 ELSE
  v_actual:=least(p_quantity,1-v_state.antidotes); v_pending:=p_quantity-v_actual;
  UPDATE public.chapter_player_state SET antidotes=antidotes+v_actual,
   pending_antidotes=pending_antidotes+v_pending,updated_at=now()
  WHERE chapter_key='CHAPTER_III_FOREST' AND player_id=p_player_id;
  IF v_actual>0 THEN
   INSERT INTO public.player_resource_transactions(chapter_key,player_id,gameweek_id,resource_type,transaction_type,
    inventory_bucket,quantity,inventory_direction,source_type,source_id,reason,idempotency_key,actor_user_id,actor_label,metadata)
   VALUES('CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','EARNED','ACTUAL',v_actual,'INCREASE',
    p_source_type,p_source_id,'Antidote reward',p_idempotency_prefix||':antidote:actual',p_actor_user_id,p_actor_label,
    jsonb_build_object('requested',p_quantity,'accepted',v_actual,'request',v_request));
  END IF;
  IF v_pending>0 THEN
   INSERT INTO public.player_resource_transactions(chapter_key,player_id,gameweek_id,resource_type,transaction_type,
    inventory_bucket,quantity,inventory_direction,source_type,source_id,reason,idempotency_key,actor_user_id,actor_label,metadata)
   VALUES('CHAPTER_III_FOREST',p_player_id,p_gameweek_id,'ANTIDOTE','PENDING_EARNED','PENDING',v_pending,'INCREASE',
    p_source_type,p_source_id,'Pending Antidote reward',p_idempotency_prefix||':antidote:pending',p_actor_user_id,p_actor_label,
    jsonb_build_object('requested',p_quantity,'queued',v_pending,'request',v_request));
  END IF;
 END IF;
 RETURN jsonb_build_object('resource_type',p_resource_type,'actual_added',v_actual,
  'pending_added',v_pending,'excess_converted',v_excess,'excess_points',v_excess*4);
END;
$function$;