# リリースの手順

> 状態: 完了 | 更新: 2026-12-31 | バージョンの上げ方、タグで動くリリースの CI (Web Installer のファーム 5 つと Linux の .deb)、漢字変換の辞書の添付 (手元)、Web Studio・Web Console・副次の置き場の更新、公開の確認。3.0.0 (2026-11-07) の時点の手順。3.1.1 (2026-11-28) で、不具合の修正だけのリリースの扱い・回帰の範囲の選び方・リリースノートの書き方を足した。3.2.0 (2026-12-02) で、手元で確認するビルドを CI が見ないものに絞った。3.9.0 の後 (2026-12-31) に、起動する PNG の作り直しを足した

Family mruby のリリースは、3 つのリポジトリ (直下の family-mruby・fmruby-core・
fmruby-graphics-audio) にタグを打ち、直下のタグで CI を動かして公開する。
**発火 (タグの push) は、ユーザの明示の許可のあとだけ**。準備 (バージョンの番号、
ビルドの確認、main への早送り) と発火を分ける。

## 公開するもの

| もの | 置き場 | 作るもの |
|---|---|---|
| Web Installer | family-mruby-installer リポジトリ (GitHub Pages) | 直下の `.github/workflows/release-installer.yml` |
| ファーム: Retro | NARYAv3 の core (ESP32-S3) と WROVER (fmruby-graphics-audio) | 同上 |
| ファーム: Modern | Tab5 (「C6 の更新付き」と「更新なし」の 2 種類)・CoreP4X (ESP32-P4) | 同上 |
| ファーム: Headless | StickS3・AtomS3R (ESP32-S3) | 同上 |
| Linux 版 | 直下のリポジトリの GitHub リリースに `.deb` (amd64・arm64) | 同上の linux-deb・github-release ジョブ |
| 漢字変換の辞書 | 同じ GitHub リリースに `fmrb_kanji.dic` (標準 1 MB)・`fmrb_kanji_4m.dic` (大きい辞書 4 MB)・`fmrb_kanji_LICENSE.txt` | 手元の `rake kanji:dict_release` と `rake kanji:place` (2 の後で添付) |
| Web Studio (ブラウザ版) | サイトのリポジトリ family-mruby.github.io の `docs/studio/` | 手元の `rake wasm:site` |
| Web Studio (副次) | 自前の nginx | 手元の `rake wasm:deploy` |
| 起動する PNG | サイトの `docs/png/family_mruby.png` | 手元の `rake edge:png` |
| Web Console | サイトの `docs/console/` | サイトの公開の CI が fmruby-core の **main** の `tools/web` を取り込む |

## 1. 準備

1. **回帰を、変わったものに合わせて選ぶ** (fmruby-core/doc/regression/usage.md)。
   - 機能を足したリリース (x.y.0): develop で `rake regress:full` (34〜47 分)。実機は `rake regress:boot`
     と `rake regress:checkpoint BOARD=<端末>`。
   - 不具合の修正だけのリリースで、変わったのが ESP32 のコードだけ (sim・ブラウザ版・ネイティブ版の経路を通らない) なら、
     `rake regress` と、4 の全部の端末のビルドを流す (3.1.1 はこれ。regress:full の大部分は変わったコードを通らない)。
     直した所を実機で確認する (直した端末の書き込み直しと、その操作)。
   - 判断がつかないときは regress:full を流す。
