
-- Opt-in file delivery. Existing orders and manual products are unaffected.
create table public.nexora_digital_files (
 product_id uuid primary key references public.nexora_promotions(id) on delete cascade,
 object_path text not null unique,
 file_name text not null check (char_length(file_name) between 1 and 120),
 check (object_path ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}[.](pdf|zip)$' and split_part(object_path,'/',1)=product_id::text)
);
create table public.nexora_digital_entitlements (
 order_id uuid not null references public.nexora_orders(id) on delete cascade,
 product_id uuid not null,
 object_path text not null,
 file_name text not null,
 primary key(order_id,product_id)
);
create index nexora_digital_entitlements_path on public.nexora_digital_entitlements(object_path);
alter table public.nexora_digital_files enable row level security;
alter table public.nexora_digital_entitlements enable row level security;
revoke all on public.nexora_digital_files, public.nexora_digital_entitlements from public,anon, authenticated;
grant select,insert,update,delete on public.nexora_digital_files to authenticated;
grant select on public.nexora_digital_entitlements to authenticated;
create policy digital_admin_config on public.nexora_digital_files for all to authenticated
 using (exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())))
 with check (exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy digital_buyer_read on public.nexora_digital_entitlements for select to authenticated
 using (exists(select 1 from public.nexora_orders o where o.id=order_id and o.user_id=(select auth.uid()) and o.status in ('paid','delivered')));
insert into storage.buckets(id,name,public,file_size_limit,allowed_mime_types)
 values('nexora-digital-private','nexora-digital-private',false,10485760,array['application/pdf','application/zip','application/x-zip-compressed']);
create policy digital_admin_upload on storage.objects for insert to authenticated with check (
 bucket_id='nexora-digital-private' and name ~ '^[0-9a-f-]{36}/[0-9a-f-]{36}[.](pdf|zip)$'
 and exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy digital_file_read on storage.objects for select to authenticated using (
 bucket_id='nexora-digital-private' and (
 exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid()))
 or exists(select 1 from public.nexora_digital_entitlements e join public.nexora_orders o on o.id=e.order_id
 where e.object_path=objects.name and o.user_id=(select auth.uid()) and o.status in ('paid','delivered'))));
-- Snapshot the version present at order creation, not future replacements.
-- Private trigger functions are not exposed via the API; only the existing trusted
-- order insertion and confirmation paths can invoke them.
create function nexora_private.snapshot_digital_files() returns trigger
 language plpgsql security definer set search_path='' as $$
begin
 if new.status='pending' and jsonb_typeof(new.items)='array' then
  insert into public.nexora_digital_entitlements(order_id,product_id,object_path,file_name)
  select new.id,f.product_id,f.object_path,f.file_name
  from jsonb_array_elements(new.items) i
  join public.nexora_digital_files f on f.product_id::text=i->>'id'
  join storage.objects s on s.bucket_id='nexora-digital-private' and s.name=f.object_path
  on conflict do nothing;
 end if;
 return new;
end $$;
revoke all on function nexora_private.snapshot_digital_files() from public,anon,authenticated;
create trigger nexora_snapshot_digital_files after insert on public.nexora_orders
 for each row execute function nexora_private.snapshot_digital_files();
-- Keep stock and payment state transitions intact. Only a fully configured,
-- newly paid order is marked delivered; mixed orders remain open for staff.
create function nexora_private.finish_digital_order() returns trigger
 language plpgsql security definer set search_path='' as $$
begin
 if old.status='pending' and new.status='paid' and new.payment_ref is not null
 and jsonb_typeof(new.items)='array' and jsonb_array_length(new.items)>0
 and (select count(*) from public.nexora_digital_entitlements e
      join storage.objects s on s.bucket_id='nexora-digital-private' and s.name=e.object_path
      where e.order_id=new.id)=jsonb_array_length(new.items) then
  update public.nexora_orders set status='delivered' where id=new.id and status='paid';
 end if;
 return new;
end $$;
revoke all on function nexora_private.finish_digital_order() from public,anon,authenticated;
create trigger z_nexora_finish_digital_order after update of status on public.nexora_orders
 for each row execute function nexora_private.finish_digital_order();
