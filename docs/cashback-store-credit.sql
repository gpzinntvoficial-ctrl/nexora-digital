create table public.nexora_cashback_settings (
 id boolean primary key default true check(id),
 enabled boolean not null default false,
 rate_percent integer not null default 0 check(rate_percent between 0 and 20)
);
insert into public.nexora_cashback_settings(id) values(true);
alter table public.nexora_cashback_settings enable row level security;
revoke all on public.nexora_cashback_settings from public,anon,authenticated;
grant select,update(enabled,rate_percent) on public.nexora_cashback_settings to authenticated;
create policy cashback_settings_read on public.nexora_cashback_settings for select to authenticated using(true);
create policy cashback_settings_admin on public.nexora_cashback_settings for update to authenticated using(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid()))) with check(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));

alter table public.nexora_orders add column loyalty_requested boolean not null default false,
 add column loyalty_credit_cents bigint not null default 0 check(loyalty_credit_cents>=0),
 add column loyalty_rate integer not null default 0 check(loyalty_rate between 0 and 20),
 add column loyalty_checked_at timestamptz,
 add column loyalty_blocked boolean not null default false,
 add column loyalty_full_refund boolean not null default false;
create index nexora_loyalty_check_idx on public.nexora_orders(loyalty_checked_at asc nulls first,id)
 where status in ('paid','delivered') and (loyalty_rate>0 or loyalty_credit_cents>0) and not loyalty_full_refund;
create view public.nexora_loyalty_balance with (security_invoker=true) as
 select user_id,sum(amount_cents)::bigint as balance_cents from public.nexora_loyalty_ledger group by user_id;
revoke all on public.nexora_loyalty_balance from public,anon,authenticated;
grant select on public.nexora_loyalty_balance to authenticated;

create function nexora_private.prepare_loyalty_order() returns trigger language plpgsql security definer set search_path='' as $$
declare cfg public.nexora_cashback_settings%rowtype; balance bigint;
begin
 new.loyalty_rate:=0;new.loyalty_credit_cents:=0;new.loyalty_checked_at:=null;new.loyalty_blocked:=false;new.loyalty_full_refund:=false;
 if new.status<>'pending' or not new.inventory_managed then return new;end if;
 perform pg_advisory_xact_lock(hashtextextended(new.user_id::text,742801));
 select * into cfg from public.nexora_cashback_settings where id=true;
 if not cfg.enabled then
  if new.loyalty_requested then raise exception 'nexora_loyalty_disabled';end if;
  return new;
 end if;
 new.loyalty_rate:=cfg.rate_percent;
 if new.loyalty_requested then
  select coalesce(sum(amount_cents),0) into balance from public.nexora_loyalty_ledger where user_id=new.user_id;
  new.loyalty_credit_cents:=greatest(0,least(balance,new.amount_cents/2,new.amount_cents-100));
  if new.loyalty_credit_cents<1 then raise exception 'nexora_loyalty_unavailable';end if;
  new.amount_cents:=new.amount_cents-new.loyalty_credit_cents;
 end if;
 return new;
end $$;
revoke all on function nexora_private.prepare_loyalty_order() from public,anon,authenticated;
create trigger z_nexora_prepare_loyalty before insert on public.nexora_orders for each row execute function nexora_private.prepare_loyalty_order();

create function nexora_private.reserve_loyalty_credit() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.loyalty_credit_cents>0 then
 insert into public.nexora_loyalty_ledger(user_id,order_id,kind,amount_cents) values(new.user_id,new.id,'spend',-new.loyalty_credit_cents);
 end if;
 return new;
end $$;
revoke all on function nexora_private.reserve_loyalty_credit() from public,anon,authenticated;
create trigger nexora_reserve_loyalty after insert on public.nexora_orders for each row execute function nexora_private.reserve_loyalty_credit();

create function nexora_private.cancel_loyalty_credit() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if old.status='pending' and new.status='cancelled' and new.loyalty_credit_cents>0 then
 perform pg_advisory_xact_lock(hashtextextended(new.user_id::text,742801));
 insert into public.nexora_loyalty_ledger(user_id,order_id,kind,amount_cents) values(new.user_id,new.id,'spend_reversal',new.loyalty_credit_cents) on conflict(user_id,order_id,kind) do nothing;
 end if;
 return new;
end $$;
revoke all on function nexora_private.cancel_loyalty_credit() from public,anon,authenticated;
create trigger nexora_cancel_loyalty after update of status on public.nexora_orders for each row execute function nexora_private.cancel_loyalty_credit();

-- Only the trusted worker calls this after fetching the payment from Mercado Pago.
create function public.nexora_sync_loyalty_payment(p_order uuid,p_reference text,p_amount bigint,p_status text,p_refunded bigint) returns void language plpgsql security definer set search_path='' as $$
declare o public.nexora_orders%rowtype; sale public.nexora_sales%rowtype; earned bigint; blocked boolean;
begin
 if p_amount<=0 or p_refunded is null or p_refunded<0 or p_refunded>p_amount or p_status not in ('approved','refunded','charged_back','in_mediation') then raise exception 'Invalid payment state';end if;
 select * into o from public.nexora_orders where id=p_order for update;
 if not found or o.status not in ('paid','delivered') or o.payment_ref is distinct from p_reference or o.amount_cents<>p_amount then return;end if;
 if o.loyalty_rate=0 and o.loyalty_credit_cents=0 then return;end if;
 select * into sale from public.nexora_sales where payment_ref=p_reference and amount_cents=p_amount;
 if not found then return;end if;
 perform pg_advisory_xact_lock(hashtextextended(o.user_id::text,742801));
 blocked:=o.loyalty_blocked or p_status in ('refunded','charged_back','in_mediation') or p_refunded>0;
 update public.nexora_orders set loyalty_checked_at=now(),loyalty_blocked=blocked,
 loyalty_full_refund=o.loyalty_full_refund or (p_status='refunded' and p_refunded=p_amount) where id=o.id;
 if blocked then
  insert into public.nexora_loyalty_ledger(user_id,order_id,kind,amount_cents)
  select user_id,order_id,'cashback_reversal',-amount_cents from public.nexora_loyalty_ledger
  where order_id=o.id and user_id=o.user_id and kind='cashback' on conflict(user_id,order_id,kind) do nothing;
  if p_status='refunded' and p_refunded=p_amount and o.loyalty_credit_cents>0 then
   insert into public.nexora_loyalty_ledger(user_id,order_id,kind,amount_cents) values(o.user_id,o.id,'spend_reversal',o.loyalty_credit_cents) on conflict(user_id,order_id,kind) do nothing;
  end if;
  return;
 end if;
 if o.status<>'delivered' or sale.paid_at>now()-interval '7 days' or o.delivered_at is null or o.delivered_at>now()-interval '7 days'
 or exists(select 1 from public.nexora_refund_requests r where r.order_id=o.id and r.status<>'rejected') then return;end if;
 earned:=o.amount_cents*o.loyalty_rate/100;
 if earned>0 then
  insert into public.nexora_loyalty_ledger(user_id,order_id,kind,amount_cents) values(o.user_id,o.id,'cashback',earned) on conflict(user_id,order_id,kind) do nothing;
 end if;
end $$;
revoke all on function public.nexora_sync_loyalty_payment(uuid,text,bigint,text,bigint) from public,anon,authenticated;
grant execute on function public.nexora_sync_loyalty_payment(uuid,text,bigint,text,bigint) to service_role;
