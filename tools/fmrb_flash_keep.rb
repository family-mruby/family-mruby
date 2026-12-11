#!/usr/bin/env ruby
# The WiFi halves of flashing a board without losing its /home, for
# `rake flash:keep_home` / `rake flash:app_sync` (fmruby-core
# rakelib/device.rake) and the MCP flash tool's keep_home / app_sync
# (tools/mcp). The flash itself is theirs -- the serial port is -- so this
# does what comes before it and after it, over the development endpoints
# (tools/fmrb_rd_fs.rb, fmruby-core doc/dev_remote_ctl/plan.md).
#
#   ruby tools/fmrb_flash_keep.rb prepare <host> --storage-root <dir> [--dir <backup>]
#       Before a full flash: check that the new image's /etc/wifi.toml will
#       bring WiFi up (the board's own settings are in /home, which the flash
#       replaces), then back /home up with its keys, and the installed apps
#       (/app/usr) beside it. Prints backup=<dir> and
#       name=<mDNS name>.
#   ruby tools/fmrb_flash_keep.rb finish <host> --dir <backup> [--name <mDNS name>] [--timeout s]
#       After it: wait for the board, write /home back and the apps (an app
#       the new image has too stays the image's unless the board's was
#       newer, FmrbAppUsr), reboot, wait again.
#   ruby tools/fmrb_flash_keep.rb name <host>
#       The board's mDNS name (name=fmruby-xxxxxx), to find it again after a flash.
#   ruby tools/fmrb_flash_keep.rb sync <host> --storage-root <dir> [--name <mDNS name>] [--conf] [--prune] [--timeout s]
#       After an app-only flash: wait for the board, then send what differs
#       between the build's storage tree and the board (/home untouched), and
#       when anything was sent ask the launcher to read /app again. Last, the
#       files of the system's part the build no longer has (left over from an
#       older image) are listed; --prune deletes them.
#   ruby tools/fmrb_flash_keep.rb layout <host> --build <dir>
#       Before an app-only flash: check that the board's partition table and
#       font image (the ESP32-P4's font_ja partition, fmruby-core
#       doc/flash_layout F4) are the build's. An app-only flash writes
#       neither, so when they differ it needs one full flash (keep_home).
#       A build without the font partition (the S3 boards) is not checked.
#
# Exit status: 0 done, 1 an error, 3 the board did not come back on WiFi
# (then the message says what to do over serial instead), 4 the board needs
# a full flash first (layout).

require_relative "fmrb_rd_fs"

