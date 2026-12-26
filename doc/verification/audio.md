# 音の確認 (ヘッドレスでもできる)

**スピーカーに出さなくても、音は数値で確認できる**。経路が 2 つある
(いずれも CLI のまま)。

## 内蔵音源 (APU) の音を波形で見る

```
ruby tools/fmrb_audio_probe.rb [--duration 秒] [--dump out.wav]
```

- graphics-audio が共有メモリのリングに書いた合成済みの音を読む。
  ピーク・RMS・音のあった窓数を出す。`--dump` で WAV に落とせば
  周波数解析して音高まで測れる。
- ヘッドレス (SDL dummy) でも読める。**音が鳴っているか / 複数の声が
  同時に出ているか**の判定はこれで足りる。

## 外部 MIDI 出力 (シリアル) をバイト列で見る / GM 音源で鳴らす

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
