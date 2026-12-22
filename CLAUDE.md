# 基本方針

本プロジェクトは、以下の２つのgitリポジトリから構成されている。

- fmruby-core
- frmuby-graphics-audio

ビルドはそれぞれのリポジトリで行う。

AI エージェントの作業の決まり (任せ方・確認の絞り方・ユーザが決めること・公開物に入れないもの ほか) は doc/agent_workflow.md。

## fmruby-core

fmruby-core/CLAUDE.md を参照する

## fmruby-graphics-audio

fmruby-graphics-audio/CLAUDE.md を参照する

# コミットの書き方 (全リポジトリ共通)

規約の正は fmruby-core/CLAUDE.md の「コミット規約」節。この直下のリポジトリ
(tools/ ほか) と fmruby-graphics-audio も同じ書き方にする: 件名は
`<種類>(<場所>): <要約>` で、種類は feat / fix / docs / refactor / perf / test /
build / chore の 8 つ。一覧で見て何に何をしたかが一目で分かる要約にし、段の
略称 (K3b・T6・W1 など) を件名に置かない (2026-11-11)。

# 時間も資源 (確認は必要十分に)

作業の時間も資源として扱う。確認・試験・比較は、その段の判断に要る最小のものだけ
行い、効率よく進める (2026-12-12 ユーザ)。

- 指示書・計画は、書く時点で確認を絞る。判断に要る 1 つを決め、それ以外は書かない
  (傾きが見えたら回数を打ち切る、比べの相手は記録の値を使う、変えた所が効く道具だけ流す)。
- 前後の比較・画面の画素比べ・重い回帰 (`regress:screens`・`:run`・`:size`) は、
  変更がそれに効くときだけ。全部はまとまりの終わりかリリースの前に 1 回。
- 見込みが 30〜45 分を超える確認は、始める前に削る。

# 回帰の確認 (まずこれ)

変更の確認は、**先に fmruby-core の回帰の道具** (`rake regress` ほか、
一覧は fmruby-core/CLAUDE.md の「テスト」、使い方は
fmruby-core/doc/regression/usage.md) を流し、要約を読んで落ちたものだけ
見る。下の MCP ツールで sim・実機を手で動かすのは、道具が受け持たない
確認 (新しい画面の目視、実機の操作、耳・目での確認) のときに限る。

# 検証ツール (MCP サーバ fmrb)

sim・実機の検証操作は MCP サーバ **fmrb** (tools/mcp/、リポジトリ直下の
.mcp.json で登録済み) のツールを使う。**手順と注意は各ツールの description に
書いてある**ので、ここには載っていない細部はまずそちらを読む。導入・一覧は
tools/mcp/README.md、経緯は doc/mcp_tools/。

| 対象 | ツール |
|---|---|
| シリアル + flash (S3/Tab5) | serial_start / serial_log / serial_stop / flash / board_power (USB ホスト PC のポートの電源) |
| Tab5 遠隔 (WiFi) | tab5_ip / tab5_screenshot / tab5_input / tab5_app / tab5_fs |
| Linux sim | sim_up / sim_down / sim_screenshot / sim_input / sim_app |
| ブラウザ版 (wasm) | web_up / web_down / web_screenshot / web_input / web_app / web_fs / web_reload |
| ネイティブ版 (Linux の 1 プロセス、sim と同時可、`machine` で機種の定義) | native_up / native_down / native_screenshot / native_input / native_app |

運用の決まりごと (ポートの排他と開きっぱなし、flash 時の capture 退避、
sim の偽グリーン遮断・3 コンテナ一括・解像度持ち越しの自己修復、Tab5 の
IP 解決) は**サーバがコードで守る**。手でやり直さない。

CLI (tools/ 直下のスクリプト群) は従来どおり残っており、MCP の無い環境や
ad-hoc な組み合わせ (ログの複雑な grep、パイプ) ではそのまま使える。
以下の節は、MCP ツールの description に**載っていない**知識だけを残す。

ブラウザ版 (wasm) は `web_*` ツールで操作する (開発サーバとブラウザは
web_up が面倒を見る。ページが命令を取りに来る形で、実体は
`tools/fmrb_web.rb` — shell から同じことができる。
`ruby tools/fmrb_web.rb --help`、経緯は
fmruby-core/doc/wasm/report/drive_tool.md)。

# Linux シミュレーションの検証

