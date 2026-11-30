-- =============================================================================
-- The Cement People: Catalogue and Publishing, pull request 1 of 2
--
-- What this file is
--   It follows "TCP Catalogue and Publishing Design (v1.3)", approved by
--   ChatGPT on 28 November 2026 as the design for this first pull request,
--   with the acceptance requirements in its section 11.
--
--   Pull request 1 puts the catalogue into the Back Office: drafts, their
--   history, a preview, numbered releases, the emergency notice and backup
--   records. It deliberately has NO way to change the website or the
--   prices invoices use:
--     - nothing here sends anything to GitHub, and no function can start,
--       confirm or fail a release; a published release simply waits,
--       "queued", for pull request 2;
--     - the live values in public.products (the ones invoices read) are
--       guarded by a trigger: they can only change inside the confirmation
--       step, which arrives in pull request 2. Until then nothing can change
--       them, not even the owner.
--   The website keeps reading web/src/data/products.json until pull request 2.
--
-- What it adds
--   1. public.categories, from web/src/data/categories.json.
--   2. New product fields (display order, description, availability, photo,
--      size tag, archived) filled from web/src/data/products.json;
--      "published" is renamed "listed" (design section 4).
--   3. The live-values guard on public.products.
--   4. Drafts kept field by field (product_drafts, category_drafts), and
--      every draft edit kept for good (catalogue_draft_edits, append-only;
--      the view price_draft_edits shows the price edits).
--   5. public.price_changes: changes that went live (append-only; filled by
--      pull request 2's confirmation step, so empty for now).
--   6. Releases: catalogue_releases (immutable snapshots with a sha256
--      fingerprint), site_publish_requests reworked so each request names
--      one release, and site_live (the release the website shows).
--      Release 1 is the catalogue as it is today: the website already shows it.
--   7. The emergency notice (site_notice and its history).
--   8. Backup records: created, verified, restore-tested (backup_events).
--   9. The functions the Back Office calls (section 10 below).
--
-- What it removes (all from the first publishing design, never used live)
--   - save_product: it wrote live prices directly. Product changes are now
--     drafts that go live only through a release.
--   - the trigger that queued a publish on every product change,
--     claim_site_publish, finish_site_publish, site_catalogue_state and the
--     site_price_status view. Pull request 2 brings the release-based
--     versions.
--   public_catalogue is kept, unchanged in meaning, until pull request 2
--   replaces it with release_for_build.
--
-- Nothing about invoices, payments, receipts, credit notes or notes changes.
-- Merging this into main deploys it to the tcp-test project only.
-- =============================================================================


-- -----------------------------------------------------------------------------
-- 0. Retire the first publishing design (never used: its one queued request
--    on tcp-test was never sent)
-- -----------------------------------------------------------------------------
drop trigger if exists products_queue_publish on public.products;
drop function if exists tcp_private.queue_site_publish();
drop function if exists public.claim_site_publish();
drop function if exists public.finish_site_publish(bigint, boolean, text);
drop view if exists public.site_price_status;
drop table if exists public.site_catalogue_state;
drop function if exists public.save_product(text, text, text, text, numeric, boolean, boolean);


-- -----------------------------------------------------------------------------
-- 1. Categories (what categories.json holds today)
-- -----------------------------------------------------------------------------
create table public.categories (
  id          bigint generated always as identity primary key,
  name        text not null unique check (length(trim(name)) > 0 and char_length(name) <= 60),
  sort_order  integer not null check (sort_order between 0 and 9999),
  -- The one line under the tab heading, e.g. "Sold by the piece."
  note        text check (note is null or char_length(note) <= 200),
  -- The wide photo at the top of the tab: {key, src, srcset, w, h}.
  -- Not editable in the Back Office yet; carried into every release.
  banner      jsonb,
  listed      boolean not null default true,
  created_at  timestamptz not null default now()
);
comment on table public.categories is
  'Price list categories, in the order the website shows them. Live values: change only when a release is confirmed live.';

insert into public.categories (name, sort_order, note, banner) values
  ('Cement', 10, null, null),
  ('Iron Rods (Single Piece)', 20, 'Sold by the piece. Each rod is 30 ft long.',
   '{"key": "rods", "src": "/images/products/iron-rods-1086.webp", "srcset": "/images/products/iron-rods-720.webp 720w, /images/products/iron-rods-1086.webp 1086w, /images/products/iron-rods-1440.webp 1440w", "w": 1086, "h": 363}'),
  ('Iron Rods (Per Ton)', 30, 'Available in all listed sizes.',
   '{"key": "rods", "src": "/images/products/iron-rods-1086.webp", "srcset": "/images/products/iron-rods-720.webp 720w, /images/products/iron-rods-1086.webp 1086w, /images/products/iron-rods-1440.webp 1440w", "w": 1086, "h": 363}'),
  ('Binding Wire', 40, null, null);

-- A category already used by a product (for example one added by hand on
-- tcp-test) gets a row too, at the end, so no product is left without one.
insert into public.categories (name, sort_order)
select distinct p.category, 900 from public.products p
 where not exists (select 1 from public.categories c where c.name = p.category);


-- -----------------------------------------------------------------------------
-- 2. New product fields, and "published" becomes "listed"
-- -----------------------------------------------------------------------------
alter table public.products rename column published to listed;
alter table public.products
  add column sort_order   integer not null default 500 check (sort_order between 0 and 9999),
  add column description  text check (description is null or char_length(description) <= 300),
  add column availability text not null default 'available'
                          check (availability in ('available', 'on_request', 'unavailable')),
  add column image_path   text check (image_path is null or image_path ~ '^/images/[A-Za-z0-9/_.-]+$'),
  add column image_alt    text check (image_alt is null or char_length(image_alt) <= 200),
  add column size_label   text check (size_label is null or char_length(size_label) <= 20),
  add column archived_at  timestamptz;
alter table public.products
  add constraint products_category_fkey foreign key (category)
      references public.categories (name) on update cascade;

-- public_catalogue read "published": recreate it with "listed", same meaning.
create or replace view public.public_catalogue
as
select
  p.site_id,
  p.name,
  p.category,
  p.unit,
  case when p.price_visible then p.current_price end as price,
  case when p.price_visible then p.price_updated_at end as price_updated_at
from public.products p
where p.listed and p.archived_at is null;
comment on view public.public_catalogue is
  'Kept until pull request 2 replaces it with release_for_build. Listed products only, prices only where shown.';
grant select on public.public_catalogue to anon, authenticated;

-- Fill the new fields from products.json (the website's file, with the
-- 20 mm rods of PR #46 first in each rods tab). Order is the website's order.
-- Products a database doesn't have are simply skipped.
select set_config('tcp.catalogue_confirm', 'on', false);
update public.products p
   set sort_order = v.sort_order, image_path = v.image_path,
       image_alt = v.image_alt, size_label = v.size_label
  from (values
    ('c1', 10, '/images/products/supacem-32-5.webp', 'Supacem Supa Fast 32.5R bag, green and kraft brown', null),
    ('c2', 20, '/images/products/supacem-42-5.webp', 'Supacem Supa Power 42.5R bag, kraft brown with black panel', null),
    ('c3', 30, '/images/products/dzata-42-5.webp', 'Dzata 42.5R bag, kraft brown with black and white lion panel', null),
    ('c4', 40, '/images/products/ghacem-waterproof-42-5.webp', 'Ghacem Super Strong Waterproof 42.5N bag, black and yellow panel with blue waves', null),
    ('i7', 5, null, null, '20 mm'),
    ('i1', 10, null, null, '16 mm'),
    ('i2', 20, null, null, '14 mm'),
    ('i3', 30, null, null, '12 mm'),
    ('i4', 40, null, null, '11.5 mm'),
    ('i5', 50, null, null, '10 mm'),
    ('i6', 60, null, null, '8 mm'),
    ('j7', 5, null, null, '20 mm'),
    ('j1', 10, null, null, '16 mm'),
    ('j2', 20, null, null, '14 mm'),
    ('j3', 30, null, null, '12 mm'),
    ('j4', 40, null, null, '11.5 mm'),
    ('j5', 50, null, null, '10 mm'),
    ('j6', 60, null, null, '8 mm'),
    ('i8', 10, '/images/products/binding-wire.webp', 'Coil of black annealed binding wire', null)
  ) as v(site_id, sort_order, image_path, image_alt, size_label)
 where p.site_id = v.site_id;
select set_config('tcp.catalogue_confirm', '', false);


-- -----------------------------------------------------------------------------
-- 3. The live-values guard
--    Invoices read public.products. Its live values (everything a customer
--    or an invoice sees) may only change inside the confirmation step, which
--    sets tcp.catalogue_confirm for its own transaction. That step arrives in
--    pull request 2, so until then no function, and no owner, can change
--    them. The browser has no write access to these tables at all; this
--    guard also stops any other function from writing them by mistake.
-- -----------------------------------------------------------------------------
create function tcp_private.guard_live_catalogue()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(current_setting('tcp.catalogue_confirm', true), '') <> 'on' then
    raise exception 'Live catalogue values change only when a release is confirmed live on the website'
      using hint = 'Save a draft and publish a release instead';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;
create trigger products_live_guard before insert or update on public.products
  for each row execute function tcp_private.guard_live_catalogue();
create trigger categories_live_guard before insert or update or delete on public.categories
  for each row execute function tcp_private.guard_live_catalogue();
create trigger audit_categories after insert or update or delete on public.categories
  for each row execute function tcp_private.write_audit();


-- -----------------------------------------------------------------------------
-- 4. Drafts and the history of every draft edit
-- -----------------------------------------------------------------------------
-- Every change to a draft, for good: who, when, from what, to what, why.
-- new_value null means the draft was discarded (back to the live value).
create table public.catalogue_draft_edits (
  id                  bigint generated always as identity primary key,
  target              text not null check (target in ('product', 'category')),
  product_id          bigint references public.products (id),
  category_id         bigint references public.categories (id),
  field               text not null,
  old_value           jsonb,          -- the draft (or live) value before this edit
  new_value           jsonb,          -- the new draft value; null = discarded
  live_value          jsonb,          -- the live value at the time, for the record
  reason              text check (reason is null or char_length(reason) <= 300),
  edited_by           uuid,
  edited_at           timestamptz not null default now(),
  request_id          uuid not null,
  request_fingerprint text not null,
  check ((target = 'product') = (product_id is not null)),
  check ((target = 'category') = (category_id is not null))
);
-- One request id makes at most one edit per field per product or category
-- (a bulk price change uses one request id for many products).
create unique index catalogue_draft_edits_request_unique
  on public.catalogue_draft_edits (request_id, target, coalesce(product_id, 0), coalesce(category_id, 0), field);
create index catalogue_draft_edits_product on public.catalogue_draft_edits (product_id, id);
create index catalogue_draft_edits_category on public.catalogue_draft_edits (category_id, id);

-- The price edits on their own (the design's price_draft_edits).
create view public.price_draft_edits
with (security_invoker = true)
as
select id, product_id, (old_value #>> '{}')::numeric as old_price,
       (new_value #>> '{}')::numeric as new_price,
       (live_value #>> '{}')::numeric as live_price,
       reason, edited_by, edited_at
  from public.catalogue_draft_edits
 where target = 'product' and field = 'price';

-- Pending changes, one row per field, each with the edit that set it, so a
-- release can later clear exactly the drafts it included (design section 4).
create table public.product_drafts (
  product_id  bigint not null references public.products (id),
  field       text not null,
  value       jsonb not null,
  edit_id     bigint not null references public.catalogue_draft_edits (id),
  primary key (product_id, field)
);
create table public.category_drafts (
  category_id bigint not null references public.categories (id),
  field       text not null,
  value       jsonb not null,
  edit_id     bigint not null references public.catalogue_draft_edits (id),
  primary key (category_id, field)
);

-- Changes that went live: one row per product field per confirmed release.
-- Written only by pull request 2's confirmation step.
create table public.price_changes (
  id            bigint generated always as identity primary key,
  product_id    bigint not null references public.products (id),
  release_id    bigint not null,
  old_price     numeric(12, 2) not null,
  new_price     numeric(12, 2) not null,
  from_edit_id  bigint references public.catalogue_draft_edits (id),
  published_by  uuid,
  live_at       timestamptz not null,
  unique (product_id, release_id)
);

-- Append-only: draft edits and price changes are never edited or deleted.
create function tcp_private.guard_append_only()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception '% is a permanent record: it can never be changed or deleted', tg_table_name;
end;
$$;
create trigger catalogue_draft_edits_append_only before update or delete on public.catalogue_draft_edits
  for each row execute function tcp_private.guard_append_only();
create trigger catalogue_draft_edits_no_truncate before truncate on public.catalogue_draft_edits
  for each statement execute function tcp_private.guard_append_only();
create trigger price_changes_append_only before update or delete on public.price_changes
  for each row execute function tcp_private.guard_append_only();
create trigger price_changes_no_truncate before truncate on public.price_changes
  for each statement execute function tcp_private.guard_append_only();


-- -----------------------------------------------------------------------------
-- 5. Releases, publish requests and what the website shows
-- -----------------------------------------------------------------------------
create table public.catalogue_releases (
  id                  bigint generated always as identity primary key,
  release_no          integer not null unique check (release_no > 0),
  -- The whole catalogue as published: {categories: [...], products: [...]}.
  catalogue           jsonb not null,
  -- sha256 of {"release": release_no, "catalogue": catalogue}.
  fingerprint         text not null check (fingerprint ~ '^[0-9a-f]{64}$'),
  -- The drafts this release includes: [{target, id, field, edit_id}].
  included_edits      jsonb not null default '[]',
  note                text not null check (length(trim(note)) > 0 and char_length(note) <= 200),
  brought_back_from   integer references public.catalogue_releases (release_no),
  published_by        uuid,
  published_at        timestamptz not null default now(),
  request_id          uuid unique,
  request_fingerprint text
);
comment on table public.catalogue_releases is
  'Every catalogue release, exactly as published. Never changed or deleted.';

create function tcp_private.guard_release()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  raise exception 'A release can never be changed or deleted';
end;
$$;
create trigger catalogue_releases_immutable before update or delete on public.catalogue_releases
  for each row execute function tcp_private.guard_release();
create trigger catalogue_releases_no_truncate before truncate on public.catalogue_releases
  for each statement execute function tcp_private.guard_release();

-- The first design's requests named no release; they are kept, as "retired".
drop index if exists public.site_publish_one_pending;
drop index if exists public.site_publish_one_sending;
alter table public.site_publish_requests
  drop constraint site_publish_requests_status_check;
-- Their old state is kept in legacy_status (the removal script puts it back).
alter table public.site_publish_requests add column legacy_status text;
update public.site_publish_requests set legacy_status = status, status = 'retired' where true;
alter table public.site_publish_requests
  alter column reason drop not null,
  alter column status set default 'queued',
  add column release_id            bigint unique references public.catalogue_releases (id),
  add column requested_by          uuid,
  add column superseded_by_release integer references public.catalogue_releases (release_no),
  add column started_at            timestamptz,
  add column github_run_id         bigint,
  add column github_run_url        text,
  add column github_result         text,
  add column confirmed_at          timestamptz,
  add constraint site_publish_requests_status_check
      check (status in ('queued', 'superseded', 'building', 'unresolved', 'live', 'failed', 'retired')),
  add constraint site_publish_requests_release_check
      check (release_id is not null or status = 'retired');
-- At most one release waiting, and at most one in flight, at any moment.
create unique index site_publish_one_queued
  on public.site_publish_requests ((true)) where status = 'queued';
create unique index site_publish_one_in_flight
  on public.site_publish_requests ((true)) where status in ('building', 'unresolved');

-- A request's release never changes, and its state only moves forward:
-- queued -> superseded | building; building -> unresolved | live | failed;
-- unresolved -> live | failed; failed -> live (only on website evidence,
-- pull request 2). Live, superseded and retired are final.
create function tcp_private.guard_publish_request()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'DELETE' then
    raise exception 'Publish requests are never deleted';
  end if;
  if new.release_id is distinct from old.release_id then
    raise exception 'A publish request always keeps its release';
  end if;
  if new.status <> old.status and not (
       (old.status = 'queued'     and new.status in ('superseded', 'building'))
    or (old.status = 'building'   and new.status in ('unresolved', 'live', 'failed'))
    or (old.status = 'unresolved' and new.status in ('live', 'failed'))
    or (old.status = 'failed'     and new.status = 'live')) then
    raise exception 'A publish request cannot go from % to %', old.status, new.status;
  end if;
  return new;
end;
$$;
create trigger site_publish_requests_guard before update or delete on public.site_publish_requests
  for each row execute function tcp_private.guard_publish_request();
create trigger audit_site_publish_requests after insert or update on public.site_publish_requests
  for each row execute function tcp_private.write_audit();

-- What the website shows (one row).
create table public.site_live (
  id          integer primary key default 1 check (id = 1),
  release_id  bigint not null references public.catalogue_releases (id),
  since       timestamptz not null,
  how         text not null
);
create trigger site_live_guard before insert or update or delete on public.site_live
  for each row execute function tcp_private.guard_live_catalogue();
create trigger audit_site_live after insert or update on public.site_live
  for each row execute function tcp_private.write_audit();


-- -----------------------------------------------------------------------------
-- 6. The catalogue as a snapshot (what a release holds)
-- -----------------------------------------------------------------------------
-- Live values only, or live values with every draft laid over them.
-- Archived products are left out. Every other product is included, listed
-- or not, so the counter's rules can later use the same snapshot; pull
-- request 2's public reader leaves out unlisted products and hidden prices.
create function tcp_private.catalogue_snapshot(p_with_drafts boolean)
returns jsonb
language sql
stable
set search_path = ''
as $$
  with cats as (
    select c.id, c.name, c.banner,
           coalesce((select d.value from public.category_drafts d where p_with_drafts and d.category_id = c.id and d.field = 'note'),
                    to_jsonb(c.note)) as note,
           coalesce((select (d.value #>> '{}')::integer from public.category_drafts d where p_with_drafts and d.category_id = c.id and d.field = 'sort_order'),
                    c.sort_order) as sort_order,
           coalesce((select (d.value #>> '{}')::boolean from public.category_drafts d where p_with_drafts and d.category_id = c.id and d.field = 'listed'),
                    c.listed) as listed
      from public.categories c
  ), prods as (
    select p.id, p.site_id,
           coalesce((select d.value #>> '{}' from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'name'), p.name) as name,
           coalesce((select d.value #>> '{}' from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'category'), p.category) as category,
           coalesce((select d.value #>> '{}' from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'unit'), p.unit) as unit,
           coalesce((select (d.value #>> '{}')::numeric from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'price'), p.current_price) as price,
           coalesce((select (d.value #>> '{}')::boolean from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'show_price'), p.price_visible) as show_price,
           coalesce((select d.value #>> '{}' from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'availability'), p.availability) as availability,
           coalesce((select (d.value #>> '{}')::boolean from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'listed'), p.listed) as listed,
           coalesce((select d.value from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'description'), to_jsonb(p.description)) as description,
           coalesce((select (d.value #>> '{}')::integer from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'sort_order'), p.sort_order) as sort_order,
           coalesce((select d.value from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'image_alt'), to_jsonb(p.image_alt)) as image_alt,
           coalesce((select d.value from public.product_drafts d where p_with_drafts and d.product_id = p.id and d.field = 'size_label'), to_jsonb(p.size_label)) as size_label,
           p.image_path
      from public.products p
     where p.archived_at is null
  )
  select jsonb_build_object(
    'categories', coalesce((select jsonb_agg(jsonb_build_object(
        'name', c.name, 'sort_order', c.sort_order, 'note', c.note,
        'banner', c.banner, 'listed', c.listed) order by c.sort_order, c.name) from cats c), '[]'),
    'products', coalesce((select jsonb_agg(jsonb_build_object(
        'site_id', p.site_id, 'name', p.name, 'category', p.category, 'unit', p.unit,
        'price', round(p.price, 2), 'show_price', p.show_price, 'availability', p.availability,
        'listed', p.listed, 'description', p.description, 'sort_order', p.sort_order,
        'image', p.image_path, 'image_alt', p.image_alt, 'size', p.size_label)
        order by c.sort_order, c.name, p.sort_order, p.site_id)
        from prods p join cats c on c.name = p.category), '[]'));
$$;

create function tcp_private.release_fingerprint(p_release_no integer, p_catalogue jsonb)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(sha256(convert_to(
    jsonb_build_object('release', p_release_no, 'catalogue', p_catalogue)::text, 'UTF8')), 'hex');
$$;

-- Release 1: the catalogue as it is now, which is what the website shows.
-- Runs once, when the price list exists (on tcp-test now; in local test
-- databases from seed.sql, after the starting price list is loaded).
create function tcp_private.adopt_catalogue_baseline()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  snap jsonb;
  rel  public.catalogue_releases;
begin
  if exists (select 1 from public.catalogue_releases) or not exists (select 1 from public.products) then
    return;
  end if;
  snap := tcp_private.catalogue_snapshot(false);
  insert into public.catalogue_releases (release_no, catalogue, fingerprint, note)
  values (1, snap, tcp_private.release_fingerprint(1, snap),
          'Starting catalogue: what thecementpeople.com showed when catalogue publishing began')
  returning * into rel;
  perform set_config('tcp.catalogue_confirm', 'on', true);
  insert into public.site_live (release_id, since, how)
  values (rel.id, now(), 'baseline');
  perform set_config('tcp.catalogue_confirm', '', true);
end;
$$;
select tcp_private.adopt_catalogue_baseline();


-- -----------------------------------------------------------------------------
-- 7. The emergency notice (live without a build; the website starts reading
--    it in pull request 2)
-- -----------------------------------------------------------------------------
create table public.site_notice (
  id         integer primary key default 1 check (id = 1),
  message    text check (message is null or char_length(message) <= 140),
  is_on      boolean not null default false,
  ends_at    timestamptz,
  set_by     uuid,
  set_at     timestamptz,
  check (not is_on or (message is not null and length(trim(message)) > 0))
);
insert into public.site_notice default values;
create table public.site_notice_changes (
  id                  bigint generated always as identity primary key,
  message             text,
  is_on               boolean not null,
  ends_at             timestamptz,
  set_by              uuid,
  set_at              timestamptz not null default now(),
  request_id          uuid not null unique,
  request_fingerprint text not null
);
create trigger site_notice_changes_append_only before update or delete on public.site_notice_changes
  for each row execute function tcp_private.guard_append_only();
create trigger site_notice_changes_no_truncate before truncate on public.site_notice_changes
  for each statement execute function tcp_private.guard_append_only();
create trigger site_notice_no_delete before delete on public.site_notice
  for each row execute function tcp_private.guard_append_only();
create trigger audit_site_notice after update on public.site_notice
  for each row execute function tcp_private.write_audit();


-- -----------------------------------------------------------------------------
-- 8. Backup records (design section 7: created, verified, restore-tested)
-- -----------------------------------------------------------------------------
create table public.backup_events (
  id                  bigint generated always as identity primary key,
  kind                text not null check (kind in ('created', 'verified', 'restore_tested')),
  passed              boolean not null,
  happened_at         timestamptz not null,
  evidence            text not null check (length(trim(evidence)) > 0 and char_length(evidence) <= 2000),
  recorded_by         uuid,
  recorded_at         timestamptz not null default now(),
  request_id          uuid not null unique,
  request_fingerprint text not null
);
create trigger backup_events_append_only before update or delete on public.backup_events
  for each row execute function tcp_private.guard_append_only();
create trigger backup_events_no_truncate before truncate on public.backup_events
  for each statement execute function tcp_private.guard_append_only();


-- -----------------------------------------------------------------------------
-- 9. Field rules: which fields can be drafted, and what a value must be
-- -----------------------------------------------------------------------------
-- The live value of a product field, as jsonb.
create function tcp_private.product_live_value(p public.products, p_field text)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select case p_field
    when 'price'        then to_jsonb(round(p.current_price, 2))
    when 'name'         then to_jsonb(p.name)
    when 'unit'         then to_jsonb(p.unit)
    when 'category'     then to_jsonb(p.category)
    when 'listed'       then to_jsonb(p.listed)
    when 'availability' then to_jsonb(p.availability)
    when 'show_price'   then to_jsonb(p.price_visible)
    when 'description'  then coalesce(to_jsonb(p.description), 'null'::jsonb)
    when 'sort_order'   then to_jsonb(p.sort_order)
    when 'image_alt'    then coalesce(to_jsonb(p.image_alt), 'null'::jsonb)
    when 'size_label'   then coalesce(to_jsonb(p.size_label), 'null'::jsonb)
  end;
$$;

-- Check and tidy a proposed product value. Returns it in stored form
-- (jsonb 'null' for an emptied optional text), or raises a plain message.
create function tcp_private.clean_product_value(p public.products, p_field text, p_value jsonb)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  t   text;
  n   numeric;
begin
  if p_value is null then
    raise exception 'A value is needed';
  end if;
  if p_field in ('name', 'unit', 'category', 'availability', 'description', 'image_alt', 'size_label') then
    if jsonb_typeof(p_value) = 'null' then
      t := null;
    elsif jsonb_typeof(p_value) = 'string' then
      t := nullif(trim(regexp_replace(p_value #>> '{}', '\s+', ' ', 'g')), '');
    else
      raise exception 'That value must be text';
    end if;
  end if;
  case p_field
    when 'price' then
      if jsonb_typeof(p_value) <> 'number' then
        raise exception 'The price must be a number';
      end if;
      n := (p_value #>> '{}')::numeric;
      if n <= 0 then
        raise exception 'The price must be more than zero';
      end if;
      if n > 1000000 then
        raise exception 'The price must be at most GH₵1,000,000';
      end if;
      if n <> round(n, 2) then
        raise exception 'The price can have at most two decimal places (pesewas)';
      end if;
      return to_jsonb(round(n, 2));
    when 'name' then
      if t is null or char_length(t) > 80 then
        raise exception 'The name must be 1 to 80 characters';
      end if;
      if exists (select 1 from public.products o where o.id <> p.id and o.archived_at is null
                    and lower(o.name) = lower(t) and o.category = p.category) then
        raise exception 'Another product in this category already has that name';
      end if;
      return to_jsonb(t);
    when 'unit' then
      if t is null or char_length(t) > 40 then
        raise exception 'The unit must be 1 to 40 characters';
      end if;
      return to_jsonb(t);
    when 'category' then
      if t is null or not exists (select 1 from public.categories c where c.name = t) then
        raise exception 'Choose one of the existing categories';
      end if;
      return to_jsonb(t);
    when 'availability' then
      if t is null or t not in ('available', 'on_request', 'unavailable') then
        raise exception 'Availability must be Available, On request or Unavailable';
      end if;
      return to_jsonb(t);
    when 'listed', 'show_price' then
      if jsonb_typeof(p_value) <> 'boolean' then
        raise exception 'That value must be yes or no';
      end if;
      return p_value;
    when 'description' then
      if t is not null and char_length(t) > 300 then
        raise exception 'The description can be at most 300 characters';
      end if;
      return coalesce(to_jsonb(t), 'null'::jsonb);
    when 'sort_order' then
      if jsonb_typeof(p_value) <> 'number' or (p_value #>> '{}')::numeric <> trunc((p_value #>> '{}')::numeric)
         or (p_value #>> '{}')::numeric not between 0 and 9999 then
        raise exception 'The display order must be a whole number from 0 to 9999';
      end if;
      return to_jsonb((p_value #>> '{}')::integer);
    when 'image_alt' then
      if p.image_path is null then
        raise exception 'This product has no photo, so it has no photo description';
      end if;
      if t is null or char_length(t) > 200 then
        raise exception 'The photo description must be 1 to 200 characters';
      end if;
      return to_jsonb(t);
    when 'size_label' then
      if t is not null and char_length(t) > 20 then
        raise exception 'The size tag can be at most 20 characters';
      end if;
      return coalesce(to_jsonb(t), 'null'::jsonb);
    else
      raise exception 'Unknown product field: %', p_field;
  end case;
end;
$$;

create function tcp_private.category_live_value(c public.categories, p_field text)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select case p_field
    when 'note'       then coalesce(to_jsonb(c.note), 'null'::jsonb)
    when 'sort_order' then to_jsonb(c.sort_order)
    when 'listed'     then to_jsonb(c.listed)
  end;
$$;

create function tcp_private.clean_category_value(p_field text, p_value jsonb)
returns jsonb
language plpgsql
immutable
set search_path = ''
as $$
declare
  t text;
begin
  if p_value is null then
    raise exception 'A value is needed';
  end if;
  case p_field
    when 'note' then
      if jsonb_typeof(p_value) = 'null' then
        return 'null'::jsonb;
      elsif jsonb_typeof(p_value) <> 'string' then
        raise exception 'The note must be text';
      end if;
      t := nullif(trim(regexp_replace(p_value #>> '{}', '\s+', ' ', 'g')), '');
      if t is not null and char_length(t) > 200 then
        raise exception 'The note can be at most 200 characters';
      end if;
      return coalesce(to_jsonb(t), 'null'::jsonb);
    when 'sort_order' then
      if jsonb_typeof(p_value) <> 'number' or (p_value #>> '{}')::numeric <> trunc((p_value #>> '{}')::numeric)
         or (p_value #>> '{}')::numeric not between 0 and 9999 then
        raise exception 'The display order must be a whole number from 0 to 9999';
      end if;
      return to_jsonb((p_value #>> '{}')::integer);
    when 'listed' then
      if jsonb_typeof(p_value) <> 'boolean' then
        raise exception 'That value must be yes or no';
      end if;
      return p_value;
    else
      raise exception 'Unknown category field: %', p_field;
  end case;
end;
$$;

-- One lock for the whole catalogue: draft edits share it, publishing takes
-- it alone, so a release always captures a consistent set of drafts.
create function tcp_private.catalogue_lock(p_exclusive boolean)
returns void
language plpgsql
set search_path = ''
as $$
begin
  if p_exclusive then
    perform pg_advisory_xact_lock(7106201128);
  else
    perform pg_advisory_xact_lock_shared(7106201128);
  end if;
end;
$$;

-- Record one draft edit and set (or clear) the draft. Shared by the product
-- functions below. Returns true when something changed.
create function tcp_private.put_product_draft(
  p            public.products,
  p_field      text,
  p_new        jsonb,      -- cleaned value; null = discard the draft
  p_reason     text,
  p_request_id uuid,
  p_fp         text
)
returns boolean
language plpgsql
security definer
set search_path = ''
as $$
declare
  live    jsonb := tcp_private.product_live_value(p, p_field);
  current public.product_drafts;
  before  jsonb;
  target  jsonb;
  eid     bigint;
begin
  select * into current from public.product_drafts where product_id = p.id and field = p_field;
  before := coalesce(current.value, live);
  -- A draft equal to the live value is no draft at all.
  target := case when p_new is null or p_new = live then null else p_new end;
  if target is not distinct from current.value then
    return false;
  end if;
  insert into public.catalogue_draft_edits (target, product_id, field, old_value, new_value, live_value,
                                            reason, edited_by, request_id, request_fingerprint)
  values ('product', p.id, p_field, before, target, live, nullif(trim(p_reason), ''),
          auth.uid(), p_request_id, p_fp)
  returning id into eid;
  if target is null then
    delete from public.product_drafts where product_id = p.id and field = p_field;
  else
    insert into public.product_drafts (product_id, field, value, edit_id)
    values (p.id, p_field, target, eid)
    on conflict (product_id, field) do update set value = excluded.value, edit_id = excluded.edit_id;
  end if;
  return true;
end;
$$;

-- A product's live values, its drafts and its waiting state, for the screen.
create function tcp_private.product_view(p public.products)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', p.id, 'site_id', p.site_id, 'name', p.name, 'category', p.category, 'unit', p.unit,
    'price', round(p.current_price, 2), 'show_price', p.price_visible, 'listed', p.listed,
    'availability', p.availability, 'description', p.description, 'sort_order', p.sort_order,
    'image', p.image_path, 'image_alt', p.image_alt, 'size_label', p.size_label,
    'price_updated_at', p.price_updated_at,
    'drafts', coalesce((select jsonb_object_agg(d.field, d.value) from public.product_drafts d
                         where d.product_id = p.id), '{}'::jsonb));
$$;


-- -----------------------------------------------------------------------------
-- 10. What the Back Office calls
--     Owner only for every change (design decision 4: owner drafts prices to
--     start). Every staff member can look.
-- -----------------------------------------------------------------------------

-- The whole catalogue with drafts, for the Catalogue tab.
create function public.catalogue_state()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  return jsonb_build_object(
    'categories', coalesce((select jsonb_agg(jsonb_build_object(
        'id', c.id, 'name', c.name, 'sort_order', c.sort_order, 'note', c.note, 'listed', c.listed,
        'has_banner', c.banner is not null,
        'drafts', coalesce((select jsonb_object_agg(d.field, d.value) from public.category_drafts d
                             where d.category_id = c.id), '{}'::jsonb))
        order by c.sort_order, c.name) from public.categories c), '[]'),
    'products', coalesce((select jsonb_agg(tcp_private.product_view(p) order by c.sort_order, c.name, p.sort_order, p.site_id)
        from public.products p join public.categories c on c.name = p.category
        where p.archived_at is null), '[]'),
    'draft_count', (select count(*) from public.product_drafts) + (select count(*) from public.category_drafts));
end;
$$;

-- Draft one change to one product field.
create function public.draft_product_change(
  p_product_id bigint,
  p_field      text,
  p_value      jsonb,
  p_reason     text default null,
  p_request_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  p       public.products;
  cleaned jsonb;
  fp      text;
  prior   public.catalogue_draft_edits;
  changed boolean;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_field = 'price' and (p_reason is null or length(trim(p_reason)) = 0) then
    raise exception 'Say why the price is changing';
  end if;
  if p_reason is not null and char_length(trim(p_reason)) > 300 then
    raise exception 'The reason can be at most 300 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'draft_product_change', 'product', p_product_id,
          'field', p_field, 'value', p_value, 'reason', nullif(trim(p_reason), ''))::text, 'UTF8')), 'hex');
  select * into prior from public.catalogue_draft_edits where request_id = p_request_id limit 1;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different change';
    end if;
    return jsonb_build_object('changed', true, 'replayed', true,
      'product', (select tcp_private.product_view(x) from public.products x where x.id = p_product_id));
  end if;
  perform tcp_private.catalogue_lock(false);
  select * into p from public.products where id = p_product_id for update;
  if not found then
    raise exception 'Unknown product';
  end if;
  if p.archived_at is not null then
    raise exception 'This product is archived';
  end if;
  cleaned := tcp_private.clean_product_value(p, p_field, p_value);
  changed := tcp_private.put_product_draft(p, p_field, cleaned, p_reason, p_request_id, fp);
  return jsonb_build_object('changed', changed, 'replayed', false,
    'product', (select tcp_private.product_view(x) from public.products x where x.id = p.id));
end;
$$;

-- Discard drafts: one field, or (p_field null) every draft of the product.
create function public.discard_product_drafts(
  p_product_id bigint,
  p_field      text default null,
  p_request_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  p     public.products;
  fp    text;
  prior public.catalogue_draft_edits;
  d     record;
  n     integer := 0;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'discard_product_drafts', 'product', p_product_id,
          'field', p_field)::text, 'UTF8')), 'hex');
  select * into prior from public.catalogue_draft_edits where request_id = p_request_id limit 1;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different change';
    end if;
    return jsonb_build_object('discarded', (select count(*) from public.catalogue_draft_edits where request_id = p_request_id),
      'replayed', true,
      'product', (select tcp_private.product_view(x) from public.products x where x.id = p_product_id));
  end if;
  perform tcp_private.catalogue_lock(false);
  select * into p from public.products where id = p_product_id for update;
  if not found then
    raise exception 'Unknown product';
  end if;
  for d in select field from public.product_drafts
            where product_id = p.id and (p_field is null or field = p_field) order by field loop
    if tcp_private.put_product_draft(p, d.field, null, 'Draft discarded', p_request_id, fp) then
      n := n + 1;
    end if;
  end loop;
  return jsonb_build_object('discarded', n, 'replayed', false,
    'product', (select tcp_private.product_view(x) from public.products x where x.id = p.id));
end;
$$;

-- Change several prices at once: add or take away an amount, or a percentage.
-- Works from each product's current draft price (or live price).
create function public.draft_bulk_price_change(
  p_product_ids bigint[],
  p_mode        text,
  p_amount      numeric,
  p_reason      text,
  p_request_id  uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp      text;
  ids     bigint[];
  p       public.products;
  base    numeric;
  newp    numeric;
  n       integer := 0;
  prior   public.catalogue_draft_edits;
  results jsonb := '[]';
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_mode is null or p_mode not in ('amount', 'percent') then
    raise exception 'Choose an amount or a percentage';
  end if;
  if p_amount is null or p_amount = 0 then
    raise exception 'Give the amount to add or take away';
  end if;
  if p_mode = 'percent' and abs(p_amount) > 100 then
    raise exception 'A percentage change can be at most 100%%';
  end if;
  if p_mode = 'amount' and p_amount <> round(p_amount, 2) then
    raise exception 'The amount can have at most two decimal places (pesewas)';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Say why the prices are changing';
  end if;
  if char_length(trim(p_reason)) > 300 then
    raise exception 'The reason can be at most 300 characters';
  end if;
  select array_agg(distinct x order by x) into ids from unnest(p_product_ids) x where x is not null;
  if ids is null then
    raise exception 'Choose at least one product';
  end if;
  if array_length(ids, 1) > 200 then
    raise exception 'At most 200 products at once';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'draft_bulk_price_change', 'ids', to_jsonb(ids),
          'mode', p_mode, 'amount', p_amount, 'reason', trim(p_reason))::text, 'UTF8')), 'hex');
  select * into prior from public.catalogue_draft_edits where request_id = p_request_id limit 1;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different change';
    end if;
    return jsonb_build_object('changed', (select count(*) from public.catalogue_draft_edits where request_id = p_request_id),
                              'replayed', true);
  end if;
  perform tcp_private.catalogue_lock(false);
  -- Check every product first, so either all prices change or none does.
  for p in select * from public.products where id = any(ids) order by id for update loop
    if p.archived_at is not null then
      raise exception '% is archived', p.name;
    end if;
    base := coalesce((select (d.value #>> '{}')::numeric from public.product_drafts d
                       where d.product_id = p.id and d.field = 'price'), p.current_price);
    newp := case p_mode when 'amount' then base + p_amount
                        else round(base * (1 + p_amount / 100), 2) end;
    if newp <= 0 then
      raise exception '% would cost GH₵0 or less: no price can be zero or below', p.name;
    end if;
    if newp > 1000000 then
      raise exception '% would cost more than GH₵1,000,000', p.name;
    end if;
    results := results || jsonb_build_object('id', p.id, 'price', newp);
  end loop;
  if jsonb_array_length(results) <> array_length(ids, 1) then
    raise exception 'Unknown product in the list';
  end if;
  for p in select * from public.products where id = any(ids) order by id loop
    newp := (select (r ->> 'price')::numeric from jsonb_array_elements(results) r where (r ->> 'id')::bigint = p.id);
    if tcp_private.put_product_draft(p, 'price', to_jsonb(round(newp, 2)), p_reason, p_request_id, fp) then
      n := n + 1;
    end if;
  end loop;
  return jsonb_build_object('changed', n, 'replayed', false);
end;
$$;

-- Draft one change to one category field (note, display order, listed).
create function public.draft_category_change(
  p_category_id bigint,
  p_field       text,
  p_value       jsonb,
  p_request_id  uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  c       public.categories;
  cleaned jsonb;
  live    jsonb;
  current public.category_drafts;
  target  jsonb;
  fp      text;
  prior   public.catalogue_draft_edits;
  eid     bigint;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'draft_category_change', 'category', p_category_id,
          'field', p_field, 'value', p_value)::text, 'UTF8')), 'hex');
  select * into prior from public.catalogue_draft_edits where request_id = p_request_id limit 1;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different change';
    end if;
    return jsonb_build_object('changed', true, 'replayed', true);
  end if;
  perform tcp_private.catalogue_lock(false);
  select * into c from public.categories where id = p_category_id for update;
  if not found then
    raise exception 'Unknown category';
  end if;
  cleaned := tcp_private.clean_category_value(p_field, p_value);
  live := tcp_private.category_live_value(c, p_field);
  select * into current from public.category_drafts where category_id = c.id and field = p_field;
  target := case when cleaned = live then null else cleaned end;
  if target is not distinct from current.value then
    return jsonb_build_object('changed', false, 'replayed', false);
  end if;
  insert into public.catalogue_draft_edits (target, category_id, field, old_value, new_value, live_value,
                                            edited_by, request_id, request_fingerprint)
  values ('category', c.id, p_field, coalesce(current.value, live), target, live, auth.uid(), p_request_id, fp)
  returning id into eid;
  if target is null then
    delete from public.category_drafts where category_id = c.id and field = p_field;
  else
    insert into public.category_drafts (category_id, field, value, edit_id)
    values (c.id, p_field, target, eid)
    on conflict (category_id, field) do update set value = excluded.value, edit_id = excluded.edit_id;
  end if;
  return jsonb_build_object('changed', true, 'replayed', false);
end;
$$;

-- A product's history: every draft edit, and the changes that went live.
create function public.product_history(p_product_id bigint)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  if not exists (select 1 from public.products where id = p_product_id) then
    raise exception 'Unknown product';
  end if;
  return jsonb_build_object(
    'edits', coalesce((select jsonb_agg(jsonb_build_object(
        'id', e.id, 'field', e.field, 'old_value', e.old_value, 'new_value', e.new_value,
        'live_value', e.live_value, 'reason', e.reason, 'edited_at', e.edited_at,
        'edited_by', coalesce(s.full_name, 'Unknown'),
        'release_no', (select min(r.release_no) from public.catalogue_releases r
                        where r.included_edits @> jsonb_build_array(jsonb_build_object('edit_id', e.id))))
        order by e.id desc)
        from public.catalogue_draft_edits e left join public.staff s on s.user_id = e.edited_by
        where e.product_id = p_product_id), '[]'),
    'live_changes', coalesce((select jsonb_agg(jsonb_build_object(
        'old_price', pc.old_price, 'new_price', pc.new_price, 'live_at', pc.live_at,
        'release_no', r.release_no, 'from_edit_id', pc.from_edit_id) order by pc.id desc)
        from public.price_changes pc join public.catalogue_releases r on r.id = pc.release_id
        where pc.product_id = p_product_id), '[]'));
end;
$$;

-- What changes between two catalogues, in plain rows for the screen.
create function tcp_private.catalogue_diff(p_from jsonb, p_to jsonb)
returns jsonb
language sql
immutable
set search_path = ''
as $$
  with a as (select x ->> 'site_id' as k, x from jsonb_array_elements(p_from -> 'products') x),
       b as (select x ->> 'site_id' as k, x from jsonb_array_elements(p_to -> 'products') x),
       ca as (select x ->> 'name' as k, x from jsonb_array_elements(p_from -> 'categories') x),
       cb as (select x ->> 'name' as k, x from jsonb_array_elements(p_to -> 'categories') x)
  select coalesce(jsonb_agg(row order by ord, name, field), '[]') from (
    select 1 as ord, 'product' as kind, b.k as site_id, b.x ->> 'name' as name, f.key as field,
           a.x -> f.key as old_value, f.value as new_value, jsonb_build_object(
             'kind', 'product', 'site_id', b.k, 'name', b.x ->> 'name', 'field', f.key,
             'old', a.x -> f.key, 'new', f.value) as row
      from b join a on a.k = b.k, jsonb_each(b.x) f
     where f.key not in ('site_id') and a.x -> f.key is distinct from f.value
    union all
    select 2, 'category', cb.k, cb.k, f.key, ca.x -> f.key, f.value, jsonb_build_object(
             'kind', 'category', 'name', cb.k, 'field', f.key, 'old', ca.x -> f.key, 'new', f.value)
      from cb join ca on ca.k = cb.k, jsonb_each(cb.x) f
     where f.key not in ('name') and ca.x -> f.key is distinct from f.value
  ) t;
$$;

-- The release Publish would make now: the catalogue with every draft, and
-- what changes against the website's release. Nothing is saved.
create function public.preview_release()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  snap jsonb := tcp_private.catalogue_snapshot(true);
  live jsonb;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select r.catalogue into live from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  return jsonb_build_object('catalogue', snap,
                            'changes', tcp_private.catalogue_diff(coalesce(live, snap), snap),
                            'draft_count', (select count(*) from public.product_drafts) + (select count(*) from public.category_drafts));
end;
$$;

-- Make a release and queue it. Shared by publish_release and
-- bring_back_release; the caller holds the exclusive catalogue lock.
create function tcp_private.make_release(
  p_catalogue    jsonb,
  p_included     jsonb,
  p_note         text,
  p_brought_back integer,
  p_request_id   uuid,
  p_fp           text
)
returns public.catalogue_releases
language plpgsql
security definer
set search_path = ''
as $$
declare
  no  integer;
  rel public.catalogue_releases;
begin
  select coalesce(max(release_no), 0) + 1 into no from public.catalogue_releases;
  insert into public.catalogue_releases (release_no, catalogue, fingerprint, included_edits, note,
                                         brought_back_from, published_by, request_id, request_fingerprint)
  values (no, p_catalogue, tcp_private.release_fingerprint(no, p_catalogue), p_included, trim(p_note),
          p_brought_back, auth.uid(), p_request_id, p_fp)
  returning * into rel;
  -- A release still only waiting is replaced: the new one contains all of
  -- its drafts too (case A in design section 5). A release already in flight
  -- is never touched; the new one waits behind it (case B).
  update public.site_publish_requests
     set status = 'superseded', superseded_by_release = rel.release_no, finished_at = now()
   where status = 'queued';
  insert into public.site_publish_requests (release_id, status, requested_at, requested_by, reason)
  values (rel.id, 'queued', clock_timestamp(), auth.uid(), 'Release ' || rel.release_no);
  return rel;
end;
$$;

-- Publish: make a release of every waiting draft (owner). In pull request 1
-- it is queued and waits there: nothing is sent to the website and no live
-- value changes.
create function public.publish_release(p_note text, p_request_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp       text;
  rel      public.catalogue_releases;
  snap     jsonb;
  included jsonb;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_note is null or length(trim(p_note)) = 0 then
    raise exception 'Add a short note saying what this release changes';
  end if;
  if char_length(trim(p_note)) > 200 then
    raise exception 'The note can be at most 200 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'publish_release', 'note', trim(p_note))::text, 'UTF8')), 'hex');
  select * into rel from public.catalogue_releases where request_id = p_request_id;
  if found then
    if rel.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different release';
    end if;
    return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', true);
  end if;
  perform tcp_private.catalogue_lock(true);
  if not exists (select 1 from public.product_drafts) and not exists (select 1 from public.category_drafts) then
    raise exception 'Nothing to publish: no changes are waiting';
  end if;
  snap := tcp_private.catalogue_snapshot(true);
  -- A listed product must sit in a category that exists in the release.
  if exists (select 1 from jsonb_array_elements(snap -> 'products') x
              where not exists (select 1 from jsonb_array_elements(snap -> 'categories') c
                                 where c ->> 'name' = x ->> 'category')) then
    raise exception 'A product is in a category that does not exist';
  end if;
  included := coalesce((select jsonb_agg(jsonb_build_object('target', 'product', 'id', d.product_id,
                               'field', d.field, 'edit_id', d.edit_id) order by d.edit_id)
                          from public.product_drafts d), '[]')
           || coalesce((select jsonb_agg(jsonb_build_object('target', 'category', 'id', d.category_id,
                               'field', d.field, 'edit_id', d.edit_id) order by d.edit_id)
                          from public.category_drafts d), '[]');
  rel := tcp_private.make_release(snap, included, p_note, null, p_request_id, fp);
  return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', false);
end;
$$;

-- Bring back an earlier release: a NEW release with its catalogue, so the
-- history stays true. Drafts are left as they are.
create function public.bring_back_release(p_release_no integer, p_reason text, p_request_id uuid default null)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp   text;
  src  public.catalogue_releases;
  rel  public.catalogue_releases;
  live jsonb;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Say why this release is being brought back';
  end if;
  if char_length(trim(p_reason)) > 200 then
    raise exception 'The reason can be at most 200 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('op', 'bring_back_release', 'release', p_release_no,
          'reason', trim(p_reason))::text, 'UTF8')), 'hex');
  select * into rel from public.catalogue_releases where request_id = p_request_id;
  if found then
    if rel.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different release';
    end if;
    return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', true);
  end if;
  perform tcp_private.catalogue_lock(true);
  select * into src from public.catalogue_releases where release_no = p_release_no;
  if not found then
    raise exception 'There is no release %', p_release_no;
  end if;
  select r.catalogue into live from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  if src.catalogue = live then
    raise exception 'Release % is what the website shows already', p_release_no;
  end if;
  rel := tcp_private.make_release(src.catalogue, '[]', 'Brought back release ' || p_release_no || ': ' || trim(p_reason),
                                  p_release_no, p_request_id, fp);
  return jsonb_build_object('release_no', rel.release_no, 'fingerprint', rel.fingerprint, 'replayed', false);
end;
$$;

-- Releases, newest first, with their publishing state.
create function public.release_list(p_limit integer default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  return coalesce((select jsonb_agg(row order by release_no desc) from (
    select r.release_no, jsonb_build_object(
      'release_no', r.release_no, 'note', r.note, 'published_at', r.published_at,
      'published_by', coalesce(s.full_name, case when r.published_by is null then 'TCP' else 'Unknown' end),
      'fingerprint', r.fingerprint, 'brought_back_from', r.brought_back_from,
      'change_count', jsonb_array_length(r.included_edits),
      'status', case when l.release_id = r.id then 'live' else coalesce(q.status, 'earlier') end,
      'superseded_by', q.superseded_by_release) as row
      from public.catalogue_releases r
      left join public.staff s on s.user_id = r.published_by
      left join public.site_publish_requests q on q.release_id = r.id
      left join public.site_live l on true
     order by r.release_no desc
     limit greatest(1, least(coalesce(p_limit, 30), 200))) t), '[]');
end;
$$;

-- One release in full, with what it changed against the release before it.
create function public.release_detail(p_release_no integer)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  r    public.catalogue_releases;
  prev jsonb;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select * into r from public.catalogue_releases where release_no = p_release_no;
  if not found then
    raise exception 'There is no release %', p_release_no;
  end if;
  select catalogue into prev from public.catalogue_releases where release_no = p_release_no - 1;
  return jsonb_build_object('release_no', r.release_no, 'note', r.note, 'published_at', r.published_at,
    'fingerprint', r.fingerprint, 'catalogue', r.catalogue, 'brought_back_from', r.brought_back_from,
    'changes', case when prev is null then '[]'::jsonb else tcp_private.catalogue_diff(prev, r.catalogue) end);
end;
$$;

-- Switch the emergency notice on or off (owner). Live as soon as pull
-- request 2 makes the website read it; no build is ever needed.
create function public.set_site_notice(
  p_on         boolean,
  p_message    text default null,
  p_ends_at    timestamptz default null,
  p_request_id uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp    text;
  msg   text := nullif(trim(regexp_replace(coalesce(p_message, ''), '\s+', ' ', 'g')), '');
  prior public.site_notice_changes;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_on is null then
    raise exception 'Say whether the notice should be on or off';
  end if;
  if p_on and msg is null then
    raise exception 'Write the notice first';
  end if;
  if msg is not null and char_length(msg) > 140 then
    raise exception 'The notice can be at most 140 characters';
  end if;
  if p_on and p_ends_at is not null and p_ends_at <= now() then
    raise exception 'The end time must be in the future';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('on', p_on, 'message', msg, 'ends_at', p_ends_at)::text, 'UTF8')), 'hex');
  select * into prior from public.site_notice_changes where request_id = p_request_id;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different notice';
    end if;
    return public.website_status();
  end if;
  insert into public.site_notice_changes (message, is_on, ends_at, set_by, request_id, request_fingerprint)
  values (msg, p_on, case when p_on then p_ends_at end, auth.uid(), p_request_id, fp);
  update public.site_notice
     set message = coalesce(msg, message), is_on = p_on, ends_at = case when p_on then p_ends_at end,
         set_by = auth.uid(), set_at = now()
   where id = 1;
  return public.website_status();
end;
$$;

-- What a visitor's page will read (pull request 2): the notice text, or
-- nothing when it is off or has ended. Safe for the public.
create function public.public_site_notice()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select case when n.is_on and (n.ends_at is null or n.ends_at > now())
              then jsonb_build_object('message', n.message, 'ends_at', n.ends_at)
              else null end
    from public.site_notice n where n.id = 1;
$$;

-- Record a backup event (owner): created, verified or restore-tested.
create function public.record_backup_event(
  p_kind        text,
  p_passed      boolean,
  p_happened_at timestamptz,
  p_evidence    text,
  p_request_id  uuid default null
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  fp    text;
  prior public.backup_events;
begin
  perform tcp_private.require_role('owner');
  if p_request_id is null then
    raise exception 'A request id is needed';
  end if;
  if p_kind is null or p_kind not in ('created', 'verified', 'restore_tested') then
    raise exception 'Say whether a backup was created, verified or restore-tested';
  end if;
  if p_passed is null then
    raise exception 'Say whether it passed';
  end if;
  if p_happened_at is null or p_happened_at > now() + interval '5 minutes' then
    raise exception 'Give when it happened (not in the future)';
  end if;
  if p_evidence is null or length(trim(p_evidence)) = 0 then
    raise exception 'Describe the evidence: where the copy is, what was checked';
  end if;
  if char_length(trim(p_evidence)) > 2000 then
    raise exception 'The evidence can be at most 2000 characters';
  end if;
  perform tcp_private.request_lock(p_request_id);
  fp := encode(sha256(convert_to(jsonb_build_object('kind', p_kind, 'passed', p_passed,
          'at', p_happened_at, 'evidence', trim(p_evidence))::text, 'UTF8')), 'hex');
  select * into prior from public.backup_events where request_id = p_request_id;
  if found then
    if prior.request_fingerprint <> fp then
      raise exception 'This request id was already used for a different record';
    end if;
    return public.website_status();
  end if;
  insert into public.backup_events (kind, passed, happened_at, evidence, recorded_by, request_id, request_fingerprint)
  values (p_kind, p_passed, p_happened_at, trim(p_evidence), auth.uid(), p_request_id, fp);
  return public.website_status();
end;
$$;

-- Everything the Website tab and Home need, in one call.
create function public.website_status()
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  live   record;
  q      record;
  backup jsonb;
  warns  jsonb := '[]';
  k      text;
  last   public.backup_events;
begin
  perform tcp_private.require_role('owner', 'sales', 'finance');
  select r.release_no, r.note, r.fingerprint, l.since, l.how into live
    from public.site_live l join public.catalogue_releases r on r.id = l.release_id;
  select r.release_no, r.note, q2.requested_at, q2.status into q
    from public.site_publish_requests q2 join public.catalogue_releases r on r.id = q2.release_id
   where q2.status in ('queued', 'building', 'unresolved')
   order by case q2.status when 'queued' then 1 else 0 end, r.release_no limit 1;
  backup := '{}';
  foreach k in array array['created', 'verified', 'restore_tested'] loop
    select * into last from public.backup_events where kind = k order by happened_at desc, id desc limit 1;
    backup := backup || jsonb_build_object(k, case when last.id is null then null else jsonb_build_object(
      'passed', last.passed, 'happened_at', last.happened_at, 'evidence', last.evidence) end);
    if last.id is null then
      warns := warns || to_jsonb(case k when 'created' then 'No backup has been recorded yet'
                                        when 'verified' then 'No backup has been verified yet'
                                        else 'No restore test has been recorded yet' end);
    elsif not last.passed then
      warns := warns || to_jsonb(case k when 'created' then 'The last backup failed'
                                        when 'verified' then 'The last backup check failed'
                                        else 'The last restore test failed' end);
    elsif k in ('created', 'verified') and last.happened_at < now() - interval '8 days' then
      warns := warns || to_jsonb(case k when 'created' then 'No backup in the last 8 days'
                                        else 'No backup verified in the last 8 days' end);
    elsif k = 'restore_tested' and last.happened_at < now() - interval '90 days' then
      warns := warns || to_jsonb('No restore test in the last 90 days'::text);
    end if;
    last := null;
  end loop;
  return jsonb_build_object(
    'live', case when live.release_no is null then null else jsonb_build_object(
      'release_no', live.release_no, 'note', live.note, 'fingerprint', live.fingerprint,
      'since', live.since, 'how', live.how) end,
    'waiting', case when q.release_no is null then null else jsonb_build_object(
      'release_no', q.release_no, 'note', q.note, 'requested_at', q.requested_at, 'status', q.status) end,
    'publishing_connected', false,
    'draft_count', (select count(*) from public.product_drafts) + (select count(*) from public.category_drafts),
    'notice', (select jsonb_build_object('message', n.message, 'is_on', n.is_on, 'ends_at', n.ends_at,
                       'showing', n.is_on and (n.ends_at is null or n.ends_at > now()), 'set_at', n.set_at)
                 from public.site_notice n where n.id = 1),
    'backups', backup,
    'backup_warnings', warns);
end;
$$;


-- -----------------------------------------------------------------------------
-- 11. Permissions (the same model as every earlier migration)
--     The browser reads and writes none of the new tables directly: every
--     read and change goes through the functions above.
-- -----------------------------------------------------------------------------
alter table public.categories            enable row level security;
alter table public.catalogue_draft_edits enable row level security;
alter table public.product_drafts        enable row level security;
alter table public.category_drafts       enable row level security;
alter table public.price_changes         enable row level security;
alter table public.catalogue_releases    enable row level security;
alter table public.site_live             enable row level security;
alter table public.site_notice           enable row level security;
alter table public.site_notice_changes   enable row level security;
alter table public.backup_events         enable row level security;
revoke all on public.categories, public.catalogue_draft_edits, public.product_drafts,
              public.category_drafts, public.price_changes, public.catalogue_releases,
              public.site_live, public.site_notice, public.site_notice_changes,
              public.backup_events, public.price_draft_edits
  from public, anon, authenticated;
-- Their numbering sequences too (Supabase grants new ones to its web roles).
revoke all on all sequences in schema public from anon, authenticated;

revoke all on function tcp_private.guard_live_catalogue() from public, anon, authenticated;
revoke all on function tcp_private.guard_append_only() from public, anon, authenticated;
revoke all on function tcp_private.guard_release() from public, anon, authenticated;
revoke all on function tcp_private.guard_publish_request() from public, anon, authenticated;
revoke all on function tcp_private.catalogue_snapshot(boolean) from public, anon, authenticated;
revoke all on function tcp_private.release_fingerprint(integer, jsonb) from public, anon, authenticated;
revoke all on function tcp_private.adopt_catalogue_baseline() from public, anon, authenticated;
revoke all on function tcp_private.product_live_value(public.products, text) from public, anon, authenticated;
revoke all on function tcp_private.clean_product_value(public.products, text, jsonb) from public, anon, authenticated;
revoke all on function tcp_private.category_live_value(public.categories, text) from public, anon, authenticated;
revoke all on function tcp_private.clean_category_value(text, jsonb) from public, anon, authenticated;
revoke all on function tcp_private.catalogue_lock(boolean) from public, anon, authenticated;
revoke all on function tcp_private.put_product_draft(public.products, text, jsonb, text, uuid, text) from public, anon, authenticated;
revoke all on function tcp_private.product_view(public.products) from public, anon, authenticated;
revoke all on function tcp_private.catalogue_diff(jsonb, jsonb) from public, anon, authenticated;
revoke all on function tcp_private.make_release(jsonb, jsonb, text, integer, uuid, text) from public, anon, authenticated;

revoke all on function public.catalogue_state() from public, anon, authenticated;
revoke all on function public.draft_product_change(bigint, text, jsonb, text, uuid) from public, anon, authenticated;
revoke all on function public.discard_product_drafts(bigint, text, uuid) from public, anon, authenticated;
revoke all on function public.draft_bulk_price_change(bigint[], text, numeric, text, uuid) from public, anon, authenticated;
revoke all on function public.draft_category_change(bigint, text, jsonb, uuid) from public, anon, authenticated;
revoke all on function public.product_history(bigint) from public, anon, authenticated;
revoke all on function public.preview_release() from public, anon, authenticated;
revoke all on function public.publish_release(text, uuid) from public, anon, authenticated;
revoke all on function public.bring_back_release(integer, text, uuid) from public, anon, authenticated;
revoke all on function public.release_list(integer) from public, anon, authenticated;
revoke all on function public.release_detail(integer) from public, anon, authenticated;
revoke all on function public.set_site_notice(boolean, text, timestamptz, uuid) from public, anon, authenticated;
revoke all on function public.public_site_notice() from public, anon, authenticated;
revoke all on function public.record_backup_event(text, boolean, timestamptz, text, uuid) from public, anon, authenticated;
revoke all on function public.website_status() from public, anon, authenticated;

grant execute on function
  public.catalogue_state(),
  public.draft_product_change(bigint, text, jsonb, text, uuid),
  public.discard_product_drafts(bigint, text, uuid),
  public.draft_bulk_price_change(bigint[], text, numeric, text, uuid),
  public.draft_category_change(bigint, text, jsonb, uuid),
  public.product_history(bigint),
  public.preview_release(),
  public.publish_release(text, uuid),
  public.bring_back_release(integer, text, uuid),
  public.release_list(integer),
  public.release_detail(integer),
  public.set_site_notice(boolean, text, timestamptz, uuid),
  public.record_backup_event(text, boolean, timestamptz, text, uuid),
  public.website_status()
  to authenticated;
-- The only new thing the public can call: the notice text.
grant execute on function public.public_site_notice() to anon, authenticated;
