-- =============================================================================================
--  AMINE · 14/12/2026 — Alertes (événements à proximité, coupures STEG / SONEDE, prévention)
--  et prévision des besoins du dépôt.
--  Additif uniquement : une table et des fonctions nouvelles ; aucune donnée existante modifiée.
--  Retour arrière : drop function public.list_my_alerts(numeric, numeric, uuid), public.admin_list_alerts(),
--  public.admin_save_alert(uuid, jsonb), public.admin_delete_alert(uuid), public.admin_demand_forecast(int);
--  drop table amine.alerts;
-- =============================================================================================

create table if not exists amine.alerts (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('event', 'match', 'ceremony', 'power_cut', 'water_cut', 'prevention', 'other')),
  title_fr text not null check (char_length(btrim(title_fr)) between 3 and 120),
  title_ar text check (title_ar is null or char_length(title_ar) <= 120),
  body_fr text check (body_fr is null or char_length(body_fr) <= 500),
  body_ar text check (body_ar is null or char_length(body_ar) <= 500),
  starts_at timestamptz not null,
  ends_at timestamptz not null,
  lat numeric(9, 6) check (lat is null or lat between -90 and 90),
  lng numeric(9, 6) check (lng is null or lng between -180 and 180),
  radius_m int not null default 1000 check (radius_m between 100 and 50000),
  zone_ids uuid[] not null default '{}',
  product_refs text[] not null default '{}',
  is_active boolean not null default true,
  created_by uuid references amine.profiles (id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  constraint alerts_period check (ends_at > starts_at),
  constraint alerts_point check ((lat is null) = (lng is null)),
  constraint alerts_target check (lat is not null or cardinality(zone_ids) > 0)
);
create index if not exists alerts_active_idx on amine.alerts (ends_at) where is_active;
alter table amine.alerts enable row level security;
revoke all on amine.alerts from anon, authenticated;

-- Distance en mètres entre deux points (formule de haversine).
create or replace function amine.distance_m(lat1 numeric, lng1 numeric, lat2 numeric, lng2 numeric)
returns double precision language sql immutable set search_path = '' as $$
  select 2 * 6371000 * asin(sqrt(
    power(sin(radians((lat2 - lat1)::double precision) / 2), 2)
    + cos(radians(lat1::double precision)) * cos(radians(lat2::double precision))
      * power(sin(radians((lng2 - lng1)::double precision) / 2), 2)))
$$;

create or replace function amine.alert_json(a amine.alerts)
returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', a.id, 'kind', a.kind, 'title_fr', a.title_fr, 'title_ar', a.title_ar,
    'body_fr', a.body_fr, 'body_ar', a.body_ar, 'starts_at', a.starts_at, 'ends_at', a.ends_at,
    'lat', a.lat, 'lng', a.lng, 'radius_m', a.radius_m, 'zone_ids', to_jsonb(a.zone_ids),
    'is_active', a.is_active, 'created_at', a.created_at,
    'products', coalesce((select jsonb_agg(jsonb_build_object('ref', p.ref, 'name', p.name, 'name_ar', p.name_ar,
        'unit', p.unit, 'price', p.price, 'image_url', p.image_url) order by array_position(a.product_refs, p.ref))
      from amine.products p where p.ref = any (a.product_refs) and p.deleted_at is null), '[]'::jsonb))
$$;

