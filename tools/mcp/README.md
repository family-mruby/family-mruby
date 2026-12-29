# fmrb-mcp — Family mruby の開発ツールを MCP サーバとして提供する

シリアルと flash (P1)、Tab5 の WiFi 遠隔 (P2)、Linux sim (P3)、
ブラウザ版 (wasm)、ネイティブ版 (Linux の 1 プロセス) の 29 ツール。
計画は `doc/mcp_tools/plan.md`、各段の実装報告は `doc/mcp_tools/report/`。

## 目的

シリアルの扱いの決まりを、手順書ではなくコードで守る。

- シリアルポートは排他。capture が使っていると flash が
  "device reports readiness to read but returned no data" で落ちる。
- ポートを開き直すとボードにリセットがかかる。見るたびに開くと
  ログを取り逃すので、**capture を開いたままにしてファイル経由で読む**。
- flash の前に capture を止め、終わったら `--no-reset` で再開する。

この 3 つをサーバが行う。`serial_log` は何度呼んでも
ボードに影響しない。

Tab5 (ESP32-P4) では**ポートを開くだけでチップがリブートする**
(`rst:0x17 (CHIP_USB_UART_RESET)`。USB-Serial-JTAG がチップ内蔵で、ホストの
DTR/RTS でリセットがかかる。`--no-reset` でも避けられない)。見るたびに
開き直すと毎回リブートするので、開いたままにする。
Tab5 で `reset: true` にすると、2 回目のリセットの
USB 再列挙で ROM バナーを失う (`reset: false` ならバナーから採れる)。
実測 2026-08-29。

## ツール

| tool | 動作 |
|---|---|
| `serial_start(port?, baud?, reset?)` | capture を起動して開きっぱなしにする。ポートは `fmruby-core/.serial_port`、無ければ `rake check-port` で検出。`reset: true` でリセットしてブートバナーから採る |
| `serial_log(grep?, tail?, regex?)` | ログファイルを読む。**ポートには触らない** |
| `serial_stop()` | capture を止めてポートを解放する |
| `flash(app_only?, keep_home?, app_sync?, ip?, prune?, busid?)` | capture 退避 → `FLASH_BAUD=115200 rake flash` (app_only なら `rake flash:app`) → `--no-reset` で再開 → ブートの要約。keep_home・app_sync は下。`busid` は USB ホスト PC の端末を指定する (`3-2.3.2` など。rake の `BUSID=` と同じに渡る。無ければビルドのチップの端末、それも無ければこの PC のポート。指定すると keep_home の auto はシリアル) |
| `board_power(action?, busid?, wait?)` | USB ホスト PC (LAN の Linux 機、`USB_HOST`) に挿したボードのハブのポートの電源を uhubctl で切り替える。`cycle` (既定)・`off`・`on`。**先に capture を止め、再開はしない** (後で `serial_start(reset: false)`)。`fmruby-core/tools/fmrb_remote_usb.rb power` を呼ぶ (fmruby-core の tools/remote_usb/README.md) |

全体 `flash` は**端末の /home 区画を消す** (ユーザデータと TTS 鍵。鍵はビルド時
注入なので書き込み直せば戻る)。ユーザが使っている端末では確認してから実行する。
`app_only: true` は app 区画だけを書き、storage (/home 含む) に触らない。
コードだけの変更を繰り返し書き込むときに使う。flash/ や config/ を
変えた場合は端末側が古いままで、警告も出ないので、全体 flash を使う。

