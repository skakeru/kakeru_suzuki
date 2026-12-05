-- キャンペーンの設定をDBで持ち、スタンプラリー設定ページ（admin.html）で編集する。SQL Editor で1回実行（何度実行してもよい）
-- 先に 2026-12-05-prize-entries.sql が入っていること
-- ============ キャンペーンの設定（スタンプラリー設定ページ admin.html で編集） ============
-- 2026-12-05 から、キャンペーンの正本はこのDB。campaigns.json はサーバーにつながらないとき（お試し版）の予備。
-- 画面に出す項目（補足・主催・説明・押印ラベル・カード枠数・特典の注記・バナー）は config（jsonb）にまとめる。
alter table public.campaigns add column if not exists config    jsonb not null default '{}'::jsonb;
alter table public.campaigns add column if not exists published boolean not null default true;   -- false：下書き（アプリに出さない）
alter table public.campaigns add column if not exists sort      integer not null default 0;
alter table public.campaigns add column if not exists updated_at timestamptz;

-- アプリが読むキャンペーン一覧（campaigns.json と同じ形）。p_all=true は運営だけ（下書きも含める）
create or replace function public.campaign_list(p_all boolean default false)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select coalesce(jsonb_agg(
    c.config
    || jsonb_build_object(
      'id', c.id, 'name', c.name,
      'start', to_char(c.starts_at at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'end',   to_char(c.ends_at   at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"'),
      'checkin', case when c.require_gps then 'qr+gps' else 'qr' end,
      'radius', c.radius_m,
      'apply', c.apply_open,
      'applyUntil', case when c.apply_until is null then null else to_char(c.apply_until at time zone 'Asia/Tokyo', 'YYYY-MM-DD"T"HH24:MI:SS"+09:00"') end,
      'published', c.published, 'sort', c.sort,
      'facilities', case when c.facilities_all then to_jsonb('all'::text)
                    else coalesce((select jsonb_agg(cf.facility_id order by cf.facility_id) from campaign_facilities cf where cf.campaign_id = c.id), '[]'::jsonb) end,
      'tiers', coalesce((select jsonb_agg(jsonb_strip_nulls(jsonb_build_object('n', t.n, 'label', t.label, 'kind', t.kind, 'winners', t.winners)) order by t.n)
                         from campaign_tiers t where t.campaign_id = c.id), '[]'::jsonb)
    ) order by c.sort, c.starts_at), '[]'::jsonb)
  from campaigns c
  where c.published or (p_all and public.is_admin())
$$;
revoke all on function public.campaign_list(boolean) from public;
grant execute on function public.campaign_list(boolean) to anon, authenticated;

-- 運営：キャンペーンを作る・直す。p は campaign_list() と同じ形
create or replace function public.admin_save_campaign(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id   text := trim(p->>'id');
  v_fac  jsonb := p->'facilities';
  v_tier jsonb;
  v_ns   integer[];
  v_bad  integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if v_id is null or v_id !~ '^[a-z0-9][a-z0-9-]{1,60}$' then return jsonb_build_object('ok', false, 'code', 'bad_id'); end if;
  if coalesce(trim(p->>'name'), '') = '' then return jsonb_build_object('ok', false, 'code', 'need_name'); end if;
  if (p->>'start') is null or (p->>'end') is null or (p->>'end')::timestamptz <= (p->>'start')::timestamptz then
    return jsonb_build_object('ok', false, 'code', 'bad_period');
  end if;
  select array_agg((t->>'n')::integer) into v_ns from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t;
  if exists (select 1 from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) t
             where coalesce((t->>'n')::integer, 0) < 1 or coalesce(trim(t->>'label'), '') = '' or (t->>'kind') not in ('handout','gift','lottery'))
     or (select count(*) from unnest(v_ns)) <> (select count(distinct x) from unnest(v_ns) x) then
    return jsonb_build_object('ok', false, 'code', 'bad_tiers');
  end if;
  -- 応募がある特典は消せない
  select min(e.tier_n) into v_bad from prize_entries e where e.campaign_id = v_id and not (e.tier_n = any(coalesce(v_ns, '{}')));
  if v_bad is not null then return jsonb_build_object('ok', false, 'code', 'tier_has_entries', 'n', v_bad); end if;

  insert into campaigns (id, name, starts_at, ends_at, require_qr, require_gps, radius_m, facilities_all, apply_open, apply_until, config, published, sort, updated_at)
  values (v_id, trim(p->>'name'), (p->>'start')::timestamptz, (p->>'end')::timestamptz, true,
          coalesce(p->>'checkin', 'qr+gps') like '%gps%', greatest(100, coalesce((p->>'radius')::integer, 1000)),
          jsonb_typeof(v_fac) = 'string', coalesce((p->>'apply')::boolean, true), nullif(p->>'applyUntil', '')::timestamptz,
          p - array['id','name','start','end','checkin','radius','apply','applyUntil','facilities','tiers','published','sort'],
          coalesce((p->>'published')::boolean, true), coalesce((p->>'sort')::integer, 0), now())
  on conflict (id) do update set name = excluded.name, starts_at = excluded.starts_at, ends_at = excluded.ends_at,
    require_gps = excluded.require_gps, radius_m = excluded.radius_m, facilities_all = excluded.facilities_all,
    apply_open = excluded.apply_open, apply_until = excluded.apply_until, config = excluded.config,
    published = excluded.published, sort = excluded.sort, updated_at = now();

  -- 対象施設（"all" ならすべて）
  delete from campaign_facilities where campaign_id = v_id;
  if jsonb_typeof(v_fac) = 'array' then
    insert into campaign_facilities (campaign_id, facility_id)
    select distinct v_id, f from jsonb_array_elements_text(v_fac) f where exists (select 1 from facilities where id = f);
    -- QRの鍵がない施設には作る
    insert into facility_keys (facility_id, qr_key)
    select cf.facility_id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8)
      from campaign_facilities cf where cf.campaign_id = v_id
    on conflict (facility_id) do nothing;
  else
    insert into facility_keys (facility_id, qr_key)
    select f.id, substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8) from facilities f
    on conflict (facility_id) do nothing;
  end if;

  -- 特典
  delete from campaign_tiers t where t.campaign_id = v_id and not (t.n = any(coalesce(v_ns, '{}')));
  for v_tier in select * from jsonb_array_elements(coalesce(p->'tiers', '[]'::jsonb)) loop
    insert into campaign_tiers (campaign_id, n, label, kind, winners)
    values (v_id, (v_tier->>'n')::integer, trim(v_tier->>'label'), v_tier->>'kind', nullif(v_tier->>'winners', '')::integer)
    on conflict (campaign_id, n) do update set label = excluded.label, kind = excluded.kind, winners = excluded.winners;
  end loop;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_id);
