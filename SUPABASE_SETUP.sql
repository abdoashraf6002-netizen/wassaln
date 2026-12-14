-- WASSALNI V4 - Secure MVP database setup for Supabase
-- Run this whole script in Supabase SQL Editor.
create extension if not exists pgcrypto;

create table if not exists public.w_profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  phone text,
  role text not null default 'customer' check (role in ('customer','admin','merchant','courier')),
  created_at timestamptz not null default now()
);
create table if not exists public.w_shops (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 120),
  category text not null default 'أخرى',
  description text,
  image_url text,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.w_products (
  id uuid primary key default gen_random_uuid(),
  shop_id uuid not null references public.w_shops(id) on delete cascade,
  name text not null check (length(trim(name)) between 1 and 160),
  description text,
  price numeric(10,2) not null check (price > 0),
  image_url text,
  is_available boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.w_zones (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) between 2 and 120),
  delivery_fee numeric(10,2) not null default 0 check (delivery_fee >= 0),
  geojson jsonb not null,
  is_active boolean not null default true,
  created_at timestamptz not null default now()
);
create table if not exists public.w_orders (
  id uuid primary key default gen_random_uuid(),
  customer_id uuid not null references auth.users(id),
  zone_id uuid references public.w_zones(id),
  delivery_address text not null,
  location jsonb not null,
  subtotal numeric(10,2) not null check (subtotal >= 0),
  delivery_fee numeric(10,2) not null check (delivery_fee >= 0),
  total numeric(10,2) not null check (total >= 0),
  payment_method text not null default 'cash' check (payment_method = 'cash'),
  payment_status text not null default 'pending' check (payment_status in ('pending','paid','failed','refunded')),
  status text not null default 'pending' check (status in ('pending','accepted','preparing','out_for_delivery','delivered','cancelled')),
  created_at timestamptz not null default now()
);
create table if not exists public.w_order_items (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.w_orders(id) on delete cascade,
  product_id uuid references public.w_products(id) on delete set null,
  product_name text not null,
  unit_price numeric(10,2) not null check (unit_price >= 0),
  quantity integer not null check (quantity > 0),
  line_total numeric(10,2) not null check (line_total >= 0)
);

create index if not exists w_products_shop_active_idx on public.w_products(shop_id,is_available);
create index if not exists w_orders_customer_created_idx on public.w_orders(customer_id,created_at desc);
create index if not exists w_orders_status_created_idx on public.w_orders(status,created_at desc);
create index if not exists w_order_items_order_idx on public.w_order_items(order_id);

-- Create a customer profile automatically when an Auth user signs up.
create or replace function public.w_create_profile()
returns trigger
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
begin
  insert into public.w_profiles(id, full_name, role)
  values (new.id, coalesce(new.raw_user_meta_data->>'full_name',''), 'customer')
  on conflict (id) do nothing;
  return new;
end;
$$;
drop trigger if exists w_auth_user_created on auth.users;
create trigger w_auth_user_created after insert on auth.users
for each row execute procedure public.w_create_profile();

-- Backfill profiles for Auth users who already existed before this script was installed.
insert into public.w_profiles(id,full_name,role)
select u.id, coalesce(u.raw_user_meta_data->>'full_name',''), 'customer'
from auth.users u
on conflict (id) do nothing;

create or replace function public.w_is_admin()
returns boolean
language sql
stable
security definer
set search_path = public, auth, pg_temp
as $$
  select exists (select 1 from public.w_profiles p where p.id = auth.uid() and p.role = 'admin');
$$;

-- GeoJSON point-in-polygon helpers. Coordinates are [longitude, latitude].
create or replace function public.w_point_in_ring(p_lng numeric, p_lat numeric, ring jsonb)
returns boolean
language plpgsql immutable
set search_path = public, pg_temp
as $$
declare
  n integer;
  i integer;
  j integer;
  xi numeric; yi numeric; xj numeric; yj numeric;
  inside boolean := false;
begin
  if jsonb_typeof(ring) <> 'array' then return false; end if;
  n := jsonb_array_length(ring);
  if n < 4 then return false; end if;
  j := n - 1;
  for i in 0..n-1 loop
    xi := (ring->i->>0)::numeric; yi := (ring->i->>1)::numeric;
    xj := (ring->j->>0)::numeric; yj := (ring->j->>1)::numeric;
    if ((yi > p_lat) <> (yj > p_lat)) and
       (p_lng < ((xj-xi) * (p_lat-yi) / nullif(yj-yi,0) + xi)) then
      inside := not inside;
    end if;
    j := i;
  end loop;
  return inside;
exception when others then
  return false;
end;
$$;

