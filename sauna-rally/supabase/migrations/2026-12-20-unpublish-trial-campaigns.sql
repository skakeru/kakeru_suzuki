-- 2026-12-20 仮掲載の2キャンペーン（星野リゾートサウナコレクション・京浜東北線）を掲載しない（下書きにする）
-- 下書きはアプリに出ない（campaign_list）。消さないので、設定ページからいつでも戻せる。
update public.campaigns set published = false, updated_at = now()
 where id in ('hoshino-sauna-collection', 'keihin-tohoku-sauna-collection');
select id, published from public.campaigns order by sort, starts_at;
