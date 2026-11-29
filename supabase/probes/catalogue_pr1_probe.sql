-- =============================================================================
-- Catalogue pull request 1: ROLLED-BACK PROBE for a real Supabase project
--
-- What this file is
--   Evidence that the migration works on a real Supabase database (with its
--   own roles and default permissions), without keeping anything. It is
--   one transaction: the migration, checks as the owner and as the public,
--   then the prepared removal, then more checks; the last step always
--   raises an error that lists every result, so Postgres cancels the whole
--   transaction and nothing is kept.
--
-- How it is run
--   The two marker lines below are replaced by the migration file and the
--   removal file (with the removal's own "begin;" and "commit;" lines taken
--   out, so everything stays in this one transaction), then the whole text
--   is run once in the SQL editor of the tcp-test project.
-- =============================================================================
-- PROBE ONLY: everything below is one transaction, cancelled at the end by
-- the final error. Nothing is kept on tcp-test.
begin;
create temp table probe_log (n serial, step text, ok boolean, detail text);
grant all on probe_log to public; grant all on sequence probe_log_n_seq to public;
create temp table probe_before as select (
  select md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoices t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoice_lines t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.payments t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.credit_notes t),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s',id,total,credited,paid,balance,status),'|' order by id) from public.invoice_summary),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s %s %s',id,site_id,name,category,unit,current_price,price_visible,price_updated_at),'|' order by id) from public.products),''))
) as data, (
  select md5(string_agg(x,'|' order by x)) from (
    select 'view '||c.relname||' '||md5(pg_get_viewdef(c.oid))||' '||coalesce(c.relacl::text,'') x
      from pg_class c where c.relnamespace='public'::regnamespace and c.relname in ('public_catalogue','site_price_status','invoice_summary','back_office_home')
    union all select 'func '||p.oid::regprocedure::text||' '||md5(p.prosrc)||' '||coalesce(p.proacl::text,'') from pg_proc p
      where p.proname in ('save_product','claim_site_publish','finish_site_publish','queue_site_publish','add_invoice_line','save_draft_invoice','invoice_document','issue_invoice')
    union all select 'trig '||string_agg(tgname,',' order by tgname) from pg_trigger where tgrelid='public.products'::regclass and not tgisinternal
    union all select 'cols '||string_agg(attname,',' order by attnum) from pg_attribute where attrelid='public.products'::regclass and attnum>0 and not attisdropped
    union all select 'reqcols '||string_agg(attname,',' order by attnum) from pg_attribute where attrelid='public.site_publish_requests'::regclass and attnum>0 and not attisdropped
    union all select 'state '||coalesce((select relacl::text from pg_class where relname='site_catalogue_state'),'')
  ) d
) as defs,
  (select string_agg(id||':'||status,',' order by id) from public.site_publish_requests) as reqs,
  (select string_agg(site_id||'='||current_price,',' order by id) from public.products where category='Cement') as cement;

-- @@MIGRATION@@


