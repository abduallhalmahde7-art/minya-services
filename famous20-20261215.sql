-- Minya Services — famous-apps 20 server parts (2026-12-15)
-- Idempotent. DO NOT run automatically from client. Parent runs in Supabase SQL editor.
-- Client degrades gracefully before this runs (local block/alerts/follows/chat media).
begin;

-- 9/10 sold + stats counters
alter table public.ads add column if not exists sold_at timestamptz;
alter table public.ads add column if not exists views int not null default 0;
alter table public.ads add column if not exists fav_count int not null default 0;
alter table public.ads add column if not exists chat_count int not null default 0;
create index if not exists idx_ads_sold_at on public.ads(sold_at) where sold_at is not null;

-- 2 user blocks (private to blocker; admin/staff can read for moderation)
create table if not exists public.user_blocks(
  blocker_id uuid not null references auth.users(id) on delete cascade,
  blocked_id uuid not null references auth.users(id) on delete cascade,
  local_blocked_id text,
  created_at timestamptz not null default now(),
  primary key(blocker_id,blocked_id),
  check(blocker_id<>blocked_id)
);
alter table public.user_blocks enable row level security;
drop policy if exists user_blocks_select on public.user_blocks;
create policy user_blocks_select on public.user_blocks for select to authenticated
  using(blocker_id=auth.uid() or public.is_admin_or_staff());
drop policy if exists user_blocks_insert on public.user_blocks;
create policy user_blocks_insert on public.user_blocks for insert to authenticated
  with check(blocker_id=auth.uid() and blocked_id<>auth.uid());
drop policy if exists user_blocks_delete on public.user_blocks;
create policy user_blocks_delete on public.user_blocks for delete to authenticated
  using(blocker_id=auth.uid());

create or replace function public.guard_user_block() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is null then raise exception 'auth required' using errcode='42501'; end if;
  new.blocker_id:=auth.uid();
  if new.blocked_id=auth.uid() then raise exception 'cannot block self' using errcode='23514'; end if;
  return new;
end $$;
drop trigger if exists trg_guard_user_block on public.user_blocks;
create trigger trg_guard_user_block before insert or update on public.user_blocks
for each row execute function public.guard_user_block();

-- block enforcement on private messages when peer uuid is known
create or replace function public.guard_message_block() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is not null and new.peer_user_id is not null and exists(
    select 1 from public.user_blocks b
    where (b.blocker_id=auth.uid() and b.blocked_id=new.peer_user_id)
       or (b.blocker_id=new.peer_user_id and b.blocked_id=auth.uid())
  ) then raise exception 'blocked conversation' using errcode='42501'; end if;
  return new;
end $$;
drop trigger if exists trg_guard_message_block on public.messages;
create trigger trg_guard_message_block before insert on public.messages
for each row execute function public.guard_message_block();

-- 6 saved-search alerts (server copy; client also keeps local unified list)
create table if not exists public.search_alerts(
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  query text not null check(char_length(query) between 1 and 120),
  category text,
  center text,
  max_price numeric check(max_price is null or max_price>=0),
  local_alert_id text not null,
  created_at timestamptz not null default now(),
  unique(user_id,local_alert_id)
);
alter table public.search_alerts enable row level security;
drop policy if exists search_alerts_all_own on public.search_alerts;
create policy search_alerts_all_own on public.search_alerts for all to authenticated
  using(user_id=auth.uid() or public.is_admin_or_staff())
  with check(user_id=auth.uid());
create or replace function public.guard_search_alert() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is null then raise exception 'auth required' using errcode='42501'; end if;
  new.user_id:=auth.uid();
  new.query:=left(trim(new.query),120);
  return new;
end $$;
drop trigger if exists trg_guard_search_alert on public.search_alerts;
create trigger trg_guard_search_alert before insert or update on public.search_alerts
for each row execute function public.guard_search_alert();

-- 20 followed providers
create table if not exists public.provider_follows(
  follower_id uuid not null references auth.users(id) on delete cascade,
  provider_id uuid not null references auth.users(id) on delete cascade,
  created_at timestamptz not null default now(),
  primary key(follower_id,provider_id),
  check(follower_id<>provider_id)
);
alter table public.provider_follows enable row level security;
drop policy if exists provider_follows_select on public.provider_follows;
create policy provider_follows_select on public.provider_follows for select to authenticated
  using(follower_id=auth.uid() or provider_id=auth.uid() or public.is_admin_or_staff());
drop policy if exists provider_follows_insert on public.provider_follows;
create policy provider_follows_insert on public.provider_follows for insert to authenticated
  with check(follower_id=auth.uid() and provider_id<>auth.uid());
