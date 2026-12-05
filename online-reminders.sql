-- Ascend reminders schedule. Run this once in Supabase > SQL Editor,
-- after online-setup.sql and after deploying the ascend-push Edge Function.
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

select cron.schedule('ascend-reminders', '0 * * * *', $$
  select net.http_post(
    url := 'https://mvnsmossxxlngrjdkyvh.supabase.co/functions/v1/ascend-push',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', (select v from public.asc_config where k = 'push_secret')),
    body := '{}'::jsonb
  );
$$);

-- run it once now so the reminder keys get made right away
select net.http_post(
  url := 'https://mvnsmossxxlngrjdkyvh.supabase.co/functions/v1/ascend-push',
  headers := jsonb_build_object('Content-Type', 'application/json', 'x-cron-secret', (select v from public.asc_config where k = 'push_secret')),
  body := '{}'::jsonb
);
