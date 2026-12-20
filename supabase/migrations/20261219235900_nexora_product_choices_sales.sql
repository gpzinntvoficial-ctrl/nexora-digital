alter table public.nexora_promotions add column parent_id uuid references public.nexora_promotions(id) on delete restrict,
add column option_label text,
add constraint nexora_valid_choice check (parent_id is null or (parent_id<>id and kind='ad' and price_cents is not null and length(trim(title)) between 1 and 100));
create unique index nexora_unique_choice on public.nexora_promotions(parent_id,lower(trim(title))) where parent_id is not null;

create function nexora_private.check_choice() returns trigger language plpgsql set search_path='' as $$
begin
 if tg_op='UPDATE' and new.parent_id is distinct from old.parent_id then raise exception 'invalid_parent'; end if;
 if new.parent_id is not null and not exists(select from public.nexora_promotions where id=new.parent_id and parent_id is null and kind='ad') then raise exception 'invalid_parent'; end if;
 return new;
end $$;
create trigger check_choice before insert or update of parent_id on public.nexora_promotions for each row execute function nexora_private.check_choice();

CREATE OR REPLACE FUNCTION nexora_private.reserve_stock()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare item_id uuid;
begin
 if not new.inventory_managed or new.status<>'pending' then return new; end if;
 if jsonb_typeof(new.items) is distinct from 'array' or jsonb_array_length(new.items)<1 then
   raise exception 'nexora_stock_unavailable' using errcode='P0001';
 end if;
 for item_id in select distinct (item->>'id')::uuid from jsonb_array_elements(new.items) item order by 1 loop
   update public.nexora_promotions set stock=stock-1
   where id=item_id and kind='ad' and active and stock>0
   and (parent_id is null or exists(select 1 from public.nexora_promotions p where p.id=nexora_promotions.parent_id and p.active and p.kind='ad'))
   and exists(select from jsonb_array_elements(new.items) i where i->>'id'=item_id::text and (i->>'price_cents')::int=price_cents);
   if not found then raise exception 'nexora_stock_unavailable' using errcode='P0001'; end if;
   insert into nexora_private.stock_reservations(order_id,promotion_id) values(new.id,item_id);
 end loop;
 return new;
end $function$
 ;
create function public.nexora_purchase_counts() returns table(product_id uuid, sold bigint)
language sql stable security definer set search_path='' as $$
 select p.id,count(*) from public.nexora_orders o
 cross join lateral jsonb_array_elements(case when jsonb_typeof(o.items)='array' then o.items else '[]'::jsonb end) i
 join public.nexora_promotions p on p.id::text=i->>'id'
 where o.status in ('paid','delivered') and p.kind='ad' and p.active
 group by p.id
$$;
revoke all on function public.nexora_purchase_counts() from public;
grant execute on function public.nexora_purchase_counts() to anon, authenticated;
notify pgrst,'reload schema';