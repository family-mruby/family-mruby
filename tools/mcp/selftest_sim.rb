#!/usr/bin/env ruby
# frozen_string_literal: true

# The simulation half of the fmrb MCP selftest. Everything here runs without
# docker: the parts that need containers are in the acceptance list instead.
#
# Two fakes stand in for the machinery. A fake repository root holds stand-in
# CLI tools that print the argv they were given, which is how the argument
# handling is checked without a running sim; and fake ELF files stand in for
# the builds, which is how the false-green guard is checked without spending
# ten minutes on a real one.
require "json"
require "tmpdir"
require "fileutils"
require "open3"

require_relative "lib/sim"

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

# An ELF header is all the build check reads: magic, then e_machine at 18.
def write_elf(path, machine)
  head = +"\x7FELF\x02\x01\x01".b + ("\x00".b * 9) + [2].pack("v") + [machine].pack("v")
  File.binwrite(path, head + ("\x00".b * 64))
end

def write_png(path, width, height)
  ihdr = [width, height].pack("NN") + "\x08\x02\x00\x00\x00".b
  File.binwrite(path, "\x89PNG\r\n\x1A\n".b + [13].pack("N") + "IHDR".b + ihdr)
end

# A repository whose CLI tools report what they were called with, so argument
# handling can be checked without a sim behind them.
# The target: the tracked default in config/build.env (Retro), overridden by
# this machine's .env when hw_target is another one.
def fake_repo(dir, hw_target: "TAB5")
  FileUtils.mkdir_p(File.join(dir, "tools"))
  FileUtils.mkdir_p(File.join(dir, "fmruby-core", "tools", "debug"))
  FileUtils.mkdir_p(File.join(dir, "fmruby-core", "config"))
  File.write(File.join(dir, "fmruby-core", "config", "build.env"),
             "# comment\nFMRB_HW_TARGET=NARYAv3\n#FMRB_HW_TARGET=TAB5\n")
  if hw_target != "NARYAv3"
    File.write(File.join(dir, "fmruby-core", ".env"),
               "# comment\nFMRB_HW_TARGET=#{hw_target}  # inline comment\n")
  end
  File.write(File.join(dir, "tools", "fmrb_input.rb"),
             "require 'json'\nputs JSON.generate(ARGV)\n")
  File.write(File.join(dir, "fmruby-core", "tools", "debug", "fmrb_dbg_client.py"),
             "import json,sys\nprint(json.dumps({\"argv\": sys.argv[1:], \"pid\": 7}))\n")
  dir
end

