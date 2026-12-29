# Tab5 遠隔 (WiFi)

tab5_app でパス起動/一覧/kill、tab5_screenshot で画面、tab5_input で操作、
tab5_fs でファイル転送。IP は tab5_ip が解決する (固定値を使わない)。
**試験のアプリ (`app/test`) は storage のイメージに入っていない**: 実機で使う前に tab5_fs の
`tests_push` で送り、試験のまとまりの終わりに `tests_clean` で消す (fmruby-core doc/regression/usage.md 8.2)。
put → launch で、書き込み直さずにアプリを試せる。
/home と /app/usr の退避・書き戻しは `ruby tools/fmrb_rd_fs.rb <IP> backup` / `restore <dir>` (鍵ごと ~/asterism_keys/devices/ へ)、書き込むときは flash の `keep_home: true` か storage を書き込まない `app_sync: true` (fmruby-core/doc/dev_remote_ctl/plan.md)。keep_home はシリアル (`keep_home_via: "serial"`、USB ホスト PC の端末の既定) でも WiFi でも /home と /app/usr (ストアで入れたアプリ) を残す (backup/restore も同じ)。

MCP に載せていない部分:

- `ruby tools/fmrb_rd_fs.rb <IP>` の**対話モード** (FTP 風:
  cd/lcd/ls/get/put/pull/push/cat/launch/ps。端末側と PC 側に別々の
  カレントディレクトリ。対話モードの rmr は確認を求める)。
- curl で直接呼ぶ: `POST /app/launch?path=` / `GET /app/list` /
  `POST /app/kill?pid=`、fs 系は `/fs/list` `/fs/get` `/fs/put` `/fs/del`
  `/fs/mkdir`。開発のビルド (`FMRB_DEV_REMOTE_CTL`、既定 ON) は無認証。
  リリースのビルドは端末の Config > 遠隔操作 が ON (OFF にするまで、再起動しても残る)
  で、PC を一度登録したときだけ通る (登録は Config の同じ行を「PCを登録」に進めて
  番号が出ている間に `ruby tools/fmrb_rd_fs.rb <IP> pair <番号>`) (トークンは ~/.config/fmrb/、MCP は tab5_ip の pair_code、curl は
  `-H "X-Fmrb-Token: <token>"`)。計画・経緯は `fmruby-core/doc/dev_remote_ctl/plan.md`
  と `fmruby-core/doc/remote_guard/plan.md`。
- tab5_input のキーが足りないときは fmrb_rd_input.rb 冒頭の SCAN 表
  (HID Usage ID) に追記する (modifier は ctrl+ プレフィックス、LCTRL=0x04)。
- **ログはこの経路に載っていない** (クラッシュ時は WiFi ごと落ちる)。
  crash/boot ログはシリアル (serial_start / serial_log) で取る。
