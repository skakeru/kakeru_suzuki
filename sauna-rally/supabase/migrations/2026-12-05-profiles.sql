-- 2026-12-05 プロフィール（表示名・応募用の情報）を追加し、引き継ぎで表示名も移す。schema.sql と同じ内容の差分

-- プロフィール：表示名と、キャンペーン応募に使う情報。本人だけが読み書きできる
create table if not exists public.profiles (
  user_id        uuid primary key references auth.users(id) on delete cascade,
  display_name   text check (char_length(display_name) between 1 and 20),
  full_name      text check (char_length(full_name) <= 50),
  full_name_kana text check (char_length(full_name_kana) <= 50),
  phone          text check (phone ~ '^[0-9-]{10,13}$'),
  email          text check (char_length(email) <= 120 and email like '%_@_%'),
  postal_code    text check (postal_code ~ '^[0-9]{3}-[0-9]{4}$'),
  prefecture     text check (char_length(prefecture) <= 10),
  address        text check (char_length(address) <= 120),
  building       text check (char_length(building) <= 120),
  updated_at     timestamptz not null default now()
);
alter table public.profiles enable row level security;
drop policy if exists "profiles_select_own" on public.profiles;
drop policy if exists "profiles_insert_own" on public.profiles;
drop policy if exists "profiles_update_own" on public.profiles;
create policy "profiles_select_own" on public.profiles for select to authenticated using (user_id = auth.uid());
create policy "profiles_insert_own" on public.profiles for insert to authenticated with check (user_id = auth.uid());
create policy "profiles_update_own" on public.profiles for update to authenticated using (user_id = auth.uid()) with check (user_id = auth.uid());
grant select, insert, update on public.profiles to authenticated;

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
  update checkin_attempts set user_id = v_uid where user_id = v_anon;
  -- 匿名のうちに決めた表示名は、ログイン先にまだ表示名がなければ引き継ぐ
  insert into profiles (user_id, display_name)
    select v_uid, display_name from profiles where user_id = v_anon and display_name is not null
  on conflict (user_id) do update set display_name = excluded.display_name
    where profiles.display_name is null;
  delete from auth.users where id = v_anon and is_anonymous;  -- 空になった匿名ユーザーを消す
  return jsonb_build_object('ok', true, 'code', 'merged', 'moved', v_n);
end;
$$;
