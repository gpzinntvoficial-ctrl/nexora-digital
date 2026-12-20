alter table public.nexora_promotions add column gallery text[] not null default '{}',
add constraint nexora_gallery_limits check(cardinality(gallery)<=5 and octet_length(array_to_string(gallery,''))<=2100000);

create table public.nexora_alerts(
 id uuid primary key default gen_random_uuid(),
 user_id uuid not null references auth.users(id) on delete cascade,
 order_id uuid not null references public.nexora_orders(id) on delete cascade,
 kind text not null check(kind in ('paid','delivered','message')),
 message_id uuid references public.nexora_order_messages(id) on delete cascade,
 created_at timestamptz not null default now(), seen boolean not null default false
);
create index nexora_alert_feed on public.nexora_alerts(user_id,created_at desc);
create index nexora_alert_unread on public.nexora_alerts(user_id,order_id) where not seen;
create unique index nexora_order_event on public.nexora_alerts(order_id,kind,user_id) where message_id is null;
create unique index nexora_message_event on public.nexora_alerts(message_id,user_id) where message_id is not null;
alter table public.nexora_alerts enable row level security;
revoke all on public.nexora_alerts from public,anon,authenticated;
grant select,update(seen) on public.nexora_alerts to authenticated;
create policy alerts_read on public.nexora_alerts for select to authenticated using(user_id=(select auth.uid()));
create policy alerts_seen on public.nexora_alerts for update to authenticated using(user_id=(select auth.uid())) with check(user_id=(select auth.uid()) and seen);

create table nexora_private.order_mail(
 id uuid primary key default gen_random_uuid(), order_id uuid not null references public.nexora_orders(id) on delete cascade,
 kind text not null check(kind in ('paid','delivered')), created_at timestamptz not null default now(), due timestamptz not null default now(),
 attempts int not null default 0, sent timestamptz, result int, unique(order_id,kind)
);
alter table nexora_private.order_mail enable row level security;
revoke all on nexora_private.order_mail from public,anon,authenticated;
create index mail_due on nexora_private.order_mail(due) where sent is null;
create function nexora_private.order_alert() returns trigger language plpgsql security definer set search_path='' as $$
begin
 if new.status in ('paid','delivered') and old.status is distinct from new.status then
 insert into public.nexora_alerts(user_id,order_id,kind) values(new.user_id,new.id,new.status) on conflict do nothing;
 insert into nexora_private.order_mail(order_id,kind) values(new.id,new.status) on conflict do nothing;
 end if;
 return new;
end $$;
create trigger nexora_order_alert after update of status on public.nexora_orders for each row execute function nexora_private.order_alert();
create function nexora_private.message_alert() returns trigger language plpgsql security definer set search_path='' as $$
declare buyer uuid;
begin
 select user_id into buyer from public.nexora_orders where id=new.order_id;
 if buyer=new.sender_id then
 insert into public.nexora_alerts(user_id,order_id,kind,message_id)
 select user_id,new.order_id,'message',new.id from public.nexora_admin_accounts where user_id<>new.sender_id on conflict do nothing;
 else
 insert into public.nexora_alerts(user_id,order_id,kind,message_id) values(buyer,new.order_id,'message',new.id) on conflict do nothing;
 end if;
 return new;
end $$;
create trigger nexora_message_alert after insert on public.nexora_order_messages for each row execute function nexora_private.message_alert();

create function public.nexora_take_mail() returns table(job uuid,recipient text,order_ref uuid,event_kind text,cents int)
language sql security definer set search_path='' as $$
 with batch as (
 select m.id from nexora_private.order_mail m where m.sent is null and m.due<=now() and m.attempts<6 and m.created_at>now()-interval '24 hours'
 and (m.kind='paid' or not exists(select from nexora_private.order_mail p where p.order_id=m.order_id and p.kind='paid' and p.sent is null and p.attempts<6 and p.created_at>now()-interval '24 hours'))
 order by m.created_at limit 8 for update skip locked
 ), claimed as (
 update nexora_private.order_mail m set attempts=attempts+1,due=now()+interval '3 minutes'*(1<<attempts)
 from batch where batch.id=m.id returning m.id,m.order_id,m.kind
 )
 select c.id,u.email::text,o.id,c.kind,o.amount_cents::int from claimed c join public.nexora_orders o on o.id=c.order_id
 join auth.users u on u.id=o.user_id where u.email_confirmed_at is not null and u.email is not null and o.status in ('paid','delivered')
$$;
create function public.nexora_finish_mail(job uuid,code int) returns void language sql security definer set search_path='' as $$
 update nexora_private.order_mail set result=code,sent=case when code between 200 and 299 then now() end where id=job and sent is null
$$;
revoke all on function public.nexora_take_mail(),public.nexora_finish_mail(uuid,int) from public,anon,authenticated;
grant execute on function public.nexora_take_mail(),public.nexora_finish_mail(uuid,int) to service_role;
notify pgrst,'reload schema';