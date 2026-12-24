#!/usr/bin/env ruby
# frozen_string_literal: true

# fmrb MCP server -- P1: serial capture + flash for the ESP32 boards.
#
# Register it with Claude Code via the repository's .mcp.json, or by hand:
#   claude mcp add fmrb -- ruby /path/to/family-mruby/tools/mcp/fmrb_mcp_server.rb
#
# The stdio rule: stdout carries JSON-RPC and nothing else. Everything this
# server or its children would print goes to stderr or to a file under
# ~/.fmrb_mcp/ (override with FMRB_MCP_STATE_DIR).
require "base64"
require "json"

begin
  require "mcp"
rescue LoadError
  warn "fmrb-mcp: the `mcp` gem is missing. Install it with: gem install mcp"
  exit 1
end

require_relative "lib/serial_manager"
require_relative "lib/tab5"
require_relative "lib/sim"
require_relative "lib/web"
require_relative "lib/native"

REPO_ROOT = File.expand_path("../..", __dir__)
MANAGER = FmrbMcp::SerialManager.new(repo_root: REPO_ROOT)
TAB5 = FmrbMcp::Tab5.new(repo_root: REPO_ROOT, state_dir: MANAGER.state_dir)
SIM = FmrbMcp::Sim.new(repo_root: REPO_ROOT, state_dir: MANAGER.state_dir)
WEB = FmrbMcp::Web.new(repo_root: REPO_ROOT, state_dir: MANAGER.state_dir)
NATIVE = FmrbMcp::Native.new(repo_root: REPO_ROOT, state_dir: MANAGER.state_dir)

MCP.configure do |config|
  config.exception_reporter = ->(exception, context) do
    warn "fmrb-mcp: #{exception.class}: #{exception.message} #{context.inspect}"
    warn exception.backtrace&.first(5)&.join("\n").to_s
  end
end

# Tool bodies return a Hash; this renders it as pretty JSON text so the model
# sees named fields rather than a wall of prose, and turns our own errors into
# tool errors instead of protocol errors.
def respond
  payload = yield
  MCP::Tool::Response.new([{ type: "text", text: JSON.pretty_generate(payload) }])
rescue FmrbMcp::LockBusy => e
  tool_error("port busy", e.message)
rescue FmrbMcp::Error => e
  tool_error("fmrb-mcp error", e.message)
rescue StandardError => e
  warn "fmrb-mcp: #{e.class}: #{e.message}\n#{e.backtrace&.first(8)&.join("\n")}"
  tool_error(e.class.name, e.message)
end

def tool_error(kind, message)
  MCP::Tool::Response.new(
    [{ type: "text", text: JSON.pretty_generate(error: kind, message: message) }],
    error: true,
  )
end

SERIAL_START = MCP::Tool.define(
  name: "serial_start",
  title: "Start the serial capture",
  description: <<~DESC,
    Open the ESP32 serial port once and keep it open, streaming the log to a
    file that serial_log reads. Start this at the beginning of a session and
    leave it running.

    Why it works this way: opening the port resets the board on most adapters,
    so a "open it only when I want to look" workflow keeps rebooting the thing
    you are trying to observe and hides the crash you are hunting. One long
    capture avoids that; serial_log then never touches the port.

    The port is exclusive. While a capture is open, nothing else can use the
    port -- but you do not need to stop it by hand to flash: the flash tool
    stops and resumes the capture for you.

    Arguments:
      port  - device path. Defaults to the cache in fmruby-core/.serial_port;
              if that is missing, `rake check-port` is run to detect the board
              (it probes with esptool inside docker and takes a while).
              "usbhost:<busid>" (or a bare bus id) names a board kept on the
              USB host PC (below).
      baud  - default 115200.
      reset - false (default) attaches without touching the reset lines
              (--no-reset). true pulses RTS to reset the board first, so the
              log starts at the boot. Use true when you want a clean boot log,
              false when the board is already doing something you do not want
              to interrupt.

    Whether attaching reboots the board, and how much of the boot you get,
    depends on the board. Measured on both paths 2026-08-29:

      Tab5 / ESP32-P4 (USB-Serial-JTAG, /dev/ttyACM0): opening the port
      reboots the chip whichever value you pass -- the log says
      "rst:0x17 (CHIP_USB_UART_RESET)". So reset: false is NOT "attach
      without disturbing it" here; it costs one reboot. It is still the
      better choice on this board: it gives a log that starts at the ROM
      banner. reset: true adds a SECOND reset, and the USB re-enumeration
      that follows swallows the first ~0.4s, so the banner and the reset
      cause are lost and the log starts at the second-stage bootloader
      ("esp_image: segment 1"). Prefer reset: false on a Tab5.

      NARYA / ESP32-S3 (separate USB-UART bridge): reset: false attaches
      without pulsing the reset lines, and reset: true starts the log at the
      ROM banner. Some adapters still glitch DTR/RTS on open, so an attach
      can reboot the board there too, but it is not the rule.

    Either way it costs at most one reboot, once. That is exactly why the
    capture then stays open and serial_log reads the file instead.

    The capture stops on its own after 24 hours, and when this server exits.

    Boards kept on the USB host PC: with USB_HOST in fmruby-core/.env, a
    board switched to local mode there (`ruby fmruby-core/tools/fmrb_remote_usb.rb
    local <busid>`; fmruby-core/tools/remote_usb/README.md) is not on this
    PC at all. Without a port, if such a board's chip is the one of
    fmruby-core/build (or it is the only local board), the capture runs ON
    the USB host PC (the same capture script) and serial_log mirrors its
    log here with rsync. That capture does NOT stop when this server exits;
    serial_stop stops it. The same reset rules apply.
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      port: { type: "string", description: "serial device, e.g. /dev/ttyUSB0 or /dev/ttyACM0" },
      baud: { type: "integer", description: "baud rate (default 115200)" },
      reset: { type: "boolean", description: "pulse RTS to reset the board first (default false)" },
    },
    required: [],
  },
) do |port: nil, baud: nil, reset: false, server_context: nil, **_extra|
  respond { MANAGER.start(port: port, baud: baud, reset: reset) }
end

SERIAL_LOG = MCP::Tool.define(
  name: "serial_log",
  title: "Read the captured serial log",
  description: <<~DESC,
    Read the log file the capture is writing. This never opens the serial
    port, so calling it repeatedly cannot reset the board -- that is the whole
    point of keeping one capture open.

    It also works when no capture is running: you get whatever was captured
    before, with the time of the last write, so you can tell stale output from
    live output.

    For a capture on the USB host PC (see serial_start) each call first
    copies the new part of its log here (rsync, under a second); the port
    is not touched there either.

    Arguments:
      tail  - how many lines to return (default 100, max 5000). Lines are
              counted after filtering.
      grep  - keep only lines containing this text (plain substring).
      regex - treat grep as a Ruby regular expression instead. Note that shell
              grep syntax does not carry over: write "Guru|abort", not
              "Guru\\|abort".

    Useful filters for this firmware:
      "Guru"     crash markers; a healthy boot has none (also try "abort")
      "M1|"      per-step internal RAM snapshots during boot
      "fmrb_task:" per-task stack high-water marks, once about 30 s after
                 boot (every 10 s with uart_stats = true in the board's
                 /etc/system_conf.toml; GET /sys/info has them any time)
      "fmrb_app:"  VM pool and Spinel exception-stack depth
      "spx: hid_lat" input latency, "GFX STATS" graphics timing
                 (the latter with uart_stats = true)
      "rst:0x"   reset causes -- a new one here means the board rebooted.
                 On a Tab5 an attach shows "rst:0x17 (CHIP_USB_UART_RESET)";
                 anything appearing later means something really did reset it
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, idempotent_hint: true },
  input_schema: {
    properties: {
      grep: { type: "string", description: "substring filter (or regexp when regex is true)" },
      tail: { type: "integer", description: "number of lines to return (default 100, max 5000)" },
      regex: { type: "boolean", description: "treat grep as a Ruby regexp (default false)" },
    },
    required: [],
  },
) do |grep: nil, tail: 100, regex: false, server_context: nil, **_extra|
  respond { MANAGER.log(grep: grep, tail: tail, regex: regex) }
end

SERIAL_STOP = MCP::Tool.define(
  name: "serial_stop",
  title: "Stop the serial capture",
  description: <<~DESC,
    Stop the capture and release the port, so a serial monitor, `idf.py
    monitor`, or another session can use it. The log file is kept -- serial_log
    still reads it afterwards.

    You do not need this before flashing (the flash tool handles the port
    itself). Use it when handing the board over to something else, or to clear
    a capture left behind by a server that died.
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true },
  input_schema: { properties: {}, required: [] },
) do |server_context: nil, **_extra|
  respond { MANAGER.stop }
end

BOARD_POWER_TOOL = File.join(REPO_ROOT, "fmruby-core", "tools", "fmrb_remote_usb.rb")

