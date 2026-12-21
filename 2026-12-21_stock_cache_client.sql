-- AMINE · Aucun chiffre de stock n'est envoyé au client : le panier signale seulement qu'une quantité
-- n'est pas disponible, sans dire combien il en reste.
CREATE OR REPLACE FUNCTION amine.price_cart(p_store_id uuid, p_items jsonb, p_strict boolean, p_customer uuid DEFAULT NULL::uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
declare
  v_lines jsonb := '[]'::jsonb;
  v_issues jsonb := '[]'::jsonb;
  v_sub bigint := 0;
  v_unit int;
  v_flash jsonb;
  rec record;
  pr amine.products;
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' then
    perform amine.err('INVALID_INPUT', 'items');
  end if;
  if jsonb_array_length(p_items) = 0 then
    perform amine.err('CART_EMPTY');
  end if;
  if jsonb_array_length(p_items) > 120 then
    perform amine.err('CART_TOO_LARGE');
  end if;
  if exists (
    select 1 from jsonb_array_elements(p_items) e
    where jsonb_typeof(e) <> 'object'
       or coalesce(e ->> 'product_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
       or coalesce(e ->> 'qty', '') !~ '^[0-9]{1,3}$'
       or (e ->> 'qty')::int < 1
  ) then
    perform amine.err('INVALID_INPUT', 'items');
  end if;

  for rec in
    with req as (
      select (e ->> 'product_id')::uuid as pid, sum((e ->> 'qty')::int) as qty
      from jsonb_array_elements(p_items) e
      group by 1
    )
    select r.pid, r.qty, p.id as found_id, p.name, p.unit, p.price, p.stock, p.is_available, p.deleted_at
    from req r
    left join amine.products p on p.id = r.pid and p.store_id = p_store_id
    order by r.pid
  loop
    if rec.qty > 999 then
      perform amine.err('QUANTITY_LIMIT', rec.pid::text);
    end if;
    if rec.found_id is null or rec.deleted_at is not null or not rec.is_available then
      if p_strict then
        perform amine.err('PRODUCT_UNAVAILABLE', rec.pid::text);
      end if;
      v_issues := v_issues || jsonb_build_object('product_id', rec.pid, 'code', 'PRODUCT_UNAVAILABLE');
    elsif rec.stock is not null and rec.stock < rec.qty then
      if p_strict then
        perform amine.err('OUT_OF_STOCK', rec.pid::text);
      end if;
      -- La quantité disponible n'est jamais communiquée au client (seul l'admin voit le stock).
      v_issues := v_issues || jsonb_build_object('product_id', rec.pid, 'code', 'OUT_OF_STOCK');
    else
      select * into pr from amine.products where id = rec.pid;
      v_unit := amine.unit_price(pr, p_customer, rec.qty::int);
      -- Vente flash en cours : son prix s'applique s'il est plus bas et si la quantité reste dans les limites.
      v_flash := amine.flash_for(rec.pid, v_unit, rec.qty::int);
      if coalesce((v_flash ->> 'applies')::boolean, false) then
        v_unit := (v_flash ->> 'price')::int;
      end if;
      v_lines := v_lines || jsonb_build_object('product_id', rec.pid, 'name', rec.name, 'unit', rec.unit,
        'unit_price', v_unit, 'list_price', rec.price, 'vat_rate', pr.vat_rate, 'quantity', rec.qty,
        'total', v_unit::bigint * rec.qty,
        'flash', v_flash,
        'flash_sale_id', case when coalesce((v_flash ->> 'applies')::boolean, false) then v_flash ->> 'id' end);
      v_sub := v_sub + v_unit::bigint * rec.qty;
    end if;
  end loop;
  if v_sub > 100000000 then
    perform amine.err('CART_TOO_LARGE');
  end if;
  return jsonb_build_object('lines', v_lines, 'issues', v_issues, 'subtotal', v_sub);
end $function$;
