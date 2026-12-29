-- ステージング（https://rally.hidane.ne.jp/staging/）のデータベースを、いまの本番から作り直す。
-- 同じ Supabase プロジェクトの中に staging スキーマを作り、テーブル・関数・権限・RLS を public からそのまま写す。
-- ・写すデータ：施設・QRの鍵・キャンペーン・運営メンバー・計測リンクの場所。スタンプ・応募・プロフィール・問い合わせは写さない
-- ・public（本番）は読むだけで、書き換えない
-- ・流すたびに staging は作り直しになる（ステージングで押したスタンプ・応募・編集は消える）。閲覧用の合言葉（view_codes）は残す
-- 流したあと、Supabase → Project Settings → Data API → Exposed schemas に staging があることを確かめる（初回だけ追加）
begin;
set local check_function_bodies = off;

create temp table keep_codes (code text, label text, campaigns text[], created_at timestamptz) on commit drop;
do $$ begin
  if to_regclass('staging_private.view_codes') is not null then
    insert into pg_temp.keep_codes select code, label, campaigns, created_at from staging_private.view_codes;
  end if;
end $$;

drop schema if exists staging cascade;
drop schema if exists staging_private cascade;
create schema staging;
create schema staging_private;
revoke all on schema staging_private from public, anon, authenticated;
grant usage on schema staging to anon, authenticated, service_role;

do $$
declare
  r record; g record; d text;
  copy_tables text[] := array['facilities','facility_keys','campaigns','campaign_facilities','campaign_tiers','admins','admin_members','link_sources'];
begin
  -- 名前をすべてスキーマ付きで受け取る
  perform set_config('search_path', '', true);

  -- テーブル（列・主キー・一意・チェック・索引・既定値・連番）
  for r in select c.relname, n.nspname from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
            where n.nspname in ('public','private') and c.relkind = 'r' loop
    execute format('create table %I.%I (like %I.%I including all)', case r.nspname when 'public' then 'staging' else 'staging_private' end, r.relname, r.nspname, r.relname);
  end loop;
  if exists (select 1 from pg_catalog.pg_attrdef a join pg_catalog.pg_class c on c.oid = a.adrelid join pg_catalog.pg_namespace n on n.oid = c.relnamespace
              where n.nspname like 'staging%' and pg_catalog.pg_get_expr(a.adbin, a.adrelid) ~ 'nextval') then
    raise exception 'serial の列があります（本番の連番を共有してしまうので、identity に直してから流す）';
  end if;

  -- 設定のデータ（個人の記録は写さない）
  foreach d in array copy_tables loop
    execute format('insert into staging.%I overriding system value select * from public.%I', d, d);
  end loop;

  -- 関数
  for r in select p.oid, n.nspname, p.proname, p.proacl, p.proowner, p.prosrc from pg_catalog.pg_proc p join pg_catalog.pg_namespace n on n.oid = p.pronamespace
            where n.nspname in ('public','private') and p.prokind = 'f'
              and not exists (select 1 from pg_catalog.pg_depend x where x.objid = p.oid and x.classid = 'pg_catalog.pg_proc'::regclass and x.deptype = 'e') loop
    d := pg_catalog.pg_get_functiondef(r.oid);
    d := regexp_replace(d, 'SET search_path TO ''private'', ''public''', 'SET search_path TO ''staging_private'', ''staging''');
    d := regexp_replace(d, 'SET search_path TO ''public''', 'SET search_path TO ''staging''');
    d := regexp_replace(d, '\mpublic\.', 'staging.', 'g');
    d := regexp_replace(d, '\mprivate\.', 'staging_private.', 'g');
    -- 表を読み書きする関数で search_path の指定がないと、本番の表に触ってしまう
    if d !~ 'SET search_path TO ''staging' and r.prosrc ~* '\m(from|into|update|delete|perform)\M' then raise exception '% に search_path の指定がありません', r.proname; end if;
    execute d;
    d := format('%I.%I(%s)', case r.nspname when 'public' then 'staging' else 'staging_private' end, r.proname, regexp_replace(pg_catalog.pg_get_function_identity_arguments(r.oid), '\mpublic\.', 'staging.', 'g'));
    execute format('revoke all on function %s from public, anon, authenticated', d);
    for g in select a.grantee, a.privilege_type from pg_catalog.aclexplode(coalesce(r.proacl, pg_catalog.acldefault('f', r.proowner))) a where a.grantee <> r.proowner loop
      execute format('grant execute on function %s to %s', d, case when g.grantee = 0 then 'public' else quote_ident(pg_catalog.pg_get_userbyid(g.grantee)) end);
    end loop;
  end loop;

  -- 外部キー
  for r in select c.conname, t.relname, n.nspname, pg_catalog.pg_get_constraintdef(c.oid) def from pg_catalog.pg_constraint c
             join pg_catalog.pg_class t on t.oid = c.conrelid join pg_catalog.pg_namespace n on n.oid = t.relnamespace
            where c.contype = 'f' and n.nspname = 'public' loop
    execute format('alter table staging.%I add constraint %I %s', r.relname, r.conname, regexp_replace(r.def, '\mpublic\.', 'staging.', 'g'));
  end loop;

  -- トリガー
  for r in select pg_catalog.pg_get_triggerdef(tg.oid) def from pg_catalog.pg_trigger tg
             join pg_catalog.pg_class t on t.oid = tg.tgrelid join pg_catalog.pg_namespace n on n.oid = t.relnamespace
            where not tg.tgisinternal and n.nspname = 'public' loop
    execute regexp_replace(r.def, '\mpublic\.', 'staging.', 'g');
  end loop;

  -- RLS と権限（テーブルの権限は本番と同じものだけ）
  for r in select c.oid, c.relname, c.relacl, c.relowner, c.relrowsecurity from pg_catalog.pg_class c join pg_catalog.pg_namespace n on n.oid = c.relnamespace
            where n.nspname = 'public' and c.relkind = 'r' loop
    if r.relrowsecurity then execute format('alter table staging.%I enable row level security', r.relname); end if;
    execute format('revoke all on staging.%I from public, anon, authenticated', r.relname);
    for g in select a.grantee, a.privilege_type from pg_catalog.aclexplode(r.relacl) a where a.grantee <> r.relowner and a.grantee <> 0 loop
      execute format('grant %s on staging.%I to %I', g.privilege_type, r.relname, pg_catalog.pg_get_userbyid(g.grantee));
    end loop;
  end loop;
  for r in select * from pg_catalog.pg_policies where schemaname = 'public' loop
    execute format('create policy %I on staging.%I as %s for %s to %s %s %s', r.policyname, r.tablename, r.permissive, r.cmd,
      (select string_agg(case when x = 'public' then 'public' else quote_ident(x) end, ', ') from unnest(r.roles) x),
      case when r.qual is null then '' else 'using (' || regexp_replace(r.qual, '\mpublic\.', 'staging.', 'g') || ')' end,
      case when r.with_check is null then '' else 'with check (' || regexp_replace(r.with_check, '\mpublic\.', 'staging.', 'g') || ')' end);
  end loop;
