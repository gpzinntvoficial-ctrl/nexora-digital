
-- Scheduled and first-purchase coupons; public campaigns are explicit opt-in.
alter table public.nexora_coupons
 add column starts_at timestamptz,
 add column first_purchase_only boolean not null default false,
 add column show_in_store boolean not null default false,
 add constraint nexora_coupon_schedule_check check(starts_at is null or expires_at is null or starts_at<expires_at),
 add constraint nexora_coupon_public_expiry_check check(not show_in_store or expires_at is not null);

-- Validate before the existing coupon discount trigger. Serialize new purchases
-- per customer; pending orders reserve first-purchase eligibility until cancelled.
create function nexora_private.validate_campaign_coupon() returns trigger
 language plpgsql security definer set search_path='' as $$
declare coupon public.nexora_coupons%rowtype;
begin
 if new.status<>'pending' then return new;end if;
 perform pg_advisory_xact_lock(hashtextextended(new.user_id::text, 742801));
 if new.coupon_code is null then return new;end if;
 select * into coupon from public.nexora_coupons where code=new.coupon_code for update;
 if not found or (coupon.starts_at is not null and coupon.starts_at>now()) then
  raise exception 'nexora_coupon_invalid';
 end if;
 if coupon.first_purchase_only and exists(
   select 1 from public.nexora_orders o where o.user_id=new.user_id and o.status in ('pending','paid','delivered')) then
  raise exception 'nexora_coupon_first_purchase';
 end if;
 return new;
end $$;
revoke all on function nexora_private.validate_campaign_coupon() from public,anon,authenticated;
create trigger a_nexora_validate_campaign_coupon before insert on public.nexora_orders
 for each row execute function nexora_private.validate_campaign_coupon();

-- Public projection has only intentionally advertised coupon data, not private
-- coupons, customer details, or financial records.
create table public.nexora_public_campaigns (
 code text primary key references public.nexora_coupons(code) on delete cascade,
 mode text not null,
 value integer not null,
 starts_at timestamptz,
 expires_at timestamptz not null,
 first_purchase_only boolean not null,
 available boolean not null
);
alter table public.nexora_public_campaigns enable row level security;
revoke all on public.nexora_public_campaigns from public,anon,authenticated;
grant select on public.nexora_public_campaigns to anon,authenticated;
create policy nexora_campaign_public_active on public.nexora_public_campaigns for select to anon,authenticated
 using(available and (starts_at is null or starts_at<=now()) and expires_at>now());
create function nexora_private.sync_public_campaign() returns trigger
 language plpgsql security definer set search_path='' as $$
begin
 if not new.show_in_store then
  delete from public.nexora_public_campaigns where code=new.code;
 else
  insert into public.nexora_public_campaigns(code,mode,value,starts_at,expires_at,first_purchase_only,available)
    values(new.code,new.mode,new.value,new.starts_at,new.expires_at,new.first_purchase_only,
      new.active and (new.max_uses is null or new.used_count<new.max_uses))
  on conflict(code) do update set mode=excluded.mode,value=excluded.value,starts_at=excluded.starts_at,
    expires_at=excluded.expires_at,first_purchase_only=excluded.first_purchase_only,available=excluded.available;
 end if;
 return new;
end $$;
revoke all on function nexora_private.sync_public_campaign() from public,anon,authenticated;
create trigger nexora_sync_public_campaign after insert or update on public.nexora_coupons
 for each row execute function nexora_private.sync_public_campaign();
