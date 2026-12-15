-- Request lifecycle fix 2026-12-15
-- 1) Accept allowed from pending OR negotiating (UI offers accept after negotiation).
-- 2) Accept rejects other pending+negotiating offers.
-- 3) Negotiate sets request status negotiating (client already expects it).
-- 4) Offer insert blocked unless request open (new/offers/negotiating);
--    first offer bumps request new -> offers server-side.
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
    update public.requests set status = 'progress' where id = v_req.id;
  elsif p_action = 'reject' then
    update public.offers set status = 'rejected' where id = v_offer.id;
  else
    update public.offers set status = 'negotiating' where id = v_offer.id;
    update public.requests set status = 'negotiating' where id = v_req.id;
  end if;
end $$;

-- guard_offers: same as fix-batch1-phaseB + open-request check + new->offers bump.
-- NOTE: the bump updates requests inside the offers trigger; requests guard
-- allows new->offers for the owner only, so use system_action around it.
create or replace function public.guard_offers() returns trigger
language plpgsql security definer set search_path = '' as $$
declare v_req public.requests%rowtype;
begin
  if public.guard_bypass() then return new; end if;
  if tg_op = 'INSERT' then
    perform public.ensure_my_profile();
    select * into v_req from public.requests r
    where r.id = new.request_id
       or (new.local_request_id is not null
           and r.local_request_id = new.local_request_id)
    limit 1;
    if not found then
      raise exception 'request not found' using errcode = '22023'; end if;
    if v_req.status not in ('new','offers','negotiating') then
      raise exception 'request not open for offers' using errcode = '22023'; end if;
    new.request_id := v_req.id;
    new.local_request_id := v_req.local_request_id;
    if not public.is_admin_or_staff() then
      if v_req.user_id = auth.uid() then
        raise exception 'cannot offer on own request' using errcode = '42501'; end if;
      new.user_id := auth.uid();
      new.local_user_id := public.my_local_user_id();
      new.status := 'pending';
    end if;
    if v_req.status = 'new' then
      perform set_config('app.system_action','1',true);
      update public.requests set status = 'offers' where id = v_req.id;
      perform set_config('app.system_action','',true);
    end if;
    return new;
  end if;
  new.id := old.id; new.user_id := old.user_id;
  new.local_offer_id := old.local_offer_id;
  new.local_user_id := old.local_user_id;
  new.request_id := old.request_id;
  new.local_request_id := old.local_request_id;
  new.created_at := old.created_at;
  if public.is_admin_or_staff() then return new; end if;
  if old.user_id is distinct from auth.uid() then
    raise exception 'not your offer (request owner uses transition_offer RPC)'
      using errcode = '42501'; end if;
  if new.status is distinct from old.status then
    raise exception 'offer status protected' using errcode = '42501'; end if;
  if old.status <> 'pending'
     and (new.price, new.message, new.duration)
         is distinct from (old.price, old.message, old.duration) then
    raise exception 'offer locked after decision' using errcode = '42501'; end if;
  return new;
end $$;
