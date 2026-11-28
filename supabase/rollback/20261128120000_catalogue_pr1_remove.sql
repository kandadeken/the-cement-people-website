-- =============================================================================
-- Catalogue pull request 1: FULL REMOVAL, prepared in advance
--
-- What this file is
--   NOT a migration (it is not in supabase/migrations, so nothing runs it
--   automatically). It undoes 20261128120000_catalogue_pr1.sql and puts back
--   exactly what was there before: "published" instead of "listed",
--   save_product, the first publishing design's trigger, queue functions and
--   status view, and public_catalogue as it was.
--
-- What is lost
--   Drafts, draft history, releases, notice changes and backup records made
--   with pull request 1. None of them ever changed a live price, an invoice
--   or the website (pull request 1 has no way to), so nothing a customer or
--   an invoice saw is lost. The audit log keeps its record of them.
--
-- When it may be used
--   Only while no release has ever been through publishing (that arrives in
--   pull request 2). The first step below checks it and refuses otherwise.
--
-- How it is checked
--   Database test 30 applies the migration, runs this file, and compares
--   every invoice, receipt, row, definition and permission with the database
--   before the migration.
-- =============================================================================
set client_min_messages = warning;
begin;

do $$
begin
  if exists (select 1 from public.price_changes)
     or exists (select 1 from public.site_live where how <> 'baseline')
     or exists (select 1 from public.site_publish_requests
                 where status in ('building', 'unresolved', 'live', 'failed') and release_id is not null) then
    raise exception 'A release has been through publishing: fix forward instead of removing the catalogue';
  end if;
end $$;

-- The new functions.
drop function public.website_status();
drop function public.record_backup_event(text, boolean, timestamptz, text, uuid);
drop function public.public_site_notice();
drop function public.set_site_notice(boolean, text, timestamptz, uuid);
drop function public.release_detail(integer);
drop function public.release_list(integer);
drop function public.bring_back_release(integer, text, uuid);
drop function public.publish_release(text, uuid);
drop function public.preview_release();
drop function public.product_history(bigint);
drop function public.draft_category_change(bigint, text, jsonb, uuid);
drop function public.draft_bulk_price_change(bigint[], text, numeric, text, uuid);
drop function public.discard_product_drafts(bigint, text, uuid);
drop function public.draft_product_change(bigint, text, jsonb, text, uuid);
drop function public.catalogue_state();
drop function tcp_private.make_release(jsonb, jsonb, text, integer, uuid, text);
drop function tcp_private.catalogue_diff(jsonb, jsonb);
drop function tcp_private.product_view(public.products);
drop function tcp_private.put_product_draft(public.products, text, jsonb, text, uuid, text);
drop function tcp_private.catalogue_lock(boolean);
drop function tcp_private.clean_category_value(text, jsonb);
drop function tcp_private.category_live_value(public.categories, text);
drop function tcp_private.clean_product_value(public.products, text, jsonb);
drop function tcp_private.product_live_value(public.products, text);
drop function tcp_private.adopt_catalogue_baseline();
drop function tcp_private.release_fingerprint(integer, jsonb);
drop function tcp_private.catalogue_snapshot(boolean);

-- The new tables.
drop table public.backup_events;
drop table public.site_notice_changes;
drop table public.site_notice;
drop table public.site_live;

-- site_publish_requests: back to the first design's columns and states. The
-- requests pull request 1 made (each names a release) go; the earlier ones
-- get their old state back.
drop trigger site_publish_requests_guard on public.site_publish_requests;
drop trigger audit_site_publish_requests on public.site_publish_requests;
delete from public.site_publish_requests where release_id is not null;
drop index public.site_publish_one_queued;
drop index public.site_publish_one_in_flight;
alter table public.site_publish_requests
  drop constraint site_publish_requests_release_check,
  drop constraint site_publish_requests_status_check;
update public.site_publish_requests set status = legacy_status where true;
alter table public.site_publish_requests
  drop column legacy_status,
  drop column release_id,
  drop column requested_by,
  drop column superseded_by_release,
  drop column started_at,
  drop column github_run_id,
  drop column github_run_url,
  drop column github_result,
  drop column confirmed_at,
  alter column status set default 'pending',
  alter column reason set not null,
  add constraint site_publish_requests_status_check
      check (status in ('pending', 'sending', 'succeeded', 'failed', 'superseded'));
create unique index site_publish_one_pending
  on public.site_publish_requests ((true)) where status = 'pending';