2. **バージョンの番号を上げる** (3 つのリポジトリ):
   - fmruby-core `components/fmrb_common/include/fmrb.h`: `FMRB_OS_VERSION`、
     `FMRB_GA_VERSION`、`FMRB_LINK_VERSION`
   - fmruby-graphics-audio `main/include/fmrb_ga_version.h`: `FMRB_GA_FW_VERSION`、
     `FMRB_LINK_VERSION`
   - core と GA は、バージョンが一致しないとつながらない。GA に命令を
     足したら、GA のバージョンと link の番号も上げる (上げ忘れると、古い GA がバージョンの確認を
     通り、新しい命令をエラーなしで捨てる。3.0.0 で見つかった)。上げたら WROVER の
     書き直しが必須になる。
   - 直下の `.repos`: 2 つのサブリポジトリの `version:` を新しいバージョンにする
     (CI と `rake fetch` が読むのは `.repos`。`repos.yaml` は読まれない)。
   - **不具合の修正だけのリリースで GA を変えていないとき** (3.1.1): GA のバージョン (`FMRB_GA_FW_VERSION`、core の
     `FMRB_GA_VERSION`) と link の番号は**上げない**。GA のリポジトリには何も足さず、新しいバージョンのタグを、前のバージョンと
     **同じコミット** (origin/main) に打つ (`.repos` の version が CI の取りに行くタグなので、タグは要る)。
     WROVER の書き直しは要らない (ノートにそう書く)。
3. fmruby-core の既定 (`config/build.env`、3.1.1 までは `.env`) の `ESP_IDF_VERSION` が
   リリースのビルドに使うイメージのバージョンになる (CI が読む)。ターゲットは CI が各ビルドに `FMRB_HW_TARGET`
   を環境変数で渡す (設定のファイルより強い) ので、ファイルを書き換えなくてよい。
4. **CI が見ないビルドを手元で確認する**。開発のビルドの 4 機種 (NARYAv3・TAB5・ATOMS3R・STICKS3) と Linux は、
   push すると fmruby-core の CI (build.yml) がビルドし、regress:full の `regress:size` も NARYAv3・TAB5 を作る。
   CI も regress:size も見ていないのは次の 2 つで、これを手元で作る (3.2.0 から。開発のビルドは作り直さない):
   - リリースのビルド: fmruby-core で `FMRB_RELEASE=1 FMRB_HW_TARGET=NARYAv3 rake build:esp32` と、TAB5 で同じく
     (タグの CI はこちらで作るので、落ちるとタグの後に気づく)。ターゲットを変えるときは `rake clean_all`。
   - graphics-audio の `rake build:esp32` (CI が無い)。
   - push の前の CI の結果は、push していないコミットを見ていない。push した後の CI を待ってからタグを打つ。
     CI の Linux のジョブは、上流 (picoruby) の取得の 504 で落ちることがある。そのジョブだけ流し直す。
   - graphics-audio の storage のイメージは、`flash/` を `build/storage_root` に写して sim の書いたもの
     (`cache/` の中身・`home/`・`etc/audio_output_linux.txt`) を除いてから作る (e75c2c4、2026-11-28)。
     これより前は、手元の sim のキャッシュがイメージに入って容量を超え (`LFS_ERR_NOSPC`)、3.1.0 と 3.1.1 で手元のビルドだけ落ちた。
5. 各リポジトリで develop を main へ早送りし、develop と main を push する。
   fmruby-core の develop の CI (build.yml) が成功するのを待つ。
6. **Web Installer のページ** (family-mruby-installer の `index.html`、
   `scripts/stage-firmware.sh`) を変えるときは、タグより先に installer の main へ
   push する (CI はそれを使って置く)。

## 2. 発火 (ユーザの許可のあと)

```
git -C fmruby-core tag -a <ver> -m "Family mruby <ver>" origin/main && git -C fmruby-core push origin <ver>
git -C fmruby-graphics-audio tag -a <ver> -m "Family mruby <ver>" origin/main && git -C fmruby-graphics-audio push origin <ver>
git tag -a <ver> -m "Family mruby <ver>" origin/main && git push origin <ver>   # 直下。これで CI が動く
```

サブリポジトリのタグを先に打つ (CI が `.repos` のバージョンで取りに行く)。直下のタグで
`Release Firmware to Installer` と `Build and Push VNC Desktop Image` が動く。

リリースの CI (35 分前後) がすること:

- build-and-publish: fmruby-core を NARYAv3 → StickS3 → AtomS3R → CoreP4X → Tab5 の順に
  作り (各回 `rake clean_all`、出来上がりは `.github/scripts/stash-core-build.sh` で
  退避)、WROVER を作り、installer の `firmware/<ver>/` に置き、`versions.json` の
  既定を新しいバージョンにして installer の main に push する (Deploy Key、secret
  `INSTALLER_DEPLOY_KEY`)。