end;
$$;

-- 運営：キャンペーンを消す（スタンプや応募がないときだけ。あるときは下書きに戻す）
create or replace function public.admin_delete_campaign(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from stamps where campaign_id = p_id) or exists (select 1 from prize_entries where campaign_id = p_id) then
    return jsonb_build_object('ok', false, 'code', 'in_use');
  end if;
  delete from campaign_tiers where campaign_id = p_id;
  delete from campaign_facilities where campaign_id = p_id;
  delete from campaigns where id = p_id;
  return jsonb_build_object('ok', found, 'code', 'deleted');
end;
$$;

-- 運営：QR POP の印刷用に、キャンペーンの対象施設のQRの鍵を読む（qr.html）
create or replace function public.admin_qr_keys(p_campaign text)
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when not public.is_admin() then null else coalesce((
    select jsonb_object_agg(k.facility_id, k.qr_key) from facility_keys k
     where exists (select 1 from campaigns c where c.id = p_campaign
                    and (c.facilities_all or exists (select 1 from campaign_facilities cf where cf.campaign_id = c.id and cf.facility_id = k.facility_id)))
  ), '{}'::jsonb) end
$$;
revoke all on function public.admin_save_campaign(jsonb) from public;
revoke all on function public.admin_delete_campaign(text) from public;
revoke all on function public.admin_qr_keys(text) from public;
grant execute on function public.admin_save_campaign(jsonb) to authenticated;
grant execute on function public.admin_delete_campaign(text) to authenticated;
grant execute on function public.admin_qr_keys(text) to authenticated;