-- ===== checks after the migration (as postgres) =====
do $p$
declare o uuid; r jsonb; ok boolean; d text;
begin
  insert into probe_log(step,ok,detail) select 'A1 one release, the baseline', count(*)=1, count(*)::text from public.catalogue_releases;
  insert into probe_log(step,ok,detail) select 'A2 fingerprint recomputes', fingerprint=tcp_private.release_fingerprint(release_no,catalogue), fingerprint from public.catalogue_releases where release_no=1;
  insert into probe_log(step,ok,detail) select 'A3 every product and 4 categories in release 1',
    jsonb_array_length(catalogue->'products')=(select count(*) from public.products) and jsonb_array_length(catalogue->'categories')=4,
    jsonb_array_length(catalogue->'products')||' / '||jsonb_array_length(catalogue->'categories') from public.catalogue_releases where release_no=1;
  insert into probe_log(step,ok,detail) select 'A4 release 1 holds every live price',
    count(*)=(select count(*) from public.products), count(*)::text from public.products p join public.catalogue_releases r on r.release_no=1
    join lateral jsonb_array_elements(r.catalogue->'products') x on x->>'site_id'=p.site_id where (x->>'price')::numeric=p.current_price and x->>'name'=p.name;
  insert into probe_log(step,ok,detail) select 'A5 website shows release 1 (baseline)', how='baseline', how from public.site_live;
  insert into probe_log(step,ok,detail) select 'A6 old request retired, old state kept', string_agg(status||'/'||legacy_status,',')='retired/pending', string_agg(status||'/'||legacy_status,',') from public.site_publish_requests;
  insert into probe_log(step,ok,detail) select 'A7 no web role can touch the new tables (Supabase defaults removed)', count(*)=0, count(*)::text
    from unnest(array['categories','catalogue_draft_edits','product_drafts','category_drafts','price_changes','catalogue_releases','site_live','site_notice','site_notice_changes','backup_events','price_draft_edits']) t,
         unnest(array['anon','authenticated']) rr, unnest(array['select','insert','update','delete']) pv where has_table_privilege(rr,'public.'||t,pv);
  insert into probe_log(step,ok,detail) select 'A8 anon runs only public_site_notice', coalesce(string_agg(p.proname,','),'')='public_site_notice', coalesce(string_agg(p.proname,','),'')
    from pg_proc p where p.pronamespace in ('public'::regnamespace,'tcp_private'::regnamespace) and has_function_privilege('anon',p.oid,'execute')
     and p.proname in ('catalogue_state','draft_product_change','discard_product_drafts','draft_bulk_price_change','draft_category_change','product_history','preview_release','publish_release','bring_back_release','release_list','release_detail','set_site_notice','public_site_notice','record_backup_event','website_status','catalogue_snapshot','make_release','put_product_draft','adopt_catalogue_baseline','catalogue_diff','guard_live_catalogue');
  begin update public.products set current_price=1 where site_id='c1'; ok:=false; d:='update went through';
  exception when others then ok:=sqlerrm like '%confirmed live%'; d:=sqlerrm; end;
  insert into probe_log(step,ok,detail) values ('A9 live prices cannot be written, even with full rights', ok, d);

  -- As the owner, through the functions the Back Office calls.
  select user_id into o from public.staff where role='owner' and active limit 1;
  perform set_config('request.jwt.claim.sub', o::text, true);
  perform set_config('request.jwt.claims', json_build_object('sub',o,'role','authenticated')::text, true);
  execute 'set local role authenticated';
  r:=public.draft_product_change((select id from public.products where site_id='c1'),'price','78','Probe',gen_random_uuid());
  insert into probe_log(step,ok,detail) values ('B1 owner drafts a price', (r->>'changed')::boolean, r->'product'->>'drafts');
  r:=public.draft_bulk_price_change(array(select id from public.products where category='Cement'),'amount',5,'Probe bulk',gen_random_uuid());
  insert into probe_log(step,ok,detail) values ('B2 bulk change on the cement', (r->>'changed')::int=4, r::text);
  r:=public.publish_release('Probe release',gen_random_uuid());
  insert into probe_log(step,ok,detail) values ('B3 publish makes release 2', (r->>'release_no')::int=2, r::text);
  r:=public.website_status();
  insert into probe_log(step,ok,detail) values ('B4 release 2 waits; website still on 1', (r->'waiting'->>'release_no')::int=2 and (r->'live'->>'release_no')::int=1, (r->'waiting')::text);
  r:=public.set_site_notice(true,'Probe notice',null,gen_random_uuid());
  r:=public.record_backup_event('created',true,now(),'Probe record',gen_random_uuid());
  insert into probe_log(step,ok,detail) values ('B5 notice and backup record saved', (r->'notice'->>'is_on')::boolean and r->'backups'->'created' is not null, (r->'backup_warnings')::text);
  r:=public.catalogue_state();
  insert into probe_log(step,ok,detail) values ('B6 catalogue_state lists every product', jsonb_array_length(r->'products')=(select count(*) from public.products), (r->>'draft_count'));
  execute 'reset role';
  execute 'set local role anon';
  r:=public.public_site_notice();
  insert into probe_log(step,ok,detail) values ('B7 the public reads the notice text', r->>'message'='Probe notice', r::text);
  begin perform public.catalogue_state(); ok:=false; d:='anon read the catalogue';
  exception when others then ok:=sqlerrm like '%permission denied%'; d:=sqlerrm; end;
  insert into probe_log(step,ok,detail) values ('B8 the public cannot read the catalogue', ok, d);
  execute 'reset role';
  insert into probe_log(step,ok,detail) select 'B9 live prices unchanged after drafts and a release',
    string_agg(site_id||'='||current_price,',' order by id)=(select cement from probe_before), string_agg(site_id||'='||current_price,',' order by id)
    from public.products where category='Cement';
  insert into probe_log(step,ok,detail) select 'B10 every invoice, receipt, credit note, balance and product the same', (
  select md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoices t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoice_lines t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.payments t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.credit_notes t),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s',id,total,credited,paid,balance,status),'|' order by id) from public.invoice_summary),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s %s %s',id,site_id,name,category,unit,current_price,price_visible,price_updated_at),'|' order by id) from public.products),''))
)=data, 'compared' from probe_before;
end $p$;