end $$;

-- ステージングだけのもの：合言葉がないと、キャンペーンの中身を返さない
-- campaigns が null ならすべて、配列ならそのキャンペーンだけ見える（ほかの企業の企画を見せないため）
create table staging_private.view_codes (
  code       text primary key check (length(code) >= 10),
  label      text not null,
  campaigns  text[],
  created_at timestamptz not null default now()
);
alter table staging_private.view_codes enable row level security;
insert into staging_private.view_codes select * from pg_temp.keep_codes;
insert into staging_private.view_codes (code, label)
  select substr(replace(gen_random_uuid()::text, '-', ''), 1, 16), '社内用（すべて）'
  where not exists (select 1 from staging_private.view_codes where campaigns is null);
insert into staging_private.view_codes (code, label, campaigns)
  select substr(replace(gen_random_uuid()::text, '-', ''), 1, 16), 'ブレインスリープさん用', array['unjo-seimin-2027']
  where not exists (select 1 from staging_private.view_codes where campaigns = array['unjo-seimin-2027']);
insert into staging_private.app_secrets (key, value) values ('gas_token', replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''));

-- 直接のテーブル読み取りは止める（アプリは関数で読む）
revoke select on staging.campaigns, staging.campaign_tiers, staging.campaign_facilities from anon, authenticated;

create function staging_private.view_ok(p_campaign text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from staging_private.view_codes v
                  where v.code = (nullif(current_setting('request.headers', true), '')::json ->> 'x-view-code')
                    and (v.campaigns is null or p_campaign is null or p_campaign = any (v.campaigns)))
$$;
revoke all on function staging_private.view_ok(text) from public, anon, authenticated;

-- 合言葉が合っているか（運営メンバーは合言葉なしでよい）
create function staging.view_check()
returns boolean language sql stable security definer set search_path = '' as $$
  select staging_private.view_ok(null) or staging.is_admin()
$$;
revoke all on function staging.view_check() from public;
grant execute on function staging.view_check() to anon, authenticated;

-- 来店スタンプ（2回目以降）は、ステージングでは全員が押せる（本番は public.visits_open() のとおり）
do $$ begin
  if to_regprocedure('staging.visits_open()') is not null then
    create or replace function staging.visits_open() returns boolean language sql stable security definer set search_path = '' as 'select true';
  end if;
end $$;

-- campaign_list：本番と同じ中身を、合言葉か運営の担当で絞る
alter function staging.campaign_list(boolean) set schema staging_private;
revoke all on function staging_private.campaign_list(boolean) from public, anon, authenticated;
create function staging.campaign_list(p_all boolean default false)
returns jsonb language sql stable security definer set search_path = '' as $$
  select coalesce(jsonb_agg(c order by o), '[]'::jsonb)
    from jsonb_array_elements(staging_private.campaign_list(p_all)) with ordinality x(c, o)
   where staging_private.view_ok(c->>'id') or staging.is_campaign_admin(c->>'id')
$$;
revoke all on function staging.campaign_list(boolean) from public;
grant execute on function staging.campaign_list(boolean) to anon, authenticated;

-- 本番で下書きの雲上整眠も、ステージングでは公開中として見せる
update staging.campaigns set published = true,
       config = '{"stampArt":{"image":"img/campaign-stamps/unjo-seimin-2027.png?v=2","ink":"#23262C","x":34,"y":20,"w":132,"h":112,"arc":false}}'::jsonb || config
 where id = 'unjo-seimin-2027';

notify pgrst, 'reload schema';
commit;

-- 確認用のリンクに付ける合言葉
select label, code, campaigns from staging_private.view_codes order by created_at;