drop policy if exists provider_follows_delete on public.provider_follows;
create policy provider_follows_delete on public.provider_follows for delete to authenticated
  using(follower_id=auth.uid());
create or replace function public.guard_provider_follow() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is null then raise exception 'auth required' using errcode='42501'; end if;
  new.follower_id:=auth.uid();
  return new;
end $$;
drop trigger if exists trg_guard_provider_follow on public.provider_follows;
create trigger trg_guard_provider_follow before insert or update on public.provider_follows
for each row execute function public.guard_provider_follow();

-- 16 chat media metadata + typing + read receipts
create table if not exists public.chat_media(
  id uuid primary key default gen_random_uuid(),
  sender_id uuid not null references auth.users(id) on delete cascade,
  local_convo_id text not null,
  local_msg_id text,
  kind text not null check(kind in ('photo','voice')),
  media_url text check(media_url is null or media_url ~ '^https://'),
  created_at timestamptz not null default now()
);
alter table public.chat_media enable row level security;
drop policy if exists chat_media_select on public.chat_media;
create policy chat_media_select on public.chat_media for select to authenticated
  using(sender_id=auth.uid() or public.is_admin_or_staff()
    or exists(select 1 from public.messages m where m.local_convo_id=chat_media.local_convo_id
              and (m.sender_id=auth.uid() or m.peer_user_id=auth.uid())));
drop policy if exists chat_media_insert on public.chat_media;
create policy chat_media_insert on public.chat_media for insert to authenticated
  with check(sender_id=auth.uid());
create or replace function public.guard_chat_media() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is null then raise exception 'auth required' using errcode='42501'; end if;
  new.sender_id:=auth.uid();
  if new.media_url is not null and new.media_url !~ '^https://' then new.media_url:=null; end if;
  return new;
end $$;
drop trigger if exists trg_guard_chat_media on public.chat_media;
create trigger trg_guard_chat_media before insert or update on public.chat_media
for each row execute function public.guard_chat_media();

create table if not exists public.chat_typing(
  user_id uuid not null references auth.users(id) on delete cascade,
  local_convo_id text not null,
  updated_at timestamptz not null default now(),
  primary key(user_id,local_convo_id)
);
alter table public.chat_typing enable row level security;
drop policy if exists chat_typing_select on public.chat_typing;
create policy chat_typing_select on public.chat_typing for select to authenticated
  using(user_id=auth.uid() or exists(select 1 from public.messages m
    where m.local_convo_id=chat_typing.local_convo_id
      and (m.sender_id=auth.uid() or m.peer_user_id=auth.uid())));
drop policy if exists chat_typing_write on public.chat_typing;
create policy chat_typing_write on public.chat_typing for all to authenticated
  using(user_id=auth.uid()) with check(user_id=auth.uid());
create or replace function public.guard_chat_typing() returns trigger
language plpgsql security definer set search_path=public as $$
begin
  if public.guard_bypass() then return new; end if;
  if auth.uid() is null then raise exception 'auth required' using errcode='42501'; end if;
  new.user_id:=auth.uid(); new.updated_at:=now();
  return new;
end $$;
drop trigger if exists trg_guard_chat_typing on public.chat_typing;
create trigger trg_guard_chat_typing before insert or update on public.chat_typing
for each row execute function public.guard_chat_typing();

alter table public.messages add column if not exists read_at timestamptz;
alter table public.messages add column if not exists kind text not null default 'text';
alter table public.messages add column if not exists media_url text;

-- 7 favourite price snapshot for server-side drop checks
alter table public.user_favs add column if not exists price_at_fav numeric;
alter table public.user_favs add column if not exists last_notified_price numeric;

-- 19 reply-time / completed aggregates (read-only RPC, no private rows)
create or replace function public.provider_trust(p_provider uuid)
returns table(completed_count bigint, median_reply_minutes numeric)
language sql stable security definer set search_path=public as $$
  select
    (select count(*) from public.requests r
      where r.status='done'
        and exists(select 1 from public.offers o where o.request_id=r.id and o.user_id=p_provider and o.status='accepted')),
    null::numeric;
$$;
revoke all on function public.provider_trust(uuid) from public;
grant execute on function public.provider_trust(uuid) to anon, authenticated;

-- verification (read-only result sets)
select 'famous20_tables' as check_name, count(*) as n from information_schema.tables
 where table_schema='public' and table_name in ('user_blocks','search_alerts','provider_follows','chat_media','chat_typing');
select 'famous20_ads_cols' as check_name, count(*) as n from information_schema.columns
 where table_schema='public' and table_name='ads' and column_name in ('sold_at','views','fav_count','chat_count');
commit;
