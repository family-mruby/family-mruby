#!/usr/bin/env ruby
# frozen_string_literal: true

# Move files to and from a board over its serial console, while the firmware
# runs (fmruby-core doc/serial_fs/plan.md). The way to keep /home across a full
# flash when the board has no WiFi, and the one way to reach the WiFi password
# and the Asterism keys without WiFi: the serial line is the owner's, so it
# reads and writes every file. (The WiFi and BLE paths keep their own rules,
# fmruby-core doc/remote_guard.)
#
# One file, Ruby's standard library and stty only, so it can be copied to the
# PC the board is plugged into and run there over ssh.
#
#   ruby tools/fmrb_serial_fs.rb [-p PORT] [--baud auto|N] [--wait S] [--settle S] <command>
#
#   info                          the board's answer to hello (board, name, firmware)
#   ls     <path>
#   get    <path> [local]
#   put    <local> <path>          (lands as <path>.part, replaces <path> once checked)
#   del    <path>                  a file, or an empty directory
#   mkdir  <path>
#   md5    <path>
#   df     [path]
#   pull   <path> <local_dir>      a tree
#   push   <local_dir> <path>      a tree
#   backup [dir] [--machine m] [--mac xxxxxx]
#   restore <dir> [--force] [--no-reboot]
#   reboot
#
# backup copies the board's /home into dir/home (default
# ~/asterism_keys/devices/<machine>-<MAC last 3>/home_backup_<time>/,
# directories 700, files 600) and writes dir/manifest.json last -- the layout
# of tools/fmrb_rd_fs.rb's WiFi backup, so either tool restores either backup.
# Run it again on the same dir to finish an interrupted one (what is there and
# matches the board's MD5 is kept). restore writes dir/home back: directories
# first, then the files that differ, and lists what the board has in /home that
# the backup does not, without deleting it; then it restarts the board, since
# what is running keeps its old copy of /home's settings and would write it
# back (--no-reboot leaves it running). No file's contents are printed.
#
# The port: -p, else $FMRB_SERIAL_PORT, else fmruby-core/.serial_port (rake
# check-port), else /dev/ttyUSB0. Opening the port restarts the board on the
# NARYA v3's S3 and on a Tab5 (the tty raises DTR/RTS; the tool lowers them
# together right away so it boots normally), so the tool says hello until the
# board is up: --wait, 60 s by default. When none answers it says what it saw
# (nothing, download mode, a boot loop, or a firmware that only logs). Only
# one program may hold the port: stop a serial capture first.
#
# Speed: the board's console runs at 115200. A board whose console is its
# own USB (Tab5, AtomS3R, StickS3: USB-Serial-JTAG) has no speed and says
# baud=0; nothing is asked for there. When such a board restarts it leaves
# the USB bus and comes back; the tool opens the port again. With --baud auto (the default)
# the tool asks for 921600, then 460800, then 230400, and keeps the first one
# a ping gets through at; when none does, both sides fall back to 115200 on
# their own. Every answer and every chunk carries a CRC-32 and is asked for
# again when it does not match, so a line that drops or spoils bytes is slow,
# not wrong. When the faster speed stops getting answers mid-way, the tool
# goes back to 115200 (the board does the same after 5 s without a command)
# and carries on there. --baud 115200 stays where it is. --settle S first
# lets a board that has just started finish its boot: it waits until the
# log has been quiet for 2 s (at most S s).
#
# Exit status: 0 done, 1 the board refused or the transfer failed, 3 no board
# answered on the port.

require "json"
require "zlib"
require "digest"
require "fileutils"
require "time"

