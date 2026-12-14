-- In-app phone verification (2026-12-15) — run once in Supabase SQL editor.
alter table public.profiles add column if not exists verify_status text;
alter table public.profiles add column if not exists verify_code text;
alter table public.profiles add column if not exists verify_requested_at timestamptz;

create or replace function public.guard_verify_fields() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if public.guard_bypass() or public.is_admin_or_staff() then return new; end if;
  -- members may only request verification for themselves
  if tg_op = 'INSERT' then
    new.verified := false;
    if new.verify_status is distinct from 'pending' then new.verify_status := null; end if;
    return new;
  end if;
  -- changing phone clears verification + pending request
  if new.phone is distinct from old.phone then
    new.verified := false; new.verify_status := null; new.verify_code := null;
    return new;
  end if;
  new.verified := old.verified;
  if new.verify_status is distinct from old.verify_status
     and new.verify_status is distinct from 'pending' then
    new.verify_status := old.verify_status;
  end if;
  return new;
end $$;

drop trigger if exists b2_guard_verify_fields on public.profiles;
create trigger b2_guard_verify_fields before insert or update on public.profiles
  for each row execute function public.guard_verify_fields();

select column_name from information_schema.columns
where table_schema='public' and table_name='profiles'
  and column_name like 'verify_%' order by column_name;
