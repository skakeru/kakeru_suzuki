-- 2026-12-20 計測リンクの「載せる場所」を設定ページで追加・保存できるようにする
--  link_sources：載せる場所の名前（日本語）と、リンクに付ける目印（?from= の英数字）。運営メンバーだけが読み書きする
--  名前は流入元の集計にもそのまま表示する。消しても記録は残る（表示が目印に戻るだけ）
-- 何度流しても同じ結果になる。schema.sql と同じ内容

create table if not exists public.link_sources (
  code       text primary key check (code ~ '^[a-z0-9_-]{1,32}$'),
  label      text not null check (char_length(label) between 1 and 60),
  created_at timestamptz not null default now(),
  created_by uuid
);
alter table public.link_sources enable row level security;   -- ポリシーを作らない（読み書きは下の関数だけ）

create or replace function public.admin_link_sources()
returns jsonb
language sql
stable
security definer
set search_path = public
as $$
  select case when public.is_admin() then
    coalesce((select jsonb_agg(jsonb_build_object('code', code, 'label', label, 'created_at', created_at) order by created_at) from link_sources), '[]'::jsonb)
  end
$$;
revoke all on function public.admin_link_sources() from public, anon;
grant execute on function public.admin_link_sources() to authenticated;

-- 追加・名前の変更。p_code を省くと自動で作る（l + 英数字5文字）
create or replace function public.admin_save_link_source(p_label text, p_code text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_label text := btrim(coalesce(p_label, ''));
  v_code  text := lower(btrim(coalesce(p_code, '')));
  v_try   integer := 0;
begin
  if not public.is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if char_length(v_label) not between 1 and 60 then return jsonb_build_object('ok', false, 'code', 'bad_label'); end if;
  if v_code = '' then
    loop
      v_code := 'l' || substr(md5(random()::text || clock_timestamp()::text), 1, 5);
      exit when not exists (select 1 from link_sources where code = v_code);
      v_try := v_try + 1; if v_try > 20 then return jsonb_build_object('ok', false, 'code', 'retry'); end if;
    end loop;
  elsif v_code !~ '^[a-z0-9_-]{1,32}$' then
    return jsonb_build_object('ok', false, 'code', 'bad_code');
  elsif v_code in ('qr', 'direct', 'other', 'unknown', 'web', 'search', 'referrer', 'inapp') then
    return jsonb_build_object('ok', false, 'code', 'reserved');   -- アプリが自動で付ける流入元と同じ目印は使わない
  end if;
  insert into link_sources (code, label, created_by) values (v_code, v_label, auth.uid())
  on conflict (code) do update set label = excluded.label;
  return jsonb_build_object('ok', true, 'code', v_code);
end;
$$;
revoke all on function public.admin_save_link_source(text, text) from public, anon;
grant execute on function public.admin_save_link_source(text, text) to authenticated;

create or replace function public.admin_delete_link_source(p_code text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  delete from link_sources where code = p_code;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function public.admin_delete_link_source(text) from public, anon;
grant execute on function public.admin_delete_link_source(text) to authenticated;
