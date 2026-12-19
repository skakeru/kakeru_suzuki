-- Supabase の SQL Editor に全部貼って1回実行する（何度流しても同じ結果になる）。schema.sql の最後の節と同じ内容
-- ============ 2026-12-20 運営メンバーに名前（必須）とメモを分ける ============
-- それまでメモ欄に名前を入れていたので、名前が空のメンバーはメモを名前に移してメモを空にする。
alter table public.admin_members add column if not exists name text check (char_length(name) <= 40);
update public.admin_members set name = trim(note), note = null
 where coalesce(trim(name), '') = '' and coalesce(trim(note), '') <> '';

-- 運営メンバーを追加・変更する（owner だけ）。新しく追加するときは名前が必須。
-- 既にいるメンバーは、p_name / p_note が null なら今の値のまま（権限だけ変えるとき）。p_note に空文字を渡すとメモを消す
drop function if exists public.admin_member_add(text, text, text);
create or replace function public.admin_member_add(p_email text, p_role text default 'staff', p_note text default null, p_name text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_email text := lower(trim(p_email)); v_name text := nullif(trim(coalesce(p_name, '')), '');
begin
  if admin_role() is distinct from 'owner' then return jsonb_build_object('ok', false, 'code', 'not_owner'); end if;
  if v_email !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$' then return jsonb_build_object('ok', false, 'code', 'bad_email'); end if;
  if p_role not in ('owner','staff') then return jsonb_build_object('ok', false, 'code', 'bad_role'); end if;
  if char_length(v_name) > 40 then return jsonb_build_object('ok', false, 'code', 'bad_name'); end if;
  if v_name is null and not exists (select 1 from admin_members where email = v_email and coalesce(trim(name), '') <> '') then
    return jsonb_build_object('ok', false, 'code', 'need_name');
  end if;
  insert into admin_members (email, role, name, note, added_by) values (v_email, p_role, v_name, nullif(trim(p_note), ''), auth.uid())
  on conflict (email) do update set role = excluded.role,
    name = coalesce(excluded.name, admin_members.name),
    note = case when p_note is null then admin_members.note else nullif(trim(p_note), '') end;
  return jsonb_build_object('ok', true, 'code', 'added');
end;
$$;
revoke all on function public.admin_member_add(text, text, text, text) from public, anon;
grant execute on function public.admin_member_add(text, text, text, text) to authenticated;

-- 運営メンバーの一覧に名前を足す（全体の運営だけ）
create or replace function public.admin_member_list()
returns jsonb
language plpgsql
stable
security definer
set search_path = public
as $$
begin
  if not is_full_admin() then return null; end if;
  return coalesce((select jsonb_agg(jsonb_build_object('email', m.email, 'name', m.name, 'role', m.role, 'note', m.note, 'added_at', m.added_at,
           'campaigns', to_jsonb(m.campaigns),
           'signed_in', exists (select 1 from auth.users u where lower(u.email) = m.email)) order by m.added_at)
         from admin_members m), '[]'::jsonb);
end;
$$;
-- 本人の表示名（2026-12-20 Kakeru 指定）
update public.admin_members set name = '鈴木 翔' where email = 'kakeru.suzuki@hidane.ne.jp';
select email, name, note, role from public.admin_members order by added_at;
