create table public.nexora_referral_codes (
 user_id uuid primary key references auth.users(id) on delete cascade,
 code uuid not null unique default gen_random_uuid(),
 created_at timestamptz not null default now(),
 registered_count bigint not null default 0 check (registered_count>=0)
);
alter table public.nexora_referral_codes enable row level security;
revoke all on public.nexora_referral_codes from public,anon,authenticated;
grant select,insert(user_id) on public.nexora_referral_codes to authenticated;
create policy referral_codes_read on public.nexora_referral_codes for select to authenticated using (user_id=(select auth.uid()) or exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy referral_codes_create on public.nexora_referral_codes for insert to authenticated with check (user_id=(select auth.uid()) and registered_count=0);

create table public.nexora_referrals (
 user_id uuid primary key default auth.uid() references auth.users(id) on delete cascade,
 code uuid not null references public.nexora_referral_codes(code) on delete cascade,
 created_at timestamptz not null default now()
);
create index nexora_referrals_code_idx on public.nexora_referrals(code);
alter table public.nexora_referrals enable row level security;
revoke all on public.nexora_referrals from public,anon,authenticated;
grant select,insert(code) on public.nexora_referrals to authenticated;
create policy referrals_read on public.nexora_referrals for select to authenticated using (user_id=(select auth.uid()) or exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy referrals_create on public.nexora_referrals for insert to authenticated with check (user_id=(select auth.uid()));

create function nexora_private.validate_referral() returns trigger language plpgsql security definer set search_path='' as $$
declare inviter uuid;
begin
 if auth.uid() is null or new.user_id<>auth.uid() then raise exception 'nexora_referral_invalid';end if;
 perform pg_advisory_xact_lock(hashtextextended(new.user_id::text,742801));
 if not exists(select 1 from auth.users where id=new.user_id and email_confirmed_at is not null and created_at>=now()-interval '7 days')
 or exists(select 1 from public.nexora_orders where user_id=new.user_id)
 or exists(select 1 from public.nexora_referrals where user_id=new.user_id)
 then raise exception 'nexora_referral_ineligible';end if;
 select user_id into inviter from public.nexora_referral_codes where code=new.code;
 if not found or inviter=new.user_id then raise exception 'nexora_referral_invalid';end if;
 return new;
end $$;
revoke all on function nexora_private.validate_referral() from public,anon,authenticated;
create trigger nexora_referral_validate before insert on public.nexora_referrals for each row execute function nexora_private.validate_referral();

create function nexora_private.count_referral() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if tg_op='INSERT' then
 update public.nexora_referral_codes set registered_count=registered_count+1 where code=new.code;
 return new;
 else
 update public.nexora_referral_codes set registered_count=greatest(registered_count-1,0) where code=old.code;
 return old;
 end if;
end $$;
revoke all on function nexora_private.count_referral() from public,anon,authenticated;
create trigger nexora_referral_count after insert or delete on public.nexora_referrals for each row execute function nexora_private.count_referral();

-- Dormant, read-only customer history. No mechanism issues or spends credit yet.
create table public.nexora_loyalty_ledger (
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete restrict,
 order_id uuid not null references public.nexora_orders(id) on delete restrict,
 kind text not null check (kind in ('cashback','referral','spend','cashback_reversal','referral_reversal','spend_reversal')),
 amount_cents bigint not null check (amount_cents between -100000000 and 100000000 and amount_cents<>0),
 created_at timestamptz not null default now(),
 unique(user_id,order_id,kind),
 check ((kind in ('cashback','referral','spend_reversal') and amount_cents>0) or (kind in ('spend','cashback_reversal','referral_reversal') and amount_cents<0))
);
alter table public.nexora_loyalty_ledger enable row level security;
create index nexora_loyalty_user_date_idx on public.nexora_loyalty_ledger(user_id,created_at desc);
revoke all on public.nexora_loyalty_ledger from public,anon,authenticated,service_role;
grant select on public.nexora_loyalty_ledger to authenticated;
create policy loyalty_history_read on public.nexora_loyalty_ledger for select to authenticated using (user_id=(select auth.uid()) or exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
