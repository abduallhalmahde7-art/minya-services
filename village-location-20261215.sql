-- Centre + village display 2026-12-15: village name reverse-geocoded
-- from each member's precise location (free Nominatim, client-side).
-- Display only: «المركز — القرية». Fallback centre only when unknown.
alter table public.profiles add column if not exists village text;
alter table public.ads add column if not exists village text;
alter table public.requests add column if not exists village text;
-- Public view exposes village with the rest of the public profile.
create or replace view public.public_profiles with (security_barrier = true) as
select p.id, p.local_user_id, p.name, p.role, p.center, p.category, p.about,
       p.avatar_url, p.verified, p.gold, p.gold_expires_at, p.created_at,
       case when p.role = 'provider' then p.phone end as phone,
       case when p.role = 'provider' then p.whatsapp end as whatsapp,
       coalesce(p.exact_loc,false) as exact_loc,
       case when p.exact_loc then p.lat end as lat,
       case when p.exact_loc then p.lng end as lng,
       case when p.exact_loc then p.village end as village
from public.profiles p
where coalesce(p.banned, false) = false;
revoke all on public.public_profiles from public, anon, authenticated;
grant select on public.public_profiles to anon, authenticated;
select (select count(*) from information_schema.columns where table_schema='public' and column_name='village') as village_columns;