- linux-deb (amd64・arm64): `rake spinel:gen` → `rake native:deb ARCH=..`
  (パッケージを作るイメージの中。arm64 はクロスコンパイルで、作る途中で arm64 の
  生成器を実行するので qemu を登録する)。配布物の検査 (`native:scan`) も通す。
- github-release: 直下のリポジトリの GitHub リリースを作り、`.deb` を添付する。

### Tab5 の 2 種類 (C6 の更新付き・更新なし)

Tab5 のファームは 3.8.0 の次のリリースから 2 種類。`storage.bin` が異なり、ほかのファイルは共通。ビルドは 1 回。

| 置き場 | 中身 |
|---|---|
| `firmware/<ver>/fmruby-core-tab5/` | 更新なし。全部のファイルを置く (3.8.0 までと同じ形) |
| `firmware/<ver>/fmruby-core-tab5-c6/` | C6 の更新付き。`storage.bin` と `manifest.json` を置く。ほかのファイルは `../fmruby-core-tab5/` を参照する |

- CI は Tab5 のビルドの後で fmruby-core の `rake c6:storage` を呼び、`build/storage_c6.bin` を
  `FMRUBY_CORE_TAB5_C6_STORAGE` で `stage-firmware.sh` に渡す。このタスクの無い fmruby-core (3.8.0 以前) では飛ばし、Web Installer のボタンは 1 つになる。
- 無線チップ (C6) 用のファイルは外から取る。取得先・大きさ・SHA-256 は fmruby-core の `config/c6_firmware.yml` で固定していて、違うと
  リリースの CI が止まる。配布元が消えていないかは、タグの前に手元のリリースのビルド (1 の 4、TAB5) の後で
  `rm -rf tmp/c6_firmware && rake c6:storage` を流すと分かる。イメージの空きも出る (1 MB を切ると止まる)。
- C6 用のファイルのバージョンを変えるときは、P4 側の esp-hosted (fmruby-core の `main/idf_component.yml`) と系統を合わせる。
- 切り替えのリリースのノートの Before you update に書くこと: これまでの Tab5 は「C6 の更新付き」を選ぶこと、書き込むと /home が消えること、
  C6 を更新した後は 3.8.0 以前に戻すと WiFi と Bluetooth が使えないこと。利用者向けの手順は fmruby-core/doc/reference/c6_update.md。

### 漢字変換の辞書を添付する (CI の後)

辞書 (fmruby-core/doc/kanji_input) はリポジトリにもファームにも入れず、
リリースに添付する。CI は作らないので、github-release ジョブが終わってから
手元で添付する。生成は決まった入力から同じバイト列を出す (元データは
`tools/kanji/sources.rb` がバージョンと sha256 で固定している)。

```
cd fmruby-core
rake kanji:dict_release                  # 元データを取って 1 MB と 4 MB を作る (約 70 秒)
rake kanji:place DEST=<作業の場所>      # <作業の場所>/dict/ に 3 つ。前後で検査する
cd ..
gh release upload <ver> <作業の場所>/dict/fmrb_kanji.dic <作業の場所>/dict/fmrb_kanji_4m.dic \
  <作業の場所>/dict/fmrb_kanji_LICENSE.txt --clobber
```

- `kanji:place` が出す sha256 (辞書 2 つ) を控え、リリースノートに 1 行足す
  (`gh release view <ver> --json body -q .body` で今の本文を取り、行を足して
  `gh release edit <ver> --notes-file <ファイル>`)。**`--notes-file` は本文全体を置き換える**ので、
  CI が書いた先頭の 1 行 (Web Installer と `.deb` の案内) を必ず残す (3.1.1 で一度消した)。足す行の例:

  ```
  Kanji conversion (ESP32 machines): put fmrb_kanji.dic and fmrb_kanji_LICENSE.txt in /dict/ on the SD card (/sd/dict/) and restart. fmrb_kanji_4m.dic is a larger dictionary (4 MB): rename it to fmrb_kanji.dic to use it instead. The guide is /usr/share/doc/kanji.md on the machine. fmrb_kanji.dic sha256 <控えた値>, fmrb_kanji_4m.dic sha256 <控えた値>.
  ```

