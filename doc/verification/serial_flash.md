# シリアル・flash・ログの細部

## flash とシリアルログ

serial_start でシリアルを開きっぱなしにし、serial_log で読む。flash は
ビルド済み firmware を焼き、capture の退避・再開・ブート要約まで自動で行う
(ビルド自体は各リポジトリで rake build:esp32。ターゲットは FMRB_HW_TARGET で、
コマンドライン > fmruby-core/.env (この PC の設定、git に入らない) >
fmruby-core/config/build.env (git に入っている既定) の順に効く)。

- **シリアルの機種差 (2026-08-29 実測)**: Tab5 (USB-Serial-JTAG 内蔵) は
  **ポートを開くだけでチップがリブートする** (`rst:0x17`。`--no-reset` でも
  避けられない)。よって Tab5 では「稼働中を横から覗く」は不可能で、
  開きっぱなし運用が唯一の観測手段。しかも `reset: false` の方がバナーから
  採れる (`reset: true` は 2 回目のリセットの USB 再列挙でバナーを失う)。
  S3 (外付け USB-UART ブリッジ) は従来どおりで、`--no-reset` なら稼働中に
  attach できる。
- ユーザのログモニタとの排他は残る: サーバは自分の capture しか管理しない
  ので、ユーザがモニタを繋いでいると flash は失敗するし、逆にユーザが
  モニタを繋ぐとボードがリセットされる (POWERON としてログに出る)。
- ボードが /dev に見えないときは、**Claude が自分で** fmruby-core で `rake attach`
  を実行する (powershell.exe 経由の `usbipd attach --wsl`。数秒後に /dev/ttyACM* が出る)。
  自分で通るのは**一度 usbipd で共有 (bind) 済みの機器に限る**。初めて繋ぐ機器は
  Windows の管理者権限で `usbipd bind` が要るので、そのときだけユーザに依頼する。
  `VIDPID` (fmruby-core/.env、無ければ config/build.env) に対象の VID:PID が入っていることも確かめる。
  ボードが LAN の USB ホスト PC (Linux) に挿してあるときは、fmruby-core/.env
  (git に入らない) の `USB_HOST` があれば `rake attach` が usbip でそちらから借りる
  (Windows を通らないのでユーザの操作は要らない)。ポートの電源の入れ直し (本物の
  POWERON) は MCP の `board_power` か `rake remote:power_cycle`。一覧は
  `ruby fmruby-core/tools/fmrb_remote_usb.rb status`、導入は
  fmruby-core/tools/remote_usb/README.md。
- usbip 越しの CH340 は遅く長い転送が化けるので、USB ホスト PC のボードは
  **ローカル** (`fmrb_remote_usb.rb local <busid>`、戻すのは `lend`) にしておくと、
  `rake flash*`・MCP の flash・serial_start/serial_log が USB ホスト PC の上で
  esptool (921600) と capture を動かす (app だけで約 70 秒。usbip の 115200 は 5〜6 分)。
  選び方は `BUSID=` か build/ のチップ。ログを CLI で見るなら `fmrb_remote_usb.rb log`。

## ログの読み方 (常設計装)

- `M1|`: ブートステップごとの内蔵 RAM スナップショット
  (`M1|ラベル|internal=..|largest=..|psram=..`)。隣接行の差分が各ステップの
  消費。アプリ起動ごとに `spawn:<名前>` 行も出る (doc/reference/internal_ram_budget.md)。
- 状態の表: ふだんは起動の約 30 秒後に 1 回だけ。10 秒ごとに出すのは端末の
  `/etc/system_conf.toml` を `uart_stats = true` にしたとき (Config の「デバッグログ」、
  再起動で効く)。今の値は出さなくても `GET /sys/info`・`/app/list` で読める。
  `fmrb_task:` が各タスクの stack high-water (Free 列、
  単調悪化なので最後の値 = セッション最悪値)、`fmrb_app:` が VM プールと
  Spinel の ExcHW (例外/catch スタック深さ)。
- 入力遅延は `spx: hid_lat` (1000 イベントごと)、GFX は `GFX STATS` (`uart_stats = true` のとき)。
- リリースのファームは、設定を読んだ後は警告とエラーしか UART に出さない
  (`uart_log = "all"` で全部。fmruby-core/doc/uart_log/plan.md)。
- ブートの健全性は crash マーカー (`Guru|abort`) 0 件と、状態の表の
  `IRAM free:` が想定値であること。