create or replace function public.w_polygon_contains_point(p_lng numeric, p_lat numeric, rings jsonb)
returns boolean
language plpgsql immutable
set search_path = public, pg_temp
as $$
declare
  i integer;
begin
  if jsonb_typeof(rings) <> 'array' or jsonb_array_length(rings) = 0 then return false; end if;
  if not public.w_point_in_ring(p_lng,p_lat,rings->0) then return false; end if;
  for i in 1..jsonb_array_length(rings)-1 loop
    if public.w_point_in_ring(p_lng,p_lat,rings->i) then return false; end if;
  end loop;
  return true;
exception when others then
  return false;
end;
$$;

create or replace function public.w_geojson_contains_point(g jsonb, p_lng numeric, p_lat numeric)
returns boolean
language plpgsql immutable
set search_path = public, pg_temp
as $$
declare
  geom jsonb;
  gtype text;
  i integer;
begin
  if coalesce(g->>'type','') = 'Feature' then geom := g->'geometry'; else geom := g; end if;
  gtype := geom->>'type';
  if gtype = 'Polygon' then
    return public.w_polygon_contains_point(p_lng,p_lat,geom->'coordinates');
  elsif gtype = 'MultiPolygon' then
    for i in 0..jsonb_array_length(geom->'coordinates')-1 loop
      if public.w_polygon_contains_point(p_lng,p_lat,geom->'coordinates'->i) then return true; end if;
    end loop;
  end if;
  return false;
exception when others then
  return false;
end;
$$;

-- Atomic order creation: server reads product prices and zone fees; browser cannot set totals.
create or replace function public.w_place_order(p_address text, p_location jsonb, p_items jsonb)
returns uuid
language plpgsql
security definer
set search_path = public, auth, pg_temp
as $$
declare
  v_user uuid := auth.uid();
  v_lng numeric;
  v_lat numeric;
  v_zone public.w_zones%rowtype;
  v_item jsonb;
  v_product public.w_products%rowtype;
  v_order_id uuid;
  v_shop_id uuid;
  v_qty integer;
  v_subtotal numeric(10,2) := 0;
  v_count integer := 0;
begin
  if v_user is null then raise exception 'يجب تسجيل الدخول قبل الطلب'; end if;
  if p_address is null or length(trim(p_address)) < 5 or length(p_address) > 500 then
    raise exception 'عنوان التوصيل غير صحيح';
  end if;
  if coalesce(jsonb_typeof(p_location),'') <> 'object' or coalesce(p_location->>'type','') <> 'Point' or
     coalesce(jsonb_typeof(p_location->'coordinates'),'') <> 'array' or coalesce(jsonb_array_length(p_location->'coordinates'),0) <> 2 then
    raise exception 'موقع التوصيل غير صحيح';
  end if;
  v_lng := (p_location->'coordinates'->>0)::numeric;
  v_lat := (p_location->'coordinates'->>1)::numeric;
  if v_lng < -180 or v_lng > 180 or v_lat < -90 or v_lat > 90 then raise exception 'إحداثيات الموقع غير صحيحة'; end if;
  if coalesce(jsonb_typeof(p_items),'') <> 'array' or coalesce(jsonb_array_length(p_items),0) < 1 or coalesce(jsonb_array_length(p_items),0) > 50 then
    raise exception 'السلة غير صحيحة';
  end if;

  for v_item in select value from jsonb_array_elements(p_items) loop
    if coalesce(jsonb_typeof(v_item->'quantity'),'') <> 'number' then raise exception 'كمية المنتج غير صحيحة'; end if;
    v_qty := (v_item->>'quantity')::integer;
    if v_qty < 1 or v_qty > 50 then raise exception 'كمية المنتج يجب أن تكون بين 1 و50'; end if;
    select p.* into v_product
    from public.w_products p
    join public.w_shops s on s.id = p.shop_id and s.is_active = true
    where p.id = (v_item->>'product_id')::uuid and p.is_available = true
    for share of p;
    if not found then raise exception 'أحد المنتجات لم يعد متاحًا'; end if;
    if v_product.price <= 0 then raise exception 'سعر أحد المنتجات غير صالح'; end if;
    if v_shop_id is null then v_shop_id := v_product.shop_id;
    elsif v_shop_id <> v_product.shop_id then raise exception 'كل طلب يجب أن يكون من محل واحد'; end if;
    v_subtotal := v_subtotal + (v_product.price * v_qty);
    v_count := v_count + 1;
  end loop;

  select z.* into v_zone
  from public.w_zones z
  where z.is_active = true and public.w_geojson_contains_point(z.geojson,v_lng,v_lat)
  order by z.created_at asc
  limit 1;
  if not found then raise exception 'العنوان خارج مناطق التوصيل حاليًا'; end if;

  insert into public.w_orders(customer_id,zone_id,delivery_address,location,subtotal,delivery_fee,total,payment_method,payment_status,status)
  values(v_user,v_zone.id,trim(p_address),p_location,v_subtotal,v_zone.delivery_fee,v_subtotal+v_zone.delivery_fee,'cash','pending','pending')
  returning id into v_order_id;

  for v_item in select value from jsonb_array_elements(p_items) loop
    v_qty := (v_item->>'quantity')::integer;
    select p.* into v_product from public.w_products p
    where p.id = (v_item->>'product_id')::uuid and p.is_available = true and p.shop_id = v_shop_id;
    insert into public.w_order_items(order_id,product_id,product_name,unit_price,quantity,line_total)
    values(v_order_id,v_product.id,v_product.name,v_product.price,v_qty,v_product.price*v_qty);
  end loop;
  return v_order_id;
