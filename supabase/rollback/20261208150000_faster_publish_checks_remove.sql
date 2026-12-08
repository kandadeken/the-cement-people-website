-- Puts the publishing job back to every 2 minutes (undoes
-- 20261208150000_faster_publish_checks.sql). Safe at any time.
do $$
begin
  if exists (select 1 from pg_extension where extname = 'pg_cron') then
    perform cron.schedule('tcp-site-publish', '*/2 * * * *', $c$select tcp_private.run_site_publish()$c$);
  end if;
end;
$$;