BOARD_POWER = MCP::Tool.define(
  name: "board_power",
  title: "Switch a board's USB power on the USB host PC",
  description: <<~DESC,
    For a board plugged into the USB host PC on the LAN (USB_HOST in
    fmruby-core/.env) and borrowed over usbip: switch the power of its
    hub port with uhubctl there. cycle = give it back (detach), off, wait,
    on, wait until the host lends it again, attach, wait for the serial
    device. A real power-on reset (rst:0x1 POWERON), unlike a reset over the
    serial lines.

    The serial capture is STOPPED first, always (the device goes away under
    it), and is not started again: call serial_start(reset: false) after a
    cycle or on. The board boots while usbip attaches it (2-5 s), so the
    capture usually starts after the ROM banner; look for the later lines.

    busid: the board's bus id on the host (default: the only board, the one
    attached here, or the one matching VIDPID). Without USB_HOST this tool
    does nothing; a board on the Windows side has no power switch.

    A board kept on the USB host PC (local mode, see serial_start): its
    capture there is stopped, the port switched, and after on / cycle the
    tool waits for its serial device there (and keeps it from being lent
    again); nothing is attached here. Start the capture again the same way.

    While the port is off the host's kernel may still list the device;
    that is not a sign that the power did not go off.
  DESC
  annotations: { destructive_hint: true, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[cycle off on], description: "cycle (default), off or on" },
      busid: { type: "string", description: "bus id on the USB host (default: chosen for you)" },
      wait: { type: "number", description: "seconds off during a cycle (default 3)" },
    },
    required: [],
  },
) do |action: "cycle", busid: nil, wait: nil, server_context: nil, **_extra|
  respond do
    stopped = MANAGER.stop
    cmd = ["ruby", BOARD_POWER_TOOL, "power", action, *([busid] if busid), *(["--wait", wait.to_s] if wait)]
    r = FmrbMcp::Sub.run({}, cmd, chdir: MANAGER.core_dir, timeout: 60)
    raise FmrbMcp::Error, "#{action} failed: #{FmrbMcp::Sub.clamp(r[:output].strip, 3000)}" unless r[:ok]
    { ok: true, action: action, capture: stopped[:stopped] ? "stopped (start it again with serial_start)" : "was not running",
      output: FmrbMcp::Sub.clamp(r[:output].strip, 3000) }
  end
end

FLASH = MCP::Tool.define(
  name: "flash",
  title: "Flash the firmware and summarise the boot",
  description: <<~DESC,
    Build-free flash of the already-built firmware in fmruby-core, doing the
    port dance for you: stop the capture, flash, resume the capture with
    --no-reset, then read the fresh log and summarise the boot.

    THE DEFAULT FULL FLASH ERASES THE DEVICE'S /home PARTITION. User data goes
    with it, and so does the TTS API key (the key is injected at build time, so
    a rebuild and reflash restores it -- but anything the user saved on the
    device does not come back). Confirm with the user before full-flashing a
    board they have been using.

    app_only: true writes only the app partition (`rake flash:app`). The
    storage image -- /home included -- is untouched, so no confirmation is
    needed and the write is much faster. Use it when only firmware code
    changed. The trade-off is silent staleness: if flash/ or config/ changed,
    the device keeps the OLD files with no warning. When in doubt about
    whether storage content changed, do a full flash.

    keep_home: true is the full flash that keeps the board's /home and
    /app/usr: they are backed up (/home with its keys) into
    ~/asterism_keys/devices/<machine>-<MAC>/home_backup_<time>/, the board
    is flashed, they are written back and the board rebooted. Two ways
    (keep_home_via):
      - "wifi": a development build on WiFi; the backup and the write-back
        go over WiFi. Keeps /app/usr (apps from the store) too, by the
        same rule as serial.
      - "serial": over the board's serial console (firmware 3.2.0 or later,
        `rake flash:keep_home_serial`, fmruby-core doc/archive/serial_fs); no WiFi
        needed, every file reachable. Keeps /app/usr (apps from the store)
        too: an app the new image also has stays the image's unless the
        board's app_version is newer. A board kept on the USB host PC does
        it there and no copy of the keys stays on that PC. Firmware older
        than 3.2.0 does not answer (exit 3 in the output): app_only-flash
        the new firmware first, then keep_home.
      - "auto" (default): serial when the board is kept on the USB host PC,
        when no board answers on WiFi, or when the new image's
        /etc/wifi.toml would not bring WiFi up; WiFi otherwise.
    If the board does not come back, the result says where the backup is
    and what to run. No confirmation needed: nothing of the user's is lost.
    Slower than app_sync (the whole 16 MB is written).

    app_sync: true is the fastest way to bring a board fully up to date: the
    app partition only, then whatever differs between the build's storage tree
    (fmruby-core/build/storage_root) and the board is sent over WiFi (size,
    then MD5). /home and the board's saved settings (/etc/system_conf.toml)
    are not touched. Files the board has and the build does not are listed:
    those in the system's part (/usr, /help, /lib, /boot, /bin
    and the /app folders the build has) as left over from an older image,
    with their count, total size and the first few paths, and deleted only
    with prune: true; the rest are listed and never deleted. /home, /app/usr,
    /app/test, /mnt, /tmp, /var, /cache, /etc and what config/storage_exclude_common.txt and the build's board's boards/<target>/storage_exclude.txt
    leaves out of the images (apps put later) are not looked at. Build first: the tree
    is what the last build left. On the
    ESP32-P4 it first checks the board's partition table and font image
    (the font_ja partition) against the build's and flashes nothing when
    they differ: an app-only flash writes neither, so use keep_home once.

    ip: the board's address for keep_home / app_sync (resolved like tab5_ip
    when left out).

    A board kept on the USB host PC (local mode, see serial_start) whose
    chip is the build's is flashed THERE when no capture runs on this PC:
    the files the flash needs are copied over and esptool runs on the host
    at 921600 (falling back to 460800, then 115200) -- an app-only flash of
    the NARYAv3 takes about 70 s instead of 5-6 min through usbip. The
    host pauses its capture and resumes it with --no-reset; the boot
    summary reads the mirrored log. keep_home and app_sync go the same way.
    busid: names that board ("3-2.3.2", as `fmrb_remote_usb.rb status`
    lists it; rake's BUSID=) when the host has more than one, or to flash
    it while a capture runs on this PC; keep_home then goes over the serial
    line there (keep_home_via auto).

    Fixed choices, on purpose:
      - FLASH_BAUD=115200 on this PC's port. The rake default of 460800
        frequently fails to connect under WSL2, and CH34x bridges (NARYAv3,
        P4-Nano) are reliable only at 115200. (Not used on the USB host PC.)
      - The target chip comes from FMRB_HW_TARGET (the server's environment,
        else fmruby-core/.env, else config/build.env). This tool never
        changes it; flash what is built.
      - Nothing is rebuilt here. Run the build yourself first.

    Reading the result:
      - "device reports readiness to read but returned no data" means some
        other process holds the port (a serial monitor, `rake monitor`, a
        capture outside this server), not a hardware fault.
      - A log that stops at "boot:0x204 (DOWNLOAD...)" / "waiting for
        download" is a download-mode stall, NOT a boot loop. It happens on the
        Tab5 (USB-Serial-JTAG) because the post-flash hard reset does not
        always take. Ask the user to press the reset button; do not go
        debugging a crash that did not happen.
      - The boot summary counts crash markers (Guru Meditation, abort()); zero
        is healthy.
      - If no capture was running before the flash, none is started after it,
        and there is no boot log. Call serial_start first when you want one.
      - Because the capture resumes with --no-reset, it can attach after the
        boot banner has already scrolled past. A missing banner is not a
        failure; use serial_start(reset: true) for a log that starts at boot.

    Attaching the USB device to WSL is not done here. If the port is missing,
    run `rake attach` in fmruby-core: with USB_HOST set it borrows the board
    from the USB host PC over usbip; otherwise it uses Windows' usbipd (a
    device never shared there needs the user's admin `usbipd bind`).
  DESC
  annotations: { destructive_hint: true, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      app_only: { type: "boolean",
                  description: "write only the app partition; storage (/home) untouched (default false)" },
      keep_home: { type: "boolean",
                   description: "full flash keeping /home and /app/usr: backup, flash, write back, reboot (default false)" },
      app_sync: { type: "boolean",
                  description: "app partition, then the storage files that differ over WiFi; /home untouched (default false)" },
      keep_home_via: { type: "string", enum: %w[auto wifi serial],
                       description: "with keep_home: how /home travels (default auto: serial for a board on the " \
                                    "USB host PC or without WiFi, else WiFi)" },
      ip: { type: "string", description: "the board's address for keep_home / app_sync (default: resolved)" },
      busid: { type: "string",
               description: "flash this board on the USB host PC (bus id such as 3-2.3.2, rake's BUSID=; " \
                            "default: the local board there whose chip is the build's, else this PC's port)" },
      prune: { type: "boolean",
               description: "with app_sync: delete the system's files the build no longer has (left over " \
                            "from an older image; /home, /app/usr, /app/test, /etc and what the images leave out are " \
                            "never touched). Run once " \
                            "without it to see the list (default false)" },
    },
    required: [],
  },
) do |app_only: false, keep_home: false, app_sync: false, ip: nil, prune: false, keep_home_via: "auto",
       busid: nil, server_context: nil, **_extra|
  respond do
    busid = busid.to_s.empty? ? nil : FmrbMcp::SerialManager.check_busid(busid)
    if keep_home || app_sync
      flash_keeping_home(keep_home: keep_home, app_sync: app_sync, app_only: app_only, ip: ip, prune: prune,
                         via: keep_home_via, busid: busid)
    else
      MANAGER.flash(app_only: app_only, busid: busid)
    end
  end