create unique index site_publish_one_sending
  on public.site_publish_requests ((true)) where status = 'sending';

drop table public.catalogue_releases;
drop table public.product_drafts;
drop table public.category_drafts;
drop table public.price_changes;
drop view public.price_draft_edits;
drop table public.catalogue_draft_edits;
drop function tcp_private.guard_publish_request();
drop function tcp_private.guard_release();
drop function tcp_private.guard_append_only();

-- Products: the new fields go, "listed" is "published" again.
drop trigger products_live_guard on public.products;
drop view public.public_catalogue;
alter table public.products drop constraint products_category_fkey;
alter table public.products
  drop column sort_order,
  drop column description,
  drop column availability,
  drop column image_path,
  drop column image_alt,
  drop column size_label,
  drop column archived_at;
alter table public.products rename column listed to published;
drop table public.categories;
drop function tcp_private.guard_live_catalogue();

-- What the first migration had, exactly as it had it.
create view public.public_catalogue
as
select
  p.site_id,
  p.name,
  p.category,
  p.unit,
  case when p.price_visible then p.current_price end as price,
  case when p.price_visible then p.price_updated_at end as price_updated_at
from public.products p
where p.published;
comment on view public.public_catalogue is 'The only thing the public can read: published products, prices only where visible.';

create table public.site_catalogue_state (
  id              boolean primary key default true check (id),
  last_change_at  timestamptz not null default clock_timestamp(),
  last_change     text not null default 'Initial'
);
insert into public.site_catalogue_state default values;

create function tcp_private.queue_site_publish()
returns trigger
language plpgsql security definer
set search_path = ''
as $$
begin
  -- Only changes the public can see count (not, say, created_at).
  if tg_op = 'UPDATE'
     and new.site_id       is not distinct from old.site_id
     and new.name          is not distinct from old.name
     and new.category      is not distinct from old.category
     and new.unit          is not distinct from old.unit
     and new.current_price is not distinct from old.current_price
     and new.published     is not distinct from old.published
     and new.price_visible is not distinct from old.price_visible then
    return null;
  end if;
  update public.site_catalogue_state
     set last_change_at = clock_timestamp(),
         last_change = 'Product ' || coalesce(new.site_id, new.id::text) || ' ' || lower(tg_op) || 'd';
  insert into public.site_publish_requests (reason)
  values ('Product ' || coalesce(new.site_id, new.id::text) || ' changed')
  on conflict do nothing;      -- one already waiting: it will carry this change too
  return null;
end;
$$;
create trigger products_queue_publish
  after insert or update on public.products
  for each row execute function tcp_private.queue_site_publish();

-- Called by the Edge Function: take the waiting request (if any) to send.
-- Returns nothing (all fields empty) when there is nothing to do, or when a
-- build is already running.
create function public.claim_site_publish()
returns public.site_publish_requests
language plpgsql security definer
set search_path = ''
as $$
declare
  req public.site_publish_requests;
begin
  -- Serialise claims so two workers can't both start a build.
  lock table public.site_publish_requests in share row exclusive mode;

  -- Recover a request stuck in "sending" (the worker crashed or timed out).
  -- The same 5-attempt limit applies as for reported failures:
  --   - a newer request already waiting: the stuck one is superseded by it
  --   - 5 attempts used: marked failed (stays visible as out of date)
  --   - otherwise: back to waiting, to be retried
  update public.site_publish_requests
     set status = case when exists (select 1 from public.site_publish_requests
                                     where status = 'pending') then 'superseded'
                       when attempts >= 5 then 'failed'
                       else 'pending' end,
         last_error = 'No report after 15 minutes',
         finished_at = case when attempts >= 5
                              or exists (select 1 from public.site_publish_requests
                                          where status = 'pending')
                            then clock_timestamp() end
   where status = 'sending' and claimed_at < clock_timestamp() - interval '15 minutes';

  -- One build at a time.
  if exists (select 1 from public.site_publish_requests where status = 'sending') then
    return req;
  end if;

  update public.site_publish_requests
     set status = 'sending', attempts = attempts + 1, claimed_at = clock_timestamp()
   where id = (select id from public.site_publish_requests
                where status = 'pending' order by id limit 1)
  returning * into req;
  return req;
end;
$$;

