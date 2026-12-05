-- 施設をDBで持ち、スタンプラリー設定ページ（admin.html の「施設」タブ）で追加・編集する。SQL Editor で実行（何度実行してもよい）
-- 先に 2026-12-05-campaign-settings.sql（is_admin など）が入っていること
-- ============ 施設の設定（スタンプラリー設定ページ admin.html の「施設」タブで追加・編集） ============
-- 2026-12-05 から、施設の正本はこのDB。facilities.json はサーバーにつながらないとき（お試し版）の予備で、設定ページの変更は入らない。
alter table public.facilities add column if not exists stamp      text;                          -- スタンプ画像（img/stamps/… か Storage facility-stamps のURL）
alter table public.facilities add column if not exists published  boolean not null default true; -- false：非公開（アプリに出さず、押せない）
alter table public.facilities add column if not exists created_at timestamptz default now();
alter table public.facilities add column if not exists updated_at timestamptz;

-- 都道府県 → 地方（index.html の REGIONS と同じ区分）
create or replace function public.pref_region(p_pref text)
returns text
language sql
immutable
as $$
  select case
    when p_pref = '北海道' then 'hokkaido'
    when p_pref in ('青森県','岩手県','宮城県','秋田県','山形県','福島県') then 'tohoku'
    when p_pref in ('茨城県','栃木県','群馬県','埼玉県','千葉県','東京都','神奈川県') then 'kanto'
    when p_pref in ('新潟県','富山県','石川県','福井県','山梨県','長野県','岐阜県','静岡県','愛知県') then 'chubu'
    when p_pref in ('三重県','滋賀県','京都府','大阪府','兵庫県','奈良県','和歌山県') then 'kinki'
    when p_pref in ('鳥取県','島根県','岡山県','広島県','山口県','徳島県','香川県','愛媛県','高知県') then 'chushikoku'
    when p_pref in ('福岡県','佐賀県','長崎県','熊本県','大分県','宮崎県','鹿児島県') then 'kyushu'
    when p_pref = '沖縄県' then 'okinawa'
  end
$$;

-- アプリが読む施設一覧（facilities.json と同じ形）。p_all=true は運営だけ（非公開も含める）
create or replace function public.facility_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(jsonb_strip_nulls(jsonb_build_object(
      'id', f.id, 'name', f.name, 'short', f.short, 'lat', f.lat, 'lng', f.lng,
      'region', f.region, 'pref', f.pref, 'city', f.city, 'radius', f.radius_m,
      'source', to_jsonb(f.source), 'geo', f.geo, 'addr', f.addr, 'ig', f.ig_url, 'stamp', f.stamp,
      'pending', case when f.active or not f.published then null else true end,
      'hidden',  case when f.published then null else true end,
      'updated', case when p_all then f.updated_at end
    )) order by f.id), '[]'::jsonb)
  from facilities f
  where f.published or (p_all and public.is_admin())
$$;
revoke all on function public.facility_list(boolean) from public;
grant execute on function public.facility_list(boolean) to anon, authenticated;

