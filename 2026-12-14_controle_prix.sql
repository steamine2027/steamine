-- AMINE · Contrôle interne des prix (administration)
-- admin_price_check : tous les produits des dépôts actifs, avec coût, ventes 30 jours,
--   plus bas prix client négocié et vente flash en cours, pour repérer les écarts.
-- admin_set_product_price : modifie le prix (et le coût d'achat) d'un seul produit,
--   sans toucher au reste de la fiche ; tracé dans le journal.

create or replace function public.admin_price_check()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  a amine.profiles := amine.require_admin();
begin
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', p.id,
      'store_id', p.store_id,
      'store', s.name,
      'ref', p.ref,
      'name', p.name,
      'name_ar', p.name_ar,
      'unit', p.unit,
      'price', p.price,
      'cost_price', p.cost_price,
      'price_tiers', coalesce(p.price_tiers, '[]'::jsonb),
      'is_available', p.is_available,
      'updated_at', p.updated_at,
      'sold_30d', (
        select coalesce(sum(i.quantity), 0)
        from amine.order_items i
        join amine.orders o on o.id = i.order_id
        where i.product_id = p.id and o.status = 'delivered'
          and o.placed_at > now() - interval '30 days'),
      'min_client_price', (select min(c.price) from amine.client_prices c where c.product_id = p.id),
      'flash_price', (
        select min(f.price) from amine.flash_sales f
        where f.product_id = p.id and f.is_active and f.ends_at > now())
    ) order by s.name, p.name)
    from amine.products p
    join amine.stores s on s.id = p.store_id
    where p.deleted_at is null and s.status <> 'archived'
  ), '[]'::jsonb);
end
$$;

create or replace function public.admin_set_product_price(
  p_id uuid,
  p_price integer,
  p_cost_price integer default null,
  p_clear_cost boolean default false
)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  a amine.profiles := amine.require_admin();
  pr amine.products;
  v_cost integer;
begin
  perform amine.hit('price_set:' || auth.uid(), 600, 3600);
  if p_price is null or p_price < 10 or p_price > 100000000 then
    perform amine.err('INVALID_INPUT', 'price');
  end if;
  if p_cost_price is not null and (p_cost_price < 0 or p_cost_price > 100000000) then
    perform amine.err('INVALID_INPUT', 'cost_price');
  end if;

  select * into pr from amine.products where id = p_id and deleted_at is null for update;
  if not found then
    perform amine.err('NOT_FOUND');
  end if;

  -- Un palier de quantité doit rester moins cher que le prix de base.
  if exists (
    select 1 from jsonb_array_elements(coalesce(pr.price_tiers, '[]'::jsonb)) t
    where (t.value ->> 'price')::int >= p_price) then
    perform amine.err('INVALID_INPUT', 'tiers');
  end if;
  -- Une vente flash en cours doit rester moins chère que le nouveau prix.
  if exists (
    select 1 from amine.flash_sales f
    where f.product_id = pr.id and f.is_active and f.ends_at > now() and f.price >= p_price) then
    perform amine.err('INVALID_INPUT', 'flash');
  end if;

  v_cost := case when p_clear_cost then null else coalesce(p_cost_price, pr.cost_price) end;

  update amine.products
     set price = p_price, cost_price = v_cost, updated_at = now()
   where id = pr.id;

  perform amine.audit('catalog.prices_adjusted', 'product', pr.id::text, jsonb_build_object(
    'product', pr.name, 'old_price', pr.price, 'new_price', p_price,
    'old_cost', pr.cost_price, 'new_cost', v_cost, 'source', 'controle_interne'));

  return jsonb_build_object('id', pr.id, 'price', p_price, 'cost_price', v_cost, 'updated_at', now());
end
$$;

revoke all on function public.admin_price_check() from public, anon;
revoke all on function public.admin_set_product_price(uuid, integer, integer, boolean) from public, anon;
grant execute on function public.admin_price_check() to authenticated;
grant execute on function public.admin_set_product_price(uuid, integer, integer, boolean) to authenticated;