Dir.mktmpdir("fmrb-mcp-sim") do |dir|
  repo = fake_repo(File.join(dir, "repo"))
  state = File.join(dir, "state")
  sim = FmrbMcp::Sim.new(repo_root: repo, state_dir: state)

  puts "  -- the false-green guard --"
  core = File.join(dir, "core.elf")
  ga = File.join(dir, "ga.elf")
  ENV["FMRB_MCP_SIM_CORE_ELF"] = core
  ENV["FMRB_MCP_SIM_GA_ELF"] = ga

  err = (sim.up rescue $!)
  check("a missing build is refused before anything starts") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("is missing"), err.inspect]
  end
  check("and it says which rake task fixes it") do
    [err.message.include?("build:linux") && !err.message.include?("clean_all"), err.message]
  end

  write_elf(core, 0xF3)           # RISC-V: an ESP32-P4 build
  write_elf(ga, 0x3E)
  err = (sim.up rescue $!)
  check("a leftover ESP32 build is named for what it is") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("RISC-V") &&
       err.message.include?("not x86-64"), err.message]
  end
  check("and where the sim's own build lives") do
    [err.message.include?("build-linux"), err.message]
  end

  File.write(core, "#!/bin/sh\necho not an elf\n")
  err = (sim.up rescue $!)
  check("a file that is not an ELF at all is caught too") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("not an ELF"), err.message]
  end

  write_elf(core, 0x3E)
  write_elf(ga, 0x3E)

  puts "  -- the stale-build guard --"
  stamp_tool = File.join(repo, "fmruby-core", "tools", "build_stamp.rb")
  File.write(stamp_tool, <<~RB)
    warn "stale build: the Linux sim build is older than 1 source file(s)"
    warn "  newer than the build: main/kernel.c"
    warn "  rebuild: cd core && rake build:linux"
    warn "  or start it as it is: STALE_OK=1"
    exit 3
  RB
  err = (sim.up rescue $!)
  check("a build older than its sources is refused before anything starts") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("main/kernel.c") &&
       err.message.include?("rake build:linux"), err.inspect]
  end
  check("and the refusal names the MCP way to start it anyway") do
    [err.message.include?("allow_stale: true") && !err.message.include?("STALE_OK"), err.message]
  end
  File.write(stamp_tool, "raise 'broken'\n")
  err = (sim.up rescue $!)
  check("a check that breaks is not mistaken for a stale build") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("check itself failed"), err.inspect]
  end
  File.unlink(stamp_tool)

  puts "  -- input: quoting survives --"
  r = sim.input('click 30 55 sleep 120 text "hello world" key enter')
  argv = JSON.parse(r[:output])
  check("a quoted string reaches the tool as ONE argument") do
    [argv == ["click", "30", "55", "sleep", "120", "text", "hello world", "key", "enter"],
     argv.inspect]
  end
  err = (sim.input('text "unbalanced') rescue $!)
  check("an unbalanced quote is explained, not passed on") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("Quote a string"), err.inspect]
  end
  err = (sim.input("  ") rescue $!)
  check("an empty command list is refused") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("no commands"), err.inspect]
  end

  puts "  -- apps: the debug client is called the way it expects --"
  r = sim.app(action: "spawn", path: "/app/demo/kamon.app.rb")
  check("spawn passes path= and returns the parsed answer") do
    [r[:result]["argv"] == ["--json", "localhost", "spawn", "path=/app/demo/kamon.app.rb"] &&
       r[:result]["pid"] == 7, r.inspect]
  end
  r = sim.app(action: "kill", pid: 5)
  check("kill passes pid=") do
    [r[:result]["argv"].last == "pid=5", r.inspect]
  end
  err = (sim.app(action: "spawn") rescue $!)
  check("spawn without a path stops before calling out") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("needs a path"), err.inspect]
  end
  err = (sim.app(action: "restart") rescue $!)
  check("an unknown action is refused") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("unknown action"), err.inspect]
  end

  puts "  -- whose stack is it --"
  FileUtils.mkdir_p(state)
  File.write(File.join(state, "sim.json"),
             JSON.generate("started_by_us" => false, "size" => "426x240"))
  err = (sim.down rescue $!)
  check("a stack this server did not start is not taken down") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("force: true"), err.inspect]
  end
  check("and the refusal says why it might matter") do
    [err.message.include?("GUI run"), err.message]
  end

  puts "  -- resolution --"
  check("a Modern target (.env over config/build.env) expects 426x240") do
    [sim.send(:expected_size_s) == "426x240", sim.send(:expected_size_s)]
  end
  retro = FmrbMcp::Sim.new(repo_root: fake_repo(File.join(dir, "retro"), hw_target: "NARYAv3"),
                           state_dir: File.join(dir, "retro_state"))
  check("a Retro target (the config/build.env default, no .env) expects 320x240") do
    [retro.send(:expected_size_s) == "320x240", retro.send(:expected_size_s)]
  end
  conf_dir = File.join(repo, "fmruby-core", "flash", "etc")
  FileUtils.mkdir_p(conf_dir)
  conf = File.join(conf_dir, "system_conf.toml")
  File.write(conf, "system_name = \"x\"\ndisplay_width = 640 # chosen in Config\ndisplay_height = 360\n[theme]\n")
  check("a Modern target expects the resolution its system_conf asks for") do
    [sim.send(:expected_size_s) == "640x360", sim.send(:expected_size_s)]
  end
  File.write(conf, "display_width = 800\ndisplay_height = 480\n")
  check("and 426x240 for a size Modern does not have, as the kernel does") do
    [sim.send(:expected_size_s) == "426x240", sim.send(:expected_size_s)]
  end
  FileUtils.rm_f(conf)
  png = File.join(dir, "shot.png")
  write_png(png, 426, 240)
  check("the size is read from the PNG, not from what the script printed") do
    [sim.send(:png_size, png) == [426, 240], sim.send(:png_size, png).inspect]
  end

  puts "  -- audio --"
  doc = sim.audio(action: "volume", level: 4)
  check("sim_audio volume sends the audio command with volume=") do
    [doc.is_a?(Hash), doc.inspect]
  end
  err = (sim.audio(action: "volume", level: 12) rescue $!)
  check("a level outside 0-10 is refused before the debug server") do
    [err.is_a?(FmrbMcp::Error) && err.message.include?("0 (silence) to 10"), err.inspect]
  end

  puts "  -- through the server --"
  ENV.delete("FMRB_MCP_SIM_CORE_ELF")
  ENV.delete("FMRB_MCP_SIM_GA_ELF")
  stale = File.join(dir, "stale.elf")
  write_elf(stale, 0x5E)          # Xtensa: an ESP32-S3 build
  env = { "FMRB_MCP_STATE_DIR" => File.join(dir, "srv"),
          "FMRB_MCP_SIM_CORE_ELF" => stale,
          "FMRB_MCP_SIM_GA_ELF" => ga }
  sin, sout, serr, wait = Open3.popen3(env, "ruby", SERVER)
  id = 0
  req = lambda do |m, p = nil|
    id += 1
    h = { jsonrpc: "2.0", id: id, method: m }
    h[:params] = p if p
    sin.puts JSON.generate(h)
    sin.flush
    line = sout.gets
    raise "no response to #{m}" if line.nil?
    [line, JSON.parse(line)]
  end
  raw = []
  line, = req.call("initialize", { protocolVersion: "2025-06-18", capabilities: {},
                                   clientInfo: { name: "sim-selftest", version: "0" } })
  raw << line
  sin.puts JSON.generate(jsonrpc: "2.0", method: "notifications/initialized")
  sin.flush

  line, res = req.call("tools/list")
  raw << line
  listed = res.dig("result", "tools").map { |t| t["name"] }.sort
  check("all twenty-nine tools are registered") do
    want = %w[board_power flash native_app native_down native_input native_screenshot native_up
              serial_log serial_start serial_stop
              sim_app sim_audio sim_down sim_input sim_screenshot sim_up
              tab5_app tab5_audio tab5_fs tab5_input tab5_ip tab5_screenshot
              web_app web_down web_fs web_input web_reload web_screenshot web_up]
    [listed == want, listed.inspect]
  end

  line, res = req.call("tools/call", { name: "sim_up", arguments: {} })
  raw << line
  doc = JSON.parse(res.dig("result", "content", 0, "text"))
  check("sim_up refuses a stale S3 build over the wire too") do
    [res.dig("result", "isError") == true && doc["message"].include?("Xtensa"), doc.inspect]
  end

  check("every line the server wrote to stdout is JSON-RPC") do
    bad = raw.reject { |l| JSON.parse(l)["jsonrpc"] == "2.0" rescue false }
    [bad.empty?, bad.first(2).inspect]
  end

  sin.close
  wait.value
  sout.close
  serr.close
end

exit($failures.zero? ? 0 : 1)
