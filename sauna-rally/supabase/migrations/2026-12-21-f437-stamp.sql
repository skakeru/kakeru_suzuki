-- 2026-12-21 天然温泉 湯屋天神（f437）のスタンプをロゴ入りにする（Kakeru指定のロゴ画像）。f436 と一緒に実行
update public.facilities set stamp = 'img/stamps/f436.webp', updated_at = now() where id = 'f436';
update public.facilities set stamp = 'img/stamps/f437.webp', updated_at = now() where id = 'f437';
