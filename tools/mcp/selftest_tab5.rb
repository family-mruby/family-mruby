#!/usr/bin/env ruby
# frozen_string_literal: true

# The Tab5 half of the fmrb MCP selftest, run against a fake board.
#
# Not meant to be run directly: selftest.rb starts it inside a network
# namespace (unshare -rn), because the real endpoints live on port 80 and an
# unprivileged process cannot bind that. Inside the namespace 127.0.0.1:80 is
# ours, so the whole path runs unmodified -- the server, the rd_* CLI tools it
# shells out to, and the HTTP client they share.
#
# The fake answers the endpoints rd_http.c answers: /status, /app/list,
# /app/launch, /app/kill, /fs/list, /stream (one JPEG) and a /ws handshake. It
# can also pretend to be an old release firmware, which has no /app or /fs at
# all, or a release build with the guard (fmruby-core doc/remote_guard): 401
# without the token /pair hands out for the number on its screen.
require "json"
require "tmpdir"
require "open3"
require "socket"
require "base64"

SERVER = File.expand_path("fmrb_mcp_server.rb", __dir__)
$failures = 0

def check(label)
  ok, detail = yield
  if ok
    puts "  ok   #{label}"
  else
    $failures += 1
    puts "  FAIL #{label}#{detail ? " -- #{detail}" : ""}"
  end
rescue StandardError => e
  $failures += 1
  puts "  FAIL #{label} -- #{e.class}: #{e.message}"
end

# A JPEG as far as anything here cares: starts with SOI, ends with EOI, and
# has no stray EOI in between (fmrb_rd_snap.rb cuts on those two markers).
FAKE_JPEG = ("\xFF\xD8\xFF\xE0".b + ("fmrb selftest frame " * 8).b + "\xFF\xD9".b)

