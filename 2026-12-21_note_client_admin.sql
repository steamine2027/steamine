-- AMINE · L'admin voit la note du client (marque souhaitée, consignes) dans la liste des commandes
-- et le bureau « Commandes à traiter », et peut chercher une commande par le texte de sa note.
create or replace function public.admin_orders(p_status text default null::text, p_query text default null::text, p_limit integer default 50, p_offset integer default 0)
returns jsonb
language plpgsql
security definer
set search_path to ''
as $function$
declare
  a amine.profiles := amine.require_admin();
  v_q text := amine.txt(p_query, 'query', 60);
begin
  return coalesce((
    select jsonb_agg(x.j order by x.placed_at desc) from (
      select jsonb_build_object('code', o.code, 'kind', o.kind, 'status', o.status, 'total', o.total,
        'placed_at', o.placed_at, 'updated_at', o.updated_at, 'has_courier', o.courier_id is not null,
        'store', (select s.name from amine.stores s where s.id = o.store_id),
        'client', o.dropoff_name, 'customer_id', o.customer_id, 'pickup', o.pickup_name, 'source', o.source,
        'delivery_slot', coalesce(o.delivery_slot, 'asap'), 'deliver_on', o.deliver_on,
        'note', o.customer_note,
        'items_count', (select count(*) from amine.order_items i where i.order_id = o.id),
        'courier', (select p.full_name from amine.profiles p where p.id = o.courier_id)) as j, o.placed_at
      from amine.orders o
      where (p_status is null
          or (p_status = 'active' and o.status in ('placed', 'accepted', 'preparing', 'ready', 'picked_up'))
          or (p_status = 'scheduled' and o.status in ('placed', 'accepted', 'preparing', 'ready') and coalesce(o.delivery_slot, 'asap') <> 'asap')
          or o.status = p_status)
        and (v_q is null
          or o.code ilike '%' || amine.like_escape(v_q) || '%'
          or amine.fold(o.dropoff_name) like '%' || amine.like_escape(amine.fold(v_q)) || '%'
          or o.dropoff_phone ilike '%' || amine.like_escape(v_q) || '%'
          or o.pickup_name ilike '%' || amine.like_escape(v_q) || '%'
          or amine.fold(coalesce(o.customer_note, '')) like '%' || amine.like_escape(amine.fold(v_q)) || '%')
      order by o.placed_at desc
      limit least(greatest(coalesce(p_limit, 50), 1), 200)
      offset greatest(coalesce(p_offset, 0), 0)) x), '[]'::jsonb);
end $function$;