end

# The WiFi halves (tools/fmrb_flash_keep.rb, shared with rake flash:keep_home
# and flash:app_sync) around this server's own flash, so the capture keeps
# running through the board's boot, the write-back and the reboot.
FLASH_KEEP_TOOL = File.join(REPO_ROOT, "tools", "fmrb_flash_keep.rb")
FLASH_KEEP_TIMEOUT = 1200

def flash_keeping_home(keep_home:, app_sync:, app_only:, ip:, prune: false, via: "auto", busid: nil)
  raise FmrbMcp::Error, "keep_home and app_sync are two different flashes; pick one" if keep_home && app_sync
  raise FmrbMcp::Error, "prune goes with app_sync only" if prune && !app_sync
  raise FmrbMcp::Error, "keep_home is a full flash; it does not combine with app_only" if keep_home && app_only
  raise FmrbMcp::Error, "keep_home_via is auto, wifi or serial" unless %w[auto wifi serial].include?(via.to_s)
  root = File.join(MANAGER.core_dir, "build", "storage_root")
  raise FmrbMcp::Error, "no ESP32 build (#{root}): run rake build:esp32 in fmruby-core first" unless File.directory?(root)
  if keep_home && via == "serial"
    return flash_keep_home_serial("asked for", busid: busid)
  end
  if keep_home && via == "auto" && (host_board = busid || MANAGER.usb_host_board)
    return flash_keep_home_serial("the board (#{host_board}) is kept on the USB host PC", busid: busid)
  end
  begin
    host = TAB5.resolve(ip)[:ip]
  rescue FmrbMcp::Error => e
    raise unless keep_home && via == "auto"
    return flash_keep_home_serial("no board answered on WiFi (#{e.message.lines.first.strip})", busid: busid)
  end
  keep = ->(*args) do
    FmrbMcp::Sub.run({}, ["ruby", FLASH_KEEP_TOOL, *args], chdir: REPO_ROOT, timeout: FLASH_KEEP_TIMEOUT)
  end
  if keep_home
    pre = keep.call("prepare", host, "--storage-root", root)
    if !pre[:ok] && pre[:status] == 3 && via == "auto"
      return flash_keep_home_serial("the new image would not bring WiFi up " \
                                    "(#{pre[:output].strip.lines.last.to_s.strip[0, 200]})", busid: busid)
    end
    unless pre[:ok]
      raise FmrbMcp::Error, "nothing was flashed: #{FmrbMcp::Sub.clamp(pre[:output].strip, 4000)}"
    end
    backup = pre[:output][/^backup=(.+)$/, 1]
    name = pre[:output][/^name=(.+)$/, 1]
    result = MANAGER.flash(app_only: false, busid: busid)
    unless result[:ok]
      result[:keep_home] = { backup: backup, note: "the flash failed, so nothing was written back; " \
                                                   "/home is saved in the backup" }
      return result
    end
    fin = keep.call("finish", host, "--dir", backup, *(name ? ["--name", name] : []))
    result[:keep_home] = { ok: fin[:ok], backup: backup,
                           prepare: FmrbMcp::Sub.clamp(pre[:output].strip, 8000),
                           finish: FmrbMcp::Sub.clamp(fin[:output].strip, 8000) }
    result[:ok] &&= fin[:ok]
  else
    # An app-only flash writes neither the partition table nor the P4's font
    # partition (fmruby-core doc/flash_layout F4): when the board's differ
    # from the build's, it needs keep_home first.
    lay = keep.call("layout", host, "--build", File.join(MANAGER.core_dir, "build"))
    unless lay[:ok]
      raise FmrbMcp::Error, "nothing was flashed: #{FmrbMcp::Sub.clamp(lay[:output].strip, 4000)}"
    end
    name = keep.call("name", host)[:output][/^name=(.+)$/, 1]
    result = MANAGER.flash(app_only: true, busid: busid)
    return result unless result[:ok]
    sync = keep.call("sync", host, "--storage-root", root, *(name ? ["--name", name] : []),
                     *(prune ? ["--prune"] : []))
    result[:app_sync] = { ok: sync[:ok], output: FmrbMcp::Sub.clamp(sync[:output].strip, 8000) }
    result[:ok] &&= sync[:ok]
  end
  result
end

# keep_home over the serial console (rake flash:keep_home_serial, fmruby-core
# doc/archive/serial_fs) with the flash tool's port handling: this PC's port with the
# capture paused, or the board on the USB host PC, where the serial tool runs.
FLASH_KEEP_SERIAL_TIMEOUT = 1800

def flash_keep_home_serial(why, busid: nil)
  result = MANAGER.flash(rake_target: "flash:keep_home_serial", timeout: FLASH_KEEP_SERIAL_TIMEOUT, busid: busid)
  backup = result[:output].to_s.scan(/^backup=(.+)$/).flatten.last
  note = "over the serial line: #{why}"
  if !result[:ok] && result[:output].to_s.include?("exit 3")
    note += ". The board did not answer: firmware older than 3.2.0 has no files over serial -- " \
            "app_only-flash the new firmware first, then keep_home again"
  end
  result[:keep_home] = { via: "serial", ok: result[:ok], backup: backup, note: note }
  result
end

# --- Modern boards (ESP32-P4) over WiFi -------------------------------------
#
# Named tab5_* because the Tab5 came first; they drive any Modern board with
# the remote desktop (Tab5, CoreP4X, NARYAv4 / P4-Nano). None of these take a
# required address: the board is on DHCP, so a hard-coded IP is a bug waiting
# to happen. They resolve it, check it against the board's own /status, and
# cache it for five minutes -- per board: selector (tools/fmrb_rd_find.rb).

TAB5_NOTE = <<~NOTE
  These tools drive any Modern board (ESP32-P4: Tab5, CoreP4X, NARYAv4 /
  P4-Nano); the names say tab5 for history. The Retro board (NARYA/S3) has no
  remote desktop and cannot be driven this way -- use the Linux simulation, or
  ask the user to press the keys.

  Several boards can share the network, and all of them answer the shared
  name fmruby.local, so without `board` you get whichever answers first (the
  notes say when that is not a Tab5, or when others are there too). Pass
  board: a machine kind ("tab5", "corep4x", "naryav4": the board whose
  /status says that) or a host name ("fmruby-XXXXXX", each board's own
  mDNS name), and use the same value on every call of a session. A kind
  that several boards share is an error listing their host names; pick one.
  The result's `board` says which board answered.

  A development build (FMRB_DEV_REMOTE_CTL, the default) answers anyone on the
  network. A release build answers a paired PC only: when a tool says 401,
  ask the user to turn on Config > Remote control on the board (it stays on,
  across restarts, until turned off) and, the first time, to step it on to
  "Pair a PC" and read you the six-digit number shown there (the board takes
  it only while that shows); then tab5_ip with pair_code. The token is kept
  per board in ~/.config/fmrb/ and sent from then on. A release build also
  writes only under /home, /app and /mnt/sd. A 404 for /app or /fs means a release firmware from
  before 2026-11-16, not a broken board.

  A crash takes WiFi down with it, so when the board stops answering, the log
  that matters is on the serial line: serial_start / serial_log on this same
  server.
NOTE

TAB5_IP = MCP::Tool.define(
  name: "tab5_ip",
  title: "Find a Modern board on the network",
  description: <<~DESC,
    Resolve the board's address and confirm it is answering, returning what
    its own /status says (ip, board kind, host name, whether it is streaming,
    fps, kbps).

    You rarely need to call this: every other tab5_* tool resolves the address
    itself. Reach for it when one of them cannot find the board and you want
    to see the resolution attempts, or after a reboot to confirm the board is
    back.

    The address comes from mDNS (fmruby.local -- through the Windows resolver
    on WSL, avahi/getent otherwise) and is cached for five minutes. A cached
    address that stops answering is thrown away and resolved again rather than
    retried, because DHCP hands the board a different one on every boot.

    board: "corep4x" (a kind) or "fmruby-XXXXXX" (a host name) picks one
    board when several are on the network: the boards are found by an mDNS
    query for the service they advertise and by the names this PC already
    knows, and the one whose /status matches is used (cached per selector).
    The notes list the other boards that answered, so tab5_ip with no
    arguments is also the way to see what is on the network.

    refresh: true skips the cache. ip: "1.2.3.4" pins an address for this call
    (it is still checked before use, and against board when both are given).

    pair_code: "123456" pairs this PC with a release build: the number the
    board shows in Config > Remote control > Pair a PC (the user reads it to
    you, and leaves it showing until you have paired). Needed once per board;
    a development build answers that it needs none.

    #{TAB5_NOTE}
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
      refresh: { type: "boolean", description: "ignore the cached address (default false)" },
      pair_code: { type: "string", description: "the number shown in Config > Remote control > Pair a PC on a release build" },
    },
    required: [],
  },
) do |ip: nil, refresh: false, pair_code: nil, board: nil, server_context: nil, **_extra|
  respond do
    if pair_code && !pair_code.to_s.empty?
      TAB5.pair(pair_code.to_s, ip: ip, board: board)
    else
      TAB5.resolve(ip, refresh: refresh, board: board)
    end
  end
