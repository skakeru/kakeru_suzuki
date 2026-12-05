-- 景品の応募と運営メンバー。本番DBには schema.sql を流し直す代わりに、これを SQL Editor で1回実行する（何度実行してもよい）
-- 先に 2026-12-05-profiles.sql（プロフィール）が入っていること

-- ============ キャンペーンの景品応募（全員プレゼント・抽選） ============
-- campaigns.json の tiers と同じ値を campaign_tiers に入れる（seed.sql）。kind：
--   handout … 施設の受付で手渡し（応募なし）
--   gift    … 条件を満たして応募した全員に発送
--   lottery … 条件を満たして応募した人から抽選（winners＝当選数の目安）
-- 応募はLINE/Googleでログインしたユーザーだけ（匿名は不可）。apply_prize() 経由でだけ入る。
-- 応募者の氏名・住所・連絡先は、応募した時点のプロフィール（profiles）を prize_entries に写して残す。
-- 個人情報は本人と運営（admins）だけが読める。

alter table public.campaigns add column if not exists apply_open  boolean not null default true;  -- false：このアプリでは応募を受け付けない（仮掲載など）
alter table public.campaigns add column if not exists apply_until timestamptz;                    -- 応募の締め切り（null＝開催期間の終わり）

create table if not exists public.campaign_tiers (
  campaign_id text not null references public.campaigns(id) on delete cascade,
  n           integer not null,          -- 必要なスタンプの数
  label       text not null,
  kind        text not null check (kind in ('handout','gift','lottery')),
  winners     integer,                   -- 抽選の当選数（目安。抽選のときの初期値）
  primary key (campaign_id, n)
);
alter table public.campaign_tiers enable row level security;
drop policy if exists "campaign tiers readable" on public.campaign_tiers;
create policy "campaign tiers readable" on public.campaign_tiers for select using (true);
grant select on public.campaign_tiers to anon, authenticated;

-- 運営（応募一覧を見る・抽選する人）。2つの登録のしかた：
--   admin_members … メールアドレスで登録（Googleでログインしたときのメールと照合）。role：owner（メンバーを追加・削除できる）/ staff
--   admins        … ユーザーIDで登録（メールのないLINEアカウントなど）。owner と同じ扱い
-- 最初の owner は SQL Editor で：insert into public.admin_members (email, role) values ('<Googleのメール>', 'owner');
-- 以降は運営ページ（admin.html）の「運営メンバー」で owner が追加・削除する。
create table if not exists public.admins (
  user_id uuid primary key references auth.users(id) on delete cascade,
  note    text
);
alter table public.admins enable row level security;  -- ポリシーなし：端末からは読めない（is_admin() で確かめる）

create table if not exists public.admin_members (
  email    text primary key check (email = lower(trim(email)) and email like '%@%'),
  role     text not null default 'staff' check (role in ('owner','staff')),
  note     text,
  added_by uuid,
  added_at timestamptz not null default now()
);
alter table public.admin_members enable row level security;  -- ポリシーなし：admin_member_list() で読む

-- いまのユーザーの運営の権限：null（運営ではない）/ 'staff' / 'owner'。メールは確認済みのものだけ照合する
create or replace function public.admin_role()
returns text
language sql
stable
security definer
set search_path = public
as $$
  select case
    when auth.uid() is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then null
    when exists (select 1 from admins where user_id = auth.uid()) then 'owner'
    else (select m.role from admin_members m join auth.users u on lower(u.email) = m.email
           where u.id = auth.uid() and u.email_confirmed_at is not null
           order by (m.role = 'owner') desc limit 1)
  end
$$;

create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = public
as $$
  select public.admin_role() is not null
$$;
revoke all on function public.admin_role() from public;
revoke all on function public.is_admin() from public;
grant execute on function public.admin_role() to authenticated;
grant execute on function public.is_admin() to authenticated;

-- 運営メンバーの一覧（運営なら見られる）
create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;

-- 運営メンバーを追加・変更する（owner だけ）
create or replace function public.admin_member_add(p_email text, p_role text default 'staff', p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email));
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if p_role not in ('owner','staff') then return jsonb_build_object('ok', false, 'code', 'bad_role'); end if;
  insert into admin_members (email, role, note, added_by) values (v_email, p_role, nullif(trim(p_note), ''), auth.uid())
  on conflict (email) do update set role = excluded.role, note = coalesce(excluded.note, admin_members.note);
  return jsonb_build_object('ok', true, 'code', 'added');
end;
$$;

