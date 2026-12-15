-- Request photo (2026-12-15): optional photo(s) on requests, like ad gallery.
alter table public.requests add column if not exists image_url text;
alter table public.requests add column if not exists images jsonb not null default '[]'::jsonb;

-- Demo requests: give about half of them a matching-category photo
-- (borrowed from a demo ad in the same category, so it fits the request).
update public.requests r
set images = coalesce((
      select a.images from public.ads a
      where a.category = r.category
        and a.local_ad_id like 'demo20261214-%'
        and jsonb_array_length(coalesce(a.images,'[]'::jsonb)) > 0
      order by a.created_at limit 1), '[]'::jsonb)
where r.local_request_id like 'demo20261214-%'
  and (abs(hashtext(r.local_request_id)) % 2) = 0;

update public.requests
set image_url = images->>0
where local_request_id like 'demo20261214-%'
  and jsonb_array_length(coalesce(images,'[]'::jsonb)) > 0;

select count(*) as demo_requests_with_photo
from public.requests
where local_request_id like 'demo20261214-%'
  and jsonb_array_length(coalesce(images,'[]'::jsonb)) > 0;