-- 運営：施設を追加する・直す。p は facility_list() と同じ形。id が空なら新しいID（f436…）を振る
create or replace function public.admin_save_facility(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id     text := nullif(trim(coalesce(p->>'id', '')), '');
  v_name   text := trim(coalesce(p->>'name', ''));
  v_pref   text := trim(coalesce(p->>'pref', ''));
  v_region text := public.pref_region(trim(coalesce(p->>'pref', '')));
  v_lat    double precision := nullif(p->>'lat', '')::double precision;
  v_lng    double precision := nullif(p->>'lng', '')::double precision;
  v_stamp  text := nullif(trim(coalesce(p->>'stamp', '')), '');
  v_ig     text := nullif(trim(coalesce(p->>'ig', '')), '');
  v_src    text[];
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if v_name = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if v_region is null then return jsonb_build_object('ok', false, 'code', 'bad_pref'); end if;
  if v_lat is null or v_lng is null or v_lat not between 20 and 46 or v_lng not between 122 and 154 then
    return jsonb_build_object('ok', false, 'code', 'bad_latlng');
  end if;
  if v_ig is not null and v_ig !~ '^https://(www\.)?instagram\.com/' then return jsonb_build_object('ok', false, 'code', 'bad_ig'); end if;
  if v_stamp is not null and v_stamp !~ '^(img/stamps/[A-Za-z0-9_.-]+|https://[a-z0-9]+\.supabase\.co/storage/v1/object/public/facility-stamps/.+)$' then
    return jsonb_build_object('ok', false, 'code', 'bad_stamp');
  end if;
  select coalesce(array_agg(distinct s), '{}') into v_src
    from jsonb_array_elements_text(coalesce(p->'source', '[]'::jsonb)) s where s ~ '^[a-z]{1,20}$';
  if v_ig is not null and not ('saucolle' = any(v_src)) then v_src := array_append(v_src, 'saucolle'); end if;

  if v_id is null then
    -- 新しいID：いまの最大の番号＋1（同時に保存されたときのため、ロックして振る）
    lock table facilities in share row exclusive mode;
    select 'f' || lpad((coalesce(max(substring(id from '^f(\d+)$')::integer), 0) + 1)::text, 3, '0') into v_id
      from facilities where id ~ '^f\d+$';
    insert into facilities (id, name, short, region, lat, lng, radius_m, active, source, geo, addr, pref, city, ig_url, stamp, published, created_at, updated_at)
    values (v_id, v_name, coalesce(nullif(trim(p->>'short'), ''), v_name), v_region, v_lat, v_lng,
            greatest(100, coalesce(nullif(p->>'radius', '')::integer, 300)),
            not coalesce((p->>'pending')::boolean, false), v_src, coalesce(nullif(p->>'geo', ''), 'admin'),
            nullif(trim(coalesce(p->>'addr', '')), ''), v_pref, nullif(trim(coalesce(p->>'city', '')), ''), v_ig, v_stamp,
            not coalesce((p->>'hidden')::boolean, false), now(), now());
    return jsonb_build_object('ok', true, 'code', 'created', 'id', v_id);
  end if;

  update facilities set name = v_name, short = coalesce(nullif(trim(p->>'short'), ''), v_name), region = v_region,
         lat = v_lat, lng = v_lng, radius_m = greatest(100, coalesce(nullif(p->>'radius', '')::integer, radius_m)),
         active = not coalesce((p->>'pending')::boolean, false), source = v_src,
         geo = coalesce(nullif(p->>'geo', ''), geo), addr = nullif(trim(coalesce(p->>'addr', '')), ''), pref = v_pref,
         city = nullif(trim(coalesce(p->>'city', '')), ''), ig_url = v_ig, stamp = v_stamp,
         published = not coalesce((p->>'hidden')::boolean, false), updated_at = now()
   where id = v_id;
  if not found then return jsonb_build_object('ok', false, 'code', 'not_found'); end if;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

-- 運営：施設を消す（スタンプ・キャンペーン・押印の記録がないときだけ。あるときは非公開にする）
create or replace function public.admin_delete_facility(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where facility_id = p_id) or exists (select 1 from campaign_facilities where facility_id = p_id)
     or exists (select 1 from checkin_attempts where facility_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from facility_keys where facility_id = p_id;
  delete from facilities where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;
revoke all on function public.admin_save_facility(jsonb) from public;
revoke all on function public.admin_delete_facility(text) from public;
grant execute on function public.admin_save_facility(jsonb) to authenticated;
grant execute on function public.admin_delete_facility(text) to authenticated;

-- 非公開の施設は押せない（stamp_checkin は active を見るので、非公開のときは active も止める）
create or replace function public.facilities_hidden_inactive()
returns trigger
language plpgsql
as $$
begin
  if not new.published then new.active := false; end if;
  return new;
end;
$$;
drop trigger if exists facilities_hidden_inactive on public.facilities;
create trigger facilities_hidden_inactive before insert or update on public.facilities
  for each row execute function public.facilities_hidden_inactive();

-- 施設のスタンプ画像（Supabase Storage、公開バケット）。運営だけが置ける
insert into storage.buckets (id, name, public) values ('facility-stamps', 'facility-stamps', true) on conflict (id) do nothing;
drop policy if exists "facility stamps admin insert" on storage.objects;
drop policy if exists "facility stamps admin update" on storage.objects;
drop policy if exists "facility stamps admin delete" on storage.objects;
create policy "facility stamps admin insert" on storage.objects for insert to authenticated with check (bucket_id = 'facility-stamps' and public.is_admin());
create policy "facility stamps admin update" on storage.objects for update to authenticated using (bucket_id = 'facility-stamps' and public.is_admin());
create policy "facility stamps admin delete" on storage.objects for delete to authenticated using (bucket_id = 'facility-stamps' and public.is_admin());

-- いまの facilities.json（435施設、スタンプ画像つき）をDBにそろえる。設定ページで直した施設（updated_at あり）は上書きしない
insert into public.facilities (id,name,short,region,lat,lng,radius_m,active,source,geo,addr,pref,city,ig_url,stamp) values
('f001','JIKON SAUNA TOKYO','JIKON SAUNA TOKYO','kanto',35.7797,139.253394,300,true,array['bs','saucolle']::text[],'bs','東京都青梅市駒木町2丁目387','東京都','青梅市','https://www.instagram.com/reel/DgCb06lAvA2/','img/stamps/f001.webp'),
('f002','SAUNA 霧宙','SAUNA 霧宙','kanto',35.694307,139.796756,300,true,array['bs']::text[],'bs',null,'東京都','墨田区',null,'img/stamps/f002.webp'),
('f003','星降る山荘 七時雨山荘','星降る山荘 七時雨山荘','tohoku',40.084558,141.12912,300,true,array['bs']::text[],'bs',null,'岩手県','八幡平市',null,'img/stamps/f003.webp'),
('f004','泊まれるサウナ屋さん 品川サウナ','泊まれるサウナ屋さん 品川サウナ','kanto',35.606891,139.733353,300,true,array['bs','saucolle']::text[],'bs','東京都品川区大井1-6-1','東京都','品川区','https://www.instagram.com/reel/DMANtmOPWgB/','img/stamps/f004.webp'),
('f005','龍城さうな','龍城さうな','chubu',34.959091,137.156907,300,true,array['bs','saucolle']::text[],'bs','愛知県岡崎市田町35','愛知県','岡崎市','https://www.instagram.com/reel/DHlQcKtPhx0/','img/stamps/f005.webp'),
('f006','TOTOPA 都立明治公園店','TOTOPA 都立明治公園店','kanto',35.674679,139.713136,300,true,array['bs','saucolle']::text[],'bs','東京都新宿区霞ヶ丘町5-7','東京都','新宿区','https://www.instagram.com/reel/DOGhXGZj6ub/','img/stamps/f006.webp'),
('f007','FLOBA','FLOBA','kanto',35.702268,139.560201,300,true,array['bs','saucolle']::text[],'bs','東京都三鷹市下連雀3丁目45-2','東京都','三鷹市','https://www.instagram.com/reel/DgPGjcBtKYr/','img/stamps/f007.webp'),
('f008','MONSTER WORK & SAUNA','MONSTER WORK & SAUNA','kanto',35.704357,139.57896,300,true,array['bs','saucolle']::text[],'bs','東京都武蔵野市吉祥寺本町1丁目8-3','東京都','武蔵野市','https://www.instagram.com/reel/DgOrC5gPuDP/','img/stamps/f008.webp'),
('f009','ROOFTOP Sauna','ROOFTOP Sauna','kanto',35.70349,139.60111,300,true,array['bs','saucolle']::text[],'bs','東京都杉並区西荻南3-14-7','東京都','杉並区','https://www.instagram.com/reel/DgFAqIghHmQ/','img/stamps/f009.webp'),
('f010','サウナ｜ぬかとゆげ(プライベートサウナ/酵素風呂/酵素浴)【サウナシュラン2023】','ぬかとゆげ','kinki',35.62474,135.064282,300,true,array['bs']::text[],'bs',null,'京都府','京丹後市',null,'img/stamps/f010.webp'),
('f011','サウナ&カプセルホテル北欧','サウナ&カプセルホテル北欧','kanto',35.713043,139.777746,300,true,array['bs','saucolle']::text[],'bs','東京都台東区上野7-2-16','東京都','台東区','https://www.instagram.com/reel/DEAA0rlPAMy/','img/stamps/f011.webp'),
('f012','豊島園 庭の湯','豊島園 庭の湯','kanto',35.74383,139.648138,300,true,array['bs','saucolle']::text[],'bs','東京都練馬区向山3-25-1','東京都','練馬区','https://www.instagram.com/reel/DWf3aavj7jG/','img/stamps/f012.webp'),
('f013','OND SAUNA','OND SAUNA','kyushu',33.177097,130.029803,300,true,array['bs','saucolle']::text[],'bs','佐賀県武雄市武雄町大字永島18293番地','佐賀県','武雄市','https://www.instagram.com/reel/DMdDkEbvlOJ/','img/stamps/f013.webp'),
('f014','あかざる','あかざる','kanto',35.701465,139.741206,300,true,array['bs','saucolle']::text[],'bs','東京都新宿区神楽坂3-3-3','東京都','新宿区','https://www.instagram.com/reel/DaC5SDWPbVw/','img/stamps/f014.webp'),
('f015','The Hive SAUNA','The Hive SAUNA','chubu',36.661046,137.346444,300,true,array['bs','saucolle']::text[],'bs','富山県中新川郡立山町日中上野18','富山県','立山町','https://www.instagram.com/reel/DOVkxUqj6s6/','img/stamps/f015.webp'),
('f016','KIWAMI SAUNA','KIWAMI SAUNA','chubu',35.185174,136.890274,300,true,array['bs','saucolle']::text[],'bs','愛知県名古屋市西区浅間2丁目14-24','愛知県','名古屋市西区','https://www.instagram.com/reel/DZ92V83vOdp/','img/stamps/f016.webp'),
('f017','KIWAMI SAUNA 大須','KIWAMI SAUNA 大須','chubu',35.155183,136.900339,300,true,array['bs','saucolle']::text[],'bs','愛知県名古屋市中区橘1-4-12','愛知県','名古屋市中区','https://www.instagram.com/reel/DO0XJXaj-fL/','img/stamps/f017.webp'),
('f018','ZAKIOKA SAUNA','ZAKIOKA SAUNA','chubu',34.955158,137.326054,300,true,array['bs','saucolle']::text[],'bs','愛知県岡崎市夏山町字外田4番地1','愛知県','岡崎市','https://www.instagram.com/reel/DGFuGX4vGeA/','img/stamps/f018.webp'),
('f019','The Sauna','The Sauna','chubu',36.825437,138.204653,300,true,array['bs']::text[],'bs',null,'長野県','信濃町',null,'img/stamps/f019.webp'),
('f020','91° SAUNA','91° SAUNA','kanto',35.670357,139.760652,300,true,array['bs']::text[],'bs',null,'東京都','中央区',null,'img/stamps/f020.webp'),
('f021','生姜サウナ 金の亀','生姜サウナ 金の亀','kanto',35.675764,139.735786,300,true,array['bs','saucolle']::text[],'bs','東京都港区赤坂4-2-4','東京都','港区','https://www.instagram.com/reel/DC3xCvCSXKt/','img/stamps/f021.webp'),
('f022','大阪サウナDESSE','大阪サウナDESSE','kinki',34.676289,135.501592,300,true,array['bs']::text[],'bs',null,'大阪府','大阪市中央区',null,'img/stamps/f022.webp'),
('f023','御成桑拿','御成桑拿','kanto',35.318615,139.548879,300,true,array['bs','saucolle']::text[],'bs','神奈川県鎌倉市御成町10-24','神奈川県','鎌倉市','https://www.instagram.com/reel/DPu8PMsD1Kq/','img/stamps/f023.webp'),
('f024','湯の郷ほのか 蘇我店','湯の郷ほのか 蘇我店','kanto',35.591397,140.117999,300,true,array['bs']::text[],'bs',null,'千葉県','千葉市中央区',null,'img/stamps/f024.webp'),
('f025','サウナヨーガン福岡天神','サウナヨーガン福岡天神','kyushu',33.593367,130.392696,300,true,array['bs']::text[],'bs',null,'福岡県','福岡市中央区',null,'img/stamps/f025.webp'),
('f026','サウナ東京','サウナ東京','kanto',35.673291,139.737712,300,true,array['bs']::text[],'bs',null,'東京都','港区',null,'img/stamps/f026.webp'),
('f027','林檎の湯屋 おぶ～','林檎の湯屋 おぶ～','chubu',36.204226,137.948714,300,true,array['bs']::text[],'bs',null,'長野県','松本市',null,'img/stamps/f027.webp'),
('f028','ウェルビー栄','ウェルビー栄','chubu',35.166396,136.905682,300,true,array['bs']::text[],'bs',null,'愛知県','名古屋市中区',null,'img/stamps/f028.webp'),
('f029','大曽根温泉 湯の城','大曽根温泉 湯の城','chubu',35.187829,136.933847,300,true,array['bs','saucolle']::text[],'bs','愛知県名古屋市東区東大曽根町28-7','愛知県','名古屋市東区','https://www.instagram.com/reel/DgRO0I1Bdx0/','img/stamps/f029.webp'),
('f030','毎日サウナ 八王子店','毎日サウナ 八王子店','kanto',35.641165,139.357921,300,true,array['bs']::text[],'bs',null,'東京都','八王子市',null,'img/stamps/f030.webp'),
('f031','毎日サウナ越谷店','毎日サウナ越谷店','kanto',35.893416,139.79824,300,true,array['bs']::text[],'bs',null,'埼玉県','越谷市',null,'img/stamps/f031.webp'),
('f032','アクアイグニス淡路島','アクアイグニス淡路島','kinki',34.569148,135.020462,300,true,array['bs']::text[],'bs',null,'兵庫県','淡路市',null,'img/stamps/f032.webp'),
('f033','スパワールド ホテルアンドリゾート','スパワールド ホテルアンドリゾート','kinki',34.649903,135.505608,300,true,array['bs']::text[],'bs',null,'大阪府','大阪市浪速区',null,'img/stamps/f033.webp'),
('f034','毎日サウナ 前橋本店','毎日サウナ 前橋本店','kanto',36.425626,139.055365,300,true,array['bs']::text[],'bs',null,'群馬県','前橋市',null,'img/stamps/f034.webp'),
('f035','ドガサウナ','ドガサウナ','kinki',35.183051,136.309335,300,true,array['bs']::text[],'bs',null,'滋賀県','多賀町',null,'img/stamps/f035.webp'),
('f036','サウナ・スパ テルマー湯 西麻布','サウナ・スパ テルマー湯 西麻布','kanto',35.660868,139.726219,300,true,array['bs']::text[],'bs',null,'東京都','港区',null,'img/stamps/f036.webp'),
('f037','グランピング＆テルマー湯 滑川店','グランピング＆テルマー湯 滑川店','kanto',36.058523,139.3671,300,true,array['bs']::text[],'bs',null,'埼玉県','滑川町',null,'img/stamps/f037.webp'),
('f038','YUBUNE SAUNA PARK','YUBUNE SAUNA PARK','kanto',36.144038,139.539748,300,true,array['bs','saucolle']::text[],'bs','埼玉県羽生市川崎2丁目281-3','埼玉県','羽生市','https://www.instagram.com/reel/DbU2KqShRwz/','img/stamps/f038.webp'),
('f039','東道後のそらともり','東道後のそらともり','chushikoku',33.818558,132.804949,300,true,array['bs']::text[],'bs',null,'愛媛県','松山市',null,'img/stamps/f039.webp'),
('f040','Earthing MIYAMA','Earthing MIYAMA','kinki',35.246964,135.560449,300,true,array['bs']::text[],'bs',null,'京都府','南丹市',null,'img/stamps/f040.webp'),
('f041','湧くわく天然温泉 ラピスパ','湧くわく天然温泉 ラピスパ','chushikoku',35.456343,133.434079,300,true,array['bs']::text[],'bs',null,'鳥取県','米子市',null,'img/stamps/f041.webp'),
('f042','紀美野サウナ＆ホテル','紀美野サウナ＆ホテル','kinki',34.148738,135.453477,300,true,array['bs']::text[],'bs',null,'和歌山県','紀美野町',null,'img/stamps/f042.webp'),
('f043','知内温泉','知内温泉','hokkaido',41.595706,140.294529,300,true,array['bs','saucolle']::text[],'bs','北海道上磯郡知内町湯ノ里284','北海道','知内町','https://www.instagram.com/reel/DK5tQAbylV3/','img/stamps/f043.webp'),
('f044','おふろの王様 高座渋谷駅前店','おふろの王様 高座渋谷駅前店','kanto',35.432817,139.464201,300,true,array['bs']::text[],'bs',null,'神奈川県','大和市',null,'img/stamps/f044.webp'),
('f045','湯宿だいいち','湯宿だいいち','hokkaido',43.587679,144.722348,300,true,array['bs']::text[],'bs',null,'北海道','中標津町',null,'img/stamps/f045.webp'),
('f046','サウナ&ホテル かるまる池袋店','サウナ&ホテル かるまる池袋店','kanto',35.73243,139.708638,300,true,array['bs','saucolle']::text[],'bs','東京都豊島区池袋2丁目7-7','東京都','豊島区','https://www.instagram.com/reel/DbpzAfovsUB/','img/stamps/f046.webp'),
('f047','琴弾廻廊','琴弾廻廊','chushikoku',34.130075,133.638656,300,true,array['bs']::text[],'bs',null,'香川県','観音寺市',null,'img/stamps/f047.webp'),
('f048','おちあいろう','おちあいろう','chubu',34.8895,138.927303,300,true,array['bs','saucolle']::text[],'bs','静岡県伊豆市湯ケ島1887-1','静岡県','伊豆市','https://www.instagram.com/reel/DD6oeUavt0d/','img/stamps/f048.webp'),
('f049','sauna kolme kylä 岡山サウナ（サウナ コルメ キュラ）','sauna kolme kylä 岡山サウナ','chushikoku',34.632286,133.929763,300,true,array['bs']::text[],'bs',null,'岡山県','岡山市南区',null,'img/stamps/f049.webp'),
('f050','湯らっくす','湯らっくす','kyushu',32.785328,130.702394,300,true,array['bs']::text[],'bs',null,'熊本県','熊本市中央区',null,'img/stamps/f050.webp'),
('f051','天然温泉 平和島','天然温泉 平和島','kanto',35.584739,139.740807,300,true,array['bs','saucolle']::text[],'bs','東京都大田区平和島1-1-1','東京都','大田区','https://www.instagram.com/reel/DbcoaxoPUqJ/','img/stamps/f051.webp'),
('f052','極楽湯 柏店','極楽湯 柏店','kanto',35.881291,139.966909,300,true,array['bs']::text[],'bs',null,'千葉県','柏市',null,'img/stamps/f052.webp'),
('f053','an sauna','an sauna','kyushu',32.365756,130.489903,300,true,array['bs']::text[],'bs',null,'熊本県','芦北町',null,'img/stamps/f053.webp'),
('f054','東京・湯河原温泉 万葉の湯','東京・湯河原温泉 万葉の湯','kanto',35.507445,139.47728,300,true,array['bs']::text[],'bs',null,'東京都','町田市',null,'img/stamps/f054.webp'),
('f055','リトルリトリートデポ','リトルリトリートデポ','kanto',35.901412,139.624917,300,true,array['bs','saucolle']::text[],'bs','埼玉県さいたま市中央区上落合9丁目7-3','埼玉県','さいたま市中央区','https://www.instagram.com/reel/Dc7hVPyBa0Q/','img/stamps/f055.webp'),
('f056','goodsauna & spa SAPPORO｜23時間営業｜ココノススキノ3階','goodsauna & spa SAPPORO','hokkaido',43.055107,141.352597,300,true,array['bs','saucolle']::text[],'bs','北海道札幌市中央区南4条西4-1-1','北海道','札幌市中央区','https://www.instagram.com/reel/DRRmJGaj7L5/','img/stamps/f056.webp'),
('f057','グッドサウナ調布国領 by goodroom','グッドサウナ調布国領 by goodroom','kanto',35.650983,139.559133,300,true,array['bs']::text[],'bs',null,'東京都','調布市',null,'img/stamps/f057.webp'),
('f058','美楽温泉 SPA-HERBS（スパハーブス）','美楽温泉 SPA-HERBS','kanto',35.9307,139.624025,300,true,array['bs']::text[],'bs',null,'埼玉県','さいたま市北区',null,'img/stamps/f058.webp'),
('f059','エメラルドの森','エメラルドの森','chubu',35.070786,139.000142,300,true,array['bs']::text[],'bs',null,'静岡県','伊豆の国市',null,'img/stamps/f059.webp'),
('f060','dots by Dot Glamping Suite 001','dots by Dot Glamping Suite 001','chubu',35.503613,138.659898,300,true,array['bs']::text[],'bs',null,'山梨県','富士河口湖町',null,'img/stamps/f060.webp'),
('f061','Snow Peak FIELD SUITE SPA HEADQUARTERS','Snow Peak FIELD SUITE SPA HEADQUARTERS','chubu',37.544382,139.048046,300,true,array['bs']::text[],'bs',null,'新潟県','三条市',null,'img/stamps/f061.webp'),
('f062','SAUNA汽汽','SAUNA汽汽','kanto',35.643485,139.701618,300,true,array['bs']::text[],'bs',null,'東京都','目黒区',null,'img/stamps/f062.webp'),
('f063','龍宮城スパホテル三日月','龍宮城スパホテル三日月','kanto',35.420882,139.897597,300,true,array['bs']::text[],'bs',null,'千葉県','木更津市',null,'img/stamps/f063.webp'),
('f064','毎日サウナ東京 幕張店','毎日サウナ東京 幕張店','kanto',35.666542,140.038229,300,true,array['bs','saucolle']::text[],'bs','千葉県千葉市美浜区幕張西2丁目1-4','千葉県','千葉市美浜区','https://www.instagram.com/reel/Dbsjl-8psfS/','img/stamps/f064.webp'),
('f065','金乃竹 塔ノ澤','金乃竹 塔ノ澤','kanto',35.233729,139.08893,300,true,array['bs']::text[],'bs',null,'神奈川県','箱根町',null,'img/stamps/f065.webp'),
('f066','SAUNAGA','SAUNAGA','chubu',36.640918,138.198474,300,true,array['bs']::text[],'bs',null,'長野県','長野市',null,'img/stamps/f066.webp'),
('f067','掛川つま恋温泉 森林の湯','掛川つま恋温泉 森林の湯','chubu',34.767943,138.048435,300,true,array['bs']::text[],'bs',null,'静岡県','掛川市',null,'img/stamps/f067.webp'),
('f068','花景の湯','花景の湯','kanto',35.628428,139.51925,300,true,array['bs']::text[],'bs',null,'神奈川県','川崎市多摩区',null,'img/stamps/f068.webp'),
('f069','上尾天然温泉 日々喜の湯','上尾天然温泉 日々喜の湯','kanto',35.973686,139.55737,300,true,array['bs']::text[],'bs',null,'埼玉県','上尾市',null,'img/stamps/f069.webp'),
('f070','tabi-shiro','tabi-shiro','chubu',36.238235,137.96441,300,true,array['bs']::text[],'bs',null,'長野県','松本市',null,'img/stamps/f070.webp'),
('f071','サウナリゾート&スパ ブルーオーシャン','サウナリゾート&スパ ブルーオーシャン','kanto',35.510211,139.614889,300,true,array['bs']::text[],'bs',null,'神奈川県','横浜市港北区',null,'img/stamps/f071.webp'),
('f072','TOTOPA 博多駅前店','TOTOPA 博多駅前店','kyushu',33.58894,130.417651,300,true,array['bs']::text[],'bs',null,'福岡県','福岡市博多区',null,'img/stamps/f072.webp'),
('f073','ザ・センチュリオンサウナ レスト＆ステイ札幌','センチュリオンサウナ札幌','hokkaido',43.054717,141.349429,300,true,array['bs','saucolle']::text[],'bs','北海道札幌市中央区南4条西6丁目4-4','北海道','札幌市中央区','https://www.instagram.com/reel/DgUJEFHBTm1/','img/stamps/f073.webp'),
('f074','北こぶし知床 ホテル＆リゾート','北こぶし知床 ホテル＆リゾート','hokkaido',44.072096,144.995246,300,true,array['bs']::text[],'bs',null,'北海道','斜里町',null,'img/stamps/f074.webp'),
('f075','緑の風リゾートきたゆざわ','緑の風リゾートきたゆざわ','hokkaido',42.624245,141.025635,300,true,array['bs','saucolle']::text[],'bs','北海道伊達市大滝区北湯沢温泉町300-2','北海道','伊達市','https://www.instagram.com/reel/Derl6yMvybB/','img/stamps/f075.webp'),
('f076','ニコーリフレ','ニコーリフレ','hokkaido',43.057277,141.355488,300,true,array['bs']::text[],'bs',null,'北海道','札幌市中央区',null,'img/stamps/f076.webp'),
('f077','サウナ＆カプセル キュア国分町','サウナ＆カプセル キュア国分町','tohoku',38.263401,140.86795,300,true,array['bs']::text[],'bs',null,'宮城県','仙台市青葉区',null,'img/stamps/f077.webp'),
('f078','スパ&ホテル 舞浜ユーラシア','スパ&ホテル 舞浜ユーラシア','kanto',35.627488,139.895819,300,true,array['bs','saucolle']::text[],'bs','千葉県浦安市千鳥13-20','千葉県','浦安市','https://www.instagram.com/reel/DUp7Y2xD8y8/','img/stamps/f078.webp'),
('f079','レンブラントキャビン＆スパ新橋','レンブラントキャビン＆スパ新橋','kanto',35.666494,139.755874,300,true,array['bs','saucolle']::text[],'bs','東京都港区新橋2-15-14','東京都','港区','https://www.instagram.com/reel/DgWtlihxSum/','img/stamps/f079.webp'),
('f080','バーデンガーデン（旧：ザ ベッドアンドスパ ）','バーデンガーデン','kanto',35.785713,139.47388,300,true,array['bs']::text[],'bs',null,'埼玉県','所沢市',null,'img/stamps/f080.webp'),
('f081','益子舘 里山リゾートホテル','益子舘 里山リゾートホテル','kanto',36.45107,140.102917,300,true,array['bs']::text[],'bs',null,'栃木県','益子町',null,'img/stamps/f081.webp'),
('f082','平野屋','平野屋','chubu',34.808354,137.261871,300,true,array['bs','saucolle']::text[],'bs','愛知県蒲郡市三谷町南山1-21','愛知県','蒲郡市','https://www.instagram.com/reel/Df4IjLIAay6/','img/stamps/f082.webp'),
('f083','吉田屋山王閣','吉田屋山王閣','chubu',36.287655,136.363155,300,true,array['bs','saucolle']::text[],'bs','石川県加賀市山代温泉13-1','石川県','加賀市','https://www.instagram.com/reel/Dazlqbxv3lX/','img/stamps/f083.webp'),
('f084','サウナ＆カプセルホテル ルーマプラザ','サウナ＆カプセルホテル ルーマプラザ','kinki',35.003581,135.774204,300,true,array['bs']::text[],'bs',null,'京都府','京都市東山区',null,'img/stamps/f084.webp'),
('f085','さふぃスパ舞子','さふぃスパ舞子','kinki',34.63176,135.038777,300,true,array['bs']::text[],'bs',null,'兵庫県','神戸市垂水区',null,'img/stamps/f085.webp'),
('f086','グランドサウナ心斎橋','グランドサウナ心斎橋','kinki',34.669869,135.498658,300,true,array['bs']::text[],'bs',null,'大阪府','大阪市中央区',null,'img/stamps/f086.webp'),
('f087','センチュリオンホテル＆スパクラシック 出雲','センチュリオン出雲','chushikoku',35.362496,132.755907,300,true,array['bs']::text[],'bs',null,'島根県','出雲市',null,'img/stamps/f087.webp'),
('f088','OND HOTEL','OND HOTEL','kyushu',33.176959,130.036312,300,true,array['bs','saucolle']::text[],'bs','佐賀県武雄市武雄町大字永島18091','佐賀県','武雄市','https://www.instagram.com/reel/DMfHmOyPhJn/','img/stamps/f088.webp'),
('f089','宮崎第一ホテル','宮崎第一ホテル','kyushu',31.923411,131.425652,300,true,array['bs']::text[],'bs',null,'宮崎県','宮崎市',null,'img/stamps/f089.webp'),
('f090','ラグナガーデンホテル','ラグナガーデンホテル','okinawa',26.280555,127.738276,300,true,array['bs']::text[],'bs',null,'沖縄県','宜野湾市',null,'img/stamps/f090.webp'),
('f091','SPA&ごはん ゆるうむ','SPA&ごはん ゆるうむ','kanto',36.339485,140.436102,300,true,array['bs']::text[],'bs',null,'茨城県','水戸市',null,'img/stamps/f091.webp'),
('f092','SAUNA MONKEY / サウナモンキー 名古屋','SAUNA MONKEY 名古屋','chubu',35.167657,136.887186,300,true,array['bs','saucolle']::text[],'bs','愛知県名古屋市中村区名駅南1丁目17-23','愛知県','名古屋市中村区','https://www.instagram.com/reel/DW-wB42D8rw/','img/stamps/f092.webp'),
('f093','天然温泉 小田原コロナの湯','天然温泉 小田原コロナの湯','kanto',35.278982,139.193995,300,true,array['bs','saucolle']::text[],'bs','神奈川県小田原市前川219-4','神奈川県','小田原市','https://www.instagram.com/reel/DXnebTljyOm/','img/stamps/f093.webp'),
('f094','山賊サウナ','山賊サウナ','kanto',35.2423,139.124617,300,true,array['bs']::text[],'bs',null,'神奈川県','小田原市',null,'img/stamps/f094.webp'),
('f095','スーパー銭湯 やまの湯','スーパー銭湯 やまの湯','kanto',36.344729,140.457973,300,true,array['bs']::text[],'bs',null,'茨城県','水戸市',null,'img/stamps/f095.webp'),
('f096','天然温泉スパ＆サウナ awa awa KOBE','天然温泉スパ＆サウナ awa awa KOBE','kinki',34.69564,135.213251,300,true,array['bs']::text[],'bs',null,'兵庫県','神戸市中央区',null,'img/stamps/f096.webp'),
('f097','SAUNEA白州','SAUNEA白州','chubu',35.785065,138.318352,300,true,array['bs']::text[],'bs',null,'山梨県','北杜市',null,'img/stamps/f097.webp'),
('f098','ONSEN＆SAUNA YUKULU','ONSEN＆SAUNA YUKULU','kyushu',32.758221,129.865799,300,true,array['bs']::text[],'bs',null,'長崎県','長崎市',null,'img/stamps/f098.webp'),
('f099','しほろ温泉プラザ緑風','しほろ温泉プラザ緑風','hokkaido',43.138364,143.367705,300,true,array['bs']::text[],'bs',null,'北海道','士幌町',null,'img/stamps/f099.webp'),
('f100','Tiny resort misawa','Tiny resort misawa','tohoku',40.746857,141.359756,300,true,array['saucolle']::text[],'addr','青森県三沢市三沢早稲田255-18','青森県','三沢市','https://www.instagram.com/reel/DZcQx6fPsRd/','img/stamps/f100.webp'),
('f101','休暇村奥武蔵','休暇村奥武蔵','kanto',35.921153,139.209895,300,true,array['saucolle']::text[],'checked','埼玉県飯能市吾野72','埼玉県','飯能市','https://www.instagram.com/reel/DfMyIc4v04x/','img/stamps/f101.webp'),
('f102','THE GLAMPING 箱根十国峠','THE GLAMPING 箱根十国峠','chubu',35.124966,139.044009,300,true,array['saucolle']::text[],'checked','静岡県熱海市伊豆山字日金山1146-6','静岡県','熱海市','https://www.instagram.com/reel/DNAoHaWvnYa/','img/stamps/f102.webp'),
('f103','名東温泉 花しょうぶ','名東温泉 花しょうぶ','chubu',35.156067,137.028091,300,true,array['saucolle']::text[],'addr','愛知県長久手市丁子田17-13','愛知県','長久手市','https://www.instagram.com/reel/DfgoWFGvdR7/','img/stamps/f103.webp'),
('f104','松阪温泉 熊野の郷','松阪温泉 熊野の郷','kinki',34.519444,136.545578,300,true,array['saucolle']::text[],'addr','三重県松阪市中万町2074-1','三重県','松阪市','https://www.instagram.com/reel/DfBxsptvaOg/','img/stamps/f104.webp'),
('f105','MACHI:SAUNA HIROSHIMA','MACHI:SAUNA HIROSHIMA','chushikoku',34.395561,132.465469,300,true,array['saucolle']::text[],'addr','広島県広島市中区鉄砲町6-1','広島県','広島市中区','https://www.instagram.com/reel/DEwx907t51v/','img/stamps/f105.webp'),
('f106','BASE LAYER HOTEL名古屋錦','BASE LAYER HOTEL名古屋錦','chubu',35.171524,136.899643,300,true,array['saucolle']::text[],'addr','愛知県名古屋市中区錦2丁目6-30','愛知県','名古屋市中区','https://www.instagram.com/reel/DNFU9BwvT1U/','img/stamps/f106.webp'),
('f107','ぽかぽか温泉 新守山乃湯','ぽかぽか温泉 新守山乃湯','chubu',35.203026,136.950089,300,true,array['saucolle']::text[],'addr','愛知県名古屋市守山区鳥羽見2-10-10','愛知県','名古屋市守山区','https://www.instagram.com/reel/DPgM5XPjyv2/','img/stamps/f107.webp'),
('f108','スパアクアス湯友楽','スパアクアス湯友楽','chubu',35.318779,136.769363,300,true,array['saucolle']::text[],'addr','愛知県一宮市開明字神明郭5','愛知県','一宮市','https://www.instagram.com/reel/DZ15RqSPBc4/','img/stamps/f108.webp'),
('f109','スーパーサウナ一宮','スーパーサウナ一宮','chubu',35.296619,136.78212,300,true,array['saucolle']::text[],'addr','愛知県一宮市大和町毛受一本松31','愛知県','一宮市','https://www.instagram.com/reel/DdA_894viAR/','img/stamps/f109.webp'),
('f110','88℃','88℃','chubu',35.287136,136.862518,300,true,array['saucolle']::text[],'addr','愛知県岩倉市鈴井町観音寺32-1','愛知県','岩倉市','https://www.instagram.com/reel/DdGeX89pXCk/','img/stamps/f110.webp'),
('f111','天然温泉 コロナの湯 半田店','天然温泉 コロナの湯 半田店','chubu',34.87505,136.921753,300,true,array['saucolle']::text[],'addr','愛知県半田市旭町3-11-1','愛知県','半田市','https://www.instagram.com/reel/DVdBsFlj53t/','img/stamps/f111.webp'),
('f112','SAUNA BUG','SAUNA BUG','chubu',35.096279,137.164047,300,true,array['saucolle']::text[],'addr','愛知県豊田市陣中町2丁目4番地7','愛知県','豊田市','https://www.instagram.com/reel/Df1SuMVhSOC/','img/stamps/f112.webp'),
('f113','Hot Rockin’ SAUNA','Hot Rockin’ SAUNA','chubu',35.170639,136.905914,300,true,array['saucolle']::text[],'addr','愛知県名古屋市中区錦3丁目17-3','愛知県','名古屋市中区','https://www.instagram.com/reel/DJOXKDwvWcc/','img/stamps/f113.webp'),
('f114','RAKU SPA GARDEN 名古屋','RAKU SPA GARDEN 名古屋','chubu',35.178925,136.981842,300,true,array['saucolle']::text[],'addr','愛知県名古屋市名東区平和が丘1-65-2','愛知県','名古屋市名東区','https://www.instagram.com/reel/DeButLfJka3/','img/stamps/f114.webp'),
('f115','みどり楽の湯','みどり楽の湯','chubu',35.088257,137.008904,300,true,array['saucolle']::text[],'checked','愛知県名古屋市緑区徳重3丁目2904番地','愛知県','名古屋市緑区','https://www.instagram.com/reel/DSMorVXj2kV/','img/stamps/f115.webp'),
('f116','天然温泉アーバンクアSPA&LIVING','天然温泉アーバンクアSPA&LIVING','chubu',35.151703,136.90863,300,true,array['saucolle']::text[],'addr','愛知県名古屋市中区富士見町16-17','愛知県','名古屋市中区','https://www.instagram.com/reel/DI5zbYYy0sU/','img/stamps/f116.webp'),
('f117','道後さや温泉ゆらら','道後さや温泉ゆらら','chushikoku',33.831528,132.72438,300,true,array['saucolle']::text[],'addr','愛媛県松山市高岡町125-1','愛媛県','松山市','https://www.instagram.com/reel/DUR86a8ksR7/','img/stamps/f117.webp'),
('f118','KASAMABI SAUNA','KASAMABI SAUNA','kanto',36.372665,140.257706,300,true,array['saucolle']::text[],'addr','茨城県笠間市笠間2192-2','茨城県','笠間市','https://www.instagram.com/reel/DGPig_6vH5l/','img/stamps/f118.webp'),
('f119','常総ONSEN&SAUNA お湯むすび','常総ONSEN&SAUNA お湯むすび','kanto',36.082068,139.98581,300,true,array['saucolle']::text[],'checked','茨城県常総市むすびまち3番地','茨城県','常総市','https://www.instagram.com/reel/Dcf4YLGSjVk/','img/stamps/f119.webp'),
('f120','MIDORITO SAUNA','MIDORITO SAUNA','kanto',36.683352,140.620574,300,true,array['saucolle']::text[],'checked','茨城県日立市十王町高原554-1','茨城県','日立市','https://www.instagram.com/reel/DNz_jDS3t6W/','img/stamps/f120.webp'),
('f121','BUB RESORT Tsukuba','BUB RESORT Tsukuba','kanto',36.080916,140.144777,300,true,array['saucolle']::text[],'checked','茨城県つくば市上ノ室鳳凰台1369-1','茨城県','つくば市','https://www.instagram.com/reel/DMuLgS8P1Nv/','img/stamps/f121.webp'),
('f122','上小川レジャーペンション 森のSAUNA','上小川レジャーペンション 森のSAUNA','kanto',36.731433,140.383239,300,true,array['saucolle']::text[],'checked','茨城県久慈郡大子町頃藤4368','茨城県','大子町','https://www.instagram.com/reel/DXJXKIcj2R4/','img/stamps/f122.webp'),
('f123','ネーブルパーク','ネーブルパーク','kanto',36.166988,139.755615,300,true,array['saucolle']::text[],'addr','茨城県古河市駒羽根620番地','茨城県','古河市','https://www.instagram.com/reel/DP5__0XD-78/','img/stamps/f123.webp'),
('f124','リーゾス','リーゾス','kanto',36.199062,139.809387,300,true,array['saucolle']::text[],'addr','茨城県古河市諸川1142','茨城県','古河市','https://www.instagram.com/reel/DWTdBxdD4Kx/','img/stamps/f124.webp'),
('f125','No.12 Kashima Fan Zone','No.12 Kashima Fan Zone','kanto',35.984066,140.6359,300,true,array['saucolle']::text[],'checked','茨城県鹿嶋市大字宮中4813番1','茨城県','鹿嶋市','https://www.instagram.com/reel/Dd59k7bp0MS/','img/stamps/f125.webp'),
('f126','COCO VILLA 大洗','COCO VILLA 大洗','kanto',36.263237,140.557114,300,true,array['saucolle']::text[],'addr','茨城県東茨城郡大洗町成田町4286-23','茨城県','大洗町','https://www.instagram.com/reel/DVxyGsfj_ik/','img/stamps/f126.webp'),
('f127','The Wave','The Wave','kanto',36.089664,140.606003,300,true,array['saucolle']::text[],'checked','茨城県鉾田市上幡木1616-13','茨城県','鉾田市','https://www.instagram.com/reel/DPGq4K0j1El/','img/stamps/f127.webp'),
('f128','湯舞音 龍ケ崎店','湯舞音 龍ケ崎店','kanto',35.930027,140.203766,300,true,array['saucolle']::text[],'addr','茨城県龍ケ崎市中里2-1-2','茨城県','龍ケ崎市','https://www.instagram.com/reel/Dcx3WUpvpZs/','img/stamps/f128.webp'),
('f129','THE DD SAUNA','THE DD SAUNA','chushikoku',34.662354,133.927399,300,true,array['saucolle']::text[],'addr','岡山県岡山市北区中山下2-2-1','岡山県','岡山市北区','https://www.instagram.com/reel/DWx_TW4j5yk/','img/stamps/f129.webp'),
('f130','RR Conditioning & SPA','RR Conditioning & SPA','chushikoku',34.658607,133.917969,300,true,array['saucolle']::text[],'addr','岡山県岡山市北区下石井2丁目10番8号','岡山県','岡山市北区','https://www.instagram.com/p/DUevp7hjzb0/','img/stamps/f130.webp'),
('f131','センチュリオンホテル＆スパ倉敷','センチュリオンホテル＆スパ倉敷','chushikoku',34.602131,133.768555,300,true,array['saucolle']::text[],'addr','岡山県倉敷市阿知2丁目4-6','岡山県','倉敷市','https://www.instagram.com/reel/DDo1Dy4P2Ev/','img/stamps/f131.webp'),
('f132','BAY COAST AGAIN','BAY COAST AGAIN','okinawa',24.749467,125.276901,300,true,array['saucolle']::text[],'checked','沖縄県宮古島市下地上地494-2','沖縄県','宮古島市','https://www.instagram.com/reel/DPoBRTtj0qR/','img/stamps/f132.webp'),
('f133','PGMホテルリゾート沖縄','PGMホテルリゾート沖縄','okinawa',26.456691,127.822001,300,true,array['saucolle']::text[],'checked','沖縄県国頭郡恩納村字冨着1390','沖縄県','恩納村','https://www.instagram.com/reel/DXtG3F4j54E/','img/stamps/f133.webp'),
('f134','THE NEST ISHIGAKI','THE NEST ISHIGAKI','okinawa',24.356844,124.220665,300,true,array['saucolle']::text[],'addr','沖縄県石垣市宮良923-1','沖縄県','石垣市','https://www.instagram.com/reel/DgUrD3BgL-i/','img/stamps/f134.webp'),
('f135','seven x seven 石垣','seven x seven 石垣','okinawa',24.335623,124.189346,300,true,array['saucolle']::text[],'addr','沖縄県石垣市真栄里254-19','沖縄県','石垣市','https://www.instagram.com/reel/DSUSEmxj4Hc/','img/stamps/f135.webp'),
('f136','ネストホテル石垣マエサトビーチ','ネストホテル石垣マエサトビーチ','okinawa',24.337053,124.184723,300,true,array['saucolle']::text[],'addr','沖縄県石垣市真栄里345-4','沖縄県','石垣市','https://www.instagram.com/reel/DgUdS0nAAmY/','img/stamps/f136.webp'),
('f137','Thida SAUNA','Thida SAUNA','okinawa',26.395102,127.721319,300,true,array['saucolle']::text[],'checked','沖縄県中頭郡読谷村波平2350','沖縄県','読谷村','https://www.instagram.com/reel/DK1IHOHvudG/','img/stamps/f137.webp'),
('f138','ホテル・アンドルームス那覇ポート','ホテル・アンドルームス那覇ポート','okinawa',26.213234,127.667801,300,true,array['saucolle']::text[],'addr','沖縄県那覇市西2丁目23-1','沖縄県','那覇市','https://www.instagram.com/reel/DgCWFwJvY0O/','img/stamps/f138.webp'),
('f139','キラクニサウナ','キラクニサウナ','okinawa',26.216705,127.69323,300,true,array['saucolle']::text[],'addr','沖縄県那覇市牧志3-18-3','沖縄県','那覇市','https://www.instagram.com/reel/DY_3ZcrPbAZ/','img/stamps/f139.webp'),
('f140','リゾナーレ小浜島','リゾナーレ小浜島','okinawa',24.332309,124.000082,300,true,array['saucolle']::text[],'checked','沖縄県八重山郡竹富町小浜2954','沖縄県','竹富町','https://www.instagram.com/reel/DZCJ1i2vgXU/','img/stamps/f140.webp'),
('f141','湯の杜 ホテル志戸平','湯の杜 ホテル志戸平','tohoku',39.418304,141.012421,300,true,array['saucolle']::text[],'addr','岩手県花巻市湯口志戸平27-1','岩手県','花巻市','https://www.instagram.com/reel/DLKGiv1P9Qp/','img/stamps/f141.webp'),
('f142','サウナヴィラ板取','サウナヴィラ板取','chubu',35.69048,136.809072,300,true,array['saucolle']::text[],'checked','岐阜県関市板取6546','岐阜県','関市','https://www.instagram.com/reel/DP3TserD73P/','img/stamps/f142.webp'),
('f143','FIT-EASY岐阜正木店','FIT-EASY岐阜正木店','chubu',35.450455,136.74205,300,true,array['saucolle']::text[],'addr','岐阜県岐阜市正木中2-7-13','岐阜県','岐阜市','https://www.instagram.com/reel/DUdLXV8DzV1/','img/stamps/f143.webp'),
('f144','とき温泉 KAMABA','とき温泉 KAMABA','chubu',35.348499,137.153839,300,true,array['saucolle']::text[],'addr','岐阜県土岐市土岐津町土岐口1372-1','岐阜県','土岐市','https://www.instagram.com/reel/DfHOax9PfVr/','img/stamps/f144.webp'),
('f145','SAUNA VILLA 玉響','SAUNA VILLA 玉響','chubu',35.290867,136.548065,300,true,array['saucolle']::text[],'addr','岐阜県養老郡養老町養老1231-1','岐阜県','養老町','https://www.instagram.com/reel/DeG7QSwpWMT/','img/stamps/f145.webp'),
('f146','JUURI SAUNA','JUURI SAUNA','tohoku',38.443232,141.523119,300,true,array['saucolle']::text[],'checked','宮城県牡鹿郡女川町出島字別当浜2-33','宮城県','女川町','https://www.instagram.com/reel/DD3x7HjCFfJ/','img/stamps/f146.webp'),
('f147','SOU.-SAUNA&HOTEL-','SOU.-SAUNA&HOTEL-','tohoku',38.342049,140.986053,300,true,array['saucolle']::text[],'addr','宮城県宮城郡利府町森郷惣ノ関北56-2','宮城県','利府町','https://www.instagram.com/reel/DSPSh6Xjw-R/','img/stamps/f147.webp'),
('f148','愛子天空の湯 そよぎの杜','愛子天空の湯 そよぎの杜','tohoku',38.260987,140.763848,300,true,array['saucolle']::text[],'checked','宮城県仙台市青葉区錦ケ丘1-2-88','宮城県','仙台市青葉区','https://www.instagram.com/reel/DcI5NA5Pf3b/','img/stamps/f148.webp'),
('f149','スパメッツァ仙台 竜泉寺の湯','スパメッツァ仙台 竜泉寺の湯','tohoku',38.352921,140.876312,300,true,array['saucolle']::text[],'addr','宮城県仙台市泉区大沢2丁目5-9','宮城県','仙台市泉区','https://www.instagram.com/reel/DLUCJXivClT/','img/stamps/f149.webp'),
('f150','Lita-sauna','Lita-sauna','tohoku',38.346342,140.780883,300,true,array['saucolle']::text[],'checked','宮城県仙台市泉区根白石上花輪32','宮城県','仙台市泉区','https://www.instagram.com/reel/DL4cC-pPoDg/','img/stamps/f150.webp'),
('f151','GMS SAUNA LABO','GMS SAUNA LABO','tohoku',38.154286,140.557129,300,true,array['saucolle']::text[],'checked','宮城県柴田郡川崎町大字前川字六方山1-149','宮城県','川崎町','https://www.instagram.com/reel/DXOfwP2DyWD/','img/stamps/f151.webp'),
('f152','秋保 風雅','秋保 風雅','tohoku',38.228859,140.718552,300,true,array['saucolle']::text[],'addr','宮城県仙台市太白区秋保町湯元薬師40-2','宮城県','仙台市太白区','https://www.instagram.com/reel/DXbiVpHj6SZ/','img/stamps/f152.webp'),
('f153','NIGIN','NIGIN','kinki',35.552158,135.187195,300,true,array['saucolle']::text[],'addr','京都府宮津市文珠541-4','京都府','宮津市','https://www.instagram.com/reel/DZyuGVevGuH/','img/stamps/f153.webp'),
('f154','蒼翠','蒼翠','kinki',35.559983,135.178599,300,true,array['saucolle']::text[],'checked','京都府宮津市文珠111-6','京都府','宮津市','https://www.instagram.com/reel/DZ1lPsaPd8C/','img/stamps/f154.webp'),
('f155','MOKU KYOTO','MOKU KYOTO','kinki',35.003918,135.758911,300,true,array['saucolle']::text[],'addr','京都府京都市下京区函谷鉾町77','京都府','京都市下京区','https://www.instagram.com/reel/DVV2wYUj8ST/','img/stamps/f155.webp'),
('f156','大原山荘','大原山荘','kinki',35.13076,135.818695,300,true,array['saucolle']::text[],'addr','京都府京都市左京区大原草生町17','京都府','京都市左京区','https://www.instagram.com/reel/DdYfu6Pv4ld/','img/stamps/f156.webp'),
('f157','SOSHIJI 嵐山','SOSHIJI 嵐山','kinki',34.999786,135.687286,300,true,array['saucolle']::text[],'addr','京都府京都市西京区嵐山宮ノ前町23-1','京都府','京都市西京区','https://www.instagram.com/reel/De_ZcXSR18c/','img/stamps/f157.webp'),
('f158','ハコサウナ 玉名店','ハコサウナ 玉名店','kyushu',32.938099,130.559372,300,true,array['saucolle']::text[],'addr','熊本県玉名市岩崎370','熊本県','玉名市','https://www.instagram.com/reel/DRMWyUkkmT8/','img/stamps/f158.webp'),
('f159','Mifune Terrace','Mifune Terrace','kyushu',32.716908,130.796585,300,true,array['saucolle']::text[],'addr','熊本県上益城郡御船町木倉三藏1135番','熊本県','御船町','https://www.instagram.com/reel/DO25S61D1bF/','img/stamps/f159.webp'),
('f160','南阿蘇サウナ5GAKU','南阿蘇サウナ5GAKU','kyushu',32.815347,131.047427,300,true,array['saucolle']::text[],'checked','熊本県阿蘇郡南阿蘇村久石3292','熊本県','南阿蘇村','https://www.instagram.com/reel/DWGamamj1YK/','img/stamps/f160.webp'),
('f161','熊本城サウナ 城の湯','熊本城サウナ 城の湯','kyushu',32.810913,130.701797,300,true,array['saucolle']::text[],'addr','熊本県熊本市西区上熊本2-8-43','熊本県','熊本市西区','https://www.instagram.com/reel/DI3RiuNvJSc/','img/stamps/f161.webp'),
('f162','温窟サウナ かま蔵','温窟サウナ かま蔵','kanto',36.338269,139.153973,300,true,array['saucolle']::text[],'checked','群馬県伊勢崎市宮子町3296','群馬県','伊勢崎市','https://www.instagram.com/reel/DJJK4GaPlSs/','img/stamps/f162.webp'),
('f163','水沼ヴィレッジ','水沼ヴィレッジ','kanto',36.496987,139.277673,300,true,array['saucolle']::text[],'checked','群馬県桐生市黒保根町八木原宮原579-1','群馬県','桐生市','https://www.instagram.com/reel/DZzCAgMvRN3/','img/stamps/f163.webp'),
('f164','Second House kukka','Second House kukka','kanto',36.4355,138.574776,300,true,array['saucolle']::text[],'checked','群馬県吾妻郡長野原町北軽井沢1990-2535','群馬県','長野原町','https://www.instagram.com/reel/DSCYwjZD3WE/','img/stamps/f164.webp'),
('f165','RE-SUMI KITAKARUIZAWA','RE-SUMI KITAKARUIZAWA','kanto',36.484443,138.546093,300,true,array['saucolle']::text[],'checked','群馬県吾妻郡嬬恋村鎌原字大畑1305','群馬県','嬬恋村','https://www.instagram.com/reel/DaKzErNvH-d/','img/stamps/f165.webp'),
('f166','Glamping Villa Rei 北軽井沢','Glamping Villa Rei 北軽井沢','kanto',36.47994,138.5344,300,true,array['saucolle']::text[],'checked','群馬県吾妻郡嬬恋村字細原2263-1032','群馬県','嬬恋村','https://www.instagram.com/reel/DaXXuT3yjVp/','img/stamps/f166.webp'),
('f167','シュネール北軽井沢','シュネール北軽井沢','kanto',36.472469,138.535092,300,true,array['saucolle']::text[],'checked','群馬県吾妻郡嬬恋村大前2293番114','群馬県','嬬恋村','https://www.instagram.com/reel/DNKy6U1PYFE/','img/stamps/f167.webp'),
('f168','温窟サウナかま蔵 高崎店','温窟サウナかま蔵 高崎店','kanto',36.345356,139.009816,300,true,array['saucolle']::text[],'checked','群馬県高崎市飯塚町問屋町前1125','群馬県','高崎市','https://www.instagram.com/reel/DSezdUbjyPU/','img/stamps/f168.webp'),
('f169','Akagi LogINN','Akagi LogINN','kanto',36.476715,139.197418,300,true,array['saucolle']::text[],'addr','群馬県前橋市粕川町中之沢249-126','群馬県','前橋市','https://www.instagram.com/reel/DNSQYTkPD4V/','img/stamps/f169.webp'),
('f170','丸沼高原 座禅温泉','丸沼高原 座禅温泉','kanto',36.814517,139.330025,300,true,array['saucolle']::text[],'checked','群馬県利根郡片品村東小川4658-58','群馬県','片品村',null,'img/stamps/f170.webp'),
('f171','IHANAフォレストグランピングヴィラリゾート','IHANAフォレストグランピングヴィラリゾート','chushikoku',34.636218,132.630554,300,true,array['saucolle']::text[],'checked','広島県安芸高田市八千代町勝田2281-3','広島県','安芸高田市','https://www.instagram.com/p/DF40ZtXPaFN/','img/stamps/f171.webp'),
('f172','ベネトレ広島店','ベネトレ広島店','chushikoku',34.401646,132.453812,300,true,array['saucolle']::text[],'addr','広島県広島市中区基町15-1','広島県','広島市中区','https://www.instagram.com/reel/DaXDHRZysDz/','img/stamps/f172.webp'),
('f173','LIT SHIMANAMI','LIT SHIMANAMI','chushikoku',34.271332,133.113235,300,true,array['saucolle']::text[],'addr','広島県尾道市瀬戸田町宮原1509-9','広島県','尾道市','https://www.instagram.com/reel/DO-uHWbj3BP/','img/stamps/f173.webp'),
('f174','Hiki stargazing sauna','Hiki stargazing sauna','chushikoku',34.395035,132.447403,300,true,array['saucolle']::text[],'addr','広島県広島市中区猫屋町8-17','広島県','広島市中区','https://www.instagram.com/reel/DFAN4uHIM7Q/','img/stamps/f174.webp'),
('f175','藤の湯','藤の湯','kanto',35.732925,139.782776,300,true,array['saucolle']::text[],'addr','東京都荒川区荒川3-16-4','東京都','荒川区','https://www.instagram.com/reel/DJl0yybvj5F/','img/stamps/f175.webp'),
('f176','積凪','積凪','chushikoku',34.248419,133.61251,300,true,array['saucolle']::text[],'checked','香川県三豊市詫間町積586-1','香川県','三豊市','https://www.instagram.com/reel/DL9Y6CXPX38/','img/stamps/f176.webp'),
('f177','edit x seven 瀬戸内小豆島','edit x seven 瀬戸内小豆島','chushikoku',34.479527,134.186386,300,true,array['saucolle']::text[],'addr','香川県小豆郡土庄町甲24-92','香川県','土庄町','https://www.instagram.com/reel/DbSnhJgP2BL/','img/stamps/f177.webp'),
('f178','たのたの温泉','たのたの温泉','chushikoku',33.430831,134.016428,300,true,array['saucolle']::text[],'checked','高知県安芸郡田野町636-1','高知県','田野町','https://www.instagram.com/reel/DZUauAYvWsz/','img/stamps/f178.webp'),
('f179','OMO7高知 by 星野リゾート','OMO7高知 by 星野リゾート','chushikoku',33.557308,133.549103,300,true,array['saucolle']::text[],'addr','高知県高知市九反田9-15','高知県','高知市','https://www.instagram.com/reel/DbfJUQRSc05/','img/stamps/f179.webp'),
('f180','漢専用サウナTUNING','漢専用サウナTUNING','kyushu',33.256359,130.302734,300,true,array['saucolle']::text[],'addr','佐賀県佐賀市大財1-5-59','佐賀県','佐賀市','https://www.instagram.com/reel/DZKHcWkP_0N/','img/stamps/f180.webp'),
('f181','サウナ横綱 本川越店','サウナ横綱 本川越店','kanto',35.915905,139.481842,300,true,array['saucolle']::text[],'addr','埼玉県川越市中原町1-2-6','埼玉県','川越市','https://www.instagram.com/reel/DCWJY8gPok2/','img/stamps/f181.webp'),
('f182','サウナヘヴン草加','サウナヘヴン草加','kanto',35.824993,139.805115,300,true,array['saucolle']::text[],'addr','埼玉県草加市高砂1-10-45','埼玉県','草加市','https://www.instagram.com/reel/DDZfglTv4XC/','img/stamps/f182.webp'),
('f183','湯乃泉 草加健康センター','湯乃泉 草加健康センター','kanto',35.841225,139.780579,300,true,array['saucolle']::text[],'addr','埼玉県草加市北谷2-23-23','埼玉県','草加市','https://www.instagram.com/reel/DCqsvUqPkeO/','img/stamps/f183.webp'),
('f184','グランピング&テルマー湯 東松山滑川店','グランピング&テルマー湯 東松山滑川店','kanto',36.058662,139.367004,300,true,array['saucolle']::text[],'addr','埼玉県比企郡滑川町羽尾2178','埼玉県','滑川町','https://www.instagram.com/reel/DTC3yLHD14Q/','img/stamps/f184.webp'),
('f185','WAW大宮','WAW大宮','kanto',35.906791,139.619857,300,true,array['saucolle']::text[],'checked','埼玉県さいたま市大宮区桜木町2-902','埼玉県','さいたま市大宮区','https://www.instagram.com/p/DGnFFsNvcbh/','img/stamps/f185.webp'),
('f186','おふろcafé utatane','おふろcafé utatane','kanto',35.927158,139.615982,300,true,array['saucolle']::text[],'addr','埼玉県さいたま市北区大成町4丁目179-3','埼玉県','さいたま市北区','https://www.instagram.com/reel/DKwfH8xvQ3H/','img/stamps/f186.webp'),
('f187','七福の湯 戸田店','七福の湯 戸田店','kanto',35.806118,139.695984,300,true,array['saucolle']::text[],'addr','埼玉県戸田市喜沢南1-4-56','埼玉県','戸田市','https://www.instagram.com/reel/DcXpb0tvgvY/','img/stamps/f187.webp'),
('f188','King&Queen','King&Queen','kanto',35.812031,139.431412,300,true,array['saucolle']::text[],'addr','埼玉県所沢市北中2-271','埼玉県','所沢市','https://www.instagram.com/reel/DFxGattvILS/','img/stamps/f188.webp'),
('f189','天然温泉 花咲の湯','天然温泉 花咲の湯','kanto',35.960503,139.624557,300,true,array['saucolle']::text[],'addr','埼玉県上尾市原市570','埼玉県','上尾市','https://www.instagram.com/reel/DdWGSBbpbRy/','img/stamps/f189.webp'),
('f190','OYUGIWA にいざ温泉','OYUGIWA にいざ温泉','kanto',35.7869,139.552277,300,true,array['saucolle']::text[],'addr','埼玉県新座市本多2丁目1-5','埼玉県','新座市','https://www.instagram.com/reel/DfesWbGv-eU/','img/stamps/f190.webp'),
('f191','竜泉寺の湯 草加谷塚店','竜泉寺の湯 草加谷塚店','kanto',35.81498,139.788101,300,true,array['saucolle']::text[],'addr','埼玉県草加市谷塚上町476','埼玉県','草加市','https://www.instagram.com/reel/DeeHqrfgxZH/','img/stamps/f191.webp'),
('f192','COCO VILLA 長瀞','COCO VILLA 長瀞','kanto',36.127983,139.113167,300,true,array['saucolle']::text[],'checked','埼玉県秩父郡長瀞町大字野上下郷字宿元1369-1','埼玉県','長瀞町','https://www.instagram.com/p/DKynQYgvwFj/','img/stamps/f192.webp'),
('f193','西武秩父駅前温泉 祭の湯','西武秩父駅前温泉 祭の湯','kanto',35.989964,139.084198,300,true,array['saucolle']::text[],'addr','埼玉県秩父市野坂町1丁目16-15','埼玉県','秩父市','https://www.instagram.com/reel/DNaTIYTPmNp/','img/stamps/f193.webp'),
('f194','Earthboat Saitama Kawajima','Earthboat Saitama Kawajima','kanto',36.006508,139.486923,300,true,array['saucolle']::text[],'addr','埼玉県比企郡川島町鳥羽井新田258-1','埼玉県','川島町','https://www.instagram.com/reel/Dd3Fm8tpfdF/','img/stamps/f194.webp'),
('f195','サウナ蒸薪','サウナ蒸薪','kanto',36.01482,139.551743,300,true,array['saucolle']::text[],'addr','埼玉県北本市二ツ家3丁目111-1','埼玉県','北本市','https://www.instagram.com/reel/DX1XGqjPhD5/','img/stamps/f195.webp'),
('f196','おふろの王様 和光店','おふろの王様 和光店','kanto',35.779507,139.604248,300,true,array['saucolle']::text[],'addr','埼玉県和光市広沢1番5号','埼玉県','和光市','https://www.instagram.com/reel/DgcOM-DvvTQ/','img/stamps/f196.webp'),
('f197','スゴイサウナ札幌すすきの店','スゴイサウナ札幌すすきの店','hokkaido',43.054443,141.356064,300,true,array['saucolle']::text[],'addr','北海道札幌市中央区南5条西2丁目1-14','北海道','札幌市中央区','https://www.instagram.com/reel/DJRB4FnPcGG/','img/stamps/f197.webp'),
('f198','SECRET SAUNA KAIHO','SECRET SAUNA KAIHO','kinki',34.778481,136.282295,300,true,array['saucolle']::text[],'checked','三重県伊賀市上阿波2953','三重県','伊賀市','https://www.instagram.com/reel/DOQX9ILD0Lz/','img/stamps/f198.webp'),
('f199','伊勢・船江温泉 みたすの湯','伊勢・船江温泉 みたすの湯','kinki',34.50108,136.713619,300,true,array['saucolle']::text[],'checked','三重県伊勢市船江1-471-3','三重県','伊勢市','https://www.instagram.com/reel/DfmeV4uveMZ/','img/stamps/f199.webp'),
('f200','グランドメルキュール伊勢志摩リゾート&スパ','グランドメルキュール伊勢志摩リゾート&スパ','kinki',34.373305,136.850916,300,true,array['saucolle']::text[],'checked','三重県志摩市磯部町的矢字笠取939-6','三重県','志摩市','https://www.instagram.com/reel/DaHmqiTPzf9/','img/stamps/f200.webp'),
('f201','鳥羽グランドホテル','鳥羽グランドホテル','kinki',34.496178,136.830933,300,true,array['saucolle']::text[],'addr','三重県鳥羽市小浜町239-9','三重県','鳥羽市','https://www.instagram.com/reel/DWEGk3-j93o/','img/stamps/f201.webp'),
('f202','極楽湯 津店','極楽湯 津店','kinki',34.766697,136.528122,300,true,array['saucolle']::text[],'addr','三重県津市白塚町3678番地','三重県','津市','https://www.instagram.com/reel/Dfj3JprPRvh/','img/stamps/f202.webp'),
('f203','湯坊いちらく TENDO SPA & BREWERY','湯坊いちらく TENDO SPA & BREWERY','tohoku',38.359386,140.385025,300,true,array['saucolle']::text[],'addr','山形県天童市鎌田本町2-2-21','山形県','天童市','https://www.instagram.com/reel/DQEMGXfEvLH/','img/stamps/f203.webp'),
('f204','わらべ唄の宿 湯の原','わらべ唄の宿 湯の原','tohoku',38.708191,140.553513,300,true,array['saucolle']::text[],'addr','山形県最上郡最上町大字富沢819-4','山形県','最上町','https://www.instagram.com/reel/DO5w6yaD3XP/','img/stamps/f204.webp'),
('f205','SOIL Nagatoyumoto','SOIL Nagatoyumoto','chushikoku',34.328117,131.172729,300,true,array['saucolle']::text[],'addr','山口県長門市深川湯本2257','山口県','長門市','https://www.instagram.com/reel/DJD38_8Pp2P/','img/stamps/f205.webp'),
('f206','HINOKI CUBE SAUNA','HINOKI CUBE SAUNA','chubu',35.751488,138.759537,300,true,array['saucolle']::text[],'addr','山梨県甲州市塩山平沢634','山梨県','甲州市','https://www.instagram.com/reel/DYy9CPDvqQZ/','img/stamps/f206.webp'),
('f207','ホテルふじ・サウナマトカ','ホテルふじ・サウナマトカ','chubu',35.657627,138.650604,300,true,array['saucolle']::text[],'addr','山梨県笛吹市石和町川中島192','山梨県','笛吹市','https://www.instagram.com/p/DQG3shhDy6Q/','img/stamps/f207.webp'),
('f208','富士山の見える全室個室サウナ付旅館しずく','富士山の見える全室個室サウナ付旅館しずく','chubu',35.420795,138.851761,300,true,array['saucolle']::text[],'addr','山梨県南都留郡山中湖村山中172','山梨県','山中湖村','https://www.instagram.com/p/DE1xYruvWuF/','img/stamps/f208.webp'),
('f209','COCO VILLA 山中湖','COCO VILLA 山中湖','chubu',35.43644,138.922256,300,true,array['saucolle']::text[],'addr','山梨県南都留郡山中湖村平野1248-105','山梨県','山中湖村','https://www.instagram.com/reel/DWBYsQDkrYs/','img/stamps/f209.webp'),
('f210','IDEAL SAUNA','IDEAL SAUNA','chubu',35.534292,139.057232,300,true,array['saucolle']::text[],'checked','山梨県南都留郡道志村椿4174','山梨県','道志村','https://www.instagram.com/reel/DOvAAFkD9r_/','img/stamps/f210.webp'),
('f211','THE SENSE FUJI','THE SENSE FUJI','chubu',35.45049,138.723544,300,true,array['saucolle']::text[],'checked','山梨県南都留郡鳴沢村字富士山8545番5','山梨県','鳴沢村','https://www.instagram.com/reel/DGxRmkSPVwq/','img/stamps/f211.webp'),
('f212','COCO VILLA 八ヶ岳','COCO VILLA 八ヶ岳','chubu',35.890156,138.377112,300,true,array['saucolle']::text[],'checked','山梨県北杜市大泉町谷戸8976-11','山梨県','北杜市','https://www.instagram.com/reel/DWnrKaSj8hp/','img/stamps/f212.webp'),
('f213','スパランドホテル内藤','スパランドホテル内藤','chubu',35.642822,138.624924,300,true,array['saucolle']::text[],'addr','山梨県笛吹市石和町四日市場1690','山梨県','笛吹市','https://www.instagram.com/reel/DZ9vDcKvfWy/','img/stamps/f213.webp'),
('f214','道志川サウナ','道志川サウナ','chubu',35.512726,139.006913,300,true,array['saucolle']::text[],'checked','山梨県南都留郡道志村8701','山梨県','道志村','https://www.instagram.com/reel/DgMxbiAB5N8/','img/stamps/f214.webp'),
('f215','SHIGARAKI SAUNA','SHIGARAKI SAUNA','kinki',34.857337,135.973942,300,true,array['saucolle']::text[],'checked','滋賀県甲賀市信楽町下朝宮457','滋賀県','甲賀市','https://www.instagram.com/reel/DRrL2TVj2P-/','img/stamps/f215.webp'),
('f216','MOTHER HAUS','MOTHER HAUS','kinki',35.125618,135.883057,300,true,array['saucolle']::text[],'addr','滋賀県大津市伊香立南庄町1348','滋賀県','大津市','https://www.instagram.com/reel/DJi3Yq2P3uq/','img/stamps/f216.webp'),
('f217','ToTonoe Glamping','ToTonoe Glamping','kinki',35.350899,136.064163,300,true,array['saucolle']::text[],'addr','滋賀県高島市新旭町藁園336','滋賀県','高島市','https://www.instagram.com/reel/DY1uao-PiHN/','img/stamps/f217.webp'),
('f218','極楽湯 彦根店','極楽湯 彦根店','kinki',35.25907,136.267106,300,true,array['saucolle']::text[],'checked','滋賀県彦根市西沼波町175-1','滋賀県','彦根市','https://www.instagram.com/reel/DS1ye0DDz-u/','img/stamps/f218.webp'),
('f219','プライベートサウナ moimoi','プライベートサウナ moimoi','kyushu',31.58028,130.548431,300,true,array['saucolle']::text[],'addr','鹿児島県鹿児島市高麗町28-1','鹿児島県','鹿児島市','https://www.instagram.com/p/DLB8GF_vWfP/','img/stamps/f219.webp'),
('f220','霧島国際ホテル','霧島国際ホテル','kyushu',31.889784,130.825256,300,true,array['saucolle']::text[],'addr','鹿児島県霧島市牧園町高千穂3930番地12','鹿児島県','霧島市','https://www.instagram.com/reel/Db-iXXMJo5N/','img/stamps/f220.webp'),
('f221','bon-sauna U','bon-sauna U','tohoku',39.198924,140.403827,300,true,array['saucolle']::text[],'checked','秋田県雄勝郡羽後町西馬音内本町47','秋田県','羽後町','https://www.instagram.com/p/DanCLhsD9Lc/','img/stamps/f221.webp'),
('f222','サウナリゾートオリエンタル赤坂','サウナリゾートオリエンタル赤坂','kanto',35.675945,139.736191,300,true,array['saucolle']::text[],'addr','東京都港区赤坂3-19-3','東京都','港区','https://www.instagram.com/reel/DbfrqFZSizr/','img/stamps/f222.webp'),
('f223','sauna100','sauna100','chubu',37.9137,139.057831,300,true,array['saucolle']::text[],'addr','新潟県新潟市中央区南万代町1-6','新潟県','新潟市中央区','https://www.instagram.com/reel/DMczO00vdfV/','img/stamps/f223.webp'),
('f224','theKinta "SAVU"','theKinta "SAVU"','chubu',36.787272,138.78604,300,true,array['saucolle']::text[],'checked','新潟県南魚沼郡湯沢町三国469-91','新潟県','湯沢町','https://www.instagram.com/reel/DTcve8mD7xm/','img/stamps/f224.webp'),
('f225','HOTEL SOBOKU','HOTEL SOBOKU','chubu',37.023991,138.22838,300,true,array['saucolle']::text[],'checked','新潟県妙高市長森1555-1','新潟県','妙高市','https://www.instagram.com/reel/DL6zlfuP_M9/','img/stamps/f225.webp'),
('f226','VILLA VOIX 碧ノ庵','VILLA VOIX 碧ノ庵','chubu',37.645513,138.769023,300,true,array['saucolle']::text[],'checked','新潟県長岡市寺泊上田町9773-21','新潟県','長岡市','https://www.instagram.com/reel/DP-5rlhjwSC/','img/stamps/f226.webp'),
('f227','Haneuma Village 808','Haneuma Village 808','chubu',36.869831,138.168628,300,true,array['saucolle']::text[],'checked','新潟県妙高市関川2452','新潟県','妙高市','https://www.instagram.com/reel/DUr_q1ujym_/','img/stamps/f227.webp'),
('f228','Prus Sauna 新宿歌舞伎町タワー','Prus Sauna 新宿歌舞伎町タワー','kanto',35.695492,139.700806,300,true,array['saucolle']::text[],'addr','東京都新宿区歌舞伎町1-29-1','東京都','新宿区','https://www.instagram.com/reel/DWgcRmejzE3/','img/stamps/f228.webp'),
('f229','BAYSIDE SAUNA','BAYSIDE SAUNA','kanto',35.361713,139.629333,300,true,array['saucolle']::text[],'addr','神奈川県横浜市金沢区能見台通2-12','神奈川県','横浜市金沢区','https://www.instagram.com/reel/DQYtWs4D9-_/','img/stamps/f229.webp'),
('f230','おふろの王様 港南台店','おふろの王様 港南台店','kanto',35.385017,139.580597,300,true,array['saucolle']::text[],'addr','神奈川県横浜市港南区日野中央2-45-7','神奈川県','横浜市港南区','https://www.instagram.com/reel/De86U8pAC4W/','img/stamps/f230.webp'),
('f231','スカイスパYOKOHAMA','スカイスパYOKOHAMA','kanto',35.464603,139.625,300,true,array['saucolle']::text[],'addr','神奈川県横浜市西区高島2-19-12','神奈川県','横浜市西区','https://www.instagram.com/reel/DHc4YH8vc3f/','img/stamps/f231.webp'),
('f232','8HOTEL CHIGASAKI','8HOTEL CHIGASAKI','kanto',35.329884,139.409378,300,true,array['saucolle']::text[],'addr','神奈川県茅ヶ崎市幸町18-35','神奈川県','茅ヶ崎市','https://www.instagram.com/reel/DF7ZffEPmCi/','img/stamps/f232.webp'),
('f233','3S HOTEL ATSUGI','3S HOTEL ATSUGI','kanto',35.439838,139.36586,300,true,array['saucolle']::text[],'addr','神奈川県厚木市泉町2-4','神奈川県','厚木市','https://www.instagram.com/reel/DfeX8dcvA3M/','img/stamps/f233.webp'),
('f234','しずの湯','しずの湯','kanto',35.507648,139.423599,300,true,array['saucolle']::text[],'addr','神奈川県座間市相模が丘3-67-10','神奈川県','座間市','https://www.instagram.com/reel/DGc3btzvkO4/','img/stamps/f234.webp'),
('f235','Hale Kotsubo','Hale Kotsubo','kanto',35.303619,139.558243,300,true,array['saucolle']::text[],'addr','神奈川県逗子市小坪6-16-23','神奈川県','逗子市','https://www.instagram.com/p/DNh6Vo0PFGj/','img/stamps/f235.webp'),
('f236','宮前平源泉 湯けむりの庄','宮前平源泉 湯けむりの庄','kanto',35.586086,139.583817,300,true,array['saucolle']::text[],'addr','神奈川県川崎市宮前区宮前平2-2-13-3','神奈川県','川崎市宮前区','https://www.instagram.com/reel/DHvBsKTvMwN/','img/stamps/f236.webp'),
('f237','saunahouse','saunahouse','kanto',35.52774,139.69722,300,true,array['saucolle']::text[],'addr','神奈川県川崎市川崎区小川町5-1','神奈川県','川崎市川崎区','https://www.instagram.com/reel/DMFfCdVvRI9/','img/stamps/f237.webp'),
('f238','MONS GORA','MONS GORA','kanto',35.250057,139.034088,300,true,array['saucolle']::text[],'addr','神奈川県足柄下郡箱根町強羅1320-738','神奈川県','箱根町','https://www.instagram.com/reel/DGKtaFQvmHZ/','img/stamps/f238.webp'),
('f239','SMART VILLA箱根須雲川 Riverside','SMART VILLA箱根須雲川 Riverside','kanto',35.222485,139.074921,300,true,array['saucolle']::text[],'addr','神奈川県足柄下郡箱根町須雲川102','神奈川県','箱根町','https://www.instagram.com/reel/DOanRuuj0oh/','img/stamps/f239.webp'),
('f240','8HOTEL FUJISAWA','8HOTEL FUJISAWA','kanto',35.337749,139.485748,300,true,array['saucolle']::text[],'addr','神奈川県藤沢市鵠沼花沢町1-5','神奈川県','藤沢市','https://www.instagram.com/reel/DGFe8PAPQYG/','img/stamps/f240.webp'),
('f241','3S HOTEL HIRATSUKA','3S HOTEL HIRATSUKA','kanto',35.329483,139.346451,300,true,array['saucolle']::text[],'addr','神奈川県平塚市明石町24-9','神奈川県','平塚市','https://www.instagram.com/reel/DfbyNHUvMap/','img/stamps/f241.webp'),
('f242','Private Villa Aikawa','Private Villa Aikawa','kanto',35.545097,139.273499,300,true,array['saucolle']::text[],'addr','神奈川県愛甲郡愛川町半原1941','神奈川県','愛川町','https://www.instagram.com/reel/DW84OQ_D_Wf/','img/stamps/f242.webp'),
('f243','湘南SAJIMAstay','湘南SAJIMAstay','kanto',35.225407,139.613937,300,true,array['saucolle']::text[],'addr','神奈川県横須賀市佐島の丘1-26-13','神奈川県','横須賀市','https://www.instagram.com/reel/DZeu__3v50u/','img/stamps/f243.webp'),
('f244','極楽湯 横浜芹が谷店','極楽湯 横浜芹が谷店','kanto',35.417038,139.564758,300,true,array['saucolle']::text[],'addr','神奈川県横浜市港南区芹が谷5-54-8','神奈川県','横浜市港南区','https://www.instagram.com/reel/Dfwr-4zBHJ6/','img/stamps/f244.webp'),
('f245','横浜天然温泉 SPA EAS','横浜天然温泉 SPA EAS','kanto',35.465752,139.617752,300,true,array['saucolle']::text[],'addr','神奈川県横浜市西区北幸2-2-1','神奈川県','横浜市西区','https://www.instagram.com/reel/DgP-1zXsobe/','img/stamps/f245.webp'),
('f246','レンブラントスタイル横浜関内','レンブラントスタイル横浜関内','kanto',35.442402,139.637268,300,true,array['saucolle']::text[],'addr','神奈川県横浜市中区不老町1-2','神奈川県','横浜市中区','https://www.instagram.com/reel/DXEVWucj3N8/','img/stamps/f246.webp'),
('f247','RAKU SPA 鶴見','RAKU SPA 鶴見','kanto',35.523354,139.679977,300,true,array['saucolle']::text[],'addr','神奈川県横浜市鶴見区元宮2-1-39','神奈川県','横浜市鶴見区','https://www.instagram.com/reel/DaZn03cPnxj/','img/stamps/f247.webp'),
('f248','港北温泉 ゆったりCOco','港北温泉 ゆったりCOco','kanto',35.550484,139.575485,300,true,array['saucolle']::text[],'addr','神奈川県横浜市都筑区中川中央2-7-1','神奈川県','横浜市都筑区','https://www.instagram.com/reel/DbISyaVBTva/','img/stamps/f248.webp'),
('f249','おふろの王様 海老名店','おふろの王様 海老名店','kanto',35.463913,139.412796,300,true,array['saucolle']::text[],'addr','神奈川県海老名市柏ヶ谷3丁目6-8','神奈川県','海老名市','https://www.instagram.com/reel/Df6EZyovZj4/','img/stamps/f249.webp'),
('f250','OYUGIWA海老名','OYUGIWA海老名','kanto',35.406342,139.374161,300,true,array['saucolle']::text[],'addr','神奈川県海老名市門沢橋2-26-1','神奈川県','海老名市','https://www.instagram.com/reel/DWIvS9zj6U7/','img/stamps/f250.webp'),
('f251','日和 NIWA KAMAKURA','日和 NIWA KAMAKURA','kanto',35.336815,139.542526,300,true,array['saucolle']::text[],'addr','神奈川県鎌倉市山ノ内938','神奈川県','鎌倉市','https://www.instagram.com/reel/DFZ7UiPsJY0/','img/stamps/f251.webp'),
('f252','サウナニューカナコ 厚木店','サウナニューカナコ 厚木店','kanto',35.430069,139.365479,300,true,array['saucolle']::text[],'addr','神奈川県厚木市岡田1丁目3-1','神奈川県','厚木市','https://www.instagram.com/reel/DeOVvWaJBNS/','img/stamps/f252.webp'),
('f253','REMBRANDT ATSUGI BETTEI','REMBRANDT ATSUGI BETTEI','kanto',35.443554,139.352844,300,true,array['saucolle']::text[],'addr','神奈川県厚木市恩名2丁目11-28','神奈川県','厚木市','https://www.instagram.com/reel/DbAkYvpBT0k/','img/stamps/f253.webp'),
('f254','レンブラントホテル厚木','レンブラントホテル厚木','kanto',35.442863,139.36496,300,true,array['saucolle']::text[],'addr','神奈川県厚木市中町2-13-1','神奈川県','厚木市','https://www.instagram.com/reel/DZrls4nvMBc/','img/stamps/f254.webp'),
('f255','TORMI GARDEN（嵐の湯 座間店）','TORMI GARDEN（嵐の湯 座間店）','kanto',35.482117,139.393753,300,true,array['saucolle']::text[],'addr','神奈川県座間市入谷西2丁目60-3','神奈川県','座間市','https://www.instagram.com/reel/DRwctr9j8sx/','img/stamps/f255.webp'),
('f256','STELLA STORIA葉山','STELLA STORIA葉山','kanto',35.283566,139.567215,300,true,array['saucolle']::text[],'addr','神奈川県三浦郡葉山町堀内255','神奈川県','葉山町','https://www.instagram.com/reel/DPTbYwRjwSU/','img/stamps/f256.webp'),
('f257','はだの・湯河原温泉 万葉の湯','はだの・湯河原温泉 万葉の湯','kanto',35.367352,139.235092,300,true,array['saucolle']::text[],'addr','神奈川県秦野市河原町2-54','神奈川県','秦野市','https://www.instagram.com/reel/DcYIu-lPnpH/','img/stamps/f257.webp'),
('f258','ととのいの郷 秦野湯花楽','ととのいの郷 秦野湯花楽','kanto',35.37476,139.19751,300,true,array['saucolle']::text[],'addr','神奈川県秦野市平沢295-2','神奈川県','秦野市','https://www.instagram.com/reel/DebzxnlJ4Tp/','img/stamps/f258.webp'),
('f259','テントサウナパーク 高瀬野','テントサウナパーク 高瀬野','kanto',35.53701,139.124233,300,true,array['saucolle']::text[],'checked','神奈川県相模原市緑区青根3297','神奈川県','相模原市緑区','https://www.instagram.com/reel/DcIWB_gyJvv/','img/stamps/f259.webp'),
('f260','COCO VILLA 奥湯河原','COCO VILLA 奥湯河原','kanto',35.166344,139.064682,300,true,array['saucolle']::text[],'addr','神奈川県足柄下郡湯河原町宮上683-8','神奈川県','湯河原町','https://www.instagram.com/reel/DWVlGU1DyKY/','img/stamps/f260.webp'),
('f261','Rakuten STAY FUJIMI TERRACE 箱根芦ノ湖','Rakuten STAY FUJIMI TERRACE 箱根芦ノ湖','kanto',35.199417,139.029724,300,true,array['saucolle']::text[],'addr','神奈川県足柄下郡箱根町元箱根三ツ谷2-2','神奈川県','箱根町','https://www.instagram.com/reel/DBTQvugvfS9/','img/stamps/f261.webp'),
('f262','COCO VILLA 箱根仙石原','COCO VILLA 箱根仙石原','kanto',35.25642,138.996765,300,true,array['saucolle']::text[],'addr','神奈川県足柄下郡箱根町仙石原1246-729','神奈川県','箱根町','https://www.instagram.com/p/DXwWoT6j_77/','img/stamps/f262.webp'),
('f263','CORE SAUNA 江坂御堂筋店','CORE SAUNA 江坂御堂筋店','kinki',34.770611,135.496643,300,true,array['saucolle']::text[],'addr','大阪府吹田市江坂町5-14-10','大阪府','吹田市','https://www.instagram.com/reel/Ddn1H6bJdas/','img/stamps/f263.webp'),
('f264','青森屋 by 星野リゾート','青森屋 by 星野リゾート','tohoku',40.665737,141.354599,300,true,array['saucolle']::text[],'addr','青森県三沢市字古間木山56','青森県','三沢市','https://www.instagram.com/reel/DaPpNNxPeTi/','img/stamps/f264.webp'),
('f265','スパハウスろっかぽっか','スパハウスろっかぽっか','tohoku',40.919811,141.335968,300,true,array['saucolle']::text[],'addr','青森県上北郡六ヶ所村鷹架内子内337','青森県','六ヶ所村','https://www.instagram.com/reel/DbLFcptP9nS/','img/stamps/f265.webp'),
('f266','プライベートサウナりらちる','プライベートサウナりらちる','tohoku',40.509258,141.513962,300,true,array['saucolle']::text[],'addr','青森県八戸市諏訪3丁目6-16','青森県','八戸市','https://www.instagram.com/reel/DOGPOzdj_u3/','img/stamps/f266.webp'),
('f267','edit x seven 富士御殿場','edit x seven 富士御殿場','chubu',35.296768,138.949188,300,true,array['saucolle']::text[],'addr','静岡県御殿場市東田中1179-1','静岡県','御殿場市','https://www.instagram.com/reel/DOxwh05jwFY/','img/stamps/f267.webp'),
('f268','UMEGASHIMA DRIVE-IN & SAUNA VILLA','UMEGASHIMA DRIVE-IN & SAUNA VILLA','chubu',35.260662,138.327323,300,true,array['saucolle']::text[],'checked','静岡県静岡市葵区梅ヶ島4159-37','静岡県','静岡市葵区','https://www.instagram.com/reel/DHqEPmdPaev/','img/stamps/f268.webp'),
('f269','SAUNA煌-KOU-','SAUNA煌-KOU-','chubu',35.002895,138.442459,300,true,array['saucolle']::text[],'addr','静岡県静岡市清水区草薙1丁目2-26','静岡県','静岡市清水区','https://www.instagram.com/reel/DGNIZ-XvOfc/','img/stamps/f269.webp'),
('f270','N3 ATAMI','N3 ATAMI','chubu',35.10331,139.053925,300,true,array['saucolle']::text[],'addr','静岡県熱海市西熱海町2丁目30-5','静岡県','熱海市','https://www.instagram.com/reel/DR9NfgAj-AD/','img/stamps/f270.webp'),
('f271','湯らぎの里','湯らぎの里','chubu',35.151848,138.667664,300,true,array['saucolle']::text[],'addr','静岡県富士市蓼原227-1','静岡県','富士市','https://www.instagram.com/reel/DIQ0w6hPEGd/','img/stamps/f271.webp'),
('f272','COCO VILLA 大室山','COCO VILLA 大室山','chubu',34.907227,139.090546,300,true,array['saucolle']::text[],'addr','静岡県伊東市富戸1317-412','静岡県','伊東市','https://www.instagram.com/p/DTzwir5Dx5R/','img/stamps/f272.webp'),
('f273','COCO VILLA 伊豆赤沢','COCO VILLA 伊豆赤沢','chubu',34.863679,139.08693,300,true,array['saucolle']::text[],'checked','静岡県伊東市赤沢字船戸192-8','静岡県','伊東市','https://www.instagram.com/p/DYCQjp4j2GW/','img/stamps/f273.webp'),
('f274','博海温泉ホテル','博海温泉ホテル','chubu',34.654194,138.965363,300,true,array['saucolle']::text[],'addr','静岡県下田市須崎926','静岡県','下田市','https://www.instagram.com/reel/DenqvwGgZy-/','img/stamps/f274.webp'),
('f275','レンブラントスタイル御殿場駒門','レンブラントスタイル御殿場駒門','chubu',35.235962,138.902466,300,true,array['saucolle']::text[],'addr','静岡県御殿場市神山1925-170','静岡県','御殿場市','https://www.instagram.com/reel/Dd00lQopDZ7/','img/stamps/f275.webp'),
('f276','沼津・湯河原温泉 万葉の湯','沼津・湯河原温泉 万葉の湯','chubu',35.134323,138.872025,300,true,array['saucolle']::text[],'addr','静岡県沼津市岡宮1208-1','静岡県','沼津市','https://www.instagram.com/reel/DgMFgepyyAJ/','img/stamps/f276.webp'),
('f277','泉ヶ谷 工芸ノ宿 和楽','泉ヶ谷 工芸ノ宿 和楽','chubu',34.952564,138.334976,300,true,array['saucolle']::text[],'addr','静岡県静岡市駿河区丸子3375-1','静岡県','静岡市駿河区','https://www.instagram.com/reel/DJJWOJPPSn9/','img/stamps/f277.webp'),
('f278','クア・アンド・ホテル 駿河健康ランド','クア・アンド・ホテル 駿河健康ランド','chubu',35.056927,138.533218,300,true,array['saucolle']::text[],'addr','静岡県静岡市清水区興津東町1234','静岡県','静岡市清水区','https://www.instagram.com/reel/DcQRV5VPrnN/','img/stamps/f278.webp'),
('f279','プライベート駅サウナ ととの場','プライベート駅サウナ ととの場','chubu',35.002789,138.441254,300,true,array['saucolle']::text[],'addr','静岡県静岡市清水区草薙北2-28','静岡県','静岡市清水区','https://www.instagram.com/reel/DfY-bLBvycu/','img/stamps/f279.webp'),
('f280','つむぎ宿 藤','つむぎ宿 藤','chubu',34.901806,138.216263,300,true,array['saucolle']::text[],'addr','静岡県藤枝市助宗1728','静岡県','藤枝市','https://www.instagram.com/reel/DPi4rU9D_Eu/','img/stamps/f280.webp'),
('f281','COCO VILLA 南熱海','COCO VILLA 南熱海','chubu',35.034065,139.063461,300,true,array['saucolle']::text[],'addr','静岡県熱海市下多賀1702-554','静岡県','熱海市','https://www.instagram.com/reel/DVf9hTgD18T/','img/stamps/f281.webp'),
('f282','天国サウナ','天国サウナ','chubu',34.770374,137.834427,300,true,array['saucolle']::text[],'addr','静岡県磐田市匂坂上47','静岡県','磐田市','https://www.instagram.com/reel/DcqI-pFhhiq/','img/stamps/f282.webp'),
('f283','RAKU SPA Cafe 浜松','RAKU SPA Cafe 浜松','chubu',34.69202,137.698593,300,true,array['saucolle']::text[],'addr','静岡県浜松市中央区若林町1680-5','静岡県','浜松市中央区','https://www.instagram.com/reel/DbkrExfPvmm/','img/stamps/f283.webp'),
('f284','TAKIGAHARA SAUNA','TAKIGAHARA SAUNA','chubu',36.289485,136.424494,300,true,array['saucolle']::text[],'checked','石川県小松市滝ヶ原町タ-4','石川県','小松市','https://www.instagram.com/p/DNzqUYvXnXE/','img/stamps/f284.webp'),
('f285','大江戸温泉物語Premium よしのや依緑園','大江戸温泉物語Premium よしのや依緑園','chubu',36.243484,136.372574,300,true,array['saucolle']::text[],'addr','石川県加賀市山中温泉南町ニ-5','石川県','加賀市','https://www.instagram.com/reel/DeRIulgyCLm/','img/stamps/f285.webp'),
('f286','D6 薪割り〜な','D6 薪割り〜な','kanto',35.122175,139.840369,300,true,array['saucolle']::text[],'checked','千葉県安房郡鋸南町大六268','千葉県','鋸南町','https://www.instagram.com/reel/DQTuLTIj0iZ/','img/stamps/f286.webp'),
('f287','COCO VILLA 南房総 Dog Stay','COCO VILLA 南房総 Dog Stay','kanto',35.059326,139.827637,300,true,array['saucolle']::text[],'checked','千葉県南房総市富浦町南無谷2344-1','千葉県','南房総市','https://www.instagram.com/p/DQeFfD0Dwf1/','img/stamps/f287.webp'),
('f288','SATOYAMA TERRACE','SATOYAMA TERRACE','kanto',35.208103,139.914314,300,true,array['saucolle']::text[],'checked','千葉県富津市田原898-1','千葉県','富津市','https://www.instagram.com/reel/DSjtE1aDwSL/','img/stamps/f288.webp'),
('f289','スパメッツァ おおたか 竜泉寺の湯','スパメッツァ おおたか 竜泉寺の湯','kanto',35.872856,139.921661,300,true,array['saucolle']::text[],'addr','千葉県流山市おおたかの森西1-15-1','千葉県','流山市','https://www.instagram.com/reel/DgWol0aOMfl/','img/stamps/f289.webp'),
('f290','On the wave 館山','On the wave 館山','kanto',34.955409,139.773267,300,true,array['saucolle']::text[],'checked','千葉県館山市伊戸1171-2','千葉県','館山市','https://www.instagram.com/reel/DKgu5Q-v1bD/','img/stamps/f290.webp'),
('f291','別庭 雫花','別庭 雫花','kanto',34.977299,139.810806,300,true,array['saucolle']::text[],'addr','千葉県館山市塩見249-1','千葉県','館山市','https://www.instagram.com/reel/DU42mMxj-e1/','img/stamps/f291.webp'),
('f292','陽和リトリート','陽和リトリート','kanto',34.940536,139.839615,300,true,array['saucolle']::text[],'addr','千葉県館山市佐野219','千葉県','館山市','https://www.instagram.com/reel/DUukFZ1jx1Z/','img/stamps/f292.webp'),
('f293','君津の湯','君津の湯','kanto',35.314156,139.92807,300,true,array['saucolle']::text[],'addr','千葉県君津市外箕輪154','千葉県','君津市','https://www.instagram.com/reel/DUANoAdj62w/','img/stamps/f293.webp'),
('f294','ARCH KISARAZU','ARCH KISARAZU','kanto',35.246226,140.056463,300,true,array['saucolle']::text[],'checked','千葉県君津市大戸見3748','千葉県','君津市','https://www.instagram.com/reel/DYE51vCPyNf/','img/stamps/f294.webp'),
('f295','THE CLUB 919 DOG FRIENDLY','THE CLUB 919 DOG FRIENDLY','kanto',35.509394,140.432553,300,true,array['saucolle']::text[],'checked','千葉県山武郡九十九里町不動産452-4','千葉県','九十九里町','https://www.instagram.com/reel/DXB9tEbD36s/','img/stamps/f295.webp'),
('f296','和っさうな','和っさうな','kanto',35.736782,140.422577,300,true,array['saucolle']::text[],'addr','千葉県山武郡芝山町大里2448番地','千葉県','芝山町','https://www.instagram.com/reel/DRErFr8D50j/','img/stamps/f296.webp'),
('f297','閑閑舎','閑閑舎','kanto',35.561443,140.47525,300,true,array['saucolle']::text[],'addr','千葉県山武市井之内2871-5','千葉県','山武市','https://www.instagram.com/reel/DKT7hSRPMXT/','img/stamps/f297.webp'),
('f298','Spa Resort 菜々の湯','Spa Resort 菜々の湯','kanto',35.683659,140.039429,300,true,array['saucolle']::text[],'addr','千葉県習志野市本大久保1-1-1','千葉県','習志野市','https://www.instagram.com/reel/DgP_lKnO0UE/','img/stamps/f298.webp'),
('f299','極楽湯 千葉稲毛店','極楽湯 千葉稲毛店','kanto',35.651718,140.119476,300,true,array['saucolle']::text[],'addr','千葉県千葉市稲毛区園生町380-1','千葉県','千葉市稲毛区','https://www.instagram.com/reel/DfwsL5wp3YB/','img/stamps/f299.webp'),
('f300','Spa Resort 蘭々の湯','Spa Resort 蘭々の湯','kanto',35.647968,140.114548,300,true,array['saucolle']::text[],'addr','千葉県千葉市稲毛区園生町445-2','千葉県','千葉市稲毛区','https://www.instagram.com/reel/DgIEPSwB5xy/','img/stamps/f300.webp'),
('f301','天然温泉 湯舞音 袖ヶ浦店','天然温泉 湯舞音 袖ヶ浦店','kanto',35.432606,139.956116,300,true,array['saucolle']::text[],'addr','千葉県袖ヶ浦市袖ヶ浦駅前1-39-15','千葉県','袖ケ浦市','https://www.instagram.com/reel/DWDP_e3j6W8/','img/stamps/f301.webp'),
('f302','sauna KOHAKU','sauna KOHAKU','kanto',35.859039,139.973724,300,true,array['saucolle']::text[],'addr','千葉県柏市中央1丁目2-27','千葉県','柏市','https://www.instagram.com/reel/Dam0VcivGgL/','img/stamps/f302.webp'),
('f303','東上野 寿湯','東上野 寿湯','kanto',35.712269,139.78273,300,true,array['saucolle']::text[],'addr','東京都台東区東上野5-4-17','東京都','台東区','https://www.instagram.com/reel/Dbai3cxvOOh/','img/stamps/f303.webp'),
('f304','天然温泉ひなたの湯 大阪ユニバーサルベイサイド','天然温泉ひなたの湯 大阪ユニバーサルベイサイド','kinki',34.673592,135.447067,300,true,array['saucolle']::text[],'addr','大阪府大阪市此花区春日出南3丁目2番27号','大阪府','大阪市此花区','https://www.instagram.com/reel/DXRVwT7jy6D/','img/stamps/f304.webp'),
('f305','八尾おゆば','八尾おゆば','kinki',34.614864,135.623718,300,true,array['saucolle']::text[],'addr','大阪府八尾市柏村町2-65-1','大阪府','八尾市','https://www.instagram.com/reel/DVqM5F8D1OG/','img/stamps/f305.webp'),
('f306','極楽湯 茨木店','極楽湯 茨木店','kinki',34.827377,135.572739,300,true,array['saucolle']::text[],'addr','大阪府茨木市田中町18-18','大阪府','茨木市','https://www.instagram.com/reel/DdvI71hp6z-/','img/stamps/f306.webp'),
('f307','CORE SAUNA 堺東駅前店','CORE SAUNA 堺東駅前店','kinki',34.574558,135.483551,300,true,array['saucolle']::text[],'addr','大阪府堺市堺区中瓦町2丁3-22','大阪府','堺市堺区','https://www.instagram.com/reel/Dc-vSKDpLnl/','img/stamps/f307.webp'),
('f308','OMO関西空港','OMO関西空港','kinki',34.41449,135.295395,300,true,array['saucolle']::text[],'addr','大阪府泉佐野市りんくう往来北1-833','大阪府','泉佐野市','https://www.instagram.com/reel/DfMPMaZBgU7/','img/stamps/f308.webp'),
('f309','neverending','neverending','kinki',34.685783,135.488419,300,true,array['saucolle']::text[],'addr','大阪府大阪市西区江戸堀3-3-27','大阪府','大阪市西区','https://www.instagram.com/reel/DOLXjHaj49L/','img/stamps/f309.webp'),
('f310','堀江サウナシバコヤ','堀江サウナシバコヤ','kinki',34.671791,135.495041,300,true,array['saucolle']::text[],'addr','大阪府大阪市西区南堀江1丁目14-27','大阪府','大阪市西区','https://www.instagram.com/reel/Dbu6rtRyXBd/','img/stamps/f310.webp'),
('f311','宇宙.サウナ','宇宙.サウナ','kinki',34.648083,135.523193,300,true,array['saucolle']::text[],'addr','大阪府大阪市天王寺区大道4丁目10-17','大阪府','大阪市天王寺区','https://www.instagram.com/reel/DXls1u3D6rI/','img/stamps/f311.webp'),
('f312','SPAWORLD HOTEL&RESORT','SPAWORLD HOTEL&RESORT','kinki',34.649338,135.505371,300,true,array['saucolle']::text[],'addr','大阪府大阪市浪速区恵美須東3-4-24','大阪府','大阪市浪速区','https://www.instagram.com/reel/DRV2bQWjz_C/','img/stamps/f312.webp'),
('f313','Ryokan ＆ Sauna Yorozuya Hita','Ryokan ＆ Sauna Yorozuya Hita','kyushu',33.312702,130.931183,300,true,array['saucolle']::text[],'addr','大分県日田市隈1丁目3-12','大分県','日田市','https://www.instagram.com/reel/DHbFJFYPCvh/','img/stamps/f313.webp'),
('f314','Sauna muku','Sauna muku','chubu',36.00448,138.196343,300,true,array['saucolle']::text[],'checked','長野県茅野市豊平7794-1','長野県','茅野市','https://www.instagram.com/reel/DNu7dCIXsu_/','img/stamps/f314.webp'),
('f315','サウナ里山','サウナ里山','chubu',36.198887,137.985504,300,true,array['saucolle']::text[],'addr','長野県松本市寿北9丁目5-12','長野県','松本市','https://www.instagram.com/reel/DYjh_cHvCWp/','img/stamps/f315.webp'),
('f316','林檎の湯屋おぶ〜','林檎の湯屋おぶ〜','chubu',36.203854,137.947723,300,true,array['saucolle']::text[],'addr','長野県松本市石芝3-9-44','長野県','松本市','https://www.instagram.com/reel/DeL_PPfgxPX/','img/stamps/f316.webp'),
('f317','ChillSheep','ChillSheep','chubu',36.552983,138.359163,300,true,array['saucolle']::text[],'checked','長野県須坂市仁礼峰の原3153-576','長野県','須坂市','https://www.instagram.com/reel/DNxlXT3Xk0J/','img/stamps/f317.webp'),
('f318','横手山山麓温泉 山サウナ×温泉','横手山山麓温泉 山サウナ×温泉','chubu',36.722801,138.48674,300,true,array['saucolle']::text[],'addr','長野県下高井郡山ノ内町平穏7148-23','長野県','山ノ内町','https://www.instagram.com/reel/DPLq1IqD1T0/','img/stamps/f318.webp'),
('f319','クロヒメカイタクキャンプ場','クロヒメカイタクキャンプ場','chubu',36.79747,138.169022,300,true,array['saucolle']::text[],'addr','長野県上水内郡信濃町柏原4749','長野県','信濃町','https://www.instagram.com/reel/DcIpgc4v4rA/','img/stamps/f319.webp'),
('f320','北八ヶ岳松原湖温泉 八峰の湯','北八ヶ岳松原湖温泉 八峰の湯','chubu',36.058399,138.445053,300,true,array['saucolle']::text[],'addr','長野県南佐久郡小海町大字豊里5918-2','長野県','小海町','https://www.instagram.com/reel/DgFcmbZMgDs/','img/stamps/f320.webp'),
('f321','ESSENCE KARUIZAWA','ESSENCE KARUIZAWA','chubu',36.324802,138.621087,300,true,array['saucolle']::text[],'checked','長野県北佐久郡軽井沢町長倉字広原21-44','長野県','軽井沢町','https://www.instagram.com/reel/Dd3njTGp-8E/','img/stamps/f321.webp'),
('f322','GRAN LAKE TOTTORI','GRAN LAKE TOTTORI','chushikoku',35.469301,133.894686,300,true,array['saucolle']::text[],'checked','鳥取県東伯郡湯梨浜町龍島562-1','鳥取県','湯梨浜町','https://www.instagram.com/p/DJQvdREv4tk/','img/stamps/f322.webp'),
('f323','スーパー銭湯 湯処葛西','スーパー銭湯 湯処葛西','kanto',35.653355,139.880692,300,true,array['saucolle']::text[],'addr','東京都江戸川区東葛西9-3-5','東京都','江戸川区','https://www.instagram.com/reel/DL_5rJRPCSQ/','img/stamps/f323.webp'),
('f324','深川温泉 常盤湯','深川温泉 常盤湯','kanto',35.684647,139.797058,300,true,array['saucolle']::text[],'addr','東京都江東区常盤2-3-8','東京都','江東区','https://www.instagram.com/reel/DbpcVwDPArT/','img/stamps/f324.webp'),
('f325','サウナ族','サウナ族','kanto',35.671009,139.735626,300,true,array['saucolle']::text[],'addr','東京都港区赤坂6丁目3-15','東京都','港区','https://www.instagram.com/reel/DSZgkucD3jf/','img/stamps/f325.webp'),
('f326','KUDOCHI onsen 六本木温泉店','KUDOCHI onsen 六本木温泉店','kanto',35.664066,139.728683,300,true,array['saucolle']::text[],'addr','東京都港区六本木7丁目10-3','東京都','港区','https://www.instagram.com/reel/De6zx_JvYHy/','img/stamps/f326.webp'),
('f327','狛江湯','狛江湯','kanto',35.63253,139.579575,300,true,array['saucolle']::text[],'addr','東京都狛江市東和泉1-12-6','東京都','狛江市','https://www.instagram.com/reel/DGpfw3EPxw2/','img/stamps/f327.webp'),
('f328','渋谷SAUNAS','渋谷SAUNAS','kanto',35.656086,139.700836,300,true,array['saucolle']::text[],'addr','東京都渋谷区桜丘町18-9','東京都','渋谷区','https://www.instagram.com/reel/DHX-R6jv5ge/','img/stamps/f328.webp'),
('f329','東京荻窪天然温泉 なごみの湯','東京荻窪天然温泉 なごみの湯','kanto',35.704906,139.618301,300,true,array['saucolle']::text[],'addr','東京都杉並区上荻1-10-10','東京都','杉並区','https://www.instagram.com/reel/DIvus98vsMI/','img/stamps/f329.webp'),
('f330','SAUNA VERSE','SAUNA VERSE','kanto',35.704647,139.770996,300,true,array['saucolle']::text[],'addr','東京都千代田区外神田6-10-12','東京都','千代田区','https://www.instagram.com/reel/DE4gJwWNmGV/','img/stamps/f330.webp'),
('f331','PARADISE大手町','PARADISE大手町','kanto',35.685314,139.766174,300,true,array['saucolle']::text[],'addr','東京都千代田区大手町2-1-1','東京都','千代田区','https://www.instagram.com/reel/DUK3Z6TD8f6/','img/stamps/f331.webp'),
('f332','サウナセンター鶯谷本店','サウナセンター鶯谷本店','kanto',35.720989,139.781769,300,true,array['saucolle']::text[],'addr','東京都台東区下谷2-4-7','東京都','台東区','https://www.instagram.com/reel/DJ1NSdvvEJz/','img/stamps/f332.webp'),
('f333','上野ステーションホステル オリエンタル2','上野ステーションホステル オリエンタル2','kanto',35.709705,139.775116,300,true,array['saucolle']::text[],'addr','東京都台東区上野6-9-7','東京都','台東区','https://www.instagram.com/reel/DG-YygLPUrB/','img/stamps/f333.webp'),
('f334','ザ・センチュリオンサウナ レスト＆ステイ 江戸東京','ザ・センチュリオンサウナ レスト＆ステイ 江戸東京','kanto',35.709976,139.77507,300,true,array['saucolle']::text[],'addr','東京都台東区上野6-9-9','東京都','台東区','https://www.instagram.com/reel/DgXV3koBm4Y/','img/stamps/f334.webp'),
('f335','白水湯','白水湯','kanto',35.72089,139.786697,300,true,array['saucolle']::text[],'addr','東京都台東区入谷1-21-12','東京都','台東区','https://www.instagram.com/reel/DcGKlTCPNRs/','img/stamps/f335.webp'),
('f336','蒲田温泉','蒲田温泉','kanto',35.556042,139.718079,300,true,array['saucolle']::text[],'addr','東京都大田区蒲田本町2-23-2','東京都','大田区','https://www.instagram.com/reel/DcLldVwP7XM/','img/stamps/f336.webp'),
('f337','トーセイホテル ココネ築地銀座プレミア','トーセイホテル ココネ築地銀座プレミア','kanto',35.663944,139.771271,300,true,array['saucolle']::text[],'addr','東京都中央区築地6丁目23-8','東京都','中央区','https://www.instagram.com/reel/Dgb3pf2hitJ/','img/stamps/f337.webp'),
('f338','サウナメッツァ大井町トラックス','サウナメッツァ大井町トラックス','kanto',35.607758,139.734619,300,true,array['saucolle']::text[],'addr','東京都品川区広町2丁目1番3号','東京都','品川区','https://www.instagram.com/reel/DcQEZv8yB2j/','img/stamps/f338.webp'),
('f339','東京ドーム天然温泉 Spa LaQua','東京ドーム天然温泉 Spa LaQua','kanto',35.705814,139.753983,300,true,array['saucolle']::text[],'addr','東京都文京区春日1-1-1','東京都','文京区','https://www.instagram.com/reel/DNfdWCWPtdy/','img/stamps/f339.webp'),
('f340','Sauna Lounge Rentola','Sauna Lounge Rentola','kanto',35.705814,139.753983,300,true,array['saucolle']::text[],'addr','東京都文京区春日1-1-1','東京都','文京区','https://www.instagram.com/reel/DF2Jcv_vFa0/','img/stamps/f340.webp'),
('f341','巣鴨湯','巣鴨湯','kanto',35.738403,139.730011,300,true,array['saucolle']::text[],'addr','東京都豊島区巣鴨4-13-9','東京都','豊島区','https://www.instagram.com/reel/DVQEekND96m/','img/stamps/f341.webp'),
('f342','タイムズ スパ・レスタ','タイムズ スパ・レスタ','kanto',35.729107,139.717407,300,true,array['saucolle']::text[],'addr','東京都豊島区東池袋4-25-9','東京都','豊島区','https://www.instagram.com/reel/DKMtD1IP5dp/','img/stamps/f342.webp'),
('f343','PRIVATE SAUNA maa&GROCERY','PRIVATE SAUNA maa&GROCERY','kanto',35.754662,139.737823,300,true,array['saucolle']::text[],'addr','東京都北区王子1丁目17-1','東京都','北区','https://www.instagram.com/reel/DRWpNGTj_BU/','img/stamps/f343.webp'),
('f344','黄金湯','黄金湯','kanto',35.702477,139.815292,300,true,array['saucolle']::text[],'addr','東京都墨田区太平4-14-6','東京都','墨田区','https://www.instagram.com/reel/DMplHyovSg9/','img/stamps/f344.webp'),
('f345','門仲SAUNAS LO','門仲SAUNAS LO','kanto',35.672112,139.80159,300,true,array['saucolle']::text[],'addr','東京都江東区富岡2-6-12','東京都','江東区','https://www.instagram.com/reel/Ddaa4Rqhl_t/','img/stamps/f345.webp'),
('f346','高輪SAUNAS','高輪SAUNAS','kanto',35.635559,139.739594,300,true,array['saucolle']::text[],'addr','東京都港区高輪2-21-1','東京都','港区','https://www.instagram.com/reel/Df1HRPLptVX/','img/stamps/f346.webp'),
('f347','プライベートサウナ 玄柳','プライベートサウナ 玄柳','kanto',35.661339,139.7547,300,true,array['saucolle']::text[],'addr','東京都港区新橋6丁目11-9','東京都','港区','https://www.instagram.com/reel/DCi_Er-vVUx/','img/stamps/f347.webp'),
('f348','スゴイサウナ赤坂店','スゴイサウナ赤坂店','kanto',35.675514,139.735245,300,true,array['saucolle']::text[],'addr','東京都港区赤坂4-2-12','東京都','港区','https://www.instagram.com/reel/DH78GHXvwiR/','img/stamps/f348.webp'),
('f349','スゴイサウナ東麻布店','スゴイサウナ東麻布店','kanto',35.65675,139.738525,300,true,array['saucolle']::text[],'addr','東京都港区東麻布3-6-11','東京都','港区','https://www.instagram.com/reel/DBBkwNySVLx/','img/stamps/f349.webp'),
('f350','Olu sauna','Olu sauna','kanto',35.657318,139.737396,300,true,array['saucolle']::text[],'addr','東京都港区東麻布3丁目4-17','東京都','港区','https://www.instagram.com/reel/DdvqeuiA986/','img/stamps/f350.webp'),
('f351','オリンピックイン麻布','オリンピックイン麻布','kanto',35.651279,139.737045,300,true,array['saucolle']::text[],'addr','東京都港区南麻布1-7-37','東京都','港区','https://www.instagram.com/reel/DbKta_VPKBD/','img/stamps/f351.webp'),
('f352','サウナ道場','サウナ道場','kanto',35.660583,139.698257,300,true,array['saucolle']::text[],'addr','東京都渋谷区宇田川町29-4','東京都','渋谷区','https://www.instagram.com/reel/DbnQTuYvhLy/','img/stamps/f352.webp'),
('f353','BAR SAUNA','BAR SAUNA','kanto',35.65168,139.702271,300,true,array['saucolle']::text[],'addr','東京都渋谷区猿楽町7-1','東京都','渋谷区','https://www.instagram.com/reel/DVIt9YED963/','img/stamps/f353.webp'),
('f354','会員制サウナ禅','会員制サウナ禅','kanto',35.649521,139.707504,300,true,array['saucolle']::text[],'addr','東京都渋谷区恵比寿西2-8-11','東京都','渋谷区','https://www.instagram.com/reel/DNSmg58Pe0h/','img/stamps/f354.webp'),
('f355','ジングウマエサウナ','ジングウマエサウナ','kanto',35.674118,139.705795,300,true,array['saucolle']::text[],'addr','東京都渋谷区千駄ヶ谷3-53-3','東京都','渋谷区','https://www.instagram.com/reel/DCbCfksv_8s/','img/stamps/f355.webp'),
('f356','サウナイン東京北参道','サウナイン東京北参道','kanto',35.68198,139.706665,300,true,array['saucolle']::text[],'addr','東京都渋谷区千駄ヶ谷5丁目6-14','東京都','渋谷区','https://www.instagram.com/reel/DOnkpHMj9AY/','img/stamps/f356.webp'),
('f357','改良湯','改良湯','kanto',35.65316,139.709366,300,true,array['saucolle']::text[],'addr','東京都渋谷区東2-19-9','東京都','渋谷区','https://www.instagram.com/reel/DQ_1VC6jyuT/','img/stamps/f357.webp'),
('f358','渋谷文化進化','渋谷文化進化','kanto',35.657295,139.696167,300,true,array['saucolle']::text[],'addr','東京都渋谷区道玄坂1丁目19-14','東京都','渋谷区','https://www.instagram.com/reel/DITLu0xvdFt/','img/stamps/f358.webp'),
('f359','RAKU SPA Station武蔵小金井','RAKU SPA Station武蔵小金井','kanto',35.701065,139.507294,300,true,array['saucolle']::text[],'addr','東京都小金井市本町2-1-11','東京都','小金井市','https://www.instagram.com/reel/DR_yBgMDyHG/','img/stamps/f359.webp'),
('f360','馬場サウナ＆ワークカフェ','馬場サウナ＆ワークカフェ','kanto',35.711655,139.709869,300,true,array['saucolle']::text[],'addr','東京都新宿区高田馬場2-1-1','東京都','新宿区','https://www.instagram.com/reel/DMFDVofvDx1/','img/stamps/f360.webp'),
('f361','黄金湯 新宿店','黄金湯 新宿店','kanto',35.699963,139.71019,300,true,array['saucolle']::text[],'addr','東京都新宿区新宿7-22-11','東京都','新宿区','https://www.instagram.com/reel/DafGE3FSsYw/','img/stamps/f361.webp'),
('f362','etoe','etoe','kanto',35.702049,139.698044,300,true,array['saucolle']::text[],'addr','東京都新宿区百人町2-20-24','東京都','新宿区','https://www.instagram.com/reel/DKjuca_Pv-4/','img/stamps/f362.webp'),
('f363','リセットラボラトリー三軒茶屋','リセットラボラトリー三軒茶屋','kanto',35.645012,139.673584,300,true,array['saucolle']::text[],'addr','東京都世田谷区太子堂2丁目12-1','東京都','世田谷区','https://www.instagram.com/reel/DPyMs64j1N5/','img/stamps/f363.webp'),
('f364','FIRST THE SAUNA','FIRST THE SAUNA','kanto',35.696655,139.761047,300,true,array['saucolle']::text[],'addr','東京都千代田区神田小川町3-20-10','東京都','千代田区','https://www.instagram.com/reel/DaFg1eyPEVU/','img/stamps/f364.webp'),
('f365','RAKU SPA 1010 神田','RAKU SPA 1010 神田','kanto',35.698174,139.768005,300,true,array['saucolle']::text[],'addr','東京都千代田区神田淡路町2丁目9-9','東京都','千代田区','https://www.instagram.com/reel/Dei1zWWgoB5/','img/stamps/f365.webp'),
('f366','おふろの王様 多摩百草店','おふろの王様 多摩百草店','kanto',35.644588,139.421692,300,true,array['saucolle']::text[],'addr','東京都多摩市和田1352-1','東京都','多摩市','https://www.instagram.com/reel/DgXDv-WOsix/','img/stamps/f366.webp'),
('f367','三ノ輪 改栄湯','三ノ輪 改栄湯','kanto',35.729908,139.794266,300,true,array['saucolle']::text[],'addr','東京都台東区三ノ輪2-10-15','東京都','台東区','https://www.instagram.com/reel/DDjGw1vPuhL/','img/stamps/f367.webp'),
('f368','HUBHUB御徒町','HUBHUB御徒町','kanto',35.704872,139.77417,300,true,array['saucolle']::text[],'addr','東京都台東区上野5丁目10-6','東京都','台東区','https://www.instagram.com/reel/DQq48ySkpOH/','img/stamps/f368.webp'),
('f369','浅草橋サウナSANCTY','浅草橋サウナSANCTY','kanto',35.696964,139.786255,300,true,array['saucolle']::text[],'addr','東京都台東区柳橋1-13-4','東京都','台東区','https://www.instagram.com/reel/DNIQgV8v9Fn/','img/stamps/f369.webp'),
('f370','松本湯','松本湯','kanto',35.711044,139.689499,300,true,array['saucolle']::text[],'addr','東京都中野区東中野5-29-12','東京都','中野区','https://www.instagram.com/reel/DHQThSbvdF_/','img/stamps/f370.webp'),
('f371','やなぎ湯','やなぎ湯','kanto',35.764977,139.731094,300,true,array['saucolle']::text[],'addr','東京都北区東十条3-5-15','東京都','北区','https://www.instagram.com/reel/DdNkU5qvsEo/','img/stamps/f371.webp'),
('f372','新生湯','新生湯','kanto',35.602798,139.705536,300,true,array['saucolle']::text[],'addr','東京都品川区旗の台4-5-18','東京都','品川区','https://www.instagram.com/reel/DbPu90bvOLW/','img/stamps/f372.webp'),
('f373','西品川温泉 宮城湯','西品川温泉 宮城湯','kanto',35.611477,139.726059,300,true,array['saucolle']::text[],'addr','東京都品川区西品川2-18-11','東京都','品川区','https://www.instagram.com/reel/DdGjQ1ap3D_/','img/stamps/f373.webp'),
('f374','おふろの王様 大井町店','おふろの王様 大井町店','kanto',35.606041,139.734039,300,true,array['saucolle']::text[],'addr','東京都品川区大井1-50-5','東京都','品川区','https://www.instagram.com/reel/DgKVs7AMMgu/','img/stamps/f374.webp'),
('f375','RAKU SPA Station 府中','RAKU SPA Station 府中','kanto',35.671482,139.478882,300,true,array['saucolle']::text[],'addr','東京都府中市宮西町1-5-1','東京都','府中市','https://www.instagram.com/reel/DSmXMETD03h/','img/stamps/f375.webp'),
('f376','サウナ&カプセル サンフラワー巣鴨','サウナ&カプセル サンフラワー巣鴨','kanto',35.734009,139.739334,300,true,array['saucolle']::text[],'addr','東京都豊島区巣鴨2-5-4','東京都','豊島区','https://www.instagram.com/reel/DTht4pojytZ/','img/stamps/f376.webp'),
('f377','リアルサウナ錦糸町','リアルサウナ錦糸町','kanto',35.698376,139.812012,300,true,array['saucolle']::text[],'addr','東京都墨田区錦糸2-6-3','東京都','墨田区','https://www.instagram.com/reel/DcfhQUiTWNZ/','img/stamps/f377.webp'),
('f378','GALERA SAUNA TACHIKAWA','GALERA SAUNA TACHIKAWA','kanto',35.699383,139.416183,300,true,array['saucolle']::text[],'addr','東京都立川市曙町2丁目16-1','東京都','立川市','https://www.instagram.com/reel/DJBOvbaPLn4/','img/stamps/f378.webp'),
('f379','辰巳湯','辰巳湯','kanto',35.740566,139.65686,300,true,array['saucolle']::text[],'addr','東京都練馬区桜台4-42-2','東京都','練馬区','https://www.instagram.com/reel/DLbnc6gPVN3/','img/stamps/f379.webp'),
('f380','天然温泉 えびすの湯','天然温泉 えびすの湯','chushikoku',34.03751,134.575241,300,true,array['saucolle']::text[],'addr','徳島県徳島市論田町新開66-96','徳島県','徳島市','https://www.instagram.com/reel/DdkvRqoTIo4/','img/stamps/f380.webp'),
('f381','海のサウナ NARUTO','海のサウナ NARUTO','chushikoku',34.217056,134.629395,300,true,array['saucolle']::text[],'addr','徳島県鳴門市鳴門町土佐泊浦大毛16-279','徳島県','鳴門市','https://www.instagram.com/p/DLpAeCbvdsq/','img/stamps/f381.webp'),
('f382','WALLOWS','WALLOWS','kanto',36.766468,139.872375,300,true,array['saucolle']::text[],'addr','栃木県塩谷郡塩谷町田所1740-19','栃木県','塩谷町','https://www.instagram.com/reel/DRZEvIgj7wF/','img/stamps/f382.webp'),
('f383','那須ユートピア','那須ユートピア','kanto',36.984153,140.207456,300,true,array['saucolle']::text[],'checked','栃木県那須郡那須町蓑沢563-4','栃木県','那須町','https://www.instagram.com/reel/DRoweuLEhKx/','img/stamps/f383.webp'),
('f384','野岩サウナ','野岩サウナ','kanto',36.989023,139.697798,300,true,array['saucolle']::text[],'checked','栃木県日光市中三依796','栃木県','日光市','https://www.instagram.com/reel/DO8Kt6bj6Pj/','img/stamps/f384.webp'),
('f385','NASU SATOYAMA FIELD','NASU SATOYAMA FIELD','kanto',36.812191,140.116596,300,true,array['saucolle']::text[],'checked','栃木県大田原市湯津上2914-2','栃木県','大田原市','https://www.instagram.com/reel/DWs6PtTj45X/','img/stamps/f385.webp'),
('f386','別邸四季','別邸四季','kanto',37.027761,140.032107,300,true,array['saucolle']::text[],'checked','栃木県那須郡那須町高久甲字上ノ台5731-8','栃木県','那須町','https://www.instagram.com/reel/DW8nsORDz0f/','img/stamps/f386.webp'),
('f387','COCO VILLA 那須高原','COCO VILLA 那須高原','kanto',37.062888,140.041392,300,true,array['saucolle']::text[],'checked','栃木県那須郡那須町高久丙玉取平1148-601','栃木県','那須町','https://www.instagram.com/reel/DdiRkCrPgoD/','img/stamps/f387.webp'),
('f388','COCO VILLA 那須白河温泉','COCO VILLA 那須白河温泉','kanto',37.065304,140.1185,300,true,array['saucolle']::text[],'addr','栃木県那須郡那須町大字豊原乙1-1855','栃木県','那須町','https://www.instagram.com/reel/DW6ULsCD6_I/','img/stamps/f388.webp'),
('f389','那須別邸 回','那須別邸 回','kanto',37.094315,140.007431,300,true,array['saucolle']::text[],'addr','栃木県那須郡那須町湯本206','栃木県','那須町','https://www.instagram.com/reel/DJ86pY_vPyn/','img/stamps/f389.webp'),
('f390','Earthboat Nasu','Earthboat Nasu','kanto',37.085503,139.986862,300,true,array['saucolle']::text[],'addr','栃木県那須郡那須町湯本213-989','栃木県','那須町','https://www.instagram.com/reel/DSR3vhej8Yg/','img/stamps/f390.webp'),
('f391','益子館 里山リゾートホテル','益子館 里山リゾートホテル','kanto',36.450031,140.103546,300,true,array['saucolle']::text[],'addr','栃木県芳賀郡益子町大字益子243-3','栃木県','益子町','https://www.instagram.com/reel/DdJWm0evkHs/','img/stamps/f391.webp'),
('f392','アウマクアヒュッテ','アウマクアヒュッテ','kanto',36.59117,140.180788,300,true,array['saucolle']::text[],'checked','栃木県芳賀郡茂木町竹原268','栃木県','茂木町','https://www.instagram.com/reel/Dfjsh9UvVjK/','img/stamps/f392.webp'),
('f393','橿原ぽかぽか温泉','橿原ぽかぽか温泉','kinki',34.502121,135.761826,300,true,array['saucolle']::text[],'addr','奈良県橿原市新堂町210番地1','奈良県','橿原市','https://www.instagram.com/reel/DPQSgabD4n5/','img/stamps/f393.webp'),
('f394','ホテル パサディナ 富山','ホテル パサディナ 富山','chubu',36.653076,137.210617,300,true,array['saucolle']::text[],'addr','富山県富山市黒崎84-1','富山県','富山市','https://www.instagram.com/reel/DLj-CP6PXO6/','img/stamps/f394.webp'),
('f395','i3U7 IMMERSIVE SAUNA','i3U7 IMMERSIVE SAUNA','chubu',36.699665,137.214127,300,true,array['saucolle']::text[],'addr','富山県富山市桜町1-4-10','富山県','富山市','https://www.instagram.com/reel/DMZ8DwfP7wx/','img/stamps/f395.webp'),
('f396','風の森','風の森','chubu',36.690117,136.878525,300,true,array['saucolle']::text[],'checked','富山県小矢部市西中野1086-1','富山県','小矢部市','https://www.instagram.com/reel/DYHdqSyPQF0/','img/stamps/f396.webp'),
('f397','土肥邸 moyamoya','土肥邸 moyamoya','chubu',36.660412,137.349884,300,true,array['saucolle']::text[],'addr','富山県中新川郡立山町日中上野98-1','富山県','立山町','https://www.instagram.com/reel/DgFUIlFPwNW/','img/stamps/f397.webp'),
('f398','薪ストーブ&木工 木ん家','薪ストーブ&木工 木ん家','kyushu',33.333854,130.798577,300,true,array['saucolle']::text[],'checked','福岡県うきは市浮羽町浮羽東隈上1-1','福岡県','うきは市','https://www.instagram.com/reel/DVfzcCyj8G2/','img/stamps/f398.webp'),
('f399','SUN EFFECT','SUN EFFECT','kyushu',33.76701,130.470779,300,true,array['saucolle']::text[],'addr','福岡県福津市西福間3丁目48-1','福岡県','福津市','https://www.instagram.com/p/DOS-qj0DzFr/','img/stamps/f399.webp'),
('f400','KAMSA SAUNA','KAMSA SAUNA','kyushu',33.862705,130.750275,300,true,array['saucolle']::text[],'addr','福岡県北九州市八幡西区萩原2-1-15','福岡県','北九州市八幡西区','https://www.instagram.com/reel/DVnkIhjj8KB/','img/stamps/f400.webp'),
('f401','Hide Way sunset camp','Hide Way sunset camp','kyushu',33.510639,130.102371,300,true,array['saucolle']::text[],'addr','福岡県糸島市二丈福井2765','福岡県','糸島市','https://www.instagram.com/reel/DJEJYkJv5W6/','img/stamps/f401.webp'),
('f402','U','U','kyushu',33.563744,130.542694,300,true,array['saucolle']::text[],'addr','福岡県糟屋郡宇美町障子岳6-8-4','福岡県','宇美町','https://www.instagram.com/reel/DJLjrbIvb-w/','img/stamps/f402.webp'),
('f403','SAUNA SAKURADO','SAUNA SAKURADO','kyushu',33.597378,130.407196,300,true,array['saucolle']::text[],'addr','福岡県福岡市博多区綱場町9-5','福岡県','福岡市博多区','https://www.instagram.com/reel/DShDq_6D41N/','img/stamps/f403.webp'),
('f404','十二ホテル福岡','十二ホテル福岡','kyushu',33.591412,130.457855,300,true,array['saucolle']::text[],'addr','福岡県福岡市博多区東平尾1-16-25','福岡県','福岡市博多区','https://www.instagram.com/reel/DQ82TQID6X7/','img/stamps/f404.webp'),
('f405','cozy sauna lab','cozy sauna lab','tohoku',36.985355,140.90152,300,true,array['saucolle']::text[],'addr','福島県いわき市鹿島町船戸沼田11','福島県','いわき市','https://www.instagram.com/reel/DKy-PoWvfex/','img/stamps/f405.webp'),
('f406','OUSE Camp&Sauna TUULI','OUSE Camp&Sauna TUULI','tohoku',37.39066,140.237094,300,true,array['saucolle']::text[],'checked','福島県郡山市逢瀬町多田野岩色19番','福島県','郡山市','https://www.instagram.com/reel/DPWA9rlD6ER/','img/stamps/f406.webp'),
('f407','はなわ湯岐温泉 湯遊ランドはなわ','はなわ湯岐温泉 湯遊ランドはなわ','tohoku',36.890488,140.482679,300,true,array['saucolle']::text[],'checked','福島県東白川郡塙町湯岐立石21','福島県','塙町','https://www.instagram.com/reel/DeYTzXoJJun/','img/stamps/f407.webp'),
('f408','サウナ発達','サウナ発達','tohoku',37.644379,140.958237,300,true,array['saucolle']::text[],'addr','福島県南相馬市原町区本町3-3-21','福島県','南相馬市','https://www.instagram.com/reel/DVs1x2rSQ8J/','img/stamps/f408.webp'),
('f409','シーサイドホテル舞子ビラ神戸','シーサイドホテル舞子ビラ神戸','kinki',34.631756,135.037964,300,true,array['saucolle']::text[],'addr','兵庫県神戸市垂水区東舞子町18-11','兵庫県','神戸市垂水区','https://www.instagram.com/reel/DPlZHgfD6dF/','img/stamps/f409.webp'),
('f410','ネスタリゾート神戸 十界の湯','ネスタリゾート神戸 十界の湯','kinki',34.81295,135.041443,300,true,array['saucolle']::text[],'addr','兵庫県三木市細川町垂穂894-60','兵庫県','三木市','https://www.instagram.com/reel/DcQRhQ1vBJm/','img/stamps/f410.webp'),
('f411','ジェームス山天然温泉 月の湯舟','ジェームス山天然温泉 月の湯舟','kinki',34.646236,135.072067,300,true,array['saucolle']::text[],'addr','兵庫県神戸市垂水区青山台7丁目4番46号','兵庫県','神戸市垂水区','https://www.instagram.com/reel/DdIc9fVz4FF/','img/stamps/f411.webp'),
('f412','鳴尾浜温泉 熊野の郷','鳴尾浜温泉 熊野の郷','kinki',34.703693,135.363754,300,true,array['saucolle']::text[],'addr','兵庫県西宮市鳴尾浜1丁目1-3','兵庫県','西宮市','https://www.instagram.com/reel/Dey04aZgZP0/','img/stamps/f412.webp'),
('f413','Ground Rock Castle','Ground Rock Castle','kinki',35.092441,135.032698,300,true,array['saucolle']::text[],'checked','兵庫県丹波市山南町金屋1023-1','兵庫県','丹波市','https://www.instagram.com/reel/DS8yVW5D428/','img/stamps/f413.webp'),
('f414','イザナギサウナ','イザナギサウナ','kinki',34.238132,134.713318,300,true,array['saucolle']::text[],'addr','兵庫県南あわじ市阿万塩屋町2660-10','兵庫県','南あわじ市','https://www.instagram.com/reel/DZXA4KUPma1/','img/stamps/f414.webp'),
('f415','ワーホビー淡路島','ワーホビー淡路島','kinki',34.201895,134.797762,300,true,array['saucolle']::text[],'checked','兵庫県南あわじ市灘円実24','兵庫県','南あわじ市','https://www.instagram.com/reel/DI-vba9vQMt/','img/stamps/f415.webp'),
('f416','湯村温泉 朝野家','湯村温泉 朝野家','kinki',35.555318,134.489102,300,true,array['saucolle']::text[],'checked','兵庫県美方郡新温泉町湯1269','兵庫県','新温泉町','https://www.instagram.com/reel/Da-OvCtP7F6/','img/stamps/f416.webp'),
('f417','あかねの湯 姫路南店','あかねの湯 姫路南店','kinki',34.790379,134.686478,300,true,array['saucolle']::text[],'addr','兵庫県姫路市飾磨区中島2721','兵庫県','姫路市','https://www.instagram.com/reel/DdqtjFjJPsZ/','img/stamps/f417.webp'),
('f418','きのさきの宿 緑風閣','きのさきの宿 緑風閣','kinki',35.625793,134.812225,300,true,array['saucolle']::text[],'addr','兵庫県豊岡市城崎町湯島174','兵庫県','豊岡市','https://www.instagram.com/reel/DKEXWP0vkPJ/','img/stamps/f418.webp'),
('f419','城崎温泉 泉翠','城崎温泉 泉翠','kinki',35.627155,134.811615,300,true,array['saucolle']::text[],'addr','兵庫県豊岡市城崎町湯島753','兵庫県','豊岡市','https://www.instagram.com/reel/Da2RvxCP9UW/','img/stamps/f419.webp'),
('f420','明石大蔵海岸 龍の湯','明石大蔵海岸 龍の湯','kinki',34.643356,135.014389,300,true,array['saucolle']::text[],'addr','兵庫県明石市大蔵海岸通1-2-2','兵庫県','明石市','https://www.instagram.com/reel/DgXTAj5Bd6Y/','img/stamps/f420.webp'),
('f421','SAUNA Otaru arch','SAUNA Otaru arch','hokkaido',43.157753,141.044296,300,true,array['saucolle']::text[],'addr','北海道小樽市新光5-12-25','北海道','小樽市','https://www.instagram.com/reel/DLHvZgFv8Op/','img/stamps/f421.webp'),
('f422','天然温泉 やよい乃湯','天然温泉 やよい乃湯','hokkaido',42.921528,143.162216,300,true,array['saucolle']::text[],'addr','北海道帯広市西18条南2-5-32','北海道','帯広市','https://www.instagram.com/reel/DbF8lTavazS/','img/stamps/f422.webp'),
('f423','OMO7旭川 by 星野リゾート','OMO7旭川 by 星野リゾート','hokkaido',43.770138,142.364138,300,true,array['saucolle']::text[],'checked','北海道旭川市6条通9丁目','北海道','旭川市','https://www.instagram.com/reel/DX_kVbKyN3e/','img/stamps/f423.webp'),
('f424','旭川高砂台 万葉の湯','旭川高砂台 万葉の湯','hokkaido',43.76923,142.310898,300,true,array['saucolle']::text[],'addr','北海道旭川市高砂台1-1-52','北海道','旭川市','https://www.instagram.com/reel/DY86s3DPA9A/','img/stamps/f424.webp'),
('f425','ニセコノーザンリゾート・アンヌプリ','ニセコノーザンリゾート・アンヌプリ','hokkaido',42.850288,140.644362,300,true,array['saucolle']::text[],'checked','北海道虻田郡ニセコ町字ニセコ480-1','北海道','ニセコ町','https://www.instagram.com/reel/Dd1B1dkpTaO/','img/stamps/f425.webp'),
('f426','暖雪 札幌','暖雪 札幌','hokkaido',43.054703,141.360153,300,true,array['saucolle']::text[],'addr','北海道札幌市中央区南6条東2丁目1-1','北海道','札幌市中央区','https://www.instagram.com/reel/DXshMHZj1c0/','img/stamps/f426.webp'),
('f427','HOTEL POTMUM','HOTEL POTMUM','hokkaido',43.057667,141.369888,300,true,array['saucolle']::text[],'addr','北海道札幌市白石区菊水1条1丁目3-17','北海道','札幌市白石区','https://www.instagram.com/reel/DL9jRlkPGdL/','img/stamps/f427.webp'),
('f428','楽々温泉','楽々温泉','hokkaido',42.35119,141.026721,300,true,array['saucolle']::text[],'checked','北海道室蘭市宮の森4丁目22-17','北海道','室蘭市','https://www.instagram.com/reel/DWLo4BrD1Zd/','img/stamps/f428.webp'),
('f429','レンブラントリゾート知床','レンブラントリゾート知床','hokkaido',44.070376,144.99355,300,true,array['saucolle']::text[],'checked','北海道斜里郡斜里町ウトロ東3','北海道','斜里町','https://www.instagram.com/reel/DYbePttvaVC/','img/stamps/f429.webp'),
('f430','湯元 花の湯','湯元 花の湯','hokkaido',41.840313,140.732941,300,true,array['saucolle']::text[],'addr','北海道函館市桔梗町418-414','北海道','函館市','https://www.instagram.com/reel/DK-gXSkTqIT/','img/stamps/f430.webp'),
('f431','OMO5函館 by 星野リゾート','OMO5函館 by 星野リゾート','hokkaido',41.774197,140.730026,300,true,array['saucolle']::text[],'addr','北海道函館市若松町24番地1','北海道','函館市','https://www.instagram.com/reel/Dcu-CZshnr9/','img/stamps/f431.webp'),
('f432','里の森 天然温泉森のゆ','里の森 天然温泉森のゆ','hokkaido',43.016525,141.491653,300,true,array['saucolle']::text[],'addr','北海道北広島市西の里511-1','北海道','北広島市','https://www.instagram.com/reel/DaCmsZ0vMpq/','img/stamps/f432.webp'),
('f433','リゾナーレトマム','リゾナーレトマム','hokkaido',43.066994,142.633957,300,true,array['saucolle']::text[],'checked','北海道勇払郡占冠村中トマム','北海道','占冠村','https://www.instagram.com/reel/Dd8iXMkJCbY/','img/stamps/f433.webp'),
('f434','界 松本','界 松本','chubu',36.261391,137.988342,300,true,array['campaign']::text[],'addr','長野県松本市浅間温泉1-31-1','長野県','松本市',null,'img/stamps/f434.webp'),
('f435','BEB5沖縄瀬良垣 by 星野リゾート','BEB5沖縄瀬良垣 by 星野リゾート','okinawa',26.503108,127.862368,300,true,array['campaign']::text[],'checked','沖縄県国頭郡恩納村瀬良垣1860-4','沖縄県','恩納村',null,'img/stamps/f435.webp')
on conflict (id) do update set name=excluded.name, short=excluded.short, region=excluded.region, lat=excluded.lat, lng=excluded.lng,
  radius_m=excluded.radius_m, active=excluded.active, source=excluded.source, geo=excluded.geo, addr=excluded.addr,
  pref=excluded.pref, city=excluded.city, ig_url=excluded.ig_url, stamp=excluded.stamp
  where public.facilities.updated_at is null;