-- 運営メンバーを外す（owner だけ。自分自身は外せない）
create or replace function public.admin_member_remove(p_email text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email));
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email = (select lower(email) from auth.users where id = auth.uid()) then return jsonb_build_object('ok', false, 'code', 'self'); end if;
  delete from admin_members where email = v_email;
  return jsonb_build_object('ok', found, 'code', case when found then 'removed' else 'not_found' end);
end;
$$;
revoke all on function public.admin_member_list() from public;
revoke all on function public.admin_member_add(text, text, text) from public;
revoke all on function public.admin_member_remove(text) from public;
grant execute on function public.admin_member_list() to authenticated;
grant execute on function public.admin_member_add(text, text, text) to authenticated;
grant execute on function public.admin_member_remove(text) to authenticated;

create table if not exists public.prize_entries (
  id             bigint generated always as identity primary key,
  campaign_id    text not null references public.campaigns(id),
  tier_n         integer not null,
  user_id        uuid not null references auth.users(id) on delete cascade,
  stamps_count   integer not null,               -- 応募した時点のキャンペーンのスタンプ数
  kind           text not null,                  -- gift / lottery（応募した時点）
  full_name      text not null,
  full_name_kana text,
  postal_code    text not null,
  prefecture     text,
  address        text not null,                  -- 市区町村・番地
  building       text,
  phone          text not null,
  email          text,
  status         text not null default 'applied' check (status in ('applied','won','lost','shipped','canceled')),
  note           text,                           -- 運営のメモ
  applied_at     timestamptz not null default now(),
  drawn_at       timestamptz,
  shipped_at     timestamptz,
  unique (campaign_id, tier_n, user_id),
  foreign key (campaign_id, tier_n) references public.campaign_tiers(campaign_id, n)
);
alter table public.prize_entries enable row level security;
drop policy if exists "own entries readable" on public.prize_entries;
create policy "own entries readable" on public.prize_entries for select using (auth.uid() = user_id or public.is_admin());
-- insert / update は関数経由だけ（ポリシーを作らない）
grant select on public.prize_entries to authenticated;

-- 応募する。p_tier はその特典に必要なスタンプの数
create or replace function public.apply_prize(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_c   campaigns%rowtype;
  v_t   campaign_tiers%rowtype;
  v_n   integer;
  v_p   jsonb;
  v_id  bigint;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'need_login');
  end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind not in ('gift','lottery') then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  if not v_c.apply_open then return jsonb_build_object('ok', false, 'code', 'apply_closed'); end if;
  if now() < v_c.starts_at or now() > coalesce(v_c.apply_until, v_c.ends_at) then
    return jsonb_build_object('ok', false, 'code', 'out_of_period');
  end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid) then
    return jsonb_build_object('ok', false, 'code', 'already');
  end if;
  select count(*) into v_n from stamps where user_id = v_uid and campaign_id = p_campaign;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;

  -- プロフィール（マイページの「プロフィール編集」で入力、上の「プロフィール」の節）。お名前・電話・郵便番号・都道府県・住所が必要
  select to_jsonb(p) into v_p from profiles p where p.user_id = v_uid;
  if v_p is null or coalesce(trim(v_p->>'full_name'), '') = '' or coalesce(trim(v_p->>'postal_code'), '') = ''
     or coalesce(trim(v_p->>'prefecture'), '') = ''
     or coalesce(trim(v_p->>'address'), '') = '' or coalesce(trim(v_p->>'phone'), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'need_profile');
  end if;

  insert into prize_entries (campaign_id, tier_n, user_id, stamps_count, kind, full_name, full_name_kana, postal_code, prefecture, address, building, phone, email)
  values (p_campaign, p_tier, v_uid, v_n, v_t.kind, trim(v_p->>'full_name'), nullif(trim(v_p->>'full_name_kana'), ''),
          trim(v_p->>'postal_code'), trim(v_p->>'prefecture'), trim(v_p->>'address'), nullif(trim(v_p->>'building'), ''), trim(v_p->>'phone'),
          coalesce(nullif(trim(v_p->>'email'), ''), (select email from auth.users where id = v_uid)))
  returning id into v_id;
  return jsonb_build_object('ok', true, 'code', 'applied', 'id', v_id);
end;
$$;

