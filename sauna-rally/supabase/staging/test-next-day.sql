-- ステージングだけの道具：自分の記録を1日前にずらし、「次の日に来た」ことにする（1日1回の来店スタンプを、その場で続けて試すため）
create or replace function staging.test_next_day()
returns jsonb language plpgsql security definer set search_path = '' as $$
declare v_uid uuid := auth.uid();
begin
  if v_uid is null then return jsonb_build_object('ok', false, 'code', 'not_signed_in'); end if;
  -- 一度遠くへずらしてから戻す（1日ずつずらすと、続いた日の行どうしが一意の索引に当たるため）
  update staging.visits set visit_date = visit_date + 100000 where user_id = v_uid;
  update staging.visits set visit_date = visit_date - 100001, visited_at = visited_at - interval '1 day' where user_id = v_uid;
  update staging.stamps set stamp_date = stamp_date - 1, stamped_at = stamped_at - interval '1 day' where user_id = v_uid;
  return jsonb_build_object('ok', true);
end;
$$;
revoke all on function staging.test_next_day() from public, anon;
grant execute on function staging.test_next_day() to authenticated;
