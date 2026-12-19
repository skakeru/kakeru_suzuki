-- 2026-12-20 運営メンバーのデモ：担当キャンペーンでは期間外（開始前）でも景品に応募できる。
-- 開始前の応募は、設定ページの「開始前に押したテストのスタンプを消す」（admin_clear_test_stamps）で一緒に消える。
-- 一般の人は今までどおり期間内だけ。

create or replace function public.apply_prize(p_campaign text, p_tier integer, p_survey jsonb default null, p_consent boolean default null)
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
  v_share text;
begin
  if v_uid is null or coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false) then
    return jsonb_build_object('ok', false, 'code', 'need_login');
  end if;
  select * into v_c from campaigns where id = p_campaign;
  if not found then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  select * into v_t from campaign_tiers where campaign_id = p_campaign and n = p_tier;
  if not found or v_t.kind not in ('gift','lottery') then return jsonb_build_object('ok', false, 'code', 'not_applicable'); end if;
  if not v_c.apply_open then return jsonb_build_object('ok', false, 'code', 'apply_closed'); end if;
  -- 2026-12-20 そのキャンペーンの運営メンバー（is_campaign_admin）は期間外でもデモで応募できる。開始前の応募は admin_clear_test_stamps で消す
  if (now() < v_c.starts_at or now() > coalesce(v_c.apply_until, v_c.ends_at)) and not public.is_campaign_admin(p_campaign) then
    return jsonb_build_object('ok', false, 'code', 'out_of_period');
  end if;
  if exists (select 1 from prize_entries where campaign_id = p_campaign and tier_n = p_tier and user_id = v_uid) then
    return jsonb_build_object('ok', false, 'code', 'already');
  end if;
  select count(*) into v_n from stamps where user_id = v_uid and campaign_id = p_campaign;
  if v_n < v_t.n then return jsonb_build_object('ok', false, 'code', 'not_enough', 'stamps', v_n); end if;

  -- 応募者情報の提供先（キャンペーン設定の shareTo）があるときは、同意（p_consent=true）がないと応募できない。
  -- 同意した日時と、そのときの提供先を応募に残す（2026-12-20）
  v_share := nullif(trim(coalesce(v_c.config->>'shareTo', '')), '');
  if v_share is not null and p_consent is not true then
    return jsonb_build_object('ok', false, 'code', 'need_consent');
  end if;

  -- プロフィール（マイページの「プロフィール編集」で入力、上の「プロフィール」の節）。お名前・電話・郵便番号・都道府県・住所が必要
  select to_jsonb(p) into v_p from profiles p where p.user_id = v_uid;
  if v_p is null or coalesce(trim(v_p->>'full_name'), '') = '' or coalesce(trim(v_p->>'postal_code'), '') = ''
     or coalesce(trim(v_p->>'prefecture'), '') = ''
     or coalesce(trim(v_p->>'address'), '') = '' or coalesce(trim(v_p->>'phone'), '') = '' then
    return jsonb_build_object('ok', false, 'code', 'need_profile');
  end if;

  insert into prize_entries (campaign_id, tier_n, user_id, stamps_count, kind, full_name, full_name_kana, postal_code, prefecture, address, building, phone, email, survey, consent_share_to, consent_at)
  values (p_campaign, p_tier, v_uid, v_n, v_t.kind, trim(v_p->>'full_name'), nullif(trim(v_p->>'full_name_kana'), ''),
          trim(v_p->>'postal_code'), trim(v_p->>'prefecture'), trim(v_p->>'address'), nullif(trim(v_p->>'building'), ''), trim(v_p->>'phone'),
          coalesce(nullif(trim(v_p->>'email'), ''), (select email from auth.users where id = v_uid)),
          case when jsonb_typeof(p_survey) = 'object' and length(p_survey::text) <= 8000 then p_survey end,
          v_share, case when v_share is not null then now() end)
  returning id into v_id;
  return jsonb_build_object('ok', true, 'code', 'applied', 'id', v_id);
end;
$$;
revoke all on function public.apply_prize(text, integer, jsonb, boolean) from public;
grant execute on function public.apply_prize(text, integer, jsonb, boolean) to authenticated;

create or replace function public.admin_clear_test_stamps(p_campaign text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_start timestamptz;
  v_s integer; v_p integer; v_e integer;
begin
  if not is_campaign_admin(p_campaign) then return jsonb_build_object('ok', false, 'code', 'not_admin'); end if;
  select starts_at into v_start from campaigns where id = p_campaign;
  if v_start is null then return jsonb_build_object('ok', false, 'code', 'unknown_campaign'); end if;
  delete from stamps where campaign_id = p_campaign and stamped_at < v_start;
  get diagnostics v_s = row_count;
  delete from perk_receipts where campaign_id = p_campaign and received_at < v_start;
  get diagnostics v_p = row_count;
  delete from checkin_attempts where campaign_id = p_campaign and at < v_start;
  -- 2026-12-20 開始前に運営がデモで応募した分も消す
  delete from prize_entries where campaign_id = p_campaign and applied_at < v_start;
  get diagnostics v_e = row_count;
  return jsonb_build_object('ok', true, 'stamps', v_s, 'perks', v_p, 'entries', v_e);
end;
$$;
revoke all on function public.admin_clear_test_stamps(text) from public, anon;
grant execute on function public.admin_clear_test_stamps(text) to authenticated;
