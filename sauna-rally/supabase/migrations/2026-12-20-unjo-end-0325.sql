-- 雲上整眠：終了日と景品の応募締切を新キービジュアルの表記（2027/1/25〜3/25）に合わせる（2026-12-20 Kakeru決定）
update public.campaigns
   set ends_at     = '2027-03-25 23:59:59+09',
       apply_until = '2027-03-25 23:59:59+09'
 where id = 'unjo-seimin-2027';
select id, starts_at, ends_at, apply_until from public.campaigns where id = 'unjo-seimin-2027';