end

TAB5_SCREENSHOT = MCP::Tool.define(
  name: "tab5_screenshot",
  title: "See a Modern board's screen",
  description: <<~DESC,
    Grab one frame from the board's screen and return it as an image, so you
    can look at it directly instead of saving a file and opening it.

    The frame is the frame buffer, which is also the coordinate system
    tab5_input uses, whatever size the picture looks on screen: 426x240 on a
    Tab5, 640x360 while a fullscreen app is in the high-resolution mode (and
    on a board whose screen is set to that size, such as the P4-Nano by
    default), 480x480 on the CoreP4X; frame_size in the text part says which. The
    JPEG is also written to a file (the path comes back in the text part) for
    tools that want the bytes, such as fmrb_pngdiff.rb.

    Drawing reaches the screen when the app presents, not when it draws, so a
    shot taken immediately after an input can show the frame before the
    change. If the screen looks unchanged, take another one before concluding
    that the input did nothing.

    A board with no remote desktop but a screen of its own (the AtomS3R, on
    an ip you pass) answers with its raw frame buffer instead: the picture
    comes back as a PNG at the screen's own size (128x128 there), and
    frame_size says so.

    #{TAB5_NOTE}
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
    },
    required: [],
  },
) do |ip: nil, board: nil, server_context: nil, **_extra|
  begin
    shot = TAB5.screenshot(ip: ip, board: board)
    MCP::Tool::Response.new([
      { type: "image", data: shot[:data], mimeType: shot[:mime_type] || "image/jpeg" },
      { type: "text", text: JSON.pretty_generate(shot.reject { |k, _| k == :data || k == :mime_type }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

TAB5_INPUT = MCP::Tool.define(
  name: "tab5_input",
  title: "Click and type on a Modern board",
  description: <<~DESC,
    Send mouse and keyboard events to the board. They join the firmware's
    normal input path, so global hotkeys work too (Ctrl+Q quits an app,
    Ctrl+Tab switches focus, F10 opens the menu bar, F11 is fullscreen).

    `commands` is one string, executed left to right:

      click X Y | rclick X Y | dclick X Y | move X Y | mdown X Y | mup X Y
      drag X1 Y1 X2 Y2 | wheel N | key NAME | key ctrl+NAME | keydown NAME
      keyup NAME | sleep MS

    e.g. "click 6 5 sleep 500 click 15 17" or "key ctrl+tab".

    `wheel N` turns the mouse wheel N notches, positive away from the user
    (which scrolls a view towards its start). It has no coordinates of its
    own: it happens wherever the pointer was last put on this command line,
    so put a `move X Y` in front of it. The event goes to the focused window,
    not the one under the pointer.

    Coordinates are frame-buffer coordinates, the same system
    tab5_screenshot returns -- unrelated to how large the window looks. On a
    Tab5 that is 426x240, or 640x360 while a fullscreen app is in the
    high-resolution mode (the editor, and apps whose .app.toml says
    fullscreen_hires); other boards have their own sizes. The
    frame_size of a fresh tab5_screenshot says which. The board clamps
    to the current size and does not scale, so coordinates meant for the
    other size land in the wrong place.

    Moving a window takes `drag`, not `click`: a title bar only follows a
    pointer that actually moves while the button is held. Click the window
    first to focus it, then drag it.

    Key names are the ones in the tool's scancode table: a-z, 0-9, f1-f12,
    arrows, tab, esc, enter, space, backspace, and a few symbols. An unknown
    name comes back as an error naming the key.

    Two things this cannot tell you. The Tab5's touch screen is relative
    (a tap moves the cursor from where it was), so a UI that depends on
    absolute touch positions cannot be judged from injected events -- ask the
    user to try it by hand. And these events look exactly like the user's own,
    so if they may be using the board right now, ask before interrupting.

    #{TAB5_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      commands: { type: "string", description: "e.g. \"click 6 5 sleep 300 key enter\"" },
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
    },
    required: ["commands"],
  },
) do |commands:, ip: nil, board: nil, server_context: nil, **_extra|
  respond { TAB5.input(commands, ip: ip, board: board) }
end

TAB5_APP = MCP::Tool.define(
  name: "tab5_app",
  title: "Start, list and stop apps on a Modern board",
  description: <<~DESC,
    Drive apps by path instead of through the launcher: no menu, no scrolling
    to the right row, nothing that breaks when the list moves.

      action: "launch", path: "/app/demo/spinel_hello.app.rb"   -> returns a pid
      action: "ps"                                              -> pid, name, state
      action: "kill",   pid: 7

    Only user apps can be killed; the firmware refuses the kernel, the host
    and the system desktop, so a slip cannot take the screen down.

    With tab5_fs this is the development loop that needs no reflashing at all:
    put the .app.rb (and its .app.toml) under /app, launch it, look with
    tab5_screenshot, kill it, put the next version.

    #{TAB5_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[launch ps kill], description: "launch, ps or kill" },
      path: { type: "string", description: "app path for launch, e.g. /app/demo/spinel_hello.app.rb" },
      pid: { type: "integer", description: "pid for kill (from action: ps)" },
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
    },
    required: ["action"],
  },
) do |action:, path: nil, pid: nil, ip: nil, board: nil, server_context: nil, **_extra|
  respond { TAB5.app(action: action, path: path, pid: pid, ip: ip, board: board) }
end

TAB5_FS = MCP::Tool.define(
  name: "tab5_fs",
  title: "Move files to and from a Modern board",
  description: <<~DESC,
    Read and write the board's filesystem over WiFi.

      action: "ls",    device_path: "/app"
      action: "get",   device_path: "/mnt/sd/shot.jpg", local_path: "shot.jpg"
      action: "put",   local_path: "my.app.rb", device_path: "/app/test/my.app.rb"
      action: "mkdir", device_path: "/app/test"
      action: "del",   device_path: "/app/test/my.app.rb"
      action: "pull",  device_path: "/mnt/sd/picorabbit", local_path: "./exports"
      action: "push",  local_path: "./myapp", device_path: "/app/myapp"
      action: "rmr",   device_path: "/app/test"
      action: "df"                                      -> free space of the storage
      action: "tests_push", names: ["ckpt_counter"]     -> test apps to /app/test
      action: "tests_clean"                             -> /app/test deleted
      action: "tests_ls"
      action: "extra", names: ["usr/share/sounds/sine440_16k.wav"] -> a path under flash/
      action: "extra_remove", names: ["usr/share/sounds/sine440_16k.wav"]

    No storage image carries the test apps (fmruby-core/flash/app/test) or
    the other files in config/storage_exclude_common.txt (test tones and the
    like; extra puts any path under flash/). Before launching a test
    app on the board, tests_push it (by base name; no names sends them all);
    it sends only what is missing or differs, and when the free space would
    fall under 512 KB it first deletes the test files put there earliest that
    this push does not need. Keep them while a series of tests goes on and
    call tests_clean at its end. The launcher lists pushed apps only after a
    rescan (right click on the desktop); tab5_app launch by path works at once.

    A development build (the default) reaches every path, /etc and the files
    that hold keys and passwords included; any ".." is refused. A board on
    firmware from before 2026-11-15 limits paths to /app, /home, /usr/share and
    /mnt/sd and never hands out a key. Whatever you get from /home/asterism,
    wifi.toml or secrets.toml holds secrets: do not print it, and keep copies
    only under ~/asterism_keys/ (the flash tool's keep_home does /home
    backups for you).

    put writes to a temporary name and renames, so an interrupted upload does
    not leave a half-written file. pull and push skip files whose size already
    matches; force: true copies everything.

    Two things worth knowing: a large transfer pauses the remote desktop
    stream until it finishes (it comes back on its own), and "rmr" deletes a
    whole tree with no confirmation -- do not call it without the user asking
    for that deletion.

    #{TAB5_NOTE}
  DESC
  annotations: { destructive_hint: true, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[ls get put push pull mkdir del rmr df tests_push tests_clean tests_ls extra
                                           extra_remove],
                description: "ls, get, put, push, pull, mkdir, del, rmr, df, tests_push, tests_clean, tests_ls, " \
                             "extra or extra_remove" },
      names: { type: "array", items: { type: "string" },
               description: "for tests_push: test app base names (none: all); for extra(_remove): paths under flash/" },
      device_path: { type: "string", description: "path on the board (/app, /home, /usr/share, /mnt/sd, ...)" },
      local_path: { type: "string", description: "path on this machine" },
      force: { type: "boolean", description: "for pull/push: copy even when sizes match" },
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
    },
    required: ["action"],
  },
) do |action:, device_path: nil, local_path: nil, force: false, ip: nil, names: nil, board: nil, server_context: nil,
    **_extra|
  respond { TAB5.fs(action: action, device_path: device_path, local_path: local_path,
                    force: force, ip: ip, names: names, board: board) }
