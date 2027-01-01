-- チェックイン（サウコレ！のロゴのスタンプ）。表と関数を足し、ログイン時の引き継ぎ（finish_merge）に移し替えを加える。
-- 既存の記録は変えない。何度流しても同じ結果になる
begin;

-- ============ チェックイン（サウコレ！のロゴのスタンプ・2027-01-01） ============
-- まだ紹介していない施設に行った日の記録。位置は確かめず、後からでも入れられる本人の申告。
-- スタンプ・来店（stamps・visits）とは別の表に置き、施設の数・景品・1日5個の上限には一切数えない。
-- 書き込みは add_checkin()・delete_checkin() だけ
create table if not exists public.checkins (
  id          bigint generated always as identity primary key,
  user_id     uuid not null references auth.users(id) on delete cascade,
  name        text not null,
  pref        text not null default '',
  city        text not null default '',
  place_id    text,                       -- 候補の一覧（saunas-osm.json）から選んだときの番号。手入力なら null
  visit_date  date not null,
  created_at  timestamptz not null default now()
);
create unique index if not exists checkins_once on public.checkins (user_id, public.request_key(name), pref, city, visit_date);
create index if not exists checkins_user_idx on public.checkins (user_id, visit_date desc);
alter table public.checkins enable row level security;
drop policy if exists "own checkins readable" on public.checkins;
create policy "own checkins readable" on public.checkins for select using (auth.uid() = user_id);
revoke all on public.checkins from anon, authenticated;
grant select on public.checkins to authenticated;

create or replace function public.add_checkin(p_name text, p_date date, p_pref text default null, p_city text default null, p_place text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_name text := btrim(regexp_replace(coalesce(p_name, ''), '\s+', ' ', 'g'));
  v_row  checkins%rowtype;
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  if char_length(v_name) < 2 or char_length(v_name) > 60 or request_key(v_name) = '' then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if p_date is null or p_date > (now() at time zone 'Asia/Tokyo')::date or p_date < date '2000-01-01' then
    return jsonb_build_object('ok', false, 'code', 'bad_date');
  end if;
  if char_length(coalesce(p_pref, '')) > 10 or char_length(coalesce(p_city, '')) > 30 or char_length(coalesce(p_place, '')) > 30 then
    return jsonb_build_object('ok', false, 'code', 'bad_place');
  end if;
  perform pg_advisory_xact_lock(hashtext('checkin:' || v_uid::text));
  if (select count(*) from checkins where user_id = v_uid and created_at > now() - interval '1 day') >= 50 then
    return jsonb_build_object('ok', false, 'code', 'too_many');
  end if;
  insert into checkins (user_id, name, pref, city, place_id, visit_date)
    values (v_uid, v_name, btrim(coalesce(p_pref, '')), btrim(coalesce(p_city, '')), nullif(p_place, ''), p_date)
    on conflict do nothing returning * into v_row;
  if v_row.id is null then return jsonb_build_object('ok', false, 'code', 'already'); end if;
  return jsonb_build_object('ok', true, 'code', 'saved', 'id', v_row.id);
end;
$$;
revoke all on function public.add_checkin(text, date, text, text, text) from public, anon;
grant execute on function public.add_checkin(text, date, text, text, text) to authenticated;

create or replace function public.delete_checkin(p_id bigint)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from checkins where id = p_id and user_id = auth.uid();
  return jsonb_build_object('ok', found, 'code', case when found then 'deleted' else 'not_found' end);
end;
$$;
revoke all on function public.delete_checkin(bigint) from public, anon;
grant execute on function public.delete_checkin(bigint) to authenticated;

create or replace function public.finish_merge(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid  uuid := auth.uid();
  v_anon uuid;
  v_n    integer := 0;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'not_signed_in');
  end if;
  delete from merge_tokens where token = p_token and created_at > now() - interval '1 hour'
    returning anon_uid into v_anon;
  if v_anon is null then
    return jsonb_build_object('ok', false, 'code', 'bad_token');
  end if;
  if v_anon = v_uid then
    return jsonb_build_object('ok', true, 'code', 'same_user', 'moved', 0);
  end if;
  -- 移す元は匿名ユーザーだけ（ログイン済みのアカウントのスタンプは動かさない）
  if not exists (select 1 from auth.users where id = v_anon and is_anonymous) then
    return jsonb_build_object('ok', false, 'code', 'not_anonymous');
  end if;

  -- 同じ施設（同じキャンペーン）のスタンプが両方にあれば、先に押した方を残す
  delete from stamps t using stamps a
   where t.user_id = v_uid and a.user_id = v_anon
     and t.facility_id = a.facility_id and coalesce(t.campaign_id, '') = coalesce(a.campaign_id, '')
     and a.stamped_at < t.stamped_at;
  delete from stamps a using stamps t
   where a.user_id = v_anon and t.user_id = v_uid
     and a.facility_id = t.facility_id and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '');
  update stamps set user_id = v_uid where user_id = v_anon;
  get diagnostics v_n = row_count;
  -- 来店の記録も移す（同じ日・同じ施設が両方にあれば1つにする）
  delete from visits a using visits t
   where a.user_id = v_anon and t.user_id = v_uid and a.facility_id = t.facility_id and a.visit_date = t.visit_date
     and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '');
  update visits set user_id = v_uid where user_id = v_anon;
  update checkin_attempts set user_id = v_uid where user_id = v_anon;
  -- 手渡し特典の受け取り記録も移す（両方にあればログイン先を残す）
  delete from perk_receipts a using perk_receipts t
   where a.user_id = v_anon and t.user_id = v_uid and a.campaign_id = t.campaign_id and a.tier_n = t.tier_n;
  update perk_receipts set user_id = v_uid where user_id = v_anon;
  -- 流入元の記録も移す（同じ日・同じ流入元が両方にあればログイン先を残す）
  delete from visit_sources a using visit_sources t
   where a.user_id = v_anon and t.user_id = v_uid and a.source = t.source and a.at_date = t.at_date
     and coalesce(a.campaign_id, '') = coalesce(t.campaign_id, '') and coalesce(a.facility_id, '') = coalesce(t.facility_id, '');
  update visit_sources set user_id = v_uid where user_id = v_anon;
  -- 施設の追加リクエストも移す（同じ名前が両方にあればログイン先を残す）
  delete from facility_requests a using facility_requests t
   where a.user_id = v_anon and t.user_id = v_uid and request_key(a.name) = request_key(t.name);
  update facility_requests set user_id = v_uid where user_id = v_anon;
  -- チェックインも移す（同じ施設・同じ日が両方にあれば1つにする）
  delete from checkins a using checkins t
   where a.user_id = v_anon and t.user_id = v_uid and request_key(a.name) = request_key(t.name)
     and a.pref = t.pref and a.city = t.city and a.visit_date = t.visit_date;
  update checkins set user_id = v_uid where user_id = v_anon;
  -- 匿名のうちに決めた表示名は、ログイン先にまだ表示名がなければ引き継ぐ
  insert into profiles (user_id, display_name)
    select v_uid, display_name from profiles where user_id = v_anon and display_name is not null
  on conflict (user_id) do update set display_name = excluded.display_name
    where profiles.display_name is null;
  delete from auth.users where id = v_anon and is_anonymous;  -- 空になった匿名ユーザーを消す
  return jsonb_build_object('ok', true, 'code', 'merged', 'moved', v_n);
end;
$$;
revoke all on function public.finish_merge(text) from public;
grant execute on function public.finish_merge(text) to authenticated;
revoke all on function public.finish_merge(text) from public;
grant execute on function public.finish_merge(text) to authenticated;

commit;
