create table public.nexora_restock_watches (
 user_id uuid not null default auth.uid() references auth.users(id) on delete cascade,
 promotion_id uuid not null references public.nexora_promotions(id) on delete cascade,
 created_at timestamptz not null default now(),
 notified_at timestamptz,
 seen boolean not null default false,
 primary key(user_id,promotion_id)
);
create index nexora_restock_pending_idx on public.nexora_restock_watches(promotion_id) where notified_at is null;
alter table public.nexora_restock_watches enable row level security;
revoke all on public.nexora_restock_watches from public,anon,authenticated;
grant select,delete on public.nexora_restock_watches to authenticated;
grant insert(promotion_id),update(seen) on public.nexora_restock_watches to authenticated;
create policy restock_read on public.nexora_restock_watches for select to authenticated using (user_id=(select auth.uid()) or exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy restock_subscribe on public.nexora_restock_watches for insert to authenticated with check (
 user_id=(select auth.uid()) and notified_at is null and not seen and exists(select 1 from public.nexora_promotions p where p.id=promotion_id and p.active and p.kind='ad' and p.stock=0));
create policy restock_cancel on public.nexora_restock_watches for delete to authenticated using (user_id=(select auth.uid()));
create policy restock_seen on public.nexora_restock_watches for update to authenticated using (user_id=(select auth.uid()) and notified_at is not null) with check (user_id=(select auth.uid()) and notified_at is not null);
create function nexora_private.check_restock_watch() returns trigger language plpgsql security definer set search_path='' as $$
declare p public.nexora_promotions%rowtype;
begin
 if auth.uid() is null or new.user_id<>auth.uid() then raise exception 'Invalid subscription'; end if;
 select * into p from public.nexora_promotions where id=new.promotion_id for share;
 if not found or not p.active or p.kind<>'ad' or p.stock is distinct from 0 then raise exception 'Product is no longer sold out'; end if;
 return new;
end $$;
revoke all on function nexora_private.check_restock_watch() from public,anon,authenticated;
create trigger nexora_restock_check before insert on public.nexora_restock_watches for each row execute function nexora_private.check_restock_watch();
create function nexora_private.notify_restock_watch() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.kind='ad' and new.active and new.stock>0 and (not old.active or coalesce(old.stock,0)=0) then
  update public.nexora_restock_watches set notified_at=now(),seen=false where promotion_id=new.id and notified_at is null;
 end if;
 return new;
end $$;
revoke all on function nexora_private.notify_restock_watch() from public,anon,authenticated;
create trigger nexora_restock_notify after update of stock,active on public.nexora_promotions for each row execute function nexora_private.notify_restock_watch();
