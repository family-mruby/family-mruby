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

# 文章の書き方 (公開の文書・画面・コメント・会話のすべて)

- **事実を淡々と書く。** 「違いは〜だけです」「迷ったら」のような誇張・強調・呼びかけを入れない。 <!-- wording:ok -->
- **定着したカタカナ語・英語を無理に日本語へ直訳しない** (version は「バージョン」。「版」としない)。
- 語の表と例は doc/agent_workflow.md の 10 章。コミットの前に
  `ruby tools/wording_check.rb <リポジトリ>` を流し、0 件にする (2026-12-29 ユーザ)。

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
以下の節に残すのは、毎回知っておく決まりだけ。手順と細部は doc/verification/ に
置き、要るときに読む (このファイルは 200 行以内に保つ、2026-12-26)。

ブラウザ版 (wasm) は `web_*` ツールで操作する (開発サーバとブラウザは
web_up が面倒を見る。ページが命令を取りに来る形で、実体は
`tools/fmrb_web.rb` — shell から同じことができる。
`ruby tools/fmrb_web.rb --help`、経緯は
fmruby-core/doc/wasm/report/drive_tool.md)。

# Linux シミュレーションの検証

手順はスキル **sim-verify** (起動 → 操作 → 確認 → 片付け)。実行前に両リポジトリの
`rake build:linux` を済ませる。**ソースより古いビルドは sim_up・native_up・web_up が断り**、
作り直すコマンドを出す (仕組みは fmruby-core/doc/regression/usage.md 2.1)。

- **固まった・ログが止まったときは、再起動する前に gdb を当てる** (状態を捨てない)。
  手順は doc/verification/sim_hang_gdb.md。
- **core と描画側の間の通信のヘッダは fmruby-core/components/fmrb_wire/include の
  1 か所だけ**。写しを作らない (`rake wire:check` が止める)。入力イベントの型を足すときは
  `fmrb_hid_event.h` と graphics-audio の中継 (main/input_linux/input_handler_ipc.c) の
  switch の 2 箇所。
- sdl2-display/main.c (と、イメージに取り込む shm_display.h・fmrb_hid_event.h) を変えたら
  `docker compose build sdl2-display`。
- かな入力の打ち方は doc/verification/sim_kana.md、画面の大きさと入力の経路は
  doc/verification/sim_internals.md。
- 音は数値で確認できる: doc/verification/audio.md (波形・MIDI のバイト列)。
- ヘッドレスで確認できないもの: **音の善し悪し**、NTSC 実出力、実機挙動、実タッチ。
  これらはユーザが確認する。

# 実機の検証 (S3 / Tab5)

手順はスキル **device-flash** (焼く・シリアル・ログの読み方) と **tab5-remote** (WiFi の
遠隔操作)。細部は doc/verification/serial_flash.md (シリアル・USB の接続・
ログの読み方) と doc/verification/tab5_remote.md。

- **Tab5 はシリアルのポートを開くだけでリブートする** (`--no-reset` でも)。serial_start で
  開きっぱなしにし、読むために開き直さない。S3 は `--no-reset` で稼働中に付けられる。
- ユーザがログモニタを繋いでいると flash は失敗する (サーバは自分の capture しか管理しない)。
- ターゲットは FMRB_HW_TARGET で、コマンドライン > fmruby-core/.env (この PC の設定、git に
  入らない) > fmruby-core/config/build.env (既定) の順に効く。
- **/home はユーザの物**: 焼くときは storage を焼かない `app_sync: true` か、残す
  `keep_home: true`。どちらも無い全体の書き込みは /home と /app/usr を消す。
- ボードが /dev に見えないときは **Claude が自分で** fmruby-core の `rake attach` を実行する。
  初めて繋ぐ機器だけは Windows の管理者権限で `usbipd bind` が要るのでユーザに依頼する。
- 実機の UI 操作: **Modern は tab5_* ツールで Claude が自律操作できる**。S3 (Retro) は不可
  (sim で行うか、ユーザに操作を依頼してシリアルで見る)。
- **ログは WiFi の経路に載っていない** (クラッシュ時は WiFi ごと落ちる)。crash/boot ログは
  シリアルで取る。ブートの健全性は `Guru|abort` が 0 件であること。
- ビルドの置き場: fmruby-core も graphics-audio も sim は `build-linux/`、
  ESP32 は `build/` (2026-11-17 から別々。linux⇔esp32 の切り替えに
  `rake clean_all` は要らない)。`rake clean_all` は ESP32 の分だけを消す
  (sim は `rake clean:linux`、core のブラウザ版は `rake clean:web`)。lib/ を
  編集したら `rake clean` (全部の libmruby)。
  Spinel の生成物もビルドごとに別 (fmruby-core の main/ruby/spinel/gen/esp32・
  linux・hosted)。切り替えで作り直しは起きない (fmruby-core
  doc/regression/usage.md 2.1)。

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
