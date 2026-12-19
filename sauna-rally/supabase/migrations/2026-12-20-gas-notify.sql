-- Apps Script「スタンプラリー メール通知」から呼ぶための共通の土台と、新着お問い合わせ通知。
-- GAS は公開キー（publishable）＋共有トークンで RPC を呼ぶ。service_role 鍵は GAS に置かない。
-- トークンは private.app_secrets に入れる（private スキーマは anon/authenticated から見えない）。
--
-- トークンはこのSQLの中でランダムに作る（初回だけ。流し直しても変わらない）。
-- GAS のスクリプトプロパティ GAS_TOKEN に入れる値は、SQLエディタで次を実行してコピーする：
--   select value from private.app_secrets where key = 'gas_token';
-- 作り直すときは delete from private.app_secrets where key = 'gas_token'; のあとこのSQLを流し直し、GAS側も入れ替える。

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

create table if not exists private.app_secrets (
  key text primary key,
  value text not null,
  updated_at timestamptz not null default now()
);
revoke all on private.app_secrets from public, anon, authenticated;
insert into private.app_secrets (key, value)
  values ('gas_token', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''))
  on conflict (key) do nothing;

-- トークンの照合。登録がない・短い・違うときは false（エラーにはしない）
create or replace function private.check_gas_token(p_token text)
returns boolean
language sql
stable
security definer
set search_path = private, public
as $$
  select coalesce(
    (select length(value) >= 32 and value = p_token from private.app_secrets where key = 'gas_token'),
    false)
$$;
revoke all on function private.check_gas_token(text) from public, anon, authenticated;

-- お問い合わせ：通知済みの印
-- 列を初めて足すときだけ、それより前のお問い合わせを通知済みにする（まとめて送らない。流し直しても未通知分は消さない）
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public' and table_name = 'contacts' and column_name = 'notified_at') then
    alter table public.contacts add column notified_at timestamptz;
    update public.contacts set notified_at = now();
  end if;
end
$$;
create index if not exists contacts_unnotified_idx on public.contacts (created_at) where notified_at is null;

-- 未通知のお問い合わせ（古い順に最大50件）
create or replace function public.gas_contacts_pending(p_token text)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, private
as $$
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  return jsonb_build_object('ok', true, 'items', coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', c.id, 'name', c.name, 'email', c.email, 'category', c.category, 'body', c.body,
      'created_at', c.created_at, 'user_id', c.user_id) order by c.created_at)
    from (select * from contacts where notified_at is null order by created_at limit 50) c
  ), '[]'::jsonb));
end
$$;
revoke all on function public.gas_contacts_pending(text) from public, authenticated;
grant execute on function public.gas_contacts_pending(text) to anon;

-- メールを送れた分を通知済みにする
create or replace function public.gas_contacts_mark_notified(p_token text, p_ids bigint[])
returns jsonb
language plpgsql
security definer
set search_path = public, private
as $$
declare v_n int;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  update contacts set notified_at = now() where id = any(p_ids) and notified_at is null;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'updated', v_n);
end
$$;
revoke all on function public.gas_contacts_mark_notified(text, bigint[]) from public, authenticated;
grant execute on function public.gas_contacts_mark_notified(text, bigint[]) to anon;
