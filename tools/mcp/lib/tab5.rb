# frozen_string_literal: true

# Tab5 (Modern / ESP32-P4) remote control for the fmrb MCP server (P2).
#
# Everything here goes over the board's remote-desktop HTTP server on port 80.
# Unlike the serial port, that is not an exclusive resource, so there is no
# flock in this file. What it does own is the one piece of state the CLI tools
# make the caller carry by hand: the address.
#
# The board is on DHCP, so its IP changes from boot to boot and a value that
# worked yesterday quietly points at nothing (or at somebody else's device)
# today. So no tool here takes an address as a required argument: the address
# is resolved, verified against the board's own /status, cached briefly, and
# thrown away the moment it stops answering.
#
# A release build answers a paired PC only (fmruby-core doc/remote_guard):
# every request carries the token tools/fmrb_rd_token.rb keeps per board, and
# a 401 comes back as an Error saying what to do on the board and how to pair
# (tab5_ip with pair_code). A development build needs none of it.
require "base64"
require "fileutils"
require "json"
require "time"

require_relative "support"
# The rd_* CLI tools and this server speak to the same HTTP endpoints; sharing
# the client keeps one definition of "what the firmware answers".
require_relative "../../fmrb_rd_http"
# Which board, when several share the LAN (board: on every tab5_* tool).
require_relative "../../fmrb_rd_find"

