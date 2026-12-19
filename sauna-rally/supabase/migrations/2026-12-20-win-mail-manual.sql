-- 当選・発送メールは、設定ページのボタンを押したときだけ送る（2026-12-20 3:33 Kakeru指示「自動で送られないように。ボタンを明示的に押してから送る」）
--   2026-12-20-win-notices.sql のあとに流す。
--   1) prize_entries に win_mail_requested_at・ship_mail_requested_at（運営が「送る」を押した日時）
--   2) admin_request_mails(p_campaign, p_tier, p_kind)：その特典の、まだ送っていない当選（win）／発送（ship）メールを送る対象にする
--   3) gas_win_notices は「送る」を押した分だけ取り出す（抽選・発送済みにしただけでは送らない）
--   4) 抽選のやり直しは、当選メールの「送る」を押す前だけ
begin;

alter table public.prize_entries add column if not exists win_mail_requested_at  timestamptz;
alter table public.prize_entries add column if not exists ship_mail_requested_at timestamptz;

create or replace function public.admin_request_mails(p_campaign text, p_tier integer, p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if p_kind = 'win' then
    update prize_entries set win_mail_requested_at = now()
     where campaign_id = p_campaign and tier_n = p_tier and drawn_at is not null and status in ('won','shipped')
       and win_mail_requested_at is null and win_notified_at is null and coalesce(trim(email), '') <> '';
  elsif p_kind = 'ship' then
    update prize_entries set ship_mail_requested_at = now()
     where campaign_id = p_campaign and tier_n = p_tier and status = 'shipped'
       and ship_mail_requested_at is null and ship_notified_at is null and coalesce(trim(email), '') <> '';
  else
    return jsonb_build_object('ok', false, 'code', 'bad_kind');
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

create or replace function public.gas_win_notices(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_out jsonb;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  with pick as (
    select e.id,
           case when e.win_mail_requested_at is not null and e.win_notified_at is null then 'win' else 'ship' end as nkind
      from prize_entries e
     where coalesce(trim(e.email), '') <> ''
       and ((e.win_mail_requested_at is not null and e.win_notified_at is null and e.status in ('won','shipped'))
         or (e.ship_mail_requested_at is not null and e.ship_notified_at is null and e.status = 'shipped'))
     order by e.id
     limit 50
     for update skip locked
  ), upd as (
    update prize_entries e
       set win_notified_at  = case when pick.nkind = 'win' then now() else e.win_notified_at end,
           -- 発送メールも頼まれていれば、当選メール1通で発送も知らせる
           ship_notified_at = case when e.ship_mail_requested_at is not null and e.status = 'shipped' then now() else e.ship_notified_at end
      from pick
     where e.id = pick.id
    returning e.*, pick.nkind
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', u.id, 'kind', u.nkind, 'shipped', u.ship_notified_at is not null and u.status = 'shipped',
           'campaign_id', u.campaign_id, 'campaign', c.name,
           'tier_n', u.tier_n, 'tier', t.label, 'lottery', u.kind = 'lottery',
           'full_name', u.full_name, 'email', trim(u.email),
           'postal_code', u.postal_code, 'prefecture', u.prefecture, 'address', u.address, 'building', u.building,
           'ship_note', c.config->>'shipNote', 'share_to', c.config->>'shareTo',
           'reply_ask', c.config->'winReply'->>(u.tier_n::text)
         ) order by u.id), '[]'::jsonb)
    into v_out
    from upd u join campaigns c on c.id = u.campaign_id
    left join campaign_tiers t on t.campaign_id = u.campaign_id and t.n = u.tier_n;
  return jsonb_build_object('ok', true, 'items', v_out);
end;
$$;

create or replace function public.gas_notice_failed(p_token text, p_ids bigint[], p_kind text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not private.check_gas_token(p_token) then return jsonb_build_object('ok', false, 'code', 'bad_token'); end if;
  if p_kind = 'win' then
    update prize_entries set win_notified_at = null,
           ship_notified_at = case when ship_mail_requested_at is not null then null else ship_notified_at end
     where id = any(p_ids);
  else
    update prize_entries set ship_notified_at = null where id = any(p_ids);
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier
              and (win_mail_requested_at is not null or win_notified_at is not null)) then
    return jsonb_build_object('ok', false, 'code', 'notified');
  end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

revoke all on function public.admin_request_mails(text, integer, text) from public, anon;
grant execute on function public.admin_request_mails(text, integer, text) to authenticated;
revoke all on function public.gas_win_notices(text) from public, anon, authenticated;
revoke all on function public.gas_notice_failed(text, bigint[], text) from public, anon, authenticated;
grant execute on function public.gas_win_notices(text) to anon;
grant execute on function public.gas_notice_failed(text, bigint[], text) to anon;

commit;

select (select count(*) from information_schema.columns where table_name = 'prize_entries' and column_name in ('win_mail_requested_at','ship_mail_requested_at')) as req_cols,
       (select count(*) from pg_proc where proname = 'admin_request_mails') as req_func;
