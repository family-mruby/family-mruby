# かな入力の検証 (sim 特有の細部)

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
  では効く。注入の `key zenkaku` は別経路なので従来どおり動く。
- かなモード中は `text` がローマ字入力になる (`text "kya"` → きゃ)。
  ローマ字合成はレイアウトに依存しない (a-z の scancode は US/JP 共通)。
  ログで確認するなら `docker logs fmruby_core | grep "kana mode"`。
- `text` / `key` の文字→キー変換はファームウェアの変換表
  (fmruby-core/main/drivers/usb/fmrb_keymap.c) を読んで逆引きし、配列は
  config/boards/linux/system_conf.toml の `keyboard_layout` に追従する。
  記号のキーはこの配列によって変わる。