-- Called by the Edge Function after calling Cloudflare.
--   success: the request is closed. If the catalogue changed after this
--            build started, a fresh request is waiting (or is queued now).
--   failure: back to waiting for a retry, until 5 attempts, then failed.
--            If a newer request is already waiting, this one is superseded.
create function public.finish_site_publish(request_id bigint, ok boolean, error_text text default null)
returns void
language plpgsql security definer
set search_path = ''
as $$
declare
  req public.site_publish_requests;
  newer_waiting boolean;
begin
  lock table public.site_publish_requests in share row exclusive mode;
  select * into req from public.site_publish_requests
   where id = request_id and status = 'sending';
  if not found then
    raise exception 'No publish request % is being sent', request_id;
  end if;
  newer_waiting := exists (select 1 from public.site_publish_requests where status = 'pending');

  update public.site_publish_requests
     set status = case when ok then 'succeeded'
                       when newer_waiting then 'superseded'
                       when attempts >= 5 then 'failed'
                       else 'pending' end,
         last_error = case when ok then null else error_text end,
         finished_at = case when ok or newer_waiting or attempts >= 5
                            then clock_timestamp() end
   where id = request_id;

  -- Belt and braces: anything changed after this build started must be sent.
  if ok and (select last_change_at from public.site_catalogue_state) > req.claimed_at then
    insert into public.site_publish_requests (reason)
    values ('Catalogue changed while the last build was running')
    on conflict do nothing;
  end if;
end;
$$;

-- One-row answer to "is the website showing the latest catalogue?"
-- The website is up to date when the last successful build STARTED after the

create view public.site_price_status
with (security_invoker = true)
as
with last_ok as (
  select claimed_at, finished_at from public.site_publish_requests
   where status = 'succeeded' order by claimed_at desc limit 1
)
select
  (select last_change_at from public.site_catalogue_state)                     as last_catalogue_change,
  (select last_change from public.site_catalogue_state)                        as last_change,
  (select max(price_updated_at) from public.products)                          as last_price_change,
  (select finished_at from last_ok)                                            as last_successful_publish,
  (select claimed_at from last_ok)                                             as website_catalogue_as_of,
  (select count(*) from public.site_publish_requests
    where status in ('pending', 'sending'))                                     as waiting_requests,
  (select count(*) from public.site_publish_requests where status = 'failed')  as failed_requests,
  coalesce((select last_change_at from public.site_catalogue_state)
           > (select claimed_at from last_ok), true)                           as website_out_of_date;

-- What the public website may read: published products only, and no price
-- where price_visible is off. This view deliberately runs with the owner's

create function public.save_product(
  p_site_id       text,
  p_name          text,
  p_category      text,
  p_unit          text,
  p_price         numeric,
  p_published     boolean default true,
  p_price_visible boolean default true
)
returns public.products
language plpgsql security definer
set search_path = ''
as $$
declare
  prod public.products;
begin
  perform tcp_private.require_role('owner');
  insert into public.products (site_id, name, category, unit, current_price, published, price_visible)
  values (p_site_id, trim(p_name), trim(p_category), trim(p_unit), round(p_price, 2),
          p_published, p_price_visible)
  on conflict (site_id) do update
     set name = excluded.name, category = excluded.category, unit = excluded.unit,
         current_price = excluded.current_price, published = excluded.published,
         price_visible = excluded.price_visible
  returning * into prod;
  return prod;
end;
$$;

-- Supabase gives new tables and views to its web roles by default: take
-- that back, then grant exactly what the first migration granted.
revoke all on public.public_catalogue, public.site_price_status, public.site_catalogue_state
  from anon, authenticated;
alter table public.site_catalogue_state enable row level security;
grant select on public.site_catalogue_state to authenticated;
create policy staff_read on public.site_catalogue_state for select to authenticated using (tcp_private.is_staff());
grant select on public.site_price_status to authenticated;
revoke all on function tcp_private.queue_site_publish() from public, anon, authenticated;
revoke all on function public.claim_site_publish() from public, anon, authenticated;
revoke all on function public.finish_site_publish(bigint, boolean, text) from public, anon, authenticated;
revoke all on function public.save_product(text, text, text, text, numeric, boolean, boolean) from public, anon, authenticated;
grant execute on function public.save_product(text, text, text, text, numeric, boolean, boolean) to authenticated;
grant select on public.public_catalogue to anon, authenticated;
grant execute on function public.claim_site_publish() to service_role;
grant execute on function public.finish_site_publish(bigint, boolean, text) to service_role;

commit;
