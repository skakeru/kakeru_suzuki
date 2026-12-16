-- 2026-12-16 施設QRの鍵を作り直す（確定版のQRを出す前に1回だけ）
-- 以前の鍵は qr-keys.json として公開されていたので、すべての施設の鍵を新しい乱数にする。
-- 実行すると、これまでに印刷・配布したQR（テスト用を含む）はすべて使えなくなる。QR POP（qr.html）を設定ページと同じブラウザで開いて出し直すこと。
-- ※ 実行するたびに鍵が変わる。確定版のQRを出したあとは流さないこと。
update public.facility_keys
   set qr_key = substr(translate(encode(extensions.gen_random_bytes(12), 'base64'), '+/=', 'xyz'), 1, 8);