module FmrbSerialCodec
  module_function

  def crc_line(text)
    format("%s #%08x\n", text, Zlib.crc32(text))
  end

  # The part before " #<crc>" when the CRC matches, else nil.
  def checked(line)
    m = line.match(/\A(.*) #(\h{8})\z/m) or return nil
    Zlib.crc32(m[1]) == m[2].to_i(16) ? m[1] : nil
  end

  # %-encode the bytes a token cannot hold as they are.
  def pct(path)
    path.b.gsub(/[\x00-\x20%\x7f-\xff]/n) { |c| format("%%%02X", c.ord) }
  end

  def unpct(text)
    text.b.gsub(/%(\h\h)/) { Regexp.last_match(1).to_i(16).chr }.force_encoding(Encoding::UTF_8)
  end

  def b64(data)
    [data].pack("m0")
  end

  def unb64(text)
    text.unpack1("m0")
  end
end

# The serial port: raw bytes, lines with a deadline, the speed.
class FmrbSerialPort
  TIOCMBIC = 0x5417
  TIOCM_DTR_RTS = 0x002 | 0x004

  attr_reader :baud

  # path: a tty to open; io: one already open (a pty in the tests), whose
  # speed is then never set.
  def initialize(path: nil, io: nil, baud: 115_200)
    @buf = +"".b
    @baud = baud
    @path = path
    if io
      @io = io
      @tty = false
    else
      open_tty
    end
  end

  def write(data)
    @io.write(data)
    @io.flush
  rescue Errno::EIO, Errno::ENXIO, Errno::ENODEV, IOError
    raise unless @path

    # The port went away (a USB-Serial-JTAG board restarting): wait for it.
    reopen(now + 15)
    @io.write(data)
    @io.flush
  end

  # The next line (without its newline) before deadline (a monotonic time),
  # or nil.
  def gets(deadline)
    loop do
      if (i = @buf.index("\n"))
        line = @buf.slice!(0, i + 1).chomp
        return line.sub(/\r\z/, "")
      end
      @buf.clear if @buf.bytesize > 8192 # no line of ours is this long
      left = deadline - now
      return nil if left <= 0
      next unless @io.wait_readable(left)

      begin
        @buf << @io.read_nonblock(65_536)
      rescue IO::WaitReadable
        next
      rescue EOFError, Errno::EIO, Errno::ENXIO, Errno::ENODEV, IOError
        return nil unless @path

        # A USB-Serial-JTAG board that restarts leaves the USB bus and comes
        # back: open the port again once it is there.
        reopen(deadline)
      end
    end
  end

  def open_tty
    @io = File.open(@path, File::RDWR | File::NOCTTY | File::NONBLOCK)
    @io.binmode
    @tty = true
    stty(@baud)
  end

  def reopen(deadline)
    @io.close unless @io.closed?
    loop do
      begin
        open_tty
        return true
      rescue SystemCallError, IOError
        raise if now >= deadline

        sleep 0.2
      end
    end
  end

  def drain
    @buf.clear
    loop { @io.read_nonblock(65_536) }
  rescue IO::WaitReadable, EOFError
    nil
  end

  def set_baud(baud)
    @baud = baud
    stty(baud) if @tty
    drain
  end

  def close
    @io.close unless @io.closed?
  end

  def now
    Process.clock_gettime(Process::CLOCK_MONOTONIC)
  end

  private

  # The speed and raw mode, then DTR and RTS lowered. Opening a tty raises
  # both, and on the ESP32 boards' auto-reset circuit (EN and IO0 on RTS and
  # DTR) that holds or resets the chip: the NARYA v3's S3 restarts when the
  # port is opened, like a Tab5, and the tool waits for it to boot. Both are
  # lowered in one ioctl, so the chip never sees IO0 low as EN rises (that
  # would be download mode), and again after every stty, since a driver may
  # raise them on a change of speed. -hupcl keeps them low at close.
  def stty(baud)
    ok = system("stty", baud.to_s, "raw", "-echo", "-hupcl", "clocal", "cs8", "-cstopb", "-parenb",
                "-crtscts", "-ixon", "-ixoff", in: @io)
    raise IOError, "stty could not set #{baud} on the port" unless ok

    lower_lines
  end

  def lower_lines
    @io.ioctl(TIOCMBIC, [TIOCM_DTR_RTS].pack("i"))
  rescue Errno::ENOTTY, Errno::EINVAL
    nil # a pty (the tests, socat): no modem lines to lower
  rescue SystemCallError => e
    warn "serial: could not lower DTR/RTS (#{e.message}); the board may be held in reset"
  end
end

# The protocol (fmruby-core main/drivers/serial_fs/serial_fs_proto.h), with
# the methods tools/fmrb_rd_fs.rb's FmrbFs has, so code written against one
# works with the other.
class FmrbSerialFs
  class DeviceError < StandardError; end
  class NoBoard < StandardError; end
  class NoAnswer < StandardError; end

  WRITE_CHUNK = 8192 # the board's SERIAL_FS_CHUNK_MAX
  READ_MAX = 65_536  # its SERIAL_FS_READ_MAX
  READ_MIN = 4096
  DATA_LINE = 576    # bytes per data line sent (768 characters of base64)
  TRIES = 8
  BAUDS = [921_600, 460_800, 230_400].freeze
  BASE_BAUD = 115_200
  BAUD_IDLE = 5 # the board's SERIAL_FS_BAUD_IDLE_MS

  attr_reader :info, :port

  def initialize(port, log: ->(_) {})
    @port = port
    @log = log
    @seq = 0
    @read_chunk = READ_MAX
    @info = nil
    @other_lines = 0
    @other_last = nil
    @other_error = nil
    @boots = 0
  end

  # Let a board that has just started finish its boot before the first
  # command: read until the line has been quiet for 2 s, at most secs.
  def settle(secs)
    return if secs <= 0

    t0 = @port.now
    quiet_from = t0
    while @port.now - t0 < secs
      line = @port.gets([@port.now + 0.5, t0 + secs].min)
      if line
        quiet_from = @port.now
        @other_lines += 1
      elsif @port.now - quiet_from >= 2
        break
      end
    end
    @log.call(format("serial: waited %.0f s for the board to settle (%d lines)", @port.now - t0, @other_lines))
  end

  # Say hello until the board answers (it may be booting).
  def connect(timeout: 60)
    deadline = @port.now + timeout
    while @port.now < deadline
      @port.write("\n")
      seq = next_seq
      @port.write(FmrbSerialCodec.crc_line("@fs #{seq} hello"))
      fields = wait_status(seq, [@port.now + 0.8, deadline].min)
      next unless fields && fields[0] == "OK" && fields[1] == "hello"

      @info = fields[2..].to_h { |kv| kv.split("=", 2) }
      return @info
    end
    raise NoBoard, "no board answered on the port within #{timeout} s; #{heard}"
  end

  # What came on the port while no answer did, to tell the cases apart.
  def heard
    if @other_lines.zero?
      "the port was silent (a board held in reset, not powered, or the wrong port)"
    elsif @other_last.to_s.match?(/waiting for download|DOWNLOAD/)
      "the board is in download mode (#{@other_lines} lines; last: #{@other_last.inspect[0, 160]})"
    elsif @boots > 1
      "the board restarted #{@boots} times (a boot loop; last error: #{@other_error.inspect[0, 160]})"
    else
      "it printed #{@other_lines} other lines (firmware older than 3.2.0 has no files over serial; " \
        "last: #{@other_last.inspect[0, 160]})"
    end
  end

  # Ask for a faster line; keep the first speed a ping gets through at.
  def speed_up(bauds = BAUDS)
    # A USB-Serial-JTAG board has no speed (hello says baud=0).
    return @port.baud if @info && @info["baud"] == "0"

    bauds.each do |b|
      next if b <= @port.baud
      return b if try_baud(b)
    end
    @port.baud
  end

  def bye
    request("bye")
  rescue DeviceError, NoBoard
    nil
  ensure
    @port.set_baud(115_200) if @port.baud != 115_200
  end

  def reboot
    request("reboot")
    @port.set_baud(115_200) if @port.baud != 115_200
  end

  # "over USB" or "at <baud> baud", for the summaries.
  def line_name
    @info && @info["baud"] == "0" ? "over USB" : "at #{@port.baud} baud"
  end

  def status
    raise NoBoard, "not connected" unless @info

    { "board" => @info["board"], "host" => @info["host"], "mac" => @info["mac"], "fw" => @info["fw"] }
  end

  def list(path)
    _, payload = request("list", FmrbSerialCodec.pct(path), payload: true)
    payload.each_line.map do |row|
      kind, size, name = row.chomp.split(" ", 3)
      { "name" => FmrbSerialCodec.unpct(name.to_s), "size" => size.to_i, "dir" => kind == "d" }
    end
  end

  def get(path)
    data = +"".b
    loop do
      fields, payload = request("read", FmrbSerialCodec.pct(path), data.bytesize, @read_chunk,
                                payload: true)
      total = fields[3].to_i
      data << payload
      return data if data.bytesize >= total || payload.empty?
    end
  end

  def put(path, data)
    data = data.b
    request("wopen", FmrbSerialCodec.pct(path))
    off = 0
    chunk = (@info && @info["chunk"].to_i.positive?) ? [@info["chunk"].to_i, WRITE_CHUNK].min : WRITE_CHUNK
    while off < data.bytesize || (off.zero? && data.empty?)
      piece = data.byteslice(off, chunk)
      request("write", off, piece.bytesize, format("%08x", Zlib.crc32(piece)), data: piece)
      off += piece.bytesize
      break if data.empty?
    end
    request("wclose", data.bytesize, format("%08x", Zlib.crc32(data)))
    { "ok" => true, "size" => data.bytesize }
  end

  def del(path)
    request("del", FmrbSerialCodec.pct(path))
    { "ok" => true }
  rescue DeviceError => e
    # A del whose answer was lost and was sent again finds nothing.
    raise unless e.message == "noent" && @retried

    { "ok" => true }
  end

  def mkdir(path)
    fields, = request("mkdir", FmrbSerialCodec.pct(path))
    { "ok" => true, "existed" => fields[1] == "existed" }
  end

  def md5(path)
    fields, = request("md5", FmrbSerialCodec.pct(path))
    { "size" => fields[1].to_i, "md5" => fields[2] }
  end

  def md5_supported?
    true
  end

  def df(path = "/")
    fields, = request("df", FmrbSerialCodec.pct(path))
    { "total" => fields[1].to_i, "free" => fields[2].to_i }
  end

  def join(dir, name)
    dir.end_with?("/") ? dir + name : "#{dir}/#{name}"
  end

  # Every entry under path, depth first: [{ "path", "dir", "size" }].
  def walk(path, out = [])
    list(path).sort_by { |e| e["name"] }.each do |e|
      remote = join(path, e["name"])
      out << { "path" => remote, "dir" => e["dir"], "size" => e["size"] }
      next unless e["dir"]

      begin
        walk(remote, out)
      rescue DeviceError
        next
      end
    end
    out
  end

  def pull_tree(path, local, force, log = nil)
    FileUtils.mkdir_p(local)
    count = 0
    list(path).each do |e|
      remote = join(path, e["name"])
      target = File.join(local, e["name"])
      if e["dir"]
        count += pull_tree(remote, target, force, log)
        next
      end
      next if !force && File.file?(target) && File.size(target) == e["size"]

      data = get(remote)
      File.binwrite(target, data)
      log&.call("  #{remote} (#{data.bytesize} bytes)")
      count += 1
    end
    count
  end

  def push_tree(local, path, force, log = nil)
    mkdir(path)
    have = list(path).to_h { |e| [e["name"], e] }
    count = 0
    Dir.children(local).sort.each do |name|
      src = File.join(local, name)
      remote = join(path, name)
      if File.directory?(src)
        count += push_tree(src, remote, force, log)
        next
      end
      next unless File.file?(src)

      e = have[name]
      next if !force && e && !e["dir"] && e["size"] == File.size(src)

      data = File.binread(src)
      put(remote, data)
      log&.call("  #{remote} (#{data.bytesize} bytes)")
      count += 1
    end
    count
  end

  private

  def next_seq
    @seq = @seq >= 999_999 ? 1 : @seq + 1
  end

  # Send a command and wait for its answer, again on a spoiled or missing
  # one. Returns [fields after the seq, payload or nil]; raises DeviceError
  # with the board's reason on ERR.
  def request(cmd, *args, payload: false, data: nil)
    request_once(cmd, *args, payload: payload, data: data)
  rescue NoAnswer
    raise DeviceError, "#{cmd}: no good answer after #{TRIES} tries (the line drops too much?)" \
      if @port.baud <= BASE_BAUD || @in_fallback

    # The faster speed stopped working: go back to the console's own. The
    # board does the same after BAUD_IDLE s without a command.
    @in_fallback = true
    begin
      @log.call("serial: no answer at #{@port.baud} baud; back to #{BASE_BAUD}")
      @port.set_baud(BASE_BAUD)
      sleep BAUD_IDLE + 1
      @port.drain
      connect(timeout: 10)
      request_once(cmd, *args, payload: payload, data: data)
    rescue NoAnswer
      raise DeviceError, "#{cmd}: no good answer, at #{BASE_BAUD} baud either (the line drops too much?)"
    ensure
      @in_fallback = false
    end
  end

  def request_once(cmd, *args, payload: false, data: nil)
    @retried = false
    # At a faster speed give up sooner: going back to 115200 is the cure.
    tries = @port.baud > BASE_BAUD ? 3 : TRIES
    tries.times do |attempt|
      @retried = attempt.positive?
      seq = next_seq
      args[2] = @read_chunk if cmd == "read" # smaller after a spoiled answer
      text = (["@fs", seq, cmd] + args).join(" ")
      out = FmrbSerialCodec.crc_line(text)
      if data
        (0...data.bytesize).step(DATA_LINE) do |o|
          out << "@fd " << FmrbSerialCodec.b64(data.byteslice(o, DATA_LINE)) << "\n"
        end
      end
      @port.write(out)
      expect = (data ? data.bytesize : 0) + (cmd == "read" ? args[2].to_i : 0)
      deadline = @port.now + 1.5 + (expect * 1.4 * 10 / @port.baud)
      got = +"".b
      fields = wait_status(seq, deadline, got)
      if fields.nil?
        shrink_read if cmd == "read"
        next
      end
      if fields[0] == "ERR"
        next if %w[crc line].include?(fields[1])

        raise DeviceError, fields[1..].join(" ")
      end
      if payload
        len = fields[1].to_i
        crc = fields[2].to_i(16)
        unless got.bytesize == len && Zlib.crc32(got) == crc
          shrink_read if cmd == "read"
          next
        end
        grow_read if cmd == "read"
        return [fields, got]
      end
      return [fields, nil]
    end
    raise NoAnswer, cmd
  end

  # Read lines until the status line of seq: its fields, or nil when the time
  # is up or the board said a line came spoiled ("@FS 0 ERR line").
  def wait_status(seq, deadline, data = nil)
    tag = seq.to_s
    while (line = @port.gets(deadline))
      if line.start_with?("@FD ")
        _, s, b = line.split(" ", 3)
        next unless data && s == tag && b

        begin
          data << FmrbSerialCodec.unb64(b)
        rescue ArgumentError
          next # spoiled; the payload's CRC turns the answer down
        end
      elsif !line.start_with?("@FS ")
        @other_lines += 1
        @other_last = line unless line.strip.empty?
        @boots += 1 if line.start_with?("ESP-ROM:")
        @other_error = line if line.match?(/\AE \(\d+\)|Guru Meditation|abort\(\)/)
      else
        body = FmrbSerialCodec.checked(line)
        # Our answer, spoiled: ask again now rather than at the deadline.
        return nil if body.nil? && line.start_with?("@FS #{tag} ")
        next unless body

        _, s, *fields = body.split(" ")
        return nil if s == "0" && fields[0] == "ERR"
        return fields if s == tag
      end
    end
    nil
  end

  def shrink_read
    @read_chunk = [@read_chunk / 2, READ_MIN].max
  end

  def grow_read
    @read_chunk = [@read_chunk * 2, READ_MAX].min
  end

  def try_baud(baud)
    old = @port.baud
    begin
      request("baud", baud)
    rescue DeviceError
      return false
    end
    switched = @port.now
    @port.set_baud(baud)
    sleep 0.05
    3.times do
      seq = next_seq
      @port.write("\n" + FmrbSerialCodec.crc_line("@fs #{seq} ping"))
      fields = wait_status(seq, @port.now + 0.4)
      if fields && fields[0] == "OK"
        @log.call("serial: #{baud} baud")
        return true
      end
    end
    # The board undoes an unused speed after 2.5 s; meet it at the old one.
    @port.set_baud(old)
    sleep [switched + 2.8 - @port.now, 0].max
    @port.drain
    request("ping")
    @log.call("serial: #{baud} baud did not get through; back at #{old}")
    false
  end
end

# /home to a directory and back, in tools/fmrb_rd_fs.rb's backup layout.
class FmrbSerialHome
  ROOT = "/home"
  MACHINE_DIRS = { "naryav4" => "p4nano", "narya_v3" => "naryav3" }.freeze
  KEYS_DIR = File.expand_path("~/asterism_keys/devices")

  # ~/asterism_keys/devices/<machine>-<mac>/home_backup_<time>, the WiFi
  # backup's naming. A board that does not know its WiFi MAC (a P4 whose
  # WiFi, the C6's, never came up) says mac= empty: then the one directory
  # this PC already has for that machine is used, and with none or several
  # the tool stops rather than file the keys under a wrong name.
  def self.default_dir(status, machine: nil, mac: nil, log: ->(_) {})
    machine ||= MACHINE_DIRS.fetch(status["board"], status["board"])
    mac ||= [status["mac"], status["host"].to_s[/-(\h{6})\z/, 1]].find { |m| m.to_s.match?(/\A\h{6}\z/) && m !~ /\A0+\z/ }
    raise ArgumentError, "cannot tell which board this is; give --machine and --mac, or a directory" unless machine
    stamp = "home_backup_#{Time.now.strftime('%Y%m%d-%H%M%S')}"
    return File.join(KEYS_DIR, "#{machine}-#{mac.downcase}", stamp) if mac

    known = Dir.glob(File.join(KEYS_DIR, "#{machine}-*")).select { |d| File.directory?(d) && d =~ /-\h{6}\z/ }
    if known.size == 1
      log.call("the board does not know its WiFi MAC yet (WiFi has not come up); " \
               "filing under the one #{machine} directory here: #{known.first}")
      return File.join(known.first, stamp)
    end
    raise ArgumentError, "the board does not know its WiFi MAC yet (WiFi has not come up on it), and " \
                         "#{known.empty? ? 'this PC has no' : "this PC has #{known.size}"} #{machine} director" \
                         "#{known.size == 1 ? 'y' : 'ies'} under #{KEYS_DIR}#{known.empty? ? '' : " (#{known.map { |d| File.basename(d) }.join(', ')})"}: " \
                         "give --mac xxxxxx (the last 3 bytes of its WiFi MAC, as in its WiFi name) or a directory"
  end

  def self.private_mkdir(dir)
    missing = []
    d = File.expand_path(dir)
    until File.directory?(d)
      missing.unshift(d)
      d = File.dirname(d)
    end
    missing.each { |m| Dir.mkdir(m, 0o700) }
    File.chmod(0o700, dir)
  end

  def initialize(fs, log)
    @fs = fs
    @log = log
  end

  def backup(dir)
    old_umask = File.umask(0o077)
    self.class.private_mkdir(dir)
    local_root = File.join(dir, "home")
    self.class.private_mkdir(local_root)
    status = @fs.status
    manifest = { "complete" => false, "board" => status["board"], "host" => status["host"], "mac" => status["mac"], "ip" => nil,
                 "via" => "serial", "started" => Time.now.iso8601, "entries" => [] }
    write_manifest(dir, manifest)
    copied = kept = bytes = 0
    @fs.walk(ROOT).each do |e|
      local = File.join(local_root, rel(e["path"]))
      if e["dir"]
        self.class.private_mkdir(local)
        manifest["entries"] << { "path" => e["path"], "dir" => true }
        next
      end
      sum = @fs.md5(e["path"])
      if File.file?(local) && File.size(local) == sum["size"] && Digest::MD5.file(local).hexdigest == sum["md5"]
        kept += 1
      else
        fetch(e["path"], local, sum)
        copied += 1
        @log.call("  #{e['path']} (#{File.size(local)} bytes)")
      end
      bytes += File.size(local)
      manifest["entries"] << { "path" => e["path"], "size" => File.size(local), "md5" => sum["md5"] }
    end
    manifest["complete"] = true
    manifest["finished"] = Time.now.iso8601
    write_manifest(dir, manifest)
    files = manifest["entries"].count { |m| !m["dir"] }
    { files: files, dirs: manifest["entries"].size - files, bytes: bytes, copied: copied, kept: kept }
  ensure
    File.umask(old_umask) if old_umask
  end

  def restore(dir, force)
    local_root = File.join(dir, "home")
    raise ArgumentError, "#{local_root} is not a directory" unless File.directory?(local_root)

    manifest_file = File.join(dir, "manifest.json")
    if File.exist?(manifest_file) && !JSON.parse(File.read(manifest_file))["complete"]
      raise ArgumentError, "#{dir} is an interrupted backup (manifest.json says complete: false); " \
                           "run backup on it again first"
    end
    @fs.mkdir(ROOT)
    on_board = @fs.walk(ROOT).to_h { |e| [e["path"], e] }
    sent = same = bytes = 0
    entries = local_entries(local_root)
    entries.each do |path, local|
      if File.directory?(local)
        @fs.mkdir(path) unless on_board[path] && on_board[path]["dir"]
        next
      end
      data = File.binread(local)
      have = on_board[path]
      if !force && have && !have["dir"] && have["size"] == data.bytesize &&
         @fs.md5(path)["md5"] == Digest::MD5.hexdigest(data)
        same += 1
        next
      end
      @fs.put(path, data) # the board checks what reached its flash before it keeps it
      sent += 1
      bytes += data.bytesize
      @log.call("  #{path} (#{data.bytesize} bytes)")
    end
    backed = entries.map(&:first)
    { sent: sent, same: same, bytes: bytes, extra: (on_board.keys - backed).sort }
  end

  private

  def rel(path)
    path.delete_prefix(ROOT).delete_prefix("/")
  end

  def local_entries(local_root)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: local_root)
       .reject { |r| %w[. ..].include?(File.basename(r)) || r.end_with?(".part") }
       .sort
       .map { |r| ["#{ROOT}/#{r}", File.join(local_root, r)] }
  end

  # Lands under .part, renamed once whole and equal to the board's MD5.
  def fetch(path, local, sum)
    2.times do |attempt|
      data = @fs.get(path)
      if Digest::MD5.hexdigest(data) == sum["md5"]
        part = "#{local}.part"
        File.open(part, "wb", 0o600) { |f| f.write(data) }
        File.rename(part, local)
        return
      end
      raise FmrbSerialFs::DeviceError, "#{path}: two downloads did not match the board's MD5" if attempt == 1
    end
  end

  def write_manifest(dir, manifest)
    file = File.join(dir, "manifest.json")
    File.open("#{file}.part", "w", 0o600) { |f| f.write(JSON.pretty_generate(manifest)) }
    File.rename("#{file}.part", file)
  end
end

module FmrbSerialCli
  module_function

  def default_port
    return ENV["FMRB_SERIAL_PORT"] if ENV["FMRB_SERIAL_PORT"] && !ENV["FMRB_SERIAL_PORT"].empty?

    cache = File.expand_path("../fmruby-core/.serial_port", __dir__)
    if File.exist?(cache)
      p = File.read(cache).strip
      return p if !p.empty? && File.exist?(p)
    end
    "/dev/ttyUSB0"
  end

  def option(args, key)
    i = args.index(key) or return nil
    args.delete_at(i)
    args.delete_at(i)
  end

  def rate(bytes, seconds)
    seconds.positive? ? format("%.1f KB/s", bytes / 1024.0 / seconds) : "-"
  end

  def run(argv, port: nil)
    args = argv.dup
    path = option(args, "-p") || option(args, "--port")
    baud = option(args, "--baud") || "auto"
    wait = (option(args, "--wait") || "60").to_f
    settle = (option(args, "--settle") || "0").to_f
    force = args.delete("--force")
    no_reboot = args.delete("--no-reboot")
    cmd = args.shift or abort usage
    own_port = port.nil?
    port ||= FmrbSerialPort.new(path: path || default_port)
    log = ->(s) { puts s }
    fs = FmrbSerialFs.new(port, log: log)
    fs.settle(settle)
    fs.connect(timeout: wait)
    if baud == "auto"
      fs.speed_up
    elsif baud.to_i > 115_200
      fs.speed_up([baud.to_i])
    end
    t0 = port.now
    case cmd
    when "info"
      fs.info.each { |k, v| puts "#{k}=#{v}" }
      puts "baud=#{port.baud}"
    when "ls"
      fs.list(args.shift || "/").sort_by { |e| e["name"] }.each do |e|
        puts e["dir"] ? format("%10s  %s/", "-", e["name"]) : format("%10d  %s", e["size"], e["name"])
      end
    when "get"
      src = args.shift or abort "get needs a path"
      dst = args.shift || File.basename(src)
      data = fs.get(src)
      File.binwrite(dst, data)
      puts "#{src} -> #{dst} (#{data.bytesize} bytes, #{rate(data.bytesize, port.now - t0)})"
    when "put"
      src = args.shift or abort "put needs a local file and a board path"
      dst = args.shift or abort "put needs a board path"
      data = File.binread(src)
      fs.put(dst, data)
      puts "#{src} -> #{dst} (#{data.bytesize} bytes, #{rate(data.bytesize, port.now - t0)})"
    when "del"
      p = args.shift or abort "del needs a path"
      fs.del(p)
      puts "deleted #{p}"
    when "mkdir"
      p = args.shift or abort "mkdir needs a path"
      puts(fs.mkdir(p)["existed"] ? "exists #{p}" : "created #{p}")
    when "md5"
      p = args.shift or abort "md5 needs a path"
      m = fs.md5(p)
      puts "#{m['md5']}  #{m['size']}  #{p}"
    when "df"
      p = args.shift || "/"
      d = fs.df(p)
      puts "#{p}: #{d['free'] / 1024} KB free of #{d['total'] / 1024} KB"
    when "pull"
      src = args.shift or abort "pull needs a board path and a local directory"
      dst = args.shift or abort "pull needs a local directory"
      puts "pulled #{fs.pull_tree(src, dst, force, log)} files from #{src} to #{dst}"
    when "push"
      src = args.shift or abort "push needs a local directory and a board path"
      dst = args.shift or abort "push needs a board path"
      abort "#{src} is not a directory" unless File.directory?(src)
      puts "pushed #{fs.push_tree(src, dst, force, log)} files from #{src} to #{dst}"
    when "backup"
      machine = option(args, "--machine")
      mac = option(args, "--mac")
      dir = args.shift || FmrbSerialHome.default_dir(fs.status, machine: machine, mac: mac, log: log)
      r = FmrbSerialHome.new(fs, log).backup(dir)
      dt = port.now - t0
      puts "backed up /home: #{r[:files]} files, #{r[:dirs]} directories, #{r[:bytes]} bytes " \
           "(#{r[:copied]} copied, #{r[:kept]} already there, #{format('%.1f', dt)} s #{fs.line_name}), " \
           "each checked by MD5"
      puts "backup=#{File.expand_path(dir)}"
    when "restore"
      dir = args.shift or abort "restore needs the backup directory"
      r = FmrbSerialHome.new(fs, log).restore(File.expand_path(dir), force)
      puts "restored /home: #{r[:sent]} files sent (#{r[:bytes]} bytes), #{r[:same]} already the same " \
           "(#{format('%.1f', port.now - t0)} s #{fs.line_name})"
      unless r[:extra].empty?
        puts "on the board but not in the backup (left as they are):"
        r[:extra].each { |x| puts "  #{x}" }
      end
      # The running system keeps what it read from /home (the desktop's
      # icons, the WiFi settings, the keys) and would write its old copy
      # back over the restored files: restart it so it reads them again.
      if no_reboot
        puts "not rebooting (--no-reboot): restart the board before using it, or what is running " \
             "may write its old settings over the restored /home"
      else
        fs.reboot
        puts "rebooting the board so it reads the restored /home"
        return 0
      end
    when "reboot"
      fs.reboot
      puts "rebooting"
      return 0
    else
      abort usage
    end
    fs.bye
    0
  rescue FmrbSerialFs::NoBoard => e
    warn "error: #{e.message}"
    3
  rescue SystemCallError, IOError => e
    warn "error: the port: #{e.message}"
    3
  rescue FmrbSerialFs::DeviceError, ArgumentError => e
    warn "error: #{e.message}"
    fs&.bye
    1
  ensure
    port&.close if own_port
  end

  def usage
    "usage: fmrb_serial_fs.rb [-p PORT] [--baud auto|N] [--wait S] " \
      "[--settle S] info|ls|get|put|del|mkdir|md5|df|pull|push|backup|restore|reboot ..."
  end
end

exit FmrbSerialCli.run(ARGV) if $PROGRAM_NAME == __FILE__