-- ===== the prepared removal, inside the same transaction =====
-- @@REMOVAL@@


do $p$
declare res text; bad int;
begin
  insert into probe_log(step,ok,detail) select 'C1 after removal: records the same', (
  select md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoices t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.invoice_lines t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.payments t),''))
      || md5(coalesce((select string_agg(t::text,'|' order by t.id) from public.credit_notes t),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s',id,total,credited,paid,balance,status),'|' order by id) from public.invoice_summary),''))
      || md5(coalesce((select string_agg(format('%s %s %s %s %s %s %s %s',id,site_id,name,category,unit,current_price,price_visible,price_updated_at),'|' order by id) from public.products),''))
)=data, 'compared' from probe_before;
  insert into probe_log(step,ok,detail) select 'C2 after removal: definitions and permissions the same', (
  select md5(string_agg(x,'|' order by x)) from (
    select 'view '||c.relname||' '||md5(pg_get_viewdef(c.oid))||' '||coalesce(c.relacl::text,'') x
      from pg_class c where c.relnamespace='public'::regnamespace and c.relname in ('public_catalogue','site_price_status','invoice_summary','back_office_home')
    union all select 'func '||p.oid::regprocedure::text||' '||md5(p.prosrc)||' '||coalesce(p.proacl::text,'') from pg_proc p
      where p.proname in ('save_product','claim_site_publish','finish_site_publish','queue_site_publish','add_invoice_line','save_draft_invoice','invoice_document','issue_invoice')
    union all select 'trig '||string_agg(tgname,',' order by tgname) from pg_trigger where tgrelid='public.products'::regclass and not tgisinternal
    union all select 'cols '||string_agg(attname,',' order by attnum) from pg_attribute where attrelid='public.products'::regclass and attnum>0 and not attisdropped
    union all select 'reqcols '||string_agg(attname,',' order by attnum) from pg_attribute where attrelid='public.site_publish_requests'::regclass and attnum>0 and not attisdropped
    union all select 'state '||coalesce((select relacl::text from pg_class where relname='site_catalogue_state'),'')
  ) d
)=defs, 'compared' from probe_before;
  insert into probe_log(step,ok,detail) select 'C3 after removal: the old request is back as it was',
    (select string_agg(id||':'||status,',' order by id) from public.site_publish_requests)=reqs, reqs from probe_before;
  select count(*) into bad from probe_log where not ok or ok is null;
  select string_agg(n||' '||case when ok then 'OK  ' else 'FAIL' end||' '||step||coalesce(' ['||left(detail,90)||']',''), E'\n' order by n) into res from probe_log;
  raise exception E'PROBE % (everything cancelled, nothing kept)\n%', case when bad=0 then 'ALL PASSED' else bad||' FAILED' end, res;
end $p$;