module FmrbFlashKeep
  module_function

  WAIT_SECS = 240   # a P4 boots and joins WiFi in well under a minute; the
                    # rest is the hard reset after a long write, and DHCP

  def option(args, key)
    i = args.index(key)
    return nil unless i
    args.delete_at(i)
    args.delete_at(i)
  end

  # Whether a board with an empty /home would join a network: wifi_task reads
  # /home/wifi.toml, then /etc/wifi.toml, and uses the first that exists.
  # Only the enable and ssid keys are looked at, and nothing is printed from
  # the file.
  def image_wifi_problem(storage_root)
    file = File.join(storage_root, "etc", "wifi.toml")
    return "the new image has no /etc/wifi.toml (#{file})" unless File.file?(file)
    text = File.read(file)
    return "the new image's /etc/wifi.toml says enable = false" if text =~ /^\s*enable\s*=\s*false\b/
    return "the new image's /etc/wifi.toml names no network (ssid)" unless text =~ /^\s*ssid\s*=\s*"[^"]+"/
    nil
  end

  def serial_hint(dir)
    "Write it back over serial instead (the firmware is already written): " \
      "`ruby fmruby-core/tools/fmrb_serial_fs.rb restore #{dir}` (it restarts the board) " \
      "(firmware 3.2.0 or later). Older firmware: in fmruby-core, " \
      "`rake flash:keep_home_serial READ_FLASH=1 BACKUP=#{dir} STORAGE_ONLY=1`."
  end

  def wait!(host, name, timeout, after_reboot: false, dir: nil)
    got = wait_for_board(host, timeout: timeout, name: name, after_reboot: after_reboot,
                               log: ->(s) { puts s })
    return got[0] if got
    warn "the board did not answer on WiFi within #{timeout} s#{name ? " (#{name})" : ''}."
    warn serial_hint(dir) if dir
    exit 3
  end

  # label => [offset, size] from ESP-IDF's binary partition table: 32-byte
  # entries (magic 0xAA50, type, subtype, offset, size, label[16], flags),
  # ended by the MD5 entry (0xEBEB) or erased flash.
  def partition_table(bin)
    parts = {}
    bin.b.scan(/.{32}/mn).each do |e|
      magic, _type, _sub, off, size, label = e.unpack("vCCVVZ16")
      break unless magic == 0x50AA
      parts[label] = [off, size]
    end
    parts
  end

  FULL_FLASH = "Flash the whole image once, keeping /home: `rake flash:keep_home HOST=...` " \
               "(fmruby-core) or the MCP flash tool with keep_home: true."

  def layout_check(host, build)
    table = File.join(build, "partition_table", "partition-table.bin")
    abort "no partition table in #{build} (rake build:esp32 first)" unless File.exist?(table)
    parts = partition_table(File.binread(table))
    unless parts["font_ja"]
      puts "layout: this build has no font partition; not checked"
      return
    end
    want_layout = %w[storage font_ja].map do |l|
      off, size = parts[l] || (abort "the build's partition table has no #{l}")
      format("%s@0x%x+0x%x", l, off, size)
    end.join(",")
    img = File.join(build, "font_ja.bin")
    want_font = if File.exist?(img)
                  _, ver, _, _, crc = File.binread(img, 24).unpack("a8vvVV")
                  format("v%d crc=%08x", ver, crc)
                end
    st = FmrbFs.new(host).status
    unless st["layout"]
      warn "the board's firmware does not say its flash layout (it predates the font " \
           "partition), so its partition table is the old one. #{FULL_FLASH}"
      exit 4
    end
    if st["layout"] != want_layout
      warn "the board's partitions are #{st['layout']}, this build's are #{want_layout}. #{FULL_FLASH}"
      exit 4
    end
    if want_font && st["font_ja"] != want_font
      warn "the board's font image is \"#{st['font_ja']}\", this build's is \"#{want_font}\"; " \
           "an app-only flash does not write it. #{FULL_FLASH}"
      exit 4
    end
    puts "layout: the board's partitions and font image are this build's (#{want_font || 'no font image'})"
  end

  def run(cmd, args)
    host = args.shift or abort "#{cmd} needs the board's address"
    host = FmrbBoard.resolve(host) || abort("cannot resolve #{host}")
    timeout = (option(args, "--timeout") || WAIT_SECS).to_i
    log = ->(s) { puts s }
    case cmd
    when "name"
      st = FmrbFs.new(host).status
      abort "this firmware's /status has no host (before 2026-11-15)" unless st["host"]
      puts "name=#{st['host']}"
    when "prepare"
      root = option(args, "--storage-root") or abort "prepare needs --storage-root"
      dir = option(args, "--dir")
      if (problem = image_wifi_problem(root))
        warn "not flashing: #{problem}, so the board would not come back on WiFi to have " \
             "its /home written back. Use `rake flash:keep_home_serial` (fmruby-core): it " \
             "copies /home off over the serial line and writes it back after the flash."
        exit 3
      end
      fs = FmrbFs.new(host)
      st = fs.status
      dir ||= File.join(FmrbBoard::KEYS_DIR, FmrbBoard.device_dir_name(st),
                        "home_backup_#{Time.now.strftime('%Y%m%d-%H%M%S')}")
      dir = File.expand_path(dir)
      # An app the image being flashed has at the same version is not copied:
      # the write-back would keep the image's anyway (FmrbAppUsr.same_as_image?).
      r = FmrbHome.new(fs, log).backup(dir, image: FmrbAppUsr.image_records(root))
      puts "not backed up, the image has the same version: #{r[:app_same].join(', ')}" unless r[:app_same].empty?
      puts "backed up /home: #{r[:files]} files, #{r[:dirs]} directories, #{r[:bytes]} bytes; " \
           "/app/usr: #{r[:app_names].size} apps, #{r[:app_files]} files, #{r[:app_bytes]} bytes" \
           "#{r[:verified] ? ', each checked by MD5' : ''}"
      puts "backup=#{dir}"
      puts "name=#{st['host']}" if st["host"]
    when "finish"
      dir = option(args, "--dir") or abort "finish needs --dir"
      dir = File.expand_path(dir)
      name = option(args, "--name")
      name ||= (JSON.parse(File.read(File.join(dir, "manifest.json")))["host"] rescue nil)
      ip = wait!(host, name, timeout, dir: dir)
      puts "the board is back at #{ip}"
      fs = FmrbFs.new(ip)
      r = FmrbHome.new(fs, log).restore(dir, false)
      puts "restored /home: #{r[:sent]} files sent (#{r[:bytes]} bytes), #{r[:same]} already the same"
      FmrbAppUsr.restore_lines(r).each { |l| puts l }
      unless r[:extra].empty?
        puts "on the board but not in the backup (left as they are): #{r[:extra].join(', ')}"
      end
      fs.reboot
      puts "rebooting so the WiFi settings and keys in /home are read"
      ip = wait!(ip, name, timeout, after_reboot: true)
      puts "ip=#{ip}"
    when "sync"
      root = option(args, "--storage-root") or abort "sync needs --storage-root"
      name = option(args, "--name")
      conf = args.delete("--conf")
      prune = args.delete("--prune")
      ip = wait!(host, name, timeout)
      puts "the board is back at #{ip}"
      r = FmrbStorageSync.new(FmrbFs.new(ip), log).run(root, conf: conf, prune: prune)
      puts "sent #{r[:sent]} files (#{r[:bytes]} bytes), #{r[:same]} already the same"
      r[:held].each { |p| puts "#{p} differs and was kept (the board's saved settings; CONF=1 / --conf sends it)" }
      note = FmrbStorageSync.rescan_note(r[:rescan])
      puts note if note
      FmrbStorageSync.leftover_lines(r[:leftover], prune: prune,
                                     hint: "PRUNE=1, or prune: true for the MCP flash").each { |l| puts l }
      unless r[:extra].empty?
        puts "on the board but not in the build (left as they are):"
        r[:extra].each { |p| puts "  #{p}" }
      end
      puts "ip=#{ip}"
    when "layout"
      build = option(args, "--build") or abort "layout needs --build"
      layout_check(host, File.expand_path(build))
    else
      abort "unknown command #{cmd} (prepare|finish|name|sync|layout)"
    end
  rescue FmrbFs::DeviceError, ArgumentError => e
    warn "error: #{e.message}"
    exit 1
  rescue SystemCallError, Net::OpenTimeout, Net::ReadTimeout, SocketError => e
    warn "error: cannot reach the board: #{e.message}"
    exit 1
  end
end

if $PROGRAM_NAME == __FILE__
  $stdout.sync = true
  cmd = ARGV.shift or abort "usage: fmrb_flash_keep.rb prepare|finish|name|sync|layout <host> ..."
  FmrbFlashKeep.run(cmd, ARGV)
end
