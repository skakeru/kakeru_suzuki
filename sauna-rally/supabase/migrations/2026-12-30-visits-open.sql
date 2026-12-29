-- 2回目以降の来店スタンプを全員に開く（2026-12-30 本人了承）。画面の公開と一緒に流す
create or replace function public.visits_open()
returns boolean
language sql
stable
security definer
set search_path = public
as $$ select true $$;
revoke all on function public.visits_open() from public, anon, authenticated;
