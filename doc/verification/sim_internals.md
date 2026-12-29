# 仕組みと注意

- 画面: graphics-audio が POSIX SHM /fmrb_display に RGB332 ダブルバッファを公開
  (fmruby-core/components/fmrb_wire/include/shm_display.h)。大きさは Retro 320x240、
  Modern 426x240 で、Modern は高解像度の全画面アプリ (エディタの全画面、
  `fullscreen_hires = true` のアプリ) が上にいる間だけ 640x360 になる
  (sim_screenshot の大きさも sim_input の座標も同じ)。
  実機の P4-Nano は既定が 640x360 の画面 (Tab5 は 426x240。端末の
  /etc/system_conf.toml が残るので、書き込み直しても前の設定のまま)。sim の Modern は
  426x240 のままで、640x360 は `fmruby-core/flash/etc/system_conf.toml` の
  display_width/height を書き換えて選べる (rake build:linux で既定に戻る。sim_up が設定の値で照合し、
  graphics-audio の持ち越しは自分で起こし直す)。640x360 の画面では、宣言
  (`fullscreen_hires`・`fullscreen_any_size`) の無い全画面のアプリの間だけ
  426x240 に切り替わる (fmruby-core/doc/reference/fullscreen_hires.md)。
- 入力: sdl2-display が Unix DGRAM ソケット /var/run/fmrb/fmrb_inject を bind し、
  受信したパケット ([type][len16][payload]、fmrb_hid_event.h) を通常の入力ストリームへ
  転送する。実 SDL イベントと注入イベントは同一経路で直列化される。
- 入力は 3 つのプロセスを通る: sdl2-display → **graphics-audio (中継。
  main/input_linux/input_handler_ipc.c が fmrb_input_socket のサーバで、
  型ごとの switch。知らない型はここで捨てられる)** → core
  (main/drivers/usb/usb_task_linux.c)。新しいイベント型を足すときは
  **ヘッダ 1 つ (fmruby-core/components/fmrb_wire/include/fmrb_hid_event.h)
  とこの switch の 2 箇所**。
  届かないときは 3 つのコンテナのログを全部見る。
- 通信の形式を決めるヘッダ (リンクのプロトコル・フレーム・COBS・バージョン・HID イベント・共有メモリ) は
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