-- 応募を取り消す（抽選の前だけ）
create or replace function public.cancel_prize(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  delete from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = auth.uid() and status = 'applied' and drawn_at is null;
  return jsonb_build_object('ok', found, 'code', case when found then 'canceled' else 'cannot_cancel' end);
end;
$$;

-- 運営：抽選する。まだ抽選していない応募から p_winners 人を無作為に当選、残りを落選にする
create or replace function public.admin_draw(p_campaign text, p_tier integer, p_winners integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_won integer; v_lost integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_winners is null or p_winners < 0 then return jsonb_build_object('ok', false, 'code', 'bad_count'); end if;
  if not exists (select 1 from campaign_tiers where campaign_id = p_campaign and n = p_tier and kind = 'lottery') then
    return jsonb_build_object('ok', false, 'code', 'not_lottery');
  end if;
  with pick as (
    select id from prize_entries
     where campaign_id = p_campaign and tier_n = p_tier and status = 'applied'
     order by gen_random_uuid() limit p_winners
  )
  update prize_entries e set status = 'won', drawn_at = now() from pick where e.id = pick.id;
  get diagnostics v_won = row_count;
  update prize_entries set status = 'lost', drawn_at = now()
   where campaign_id = p_campaign and tier_n = p_tier and status = 'applied';
  get diagnostics v_lost = row_count;
  return jsonb_build_object('ok', true, 'code', 'drawn', 'won', v_won, 'lost', v_lost);
end;
$$;

-- 運営：抽選をやり直す（当選・落選を応募済みに戻す。発送済みは戻さない）
create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

-- 運営：1件の状態を変える（発送済み・取り消しなど）とメモ
create or replace function public.admin_set_entry(p_id bigint, p_status text, p_note text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_status not in ('applied','won','lost','shipped','canceled') then return jsonb_build_object('ok', false, 'code', 'bad_status'); end if;
  update prize_entries set status = p_status, note = coalesce(p_note, note),
         shipped_at = case when p_status = 'shipped' then coalesce(shipped_at, now()) else shipped_at end
   where id = p_id;
  return jsonb_build_object('ok', found, 'code', case when found then 'updated' else 'not_found' end);
end;
$$;

revoke all on function public.apply_prize(text, integer) from public;
revoke all on function public.cancel_prize(text, integer) from public;
revoke all on function public.admin_draw(text, integer, integer) from public;
revoke all on function public.admin_reset_draw(text, integer) from public;
revoke all on function public.admin_set_entry(bigint, text, text) from public;
grant execute on function public.apply_prize(text, integer) to authenticated;
grant execute on function public.cancel_prize(text, integer) to authenticated;
grant execute on function public.admin_draw(text, integer, integer) to authenticated;
grant execute on function public.admin_reset_draw(text, integer) to authenticated;
grant execute on function public.admin_set_entry(bigint, text, text) to authenticated;

-- 景品の応募（campaigns.json の apply / applyUntil / tiers と同じ）
update public.campaigns set apply_open=true, apply_until='2027-04-30 23:59:59+09' where id='unjo-seimin-2027';
update public.campaigns set apply_open=false, apply_until=null where id='hoshino-sauna-collection';
update public.campaigns set apply_open=false, apply_until=null where id='keihin-tohoku-sauna-collection';
insert into public.campaign_tiers (campaign_id,n,label,kind,winners) values
('unjo-seimin-2027',3,'オリジナルステッカー','handout',null),
('unjo-seimin-2027',10,'コラボTシャツ','lottery',null),
('unjo-seimin-2027',20,'サ枕','lottery',null),
('unjo-seimin-2027',30,'マットレス','lottery',null),
('hoshino-sauna-collection',1,'施設オリジナルステッカー','handout',null),
('hoshino-sauna-collection',2,'オリジナルタオル','handout',null),
('hoshino-sauna-collection',5,'宿泊券','lottery',null),
('keihin-tohoku-sauna-collection',3,'賞品','lottery',null)
on conflict (campaign_id,n) do update set label=excluded.label, kind=excluded.kind, winners=excluded.winners;
delete from public.campaign_tiers t where campaign_id in ('unjo-seimin-2027','hoshino-sauna-collection','keihin-tohoku-sauna-collection') and not exists (select 1 from public.prize_entries e where e.campaign_id=t.campaign_id and e.tier_n=t.n) and (campaign_id,n) not in (('unjo-seimin-2027',3),('unjo-seimin-2027',10),('unjo-seimin-2027',20),('unjo-seimin-2027',30),('hoshino-sauna-collection',1),('hoshino-sauna-collection',2),('hoshino-sauna-collection',5),('keihin-tohoku-sauna-collection',3));

-- 最初の運営（owner）：下の行のメールを、運営ページを使うGoogleアカウントのメールに直してから実行する
-- insert into public.admin_members (email, role, note) values ('you@example.com', 'owner', '') on conflict (email) do update set role = 'owner';
