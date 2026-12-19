-- 当選のお知らせを自動にする（2026-12-20 Kakeru依頼「当選の連絡と発送の手順を決める」「当選のお知らせを自動にする」）
--
--   1) prize_entries に win_notified_at（当選メールを送った日時）・ship_notified_at（発送のお知らせメールを送った日時）
--   2) Google Apps Script（sauna-rally/gas/）が5分ごとに呼ぶ RPC
--        gas_win_notices(p_token)            … まだ送っていない当選・発送のお知らせを取り出し、その場で「送った」にする（最大50件）
--        gas_notice_failed(p_token, p_ids, p_kind) … 送れなかった分を「まだ送っていない」に戻す（次の回でもう一度送る）
--      トークンの照合は private.check_gas_token(text)（お問い合わせ通知のマイグレーション 2026-12-20-contact-notify.sql で作る）。
--      → このファイルは、そのマイグレーションの「あと」に流す。
--   3) 抽選のやり直し（admin_reset_draw）は、当選メールを送ったあとは止める（送った人に「やっぱり落選」にならないように）
--   4) 当選者をまとめて「発送済み」にする admin_ship_all(p_campaign, p_tier)（BSから発送完了の連絡を受けたとき用）
--   5) 当選メールで返信をお願いすること（campaigns.config.winReply：特典の数ごと）。雲上整眠の30個（雲上整眠セット）はマットレスのサイズを聞く
--      （応募規約 terms.html 4章「返信が必要な場合、期限までに返信がないと無効」・画面の注記「サイズは当選後に選ぶ」に合わせる）
begin;

alter table public.prize_entries add column if not exists win_notified_at  timestamptz;
alter table public.prize_entries add column if not exists ship_notified_at timestamptz;

-- 2) GAS用：送るお知らせを取り出す（取り出した時点で送ったことにする。送れなかった分は gas_notice_failed で戻す）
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
    -- 当選（won・shipped）でまだ当選メールを送っていないもの、または発送済みで発送のお知らせを送っていないもの
    select e.id,
           case when e.win_notified_at is null and e.drawn_at is not null and e.status in ('won','shipped') then 'win' else 'ship' end as nkind
      from prize_entries e
     where coalesce(trim(e.email), '') <> ''
       and ((e.win_notified_at is null and e.drawn_at is not null and e.status in ('won','shipped'))
         or (e.ship_notified_at is null and e.status = 'shipped'))
     order by e.id
     limit 50
     for update skip locked
  ), upd as (
    update prize_entries e
       set win_notified_at  = case when pick.nkind = 'win' then now() else e.win_notified_at end,
           -- 当選メールより先に発送済みになっていたら、当選メール1通で発送も知らせる
           ship_notified_at = case when e.status = 'shipped' then now() else e.ship_notified_at end
      from pick
     where e.id = pick.id
    returning e.*, pick.nkind
  )
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', u.id, 'kind', u.nkind, 'shipped', u.status = 'shipped',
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

-- GAS用：送れなかったお知らせを「まだ送っていない」に戻す。p_kind は 'win' か 'ship'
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
           ship_notified_at = case when status = 'shipped' then null else ship_notified_at end
     where id = any(p_ids);
  else
    update prize_entries set ship_notified_at = null where id = any(p_ids);
  end if;
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

-- 3) 抽選のやり直し：当選メールを送ったあとは止める
create or replace function public.admin_reset_draw(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and win_notified_at is not null) then
    return jsonb_build_object('ok', false, 'code', 'notified');
  end if;
  update prize_entries set status = 'applied', drawn_at = null
   where campaign_id = p_campaign and tier_n = p_tier and status in ('won','lost');
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'code', 'reset', 'count', v_n);
end;
$$;

-- 4) 当選者（全員プレゼントは応募済み）をまとめて発送済みにする
create or replace function public.admin_ship_all(p_campaign text, p_tier integer)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare v_n integer;
begin
  if not is_admin() then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  update prize_entries set status = 'shipped', shipped_at = coalesce(shipped_at, now())
   where campaign_id = p_campaign and tier_n = p_tier
     and (status = 'won' or (kind = 'gift' and status = 'applied'));
  get diagnostics v_n = row_count;
  return jsonb_build_object('ok', true, 'count', v_n);
end;
$$;

revoke all on function public.gas_win_notices(text) from public, anon, authenticated;
revoke all on function public.gas_notice_failed(text, bigint[], text) from public, anon, authenticated;
-- GASは公開キー（anon）で呼ぶ。中でトークンを照合する
grant execute on function public.gas_win_notices(text) to anon;
grant execute on function public.gas_notice_failed(text, bigint[], text) to anon;
revoke all on function public.admin_ship_all(text, integer) from public;
grant execute on function public.admin_ship_all(text, integer) to authenticated;

-- 5) 雲上整眠：30個の当選者にマットレスのサイズを聞く
update public.campaigns
   set config = config || jsonb_build_object('winReply', coalesce(config->'winReply', '{}'::jsonb) || jsonb_build_object('30',
         'マットレスフロートのご希望のサイズを、このメールに返信してお知らせください。当選のご連絡から14日以内にお返事がない場合は、当選を無効にすることがあります。')),
       updated_at = now()
 where id = 'unjo-seimin-2027';

commit;

select (select count(*) from information_schema.columns where table_name = 'prize_entries' and column_name in ('win_notified_at','ship_notified_at')) as notice_cols,
       (select count(*) from pg_proc where proname in ('gas_win_notices','gas_notice_failed','admin_ship_all')) as funcs;