- 辞書の形式 (dict_format.md のバージョン) を変えたリリースでは、古い辞書を置いた
  端末は変換が off になる (かな入力のまま)。そのときはノートにも書く。

ランナーの事情: `gcc-multilib` (checkpoint の表を `-m32` でもう一度コンパイルする)
と qemu (arm64 の生成器) が要る。どちらもワークフローに入っている。手元では
Docker Desktop が qemu を登録しているので、手元で通っても CI で落ちることがある
(3.0.0 の arm64 の `.deb` はこれで落ち、amd64 だけを手で添付した)。

## 3. Web Studio と Web Console

**ファームと一緒に必ず更新する**。

```
source ~/emsdk/emsdk_env.sh
rake edge:mruby && rake edge:png            # Studio の「App as HTML」が使うテンプレート。下の「起動する PNG」と同じ物
rake spinel:gen && rake wasm:mruby          # wasm のビルドは Spinel の C と libmruby を作り直さない
rake wasm:site FMRB_SITE_DIR=<family-mruby.github.io の checkout>
# サイトのリポジトリで docs/studio をコミットして push (先に fetch して遅れを確認する)
FMRB_WEB_DEST=<host>:<dir>/ rake wasm:deploy  # 副次の nginx (置き先はここに書かない)
```

- `wasm:site` と `wasm:deploy` は、`edge/build/family_mruby.png` が今の HEAD で作った物でないと止まる
  (fmruby-core/doc/html_export/report/p2.md)。fmruby-core の main を push した後に、変更のない作業ツリーで作る。
- Web Console はサイトの公開の CI (deploy.yml) が、公開のたびに fmruby-core の
  main の `tools/web` を `scripts/sync-console.sh` で取り込む (`docs/console/` は
  gitignore、develop のものは `docs/console-dev/`)。fmruby-core の main をリリースに
  進めたあと、サイトを 1 回公開すると反映される (Studio の push で公開される)。

### 起動する PNG

拡張子を `.html` に変えてブラウザで開くと起動する PNG (fmruby-core/doc/cloudflare/report/png.md)。
**リリースのたびに作り直す**。fmruby-core の main を push した後に、そのコミットの、変更のない作業ツリーで作る。

```
cd fmruby-core
git fetch && git status -sb                  # origin/main と同じコミットで、未コミットの変更がない
source ~/emsdk/emsdk_env.sh
rake edge:mruby && rake edge:png             # 3 章の初めに作っていれば要らない
rake edge:html_test
rake edge:worker:test                        # edge は regress と CI の対象に入っていない
cp edge/build/family_mruby.png <family-mruby.github.io の checkout>/docs/png/
# サイトのリポジトリで docs/png をコミットして push (Web Studio と一緒でよい)
```

- 起動した画面の Source は、作ったときの HEAD を指す。GPL-3.0 なので、公開されていないコミットで作った物は置かない。
- サイトに置く前に、`edge/build/family_mruby.html` をブラウザで開き、デスクトップが起動することを確認する。
- 大きさが変わったら、サイトの `docs/getting_started/png.md`・`png.ja.md` のボタンの表記 (5.5 MB) を直す。
  使えるもの (音など) や確認したブラウザが変わったときも直す。

### クラスリファレンス (sig から作るページ)

サイトの「Class Reference」(`docs/api/reference/`) は fmruby-core の `sig/*.rbs` からツールで作る。手で直さない。
sig を直したとき (リリースに限らず、develop に入れて公開したいとき) に作り直す。

```
cd fmruby-core
rake ti:site FMRB_SITE_DIR=<family-mruby.github.io の checkout>
# サイトのリポジトリで ./build.sh と ruby scripts/check_links.rb を通し、
# docs/api/reference・mkdocs.yml・docs/api/*.md (印の行の間) をコミットして push
```

