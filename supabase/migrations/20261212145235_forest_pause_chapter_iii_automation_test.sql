-- Chapter III final shutdown: pause only this tournament's scheduled automation.
-- The function is intentionally callable only by service_role and is idempotent.
create or replace function public.forest_pause_chapter_iii_automation()
returns jsonb
language plpgsql
security definer
set search_path = pg_catalog, public, cron
as $function$
declare
  v_job record;
  v_paused integer := 0;
  v_names text[] := '{}';
begin
  for v_job in
    select jobid, jobname
    from cron.job
    where jobname like 'forest-chapter-iii-automation%'
      and active = true
    order by jobid
  loop
    perform cron.alter_job(v_job.jobid, active := false);
    v_paused := v_paused + 1;
    v_names := array_append(v_names, v_job.jobname);
  end loop;

  return jsonb_build_object(
    'paused', true,
    'jobs_paused', v_paused,
    'job_names', v_names
  );
end;
$function$;

revoke all on function public.forest_pause_chapter_iii_automation()
  from public, anon, authenticated;
grant execute on function public.forest_pause_chapter_iii_automation()
  to service_role;