-- キャンペーンのバナー画像（Supabase Storage、公開バケット）。運営だけが置ける
insert into storage.buckets (id, name, public) values ('campaign-images', 'campaign-images', true) on conflict (id) do nothing;
drop policy if exists "campaign images admin insert" on storage.objects;
drop policy if exists "campaign images admin update" on storage.objects;
drop policy if exists "campaign images admin delete" on storage.objects;
create policy "campaign images admin insert" on storage.objects for insert to authenticated with check (bucket_id = 'campaign-images' and public.is_admin());
create policy "campaign images admin update" on storage.objects for update to authenticated using (bucket_id = 'campaign-images' and public.is_admin());
create policy "campaign images admin delete" on storage.objects for delete to authenticated using (bucket_id = 'campaign-images' and public.is_admin());

-- キャンペーンの画面用の項目（campaigns.json から。以後は設定ページで直す）
update public.campaigns set config = '{"nameNote": "（仮称）", "organizer": "ブレインスリープ", "summary": "ブレインスリープ「雲上整眠」のマットレス・ピローを置いているサウナをめぐるキャンペーン。集めた数に応じて特典があります。", "stampLabel": "UNJO SEIMIN", "cardSlots": 30, "tiersNote": "特典の内容と個数は調整中です（例）。応募が必要な特典は、条件の数に届くとこの画面から応募できます（LINEかGoogleでのログインと、プロフィールへのお届け先の登録が必要です）。", "banner": {"bg": "linear-gradient(160deg,#0B1E4F 0%,#23407F 55%,#6C8FD0 100%)", "ink": "#FFFFFF", "accent": "#F4D27A", "kicker": "ブレインスリープ × サウコレ！", "image": "img/kv/unjo-seimin-2027.jpg"}}'::jsonb, sort = 0, published = true where id = 'unjo-seimin-2027' and config = '{}'::jsonb;
update public.campaigns set config = '{"nameNote": "（仮掲載）", "organizer": "星野リゾート", "summary": "星野リゾートの全国9施設のサウナをめぐるキャンペーン。「サウナを旅の目的地に」。対象施設の宿泊者限定・参加無料。", "stampLabel": "HOSHINO", "cardSlots": 9, "tiersNote": "このアプリへの仮掲載です。実際のキャンペーンはLINE公式アカウントのショップカードで開催しています。特典は数に限りがあります。", "banner": {"bg": "linear-gradient(160deg,#0E3B2E 0%,#1F6B4F 55%,#8FBF8A 100%)", "ink": "#FFFFFF", "accent": "#F2E3B3", "kicker": "星野リゾート × サウコレ！", "image": "img/kv/hoshino-sauna-collection.jpg"}}'::jsonb, sort = 1, published = true where id = 'hoshino-sauna-collection' and config = '{}'::jsonb;
update public.campaigns set config = '{"nameNote": "（仮掲載）", "organizer": "JR東日本", "summary": "京浜東北線沿線の3つのサウナをめぐるキャンペーン。", "stampLabel": "KEIHIN-TOHOKU", "cardSlots": 5, "tiersNote": "このアプリへの仮掲載です（実際は2026年8月〜10月に開催）。動作確認のため、期間を12月31日までにし、品川サウナ・おふろの王様 大井町店を足しています。特典の内容は実際のキャンペーンと異なります。", "banner": {"bg": "linear-gradient(160deg,#0077B6 0%,#00A7E1 60%,#7FD8F5 100%)", "ink": "#FFFFFF", "accent": "#FFFFFF", "kicker": "JR東日本 × サウコレ！", "image": "img/kv/keihin-tohoku-sauna-collection.jpg"}}'::jsonb, sort = 2, published = true where id = 'keihin-tohoku-sauna-collection' and config = '{}'::jsonb;