end;
$$;

-- Enable RLS and replace the policies with least-privilege rules.
alter table public.w_profiles enable row level security;
alter table public.w_shops enable row level security;
alter table public.w_products enable row level security;
alter table public.w_zones enable row level security;
alter table public.w_orders enable row level security;
alter table public.w_order_items enable row level security;

drop policy if exists w_profile_read_self on public.w_profiles;
drop policy if exists w_profile_admin_update on public.w_profiles;
create policy w_profile_read_self on public.w_profiles for select to authenticated using (id=auth.uid() or public.w_is_admin());
create policy w_profile_admin_update on public.w_profiles for update to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

drop policy if exists w_shops_public_read on public.w_shops;
drop policy if exists w_shops_admin_all on public.w_shops;
create policy w_shops_public_read on public.w_shops for select to anon,authenticated using (is_active or public.w_is_admin());
create policy w_shops_admin_all on public.w_shops for all to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

drop policy if exists w_products_public_read on public.w_products;
drop policy if exists w_products_admin_all on public.w_products;
create policy w_products_public_read on public.w_products for select to anon,authenticated using ((is_available and exists(select 1 from public.w_shops s where s.id=shop_id and s.is_active)) or public.w_is_admin());
create policy w_products_admin_all on public.w_products for all to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

drop policy if exists w_zones_public_read on public.w_zones;
drop policy if exists w_zones_admin_all on public.w_zones;
create policy w_zones_public_read on public.w_zones for select to anon,authenticated using (is_active or public.w_is_admin());
create policy w_zones_admin_all on public.w_zones for all to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

drop policy if exists w_orders_customer_read on public.w_orders;
drop policy if exists w_orders_customer_insert on public.w_orders;
drop policy if exists w_orders_admin_update on public.w_orders;
create policy w_orders_customer_read on public.w_orders for select to authenticated using (customer_id=auth.uid() or public.w_is_admin());
create policy w_orders_admin_update on public.w_orders for update to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

drop policy if exists w_items_customer_read on public.w_order_items;
drop policy if exists w_items_customer_insert on public.w_order_items;
drop policy if exists w_items_admin_all on public.w_order_items;
create policy w_items_customer_read on public.w_order_items for select to authenticated using (exists(select 1 from public.w_orders o where o.id=order_id and (o.customer_id=auth.uid() or public.w_is_admin())));
create policy w_items_admin_all on public.w_order_items for all to authenticated using (public.w_is_admin()) with check (public.w_is_admin());

-- Explicit least-privilege table grants. Orders can only be created through w_place_order.
revoke all on public.w_profiles, public.w_shops, public.w_products, public.w_zones, public.w_orders, public.w_order_items from anon, authenticated;
grant usage on schema public to anon, authenticated;
grant select on public.w_shops, public.w_products, public.w_zones to anon, authenticated;
grant select, update on public.w_profiles to authenticated;
grant insert, update, delete on public.w_shops, public.w_products, public.w_zones to authenticated;
grant select, update on public.w_orders to authenticated;
grant select on public.w_order_items to authenticated;
revoke insert, delete on public.w_orders, public.w_order_items from anon, authenticated;
revoke all on function public.w_create_profile() from public, anon, authenticated;
revoke all on function public.w_is_admin() from public, anon, authenticated;
revoke all on function public.w_point_in_ring(numeric,numeric,jsonb) from public, anon, authenticated;
revoke all on function public.w_polygon_contains_point(numeric,numeric,jsonb) from public, anon, authenticated;
revoke all on function public.w_geojson_contains_point(jsonb,numeric,numeric) from public, anon, authenticated;
revoke all on function public.w_place_order(text,jsonb,jsonb) from public, anon;
grant execute on function public.w_is_admin() to anon, authenticated;
grant execute on function public.w_place_order(text,jsonb,jsonb) to authenticated;

-- After creating the owner account and confirming its email, run WASSALNI_MAKE_ADMIN.sql.