-- Restaurant connecté : alertes en cours ou des 7 prochains jours qui concernent son adresse
-- (dans le rayon autour du lieu de l'événement) ou sa zone de livraison.
create or replace function public.list_my_alerts(p_lat numeric default null, p_lng numeric default null, p_zone uuid default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  p amine.profiles := amine.me();
begin
  return coalesce((
    select jsonb_agg(amine.alert_json(a) order by a.starts_at)
    from amine.alerts a
    where a.is_active and a.ends_at > now() and a.starts_at <= now() + interval '7 days'
      and ((a.lat is not null and p_lat is not null and p_lng is not null
            and amine.distance_m(a.lat, a.lng, p_lat, p_lng) <= a.radius_m)
        or (p_zone is not null and p_zone = any (a.zone_ids)))
  ), '[]'::jsonb);
end $$;

create or replace function public.admin_list_alerts()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  a0 amine.profiles := amine.require_admin();
begin
  return coalesce((
    select jsonb_agg(amine.alert_json(a) order by a.is_active desc, a.starts_at desc)
    from amine.alerts a where a.ends_at > now() - interval '30 days'), '[]'::jsonb);
end $$;

create or replace function public.admin_save_alert(p_id uuid, p_data jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  a0 amine.profiles := amine.require_admin();
  r amine.alerts;
  v_kind text := p_data ->> 'kind';
  v_starts timestamptz;
  v_ends timestamptz;
  v_lat numeric;
  v_lng numeric;
  v_radius int;
  v_zones uuid[];
  v_refs text[];
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' then
    perform amine.err('INVALID_INPUT', 'data');
  end if;
  if v_kind is null or v_kind not in ('event', 'match', 'ceremony', 'power_cut', 'water_cut', 'prevention', 'other') then
    perform amine.err('INVALID_INPUT', 'kind');
  end if;
  begin
    v_starts := (p_data ->> 'starts_at')::timestamptz;
    v_ends := (p_data ->> 'ends_at')::timestamptz;
    v_lat := nullif(p_data ->> 'lat', '')::numeric;
    v_lng := nullif(p_data ->> 'lng', '')::numeric;
    v_radius := coalesce(nullif(p_data ->> 'radius_m', '')::int, 1000);
    v_zones := coalesce((select array_agg(x::uuid) from jsonb_array_elements_text(coalesce(p_data -> 'zone_ids', '[]'::jsonb)) x), '{}');
    v_refs := coalesce((select array_agg(x) from jsonb_array_elements_text(coalesce(p_data -> 'product_refs', '[]'::jsonb)) x), '{}');
  exception when others then
    perform amine.err('INVALID_INPUT', 'data');
  end;
  if v_starts is null or v_ends is null or v_ends <= v_starts then
    perform amine.err('INVALID_INPUT', 'period');
  end if;
  if (v_lat is null) <> (v_lng is null) or (v_lat is null and cardinality(v_zones) = 0) then
    perform amine.err('INVALID_INPUT', 'target');
  end if;
  if exists (select 1 from unnest(v_zones) z where not exists (select 1 from amine.zones where id = z)) then
    perform amine.err('INVALID_INPUT', 'zone');
  end if;
  if cardinality(v_refs) > 12 then
    perform amine.err('INVALID_INPUT', 'products');
  end if;
  if p_id is null then
    insert into amine.alerts (kind, title_fr, title_ar, body_fr, body_ar, starts_at, ends_at, lat, lng, radius_m, zone_ids, product_refs, created_by)
    values (v_kind, btrim(p_data ->> 'title_fr'), nullif(btrim(p_data ->> 'title_ar'), ''), nullif(btrim(p_data ->> 'body_fr'), ''),
      nullif(btrim(p_data ->> 'body_ar'), ''), v_starts, v_ends, v_lat, v_lng, v_radius, v_zones, v_refs, a0.id)
    returning * into r;
  else
    update amine.alerts set kind = v_kind, title_fr = btrim(p_data ->> 'title_fr'), title_ar = nullif(btrim(p_data ->> 'title_ar'), ''),
      body_fr = nullif(btrim(p_data ->> 'body_fr'), ''), body_ar = nullif(btrim(p_data ->> 'body_ar'), ''),
      starts_at = v_starts, ends_at = v_ends, lat = v_lat, lng = v_lng, radius_m = v_radius, zone_ids = v_zones,
      product_refs = v_refs, is_active = true, updated_at = now()
    where id = p_id returning * into r;
    if not found then
      perform amine.err('NOT_FOUND');
    end if;
  end if;
  return amine.alert_json(r);
end $$;

-- Retirer une alerte (elle reste dans l'historique de l'administration).
create or replace function public.admin_delete_alert(p_id uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  a0 amine.profiles := amine.require_admin();
begin
  update amine.alerts set is_active = false, updated_at = now() where id = p_id;
  if not found then
    perform amine.err('NOT_FOUND');
  end if;
  return jsonb_build_object('ok', true);
end $$;

-- Prévision des besoins : pour chaque restaurant et chaque produit commandé au moins 3 jours différents
-- en 120 jours, la prochaine commande est attendue à « dernière commande + intervalle moyen ».
-- Si elle tombe dans les p_days prochains jours (ou est déjà en retard), on compte la quantité habituelle.
create or replace function public.admin_demand_forecast(p_days int default 7)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  a0 amine.profiles := amine.require_admin();
  v_days int := least(greatest(coalesce(p_days, 7), 1), 30);
  v_today date := (now() at time zone 'Africa/Tunis')::date;
begin
  return coalesce((
    with lines as (
      select o.customer_id, i.product_id, (o.placed_at at time zone 'Africa/Tunis')::date as day, sum(i.quantity) as qty
      from amine.order_items i join amine.orders o on o.id = i.order_id
      where o.status not in ('cancelled', 'rejected') and o.placed_at > now() - interval '120 days' and i.product_id is not null
      group by 1, 2, 3
    ), pairs as (
      select customer_id, product_id, count(*) as n, min(day) as first_day, max(day) as last_day, avg(qty) as usual
      from lines group by 1, 2 having count(*) >= 3
    ), due as (
      select product_id, customer_id, usual,
        last_day + round((last_day - first_day)::numeric / (n - 1))::int as next_day
      from pairs where last_day > first_day
    ), agg as (
      select product_id, count(distinct customer_id) as customers, ceil(sum(usual))::int as expected
      from due where next_day <= v_today + v_days group by 1
    )
    select jsonb_agg(jsonb_build_object('ref', p.ref, 'name', p.name, 'name_ar', p.name_ar, 'unit', p.unit,
        'customers', g.customers, 'expected', g.expected, 'stock', p.stock, 'stock_min', p.stock_min,
        'to_buy', greatest(g.expected + coalesce(p.stock_min, 0) - coalesce(p.stock, 0), 0))
      order by greatest(g.expected + coalesce(p.stock_min, 0) - coalesce(p.stock, 0), 0) desc, g.expected desc)
    from agg g join amine.products p on p.id = g.product_id where p.deleted_at is null
  ), '[]'::jsonb);
end $$;

revoke all on function public.list_my_alerts(numeric, numeric, uuid), public.admin_list_alerts(),
  public.admin_save_alert(uuid, jsonb), public.admin_delete_alert(uuid), public.admin_demand_forecast(int) from public, anon;
grant execute on function public.list_my_alerts(numeric, numeric, uuid), public.admin_list_alerts(),
  public.admin_save_alert(uuid, jsonb), public.admin_delete_alert(uuid), public.admin_demand_forecast(int) to authenticated;
revoke all on function amine.distance_m(numeric, numeric, numeric, numeric), amine.alert_json(amine.alerts) from public, anon, authenticated;