module FmrbMcp
  # The board did not answer. Distinct from Error so resolution can retry once
  # with a fresh address before giving up.
  class Tab5Unreachable < Error; end

  class Tab5
    CACHE_TTL = 300               # seconds; a DHCP lease outlives this easily
    # Every board answers to this one. With two on a network they both do, and
    # which replies is a race -- so a board's own name (fmruby-XXXXXX.local,
    # from its WiFi MAC) is tried first when the serial log has told us one.
    MDNS_SHARED = "fmruby.local"
    TAIL_BYTES = 256 * 1024       # of a serial log: enough for the last boot
    MDNS_NAME = ENV.fetch("FMRB_MCP_TAB5_HOST", MDNS_SHARED)
    FB_WIDTH = 426                # the base screen; 640x360 in the fullscreen
    FB_HEIGHT = 240               # high-resolution mode (see jpeg_frame_size)
    HTTP_TIMEOUT = 8
    INPUT_TIMEOUT = 120
    SNAP_TIMEOUT = 30
    FS_BASE_TIMEOUT = 60
    FS_BYTES_PER_SEC = 10_000     # deliberately pessimistic (put measures ~150KB/s)
    MAX_TEXT_BYTES = 60 * 1024

    def initialize(repo_root:, state_dir:)
      @repo_root = File.expand_path(repo_root)
      @state_dir = File.expand_path(state_dir)
      FileUtils.mkdir_p(@state_dir)
    end

    def tools_dir
      File.join(@repo_root, "tools")
    end

    def ip_cache_file
      File.join(@state_dir, "tab5_ip.json")
    end

    # --- address ------------------------------------------------------------

    # Returns { ip:, source:, board:, status:, notes: }. Every other method
    # starts here.
    #
    # board: picks one of several boards on the LAN: a machine kind ("tab5",
    # "corep4x", "naryav4") or a host name ("fmruby-XXXXXX[.local]"); see
    # tools/fmrb_rd_find.rb. Each selector has its own cache entry. Without it
    # the shared name is used as before, and the notes say when what answered
    # is not a Tab5 or when other boards are on the network too.
    def resolve(explicit = nil, refresh: false, board: nil)
      notes = []
      sel = begin
        FmrbRdFind.parse(board)
      rescue FmrbRdFind::Error => e
        raise Error, e.message
      end
      key = FmrbRdFind.key(board)

      if explicit && !explicit.empty?
        status = probe(explicit)
        if sel && !matches?(sel, status)
          raise Error, "#{explicit} is #{label(status)}, not the board asked for (#{board})"
        end
        cache_ip(key, explicit, "argument", status)
        return result(explicit, "argument", status, notes)
      end

      unless refresh
        cached = read_cache(key)
        if cached
          begin
            status = probe(cached["ip"])
            # DHCP can hand a board's old address to another board: a
            # selector's entry holds only while the board there still is it.
            if sel && !matches?(sel, status)
              raise Tab5Unreachable, "it is now #{label(status)}"
            end
            return result(cached["ip"], "cache (#{cached['source']})", status, notes)
          rescue Tab5Unreachable => e
            # A cached address that stopped answering is worse than none: it
            # sends every later call to a device that is not there.
            notes << "cached #{cached['ip']} did not answer (#{e.message}); resolving again"
            clear_cache(key)
          end
        end
      end

      if sel
        found = begin
          FmrbRdFind.find(board, hints: hints)
        rescue FmrbRdFind::Error => e
          raise Error, "#{board}: #{e.message}"
        end
        status = probe(found[:ip])
        notes << "board: #{board} picked #{label(status)} at #{found[:ip]} (#{found[:how]})"
        unless found[:others].to_a.empty?
          notes << "also on the network: #{found[:others].join(', ')}"
        end
        cache_ip(key, found[:ip], found[:how], status)
        return result(found[:ip], found[:how], status, notes)
      end

      ip, how = discover(notes)
      status = probe(ip)
      cache_ip(key, ip, how, status)
      default_notes(status, notes)
      result(ip, how, status, notes)
    end

    # --- tools ---------------------------------------------------------------

    # Trade the number shown on the board (Config > Remote control, a release
    # build) for a token kept in ~/.config/fmrb/remote_tokens.json; every
    # tab5_* tool then sends it.
    def pair(code, ip: nil, board: nil)
      r = resolve(ip, board: board)
      got = FmrbRdToken.pair(r[:ip], code)
      { ip: r[:ip], board: r[:board], status: r[:status], notes: r[:notes],
        paired: got[:guard] == "free" ? "not needed: a development build" : got[:host],
        token_file: FmrbRdToken.path }
    rescue FmrbRdToken::Denied => e
      raise Error, "pairing refused: #{e.message}"
    end

    def screenshot(ip: nil, board: nil)
      r = resolve(ip, board: board)
      # A board with no remote desktop ("mode":"none", its own small server)
      # may still hand out its raw frame buffer at /fb ("fb":true; the
      # AtomS3R). There is no stream to grab a JPEG from there.
      if r[:status].is_a?(Hash) && r[:status]["mode"] == "none"
        return fb_screenshot(r) if r[:status]["fb"]
        raise Error, "#{r[:ip]} has no remote desktop and no /fb (/status says " \
                     "\"mode\":\"none\"): its screen cannot be grabbed from here"
      end
      out = File.join(@state_dir, "tab5_screen.jpg")
      File.unlink(out) rescue nil
      res = Sub.run({}, ["ruby", File.join(tools_dir, "fmrb_rd_snap.rb"), r[:ip], out],
                    chdir: @repo_root, timeout: SNAP_TIMEOUT)
      unless res[:ok] && File.exist?(out)
        raise Error, "could not grab a frame from #{r[:ip]}: #{res[:output].strip}"
      end
      jpeg = File.binread(out)
      { ip: r[:ip], board: r[:board], path: out, bytes: jpeg.bytesize,
        frame_size: jpeg_frame_size(jpeg), data: Base64.strict_encode64(jpeg),
        notes: r[:notes] }
    end

    # One frame from /fb: RGB565 as the board keeps it (little-endian words),
    # the size in X-Width / X-Height. Turned into a PNG here, which needs only
    # zlib -- no image library on either side.
    def fb_screenshot(r)
      require "net/http"
      res = nil
      begin
        FmrbRdToken.with_token(r[:ip]) do |tok|
          res = Net::HTTP.start(r[:ip], 80, open_timeout: 5, read_timeout: SNAP_TIMEOUT) do |h|
            h.get("/fb", tok ? { FmrbRdToken::HEADER => tok } : {})
          end
          [res.code.to_i, res.body]
        end
      rescue FmrbRdToken::Denied => e
        raise Error, e.message
      rescue StandardError => e
        raise Tab5Unreachable, "#{r[:ip]} did not answer /fb: #{e.message}"
      end
      unless res.code == "200"
        raise Error, "/fb answered HTTP #{res.code}: #{Sub.clamp(res.body.to_s, 200)}"
      end
      w = res["X-Width"].to_i
      h = res["X-Height"].to_i
      fmt = res["X-Format"].to_s
      raw = res.body.to_s.b
      unless fmt == "rgb565le" && w.positive? && h.positive? && raw.bytesize == w * h * 2
        raise Error, "/fb sent #{raw.bytesize} bytes as #{fmt.inspect} #{w}x#{h}; " \
                     "expected rgb565le, width x height x 2"
      end
      png = png_from_rgb565le(raw, w, h)
      out = File.join(@state_dir, "tab5_screen.png")
      File.binwrite(out, png)
      { ip: r[:ip], board: r[:board], path: out, bytes: png.bytesize, frame_size: "#{w}x#{h}",
        mime_type: "image/png", data: Base64.strict_encode64(png), notes: r[:notes] }
    end

    def png_from_rgb565le(raw, w, h)
      require "zlib"
      words = raw.unpack("v*")
      scan = +"".b
      h.times do |y|
        scan << "\x00".b
        row = words[y * w, w]
        scan << row.map { |p|
          r5 = (p >> 11) & 0x1f
          g6 = (p >> 5) & 0x3f
          b5 = p & 0x1f
          [(r5 << 3) | (r5 >> 2), (g6 << 2) | (g6 >> 4), (b5 << 3) | (b5 >> 2)]
        }.flatten.pack("C*")
      end
      chunk = lambda do |type, data|
        [data.bytesize].pack("N") + type + data + [Zlib.crc32(type + data)].pack("N")
      end
      "\x89PNG\r\n\x1a\n".b +
        chunk.call("IHDR".b, [w, h, 8, 2, 0, 0, 0].pack("NNCCCCC")) +
        chunk.call("IDAT".b, Zlib::Deflate.deflate(scan)) +
        chunk.call("IEND".b, "".b)
    end

    # The frame's size, read from the JPEG itself: the screen is 426x240
    # normally but 640x360 while a fullscreen app is in the high-resolution
    # mode (doc/fullscreen_hires/). The encoder pads the width to a multiple
    # of 16, so 426 arrives as 432 with black on the right; that one is
    # reported as the frame it came from. Falls back to 426x240 when the
    # header cannot be read.
    def jpeg_frame_size(jpeg)
      i = 2
      while i + 9 <= jpeg.bytesize
        break unless jpeg.getbyte(i) == 0xFF
        marker = jpeg.getbyte(i + 1)
        len = (jpeg.getbyte(i + 2) << 8) | jpeg.getbyte(i + 3)
        if (0xC0..0xC3).cover?(marker)
          h = (jpeg.getbyte(i + 5) << 8) | jpeg.getbyte(i + 6)
          w = (jpeg.getbyte(i + 7) << 8) | jpeg.getbyte(i + 8)
          w = FB_WIDTH if w == ((FB_WIDTH + 15) & ~15) && h == FB_HEIGHT
          return "#{w}x#{h}"
        end
        i += 2 + len
      end
      "#{FB_WIDTH}x#{FB_HEIGHT}"
    end

    def input(commands, ip: nil, board: nil)
      words = commands.to_s.split
      raise Error, "no commands given" if words.empty?
      r = resolve(ip, board: board)
      res = Sub.run({}, ["ruby", File.join(tools_dir, "fmrb_rd_input.rb"), r[:ip], *words],
                    chdir: @repo_root, timeout: INPUT_TIMEOUT)
      unless res[:ok]
        raise Error, "input failed: #{res[:output].strip}"
      end
      # No frame size here: the screen can be 426x240 or 640x360, and only a
      # frame says which (tab5_screenshot). A fixed value would mislead.
      { ip: r[:ip], board: r[:board], sent: words.join(" "), output: res[:output].strip,
        notes: r[:notes] }
    end

    def app(action:, path: nil, pid: nil, ip: nil, board: nil)
      r = resolve(ip, board: board)
      case action
      when "ps"
        status, body = http(r[:ip], "GET", "/app/list")
        doc = parse_json(status, body, "/app/list")
        { ip: r[:ip], board: r[:board], apps: doc["apps"] || [], notes: r[:notes] }
      when "launch"
        raise Error, "launch needs a path, e.g. /app/demo/spinel_hello.app.rb" if blank?(path)
        status, body = http(r[:ip], "POST", "/app/launch?path=#{FmrbRdHttp.query_path(path)}")
        doc = parse_json(status, body, "/app/launch")
        unless doc["ok"]
          raise Error, "launch of #{path} failed (HTTP #{status}): #{body}"
        end
        { ip: r[:ip], board: r[:board], launched: path, pid: doc["pid"], notes: r[:notes] }
      when "kill"
        raise Error, "kill needs a pid (see action: \"ps\")" if pid.nil?
        status, body = http(r[:ip], "POST", "/app/kill?pid=#{pid.to_i}")
        if status == 400
          raise Error, "the firmware refused to kill pid #{pid} (HTTP 400). " \
                       "Only user apps can be killed from here -- the kernel, " \
                       "the host and the system desktop are protected."
        end
        doc = parse_json(status, body, "/app/kill")
        raise Error, "kill of pid #{pid} failed (HTTP #{status}): #{body}" unless doc["ok"]
        { ip: r[:ip], board: r[:board], killed: pid.to_i, notes: r[:notes] }
      else
        raise Error, "unknown action #{action.inspect} (launch|ps|kill)"
      end
    end

    # Mute and volume (fmruby-core doc/reference/audio_output.md). The board saves both in
    # its system_conf, so they hold across reboots and app-only flashes.
    def audio(action:, level: nil, ip: nil, board: nil)
      r = resolve(ip, board: board)
      method, path =
        case action
        when "get"    then ["GET", "/audio/mute"]
        when "mute"   then ["POST", "/audio/mute?on=1"]
        when "unmute" then ["POST", "/audio/mute?on=0"]
        when "volume"
          unless level.is_a?(Integer) && level.between?(0, 10)
            raise Error, "volume needs a level from 0 (silence) to 10"
          end
          ["POST", "/audio/volume?level=#{level}"]
        else
          raise Error, "unknown action #{action.inspect} (get|mute|unmute|volume)"
        end
      status, body = http(r[:ip], method, path)
      doc = (JSON.parse(body) rescue nil)
      if status == 404 && !(doc.is_a?(Hash) && doc.key?("ok"))
        raise Error, "#{path} answered 404: this firmware has no /audio endpoints -- " \
                     "it predates the mute (fmruby-core doc/reference/audio_output.md), or it is a " \
                     "release build from before 2026-11-16. Nothing was changed."
      end
      doc = parse_json(status, body, path) unless doc.is_a?(Hash)
      raise Error, "#{path} was refused (HTTP #{status}): #{body}" unless doc["ok"]
      { ip: r[:ip], board: r[:board], muted: doc["muted"], volume: doc["volume"], notes: r[:notes] }
    end

    def fs(action:, device_path: nil, local_path: nil, force: false, ip: nil, names: nil, board: nil)
      r = resolve(ip, board: board)
      args, timeout = fs_args(action, device_path, local_path, force, names)
      args << "--force" if force && %w[pull push].include?(action)

      res = Sub.run({}, ["ruby", File.join(tools_dir, "fmrb_rd_fs.rb"), r[:ip], *args],
                    chdir: @repo_root, timeout: timeout)
      notes = r[:notes].dup
      if %w[put push get pull tests_push extra].include?(action)
        notes << "the remote desktop stream pauses during a large transfer and " \
                 "resumes when it finishes"
      end
      unless res[:ok]
        hint = if res[:output].include?("400")
                 " \"..\" is refused. Firmware from before 2026-11-15 also limits " \
                 "paths to /app, /home, /usr/share and /mnt/sd."
               elsif res[:output].include?("403")
                 " A release build writes only under /home and /app and never hands " \
                 "out a key (fmruby-core doc/remote_guard)."
               else
                 ""
               end
        raise Error, "fs #{action} failed#{res[:timed_out] ? ' (timed out)' : ''}: " \
                     "#{res[:output].strip}#{hint}"
      end
      { ip: r[:ip], board: r[:board], action: action, output: Sub.clamp(res[:output].strip, MAX_TEXT_BYTES),
        notes: notes }
    end

    private

    def blank?(s)
      s.nil? || s.to_s.empty?
    end

    def fs_args(action, device_path, local_path, _force, names = nil)
      names = Array(names).map(&:to_s).reject(&:empty?)
      case action
      # The test apps and the optional apps no storage image carries
      # (fmruby-core config/storage_exclude_common.txt, doc/flash_layout F1).
      when "tests_push" then [["tests", "push", *names], FS_BASE_TIMEOUT * 10]
      when "tests_clean" then [["tests", "clean"], FS_BASE_TIMEOUT * 5]
      when "tests_ls" then [["tests", "ls"], FS_BASE_TIMEOUT]
      when "extra", "extra_remove"
        raise Error, "#{action} needs names (an optional app such as walk_scroller, or paths under flash/)" if names.empty?
        [["extra", *names, *(action == "extra_remove" ? ["--remove"] : [])], FS_BASE_TIMEOUT * 10]
      when "df" then [["df", device_path || "/"], FS_BASE_TIMEOUT]
      when "ls"    then [["ls", need(device_path, "ls needs device_path")], FS_BASE_TIMEOUT]
      when "mkdir" then [["mkdir", need(device_path, "mkdir needs device_path")], FS_BASE_TIMEOUT]
      when "del"   then [["del", need(device_path, "del needs device_path")], FS_BASE_TIMEOUT]
      when "rmr"   then [["rmr", need(device_path, "rmr needs device_path")], FS_BASE_TIMEOUT * 5]
      when "get"
        d = need(device_path, "get needs device_path")
        [["get", d, need(local_path, "get needs local_path")], FS_BASE_TIMEOUT * 5]
      when "put"
        l = need(local_path, "put needs local_path (the file on this machine)")
        raise Error, "#{l} does not exist" unless File.exist?(l)
        [["put", l, need(device_path, "put needs device_path")], transfer_timeout(File.size(l))]
      when "pull"
        d = need(device_path, "pull needs device_path")
        [["pull", d, need(local_path, "pull needs local_path (a directory)")], FS_BASE_TIMEOUT * 10]
      when "push"
        l = need(local_path, "push needs local_path (a directory)")
        raise Error, "#{l} is not a directory" unless File.directory?(l)
        [["push", l, need(device_path, "push needs device_path")], transfer_timeout(dir_size(l))]
      else
        raise Error, "unknown action #{action.inspect} (ls|get|put|push|pull|mkdir|del|rmr|df|tests_push|tests_clean|tests_ls|extra|extra_remove)"
      end
    end

    def need(value, message)
      raise Error, message if blank?(value)
      value
    end

    def dir_size(dir)
      Dir.glob(File.join(dir, "**", "*")).select { |f| File.file?(f) }.sum { |f| File.size(f) }
    end

    def transfer_timeout(bytes)
      FS_BASE_TIMEOUT + (bytes.to_f / FS_BYTES_PER_SEC).ceil
    end

    # --- HTTP ---------------------------------------------------------------

    # FmrbRdHttp reports failure the way a CLI should -- by calling abort --
    # which inside a long-lived server would take the whole process down. Turn
    # that back into an exception rather than forking the client.
    def http(ip, method, path, timeout: HTTP_TIMEOUT)
      FmrbRdHttp.request(ip, method, path, timeout: timeout, on_denied: :raise)
    rescue FmrbRdToken::Denied => e
      # The board answered; it is not unreachable, and resolving it again
      # would not help.
      raise Error, e.message
    rescue SystemExit => e
      raise Tab5Unreachable, e.message.to_s.strip
    end

    def parse_json(status, body, endpoint)
      if status == 404
        # The firmware also answers 404 with its own JSON when the thing asked
        # for does not exist (a kill of a pid that is not running, a missing
        # file). That is an answer, not a missing endpoint.
        doc = (JSON.parse(body) rescue nil)
        if doc.is_a?(Hash) && doc.key?("ok")
          raise Error, "#{endpoint} answered 404: #{doc['err'] || 'not found'}"
        end
        raise Error, "#{endpoint} answered 404: this firmware has no remote control " \
                     "endpoints -- a release build from before 2026-11-16, which left them " \
                     "out. Later release builds have them behind pairing (fmruby-core " \
                     "doc/remote_guard)."
      end
      JSON.parse(body)
    rescue JSON::ParserError
      raise Error, "#{endpoint} answered HTTP #{status} with something that is not JSON: " \
                   "#{Sub.clamp(body.to_s, 500)}"
    end

    def probe(ip)
      status, body = http(ip, "GET", "/status", timeout: 5)
      if status == 404
        raise Tab5Unreachable, "#{ip} answered 404 for /status -- something is " \
                               "listening on port 80, but it is not a Family mruby " \
                               "remote desktop"
      end
      doc = begin
        JSON.parse(body)
      rescue JSON::ParserError
        raise Tab5Unreachable, "#{ip} did not answer /status with JSON: #{Sub.clamp(body.to_s, 200)}"
      end
      doc
    end

    # --- discovery ----------------------------------------------------------

    def discover(notes)
      tried = []
      mdns_names.each do |host|
        resolvers(host).each do |name, cmd|
          res = begin
            Sub.run({}, cmd, chdir: @repo_root, timeout: 20)
          rescue Error
            # Not every box has every resolver. A missing one is not the answer
            # to "where is the board" -- move on to the next and let the summary
            # at the end say what was tried.
            tried << "#{host} via #{name}: not installed"
            next
          end
          ip = res[:output].to_s[/\b(?:\d{1,3}\.){3}\d{1,3}\b/]
          if ip
            notes << "resolved #{host} to #{ip} via #{name}"
            return [ip, name]
          end
          tried << "#{host} via #{name}: #{res[:output].to_s.strip.empty? ? 'no answer' : res[:output].strip.lines.first.to_s.strip}"
        end
      end
      raise Error, unreachable_message(tried)
    end

    # The names to try, most specific first.
    #
    # A board announces its own at boot ("wifi: mDNS hostname: X.local"), and
    # the serial capture is usually running, so the log names the board that
    # is actually plugged in -- which is the one being worked on. Falling back
    # to the shared name keeps this working when nothing has been captured.
    #
    # An explicit FMRB_MCP_TAB5_HOST means that name and no other.
    def mdns_names
      return [MDNS_NAME] if ENV["FMRB_MCP_TAB5_HOST"]
      [own_mdns_name, MDNS_SHARED].compact.uniq
    end

    def own_mdns_name
      dir = File.expand_path(ENV["FMRB_MCP_STATE_DIR"] || "~/.fmrb_mcp")
      # current.log is the capture that is running; capture.log is what has
      # been archived. The live one is read second so a boot from a minute ago
      # wins over one from this morning -- the archive lags behind it.
      last = nil
      ["capture.log", "current.log"].each do |name|
        log = File.join(dir, name)
        next unless File.exist?(log)
        # Read binary and only the tail. A serial capture carries whatever
        # bytes the line produced, so decoding it as text raises on the first
        # scrap of noise -- and the archive runs to hundreds of thousands of
        # lines, of which only the last boot matters.
        text = File.open(log, "rb") do |f|
          f.seek(-[f.size, TAIL_BYTES].min, IO::SEEK_END)
          f.read
        end
        m = text.to_s.scan(/mDNS hostname: (\S+\.local)/).last
        last = m[0] if m
      end
      last == MDNS_SHARED ? nil : last
    rescue StandardError
      nil
    end

    # The resolvers (tools/fmrb_rd_find.rb holds the list).
    def resolvers(host = MDNS_NAME)
      FmrbRdFind.resolvers(host)
    end

    def unreachable_message(tried)
      "cannot find the Tab5. Tried: #{tried.join('; ')}.\n" \
      "Check that the board is powered, booted and on the same WiFi. If a " \
      "serial capture is running, the boot log line " \
      "\"rd_http: Remote desktop ready: http://<IP>/\" carries the address, " \
      "and serial_log will show it. You can also pass the address directly " \
      "as the `ip` argument, or pick the board with `board` (a kind such as " \
      "tab5 / corep4x / naryav4, or its fmruby-XXXXXX host name; each board " \
      "answers to fmruby-XXXXXX.local as well as fmruby.local)."
    end

    # --- which board ----------------------------------------------------------

    def result(ip, source, status, notes)
      { ip: ip, source: source, board: label(status), status: status, notes: notes }
    end

    # "corep4x (fmruby-XXXXXX)" from a /status; firmware from before
    # 2026-11-15 says neither.
    def label(status)
      return "unknown board" unless status.is_a?(Hash)
      kind = status["board"] || "board"
      status["host"] ? "#{kind} (#{status['host']})" : kind
    end

    def matches?(sel, status)
      return false unless status.is_a?(Hash)
      sel[:kind] ? status["board"] == sel[:kind] : status["host"] == sel[:host]
    end

    # What the cache and the serial log know, for FmrbRdFind to try first.
    def hints
      list = cache_doc["entries"].values.filter_map do |e|
        e["host"] ? { host: e["host"], ip: e["ip"] } : nil
      end
      own = own_mdns_name
      list << { host: FmrbRdFind.bare(own), ip: nil } if own
      list
    end

    # Without board: say so when the shared name reached something other than
    # a Tab5, or when other boards are on the network as well -- the shared
    # name goes to whichever answers first.
    def default_notes(status, notes)
      kind = status.is_a?(Hash) ? status["board"] : nil
      if kind && kind != "tab5"
        notes << "the board that answered is #{label(status)}, not a Tab5; pass board: " \
                 "\"tab5\" (or a host name) to choose another"
      end
      seen = FmrbRdFind.probe_all(FmrbRdFind.browse.select { |b| b[:ip] }.map { |b| b.merge(how: "mDNS browse") })
      others = seen.reject { |b| status.is_a?(Hash) && b[:host] == status["host"] }
      return if others.empty?
      notes << "#{seen.size} boards answer on this network: " \
               "#{seen.map { |b| FmrbRdFind.describe(b) }.join(', ')}. Without board: the " \
               "shared name #{MDNS_SHARED} reaches whichever answers first; pass board: " \
               "(a kind such as tab5 / corep4x / naryav4, or a host name) to choose"
    rescue StandardError
      nil
    end

    # --- cache ----------------------------------------------------------------

    # { "entries" => { selector key => { ip, source, at, host, board } } };
    # "" is the entry for no selector. A file from before board: holds one
    # address at the top level: that is the "" entry.
    def cache_doc
      doc = JSON.parse(File.read(ip_cache_file))
      return { "entries" => { "" => doc } } if doc["ip"]
      doc["entries"].is_a?(Hash) ? doc : { "entries" => {} }
    rescue StandardError
      { "entries" => {} }
    end

    def read_cache(key = "")
      doc = cache_doc["entries"][key]
      return nil unless doc && doc["ip"] && doc["at"]
      return nil if Time.now - Time.parse(doc["at"]) > CACHE_TTL
      doc
    rescue StandardError
      nil
    end

    def cache_ip(key, ip, source, status = nil)
      doc = cache_doc
      st = status.is_a?(Hash) ? status : {}
      doc["entries"][key] = { "ip" => ip, "source" => source, "at" => Time.now.iso8601,
                              "host" => st["host"], "board" => st["board"] }
      File.write(ip_cache_file, JSON.pretty_generate(doc))
    rescue StandardError
      nil
    end

    def clear_cache(key = "")
      doc = cache_doc
      doc["entries"].delete(key)
      if doc["entries"].empty?
        File.unlink(ip_cache_file)
      else
        File.write(ip_cache_file, JSON.pretty_generate(doc))
      end
    rescue StandardError
      nil
    end
  end
end
