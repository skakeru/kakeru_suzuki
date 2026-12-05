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


-- スタンプ画像：facilities.json の435施設はすべて img/stamps/<ID>.webp（2026-12-05時点でDBの他の項目は facilities.json と一致を確認済み）
update public.facilities set stamp = 'img/stamps/' || id || '.webp'
 where stamp is null and id ~ '^f\d{3}$' and substring(id from 2)::integer between 1 and 435;
