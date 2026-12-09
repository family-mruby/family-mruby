#!/usr/bin/env ruby
# Stop a running app on a Tab5 by pid, over WiFi.
# Usage: ruby fmrb_rd_kill.rb HOST PID
#        (--board KIND|fmruby-XXXXXX instead of HOST picks a board: fmrb_rd_find.rb)
#
# User app pids only -- the firmware refuses the kernel, the host and the
# system app, so a slip cannot take the desktop down. fmrb_rd_ps.rb lists what
# is running.
require_relative "fmrb_rd_http"
require_relative "fmrb_rd_find"

USAGE = "usage: fmrb_rd_kill.rb HOST|--board KIND|fmruby-XXXXXX PID  (see fmrb_rd_ps.rb for pids)"
host = FmrbRdFind.host_from_argv!(ARGV, USAGE)
pid = ARGV[0] or abort USAGE

status, body = FmrbRdHttp.request(host, "POST", "/app/kill?pid=#{pid.to_i}")
FmrbRdHttp.check_status(status, body)

if FmrbRdHttp.field(body, "ok") == "true"
  puts "killed pid #{pid}"
else
  abort "kill failed (HTTP #{status}): #{body}"
end
