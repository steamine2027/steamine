-- AMINE · Limite de commandes en cours par restaurant
-- Avant : toute commande jamais clôturée (acceptée, prête… il y a des semaines) comptait sans fin,
-- et un restaurant pouvait rester bloqué (« Trop de commandes en cours ») sans rien pouvoir y faire.
-- Après : ne comptent que les commandes vraiment en cours, c'est-à-dire passées depuis moins de
-- 72 heures (réglable : settings.orders.active_window_hours) ou programmées pour aujourd'hui ou plus tard.
-- Les commandes anciennes restent visibles et à clôturer côté administration.
create or replace function amine.assert_can_order(p amine.profiles, p_by_admin boolean default false)
returns void
language plpgsql
set search_path to ''
as $function$
declare
  v_max int := greatest(1, coalesce((amine.setting('orders') ->> 'max_active_per_customer')::int, 5));
  v_hours int := least(720, greatest(6, coalesce((amine.setting('orders') ->> 'active_window_hours')::int, 72)));
  v_today date := (now() at time zone 'Africa/Tunis')::date;
begin
  if coalesce((amine.setting('platform') ->> 'maintenance')::boolean, false) then
    perform amine.err('MAINTENANCE');
  end if;
  if p.status <> 'active' then
    perform amine.err('ACCOUNT_BLOCKED');
  end if;
  if p.phone is null then
    perform amine.err('PHONE_REQUIRED');
  end if;
  if p_by_admin then
    return;
  end if;
  if coalesce((amine.setting('auth') ->> 'require_phone_verification')::boolean, false) and not p.phone_verified then
    perform amine.err('PHONE_NOT_VERIFIED');
  end if;
  if (select count(*) from amine.orders o
      where o.customer_id = p.id
        and o.status in ('placed', 'accepted', 'preparing', 'ready', 'picked_up')
        and (o.placed_at > now() - make_interval(hours => v_hours) or o.deliver_on >= v_today)) >= v_max then
    perform amine.err('TOO_MANY_ACTIVE_ORDERS', v_max::text);
  end if;
end $function$;