sim_up で起動 (最初の 1 枚が返る) → sim_input / sim_app / sim_screenshot で
操作と確認 → sim_down で片付け。実行前に両リポジトリのビルド
(rake build:linux) が済んでいること。fmruby-core の sim は `build-linux/` に
作る (ESP32 の `build/` とは別。実機用に作っても消えない)。**ソースより古い
ビルドは sim_up・native_up・web_up (と dev_run_check.sh・fmrb_native.rb up・
rake wasm:serve) が断り**、新しいファイルと作り直すコマンドを出す
(そのまま起動するなら allow_stale: true / STALE_OK=1。仕組みは
fmruby-core/doc/regression/usage.md 2.1)。

## かな入力の検証 (sim 特有の細部)

- かなモードの on/off は `key ctrl+space` (どの配列でも効く) か
  `key zenkaku` (jp 配列のときだけ。US 配列では `` ` `` の実キーなので
  奪わない)。ひらがな⇔カタカナは `key katakana` (0x88。JIS のみ) か
  **指示器のクリック**。半角/全角と Ctrl+Space は修飾キーを見ない
  (off へ必ず戻れるようにするため)。
- **モード表示と切替 (クリック)**: エディタのステータス行右端の
  `[A]/[あ]/[ア]` と、デスクトップのメニューバー右 (空きメモリ表示の左) の
  指示器。**どちらもクリックで A→あ→ア→A と巡回する**。指示器は
  language=ja なら起動時から出る (en ではかなモードを一度使うまで出ない)。
- **sim の GUI で実キーボードの半角/全角・カタカナキーは効かない**。X11 が
  この 2 キーを押しっぱなし扱いにするため sdl2-display で捨てている。
  GUI で手で操作するときは Ctrl+Space か指示器のクリック。実機 (USB HID)
  では普通に効く。注入の `key zenkaku` は別経路なので従来どおり動く。
- かなモード中は `text` がローマ字入力になる (`text "kya"` → きゃ)。
  ローマ字合成はレイアウトに依存しない (a-z の scancode は US/JP 共通)。
  ログで確かめるなら `docker logs fmruby_core | grep "kana mode"`。
- `text` / `key` の文字→キー変換はファームウェアの変換表
  (fmruby-core/main/drivers/usb/fmrb_keymap.c) を読んで逆引きし、配列は
  config/boards/linux/system_conf.toml の `keyboard_layout` に追従する。
  記号を打つときはこれが効く。

## 音の確認 (ヘッドレスでもできる)

**スピーカーに出さなくても、音は数値で確認できる**。経路が 2 つある
(いずれも CLI のまま)。

### 内蔵音源 (APU) の音を波形で見る

```
ruby tools/fmrb_audio_probe.rb [--duration 秒] [--dump out.wav]
```

- graphics-audio が共有メモリのリングに書いた合成済みの音を読む。
  ピーク・RMS・音のあった窓数を出す。`--dump` で WAV に落とせば
  周波数解析して音高まで測れる。
- ヘッドレス (SDL dummy) でも読める。**音が鳴っているか / 複数の声が
  同時に出ているか**の判定はこれで足りる。

### 外部 MIDI 出力 (シリアル) をバイト列で見る / GM 音源で鳴らす

```
# 1. 受け皿を先に起動する (FIFO fmruby-core/midi_out.fifo をこのツールが作る)
ruby tools/fmrb_midi_monitor.rb [--hex] [--log out.jsonl] [--duration 秒]

# 2. 別途 sim を起動し、MIDI アプリで出力先を serial に切り替える
#    (sim_up → sim_app で /app/demo/midi_apu.app.rb を起動 → 「7 Out」で
#     out: serial、「1 Scale」等でモニタにバイト列が出る)
```

- 出力例: `note on ch1 C4 vel=100 [90 3C 64]` (到着時刻つき)。
  **テンポや音符間隔はこの到着時刻で実測できる** (波形より正確)。
- **GM 音源で実際に鳴らす**なら `--fluidsynth --soundfont /usr/share/sounds/sf2/FluidR3_GM.sf2`。
  WSL2 では ALSA シーケンサが無いので fluidsynth のコマンドシェルに流して
  PulseAudio で鳴らす形。パッケージは `sudo apt-get install -y fluidsynth
  fluid-soundfont-gm` (sudo が要るのでユーザに依頼する)。ホストに入れたく
  なければ `docker compose -f docker-compose.yml -f docker-compose.wsl.yml
  -f docker/midi/docker-compose.midi.yml up -d` (midi-gm サービスが同じことをする)。
- **モニタを起動していなくても core 側は詰まらない** (FIFO は O_NONBLOCK。
  後からモニタを起動すると溜まった分が読める)。
- 詳細と経緯は `fmruby-core/doc/midi/report/p5s.md`。

## 仕組みと注意

- 画面: graphics-audio が POSIX SHM /fmrb_display に RGB332 ダブルバッファを公開
  (fmruby-core/components/fmrb_wire/include/shm_display.h)。大きさは Retro 320x240、
  Modern 426x240 で、Modern は高解像度の全画面アプリ (エディタの全画面、
  `fullscreen_hires = true` のアプリ) が上にいる間だけ 640x360 になる
  (sim_screenshot の大きさも sim_input の座標も同じ)。
  実機の P4-Nano は既定が 640x360 の画面 (Tab5 は 426x240。端末の
  /etc/system_conf.toml が残るので、焼き直しても前の設定のまま)。sim の Modern は
  426x240 のままで、640x360 は `fmruby-core/flash/etc/system_conf.toml` の
  display_width/height を書き換えて選べる (rake build:linux で既定に戻る。sim_up が設定の値で照合し、
  graphics-audio の持ち越しは自分で起こし直す)。640x360 の画面では、宣言
  (`fullscreen_hires`・`fullscreen_any_size`) の無い全画面のアプリの間だけ
  426x240 に切り替わる (fmruby-core/doc/reference/fullscreen_hires.md)。
- 入力: sdl2-display が Unix DGRAM ソケット /var/run/fmrb/fmrb_inject を bind し、
  受信したパケット ([type][len16][payload]、fmrb_hid_event.h) を通常の入力ストリームへ
  転送する。実 SDL イベントと注入イベントは同一経路で直列化される。
- **入力は 3 ホップある**: sdl2-display → **graphics-audio (中継。
  main/input_linux/input_handler_ipc.c が fmrb_input_socket のサーバで、
  型ごとの switch。知らない型はここで捨てられる)** → core
  (main/drivers/usb/usb_task_linux.c)。新しいイベント型を足すときは
  **ヘッダ 1 つ (fmruby-core/components/fmrb_wire/include/fmrb_hid_event.h)
  とこの switch の 2 箇所**。
  届かないときは 3 つのコンテナのログを全部見る。
- 線の形のヘッダ (リンクのプロトコル・フレーム・COBS・版・HID イベント・共有メモリ) は
  **fmruby-core/components/fmrb_wire/include の 1 か所だけ**。graphics-audio は
  CMake で隣の fmruby-core を直接 include し (ビルドのコンテナには読み取り専用で
  mount)、sdl2-display はイメージを作るときに compose の `additional_contexts` で
  そこから取り込む。写しを作らない。足し忘れ・写しの残りは fmruby-core の
  `rake wire:check` (`rake test`・`rake regress` に入っている) が止める。
- sdl2-display/main.c (と、イメージに取り込む shm_display.h・fmrb_hid_event.h) を
  変更した場合は `docker compose build sdl2-display` が必要 (sim_up は古いイメージを
  見つけると止まる)。
- ヘッドレス検証で確認できないもの: **音の善し悪し (官能評価)**、NTSC 実出力、
  実機挙動、実タッチ (Tab5 のタッチは相対移動)。これらはユーザが確認する。

## sim のハング/クラッシュ調査 (gdb を後から当てる)

core がログを出さなくなった・固まった、というときは**再起動する前に**
ハング中のプロセスへ gdb を当てて全スレッドの backtrace を取る。Linux sim
最大の強み (実機ではできない事後解析) なので、状態を捨てないこと。

```
# 1. コンテナ内の PID を確認 (通常 101。1 と 7 は init/sh)
docker exec fmruby_core bash -c "ps aux | grep fmruby-core.elf"

# 2. 同じ PID 名前空間にデバッグ用コンテナを同居させて attach
docker run --rm -u root --pid=container:fmruby_core --cap-add=SYS_PTRACE \
  -v $(pwd)/fmruby-core:/project ghcr.io/family-mruby/fmruby-esp32-build:v5.5.4 \
  bash -c "gdb -batch -ex 'set pagination off' \
    -ex 'set sysroot /proc/101/root' \
    -ex 'file /project/build-linux/fmruby-core.elf' -ex 'attach 101' \
    -ex 'thread apply all bt 14'"
```

- ptrace はコンテナ内 (root でも) 封じられているため、`--pid=container:` +
  `--cap-add=SYS_PTRACE` の**別コンテナ同居**が唯一の経路。attach は
  非破壊で、detach 後プロセスは続行する。
- **`set sysroot /proc/<PID>/root` が肝**。相手コンテナの libc を /proc
  経由で読ませないとシンボルが出ず、FreeRTOS タスクの巻き戻しが
  0xa5a5... (スタックフィル) で切れる。ELF は `file` で明示する。
- FreeRTOS Linux ポートの読み方: ほぼ全スレッドが event_wait
  (prvSuspendSelf) で眠っているのが正常。見るべきは **FreeRTOS の待ちで
  ないもの** — pthread_mutex / futex / glibc 内部ロックで止まっている
  スレッドと、`<signal handler called>` を挟んで suspend されたスレッド
  (= 何かを保持したまま preempt された疑い)。この組が揃えば優先度逆転
  (実例と機序: fmruby-core/doc/reference/sim_log_deadlock.md)。
- graphics-audio 側も同じ手が使える (`--pid=container:fmruby_graphics_audio`、
  ELF は fmruby-graphics-audio/build-linux のもの)。

# 実機の検証 (S3 / Tab5)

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

## 注意

- 実機の UI 操作: **Modern (Tab5) は tab5_* ツールで Claude が自律操作
  できる**。S3 (Retro) は不可 (debugd が BLE のみ、remote desktop なし)。
  Retro で操作が要る検証は Linux sim で行うか、ユーザに操作を依頼して
  シリアルで結果を観測する。
- ビルドの置き場: fmruby-core も graphics-audio も sim は `build-linux/`、
  ESP32 は `build/` (2026-11-17 から別々。linux⇔esp32 の切り替えに
  `rake clean_all` は要らない)。`rake clean_all` は ESP32 の分だけを消す
  (sim は `rake clean:linux`、core のブラウザ版は `rake clean:web`)。lib/ を
  編集したら `rake clean` (全部の libmruby)。
  Spinel の生成物もビルドごとに別 (fmruby-core の main/ruby/spinel/gen/esp32・
  linux・hosted)。切り替えで作り直しは起きない (fmruby-core
  doc/regression/usage.md 2.1)。

## Tab5 遠隔 (WiFi)

tab5_app でパス起動/一覧/kill、tab5_screenshot で画面、tab5_input で操作、
tab5_fs でファイル転送。IP は tab5_ip が解決する (固定値を使わない)。
**試験のアプリ (`app/test`) は storage の像に入っていない**: 実機で使う前に tab5_fs の
`tests_push` で送り、試験のまとまりの終わりに `tests_clean` で消す (fmruby-core doc/regression/usage.md 8.2)。
put → launch が**再 flash なしの開発ループ**。
/home と /app/usr の退避・書き戻しは `ruby tools/fmrb_rd_fs.rb <IP> backup` / `restore <dir>` (鍵ごと ~/asterism_keys/devices/ へ)、焼くときは flash の `keep_home: true` か storage を焼かない `app_sync: true` (fmruby-core/doc/dev_remote_ctl/plan.md)。keep_home はシリアル (`keep_home_via: "serial"`、USB ホスト PC の端末の既定) でも WiFi でも /home と /app/usr (ストアで入れたアプリ) を残す (backup/restore も同じ)。

MCP に載せていない部分:

- `ruby tools/fmrb_rd_fs.rb <IP>` の**対話モード** (FTP 風:
  cd/lcd/ls/get/put/pull/push/cat/launch/ps。端末側と PC 側に別々の
  カレントディレクトリ。対話モードの rmr は確認を求める)。
- curl 直叩き: `POST /app/launch?path=` / `GET /app/list` /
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

# 周辺ツールの言語

本プロジェクトの周辺ツール (検証・生成・変換スクリプト) は、**可能なものは
Ruby で書く**。ビルドが Rake で回っており、実機で動く言語も Ruby (mruby /
PicoRuby) なので、道具立てを揃えるほうが読み書きしやすいため。

- 新規ツールは原則 Ruby。既存の Python ツールも、標準ライブラリだけで
  書き直せるものは Ruby へ移す (例: tools/fmrb_input.rb)。
- Python のままにしてよいのは、置き換えに外部ライブラリ相当の実装が要る
  もの: 画像処理 (Pillow を使う PNG 生成・BMP 変換)、既存の Python 資産に
  依存するもの (debugd クライアント tools/debug/fmrb_dbg_client.py とその
  利用ツール)、シリアルの RTS/DTR 制御 (pyserial を使う
  tools/fmrb_serial_capture.py。esptool 経由で pyserial は既にホスト依存)。
- コンテナ内で実行する部分は、そのイメージに入っている言語に合わせる
  (ESP-IDF イメージには python3 はあるが ruby は無い)。
