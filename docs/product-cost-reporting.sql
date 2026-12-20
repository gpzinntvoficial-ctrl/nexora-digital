create table public.nexora_product_costs (
 promotion_id uuid primary key references public.nexora_promotions(id) on delete cascade,
 cost_cents bigint check(cost_cents between 0 and 100000000),
 low_stock_threshold integer not null default 5 check(low_stock_threshold between 0 and 100000),
 updated_at timestamptz not null default now()
);
alter table public.nexora_product_costs enable row level security;
revoke all on public.nexora_product_costs from public,anon,authenticated;
grant select,insert(promotion_id,cost_cents,low_stock_threshold),update(cost_cents,low_stock_threshold) on public.nexora_product_costs to authenticated;
create policy product_cost_admin_read on public.nexora_product_costs for select to authenticated using(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy product_cost_admin_insert on public.nexora_product_costs for insert to authenticated with check(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create policy product_cost_admin_update on public.nexora_product_costs for update to authenticated using(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid()))) with check(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));

create table public.nexora_order_costs (
 order_id uuid not null references public.nexora_orders(id) on delete cascade,
 promotion_id uuid not null,
 cost_cents bigint check(cost_cents between 0 and 100000000),
 recorded_at timestamptz not null default now(),
 primary key(order_id,promotion_id)
);
alter table public.nexora_order_costs enable row level security;
revoke all on public.nexora_order_costs from public,anon,authenticated,service_role;
grant select on public.nexora_order_costs to authenticated;
create policy order_cost_admin_read on public.nexora_order_costs for select to authenticated using(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create function nexora_private.snapshot_order_costs() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.status<>'pending' or not new.inventory_managed or jsonb_typeof(new.items) is distinct from 'array' then return new;end if;
 insert into public.nexora_order_costs(order_id,promotion_id,cost_cents)
 select new.id,i.id,c.cost_cents from (
 select distinct (item->>'id')::uuid as id from jsonb_array_elements(new.items) item
 where item->>'id' ~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
 ) i left join public.nexora_product_costs c on c.promotion_id=i.id
 on conflict(order_id,promotion_id) do nothing;
 return new;
end $$;
revoke all on function nexora_private.snapshot_order_costs() from public,anon,authenticated;
create trigger nexora_snapshot_order_costs after insert on public.nexora_orders for each row execute function nexora_private.snapshot_order_costs();