`keep_home: true` は /home を残す全体 flash: WiFi で /home を鍵ごと
`~/asterism_keys/devices/<機種>-<MAC 下 3>/home_backup_<日時>/` に退避 → 全体を
書き込む → WiFi に戻ったら /home を書き戻して再起動。WiFi とシリアルの経路 (`keep_home_via: "serial"`、USB ホスト PC の
端末では既定) のどちらも /home に加えて /app/usr (ストアで入れたアプリ) を退避して書き戻す (storage のイメージにも同じ名前があれば、`app_version` が新しい方を使う。
イメージに同じ app_id・同じバージョンがあるアプリは退避しない)。`app_sync: true` は app 区画だけ
書き込み、`build/storage_root` と端末の差 (大きさ、同じなら MD5) を WiFi で送る
(/home と /etc/system_conf.toml には触らない。3 つの中で一番速い)。最後に、本体の領域
(/usr・/help・/lib・/boot・/bin・/cache と、イメージにある /app のフォルダ) のうち
イメージに無くなったファイルを数・大きさの合計・先頭の数行で出し、`prune: true` のとき
だけ消す (/home・/app/usr・/app/test・/mnt・/tmp・/var・/etc と、
fmruby-core/config/storage_exclude_common.txt と boards/*/storage_exclude.txt がイメージから外す物 (後から WiFi で入れるアプリ) は見ない)。どちらも開発のビルド
(`FMRB_DEV_REMOTE_CTL`) の端末が WiFi にいることが前提で、WiFi の半分は
`tools/fmrb_flash_keep.rb` (rake の flash:keep_home・flash:app_sync と共有)。

`rake attach` (USB を WSL2 へ) はサーバからは行わない。ポートが無いときは
fmruby-core で `rake attach` を流す。`USB_HOST` があれば USB ホスト PC から usbip で
借り、無ければ Windows の usbipd (一度も共有していない機器はユーザの管理者権限の
`usbipd bind` が要る)。

## Modern の WiFi 遠隔 (P2)

Modern (ESP32-P4: Tab5・CoreP4X・NARYAv4 / P4-Nano) を WiFi で操作する。
名前が `tab5_*` なのは最初の対応機種が Tab5 だったためで、互換のため変えていない。
**どのツールも IP を必須引数にしない**。DHCP でブートごとに変わるので、
解決 (mDNS) → `/status` で確認 → 5 分キャッシュ → 応答しなくなったら捨てて
引き直す、をサーバが持つ。

| tool | 動作 |
|---|---|
| `tab5_ip(ip?, refresh?, pair_code?, board?)` | IP アドレスを解決して `/status` を返す。切り分け用。notes に同じネットワークの他の端末も出る。`pair_code` はリリースのビルドの登録 (端末の Config > 遠隔操作 の番号) |
| `tab5_screenshot(ip?, board?)` | 画面 1 枚を **image content で返す** (ファイル経由不要)。JPEG はファイルにも残す |
| `tab5_input(commands, ip?, board?)` | `click X Y` `drag ...` `key ctrl+tab` `sleep MS` などを左から実行 |
| `tab5_app(action, path?, pid?, ip?, board?)` | `launch` (パス起動、pid を返す) / `ps` / `kill` |
| `tab5_fs(action, device_path?, local_path?, force?, ip?, names?, board?)` | `ls get put push pull mkdir del rmr df`、試験のアプリ `tests_push tests_clean tests_ls` (storage のイメージに入らない。fmruby-core doc/regression/usage.md 8.2)、`extra extra_remove` (flash/ の下のパス。試験の音など) |
| `tab5_audio(action, level?, ip?, board?)` | `get` / `mute` / `unmute` / `volume` (0-10)。devctl の `/audio/*` を呼ぶ |

### 端末を選ぶ (`board`)

LAN に Modern が複数あると、どれも共有の名前 `fmruby.local` に応答するので、
引数なしでは先に応答した 1 台を操作する。`board` で選ぶ:

- **機種** (`"tab5"` `"corep4x"` `"naryav4"`): `/status` の `board` がそれの端末。
  候補は mDNS の問い合わせ (端末が出している `_http._tcp`。Ruby だけで投げるので
  avahi は要らず、WSL の mirrored でも通る) と、この PC が知っている名前
  (`~/.config/fmrb/remote_tokens.json` の登録済みの端末、`devices.json`、
  キャッシュ、シリアルログの `mDNS hostname:`)。どれも `/status` で確認してから使う。
  問い合わせで何も返らない環境では、知っている名前を 1 つずつ引く (WSL では遅い)。
  同じ機種が 2 台以上なら、それぞれのホスト名を並べたエラーになる — そのどれかを渡す。
- **ホスト名** (`"fmruby-XXXXXX"` / `"fmruby-XXXXXX.local"`、WiFi MAC の下 3 バイト):
  その 1 台。`/status` の `host` が違えば使わない。

選んだ結果はセレクタごとに 5 分キャッシュする (DHCP で IP アドレスが他の端末に渡ったら
捨てて探し直す)。結果の `board` に、答えた端末の機種とホスト名が入る。`ip` と
`board` を両方渡すと、その IP アドレスの端末が選んだものでなければエラー。

`board` なしは従来どおり (シリアルログの名前 → `fmruby.local`)。ただし答えたのが
Tab5 でないときと、ネットワークに他の端末もあるときは notes にそう書く。1 セッションでは
同じ `board` をすべての呼び出しに渡す。

CLI の `tools/fmrb_rd_{ps,launch,kill,snap,input,fs}.rb` は HOST の位置に
`--board 機種|fmruby-XXXXXX` (または `--board=...`) を書ける (先頭の語だけを見る)。
選び方の本体は `tools/fmrb_rd_find.rb`。

- 座標はフレームバッファ系 (ウィンドウの拡大率と無関係)。Tab5 は **426x240**
  (高解像度の全画面アプリの間は 640x360)、端末ごとに違うので `frame_size` を見る。
- `put` → `tab5_app launch` で、書き込み直さずにアプリを試せる。
- **Retro (S3) は不可** (remote desktop が無い)。
- 開発のビルド (`FMRB_DEV_REMOTE_CTL`、既定) は無認証で、信頼できる LAN 内が前提。
  リリースのビルドは端末で許可した PC だけ: 401 が返ったら、ユーザに端末の
  Config > 遠隔操作 を ON にしてもらい (OFF にするまで、再起動しても残る)、初回は
  同じ行を「PCを登録」に進めて出る 6 桁の番号を聞き、出ている間に
  `tab5_ip(pair_code: "123456")`。トークンは `~/.config/fmrb/remote_tokens.json`
  (0600) に端末ごとに残り、以後の tab5_* と fmrb_rd_*.rb が付ける。リリースは
  `/home` `/app` `/mnt/sd` の下にしか書けない (403)。2026-11-16 より前のリリースは `/app` `/fs`
  が無く 404 を返すので、「壊れた」ではなく「古いリリースビルド」と診断して返す
  (fmruby-core doc/remote_guard)。
- `tab5_audio` のミュートと音量は端末の `/etc/system_conf.toml` に保存され、
  再起動と app_only の flash を越えて残る (起動音も鳴らない)。**通常の
  flash は system_conf を config/ から書き直すので既定 (ミュートなし) に戻る**。
  経緯は fmruby-core `doc/reference/audio_output.md` (経緯は `doc/archive/audio_mute/`)。
- **クラッシュすると WiFi も止まり、これらのツールは使えない**。そのときのログは
  同じサーバの `serial_start` / `serial_log` で採る。

## Linux sim (P3)

docker の 3 コンテナを起動・撮影・操作する。間違えやすい点は
サーバが確認する。

| tool | 動作 |
|---|---|
| `sim_up(gui?)` | 起動して**最初の 1 枚を image content で返す**。ELF 検査と解像度の自己修復つき |
| `sim_down(force?)` | スタックごと down。自分が起動したものでなければ force が要る |
| `sim_screenshot(wait?)` | 現在の画面を image content で返す |
| `sim_input(commands)` | `click X Y` `text "hello world"` `key ctrl+space` など |
| `sim_app(action, path?, pid?)` | debugd 経由の `spawn` / `ps` / `kill` |
| `sim_audio(action, level?)` | debugd 経由の `get` / `mute` / `unmute` / `volume` (0-10)。効果は `tools/fmrb_audio_probe.rb` で数値で見る |

- **別のターゲットのビルドの遮断**: 起動前に、両 ELF が x86-64 かをヘッダで確認し
  (core も graphics-audio も sim 専用の `build-linux/`)、違えば起動せずに
  `rake build:linux` を案内する。
- **古いビルドの遮断**: core と graphics-audio のビルドのスタンプ (`fmruby-core/tools/build_stamp.rb`、種類 linux と ga-linux) を
  今のソースと比べ、古ければ新しいファイルと作り直すコマンドを出して起動しない
  (`allow_stale: true` で起動する。動いている stack を使い回すときは notes に書くだけ)。
  native_up・web_up も同じ (fmruby-core/doc/regression/usage.md 2.1)。
- **解像度の持ち越しの自己修復**: graphics-audio は画面サイズを覚えていて
  変更は次回起動から効く。期待値 (fmruby-core の .env、無ければ config/build.env の FMRB_HW_TARGET) と食い違ったら
  **1 回だけ down→up をやり直す**。2 回目も違えば、持ち越しと
  「設定と build の食い違い」の両方を挙げて失敗する。
- **3 コンテナまとめて**。単独 restart のツールは作らない (core だけ
  再起動すると framebuffer が死ぬのに `Up` に見える)。
- **ユーザのスタックを止めない**: 稼働中なら再利用し、`started_by_us` に
  記録する。ユーザ (や別セッション) が起動したものは、`sim_down` で
  force が無ければ止めない。docker は排他資源なので、起動と down の間は flock を取る。
- `sim_input` は **Shellwords で分解**する (`text "hello world"` を 1 引数の
  まま渡すため)。

## ブラウザ版 (wasm)

WebAssembly に落とした core を実ブラウザで動かし、外から操作する。
ブラウザは外から呼び出せないので、ページ (`?drive=1`) が
開発サーバに命令を取りに来て、結果を返す。実体は
`tools/fmrb_web.rb` (shell からも同じことができる)。

| tool | 動作 |
|---|---|
| `web_up(headless?, port?, url_args?)` | 開発サーバとブラウザを起動して**最初の 1 枚を image content で返す**。既にあるものは再利用 |
| `web_down(force?)` | ブラウザを閉じ、自分で起動した開発サーバを止める |
| `web_screenshot()` | 画面 1 枚 (canvas の中身 = フレームバッファ) |
| `web_input(commands)` | `click X Y` `text "hello world"` `key ctrl+s` など。sim と同じ語彙 |
| `web_app(path, action?)` | パスでアプリを開く (`action` は `spawn` だけ、pid を返す)。ページの launch の命令 (`fmrb_web.rb launch PATH`) を使う。ps・kill は無い |
| `web_fs(action, path?, local_path?)` | `ls cat get put rm`。`/flash/home` はリロードを越えて残る |
| `web_reload()` | ページを読み込み直し、起動が終わるまで待って 1 枚返す |

- **ユーザが開いているページがあれば、それを操作する**。`web_up` は動いている
  開発サーバもブラウザも再利用し、`web_down` は自分が開いたものしか
  閉じない (sim と同じ `started_by_us` の考え方)。
- **ビルドの出力が無ければ起動しない**。`core_web.{js,wasm,data}` を確認し、
  無ければ `rake wasm:web` を案内する (このタスクは git の index を読むので、
  移動したファイルは stage されていないと失敗する、という注意つき)。
- 起動直後・リロード直後はページが応答しないことがある。ブート中は
  ブラウザのメインスレッドが長く使われる (ファームウェアが開くファイルは全部
  そこへ転送される) ため。`web_up` と `web_reload` は、続けて 2 回応答するまで
  待ってから画面を返す。
- スキャンコードは `fmrb_input.rb` の表 (ファームウェアの keymap の逆引き) を
  使うので、`text` は設定された配列に従う。sim と違って alt+ も効く。
- **パスは Family mruby の中のパス** (`/app/...`、`/home/...`)。`web_fs` の `/flash` は
  付けない (`/flash/home/a.app.rb` に置いたものは `/home/a.app.rb` で開く。
  `/flash/` から始まるパスは理由を添えてエラーにする)。ブラウザ版にはデバッグ
  サーバが無いので、`sim_app`・`native_app` と違って ps と kill は無い
  (閉じるのは Window から)。launch の命令の無い古いビルドは
  `this build has no launch by path` と答えるので、`rake wasm:web` から。
- ファイル選択の一覧は、クリックでは選択になり、開かない (選択と決定が別。
  `click` の後に `key enter`)。

## ネイティブ版 (Linux の 1 プロセス)

Modern の firmware を x86-64 の Linux プログラムにしたもの
(fmruby-core/native/、doc/linux_native/)。docker もブラウザも使わない。
中身は `tools/fmrb_native.rb` (shell からも同じことができる)。

| tool | 動作 |
|---|---|
| `native_up(machine?, engine?, set?, alsa_file?, gui?)` | ヘッドレスで起動して**最初の 1 枚を image content で返す**。動いていれば再利用 |
| `native_down(force?)` | 止める。自分が起動したものでなければ force が要る |
| `native_screenshot()` | 合成済みの画面 (RGB565 そのまま。sim と違い RGB332 を通らない) |
| `native_input(commands)` | sim と同じ語彙 (`click X Y` `text "..."` `key ...`) |
| `native_app(action, path?, pid?, restart?, max?, hold?, to?)` | debugd (TCP 5565) 経由の `spawn` / `ps` / `kill`、アプリを止めてイメージに書く `checkpoint` (`restart` で起動し直す、`hold` で閉じずに止めておく) とイメージから起動する `restore`、もう 1 つのネイティブ版 (`to` = その run dir) へアプリを移す `move` (fmruby-core の doc/checkpoint) |

- **sim・ブラウザ版と同時に動かせる**。ソケット (`/tmp/fmrb-native-<uid>`) と
  debug のポート (5565) が別。
- `machine` で**機種の定義**を選ぶ (fmruby-core/config/machines/ の名前か
  パス、既定 `sdl`)。WSL2 で動くのは `sdl` だけで、ほかは装置が無いという
  理由を付けてツールのエラーになる。
- `alsa_file: true` で音を ALSA の file プラグインに流す (専用の asoundrc)。
  音の値は `ruby tools/fmrb_native.rb audio` で測る。
- 事前に fmruby-core で `rake native:mruby` (1 回) と `rake native:core`。

## 導入

```
gem install mcp          # 公式 Ruby SDK。Ruby 3.1 以上
```

Claude Code はリポジトリ直下の `.mcp.json` を読むので、この checkout で
作業するなら追加設定は要らない (初回に許可を求められる)。

リポジトリの外から使う場合:

```
claude mcp add fmrb -- ruby /path/to/family-mruby/tools/mcp/fmrb_mcp_server.rb
```

Claude Desktop の `claude_desktop_config.json` なら:

```json
{
  "mcpServers": {
    "fmrb": {
      "command": "ruby",
      "args": ["/path/to/family-mruby/tools/mcp/fmrb_mcp_server.rb"]
    }
  }
}
```

ホスト側に必要なもの: ruby (mcp gem)、python3 + pyserial (capture)、
docker と rake (flash)。いずれも開発環境に入っている。

## 状態ファイル

`~/.fmrb_mcp/` (`FMRB_MCP_STATE_DIR` で変更可)。

| ファイル | 中身 |
|---|---|
| `<ポート名>.lock` | flock。**セッションをまたぐ排他はこれ**。stdio サーバは Claude セッションごとに 1 プロセス立つので、プロセス内 mutex では足りない |
| `capture.log` | 終了した capture 区間を追記したもの |
| `current.log` | 稼働中の capture が書いている区間 |
| `capture.pid` / `capture.meta.json` | 子プロセスと設定 |

`fmrb_serial_capture.py` は出力ファイルを `"wb"` で開く (= 切り詰める) ので、
capture を止めるたびに `current.log` を `capture.log` へ移している。これが
無いと flash のたびに直前までのログが消える。`serial_log` は両方を繋いで読む。

ロックが取れないときは「他セッションが使用中」というエラーにし、
奪わない。サーバが終了したあとに残った capture は、ロックを取れた側が
pid とコマンド行を確認してから止める。

## 自己確認 (実機不要)

```
ruby tools/mcp/selftest.rb
```

サーバを子プロセスとして起動し、JSON-RPC で呼ぶ (90 項目)。実機は要らない。

- シリアル側: socat の pty ペアを仮想シリアルにして capture の実経路まで
  通す。ツール一覧、capture なしでの `serial_log`、flock 衝突、区間の繋ぎ、
  **サーバを kill したときに capture のプロセスが残らないこと**、stdout が
  JSON-RPC だけであること、ブートログの読み (DL モード滞留をブートループと
  誤診しないこと)、子プロセス実行の失敗・タイムアウト。
- Tab5 側 (`selftest_tab5.rb`): 偽の Tab5 を立てて実経路を通す。IP アドレスの
  解決・キャッシュ・失効、`board` での選択 (127.0.0.2・.3 に別の機種と同じ機種の
  偽の端末を立て、機種・ホスト名での選択、セレクタごとのキャッシュ、ip との食い違い、
  同じ機種が 2 台のエラー)、image content が JPEG であること、
  `/app` の構造化、kernel kill の拒否、404 の診断、未知キーの明示エラー。
  **`unshare -rn` の中で走らせる** — エンドポイントは port 80 にあり、
  非特権では bind できないため。名前空間の中では 127.0.0.1:80 を
  使えるので、サーバも rd_* CLI も変更なしで通る。
  ユーザ名前空間が使えない環境では、この節は SKIPPED になる。
- sim 側 (`selftest_sim.rb`): docker 無しで通る分。偽の ELF (RISC-V /
  Xtensa / ELF ですらないもの) で**別のターゲットのビルドの遮断**、偽の build_stamp.rb で
  **古いビルドの遮断** (と、スタンプのツール自体が落ちたときに古いと判定しないこと)、argv を印字する
  偽 CLI で `text "hello world"` が 1 引数のまま渡ること、debugd への
  `path=` `pid=` の渡し方、`started_by_us: false` の down 拒否、
  解像度の期待値と PNG からのサイズ読み取り。
- web 側 (`selftest_web.rb`): ブラウザ無しで通る分。ビルドの出力が無いときの案内、
  argv を印字する偽 CLI で `text "hello world"` が 1 引数のまま渡ること、
  `put` / `get` の引数の順、未知 action と足りない引数の拒否、
  ポートを覚えること、`browser_ours: false` の down 拒否と force、
  `web_app` が `launch PATH` を渡して pid を読むこと・`/flash/` のパスと
  spawn 以外の action を断ること、7 ツールが並ぶこと。
- 端末の選択 (`tools/fmrb_rd_find_test.rb`、ネットワークは偽物に差し替え): セレクタの
  読み、mDNS の答えの読み (名前の圧縮つき)、機種での選択・2 台のエラー・
  見つからないときに答えた端末を並べること、問い合わせが空のときの名前引き、
  古い IP アドレスが他の端末に渡っていた場合、ホスト名での選択、CLI の `--board`。

## 開発の決まり

- **stdout には JSON-RPC 以外を出さない**。サーバのログは stderr、
  子プロセスの出力はファイルへ。
- 既存の CLI (`tools/fmrb_serial_capture.py`、`rake flash`) は改変しない。
  ラッパーは薄く保ち、CLI 単体でも従来どおり使えるようにしておく。