- ページの下に、生成元のコミット (`develop@<ハッシュ>`) が出る。sig が同じでもコミットが変わると全ページが変わるので、
  作り直しは sig を直したまとまりごとに 1 回にする。
- サイトに出さないクラスは fmruby-core の `tools/ti/site_exclude.yml`、領域の分け方とガイドのページとの対応は
  `tools/ti/gen_site.rb` (`AREAS`・`GUIDES`)。書き方は fmruby-core の doc/reference/sig_writing_and_coverage.md。

## リリースノートの書き方

GitHub のリリースの本文と、サイトの `docs/releases.md`・`releases.ja.md` の節。

- **短く**: 修正は 1 件 1 行で、何が直ったかを書く (原因や仕組みは書かない。コミットと文書に残っている)。
  例: 「The Tab5 restarted when a button in the Wi-Fi window was pressed.」
- 機能を足したリリースは、Highlights (何ができるようになったか) と Fixes (選んだもの) と Before you update。
  不具合の修正だけのリリースは Fixes と Before you update (2.0.1・3.1.1 の節が見本)。
- **Before you update** には、flash の割り付けが変わったか、WROVER の書き直しが要るか (GA のバージョンが変わったか) を必ず書く。
- サイトの節は 2〜3 文に縮める (日本語の節も同じ中身で)。
- 実在の値 (ドメイン・端末のノード名・人の名前) は書かない。

## 4. 確認

- installer: 公開のページ (GitHub Pages の組み立てが終わってから) で、新しいバージョンの
  各 `manifest.json` が 200、既定のバージョンが新しいもの。
  Tab5 の欄にボタンが 2 つ出て、`fmruby-core-tab5-c6/manifest.json` の `parts` の指すファイル
  (`../fmruby-core-tab5/` の物も) が全部 200。3.8.0 を選ぶとボタンは 1 つ。
- GitHub リリース: `.deb` が添付され、`dpkg-deb -f` の Version が新しいバージョン。
  辞書の 3 つ (辞書 2 つと LICENSE) も添付され、落とした辞書をそれぞれ
  `rake kanji:check FILE=<落とした .dic>` (fmruby-core で) が ok と言い、sha256 がノートの値と同じ。
- Web Studio: 公開の `core_web.wasm` が手元の `wasm/build/dist/` のものとバイト単位で
  同じ。中にバージョンの文字列がある。副次の nginx も同じ方法で確認し、COOP/COEP の
  ヘッダも見る。
- Web Studio の「App as HTML」: 公開の `/studio/family_mruby.png` が `/png/family_mruby.png` とバイト単位で同じ。
  アプリを 1 つ書き出し、できた HTML をブラウザで開くと始まる。
- 起動する PNG: 公開の `/png/family_mruby.png` が手元の `edge/build/family_mruby.png` とバイト単位で同じ。
  ダウンロードして `.html` に改名すると起動し、画面の下の Source のリンクが開く。
- Web Console: 公開の `index.html` が fmruby-core の main の `tools/web/index.html`
  (favicon の 1 行を足したもの) と同じ。
- 3 つのリポジトリ (直下・fmruby-core・graphics-audio) で、公開側の develop と main が同じコミットを指す。
  `git fetch && git rev-list --left-right --count origin/develop...origin/main` が `0	0`
  (直下では 3.5.3 から 3.9.0 まで main だけに push していて、develop が 26 コミット遅れた)。
- 実機に書き込んで、バージョン (core と GA) とブートの要約 (crash 0) を確認する。

## 関連

- fmruby-core/doc/regression/usage.md (リリースの前の試験)
- fmruby-core/doc/regression/report/ci_develop_20261107.md (CI だけで出た 3 つ)
- fmruby-core/doc/headless_s3/report/welcome_app.md (Headless の端末の起動アプリ)
- fmruby-core/doc/reference/c6_update.md (Tab5 の C6 の更新と、戻し方)
- fmruby-core/doc/cloudflare/report/png.md (起動する PNG の仕組みと確認)
- fmruby-core/doc/kanji_input/report/k5.md (辞書の配り方と置き方)
