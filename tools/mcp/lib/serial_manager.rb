# frozen_string_literal: true

# Serial + flash state management for the fmrb MCP server (P1).
#
# This is the one place in the server that is more than a thin wrapper: it
# owns the `fmrb_serial_capture.py` child process so the three operational
# rules that used to live only in CLAUDE.md are enforced by code.
#
#   1. The serial port is exclusive. A capture (or any monitor) holding it
#      makes `rake flash` fail with "device reports readiness to read but
#      returned no data".
#   2. Re-opening the port resets the board on most adapters, so "open it
#      only when you want to look" produces false negatives. Instead the
#      capture stays open and readers read the file it writes.
#   3. Flashing means: stop the capture, flash, resume the capture with
#      --no-reset.
#
# Cross-session exclusion uses flock on ~/.fmrb_mcp/<port>.lock, because one
# stdio server process is spawned per Claude session -- an in-process mutex
# would not see the other server.
require "fileutils"
require "json"
require "time"

require_relative "support"

module FmrbMcp
  class SerialManager
    CAPTURE_SECS = 86_400        # -t 0 would capture nothing (the tool loops
                                 # until now+secs), so "stay open" is a big -t.
    DEFAULT_BAUD = 115_200
    FLASH_BAUD = 115_200         # 460800 (the rake default) fails to connect
                                 # often under WSL2.
    # A backstop for a wedged connection, not a way to cancel a flash: killing
    # esptool part way through leaves the app partition half written. Set well
    # above a real flash (idf.py re-checks the build first, and a slow link can
    # take minutes) so it only fires when something is genuinely stuck.
    FLASH_TIMEOUT = 900
    CHECK_PORT_TIMEOUT = 240
    BOOT_SETTLE_SECS = 5         # how long to let the board talk after flash
    MAX_SCAN_BYTES = 8 * 1024 * 1024
    MAX_TEXT_BYTES = 120 * 1024

    attr_reader :state_dir, :repo_root

    def initialize(repo_root:, state_dir: nil)
      @repo_root = File.expand_path(repo_root)
      @state_dir = File.expand_path(
        state_dir || ENV["FMRB_MCP_STATE_DIR"] || "~/.fmrb_mcp"
      )
      FileUtils.mkdir_p(@state_dir)
      @lock_file = nil
      @lock_port = nil
      @lock_for_flash_only = false
      @child_pid = nil
      @meta = nil
    end

    def core_dir
      File.join(@repo_root, "fmruby-core")
    end

    def capture_script
      File.join(@repo_root, "tools", "fmrb_serial_capture.py")
    end

    def port_cache_file
      File.join(core_dir, ".serial_port")
    end

    # Finished capture segments, appended (see archive_current!).
    def archive_log
      File.join(@state_dir, "capture.log")
    end

    # The segment the running capture writes (it truncates its output file).
    def current_log
      File.join(@state_dir, "current.log")
    end

    def child_output_log
      File.join(@state_dir, "capture.stderr.log")
    end

    def pid_file
      File.join(@state_dir, "capture.pid")
    end

    def meta_file
      File.join(@state_dir, "capture.meta.json")
    end

    # --- tools ------------------------------------------------------------

    def start(port: nil, baud: nil, reset: false)
      baud ||= DEFAULT_BAUD
      notes = []

      if running?
        if port && port != @meta["port"]
          raise Error, "capture is already running on #{@meta['port']} " \
                       "(pid #{@child_pid}). Call serial_stop first to switch to #{port}."
        end
        return {
          started: false,
          note: "already running (no-op)",
          **capture_status,
        }
      end

      if (busid = remote_busid(port, notes))
        return remote_start(busid, baud, reset, notes)
      end
      @remote = nil

      resolved = resolve_port(port, notes)
      acquire_lock(resolved, for_flash_only: false)
      notes.concat(reap_orphan_capture)
      archive_current!

      cmd = ["python3", capture_script,
             "-p", resolved, "-b", baud.to_s, "-t", CAPTURE_SECS.to_s]
      cmd << "--no-reset" unless reset
      cmd << current_log

      # The child must never write to our stdout: that stream carries
      # JSON-RPC only.
      out = File.open(child_output_log, "w")
      begin
        @child_pid = Process.spawn(*cmd, chdir: @repo_root,
                                   in: File::NULL, out: out, err: out)
      rescue SystemCallError => e
        release_lock
        raise Error, "cannot start the capture (#{cmd.first}): #{e.message}"
      ensure
        out.close
      end

      # A busy port or a missing pyserial shows up within a second.
      sleep 1.0
      unless alive?(@child_pid)
        Process.waitpid(@child_pid, Process::WNOHANG) rescue nil
        msg = File.read(child_output_log).strip rescue ""
        @child_pid = nil
        release_lock
        raise Error, "capture failed to start on #{resolved}.\n#{msg}"
      end

      @meta = {
        "port" => resolved, "baud" => baud, "reset" => reset,
        "pid" => @child_pid, "started_at" => Time.now.iso8601,
        "server_pid" => Process.pid,
      }
      File.write(pid_file, @child_pid.to_s)
      File.write(meta_file, JSON.pretty_generate(@meta))

      { started: true, notes: notes, **capture_status }
    end

    def stop
      return remote_stop if !running? && remote_active

      was = running?
      notes = []
      unless was
        # A capture left behind by a server that died still holds the port.
        # serial_stop is where the user expects that to be cleaned up.
        stale_port = stale_meta_port
        if stale_port
          begin
            acquire_lock(stale_port, for_flash_only: true) unless @lock_file
            notes.concat(reap_orphan_capture)
          rescue LockBusy
            notes << "#{stale_port} is held by another session; left it alone"
          end
        end
      end
      stop_child
      archive_current!
      release_lock
      { stopped: was, note: was ? "capture stopped" : "no capture was running",
        notes: notes, log: archive_log, log_lines: count_lines(archive_log) }
    end

    # Reads the log FILE. Never touches the port -- this is the whole point of
    # keeping one capture open (re-opening resets the board).
    def log(grep: nil, tail: 100, regex: false)
      tail = 100 if tail.nil?
      tail = 1 if tail < 1
      tail = 5000 if tail > 5000

      remote = !running? && remote_active
      if remote
        arc, cur = remote_fetch(remote)
        text = read_recent(MAX_SCAN_BYTES, arc, cur)
      else
        text = read_recent(MAX_SCAN_BYTES)
      end
      lines = text.split("\n")
      total = lines.length
      matched = nil

      if grep && !grep.empty?
        if regex
          begin
            re = Regexp.new(grep)
          rescue RegexpError => e
            raise Error, "invalid regexp #{grep.inspect}: #{e.message}"
          end
          lines = lines.grep(re)
        else
          lines = lines.select { |l| l.include?(grep) }
        end
        matched = lines.length
      end

      shown = lines.last(tail)
      body = clamp(shown.join("\n"))

      if remote
        st = remote_status(remote)
        return {
          running: st["running"], capture: st, log_present: File.exist?(arc) || File.exist?(cur),
          last_write: [arc, cur].select { |p| File.exist?(p) }.map { |p| File.mtime(p) }.max&.iso8601,
          total_lines: total, matched_lines: matched, shown_lines: shown.length, text: body,
        }
      end

      {
        running: running?,
        capture: running? ? capture_status : nil,
        log_present: File.exist?(archive_log) || File.exist?(current_log),
        last_write: last_write_time&.iso8601,
        total_lines: total,
        matched_lines: matched,
        shown_lines: shown.length,
        text: body,
      }
    end

    # rake_target: another flash task in place of flash / flash:app (the
    # serial keep_home, rake flash:keep_home_serial: fmruby-core doc/archive/serial_fs),
    # with this port (PORT=) or this board on the USB host PC (BUSID=).
    # busid names the board on the USB host PC (rake's BUSID=), in place of
    # the one chosen by the build's chip; a capture on this PC is left alone.
    def flash(app_only: false, rake_target: nil, timeout: FLASH_TIMEOUT, busid: nil)
      notes = []
      if busid && !busid.to_s.empty?
        busid = self.class.check_busid(busid)
        raise Error, "busid #{busid} names a board on the USB host PC, but USB_HOST is not set " \
                     "(fmruby-core/.env)" unless usb_host_set?
        notes << "the board #{busid} on the USB host PC, as named"
        return remote_flash(busid, app_only, notes, rake_target: rake_target, timeout: timeout)
      end
      if !running? && (busid = remote_busid(nil, notes))
        return remote_flash(busid, app_only, notes, rake_target: rake_target, timeout: timeout)
      end
      was_running = running?
      port = @lock_port || resolve_port(nil, notes)
      acquire_lock(port, for_flash_only: !was_running) unless holding_lock?(port)
      notes.concat(reap_orphan_capture) unless was_running

      # `rake flash` reads the port from fmruby-core/.serial_port itself, so a
      # capture started on an explicitly given port can be on a different one.
      cached = read_port_cache
      if cached && cached != port
        notes << "the capture is on #{port} but `rake flash` uses #{cached} " \
                 "(fmruby-core/.serial_port). Flashing #{cached}; run " \
                 "`rake check-port` if that is the wrong board."
      end

      if was_running
        stop_child
        archive_current!
        notes << "capture stopped for flashing (will resume with --no-reset)"
      end

      env = { "FLASH_BAUD" => FLASH_BAUD.to_s }
      env["PORT"] = port if rake_target
      rake_target ||= app_only ? "flash:app" : "flash"
      notes << "app partition only: the storage image (and /home) is untouched" if app_only
      result = run(env, ["rake", rake_target], chdir: core_dir, timeout: timeout)
      output = clamp(result[:output])

      diagnosis = []
      unless result[:ok]
        if result[:output].include?("device reports readiness to read")
          diagnosis << "the port is held by another process (a serial monitor, " \
                       "`rake monitor`, or a capture outside this server). " \
                       "Close it and retry."
        end
        if result[:timed_out]
          diagnosis << "flash timed out after #{timeout}s and was killed. " \
                       "The docker container it started may still be running, and " \
                       "the app partition may be half written -- reflash before " \
                       "trusting the board."
        end
      end

      boot = nil
      if was_running
        restart_capture_after_flash(port, notes)
        sleep BOOT_SETTLE_SECS
        boot = boot_summary(read_file(current_log))
      else
        notes << "no capture was running before the flash, so none was started " \
                 "afterwards and there is no boot log. Call serial_start to watch the boot."
        release_lock if @lock_for_flash_only
      end

      { ok: result[:ok], exit_status: result[:status], timed_out: result[:timed_out],
        output: output, diagnosis: diagnosis, boot: boot, notes: notes,
        capture: running? ? capture_status : nil }
    end

    # Called from at_exit / signal traps. An orphaned capture holding the port
    # is the worst failure mode this server can leave behind.
    def shutdown(archive: false)
      stop_child
      archive_current! if archive
      release_lock
    rescue StandardError
      nil
    end

    # --- port resolution ---------------------------------------------------

    def resolve_port(explicit, notes = [])
      return explicit if explicit && !explicit.empty?

      cached = read_port_cache
      return cached if cached

      notes << "no .serial_port cache; running `rake check-port` (probes ports with esptool via docker)"
      r = run({}, ["rake", "check-port"], chdir: core_dir, timeout: CHECK_PORT_TIMEOUT)
      cached = read_port_cache
      unless cached
        hint = "\nIf no device turned up at all and this is WSL, the board is " \
               "probably not attached to Linux yet: run `rake attach` in " \
               "fmruby-core (usbip from the USB host PC when USB_HOST is set, " \
               "else Windows' usbipd; a device never shared there needs the " \
               "user's admin `usbipd bind`)."
        raise Error, "could not determine the serial port. `rake check-port` " \
                     "#{r[:timed_out] ? 'timed out' : "exited #{r[:status]}"}:\n" \
                     "#{clamp(r[:output])}#{hint}"
      end
      notes << "detected #{cached}"
      cached
    end

    # Port recorded by whichever server last started a capture. Used only to
    # find an orphan to reap -- never to probe hardware.
    def stale_meta_port
      return nil unless File.exist?(meta_file)
      JSON.parse(File.read(meta_file))["port"]
    rescue StandardError
      nil
    end

    def read_port_cache
      return nil unless File.exist?(port_cache_file)
      p = File.read(port_cache_file).strip
      return nil if p.empty?
      return nil unless File.exist?(p)
      p
    end

    # --- capture child -----------------------------------------------------

    def running?
      alive?(@child_pid)
    end

    def capture_status
      m = @meta || {}
      { running: running?, pid: @child_pid, port: m["port"], baud: m["baud"],
        reset_on_start: m["reset"], started_at: m["started_at"],
        log: archive_log, live_log: current_log,
        expires_at: expiry(m["started_at"]) }
    end

    # A bus id on the USB host PC ("3-2.3.2"; "usbhost:3-2.3.2" as
    # serial_start names it), or Error.
    def self.check_busid(busid)
      m = busid.to_s.strip.match(/\A(?:usbhost:)?(\d+-[\d.]+)\z/)
      raise Error, "busid #{busid.inspect} is not a bus id on the USB host PC (such as 3-2.3.2)" unless m
      m[1]
    end

    # The board on the USB host PC this server would flash (local mode there,
    # the build's chip), or nil: this PC's port.
    def usb_host_board
      running? ? nil : remote_busid(nil, [])
    end

    private

    def expiry(started_at)
      return nil unless started_at
      (Time.parse(started_at) + CAPTURE_SECS).iso8601
    rescue ArgumentError
      nil
    end

    def stop_child
      return false unless alive?(@child_pid)
      pid = @child_pid
      Process.kill("TERM", pid) rescue nil
      unless reap_child(pid, 3.0)
        Process.kill("KILL", pid) rescue nil
        reap_child(pid, 2.0)
      end
      @child_pid = nil
      File.unlink(pid_file) rescue nil
      true
    end

    # Waits for our own child, reaping it. `alive?` (kill 0) is not enough on
    # its own: a killed but unreaped child is a zombie and still answers to
    # signal 0, so polling it alone would spin until the timeout every time.
    def reap_child(pid, timeout)
      deadline = Time.now + timeout
      loop do
        gone = begin
          !Process.waitpid(pid, Process::WNOHANG).nil?
        rescue Errno::ECHILD
          true
        end
        return true if gone
        return false if Time.now > deadline
        sleep 0.05
      end
    end

    def restart_capture_after_flash(port, notes)
      baud = (@meta && @meta["baud"]) || DEFAULT_BAUD
      begin
        start(port: port, baud: baud, reset: false)
        notes << "capture resumed with --no-reset"
      rescue Error => e
        notes << "capture could NOT be resumed: #{e.message}"
      end
    end

    # `fmrb_serial_capture.py` opens its output with "wb", i.e. it truncates.
    # Roll the finished segment into the archive so a flash (stop + restart)
    # does not throw away the log that came before it.
    def archive_current!
      return unless File.exist?(current_log)
      data = File.binread(current_log)
      unless data.empty?
        File.open(archive_log, "ab") { |f| f.write(data) }
      end
      File.unlink(current_log) rescue nil
    end

    # We hold the lock, so any live capture process recorded in the pid file
    # is an orphan from a server that died without cleaning up.
    def reap_orphan_capture
      notes = []
      return notes unless File.exist?(pid_file)
      pid = File.read(pid_file).to_i
      if pid > 0 && alive?(pid) && capture_process?(pid)
        Process.kill("TERM", pid) rescue nil
        20.times { break unless alive?(pid); sleep 0.1 }
        Process.kill("KILL", pid) rescue nil if alive?(pid)
        notes << "killed an orphaned capture (pid #{pid}) left by a previous server"
      end
      File.unlink(pid_file) rescue nil
      notes
    end

    def capture_process?(pid)
      cmdline = File.binread("/proc/#{pid}/cmdline") rescue nil
      return false unless cmdline
      cmdline.include?("fmrb_serial_capture.py")
    end

    def alive?(pid)
      return false unless pid
      Process.kill(0, pid)
      true
    rescue Errno::ESRCH, Errno::EPERM
      false
    end

    # --- flock -------------------------------------------------------------

    def holding_lock?(port)
      !@lock_file.nil? && @lock_port == port
    end

    def acquire_lock(port, for_flash_only:)
      return if holding_lock?(port)
      release_lock if @lock_file

      lock = Lock.new(@state_dir, port)
      lock.acquire(port, hint: "stop the other session's capture (serial_stop) " \
                               "or wait for it to finish")
      @lock_file = lock
      @lock_port = port
      @lock_for_flash_only = for_flash_only
    end

    def release_lock
      return unless @lock_file
      @lock_file.release
      @lock_file = nil
      @lock_port = nil
      @lock_for_flash_only = false
    end

    # --- log reading -------------------------------------------------------

    def read_file(path)
      return "" unless File.exist?(path)
      scrub(File.binread(path))
    end

    def read_recent(max_bytes, arc_path = archive_log, cur_path = current_log)
      cur = tail_bytes(cur_path, max_bytes)
      rest = max_bytes - cur.bytesize
      arc = rest > 0 ? tail_bytes(arc_path, rest) : ""
      scrub(arc + cur)
    end

    def tail_bytes(path, max_bytes)
      return "" unless File.exist?(path) && max_bytes > 0
      size = File.size(path)
      return File.binread(path) if size <= max_bytes
      data = File.open(path, "rb") { |f| f.seek(size - max_bytes); f.read }
      nl = data.index("\n")
      nl ? data[(nl + 1)..] : data
    end

    def scrub(bytes)
      Sub.scrub(bytes)
    end

    def clamp(text, limit = MAX_TEXT_BYTES)
      Sub.clamp(text, limit)
    end

    def count_lines(path)
      return 0 unless File.exist?(path)
      File.foreach(path, mode: "rb").count
    end

    def last_write_time
      times = [archive_log, current_log].select { |p| File.exist?(p) }.map { |p| File.mtime(p) }
      times.max
    end

    # --- boot log reading --------------------------------------------------

    # Deliberately conservative: it reports what it saw and does NOT call a
    # download-mode stall a boot loop, nor a missing banner a failure (a
    # --no-reset capture that attaches after the reset legitimately misses it).
    def boot_summary(text)
      lines = text.split("\n")
      crashes = lines.grep(/Guru Meditation|\babort\(\)|Backtrace:|StoreProhibited|LoadProhibited/)
      dl_mode = text.include?("waiting for download") ||
                text.match?(/boot:0x[0-9a-f]*[0-9a-f]\s*\(DOWNLOAD/i)
      # The ROM banner is not always there to be found. On a Tab5, attaching
      # with reset: true resets the chip twice (the open itself resets a
      # USB-Serial-JTAG board, then the RTS pulse resets it again) and the USB
      # re-enumeration eats the first ~0.4s, banner and reset cause included --
      # the log starts at the second-stage bootloader instead. Keying the
      # verdict on ESP-ROM alone would report those healthy boots as
      # suspicious, so the bootloader counts as a boot too.
      rom = text.match?(/ESP-ROM:|rst:0x[0-9a-f]+/i)
      bootloader = text.match?(/esp_image: segment|boot: Loaded app from partition|cpu_start:/)
      banner = rom || bootloader
      app_up = text.include?("M1|") || text.include?("main_loop started")

      verdict =
        if dl_mode
          "DOWNLOAD MODE STALL -- this is NOT a boot loop. The chip stayed in " \
          "the serial download mode after flashing. Ask the user to press the " \
          "reset button on the board, then read the log again."
        elsif crashes.any?
          "crash markers found (#{crashes.length}); read the log around them"
        elsif app_up
          "healthy: no crash markers, firmware reached its boot instrumentation"
        elsif banner
          "booted (#{rom ? 'ROM banner' : 'bootloader'} seen), but no firmware boot " \
          "instrumentation yet; read the log again in a few seconds"
        elsif text.strip.empty?
          "no serial output captured yet. The capture resumes with --no-reset " \
          "after a flash, so it can attach after the boot has already scrolled " \
          "past; call serial_start(reset: true) for a log that starts at the banner."
        else
          "output seen but no boot banner and no firmware markers; " \
          "the capture may have attached mid-boot (it resumes with --no-reset)"
        end

      { verdict: verdict, crash_marker_lines: crashes.length,
        crash_lines: crashes.first(10), rom_banner: rom, bootloader: bootloader,
        firmware_markers: app_up, download_mode_stall: dl_mode,
        captured_lines: lines.length,
        tail: clamp(lines.last(40).join("\n"), 8000) }
    end

    # --- boards kept on the USB host PC ------------------------------------
    #
    # With USB_HOST set (fmruby-core/.env) a board can be kept on that PC
    # ("local" mode, fmruby-core/tools/remote_usb/README.md): its capture runs
    # there (fmrb_serial_capture.py, the same script), flash copies the image
    # over and runs esptool there, and the log is mirrored here with rsync.
    # The host half pauses and resumes its capture around a flash itself, so
    # only the reading of the log and the boot summary are done here.

    def remote_tool
      File.join(core_dir, "tools", "fmrb_remote_usb.rb")
    end

    def remote_mirror(busid)
      File.join(@state_dir, "usbhost", busid)
    end

    def usb_host_set?
      require File.join(core_dir, "tools", "build_env")
      !FmrbBuildEnv.value("USB_HOST", core_dir).to_s.empty?
    end

    def remote_cmd(*args, timeout: 60)
      r = run({}, ["ruby", remote_tool, *args.map(&:to_s)], chdir: core_dir, timeout: timeout)
      raise Error, "USB host: #{clamp(r[:output].strip, 4000)}" unless r[:ok]
      r[:output]
    end

    # The board to use on the USB host: the one port names ("usbhost:<busid>"
    # or a bare bus id), else, with no port, the local board there whose chip
    # is the build's (fmruby-core/build/flasher_args.json). nil: this PC's port.
    def remote_busid(port, notes)
      if port && !port.empty?
        m = port.match(/\A(?:usbhost:)?(\d+-[\d.]+)\z/)
        return m && m[1]
      end
      return nil unless usb_host_set?
      out = remote_cmd("target", "--build", File.join(core_dir, "build"))
      busid = out.strip.lines.last&.strip
      busid && !busid.empty? ? busid : nil
    rescue Error => e
      notes << "#{e.message.lines.first.strip} -- using this PC's port"
      nil
    end

    # The board of the last capture on the USB host (kept in the meta file,
    # so it outlives this server).
    def remote_active
      return @remote if @remote
      return nil unless File.exist?(meta_file)
      @remote = JSON.parse(File.read(meta_file))["remote"]
    rescue StandardError
      nil
    end

    def remote_status(busid)
      st = JSON.parse(remote_cmd("capture", "status", busid).lines.last)
      st.slice("busid", "running", "pid", "tty", "baud", "reset", "started_at")
        .merge("where" => "USB host PC", "log" => File.join(remote_mirror(busid), "capture.log"),
               "live_log" => File.join(remote_mirror(busid), "current.log"))
    rescue JSON::ParserError, NoMethodError
      { "busid" => busid, "where" => "USB host PC", "running" => nil }
    end

    def remote_fetch(busid)
      remote_cmd("fetch-log", busid, remote_mirror(busid))
      [File.join(remote_mirror(busid), "capture.log"), File.join(remote_mirror(busid), "current.log")]
    end

    def remote_start(busid, baud, reset, notes)
      out = remote_cmd("capture", "start", busid, *("--reset" if reset), "--baud", baud)
      @remote = busid
      @meta = { "port" => "usbhost:#{busid}", "remote" => busid, "baud" => baud, "reset" => reset,
                "started_at" => Time.now.iso8601, "server_pid" => Process.pid }
      File.write(meta_file, JSON.pretty_generate(@meta))
      notes << "board #{busid} is kept on the USB host PC: the capture runs there, serial_log mirrors its log"
      { started: !out.include?("already running"), note: out.strip, notes: notes,
        capture: remote_status(busid) }
    end

    def remote_stop
      busid = remote_active
      out = remote_cmd("capture", "stop", busid)
      { stopped: !out.include?("no capture"), note: out.strip, notes: ["board #{busid} on the USB host PC"],
        log: File.join(remote_mirror(busid), "capture.log") }
    end

    def remote_flash(busid, app_only, notes, rake_target: nil, timeout: FLASH_TIMEOUT)
      lock = Lock.new(@state_dir, "usbhost-#{busid}")
      was_running = remote_status(busid)["running"]
      notes << "board #{busid} is kept on the USB host PC: flashed there (921600, falling back to 460800 " \
               "and 115200); its capture is paused and resumed there with --no-reset"
      notes << "app partition only: the storage image (and /home) is untouched" if app_only
      result = nil
      lock.hold("the board #{busid} on the USB host") do
        result = run({ "BUSID" => busid }, ["rake", rake_target || (app_only ? "flash:app" : "flash")],
                     chdir: core_dir, timeout: timeout)
      end
      diagnosis = []
      if result[:timed_out]
        diagnosis << "flash timed out after #{timeout}s and was killed; esptool on the USB host may " \
                     "still be running and the app partition may be half written -- reflash before trusting the board."
      end
      boot = nil
      if was_running
        sleep BOOT_SETTLE_SECS
        _, cur = remote_fetch(busid)
        @remote = busid
        boot = boot_summary(read_file(cur))
      else
        notes << "no capture was running on the USB host before the flash, so there is no boot log. " \
                 "Call serial_start first when you want one."
      end
      { ok: result[:ok], exit_status: result[:status], timed_out: result[:timed_out],
        output: clamp(result[:output]), diagnosis: diagnosis, boot: boot, notes: notes,
        capture: was_running ? remote_status(busid) : nil }
    end

    # --- subprocess ---------------------------------------------------------

    def run(env, cmd, chdir:, timeout:)
      Sub.run(env, cmd, chdir: chdir, timeout: timeout)
    end

  end
end
