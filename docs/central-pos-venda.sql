
-- Pós-venda: revisão administrativa, garantia comercial opcional e trilha de auditoria.
alter table public.nexora_promotions add column commercial_warranty_days integer
 check (commercial_warranty_days is null or commercial_warranty_days between 0 and 3650);
alter table public.nexora_orders add column delivered_at timestamptz;
create function nexora_private.snapshot_commercial_warranty() returns trigger
 language plpgsql security definer set search_path='' as $$
begin
 if jsonb_typeof(new.items)='array' then
  select coalesce(jsonb_agg((i.value-'commercial_warranty_days') ||
    case when p.commercial_warranty_days>0 then jsonb_build_object('commercial_warranty_days',p.commercial_warranty_days) else '{}'::jsonb end order by i.ordinality),'[]'::jsonb)
   into new.items
   from jsonb_array_elements(new.items) with ordinality i(value,ordinality)
   left join public.nexora_promotions p on p.id::text=i.value->>'id';
 end if;
 return new;
end $$;
revoke all on function nexora_private.snapshot_commercial_warranty() from public,anon,authenticated;
create trigger nexora_snapshot_commercial_warranty before insert on public.nexora_orders
 for each row execute function nexora_private.snapshot_commercial_warranty();
create function nexora_private.stamp_delivery() returns trigger language plpgsql set search_path='' as $$
begin
 if old.status is distinct from new.status and new.status='delivered' then new.delivered_at=now(); end if;
 return new;
end $$;
revoke all on function nexora_private.stamp_delivery() from public,anon,authenticated;
create trigger nexora_stamp_delivery before update of status on public.nexora_orders
 for each row execute function nexora_private.stamp_delivery();

create table public.nexora_admin_audit (
 id bigint generated always as identity primary key,
 actor_id uuid not null,
 entity text not null,
 entity_id text not null,
 operation text not null,
 created_at timestamptz not null default now()
);
alter table public.nexora_admin_audit enable row level security;
revoke all on public.nexora_admin_audit from public,anon,authenticated;
grant select on public.nexora_admin_audit to authenticated;
create policy post_sale_admin_audit_read on public.nexora_admin_audit for select to authenticated
 using(exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create function nexora_private.audit_post_sale() returns trigger
 language plpgsql security definer set search_path='' as $$
declare actor uuid:=auth.uid(); row_id text;
begin
 if actor is not null and exists(select 1 from public.nexora_admin_accounts a where a.user_id=actor) then
   if tg_table_name='nexora_digital_files' then
     row_id:=case when tg_op='DELETE' then old.product_id::text else new.product_id::text end;
   else
     row_id:=case when tg_op='DELETE' then old.id::text else new.id::text end;
   end if;
   insert into public.nexora_admin_audit(actor_id,entity,entity_id,operation)
     values(actor,tg_table_name,row_id,tg_op);
 end if;
 if tg_op='DELETE' then return old; else return new; end if;
end $$;
revoke all on function nexora_private.audit_post_sale() from public,anon,authenticated;
create trigger nexora_audit_products after insert or update or delete on public.nexora_promotions
 for each row execute function nexora_private.audit_post_sale();
create trigger nexora_audit_digital_files after insert or update or delete on public.nexora_digital_files
 for each row execute function nexora_private.audit_post_sale();

-- A review is a decision about handling the request, not an actual transfer.
grant update(status,admin_note) on public.nexora_refund_requests to authenticated;
create policy post_sale_refund_review on public.nexora_refund_requests for update to authenticated
 using(status='pending' and exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())))
 with check(status in ('approved_for_processing','rejected') and reviewed_by=(select auth.uid())
 and exists(select 1 from public.nexora_admin_accounts a where a.user_id=(select auth.uid())));
create function nexora_private.stamp_refund_review() returns trigger
 language plpgsql set search_path='' as $$
begin
 if old.status<>'pending' or new.status not in ('approved_for_processing','rejected')
    or auth.uid() is null or not exists(select 1 from public.nexora_admin_accounts a where a.user_id=auth.uid())
    or char_length(trim(coalesce(new.admin_note,''))) not between 3 and 2000 then
   raise exception 'Revisão inválida' using errcode='42501';
 end if;
 new.reviewed_by=auth.uid();new.reviewed_at=now();return new;
end $$;
revoke all on function nexora_private.stamp_refund_review() from public,anon,authenticated;
create trigger nexora_stamp_refund_review before update on public.nexora_refund_requests
 for each row execute function nexora_private.stamp_refund_review();
create trigger nexora_audit_refund_review after update on public.nexora_refund_requests
 for each row execute function nexora_private.audit_post_sale();
alter table public.nexora_alerts drop constraint nexora_alerts_kind_check;
alter table public.nexora_alerts add constraint nexora_alerts_kind_check check(kind in ('paid','delivered','message','refund_review'));
create function nexora_private.notify_refund_review() returns trigger
 language plpgsql security definer set search_path='' as $$
begin
 if old.status is distinct from new.status then
   insert into public.nexora_alerts(user_id,order_id,kind) values(new.user_id,new.order_id,'refund_review') on conflict do nothing;
 end if;
 return new;
end $$;
revoke all on function nexora_private.notify_refund_review() from public,anon,authenticated;
create trigger nexora_notify_refund_review after update on public.nexora_refund_requests
 for each row execute function nexora_private.notify_refund_review();
