#!/usr/bin/env ruby
# Start an app on a Tab5 by path, over WiFi.
# Usage: ruby fmrb_rd_launch.rb HOST /app/modern/mic_spectrum.app.rb
#        (--board KIND|fmruby-XXXXXX instead of HOST picks a board: fmrb_rd_find.rb)
#
# The point of this is that the alternative -- menu, Launcher, scroll to the
# right row, Enter -- is four synthetic clicks that break whenever the list
# moves. Prints the new pid, which fmrb_rd_kill.rb takes.
require_relative "fmrb_rd_http"
require_relative "fmrb_rd_find"

USAGE = "usage: fmrb_rd_launch.rb HOST|--board KIND|fmruby-XXXXXX PATH\n" \
        "  e.g. fmrb_rd_launch.rb 192.0.2.13 /app/modern/mic_spectrum.app.rb"
host = FmrbRdFind.host_from_argv!(ARGV, USAGE)
path = ARGV[0] or abort USAGE

status, body = FmrbRdHttp.request(host, "POST", "/app/launch?path=#{FmrbRdHttp.query_path(path)}")
FmrbRdHttp.check_status(status, body)

if FmrbRdHttp.field(body, "ok") == "true"
  puts "launched #{path} as pid #{FmrbRdHttp.field(body, 'pid')}"
else
  abort "launch failed (HTTP #{status}): #{body}"
end