end

TAB5_AUDIO = MCP::Tool.define(
  name: "tab5_audio",
  title: "Mute or set the volume of a Modern board",
  description: <<~DESC,
    The machine's own mute switch and volume, over WiFi:

      action: "get"                    -> muted, volume
      action: "mute"  / "unmute"
      action: "volume", level: 0..10   (0 = silence, 10 = loudest)

    Mute is like a speaker's switch: everything keeps playing and only the
    output goes silent (the codec is muted too). Volume is separate; unmuting
    comes back at it.

    The user may be on a call. Mute BEFORE you launch anything that might make
    a sound, and before a reboot or an app-only flash: both settings are saved
    in the board's /etc/system_conf.toml, so the next boot (its beep and the
    desktop's jingle included) stays silent. A FULL flash rewrites
    /etc/system_conf.toml from config/ and so resets them to the defaults
    (unmuted) -- the boot after it makes sound; flash app_only to keep them.

    Works on any board whose firmware has the development remote control and
    is new enough to have /audio (the Modern boards: Tab5, CoreP4X, NARYAv4).

    #{TAB5_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[get mute unmute volume],
                description: "get, mute, unmute or volume" },
      level: { type: "integer", minimum: 0, maximum: 10,
               description: "for volume: 0 (silence) to 10" },
      ip: { type: "string", description: "use this address instead of resolving" },
      board: { type: "string", description: "which board: a machine kind (tab5, corep4x, naryav4) or a host name (fmruby-XXXXXX); default: the shared name" },
    },
    required: ["action"],
  },
) do |action:, level: nil, ip: nil, board: nil, server_context: nil, **_extra|
  respond { TAB5.audio(action: action, level: level, ip: ip, board: board) }
end

# --- Linux simulation (docker) ---------------------------------------------

