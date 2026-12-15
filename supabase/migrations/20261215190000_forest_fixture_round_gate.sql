-- Prevent future THE FOREST fixtures from being inserted before the
-- immediately preceding Forest gameweek is officially completed.
-- GW15 is the opening round and therefore has no predecessor in this chapter.

create or replace function public.forest_require_previous_gameweek_completed()
returns trigger
language plpgsql
set search_path to 'pg_catalog', 'public'
as $function$
declare
  v_chapter text;
  v_gw smallint;
  v_previous_status text;
begin
  select g.chapter, g.gw_number
    into v_chapter, v_gw
    from public.gameweeks g
   where g.id = new.gameweek_id;

  if not found then
    raise exception 'FOREST_GAMEWEEK_NOT_FOUND';
  end if;

  if v_chapter is distinct from 'CHAPTER III — THE FOREST' then
    return new;
  end if;

  if v_gw = 15 then
    return new;
  end if;

  select upper(g.status)
    into v_previous_status
    from public.gameweeks g
   where g.chapter = v_chapter
     and g.gw_number = v_gw - 1;

  if not found or v_previous_status is distinct from 'COMPLETED' then
    raise exception 'FOREST_PREVIOUS_GAMEWEEK_NOT_COMPLETED: GW% fixtures cannot be created before GW% is completed',
      v_gw, v_gw - 1;
  end if;

  return new;
end;
$function$;

drop trigger if exists forest_require_previous_gameweek_completed on public.matches;

create trigger forest_require_previous_gameweek_completed
before insert on public.matches
for each row
execute function public.forest_require_previous_gameweek_completed();
