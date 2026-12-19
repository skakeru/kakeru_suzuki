-- お問い合わせフォーム（アプリのマイページ → 設定ページの「お問い合わせ」タブ）
-- 送るのは RPC submit_contact だけ（テーブルに直接は書けない・読めない）。読む・状態を変えるのは管理者（is_full_admin）だけ。

create table if not exists public.contacts (
  id bigint generated always as identity primary key,
  user_id uuid references auth.users(id) on delete set null,
  name text,
  email text not null,
  category text not null,
  body text not null,
  status text not null default 'new' check (status in ('new','doing','done')),
  note text,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index if not exists contacts_created_idx on public.contacts (created_at desc);
create index if not exists contacts_user_idx on public.contacts (user_id, created_at desc);
alter table public.contacts enable row level security;
revoke all on public.contacts from anon, authenticated;

create or replace function public.submit_contact(p_name text, p_email text, p_category text, p_body text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_uid uuid := auth.uid();
  v_email text := lower(trim(coalesce(p_email, '')));
  v_body text := trim(coalesce(p_body, ''));
  v_cat text := trim(coalesce(p_category, ''));
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'need_session'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' or length(v_email) > 120 then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if v_cat not in ('stamp','prize','account','facility','other') then v_cat := 'other'; end if;
  if length(v_body) < 5 then return jsonb_build_object('ok', false, 'code', 'short_body'); end if;
  if length(v_body) > 2000 or length(coalesce(p_name, '')) > 50 then return jsonb_build_object('ok', false, 'code', 'too_long'); end if;
  -- 連投よけ：同じアカウントから1時間に5件まで
  if (select count(*) from contacts where user_id = v_uid and created_at > now() - interval '1 hour') >= 5 then
    return jsonb_build_object('ok', false, 'code', 'too_many');
  end if;
  insert into contacts (user_id, name, email, category, body) values (v_uid, nullif(trim(coalesce(p_name, '')), ''), v_email, v_cat, v_body);
  return jsonb_build_object('ok', true);
end
$$;
revoke all on function public.submit_contact(text, text, text, text) from public;
grant execute on function public.submit_contact(text, text, text, text) to authenticated;

create or replace function public.admin_list_contacts()
returns setof public.contacts
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then raise exception 'forbidden' using errcode = '42501'; end if;
  return query select * from contacts order by created_at desc limit 1000;
end
$$;
revoke all on function public.admin_list_contacts() from public, anon;
grant execute on function public.admin_list_contacts() to authenticated;

create or replace function public.admin_update_contact(p_id bigint, p_status text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.is_full_admin() then return jsonb_build_object('ok', false, 'code', 'forbidden'); end if;
  if p_status not in ('new','doing','done') then return jsonb_build_object('ok', false, 'code', 'bad_status'); end if;
  update contacts set status = p_status, note = nullif(trim(coalesce(p_note, '')), ''), updated_at = now() where id = p_id;
  return jsonb_build_object('ok', found);
end
$$;
revoke all on function public.admin_update_contact(bigint, text, text) from public, anon;
grant execute on function public.admin_update_contact(bigint, text, text) to authenticated;
