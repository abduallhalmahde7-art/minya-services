-- Request completion follow-up 2026-12-15
-- accepted_at stamped on offer accept; provider_done / snooze / problem /
-- remind stages / auto-complete (7d, snooze capped 14d) via RPC only.
alter table public.requests
  add column if not exists accepted_at timestamptz,
  add column if not exists provider_done_at timestamptz,
  add column if not exists follow_snooze_until timestamptz,
  add column if not exists follow_reminded_stage int not null default 0,
  add column if not exists auto_completed_at timestamptz,
  add column if not exists completed_at timestamptz,
  add column if not exists problem_reported_at timestamptz,
  add column if not exists started_at timestamptz,
  add column if not exists dispute_at timestamptz,
  add column if not exists dispute_resolved_at timestamptz;

-- Backfill: progress requests with an accepted offer get accepted_at=now()
-- (follow-up clock starts at deploy, nobody auto-completes instantly).
update public.requests r set accepted_at = now()
where r.status = 'progress' and r.accepted_at is null
  and exists (select 1 from public.offers o
              where o.status = 'accepted'
                and (o.request_id = r.id or o.local_request_id = r.local_request_id));

-- transition_offer: lifecycle version + accepted_at stamp on accept.
create or replace function public.transition_offer(
  p_offer_id uuid, p_local_offer_id text, p_action text
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_offer public.offers%rowtype;
  v_req public.requests%rowtype;
begin
  if auth.uid() is null then raise exception 'auth required' using errcode = '42501'; end if;
  if p_action not in ('accept','reject','negotiate') then
    raise exception 'invalid action' using errcode = '22023';
  end if;
  select * into v_offer from public.offers o
  where (p_offer_id is not null and o.id = p_offer_id)
     or (p_offer_id is null and o.local_offer_id = p_local_offer_id)
  for update;
  if not found then raise exception 'offer not found' using errcode = '22023'; end if;
  select * into v_req from public.requests r
  where r.id = v_offer.request_id
     or (v_offer.local_request_id is not null
         and r.local_request_id = v_offer.local_request_id)
  for update;
  if not found then raise exception 'request not found' using errcode = '22023'; end if;
  if not public.is_admin_or_staff() and v_req.user_id is distinct from auth.uid() then
    raise exception 'only request owner' using errcode = '42501';
  end if;
  if p_action = 'accept' and v_offer.status not in ('pending','negotiating') then
    raise exception 'offer not pending' using errcode = '22023';
  end if;
  if p_action in ('accept','negotiate')
     and v_req.status not in ('new','offers','negotiating') then
    raise exception 'request not open' using errcode = '22023';
  end if;
  perform set_config('app.system_action','1',true);
  if p_action = 'accept' then
    update public.offers set status = 'rejected'
    where (request_id = v_req.id
           or local_request_id = v_req.local_request_id)
      and id <> v_offer.id and status in ('pending','negotiating');
    update public.offers set status = 'accepted' where id = v_offer.id;
    update public.requests
       set status = 'progress', accepted_at = now(),
           provider_done_at = null, follow_snooze_until = null,
           follow_reminded_stage = 0, problem_reported_at = null
     where id = v_req.id;
  elsif p_action = 'reject' then
    update public.offers set status = 'rejected' where id = v_offer.id;
  else
    update public.offers set status = 'negotiating' where id = v_offer.id;
    update public.requests set status = 'negotiating' where id = v_req.id;
  end if;
end $$;

-- Follow-up actions. Server computes all timestamps; client cannot forge.
create or replace function public.request_followup(
  p_request_id uuid, p_local_request_id text, p_action text
) returns void
language plpgsql security definer set search_path = '' as $$
declare
  v_req public.requests%rowtype;
  v_provider uuid;
  v_due timestamptz;
begin
  if auth.uid() is null then raise exception 'auth required' using errcode = '42501'; end if;
  if p_action not in ('started','provider_done','snooze','problem','dispute','dispute_complete','dispute_resume','remind1','remind2','remind3','auto_complete') then
    raise exception 'invalid action' using errcode = '22023';
  end if;
  select * into v_req from public.requests r
  where (p_request_id is not null and r.id = p_request_id)
     or (p_request_id is null and r.local_request_id = p_local_request_id)
  for update;
  if not found then raise exception 'request not found' using errcode = '22023'; end if;
  select o.user_id into v_provider from public.offers o
  where o.status = 'accepted'
    and (o.request_id = v_req.id or o.local_request_id = v_req.local_request_id)
  limit 1;
  perform set_config('app.system_action','1',true);
  if p_action = 'started' then
    if v_provider is distinct from auth.uid() then
      raise exception 'only accepted provider' using errcode = '42501'; end if;
    if v_req.status <> 'progress' then
      raise exception 'request not in progress' using errcode = '22023'; end if;
    update public.requests set started_at = coalesce(started_at, now()) where id = v_req.id;
  elsif p_action = 'provider_done' then
    if v_provider is distinct from auth.uid() then
      raise exception 'only accepted provider' using errcode = '42501'; end if;
    if v_req.status <> 'progress' then
      raise exception 'request not in progress' using errcode = '22023'; end if;
    update public.requests set provider_done_at = coalesce(provider_done_at, now())
     where id = v_req.id;
  elsif p_action in ('snooze','problem','dispute','remind1','remind2','remind3') then
    if v_req.user_id is distinct from auth.uid() and not public.is_admin_or_staff() then
      raise exception 'only request owner' using errcode = '42501'; end if;
    if v_req.status <> 'progress' then
      raise exception 'request not in progress' using errcode = '22023'; end if;
    if p_action = 'snooze' then
      update public.requests
         set follow_snooze_until = least(now() + interval '2 days',
                                         coalesce(accepted_at, now()) + interval '14 days')
       where id = v_req.id;
    elsif p_action in ('problem','dispute') then
      update public.requests
         set problem_reported_at = now(), dispute_at = now(), dispute_resolved_at = null,
             follow_snooze_until = least(now() + interval '2 days',
                                         coalesce(accepted_at, now()) + interval '14 days')
       where id = v_req.id;
    else
      update public.requests
         set follow_reminded_stage = greatest(follow_reminded_stage,
                                              substring(p_action from 7)::int)
       where id = v_req.id;
    end if;
  elsif p_action in ('dispute_complete','dispute_resume') then
    if not public.is_admin_or_staff() then
      raise exception 'only admin' using errcode = '42501'; end if;
    if p_action = 'dispute_complete' then
      update public.requests set dispute_resolved_at = now(), status = 'done',
             completed_at = now() where id = v_req.id;
    else
      update public.requests set dispute_resolved_at = now(), provider_done_at = null,
             follow_snooze_until = now() + interval '2 days' where id = v_req.id;
    end if;
  else -- auto_complete: owner or accepted provider may trigger when due
    if auth.uid() is distinct from v_req.user_id
       and auth.uid() is distinct from v_provider
       and not public.is_admin_or_staff() then
      raise exception 'only participants' using errcode = '42501'; end if;
    if v_req.status <> 'progress' or v_req.accepted_at is null then
      raise exception 'request not in progress' using errcode = '22023'; end if;
    if v_req.dispute_at is not null and v_req.dispute_resolved_at is null then
      raise exception 'dispute open' using errcode = '22023'; end if;
    v_due := case when v_req.provider_done_at is not null
                  then v_req.provider_done_at + interval '48 hours'
                  else greatest(v_req.accepted_at + interval '7 days',
                                coalesce(v_req.follow_snooze_until, v_req.accepted_at))
             end;
    if now() < v_due then
      raise exception 'auto-complete not due' using errcode = '22023'; end if;
    update public.requests
       set status = 'done', auto_completed_at = now(), completed_at = now()
     where id = v_req.id;
  end if;
end $$;
revoke all on function public.request_followup(uuid, text, text) from public, anon;
grant execute on function public.request_followup(uuid, text, text) to authenticated;

-- guard_requests: phaseB version + follow-up columns protected (RPC/system only).
create or replace function public.guard_requests() returns trigger
language plpgsql security definer set search_path = '' as $$
begin
  if public.guard_bypass() then return new; end if;
  new.lat := public.round_coord(new.lat);
  new.lng := public.round_coord(new.lng);
  if tg_op = 'INSERT' then
    perform public.ensure_my_profile();
    if not public.is_admin_or_staff() then
      new.user_id := auth.uid();
      new.status := 'new';
      new.featured := false; new.featured_expires_at := null;
      new.broadcasted_at := null;
      new.accepted_at := null; new.provider_done_at := null;
      new.follow_snooze_until := null; new.follow_reminded_stage := 0;
      new.auto_completed_at := null; new.completed_at := null;
      new.problem_reported_at := null; new.started_at := null;
      new.dispute_at := null; new.dispute_resolved_at := null;
    end if;
    return new;
  end if;
  new.id := old.id; new.user_id := old.user_id;
  new.local_request_id := old.local_request_id; new.created_at := old.created_at;
  if public.is_admin_or_staff() then return new; end if;
  if old.user_id is distinct from auth.uid() then
    raise exception 'not your request' using errcode = '42501'; end if;
  if (new.accepted_at, new.provider_done_at, new.follow_snooze_until,
      new.follow_reminded_stage, new.auto_completed_at, new.problem_reported_at,
      new.started_at, new.dispute_at, new.dispute_resolved_at)
     is distinct from
     (old.accepted_at, old.provider_done_at, old.follow_snooze_until,
      old.follow_reminded_stage, old.auto_completed_at, old.problem_reported_at,
      old.started_at, old.dispute_at, old.dispute_resolved_at) then
    raise exception 'follow-up fields protected' using errcode = '42501'; end if;
  if new.completed_at is distinct from old.completed_at
     and not (new.status = 'done' and new.completed_at is not null) then
    raise exception 'completed_at protected' using errcode = '42501'; end if;
  if new.featured is distinct from old.featured
     and not (old.featured and not new.featured
              and old.featured_expires_at is not null
              and old.featured_expires_at <= now()) then
    raise exception 'featured protected' using errcode = '42501'; end if;
  if new.featured_expires_at is distinct from old.featured_expires_at
     and not (new.featured_expires_at is null
              and old.featured_expires_at is not null
              and old.featured_expires_at <= now()) then
    raise exception 'featured_expires_at protected' using errcode = '42501'; end if;
  if new.broadcasted_at is distinct from old.broadcasted_at then
    raise exception 'broadcasted_at protected' using errcode = '42501'; end if;
  if new.status is distinct from old.status and not (
       (old.status in ('new','offers','progress','negotiating')
        and new.status in ('done','closed','offers','progress','negotiating'))
       or (old.status in ('done','closed') and new.status = 'new')
     ) then
    raise exception 'status transition protected' using errcode = '42501'; end if;
  return new;
end $$;

-- ===== Server-side hourly automation (pg_cron) =====
alter table public.requests
  add column if not exists dispute_escalated_at timestamptz;

create or replace function public.followup_notify(
  p_user uuid, p_title text, p_body text, p_icon text, p_req public.requests
) returns void
language plpgsql security definer set search_path = '' as $$
begin
  if p_user is null then return; end if;
  perform set_config('app.system_action','1',true);
  insert into public.notifications
    (user_id, local_user_id, local_notif_id, title, body, icon, target_type, target_id, is_read)
  values
    (p_user,
     (select p.local_user_id from public.profiles p where p.id = p_user),
     'srv-' || gen_random_uuid()::text,
     left(p_title,160), left(p_body,600), coalesce(p_icon,'fa-bell'),
     'request', coalesce(p_req.local_request_id, p_req.id::text), false);
end $$;
revoke all on function public.followup_notify(uuid,text,text,text,public.requests)
  from public, anon, authenticated;

create or replace function public.request_followup_cron() returns void
language plpgsql security definer set search_path = '' as $$
declare
  r public.requests%rowtype;
  v_provider uuid;
  v_stage int;
  v_owner uuid;
begin
  perform set_config('app.system_action','1',true);
  for r in
    select * from public.requests
    where status = 'progress' and accepted_at is not null
    for update skip locked
  loop
    select o.user_id into v_provider from public.offers o
    where o.status = 'accepted'
      and (o.request_id = r.id or o.local_request_id = r.local_request_id)
    limit 1;

    -- Dispute escalation after 72h unresolved -> owner + staff, once.
    if r.dispute_at is not null and r.dispute_resolved_at is null then
      if r.dispute_escalated_at is null
         and now() >= r.dispute_at + interval '72 hours' then
        update public.requests set dispute_escalated_at = now() where id = r.id;
        select id into v_owner from auth.users
         where lower(email) = 'abduallhalmahde7@gmail.com' limit 1;
        perform public.followup_notify(v_owner, 'نزاع طلب محتاج حسمك',
          'نزاع طلب «' || r.title || '» مفتوح من 72 ساعة — ادخل لوحة التحكم واحسمه.',
          'fa-flag', r);
        perform public.followup_notify(s.user_id, 'نزاع طلب محتاج حسم',
          'نزاع طلب «' || r.title || '» مفتوح من 72 ساعة — ادخل لوحة التحكم واحسمه.',
          'fa-flag', r)
        from public.staff_members s where s.active and s.user_id is not null;
      end if;
      continue; -- open dispute: no auto-complete, no reminders
    end if;

    -- Provider said done: reminders at +24h (24 left) and +42h (6 left),
    -- auto-complete at +48h if client silent.
    if r.provider_done_at is not null then
      if now() >= r.provider_done_at + interval '48 hours' then
        update public.requests
           set status = 'done', auto_completed_at = now(), completed_at = now()
         where id = r.id;
        perform public.followup_notify(r.user_id, 'اكتمل طلبك تلقائياً',
          'طلب «' || r.title || '» اكتمل تلقائياً بعد 48 ساعة من تبليغ مقدم الخدمة إنه خلص — قيّمه من الطلب.',
          'fa-circle-check', r);
        perform public.followup_notify(v_provider, 'اكتمل الطلب تلقائياً',
          'طلب «' || r.title || '» اكتمل تلقائياً بعد 48 ساعة من تبليغك إن الشغل خلص.',
          'fa-circle-check', r);
      else
        v_stage := case when now() >= r.provider_done_at + interval '42 hours' then 12
                        when now() >= r.provider_done_at + interval '24 hours' then 11
                        else 0 end;
        if v_stage > r.follow_reminded_stage then
          update public.requests set follow_reminded_stage = v_stage where id = r.id;
          perform public.followup_notify(r.user_id,
            'باقي ' || (case when v_stage = 11 then '24' else '6' end) || ' ساعة لتأكيد الإتمام',
            'مقدم خدمة طلب «' || r.title || '» قال الشغل خلص — أكّد الإتمام وقيّمه، أو قول «غير مكتمل»، وإلا هيكتمل تلقائياً.',
            'fa-bell', r);
        end if;
      end if;
      continue;
    end if;

    -- Provider never said done: client reminders day 1/3/7, auto at day 7
    -- (snooze extends, capped by RPC at accepted+14d).
    if now() >= greatest(r.accepted_at + interval '7 days',
                         coalesce(r.follow_snooze_until, r.accepted_at)) then
      update public.requests
         set status = 'done', auto_completed_at = now(), completed_at = now()
       where id = r.id;
      perform public.followup_notify(r.user_id, 'اكتمل طلبك تلقائياً',
        'طلب «' || r.title || '» اكتمل تلقائياً بعد 7 أيام من قبول العرض من غير رد — قيّم مقدم الخدمة من الطلب.',
        'fa-circle-check', r);
      perform public.followup_notify(v_provider, 'اكتمل الطلب تلقائياً',
        'طلب «' || r.title || '» اكتمل تلقائياً بعد 7 أيام من قبول عرضك من غير رد من العميل.',
        'fa-circle-check', r);
    else
      v_stage := case when now() >= r.accepted_at + interval '7 days' then 3
                      when now() >= r.accepted_at + interval '3 days' then 2
                      when now() >= r.accepted_at + interval '1 day' then 1
                      else 0 end;
      if v_stage > r.follow_reminded_stage
         and now() >= coalesce(r.follow_snooze_until, r.accepted_at) then
        update public.requests set follow_reminded_stage = v_stage where id = r.id;
        perform public.followup_notify(r.user_id, 'خلص طلبك؟',
          'طلب «' || r.title || '» جارٍ تنفيذه — افتحه وأكّد الإتمام لو الشغل خلص، أو قولنا لسه شغال.',
          'fa-bell', r);
      end if;
    end if;
  end loop;
end $$;
revoke all on function public.request_followup_cron() from public, anon, authenticated;

create extension if not exists pg_cron;
select cron.unschedule(jobid) from cron.job where jobname = 'minya-request-followup';
select cron.schedule('minya-request-followup', '7 * * * *',
                     'select public.request_followup_cron()');
