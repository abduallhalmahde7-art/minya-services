-- Web Push (إشعارات التليفون من فوق) — 2026-12-15
-- جدول اشتراكات Push + RPC حفظ آمن + تريجر على إدخال إشعار جديد
-- ينادي Edge Function ‏send-push عبر pg_net.
-- قبل التفعيل الكامل لازم (مرة واحدة من لوحة Supabase):
--   1) Edge Function secrets: VAPID_PUBLIC_KEY / VAPID_PRIVATE_KEY / VAPID_SUBJECT
--   2) Vault secret باسم push_service_key فيه service_role key
-- من غير الخطوتين دول التريجر بيعدي بهدوء من غير ما يكسر إدخال الإشعارات.

create extension if not exists pg_net;

create table if not exists public.push_subscriptions (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null,
  local_user_id text,
  endpoint text not null unique,
  p256dh text not null,
  auth text not null,
  user_agent text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists ix_push_subs_user on public.push_subscriptions(user_id);

alter table public.push_subscriptions enable row level security;
drop policy if exists push_subs_own on public.push_subscriptions;
create policy push_subs_own on public.push_subscriptions
  for all to authenticated
  using (user_id = auth.uid())
  with check (user_id = auth.uid());

-- حفظ الاشتراك بهوية مجبرة من الجلسة (العميل ما يقدرش يسجل لغيره)
create or replace function public.upsert_push_subscription(
  p_endpoint text, p_p256dh text, p_auth text, p_ua text
) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'auth required' using errcode = '42501'; end if;
  if length(coalesce(p_endpoint,'')) < 20 or length(p_endpoint) > 1000
     or length(coalesce(p_p256dh,'')) < 20 or length(coalesce(p_auth,'')) < 10 then
    raise exception 'invalid subscription' using errcode = '22023';
  end if;
  insert into public.push_subscriptions (user_id, local_user_id, endpoint, p256dh, auth, user_agent)
  values (auth.uid(), public.my_local_user_id(), p_endpoint, p_p256dh, p_auth, left(coalesce(p_ua,''),200))
  on conflict (endpoint) do update
    set user_id = excluded.user_id,
        local_user_id = excluded.local_user_id,
        p256dh = excluded.p256dh,
        auth = excluded.auth,
        user_agent = excluded.user_agent,
        updated_at = now();
end $$;
revoke all on function public.upsert_push_subscription(text,text,text,text) from public, anon;
grant execute on function public.upsert_push_subscription(text,text,text,text) to authenticated;

-- تريجر: كل إشعار جديد -> Push لأجهزة المستلم
create or replace function public.push_on_notification()
returns trigger
language plpgsql security definer set search_path = '' as $$
declare
  v_key text;
  v_url text := 'https://pyjgonvytukofhemmhsd.supabase.co/functions/v1/send-push';
begin
  if new.user_id is null then return new; end if;
  if not exists (select 1 from public.push_subscriptions s where s.user_id = new.user_id) then
    return new;
  end if;
  begin
    select decrypted_secret into v_key
    from vault.decrypted_secrets where name = 'push_service_key' limit 1;
  exception when others then v_key := null;
  end;
  if v_key is null or v_key = '' then return new; end if;
  perform net.http_post(
    url := v_url,
    headers := jsonb_build_object(
      'Content-Type', 'application/json',
      'Authorization', 'Bearer ' || v_key),
    body := jsonb_build_object(
      'user_id', new.user_id,
      'title', coalesce(new.title, 'خدمات المنيا'),
      'body', coalesce(new.body, ''),
      'target_type', coalesce(new.target_type, 'none'),
      'target_id', coalesce(new.target_id, ''),
      'notif_id', new.id)
  );
  return new;
exception when others then
  return new; -- الـ Push عمره ما يكسر إدخال الإشعار
end $$;

drop trigger if exists trg_push_on_notification on public.notifications;
create trigger trg_push_on_notification
  after insert on public.notifications
  for each row execute function public.push_on_notification();

-- تحقق
select
  (select count(*) from information_schema.tables
    where table_schema='public' and table_name='push_subscriptions') as push_table,
  (select count(*) from pg_trigger where tgname='trg_push_on_notification') as push_trigger;