SIM_NOTE = <<~NOTE
  The simulation runs the same core and graphics-audio code as the boards, on
  this machine, in three docker containers. It is the cheapest place to check
  a change; what it cannot tell you is how something sounds, how NTSC output
  looks, or how the real hardware behaves.

  Coordinates and resolution follow the hardware target (FMRB_HW_TARGET in
  fmruby-core/.env, else config/build.env):
  Retro (NARYAv3 and friends) is 320x240, Modern (TAB5, NARYAv4) is 426x240
  (640x360 or 480x480 when flash/etc/system_conf.toml asks for it; 480x480 is
  the CoreP4X's square screen and has no high-resolution mode).
  sim_up reports the size it actually came up at. On Modern, while a
  fullscreen app in the high-resolution mode is on top (the editor in
  fullscreen, and apps whose .app.toml says fullscreen_hires, e.g. mahjong),
  the frame buffer is 640x360 instead: sim_screenshot returns 640x360 frames
  and sim_input takes 640x360 coordinates until it leaves (F11, Ctrl+Tab
  park, quit or kill). Take a screenshot to see which size is current.
NOTE

SIM_UP = MCP::Tool.define(
  name: "sim_up",
  title: "Start the Linux simulation",
  description: <<~DESC,
    Bring the simulation up (headless by default) and return the first frame,
    so you can see it booted rather than assume it.

    Three things it refuses to do quietly. It checks both ELFs are really
    x86-64 before starting anything (both repositories build the sim in
    build-linux/, its own build directory beside the ESP32 build/, so
    building for a board does not take it away). It refuses a core or a
    graphics-audio built from older sources than the tree's: `rake
    build:linux` in each stamps what it was made from
    (fmruby-core/tools/build_stamp.rb, kinds linux and ga-linux: HEAD and the
    changed files of main/, components/, sig/, lib/, config/ ...; flash/ is
    read live and does not count), and the refusal names the newer files and
    the rebuild command (`cd fmruby-core && rake build:linux`, a minute or
    less after a small change). allow_stale: true starts it anyway. And if the stack comes up at
    the wrong resolution it restarts once by itself: graphics-audio remembers
    the frame-buffer size and applies a change on the next boot, so the first
    run after switching hardware targets is stale.

    A stack that is already running is reused as-is, never recreated -- the
    user may have a GUI run open. When that happens you are told, and a
    resolution mismatch on a reused stack is reported rather than fixed.

    It also refuses an sdl2-display image built from other sources than the
    working tree's (fmruby-core's shm_display.h and fmrb_hid_event.h in
    components/fmrb_wire, sdl2-display/main.c):
    `docker compose up` reuses an image instead of rebuilding it, and an old
    image reads the shared memory at the wrong offsets. The error names the
    command (docker compose build sdl2-display).

    gui: true uses a real X11 window instead of the headless SDL driver.

    The whole stack always goes up and down together. There is no
    single-container restart, because restarting core alone leaves the frame
    buffer dead while `docker compose ps` still says Up.

    #{SIM_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      gui: { type: "boolean", description: "show an X11 window (default false, headless)" },
      allow_stale: { type: "boolean",
                     description: "start a build older than its sources anyway (default false: refused)" },
    },
    required: [],
  },
) do |gui: false, allow_stale: false, server_context: nil, **_extra|
  begin
    r = SIM.up(gui: gui, allow_stale: allow_stale)
    shot = File.exist?(r[:png]) ? Base64.strict_encode64(File.binread(r[:png])) : nil
    content = []
    content << { type: "image", data: shot, mimeType: "image/png" } if shot
    content << { type: "text", text: JSON.pretty_generate(r) }
    MCP::Tool::Response.new(content)
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

SIM_DOWN = MCP::Tool.define(
  name: "sim_down",
  title: "Stop the Linux simulation",
  description: <<~DESC,
    Take the whole stack down (docker compose down) and forget its state.

    If the stack was already running when the sim tools first saw it, this
    refuses: it is the user's or another session's, possibly a GUI run they are
    watching. force: true takes it down anyway -- ask first.

    Tidy up with this when you are done verifying, so the next session starts
    from a known state.

    #{SIM_NOTE}
  DESC
  annotations: { destructive_hint: true, idempotent_hint: true },
  input_schema: {
    properties: { force: { type: "boolean", description: "take down a stack this server did not start" } },
    required: [],
  },
) do |force: false, server_context: nil, **_extra|
  respond { SIM.down(force: force) }
end

SIM_SCREENSHOT = MCP::Tool.define(
  name: "sim_screenshot",
  title: "See the simulation's screen",
  description: <<~DESC,
    Capture the current frame from the simulation's shared-memory frame buffer
    and return it as an image. The PNG is also written to a file (the path is
    in the text part) for tools like fmrb_pngdiff.rb.

    Drawing reaches the screen when the app presents, not when it draws, so a
    shot taken right after an input can still show the old frame. If nothing
    changed, take another one before deciding the input did nothing.

    wait: seconds to wait for a completed frame (the capture needs one).

    #{SIM_NOTE}
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, idempotent_hint: true },
  input_schema: {
    properties: { wait: { type: "integer", description: "seconds to wait for a frame (default: none)" } },
    required: [],
  },
) do |wait: nil, server_context: nil, **_extra|
  begin
    shot = SIM.screenshot(wait: wait)
    MCP::Tool::Response.new([
      { type: "image", data: shot[:data], mimeType: "image/png" },
      { type: "text", text: JSON.pretty_generate(shot.reject { |k, _| k == :data }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

SIM_INPUT = MCP::Tool.define(
  name: "sim_input",
  title: "Click and type in the simulation",
  description: <<~DESC,
    Send synthetic mouse and keyboard events. They are injected into the same
    input stream real SDL events use, so nothing downstream can tell them apart.

    `commands` is one string, executed left to right:

      move X Y | click X Y | down X Y | up X Y | key NAME | key shift+NAME
      keydown NAME | keyup NAME | text "STRING" | sleep MS

    Quote a string that contains spaces: text "hello world" arrives as one
    argument. A double click is click, sleep 120, click.

    Worth knowing before you trust a result:
      - Coordinates are frame-buffer coordinates; the size is whatever sim_up
        or sim_screenshot reported (320x240 Retro, 426x240 Modern, 640x360
        while a Modern fullscreen app is in the high-resolution mode).
      - Key handling in app code must read ev[:scancode]; ev[:keycode] here is
        an SDL keysym and differs from the device.
      - alt+ works (key alt+x): the modifier byte carries Alt since
        2026-12-12; an older sdl2-display image drops it.
      - Kana input: toggle with key ctrl+space (works on any layout);
        key zenkaku only on a JP layout. In kana mode `text` becomes romaji
        composition (text "kya" gives きゃ).
      - `key` is a tap (press and release 40ms apart; a game that polls on a
        50ms tick may miss it). To hold a key, as a game's walk needs, use
        keydown NAME, sleep MS, keyup NAME (e.g. "keydown right sleep 3000
        keyup right").
      - A newly added app does not appear in the launcher until it is
        rescanned (right-click, i.e. click with button 3). Launching by path
        with sim_app skips the launcher entirely.

    #{SIM_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      commands: { type: "string", description: "e.g. \"click 30 55 sleep 120 click 30 55\"" },
    },
    required: ["commands"],
  },
) do |commands:, server_context: nil, **_extra|
  respond { SIM.input(commands) }
end

SIM_APP = MCP::Tool.define(
  name: "sim_app",
  title: "Start, list and stop apps in the simulation",
  description: <<~DESC,
    Drive apps by path through the simulation's debug server, the way tab5_app
    does over WiFi:

      action: "spawn", path: "/app/demo/kamon.app.rb"   -> returns a pid
      action: "ps"
      action: "kill",  pid: 5

    Paths are the device's, not this machine's (/app, /home, /usr/share).
    Launching by path needs no launcher interaction, so a newly added app runs
    without the right-click rescan the launcher would need.

    The debug server lives inside the running simulation: sim_up first, or the
    connection is simply refused.

    #{SIM_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[spawn ps kill], description: "spawn, ps or kill" },
      path: { type: "string", description: "app path for spawn, e.g. /app/demo/kamon.app.rb" },
      pid: { type: "integer", description: "pid for kill (from action: ps)" },
    },
    required: ["action"],
  },
) do |action:, path: nil, pid: nil, server_context: nil, **_extra|
  respond { SIM.app(action: action, path: path, pid: pid) }
end

SIM_AUDIO = MCP::Tool.define(
  name: "sim_audio",
  title: "Mute or set the volume of the simulation",
  description: <<~DESC,
    The simulated machine's mute switch and volume, through its debug server:

      action: "get"                    -> muted, volume
      action: "mute"  / "unmute"
      action: "volume", level: 0..10   (0 = silence, 10 = loudest)

    The simulation runs headless and plays through no speaker, so this is for
    checking the feature itself: the samples graphics-audio writes out are
    scaled (volume) or zeroed (mute) at its last output stage, which
    tools/fmrb_audio_probe.rb measures directly. Both settings are saved
    (core: flash/etc/system_conf.toml, graphics-audio: its own
    flash/etc/audio_output_linux.txt), so they survive sim_down / sim_up -- but a
    `rake build:linux` regenerates system_conf.toml from config/ and the core
    then puts graphics-audio back to the defaults at the next boot.

    #{SIM_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[get mute unmute volume],
                description: "get, mute, unmute or volume" },
      level: { type: "integer", minimum: 0, maximum: 10,
               description: "for volume: 0 (silence) to 10" },
    },
    required: ["action"],
  },
) do |action:, level: nil, server_context: nil, **_extra|
  respond { SIM.audio(action: action, level: level) }
end

# --- the native Linux program ----------------------------------------------

NATIVE_NOTE = <<~NOTE
  The native program is the Modern machine's firmware built as one x86-64
  Linux process (fmruby-core/native/, doc/linux_native/): no docker, no
  second chip, the same core, display task and apps as the Tab5. It runs
  headless here (an SDL window with the dummy driver) and can run AT THE
  SAME TIME as the sim and the browser build -- its sockets
  (/tmp/fmrb-native-<uid>) and debug port (5565) are its own. Build it first
  in fmruby-core: rake native:mruby (once), rake native:core.

  Which screen, input and sound backends it uses is a machine definition
  (fmruby-core/config/machines/: sdl, cardputer_zero, cardputer_zero_hdmi,
  linux_pc_drm), picked with native_up's machine. On this PC only "sdl"
  runs; the others need a framebuffer, a DRM display, evdev devices or a
  sound card and are refused at start with the reason (that refusal is the
  check that they are wired up). Screen 426x240, or 640x360 while a
  fullscreen high-resolution app is up, as on the Tab5.
NOTE

NATIVE_UP = MCP::Tool.define(
  name: "native_up",
  title: "Start the native Linux program",
  description: <<~DESC,
    Start the native program headless and return its first frame.

      machine    the machine definition, by name (sdl, cardputer_zero_hdmi,
                 ...) or path; default sdl. A machine this system cannot run
                 is refused with the reason, and this tool returns that as
                 its error.
      engine     standard (Spinel kernel and editor, the default) or mruby
                 (native/build-mruby, rake native:core NATIVE_ENGINE=mruby)
      set        ["display.rotate=90", ...]: fields over the definition
      alsa_file  play through ALSA into alsa-lib's file plugin instead of
                 SDL (an asoundrc of its own): the sound lands in
                 /tmp/fmrb-native-<uid>/audio.raw, which
                 `ruby tools/fmrb_native.rb audio` measures
      gui        open a real window (WSLg) instead

    A program that is already running is reused as it is (the options are
    then not applied; you are told).

    A program built from older sources than the tree's is refused: rake
    native:core stamps what it was made from (fmruby-core/tools/
    build_stamp.rb), and the refusal names the newer files and the rebuild
    command. allow_stale: true starts it anyway.

    #{NATIVE_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      machine: { type: "string", description: "machine definition name or path (default sdl)" },
      engine: { type: "string", enum: %w[standard mruby], description: "standard (default) or mruby" },
      set: { type: "array", items: { type: "string" }, description: "KEY=VALUE fields over the definition" },
      alsa_file: { type: "boolean", description: "sound through ALSA into a file (default false)" },
      gui: { type: "boolean", description: "open a window (default false, headless)" },
      allow_stale: { type: "boolean",
                     description: "start a build older than its sources anyway (default false: refused)" },
    },
    required: [],
  },
) do |machine: nil, engine: nil, set: nil, alsa_file: false, gui: false, allow_stale: false,
      server_context: nil, **_extra|
  begin
    r = NATIVE.up(machine: machine, engine: engine, gui: gui, set: set, alsa_file: alsa_file,
                  allow_stale: allow_stale)
    content = [{ type: "image", data: r[:data], mimeType: "image/png" },
               { type: "text", text: JSON.pretty_generate(r.reject { |k, _| k == :data }) }]
    MCP::Tool::Response.new(content)
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

NATIVE_DOWN = MCP::Tool.define(
  name: "native_down",
  title: "Stop the native Linux program",
  description: <<~DESC,
    Ask the native program to quit (SIGTERM, then SIGKILL, if it does not).

    If it was already running when the native tools first saw it, this
    refuses: it is the user's or another session's, possibly a window they
    are using. force: true stops it anyway -- ask first.

    #{NATIVE_NOTE}
  DESC
  annotations: { destructive_hint: true, idempotent_hint: true },
  input_schema: {
    properties: { force: { type: "boolean", description: "stop a program this server did not start" } },
    required: [],
  },
) do |force: false, server_context: nil, **_extra|
  respond { NATIVE.down(force: force) }
end

NATIVE_SCREENSHOT = MCP::Tool.define(
  name: "native_screenshot",
  title: "See the native program's screen",
  description: <<~DESC,
    The composited frame as an image, at its own size (426x240, 640x360 in
    the high-resolution mode) -- the RGB565 the display task made, not the
    scaled window, so colours are exact where the sim's shots pass through
    RGB332. The PNG is also written to a file (the path is in the text part).

    Drawing reaches the screen when the app presents; take another shot
    before deciding an input did nothing.

    #{NATIVE_NOTE}
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, idempotent_hint: true },
  input_schema: { properties: {}, required: [] },
) do |server_context: nil, **_extra|
  begin
    shot = NATIVE.screenshot
    MCP::Tool::Response.new([
      { type: "image", data: shot[:data], mimeType: "image/png" },
      { type: "text", text: JSON.pretty_generate(shot.reject { |k, _| k == :data }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

NATIVE_INPUT = MCP::Tool.define(
  name: "native_input",
  title: "Click and type in the native program",
  description: <<~DESC,
    Synthetic mouse and keyboard events on the program's inject socket, the
    sim's vocabulary (tools/fmrb_input.rb), one string left to right:

      move X Y | click X Y | down X Y | up X Y | key NAME | key shift+NAME
      keydown NAME | keyup NAME | text "STRING" | sleep MS

    Coordinates are frame coordinates (426x240, or 640x360 in the
    high-resolution mode). Keys follow keyboard_layout of the program's own
    /etc/system_conf.toml (~/.local/share/family-mruby-dev/etc). As on the
    sim, alt+ is carried, and a key is held with keydown NAME ... keyup NAME.

    #{NATIVE_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: { commands: { type: "string", description: "e.g. \"click 6 5 sleep 600 click 30 31\"" } },
    required: ["commands"],
  },
) do |commands:, server_context: nil, **_extra|
  respond { NATIVE.input(commands) }
end

NATIVE_APP = MCP::Tool.define(
  name: "native_app",
  title: "Start, list and stop apps in the native program",
  description: <<~DESC,
    Apps by path through the program's debug server (TCP 5565):

      action: "spawn", path: "/app/demo/kamon.app.rb"   -> returns a pid
      action: "ps"
      action: "kill",  pid: 5
      action: "checkpoint", pid: 5, restart: true      -> {status, path | reason}
      action: "restore", path: "/tmp/ckpt_counter.ckpt" -> {status: restored, pid | refused, reason}
      action: "move", pid: 5, to: "/tmp/fmrb-native-b"   -> {status: moved, pid | stayed, reason}
      action: "move", pid: 5, node: "fmruby-abcdef"      -> the same, over Asterism

    Paths are the machine's (/app, /home, /usr/share). /app, /usr and the
    rest of the distribution are the repository's flash/, read-only; /home
    and /etc are the user's (~/.local/share/family-mruby-dev).

    checkpoint moves an app (fmruby-core doc/checkpoint): the app is stopped
    at a safe point, written to /tmp/<name>.ckpt and closed; with restart the
    image is started again at once and goes on from where it was (its
    counters, Tasks and Machine.board_millis). It waits for the app's answer
    (max ms, default 5000): status "written" with the path, "refused" with the
    reason (the app goes on), or "timeout". Only an app on the mruby VM whose
    .app.toml says movable = true is written (/app/test/ckpt_counter.app.rb
    is one; /app/test/ckpt_window.app.rb has a window; on a board, put them
    there first with tab5_fs tests_push). restore starts an
    image again later and answers once it is restored. That /tmp is the
    program's own memory, not the PC's: the image is reachable by path inside
    the program only.

    move carries an app into a second native program of the same build
    (doc/checkpoint F2). Start that one from a shell with a run directory,
    debug port and user directory of its own:
      ruby tools/fmrb_native.rb --run-dir /tmp/fmrb-native-b up --debug-port 5566 --user-dir /tmp/fmrb-native-b-home
    and pass its run directory as to. The app is written and held (not
    closed), its image goes over in pieces, the other program starts it, and
    this one closes the app once it is up there -- or lets it go on when the
    other side refused it or nobody answered within hold ms (default 10000).
    The answer says moved (pid: the app's pid there) or stayed (reason).
    A moved answer may carry missing: the methods the app's code calls that
    the build there has none of (it moved anyway; only the names its
    .app.toml declares in requires = [...] make the other side refuse).
    to may also be a debug port on this machine: "5555" moves the app into
    the Linux simulation (sim_up first; a Retro sim's smaller screen makes a
    wider window fit and the app gets on_resize). Out of the simulation, use
    the CLI: FMRB_DEBUG_TCP_PORT=5555 ruby tools/fmrb_native.rb app move PID
    --to <native run dir> (doc/checkpoint F4).
    node moves the app over Asterism instead (doc/checkpoint F5): to the
    machine whose Asterism node ID it is, a native program, the simulation,
    the browser build or a board, through the router in this program's
    /home/asterism/config.toml. The kernel asks that machine first whether its
    build has the methods the app calls (refused before anything is stopped
    when one its .app.toml requires is missing), then writes and holds the
    app, its transfer app carries the image, and the app closes here once it
    is up there. The other machine takes it only from the nodes named in its
    /home/asterism/receive.toml (from = ["<this node>"]). The answer: moved
    (pid there, detail, missing) or stayed (reason, here: "not stopped" or
    "went on"). It waits up to max ms (default 40000: the transfer app may
    have to connect first).
    checkpoint with hold only writes and holds (the app goes on when the hold
    runs out); the CLI's `app finish PID close|continue` ends a hold by hand.

    #{NATIVE_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false, open_world_hint: true },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[spawn ps kill checkpoint restore move],
                description: "spawn, ps, kill, checkpoint, restore or move" },
      path: { type: "string", description: "app path for spawn, image path (.ckpt) for restore" },
      pid: { type: "integer", description: "pid for kill, checkpoint and move (from action: ps)" },
      restart: { type: "boolean", description: "checkpoint: start the image again at once (default false)" },
      max: { type: "integer", description: "checkpoint: how long to wait for the app's answer, ms (default 5000)" },
      hold: { type: "integer", description: "checkpoint, move: hold the written app this long, ms (move: default 10000)" },
      to: { type: "string", description: "move: the other native program's run directory, or a debug port (5555: the simulation)" },
      node: { type: "string", description: "move over Asterism: the other machine's Asterism node ID (instead of to)" },
    },
    required: ["action"],
  },
) do |action:, path: nil, pid: nil, restart: false, max: nil, hold: nil, to: nil, node: nil, server_context: nil, **_extra|
  respond { NATIVE.app(action: action, path: path, pid: pid, restart: restart, max: max, hold: hold, to: to, node: node) }
end

# --- the browser build (wasm) ----------------------------------------------

WEB_NOTE = <<~NOTE
  The browser build runs the same core code as the Modern board, compiled to
  WebAssembly, in a real browser. It is the only place the web page's own
  behaviour (storage, settings, the audio worklet) can be checked, and a
  cheap second opinion on the desktop and the apps.

  Two processes stand behind these tools: the development server (which
  serves the page with the isolation headers the module needs, and relays
  these commands to it) and a browser with the page open at ?drive=1. web_up
  starts whichever is missing and reuses whatever is already there -- a page
  the user has open is driven as it is, never replaced.

  The screen is 426x240 unless the page was opened at another resolution.
  Coordinates are frame-buffer coordinates, as in the simulation. On a
  426x240 page a fullscreen app in the high-resolution mode (the editor, and
  apps whose .app.toml says fullscreen_hires) turns the frame buffer into
  640x360 while it is on top: web_screenshot then returns 640x360 frames and
  web_input takes 640x360 coordinates. Take a screenshot to see which size
  is current before clicking.

  Apps open by path with web_app (the page's own launch slot; there is no
  debug server in the browser, so no ps or kill). What it cannot do: hold a
  key down.
NOTE

WEB_UP = MCP::Tool.define(
  name: "web_up",
  title: "Start the browser build",
  description: <<~DESC,
    Bring the browser build up -- development server, browser, page -- and
    return the first frame, so you can see it booted rather than assume it.

    It refuses to start against a bundle that is not built, and says how to
    build one (`rake wasm:web` in fmruby-core; it reads the git index, so
    moved files have to be staged first). It also refuses a bundle built from
    older sources than the tree's (rake wasm:web stamps them,
    fmruby-core/tools/build_stamp.rb; the tracked flash/ files count here,
    since the bundle packs them), naming the newer files; allow_stale: true
    starts it anyway. A page that is already open is driven as it is, stale
    or not (you are told).

    A server or a browser that is already running is reused and reported, not
    replaced. That is what makes this usable while the user has the page open
    themselves: open it, then call web_up, and you are driving their page.

    headless: false opens a visible window (default true).
    port: the development server's port (default 8006; remembered afterwards).
    url_args: extra query for the page, e.g. "w=852&h=480" for a larger
    screen or "theme=light" -- the page applies these at boot.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true, open_world_hint: true },
  input_schema: {
    properties: {
      headless: { type: "boolean", description: "run without a window (default true)" },
      port: { type: "integer", description: "development server port (default 8006)" },
      url_args: { type: "string", description: "extra page query, e.g. w=852&h=480" },
      allow_stale: { type: "boolean",
                     description: "start a bundle older than its sources anyway (default false: refused)" },
    },
    required: [],
  },
) do |headless: true, port: nil, url_args: nil, allow_stale: false, server_context: nil, **_extra|
  begin
    r = WEB.up(headless: headless, port: port, url_args: url_args, allow_stale: allow_stale)
    MCP::Tool::Response.new([
      { type: "image", data: r[:data], mimeType: "image/png" },
      { type: "text", text: JSON.pretty_generate(r.reject { |k, _| k == :data }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_DOWN = MCP::Tool.define(
  name: "web_down",
  title: "Close the browser build",
  description: <<~DESC,
    Close the browser and stop the development server, but only the ones
    these tools started. A browser that was already open when web_up first
    saw it belongs to the user or another session: it is left alone unless
    force is passed.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: true, idempotent_hint: true },
  input_schema: {
    properties: { force: { type: "boolean", description: "close it even if it was not ours" } },
    required: [],
  },
) do |force: false, server_context: nil, **_extra|
  begin
    respond { WEB.down(force: force) }
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_SCREENSHOT = MCP::Tool.define(
  name: "web_screenshot",
  title: "See the browser build's screen",
  description: <<~DESC,
    Return the machine's frame buffer as an image -- the canvas contents, not
    a picture of the page, so it compares with sim_screenshot on the same
    terms. The PNG is also written to a file (path in the text part).

    Drawing reaches the screen when the app presents, not when it draws, so a
    shot taken right after an input can still show the old frame. If nothing
    changed, take another one before deciding the input did nothing.

    #{WEB_NOTE}
  DESC
  annotations: { read_only_hint: true, destructive_hint: false, idempotent_hint: true },
  input_schema: { properties: {}, required: [] },
) do |server_context: nil, **_extra|
  begin
    shot = WEB.screenshot
    MCP::Tool::Response.new([
      { type: "image", data: shot[:data], mimeType: "image/png" },
      { type: "text", text: JSON.pretty_generate(shot.reject { |k, _| k == :data }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_INPUT = MCP::Tool.define(
  name: "web_input",
  title: "Click and type in the browser build",
  description: <<~DESC,
    Send mouse and keyboard events. They go into the same ring real browser
    events use, so nothing downstream can tell them apart.

    `commands` is one string, executed left to right:

      move X Y | click X Y | down X Y | up X Y | wheel N | key NAME
      key ctrl+NAME | text "STRING" | sleep MS

    Quote a string that contains spaces. A double click is click, sleep 120,
    click -- but note that in the file dialogs a click only SELECTS: click the
    entry, then `key enter` to open it, and in the launcher a double click is
    what launches.

    `wheel N` turns the wheel N notches, positive away from you (scrolling a
    list towards its start). It goes to the FOCUSED window, so click the
    window first; a `move` beforehand only decides the coordinates the app is
    told about.

    Scancodes come from the firmware's own keymap, so `text` follows the
    configured layout (the quotes in text 'puts "hi"' land correctly on a JP
    keyboard). alt+ works here, as on the sim.

    A key press cannot be held here (the page's relay has no keydown/keyup
    yet; the sim, the native program and the Modern boards have them): press
    and release are 40 ms apart and get swallowed by the tick, so a game that
    needs a held key cannot be driven from here -- use the native program,
    or ask the user.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false },
  input_schema: {
    properties: { commands: { type: "string", description: 'e.g. click 6 8 sleep 700 key enter' } },
    required: ["commands"],
  },
) do |commands:, server_context: nil, **_extra|
  begin
    respond { WEB.input(commands) }
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_FS = MCP::Tool.define(
  name: "web_fs",
  title: "Move files in and out of the browser build",
  description: <<~DESC,
    Read and write the machine's files through the page. Paths are the
    machine's, prefixed with /flash: /flash/home is the user's directory,
    /flash/app holds the apps.

      ls   path                    list a directory
      cat  path                    print a file (text)
      get  path + local_path       save it here
      put  local_path + path       send a file in (put a .rb in /flash/home
                                   and open it from the machine)
      rm   path                    delete a file

    Anything written under /flash/home is kept in the browser's IndexedDB and
    survives a reload; everything else lives only as long as the tab.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: true, idempotent_hint: false },
  input_schema: {
    properties: {
      action: { type: "string", description: "ls|cat|get|put|rm" },
      path: { type: "string", description: "path on the machine, e.g. /flash/home" },
      local_path: { type: "string", description: "file on this machine (get, put)" },
    },
    required: ["action"],
  },
) do |action:, path: nil, local_path: nil, server_context: nil, **_extra|
  begin
    respond { WEB.fs(action: action, path: path, local_path: local_path) }
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_APP = MCP::Tool.define(
  name: "web_app",
  title: "Start an app in the browser build by its path",
  description: <<~DESC,
    Open an app by its path, as sim_app and native_app do -- no launcher
    interaction, so it does not matter where (or whether) the launcher lists
    it:

      action: "spawn", path: "/app/demo/kamon.app.rb"   -> returns a pid

    Paths are the machine's (/app, /home, /usr/share), WITHOUT the /flash
    prefix web_fs uses for the same files: a file put with web_fs at
    /flash/home/a.app.rb opens here as /home/a.app.rb (its .app.toml next to
    it, as on the boards).

    Only spawn: the browser has no debug server, so there is no ps and no
    kill -- close the app through its window (web_input). A path that is not
    there, or an app the machine refuses (too many running, an engine this
    build lacks), comes back as an error with the machine's error number.

    It goes through the page's launch slot (fmruby-core
    wasm/backend/launch_wasm.c; `ruby tools/fmrb_web.rb launch PATH` from a
    shell), so the page must be a bundle that has it (built 2026-11-16 or
    later): an older bundle answers "this build has no launch by path" --
    rebuild with `rake wasm:web` and web_reload.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: false },
  input_schema: {
    properties: {
      action: { type: "string", enum: %w[spawn], description: "spawn (the only one the browser build has)" },
      path: { type: "string", description: "app path on the machine, e.g. /app/demo/kamon.app.rb" },
    },
    required: ["path"],
  },
) do |path:, action: "spawn", server_context: nil, **_extra|
  begin
    respond { WEB.app(action: action, path: path) }
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

WEB_RELOAD = MCP::Tool.define(
  name: "web_reload",
  title: "Reload the page and wait for the machine",
  description: <<~DESC,
    Reload the page, wait until the machine is drawing again, and return the
    frame. This is how to check that something survived a restart (files under
    /flash/home should; anything else should not), and how to pick up a bundle
    you have just rebuilt.

    #{WEB_NOTE}
  DESC
  annotations: { destructive_hint: false, idempotent_hint: true },
  input_schema: { properties: {}, required: [] },
) do |server_context: nil, **_extra|
  begin
    r = WEB.reload
    MCP::Tool::Response.new([
      { type: "image", data: r[:data], mimeType: "image/png" },
      { type: "text", text: JSON.pretty_generate(r.reject { |k, _| k == :data }) },
    ])
  rescue FmrbMcp::Error => e
    tool_error("fmrb-mcp error", e.message)
  rescue StandardError => e
    warn "fmrb-mcp: #{e.class}: #{e.message}"
    tool_error(e.class.name, e.message)
  end
end

server = MCP::Server.new(
  name: "fmrb",
  title: "Family mruby device tools",
  version: "0.1.0",
  instructions: <<~TXT,
    Device tools for the Family mruby boards: the serial line and flashing for
    both of them, and remote control of the Modern boards (ESP32-P4: Tab5,
    CoreP4X, NARYAv4) over WiFi.

    Serial: serial_start once at the beginning, then serial_log whenever you
    want to look, and flash when you have a new build. Do not stop and restart
    the capture just to read it -- reopening the port resets the board and you
    lose the evidence.

    Modern boards over WiFi (the tools are named tab5_* for history):
    tab5_app launches and stops apps by path, tab5_screenshot shows the
    screen, tab5_input clicks and types, tab5_fs moves files. None of them
    need an address; it is resolved and re-resolved for you. With several
    boards on the network, pass board: (a kind such as "tab5", "corep4x",
    "naryav4", or a host name "fmruby-XXXXXX") on every call; without it
    the shared name reaches whichever board answers first. When the
    board stops answering these, it has usually crashed and taken WiFi with
    it -- look at the serial log. tab5_audio mutes the board or sets its
    volume; the user may be on a call, so mute before launching anything
    that makes a sound.

    The Retro board (NARYA/S3) has serial and flash only; it has no remote
    desktop -- check its UI in the simulation instead.

    Linux simulation: sim_up starts the three containers and shows the first
    frame, sim_screenshot and sim_input drive it, sim_app launches apps by
    path, sim_audio mutes it or sets its volume, sim_down tidies up. It refuses to start against a build
    that is not the sim's or is older than its sources (allow_stale: true overrides), and reuses (rather than recreates) a stack that is already running, which
    may be the user's.

    Browser build (wasm): web_up starts the development server, a browser and
    the page and shows the first frame, web_screenshot and web_input drive it,
    web_app opens apps by path, web_fs moves files in and out, web_reload
    restarts the page, web_down tidies up. A page the user already has open is driven as it is. It is the
    only place to check the web page's own behaviour -- storage that outlives
    a reload, the settings, the audio worklet.

    Native Linux program: native_up starts the firmware as one x86-64 process
    (machine definition sdl by default; the device machines are refused here
    with the reason) and shows the first frame, native_screenshot,
    native_input and native_app drive it, native_down stops it. It runs side
    by side with the sim and the browser build.
  TXT
  tools: [SERIAL_START, SERIAL_LOG, SERIAL_STOP, FLASH, BOARD_POWER,
          TAB5_IP, TAB5_SCREENSHOT, TAB5_INPUT, TAB5_APP, TAB5_FS, TAB5_AUDIO,
          SIM_UP, SIM_DOWN, SIM_SCREENSHOT, SIM_INPUT, SIM_APP, SIM_AUDIO,
          WEB_UP, WEB_DOWN, WEB_SCREENSHOT, WEB_INPUT, WEB_APP, WEB_FS, WEB_RELOAD,
          NATIVE_UP, NATIVE_DOWN, NATIVE_SCREENSHOT, NATIVE_INPUT, NATIVE_APP],
)

at_exit { MANAGER.shutdown(archive: true) }
%w[TERM INT HUP].each do |sig|
  Signal.trap(sig) do
    MANAGER.shutdown
    exit!(0)
  end
end

MCP::Server::Transports::StdioTransport.new(server).open
