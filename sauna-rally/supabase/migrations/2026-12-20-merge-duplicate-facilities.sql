-- 2026-12-20 同じ施設が2件ずつ登録されていた4組をまとめる（Kakeru依頼）
-- 残す：Brain Sleep側（雲上整眠の対象・QR鍵がある） f027 f033 f081 f037
-- 非公開：サウコレ側 f316 f312 f391 f184
-- 1) 残す側にサウコレの紹介投稿・住所を移す
update public.facilities k set
  ig_url = coalesce(k.ig_url, d.ig_url),
  addr   = coalesce(k.addr, d.addr),
  source = (select array_agg(distinct s) from unnest(k.source || d.source) s),
  updated_at = now()
from (values ('f027','f316'),('f033','f312'),('f081','f391'),('f037','f184')) m(keep, dup)
join public.facilities d on d.id = m.dup
where k.id = m.keep;

-- 2) サウコレ側に押されたスタンプを残す側へ移す（同じ人が残す側も押していれば、そのまま残す）
update public.stamps s set facility_id = m.keep
from (values ('f027','f316'),('f033','f312'),('f081','f391'),('f037','f184')) m(keep, dup)
where s.facility_id = m.dup
  and not exists (select 1 from public.stamps t
                  where t.user_id = s.user_id and t.facility_id = m.keep
                    and coalesce(t.campaign_id,'') = coalesce(s.campaign_id,''));

-- 3) サウコレ側を非公開にする（記録があるので消さない）
update public.facilities set published = false, updated_at = now()
where id in ('f316','f312','f391','f184');

-- 確認：残っているスタンプ数（移せなかった重複分）
select facility_id, count(*) from public.stamps where facility_id in ('f316','f312','f391','f184') group by 1;
