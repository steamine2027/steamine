-- AMINE · L'admin accepte ou refuse les commandes en voyant la disponibilité du stock
--
-- 1. amine.order_reserved(code) : quantités réellement mises de côté pour une commande
--    (mouvements de stock « sale » et « return » portant son code).
-- 2. amine.release_order_stock : à l'annulation, au refus ou à la modification d'une commande,
--    seules ces quantités reviennent en stock (avant : toute la quantité commandée revenait,
--    même si elle n'avait jamais été réservée, ce qui gonflait le stock).
-- 3. amine.reserve_on_accept : à l'acceptation, on réserve ce qui manque encore
--    (produit devenu suivi après la commande), dans la limite du stock disponible.
-- 4. public.admin_orders_stock(codes) : pour chaque commande en cours, disponibilité ligne par ligne
--    (réservé, disponible, manquant, stock non suivi), les commandes plus anciennes passant en premier.
-- 5. public.admin_set_stock_on_hand(produit, quantité en dépôt) : l'admin indique ce qu'il a
--    physiquement ; le stock vendable = cette quantité moins ce qui est déjà mis de côté.

create index if not exists stock_movements_ref_idx on amine.stock_movements (ref, product_id) where ref is not null;

create or replace function amine.order_reserved(p_code text)
returns table (product_id uuid, qty integer)
language sql
stable
set search_path to ''
as $$
  select m.product_id, (-sum(m.quantity))::int
  from amine.stock_movements m
  where m.ref = p_code and m.kind in ('sale', 'return')
  group by m.product_id
  having -sum(m.quantity) > 0
$$;

create or replace function amine.release_order_stock(p_code text, p_reason text)
returns void
language plpgsql
set search_path to ''
as $$
begin
  perform amine.stock_context('return', p_code, p_reason);
  update amine.products p set stock = least(1000000, p.stock + r.qty), updated_at = now()
  from amine.order_reserved(p_code) r
  where r.product_id = p.id and p.stock is not null;
end $$;

create or replace function amine.reserve_on_accept(p_order_id uuid, p_code text)
returns void
language plpgsql
set search_path to ''
as $$
declare
  l record;
begin
  perform amine.stock_context('sale', p_code, 'accepted');
  for l in
    select i.product_id, sum(i.quantity)::int - coalesce(max(r.qty), 0) as need
    from amine.order_items i
    left join amine.order_reserved(p_code) r on r.product_id = i.product_id
    where i.order_id = p_order_id and i.product_id is not null
    group by i.product_id
    order by i.product_id
  loop
    if l.need > 0 then
      update amine.products set stock = stock - least(l.need, stock), updated_at = now()
      where id = l.product_id and stock is not null and stock > 0;
    end if;
  end loop;
end $$;

CREATE OR REPLACE FUNCTION amine.transition(o amine.orders, p_to text, p_actor text, p_actor_id uuid, p_note text DEFAULT NULL::text)
 RETURNS amine.orders
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
declare
  r amine.orders;
  v_link_customer text;
begin
  if not amine.can_transition(o, p_to, p_actor) then
    perform amine.err('INVALID_TRANSITION');
  end if;
  if p_to = 'picked_up' and o.courier_id is null then
    perform amine.err('NO_COURIER');
  end if;

  update amine.orders set
    status = p_to,
    accepted_at = case when p_to = 'accepted' then now() else accepted_at end,
    preparing_at = case when p_to = 'preparing' then now() else preparing_at end,
    ready_at = case when p_to = 'ready' then now() else ready_at end,
    picked_up_at = case when p_to = 'picked_up' then now() else picked_up_at end,
    delivered_at = case when p_to = 'delivered' then now() else delivered_at end,
    cancelled_at = case when p_to in ('cancelled', 'rejected') then now() else cancelled_at end,
    cancel_reason = case when p_to in ('cancelled', 'rejected') then p_note else cancel_reason end,
    cancelled_by = case when p_to in ('cancelled', 'rejected') then p_actor else cancelled_by end,
    updated_at = now()
  where id = o.id and status = o.status
  returning * into r;
  if not found then
    perform amine.err('ORDER_CHANGED');
  end if;

  perform amine.log_order(r.id, p_to, 'status', p_actor, p_actor_id, p_note);

  if p_to = 'accepted' and o.status = 'placed' and r.kind = 'store' then
    -- Acceptation : on met de côté ce qui n'était pas encore réservé (produits suivis en stock).
    perform amine.reserve_on_accept(r.id, r.code);
  end if;

  if p_to in ('cancelled', 'rejected') and o.status in ('placed', 'accepted', 'preparing', 'ready') then
    -- Remise en stock : la marchandise n'a pas quitté le commerce.
    -- Seules les quantités réellement réservées pour cette commande reviennent en stock.
    perform amine.release_order_stock(r.code, p_to);
  end if;
  if p_to = 'delivered' and r.kind = 'store' then
    -- Facture, écriture au compte du client et encaissement en espèces éventuel (08_business.sql).
    perform amine.after_delivery(r);
  end if;
  if p_to in ('cancelled', 'rejected', 'delivered') and r.courier_id is not null then
    -- Fin de course : la position du livreur n'est plus partagée (sauf autre course en cours).
    delete from amine.courier_locations l
    where l.courier_id = r.courier_id
      and not exists (select 1 from amine.orders x where x.courier_id = r.courier_id
                      and x.status in ('accepted', 'preparing', 'ready', 'picked_up'));
  end if;

  -- Notifications
  v_link_customer := '#/orders/' || r.code;
  if p_actor <> 'customer' and p_to in ('accepted', 'rejected', 'ready', 'picked_up', 'delivered', 'cancelled') then
    if not (p_to = 'ready' and r.kind = 'parcel') then
      perform amine.notify(r.customer_id, 'order_' || p_to, jsonb_build_object('code', r.code, 'reason', r.cancel_reason), v_link_customer);
    end if;
  end if;
  if r.store_id is not null and p_to = 'cancelled' and p_actor <> 'merchant' then
    perform amine.notify_store(r.store_id, 'order_cancelled', jsonb_build_object('code', r.code),
      '#/depot/orders/' || r.code || '?store=' || r.store_id::text);
  end if;
  if r.courier_id is not null and p_to in ('cancelled', 'rejected') and p_actor <> 'courier' then
    perform amine.notify(r.courier_id, 'job_cancelled', jsonb_build_object('code', r.code), '#/courier');
  end if;
  return r;
end $function$;

CREATE OR REPLACE FUNCTION public.admin_update_order(p_code text, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  a amine.profiles := amine.require_admin();
  o amine.orders;
  s amine.stores;
  v_cart jsonb;
  v_sub int;
  v_discount int;
  v_reprice jsonb;
  v_items boolean := false;
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    perform amine.err('INVALID_INPUT', 'data');
  end if;
  select * into o from amine.orders where code = upper(btrim(coalesce(p_code, ''))) for update;
  if not found then
    perform amine.err('NOT_FOUND');
  end if;
  if o.kind <> 'store' or o.status not in ('placed', 'accepted', 'preparing') then
    perform amine.err('ORDER_LOCKED');
  end if;
  select * into s from amine.stores where id = o.store_id;
  if p_data ? 'note' then
    o.customer_note := amine.txt(p_data ->> 'note', 'note', 300, false, 1, true);
  end if;
  if p_data ? 'delivery_slot' and coalesce(p_data ->> 'delivery_slot', 'asap') <> coalesce(o.delivery_slot, 'asap') then
    o.deliver_on := amine.check_slot(s, coalesce(p_data ->> 'delivery_slot', 'asap'));
    o.delivery_slot := coalesce(p_data ->> 'delivery_slot', 'asap');
  end if;
  if p_data ? 'items' then
    if o.status not in ('placed', 'accepted') then
      perform amine.err('ORDER_LOCKED');
    end if;
    v_items := true;
    -- L'ancien contenu revient en stock avant la nouvelle réservation.
    perform amine.release_order_stock(o.code, 'edited');
    -- Les anciennes lignes sont retirées avant le nouveau chiffrage : leurs unités flash redeviennent disponibles.
    delete from amine.order_items where order_id = o.id;
    v_cart := amine.price_cart(o.store_id, p_data -> 'items', true, o.customer_id);
    perform amine.stock_context('sale', o.code, 'edited');
    perform amine.reserve_stock(v_cart -> 'lines');
    perform amine.flash_claim(v_cart -> 'lines');
    insert into amine.order_items (order_id, product_id, name, unit, unit_price, list_price, vat_rate, quantity, total, flash_sale_id)
    select o.id, (e.value ->> 'product_id')::uuid, e.value ->> 'name', e.value ->> 'unit',
      (e.value ->> 'unit_price')::int, (e.value ->> 'list_price')::int, (e.value ->> 'vat_rate')::smallint,
      (e.value ->> 'quantity')::int, (e.value ->> 'total')::int, (e.value ->> 'flash_sale_id')::uuid
    from jsonb_array_elements(v_cart -> 'lines') e;
    v_sub := (v_cart ->> 'subtotal')::int;
    -- Remise (code promo recalculé, points conservés dans la limite de ce qui reste à payer).
    v_reprice := amine.reprice_discount(o, v_sub);
    v_discount := (v_reprice ->> 'discount')::int;
    if (v_reprice ->> 'refund_points')::int > 0 then
      perform amine.loyalty_add(o.customer_id, (v_reprice ->> 'refund_points')::int, 'edit_refund', o.id, o.code);
    end if;
    o.subtotal := v_sub;
    o.discount := v_discount;
    o.loyalty_discount := (v_reprice ->> 'loyalty_discount')::int;
    o.loyalty_points := (v_reprice ->> 'loyalty_points')::int;
    o.total := v_sub + o.delivery_fee + o.service_fee + o.stamp_fee - v_discount;
    o.commission := round(v_sub::numeric * s.commission_bps / 10000)::int;
  end if;
  update amine.orders set customer_note = o.customer_note, delivery_slot = o.delivery_slot, deliver_on = o.deliver_on,
    subtotal = o.subtotal, discount = o.discount, loyalty_discount = o.loyalty_discount, loyalty_points = o.loyalty_points,
    total = o.total, commission = o.commission, updated_at = now()
  where id = o.id returning * into o;
  perform amine.log_order(o.id, o.status, 'updated', 'admin', a.id, case when v_items then 'items' end);
  perform amine.notify(o.customer_id, 'order_updated', jsonb_build_object('code', o.code, 'total', o.total), '#/orders/' || o.code);
  if v_items then
    perform amine.notify_store(o.store_id, 'order_updated', jsonb_build_object('code', o.code),
      '#/depot/orders/' || o.code || '?store=' || o.store_id::text);
  end if;
  perform amine.audit('order.updated', 'order', o.code, jsonb_build_object('items', v_items, 'total', o.total));
  return public.admin_order(o.code);
end $function$;

create or replace function public.admin_orders_stock(p_codes text[] default null)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  a amine.profiles := amine.require_admin();
  v_codes text[];
  v jsonb;
begin
  if p_codes is not null then
    if cardinality(p_codes) > 100 then
      perform amine.err('INVALID_INPUT', 'codes');
    end if;
    select array_agg(upper(btrim(c))) into v_codes from unnest(p_codes) c where c is not null;
  end if;
  with req as (
    select o.id from amine.orders o
    where o.kind = 'store' and o.status in ('placed', 'accepted', 'preparing', 'ready')
      and (v_codes is null or o.code = any (v_codes))
    order by o.placed_at desc
    limit 100
  ),
  scope as (
    select o.id, o.code, o.status, o.placed_at, o.store_id from amine.orders o
    where o.kind = 'store' and (o.id in (select id from req) or o.status = 'placed')
  ),
  lines as (
    select s.id as order_id, s.code, s.status, s.placed_at, s.store_id, i.product_id,
      min(i.name) as name, min(i.unit) as unit, sum(i.quantity)::int as qty
    from scope s join amine.order_items i on i.order_id = s.id
    group by 1, 2, 3, 4, 5, 6
  ),
  res as (
    select m.ref as code, m.product_id, (-sum(m.quantity))::int as reserved
    from amine.stock_movements m
    where m.kind in ('sale', 'return') and m.ref in (select code from scope)
    group by 1, 2
  ),
  calc as (
    select l.*, greatest(0, least(l.qty, coalesce(r.reserved, 0))) as reserved,
      l.qty - greatest(0, least(l.qty, coalesce(r.reserved, 0))) as need,
      p.stock, p.stock_min, (p.id is not null and p.deleted_at is null and p.is_available) as sellable
    from lines l
    left join res r on r.code = l.code and r.product_id = l.product_id
    left join amine.products p on p.id = l.product_id
  ),
  fifo as (
    select c.*,
      case when c.status = 'placed' then coalesce(sum(c.need) filter (where c.status = 'placed') over (
        partition by c.product_id order by c.placed_at, c.code rows between unbounded preceding and 1 preceding), 0)::int
      else 0 end as ahead
    from calc c
  ),
  st as (
    select f.*,
      greatest(0, coalesce(f.stock, 0) - f.ahead) as avail,
      case
        when f.need = 0 then 'reserved'
        when not f.sellable then 'off'
        when f.stock is null then 'unknown'
        when f.need <= greatest(0, f.stock - f.ahead) then 'ok'
        else 'short'
      end as state
    from fifo f
    where f.order_id in (select id from req)
  ),
  per as (
    select st.code, st.status, st.store_id,
      jsonb_agg(jsonb_build_object(
        'product_id', st.product_id, 'name', st.name, 'unit', st.unit, 'qty', st.qty,
        'reserved', st.reserved, 'need', st.need, 'stock', st.stock, 'avail', case when st.stock is null then null else st.avail end,
        'ahead', st.ahead, 'missing', case when st.state in ('short', 'off') then greatest(0, st.need - st.avail) else 0 end,
        'low', (st.state in ('ok', 'reserved') and st.stock_min is not null and coalesce(st.stock, 0) - case when st.state = 'ok' then st.need + st.ahead else 0 end <= st.stock_min),
        'state', st.state) order by st.name) as lines,
      count(*) filter (where st.state in ('short', 'off')) as short,
      count(*) filter (where st.state = 'unknown') as unknown
    from st
    group by 1, 2, 3
  )
  select coalesce(jsonb_object_agg(per.code, jsonb_build_object(
      'code', per.code, 'status', per.status, 'store_id', per.store_id, 'lines', per.lines,
      'short', per.short, 'unknown', per.unknown,
      'state', case when per.short > 0 then 'short' when per.unknown > 0 then 'unknown' else 'ok' end)), '{}'::jsonb)
  into v from per;
  return v;
end $$;

create or replace function public.admin_set_stock_on_hand(p_product_id uuid, p_on_hand integer)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $$
declare
  a amine.profiles := amine.require_admin();
  pr amine.products;
  v_held int;
begin
  perform amine.hit('stock_on_hand:' || a.id, 300, 600);
  if p_on_hand is null or p_on_hand < 0 or p_on_hand > 1000000 then
    perform amine.err('INVALID_INPUT', 'quantity');
  end if;
  select * into pr from amine.products where id = p_product_id and deleted_at is null for update;
  if not found then
    perform amine.err('NOT_FOUND');
  end if;
  -- Marchandise encore au dépôt mais déjà mise de côté pour des commandes pas encore parties.
  select coalesce(sum(r.qty), 0)::int into v_held
  from amine.orders o cross join lateral amine.order_reserved(o.code) r
  where o.store_id = pr.store_id and o.status in ('placed', 'accepted', 'preparing', 'ready') and r.product_id = pr.id;
  perform amine.stock_context('count', null, 'inventory');
  update amine.products set stock = greatest(0, p_on_hand - v_held), updated_at = now()
  where id = pr.id returning * into pr;
  perform amine.audit('stock.on_hand', 'product', pr.id::text,
    jsonb_build_object('on_hand', p_on_hand, 'held', v_held, 'stock', pr.stock));
  return jsonb_build_object('product_id', pr.id, 'stock', pr.stock, 'held', v_held);
end $$;

revoke all on function amine.order_reserved(text) from public, anon, authenticated;
revoke all on function amine.release_order_stock(text, text) from public, anon, authenticated;
revoke all on function amine.reserve_on_accept(uuid, text) from public, anon, authenticated;
revoke all on function public.admin_orders_stock(text[]) from public, anon;
revoke all on function public.admin_set_stock_on_hand(uuid, integer) from public, anon;
grant execute on function public.admin_orders_stock(text[]) to authenticated;
grant execute on function public.admin_set_stock_on_hand(uuid, integer) to authenticated;