class FakeTab5
  attr_accessor :release_mode   # an old release firmware: no /app, /fs, /audio
  attr_accessor :guard          # nil (development), :closed or :open (a release build)
  attr_accessor :pairing        # "Pair a PC" open in Config (a release build)
  attr_reader :seen_tokens

  PAIR_CODE = "123456"
  TOKEN = "00112233445566778899aabbccddeeff"

  # bind/board/host: a second or third board on the same LAN (127.0.0.2 and
  # up are loopback too, inside the namespace).
  def initialize(port = 80, bind: "127.0.0.1", board: "tab5", host: "fmruby-abc123")
    @bind = bind
    @board = board
    @host = host
    @server = TCPServer.new(bind, port)
    @release_mode = false
    @guard = nil
    @pairing = true
    @seen_tokens = []
    @thread = Thread.new { accept_loop }
  end

  def stop
    @thread&.kill
    @server.close rescue nil
  end

  private

  def accept_loop
    loop do
      conn = @server.accept
      Thread.new(conn) { |c| serve(c) rescue nil; c.close rescue nil }
    end
  rescue IOError, Errno::EBADF
    nil
  end

  def serve(c)
    line = c.gets
    return unless line
    method, target, = line.split
    headers = {}
    loop do
      h = c.gets.to_s
      break if h.strip.empty?
      k, v = h.split(":", 2)
      headers[k.to_s.strip.downcase] = v.to_s.strip
    end
    path, query = target.split("?", 2)
    dev = !@release_mode
    return if @guard && guarded_refusal(c, method, path, query, headers)

    case [method, path]
    when %w[GET /status]
      json(c, %({"ip":"#{@bind}","mode":"mjpeg","streaming":false,"fps":15.0,"kbps":420,) +
              %("board":"#{@board}","host":"#{@host}") +
              (@guard ? %(,"guard":"#{@guard}") : "") + "}")
    when %w[GET /auth]
      return not_found(c) unless @guard
      json(c, '{"ok":true,"guard":"open"}')
    when %w[GET /app/list]
      return not_found(c) unless dev
      json(c, '{"apps":[{"pid":0,"name":"kernel","state":"running"},' \
              '{"pid":4,"name":"Services","state":"running"}]}')
    when %w[POST /app/launch]
      return not_found(c) unless dev
      json(c, query.to_s.include?("path=") ? '{"ok":true,"pid":9}' : '{"ok":false,"err":1}')
    when %w[POST /app/kill]
      return not_found(c) unless dev
      # The firmware protects the kernel, the host and the system desktop.
      if query.to_s.include?("pid=0")
        json(c, '{"ok":false,"err":"protected"}', "400 Bad Request")
      else
        json(c, '{"ok":true}')
      end
    when %w[GET /audio/mute]
      return not_found(c) unless dev
      json(c, %({"ok":true,"muted":#{@muted ? "true" : "false"},"volume":#{@volume || 7}}))
    when %w[POST /audio/mute]
      return not_found(c) unless dev
      @muted = query.to_s.include?("on=1")
      json(c, %({"ok":true,"muted":#{@muted ? "true" : "false"},"volume":#{@volume || 7}}))
    when %w[POST /audio/volume]
      return not_found(c) unless dev
      @volume = query.to_s[/level=(\d+)/, 1].to_i
      json(c, %({"ok":true,"muted":#{@muted ? "true" : "false"},"volume":#{@volume}}))
    when %w[GET /fs/list]
      return not_found(c) unless dev
      json(c, '{"ok":true,"entries":[{"name":"demo","dir":true,"size":0},' \
              '{"name":"hello.app.rb","dir":false,"size":128}]}')
    when %w[GET /stream]
      stream(c)
    when %w[GET /ws]
      # fmrb_rd_input.rb only checks for "101" before it starts sending.
      c.write("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n" \
              "Connection: Upgrade\r\n\r\n")
      c.read rescue nil
    else
      not_found(c)
    end
  end

  # The release build's guard: true when the request was answered here
  # (/pair, or a 401). /status is open.
  def guarded_refusal(c, method, path, query, headers)
    return false if path == "/status"
    if [method, path] == %w[POST /pair]
      code = query.to_s[/code=(\d+)/, 1]
      if @guard != :open
        json(c, '{"ok":false,"guard":"closed","err":"remote control is off"}', "403 Forbidden")
      elsif !@pairing
        json(c, '{"ok":false,"guard":"not_pairing","err":"the board is not taking new PCs now: ' \
                'open Config > Remote control > Pair a PC"}', "403 Forbidden")
      elsif code == PAIR_CODE
        json(c, %({"ok":true,"guard":"open","token":"#{TOKEN}"}))
      else
        json(c, '{"ok":false,"guard":"wrong","left":4,"err":"that is not the number"}', "403 Forbidden")
      end
      return true
    end
    tok = headers["x-fmrb-token"] || query.to_s[/token=(\h+)/, 1]
    @seen_tokens << tok
    v = if @guard != :open then "closed"
        elsif tok.nil? then "no_token"
        elsif tok != TOKEN then "bad_token"
        end
    return false unless v
    json(c, %({"ok":false,"guard":"#{v}","err":"refused (#{v}): allow it on the board"}), "401 Unauthorized")
    true
  end

  def json(c, body, status = "200 OK")
    c.write("HTTP/1.1 #{status}\r\nContent-Type: application/json\r\n" \
            "Content-Length: #{body.bytesize}\r\nConnection: close\r\n\r\n#{body}")
  end

  def not_found(c)
    body = "404"
    c.write("HTTP/1.1 404 Not Found\r\nContent-Length: #{body.bytesize}\r\n" \
            "Connection: close\r\n\r\n#{body}")
  end

  def stream(c)
    c.write("HTTP/1.1 200 OK\r\n" \
            "Content-Type: multipart/x-mixed-replace; boundary=f\r\n\r\n")
    3.times do
      c.write("--f\r\nContent-Type: image/jpeg\r\n" \
              "Content-Length: #{FAKE_JPEG.bytesize}\r\n\r\n")
      c.write(FAKE_JPEG)
      c.write("\r\n")
      sleep 0.05
    end
  end
end

class Srv
  attr_reader :raw_stdout

  def initialize(env)
    @in, @out, @err, @wait = Open3.popen3(env, "ruby", SERVER)
    @id = 0
    @raw_stdout = []
    request("initialize", { protocolVersion: "2025-06-18", capabilities: {},
                            clientInfo: { name: "tab5-selftest", version: "0" } })
    @in.puts JSON.generate(jsonrpc: "2.0", method: "notifications/initialized")
    @in.flush
  end

  def request(m, p = nil)
    @id += 1
    msg = { jsonrpc: "2.0", id: @id, method: m }
    msg[:params] = p if p
    @in.puts JSON.generate(msg)
    @in.flush
    line = @out.gets
    raise "no response to #{m}" if line.nil?
    @raw_stdout << line
    JSON.parse(line)
  end

  def call(name, args = {})
    request("tools/call", { name: name, arguments: args })
  end

  def close
    @in.close rescue nil
    @wait.value
    @out.close rescue nil
    @err.close rescue nil
  end
end

def payload(res)
  text = res.dig("result", "content").reverse.find { |c| c["type"] == "text" }["text"]
  [JSON.parse(text), res.dig("result", "isError")]
end

fake = FakeTab5.new
Dir.mktmpdir("fmrb-mcp-tab5") do |dir|
  # A name nothing can resolve, so the "board is gone" path fails fast instead
  # of finding the real Tab5 that may be sitting on the developer's desk.
  env = { "FMRB_MCP_STATE_DIR" => dir,
          "FMRB_MCP_TAB5_HOST" => "fmrb-selftest-nosuch.local",
          # No mDNS query out of here: the boards are the fakes below, found
          # by the names this "PC" knows (devices.json in FMRB_CONFIG_DIR).
          "FMRB_RD_NO_BROWSE" => "1",
          # The PC's tokens (tools/fmrb_rd_token.rb), away from the real ones.
          "FMRB_CONFIG_DIR" => File.join(dir, "config") }
  srv = Srv.new(env)

  puts "  -- address resolution --"
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.1" }))
  check("an explicit address is verified against /status") do
    [!err && doc["source"] == "argument" && doc.dig("status", "ip") == "127.0.0.1", doc.inspect]
  end

  doc, err = payload(srv.call("tab5_ip"))
  check("the verified address is cached and reused") do
    [!err && doc["source"].to_s.start_with?("cache"), doc.inspect]
  end

  fake.stop
  doc, err = payload(srv.call("tab5_ip"))
  check("a cached address that stops answering is an error, not a hang") do
    [err == true, doc.inspect]
  end
  check("the failure says how to find the address by hand") do
    m = doc["message"].to_s
    [m.include?("cannot find the Tab5") && m.include?("Remote desktop ready"), m]
  end
  check("the dead address was dropped from the cache") do
    [!File.exist?(File.join(dir, "tab5_ip.json")), "tab5_ip.json survived"]
  end
  fake = FakeTab5.new

  puts "  -- screen --"
  res = srv.call("tab5_screenshot", { ip: "127.0.0.1" })
  img = res.dig("result", "content").find { |c| c["type"] == "image" }
  check("the frame comes back as image content, not a file path") do
    [!img.nil? && img["mimeType"] == "image/jpeg", res.dig("result", "content").inspect]
  end
  check("the image data is a real JPEG") do
    bytes = Base64.strict_decode64(img["data"].to_s)
    [bytes.start_with?("\xFF\xD8".b), bytes[0, 4].unpack1("H*")]
  end
  doc, = payload(res)
  check("the text part carries the file and the frame size") do
    [doc["frame_size"] == "426x240" && doc["bytes"].to_i > 0 && !doc["path"].to_s.empty?, doc.inspect]
  end

  puts "  -- apps --"
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("ps returns structured apps, not a scraped table") do
    [!err && doc["apps"].is_a?(Array) && doc["apps"].first["name"] == "kernel", doc.inspect]
  end
  doc, err = payload(srv.call("tab5_app", { action: "launch", ip: "127.0.0.1",
                                            path: "/app/demo/spinel_hello.app.rb" }))
  check("launch by path returns the new pid") { [!err && doc["pid"] == 9, doc.inspect] }
  doc, err = payload(srv.call("tab5_app", { action: "kill", pid: 9, ip: "127.0.0.1" }))
  check("kill of a user app succeeds") { [!err && doc["killed"] == 9, doc.inspect] }
  doc, err = payload(srv.call("tab5_app", { action: "kill", pid: 0, ip: "127.0.0.1" }))
  check("kill of the kernel is refused with an explanation") do
    [err == true && doc["message"].to_s.include?("Only user apps"), doc.inspect]
  end
  doc, err = payload(srv.call("tab5_app", { action: "launch", ip: "127.0.0.1" }))
  check("launch without a path says so before touching the board") do
    [err == true && doc["message"].to_s.include?("needs a path"), doc.inspect]
  end

  puts "  -- audio --"
  doc, err = payload(srv.call("tab5_audio", { action: "mute", ip: "127.0.0.1" }))
  check("mute reaches /audio/mute and reports the state") do
    [!err && doc["muted"] == true && doc["volume"] == 7, doc.inspect]
  end
  doc, err = payload(srv.call("tab5_audio", { action: "volume", level: 3, ip: "127.0.0.1" }))
  check("volume sets the level and keeps the mute") do
    [!err && doc["volume"] == 3 && doc["muted"] == true, doc.inspect]
  end
  res = srv.call("tab5_audio", { action: "volume", level: 11, ip: "127.0.0.1" })
  text = res.dig("result", "content", 0, "text").to_s + res.dig("error", "message").to_s
  check("a level outside 0-10 is refused before touching the board") do
    [res.dig("result", "isError") == true || res.key?("error"), text]
  end
  doc, err = payload(srv.call("tab5_audio", { action: "unmute", ip: "127.0.0.1" }))
  check("unmute comes back at the volume") { [!err && doc["muted"] == false && doc["volume"] == 3, doc.inspect] }

  puts "  -- files --"
  doc, err = payload(srv.call("tab5_fs", { action: "ls", device_path: "/app", ip: "127.0.0.1" }))
  check("ls reaches the device and lists entries") do
    [!err && doc["output"].to_s.include?("hello.app.rb"), doc.inspect]
  end
  doc, err = payload(srv.call("tab5_fs", { action: "put", local_path: "/nope/missing.rb",
                                           device_path: "/app/x.rb", ip: "127.0.0.1" }))
  check("put of a missing local file fails before the transfer") do
    [err == true && doc["message"].to_s.include?("does not exist"), doc.inspect]
  end

  puts "  -- input --"
  doc, err = payload(srv.call("tab5_input", { commands: "click 10 20 sleep 10", ip: "127.0.0.1" }))
  check("a click reaches the websocket") { [!err && doc["sent"] == "click 10 20 sleep 10", doc.inspect] }
  doc, err = payload(srv.call("tab5_input", { commands: "key nosuchkey", ip: "127.0.0.1" }))
  check("an unknown key names the key instead of failing silently") do
    [err == true && doc["message"].to_s.include?("unknown key: nosuchkey"), doc.inspect]
  end

  puts "  -- a firmware without the development endpoints --"
  fake.release_mode = true
  doc, err = payload(srv.call("tab5_audio", { action: "get", ip: "127.0.0.1" }))
  check("tab5_audio on a firmware without /audio says so") do
    [err == true && doc["message"].to_s.include?("no /audio endpoints"), doc.inspect]
  end
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("404 is diagnosed as an old release build, not as a broken board") do
    [err == true && doc["message"].to_s.include?("no remote control endpoints"), doc.inspect]
  end
  check("and it says later release builds pair instead") do
    [doc["message"].to_s.include?("pairing"), doc["message"]]
  end
  fake.release_mode = false

  puts "  -- a release build: closed until allowed, then paired --"
  fake.guard = :closed
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("closed: a 401 says to turn on Config > Remote control") do
    m = doc["message"].to_s
    [err == true && m.include?("401") && m.include?("Config > Remote control: ON") && m.include?("pair"), m]
  end
  check("and no token was sent while none is kept") { [fake.seen_tokens.compact.empty?, fake.seen_tokens.inspect] }
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.1", pair_code: "123456" }))
  check("pairing while closed is refused with the reason") do
    [err == true && doc["message"].to_s.include?("pairing refused"), doc.inspect]
  end
  fake.guard = :open
  fake.pairing = false
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.1", pair_code: "123456" }))
  check("pairing outside Pair a PC is refused with the reason") do
    m = doc["message"].to_s
    [err == true && m.include?("pairing refused") && m.include?("Pair a PC"), doc.inspect]
  end
  fake.pairing = true
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("open but not paired: the 401 gives the pair command") do
    m = doc["message"].to_s
    [err == true && m.include?("fmrb_rd_fs.rb 127.0.0.1 pair <number>"), m]
  end
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.1", pair_code: "999999" }))
  check("a wrong number is refused") { [err == true && doc["message"].to_s.include?("not the number"), doc.inspect] }
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.1", pair_code: "123456" }))
  check("the right number pairs and names the board") { [!err && doc["paired"] == "fmruby-abc123", doc.inspect] }
  tfile = File.join(dir, "config", "remote_tokens.json")
  check("the token is kept per board, 0600 in a 0700 directory") do
    st = File.stat(tfile) rescue nil
    dst = File.stat(File.dirname(tfile)) rescue nil
    ok = st && (st.mode & 0o777) == 0o600 && dst && (dst.mode & 0o777) == 0o700 &&
         JSON.parse(File.read(tfile)).dig("boards", "fmruby-abc123", "token") == FakeTab5::TOKEN
    [ok, st && format("%o", st.mode)]
  end
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("paired: ps goes through with the token") { [!err && doc["apps"].is_a?(Array), doc.inspect] }
  doc, err = payload(srv.call("tab5_fs", { action: "ls", device_path: "/app", ip: "127.0.0.1" }))
  check("paired: fs (fmrb_rd_fs.rb) sends it too") { [!err && doc["output"].to_s.include?("hello.app.rb"), doc.inspect] }
  res = srv.call("tab5_screenshot", { ip: "127.0.0.1" })
  check("paired: the screen (fmrb_rd_snap.rb) sends it too") do
    [res.dig("result", "content").any? { |c| c["type"] == "image" }, res.inspect[0, 300]]
  end
  doc, err = payload(srv.call("tab5_input", { commands: "click 1 2", ip: "127.0.0.1" }))
  check("paired: input asks /auth with it, then the websocket") { [!err, doc.inspect] }
  fake.pairing = false
  doc, err = payload(srv.call("tab5_app", { action: "ps", ip: "127.0.0.1" }))
  check("paired: works with Pair a PC closed") { [!err && doc["apps"].is_a?(Array), doc.inspect] }
  fake.pairing = true
  fake.guard = :closed
  doc, err = payload(srv.call("tab5_audio", { action: "get", ip: "127.0.0.1" }))
  check("turned off on the board: a paired PC is told to turn it on, not to pair") do
    m = doc["message"].to_s
    [err == true && m.include?("A PC paired before needs nothing more"), m]
  end
  fake.guard = nil

  puts "  -- several boards: board: picks one --"
  conf = File.join(dir, "config")
  Dir.mkdir(conf, 0o700) unless Dir.exist?(conf)
  File.write(File.join(conf, "devices.json"), JSON.generate(
    "devices" => { "a" => { "host" => "fmruby-abc123", "ip" => "127.0.0.1" },
                   "b" => { "host" => "fmruby-def456", "ip" => "127.0.0.2" },
                   "c" => { "host" => "fmruby-aaa111", "ip" => "127.0.0.3" } }
  ))
  core = FakeTab5.new(bind: "127.0.0.2", board: "corep4x", host: "fmruby-def456")
  doc, err = payload(srv.call("tab5_ip", { board: "corep4x" }))
  check("a kind picks the board whose /status says it") do
    [!err && doc["ip"] == "127.0.0.2" && doc["board"] == "corep4x (fmruby-def456)", doc.inspect]
  end
  check("and the notes name the other board on the network") do
    [doc["notes"].to_a.join(" ").include?("tab5 (fmruby-abc123)"), doc["notes"].inspect]
  end
  doc, err = payload(srv.call("tab5_ip", { board: "corep4x" }))
  check("the choice is cached per selector") do
    [!err && doc["ip"] == "127.0.0.2" && doc["source"].to_s.start_with?("cache"), doc.inspect]
  end
  doc, err = payload(srv.call("tab5_ip", { board: "fmruby-abc123.local" }))
  check("a host name picks that board") { [!err && doc["ip"] == "127.0.0.1", doc.inspect] }
  doc, err = payload(srv.call("tab5_app", { action: "ps", board: "corep4x" }))
  check("the other tools take board: too and say which board answered") do
    [!err && doc["board"].to_s.start_with?("corep4x") && doc["apps"].is_a?(Array), doc.inspect]
  end
  res = srv.call("tab5_screenshot", { board: "fmruby-def456" })
  check("screenshot by host name") do
    [res.dig("result", "content").any? { |c| c["type"] == "image" }, res.inspect[0, 300]]
  end
  doc, err = payload(srv.call("tab5_ip", { ip: "127.0.0.2", board: "tab5" }))
  check("an ip that is not the board asked for is refused") do
    [err == true && doc["message"].to_s.include?("not the board asked for"), doc.inspect]
  end
  doc, err = payload(srv.call("tab5_ip", { board: "tab 5!" }))
  check("a selector that is neither kind nor host name is refused") do
    [err == true && doc["message"].to_s.include?("neither a machine kind"), doc.inspect]
  end
  twin = FakeTab5.new(bind: "127.0.0.3", board: "tab5", host: "fmruby-aaa111")
  doc, err = payload(srv.call("tab5_ip", { board: "tab5", refresh: true }))
  check("a kind two boards share is an error naming both host names") do
    m = doc["message"].to_s
    [err == true && m.include?("fmruby-abc123") && m.include?("fmruby-aaa111"), m]
  end
  twin.stop
  core.stop
  doc, err = payload(srv.call("tab5_ip", { board: "corep4x" }))
  check("a cached board that went away is looked for again, not reused") do
    [err == true && doc["message"].to_s.include?("corep4x"), doc.inspect]
  end
  File.unlink(File.join(conf, "devices.json"))

  puts "  -- registration and stdout purity --"
  listed = srv.request("tools/list").dig("result", "tools").map { |t| t["name"] }.sort
  check("the six Tab5 tools are registered") do
    want = %w[tab5_app tab5_audio tab5_fs tab5_input tab5_ip tab5_screenshot]
    [(want - listed).empty?, listed.inspect]
  end
  check("every line the server wrote to stdout is JSON-RPC") do
    bad = srv.raw_stdout.reject { |l| JSON.parse(l)["jsonrpc"] == "2.0" rescue false }
    [bad.empty?, bad.first(2).inspect]
  end

  srv.close
end
fake.stop

exit($failures.zero? ? 0 : 1)
