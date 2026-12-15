-- معرض صور الإعلان: حتى ٤ صور (2026-12-15)
alter table public.ads add column if not exists images jsonb not null default '[]'::jsonb;

-- تعبئة الصورة الحالية كأول صورة للإعلانات القديمة
update public.ads
set images = jsonb_build_array(image_url)
where image_url is not null
  and image_url <> ''
  and (images is null or images = '[]'::jsonb);

-- تحقق: عدد أعمدة images وعدد الإعلانات بصور متعددة
select
  (select count(*) from information_schema.columns
    where table_schema='public' and table_name='ads' and column_name='images') as images_column,
  (select count(*) from public.ads where jsonb_array_length(images) > 1) as ads_multi_photo;
