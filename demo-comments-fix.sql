-- Minya demo comments fix 2026-12-14 (idempotent; run in Supabase SQL editor)
-- Root causes fixed:
-- 1) App keys pulled reviews by reviews.target_id, but demo ads open by
--    ads.local_ad_id (demo20261214-adXX) while seeded reviews used ads.id UUID.
-- 2) All 60 seeded reviews have stars>0, so app puts them in rated-reviews
--    section; comments section only shows stars IS NULL (commentOnly).
begin;

-- 1) Re-key existing demo rated reviews to the ad's local id the app opens with.
update public.reviews r
set target_id = a.local_ad_id
from public.ads a
where r.target_type = 'ad'
  and r.local_review_id like 'demo20261214-%'
  and a.local_ad_id like 'demo20261214-%'
  and r.target_id::text = a.id::text;

-- 2) Two comment-only rows (stars null) per demo ad, deterministic + idempotent.
with demo_ads as (
  select a.id, a.local_ad_id, a.user_id,
         row_number() over (order by a.local_ad_id) as rn
  from public.ads a
  where a.local_ad_id like 'demo20261214-%'
),
authors as (
  select array[
    'd4e4cccf-8d10-5571-89aa-5fcdae0f565a',
    '42a2566b-25d2-5b85-b588-830c6a333dd8',
    'e40880dc-cfbb-5c61-a0ca-2f485a260c4c',
    '270b68db-ab0c-57e5-8cb6-a4a1697015a4'
  ]::uuid[] as ids
),
bodies as (
  select array[
    'السلام عليكم، السعر ده نهائي ولا فيه تفاوض بسيط؟',
    'بتشتغل في كل مراكز المنيا ولا مركزك بس؟',
    'ممكن أعرف مواعيد الشغل والحجز بيكون قبلها بكام يوم؟',
    'تعاملت معاه قبل كده وكان محترم، ربنا يوفقك.',
    'هل التوصيل/المعاينة متاحة لحد البيت؟',
    'شغل نضيف ما شاء الله، أنصح بيه.',
    'لو سمحت ابعت لي التفاصيل على الواتساب.',
    'السعر مناسب مقارنة بأسعار السوق اليومين دول.'
  ] as txt
),
gen as (
  select d.local_ad_id, d.rn, k.n,
         au.ids[1 + ((d.rn + k.n) % 4)] as author_id,
         b.txt[1 + ((d.rn * 2 + k.n) % 8)] as body,
         now() - ((d.rn + k.n * 17) % 55 + 2) * interval '1 day' as created_at
  from demo_ads d
  cross join (values (1),(2)) as k(n)
  cross join authors au
  cross join bodies b
)
insert into public.reviews
  (id, user_id, local_user_id, target_type, target_id, stars, body, local_review_id, created_at)
select
  md5('demo20261214-cmt-' || g.local_ad_id || '-' || g.n)::uuid,
  g.author_id, g.author_id::text, 'ad', g.local_ad_id, null, g.body,
  'demo20261214-cmt-' || g.local_ad_id || '-' || g.n,
  g.created_at
from gen g
on conflict (local_review_id) do update
  set target_id = excluded.target_id,
      stars = null,
      body = excluded.body,
      user_id = excluded.user_id,
      local_user_id = excluded.local_user_id,
      created_at = excluded.created_at;

commit;

-- Verification: expect demo_ads=54, ads_without_comments=0, min_comments>=2
select
  (select count(*) from public.ads where local_ad_id like 'demo20261214-%') as demo_ads,
  (select count(*) from public.reviews
     where local_review_id like 'demo20261214-cmt-%' and stars is null) as demo_comments,
  (select count(*) from public.ads a
     where a.local_ad_id like 'demo20261214-%'
       and not exists (select 1 from public.reviews r
                       where r.target_type='ad' and r.stars is null
                         and r.target_id::text = a.local_ad_id)) as ads_without_comments,
  (select min(c) from (select count(r.id) c from public.ads a
     left join public.reviews r
       on r.target_type='ad' and r.stars is null and r.target_id::text = a.local_ad_id
     where a.local_ad_id like 'demo20261214-%' group by a.local_ad_id) s) as min_comments_per_ad,
  (select count(*) from public.reviews
     where local_review_id like 'demo20261214-%' and stars is not null) as demo_rated_reviews;
