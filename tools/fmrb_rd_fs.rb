#!/usr/bin/env ruby
# Move files to and from a board over WiFi, through the development file
# endpoints (/fs/list, /fs/get, /fs/put, /fs/del, /fs/mkdir, /fs/md5;
# fmruby-core main/drivers/devctl/devctl_http.c, on the remote desktop's
# server on Modern and a small server of its own on Retro).
#
# BLE was the only way to get a file off the device and it tops out at a few
# tens of KB/s -- fine for a .rb, hopeless for the JPEGs PicoRabbit exports or
# an MJPEG clip. WiFi moves several hundred KB/s. A development build
# (FMRB_DEV_REMOTE_CTL) reaches every path, the keys included; firmware from
# before 2026-11-15 refuses anything outside /app, /home, /usr/share and
# /mnt/sd and never hands out a key (fmruby-core doc/remote_guard/plan.md).
#
# One-shot form:
#
#   ruby tools/fmrb_rd_fs.rb <IP> ls    <path>              # entries, sizes
#   ruby tools/fmrb_rd_fs.rb <IP> get   <path> [local]      # download
#   ruby tools/fmrb_rd_fs.rb <IP> put   <local> <path>      # upload (atomic on the device)
#   ruby tools/fmrb_rd_fs.rb <IP> del   <path>              # file, or empty directory
#   ruby tools/fmrb_rd_fs.rb <IP> mkdir <path>
#   ruby tools/fmrb_rd_fs.rb <IP> pull  <path> <local_dir>  # download a tree
#   ruby tools/fmrb_rd_fs.rb <IP> push  <local_dir> <path>  # upload a tree (directories made as needed)
#   ruby tools/fmrb_rd_fs.rb <IP> rmr   <path>              # delete a tree
#
# pull and push skip a file whose size already matches on the other side;
# add --force to copy everything.
#
# /home with its keys, and the storage tree of a build (fmruby-core
# doc/dev_remote_ctl/plan.md, "the development build"):
#
#   ruby tools/fmrb_rd_fs.rb <IP> backup  [dir] [--machine m] [--mac xxxxxx] [--image <storage_root>]
#   ruby tools/fmrb_rd_fs.rb <IP> restore <dir> [--force]
#   ruby tools/fmrb_rd_fs.rb <IP> sync    <storage_root> [--dry-run] [--conf] [--prune]
#   ruby tools/fmrb_rd_fs.rb <IP> wait    [--timeout s] [--name fmruby-xxxxxx] [--after-reboot]
#   ruby tools/fmrb_rd_fs.rb <IP> reboot
#   ruby tools/fmrb_rd_fs.rb <IP> rescan                 # the launcher reads /app again
#
# backup copies the board's /home (keys and passwords included) into dir/home,
# by default ~/asterism_keys/devices/<machine>-<MAC last 3>/home_backup_<time>/
# (directories 700, files 600; the machine and the MAC come from /status).
# Each file is checked against the board's MD5, and a manifest.json written
# last records every file and directory (empty ones too). Run it again on the
# same dir to finish an interrupted one: what is already there and matches is
# kept. The installed apps (/app/usr, the hidden names there left out) go
# into dir/app_usr beside it. restore writes dir/home back (directories
# first, then the files that differ, each checked after it lands) and lists
# what the board has in /home that the backup does not, without deleting it.
# Then dir/app_usr, app by app: an app the board does not have is written;
# one it has stays unless the backup's app_version is newer (FmrbAppUsr in
# fmruby-core tools/fmrb_serial_fs.rb, the serial tool's rule), and the
# launcher's index is dropped when an app was written. Neither prints a file's
# contents. LittleFS keeps no owner, mode or time, so names, contents and
# directories are all there is to keep.
#
# sync sends what differs between a build's storage tree (build/storage_root)
# and the board, leaving /home, /tmp, /mnt, /var/cache and the saved settings
# (/etc/system_conf.toml; --conf sends it too) alone: a missing file or a
# different size is sent, an equal size is compared by MD5. Files the board
# has and the build does not are listed: in the system's part (/usr, /help,
# /lib, /boot, /bin and the /app folders the build has) as left
# over from an older image, with their count and size, deleted only with
# --prune; elsewhere as they are, never deleted. /home, /app/usr, /app/test,
# /mnt, /tmp, /var, /cache, /etc and what fmruby-core/config/storage_exclude_common.txt and the build's board's boards/<target>/storage_exclude.txt
# leaves out of the images (apps put over WiFi later) are not looked at. This is what follows
# an app-only flash (rake flash:app_sync). When it sent anything it then asks
# the desktop to read /app again (POST /app/rescan), since the launcher keeps
# the list it built at boot.
#
# What no storage image carries (fmruby-core config/storage_exclude_common.txt)
# is put on a board when it is wanted (fmruby-core doc/flash_layout F0-F1):
#
#   ruby tools/fmrb_rd_fs.rb <IP> tests push [name...] [--reserve KB] [--flash DIR]
#   ruby tools/fmrb_rd_fs.rb <IP> tests clean           # all of /app/test
#   ruby tools/fmrb_rd_fs.rb <IP> tests ls
#   ruby tools/fmrb_rd_fs.rb <IP> extra usr/share/sounds/sine440_16k.wav [--remove]
#   ruby tools/fmrb_rd_fs.rb <IP> df [path]             # free space (/fs/df)
#
# tests push sends the named test apps (base names: ckpt_counter takes
# ckpt_counter.app.rb, .app.toml and whatever else bears that name; none named
# sends all of flash/app/test) to /app/test, only what is missing or differs
# in size. When that would leave less than the reserve free (512 KB unless
# --reserve), it first deletes the test files put there earliest that this
# push does not need. tests clean at the end of a series of tests deletes
# /app/test. extra puts a path under flash/ (or an optional app named in
# EXTRAS; none at present) on the board, --remove takes it away.
#
# wait polls /status until the board answers (after a flash or a reboot) and
# prints ip=<address>; --name re-resolves the board's mDNS name when the
# address stops answering (DHCP may hand out another). reboot restarts it.
#
# Interactive form -- give only the address and you get a prompt, like an
# FTP client, with a current directory on the device and one on the PC:
#
#   ruby tools/fmrb_rd_fs.rb <IP>
#   /mnt/sd> ls
#   /mnt/sd> cd picorabbit/intro_ja
#   /mnt/sd/picorabbit/intro_ja> pull . ./exports
#   /mnt/sd/picorabbit/intro_ja> lcd ~/slides
#   /mnt/sd/picorabbit/intro_ja> push . /mnt/sd/slides
#   /mnt/sd/picorabbit/intro_ja> help
#
# A typical development loop: put the app, launch it, look, kill it.
#
#   ruby tools/fmrb_rd_fs.rb $IP put my.app.rb /app/test/my.app.rb
#   ruby tools/fmrb_rd_launch.rb $IP /app/test/my.app.rb
#
# A release build (fmruby-core doc/remote_guard) answers a paired PC only,
# and changes files only under /home, /app and /mnt/sd. Pair once per PC and
# board: on the board step Config > Remote control to "Pair a PC", read the
# number it shows (only while it shows it), then
#
#   ruby tools/fmrb_rd_fs.rb <IP> pair 123456     # keeps the token (tools/fmrb_rd_token.rb)
#   ruby tools/fmrb_rd_fs.rb <IP> unpair          # forgets this PC's copy
#
# Every tool here then sends the token. The switch stays as it was left across
# restarts; while it is on a paired PC needs nothing more. A development build
# needs no pairing.
#
# Exit status is 0 on success, 1 when the device answered with an error
# (in the interactive form an error is printed and the prompt comes back).

require "net/http"
require "json"
require "uri"
require "digest"
require "fileutils"
require "socket"
require "time"
require_relative "fmrb_rd_token"
# FmrbAppUsr: which installed apps a backup keeps and how they go back
require_relative "../fmruby-core/tools/fmrb_serial_fs"

class FmrbFs
  class DeviceError < StandardError; end

  attr_reader :host

  def initialize(host)
    @host = host
  end

  # ---- the five endpoints ----

  def list(path)
    expect_ok(request(Net::HTTP::Get, "/fs/list", path))["entries"]
  end

  def get(path)
    res = request(Net::HTTP::Get, "/fs/get", path)
    expect_ok(res) if res.code != "200"
    res.body
  end

  def put(path, data)
    expect_ok(request(Net::HTTP::Put, "/fs/put", path, body: data))
  end

  def del(path)
    expect_ok(request(Net::HTTP::Delete, "/fs/del", path))
  end

  def mkdir(path)
    expect_ok(request(Net::HTTP::Post, "/fs/mkdir", path))
  end

  # ---- the board ----

  def status
    uri = URI("http://#{@host}/status")
    res = Net::HTTP.start(uri.host, uri.port, read_timeout: 5, open_timeout: 5) do |http|
      http.request(Net::HTTP::Get.new(uri))
    end
    raise DeviceError, "#{res.code} /status" unless res.code == "200"
    JSON.parse(res.body)
  end

  # { "md5" => hex, "size" => n }, or nil when the firmware has no /fs/md5
  # (before 2026-11-15): the callers then fall back to the size.
  def md5(path)
    res = request(Net::HTTP::Get, "/fs/md5", path)
    doc = JSON.parse(res.body) rescue nil
    return nil if res.code == "404" && !(doc.is_a?(Hash) && doc.key?("ok"))
    expect_ok(res)
  end

  # { "total" => bytes, "free" => bytes } of the filesystem under path, or
  # nil when the firmware has no /fs/df (before 2026-11-16).
  def df(path = "/")
    res = request(Net::HTTP::Get, "/fs/df", path)
    doc = JSON.parse(res.body) rescue nil
    return nil if res.code == "404" && !(doc.is_a?(Hash) && doc.key?("ok"))
    expect_ok(res)
  end

  # Whether the firmware answers /fs/md5 at all (asked once).
  def md5_supported?
    return @md5_supported unless @md5_supported.nil?
    res = request(Net::HTTP::Get, "/fs/md5", "/")
    doc = JSON.parse(res.body) rescue nil
    @md5_supported = !(res.code == "404" && !(doc.is_a?(Hash) && doc.key?("ok")))
  end

  def reboot
    uri = URI("http://#{@host}/sys/reboot")
    res = with_token do |tok|
      req = Net::HTTP::Post.new(uri)
      req[FmrbRdToken::HEADER] = tok if tok
      Net::HTTP.start(uri.host, uri.port, read_timeout: 10, open_timeout: 5) do |http|
        http.request(req)
      end
    end
    raise DeviceError, "404: this firmware has no /sys/reboot (before 2026-11-15)" if res.code == "404"
    expect_ok(res)
  end

  # Ask the desktop to read /app again (POST /app/rescan): the launcher keeps
  # the list it built at boot, so .app.toml files and icons sent after that
  # do not show until it rescans -- now when the launcher is open, else when
  # it next opens. true when asked, false when the firmware has no such
  # route (before 2026-11-17: only a reboot shows the new list).
  def rescan_apps
    uri = URI("http://#{@host}/app/rescan")
    res = with_token do |tok|
      req = Net::HTTP::Post.new(uri)
      req[FmrbRdToken::HEADER] = tok if tok
      Net::HTTP.start(uri.host, uri.port, read_timeout: 10, open_timeout: 5) do |http|
        http.request(req)
      end
    end
    return false if res.code == "404"
    expect_ok(res)
    true
  end

  # POST /app/launch and GET /app/list, for the interactive form.
  def launch(path)
    uri = URI("http://#{@host}/app/launch?path=#{URI.encode_www_form_component(path)}")
    with_token do |tok|
      req = Net::HTTP::Post.new(uri)
      req[FmrbRdToken::HEADER] = tok if tok
      Net::HTTP.start(uri.host, uri.port, read_timeout: 10, open_timeout: 5) { |h| h.request(req) }
    end
  end

  def app_list
    uri = URI("http://#{@host}/app/list")
    with_token do |tok|
      req = Net::HTTP::Get.new(uri)
      req[FmrbRdToken::HEADER] = tok if tok
      Net::HTTP.start(uri.host, uri.port, read_timeout: 10, open_timeout: 5) { |h| h.request(req) }
    end
  end

  # ---- trees ----

  # Download everything under path into local (created if missing).
  # Returns the number of files copied.
  def pull_tree(path, local, force, log = nil)
    Dir.mkdir(local) unless File.directory?(local)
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

  # Upload everything under local to path, making directories on the way.
  def push_tree(local, path, force, log = nil)
    mkdir(path)
    have = {}
    list(path).each { |e| have[e["name"]] = e }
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

  # Delete a tree, deepest entries first, then path itself.
  def rm_tree(path)
    count = 0
    list(path).each do |e|
      remote = join(path, e["name"])
      if e["dir"]
        count += rm_tree(remote)
      else
        del(remote)
        count += 1
      end
    end
    del(path)
    count + 1
  end

  def join(dir, name)
    dir.end_with?("/") ? dir + name : "#{dir}/#{name}"
  end

  # Every entry under path, depth first: [{ "path", "dir", "size" }].
  # skip: a predicate on a directory's path; a skipped directory is listed but
  # not entered. A directory that cannot be listed below the starting one (a
  # mount point with nothing mounted, such as /mnt/sd without a card) is
  # listed and left alone instead of failing the whole walk.
  def walk(path, out = [], skip: nil)
    list(path).sort_by { |e| e["name"] }.each do |e|
      remote = join(path, e["name"])
      out << { "path" => remote, "dir" => e["dir"], "size" => e["size"] }
      next unless e["dir"]
      next if skip&.call(remote)
      begin
        walk(remote, out, skip: skip)
      rescue DeviceError
        next
      end
    end
    out
  end

  private

  def request(klass, route, path, body: nil)
    uri = URI("http://#{@host}#{route}?path=#{URI.encode_www_form_component(path)}")
    with_token do |tok|
      req = klass.new(uri)
      req[FmrbRdToken::HEADER] = tok if tok
      if body
        req.body = body
        req["Content-Type"] = "application/octet-stream"
      end
      Net::HTTP.start(uri.host, uri.port, read_timeout: 120, open_timeout: 10) do |http|
        http.request(req)
      end
    end
  end

  # The request with this PC's token for the board (none for a development
  # build), once more with the token found by the board's name on a 401, and
  # a DeviceError saying what to do on the board when it still refuses.
  def with_token
    res = nil
    FmrbRdToken.with_token(@host) do |tok|
      res = yield(tok)
      [res.code.to_i, res.body]
    end
    res
  rescue FmrbRdToken::Denied => e
    raise DeviceError, e.message
  end

  # JSON answers carry ok:true/false; raise with the device's reason when false.
  def expect_ok(res)
    doc = JSON.parse(res.body) rescue nil
    if doc.nil? || doc["ok"] != true
      err = doc ? doc["err"] : res.body[0, 200]
      raise DeviceError, "#{res.code} #{err}"
    end
    doc
  end
end

# ---- /home backup and restore, the storage sync, waiting for a board ----

module FmrbBoard
  module_function

  # FmrbConst::BOARD -> the name ~/asterism_keys/devices/ uses for it.
  MACHINE_DIRS = { "naryav4" => "p4nano", "narya_v3" => "naryav3" }.freeze
  KEYS_DIR = File.expand_path("~/asterism_keys/devices")

  # An address for a name. A board's mDNS name (fmruby-XXXXXX.local) is not
  # resolvable everywhere: WSL has no mDNS of its own and borrows Windows'.
  def resolve(host)
    return host if host =~ /\A\d{1,3}(\.\d{1,3}){3}(:\d+)?\z/
    begin
      addr = Addrinfo.getaddrinfo(host, 80, Socket::AF_INET).first
      return addr.ip_address if addr
    rescue SocketError
      nil
    end
    if host.end_with?(".local") && File.exist?("/proc/sys/fs/binfmt_misc/WSLInterop")
      out = IO.popen(["powershell.exe", "-NoProfile", "-Command",
                      "(Resolve-DnsName #{host} -ErrorAction SilentlyContinue | " \
                      "Where-Object Type -eq 'A').IPAddress"], err: File::NULL, &:read) rescue ""
      ip = out.to_s[/\b(?:\d{1,3}\.){3}\d{1,3}\b/]
      return ip if ip
    end
    nil
  end

  # <machine>-<MAC last 3> from /status (firmware since 2026-11-15 says
  # "board" and "host"); either can be given instead.
  def device_dir_name(status, machine: nil, mac: nil)
    board = status && status["board"]
    machine ||= MACHINE_DIRS.fetch(board, board) if board
    mac ||= status["host"].to_s[/-(\h{6})\z/, 1] if status
    unless machine && mac
      raise ArgumentError, "cannot tell which board this is (its /status has no board/host: " \
                           "firmware before 2026-11-15) -- give --machine and --mac, or a directory"
    end
    "#{machine}-#{mac.downcase}"
  end

  def private_mkdir(dir)
    missing = []
    d = File.expand_path(dir)
    until File.directory?(d)
      missing.unshift(d)
      d = File.dirname(d)
    end
    missing.each { |m| Dir.mkdir(m, 0o700) }
    File.chmod(0o700, dir)
  end
end

# /home and the installed apps (/app/usr) to a directory and back. The apps
# go by the rule of fmruby-core tools/fmrb_serial_fs.rb (FmrbAppUsr, shared
# with the serial way; either tool restores either tool's backup).
class FmrbHome
  include FmrbAppUsr::Keep
  ROOT = "/home"

  def initialize(fs, log)
    @fs = fs
    @log = log
  end

  # Copy the board's /home into dir/home and its /app/usr into dir/app_usr,
  # and write dir/manifest.json last. image: the apps of the image about to
  # be flashed (FmrbAppUsr.image_records); one it has at the same version is
  # not copied.
  def backup(dir, image: nil)
    old_umask = File.umask(0o077)
    FmrbBoard.private_mkdir(dir)
    local_root = File.join(dir, "home")
    FmrbBoard.private_mkdir(local_root)
    status = (@fs.status rescue {})
    @md5_ok = @fs.md5_supported?
    manifest = { "complete" => false, "board" => status["board"], "host" => status["host"],
                 "ip" => status["ip"], "started" => Time.now.iso8601, "entries" => [] }
    write_manifest(dir, manifest)
    home = copy_off(@fs.walk(ROOT), ROOT, local_root, manifest)
    apps = backup_apps(dir, manifest, image: image)
    manifest["complete"] = true
    manifest["finished"] = Time.now.iso8601
    write_manifest(dir, manifest)
    home.merge(verified: @md5_ok, app_names: apps[:names], app_same: apps[:same], app_files: apps[:files], app_bytes: apps[:bytes],
               copied: home[:copied] + apps[:copied], kept: home[:kept] + apps[:kept])
  ensure
    File.umask(old_umask) if old_umask
  end

  # Write dir/home back into the board's /home, then dir/app_usr app by app
  # (FmrbAppUsr::Keep#restore_apps).
  def restore(dir, force)
    local_root = File.join(dir, "home")
    raise ArgumentError, "#{local_root} is not a directory" unless File.directory?(local_root)
    manifest_file = File.join(dir, "manifest.json")
    if File.exist?(manifest_file)
      m = JSON.parse(File.read(manifest_file))
      unless m["complete"]
        raise ArgumentError, "#{dir} is an interrupted backup (manifest.json says complete: false); " \
                             "run backup on it again first"
      end
    end
    @fs.mkdir(ROOT)
    on_board = {}
    @fs.walk(ROOT).each { |e| on_board[e["path"]] = e }
    entries = local_entries(ROOT, local_root)
    r = put_entries(entries, on_board, force)
    backed = entries.map(&:first)
    r[:extra] = on_board.keys.reject { |p| backed.include?(p) }.sort
    r.merge(restore_apps(dir, force))
  end

  private

  def device_error
    FmrbFs::DeviceError
  end

  def private_mkdir(dir)
    FmrbBoard.private_mkdir(dir)
  end

  # Copy the entries under root into local_root, recording each in the
  # manifest. What is already there and matches (the board's MD5, or the
  # size on firmware without /fs/md5) is kept.
  def copy_off(entries, root, local_root, manifest)
    @md5_ok = @fs.md5_supported? if @md5_ok.nil?
    copied = kept = bytes = files = 0
    entries.each do |e|
      local = File.join(local_root, e["path"].delete_prefix(root).delete_prefix("/"))
      if e["dir"]
        FmrbBoard.private_mkdir(local)
        manifest["entries"] << { "path" => e["path"], "dir" => true }
        next
      end
      remote_sum = @md5_ok ? @fs.md5(e["path"]) : nil
      if File.file?(local) && File.size(local) == e["size"] &&
         (remote_sum.nil? || Digest::MD5.file(local).hexdigest == remote_sum["md5"])
        kept += 1
      else
        fetch(e["path"], local, remote_sum)
        copied += 1
        @log.call("  #{e['path']} (#{File.size(local)} bytes)")
      end
      files += 1
      bytes += File.size(local)
      manifest["entries"] << { "path" => e["path"], "size" => File.size(local),
                               "md5" => Digest::MD5.file(local).hexdigest }
    end
    { files: files, dirs: entries.size - files, bytes: bytes, copied: copied, kept: kept }
  end

  # Write [[board path, local path]] (parents first): folders made, files
  # sent unless the board's is the same (size, then MD5), each checked after
  # it lands.
  def put_entries(entries, on_board, force)
    sent = same = bytes = 0
    entries.each do |path, local|
      if File.directory?(local)
        @fs.mkdir(path) unless on_board[path] && on_board[path]["dir"]
        next
      end
      data = File.binread(local)
      sum = Digest::MD5.hexdigest(data)
      have = on_board[path]
      if !force && have && !have["dir"] && have["size"] == data.bytesize
        remote = @fs.md5(path)
        if remote.nil? || remote["md5"] == sum
          same += 1
          next
        end
      end
      @fs.put(path, data)
      check = @fs.md5(path)
      if check && check["md5"] != sum
        raise FmrbFs::DeviceError, "#{path}: the board's copy does not match after the put"
      end
      sent += 1
      bytes += data.bytesize
      @log.call("  #{path} (#{data.bytesize} bytes)")
    end
    { sent: sent, same: same, bytes: bytes }
  end

  # [[device path, local path]] under root, parents before children.
  def local_entries(root, local_root)
    Dir.glob("**/*", File::FNM_DOTMATCH, base: local_root)
       .reject { |r| File.basename(r) == "." || File.basename(r) == ".." || r.end_with?(".part") }
       .sort
       .map { |r| ["#{root}/#{r}", File.join(local_root, r)] }
  end

  # A file lands under .part and is renamed only once it is whole and matches
  # the board's MD5, so an interrupted run never leaves a short file that
  # looks finished. One retry for a transfer that came out wrong.
  def fetch(path, local, remote_sum)
    2.times do |attempt|
      data = @fs.get(path)
      ok = remote_sum ? Digest::MD5.hexdigest(data) == remote_sum["md5"] : true
      if ok
        part = "#{local}.part"
        File.open(part, "wb", 0o600) { |f| f.write(data) }
        File.rename(part, local)
        return
      end
      raise FmrbFs::DeviceError, "#{path}: two downloads did not match the board's MD5" if attempt == 1
    end
  end

  def write_manifest(dir, manifest)
    file = File.join(dir, "manifest.json")
    File.open("#{file}.part", "w", 0o600) { |f| f.write(JSON.pretty_generate(manifest)) }
    File.rename("#{file}.part", file)
  end
end

class FmrbStorageSync
  # The board's own: the user's files, RAM, the card, caches, the settings it saves.
  SKIP = ["/home", "/tmp", "/mnt", "/var/cache"].freeze
  CONF = "/etc/system_conf.toml"
  # The system's part of the storage: a file here that the build does not
  # have is left over from an older image. It is listed after the sync and
  # deleted only when asked (prune; PRUNE=1 for rake flash:app_sync). The
  # folders under /app the build has count too (prune_area?).
  PRUNE_AREAS = ["/usr", "/help", "/lib", "/boot", "/bin"].freeze
  # Neither listed nor deleted: the user's files and apps, the test apps sent
  # over WiFi, the card, RAM, the board's own state, what the running firmware
  # and its apps keep in /cache (icons, pictures: in use, and in no image) and
  # the settings (/etc:
  # system_conf.toml, a development build's wifi.toml and the like, which an
  # image of another build may not have). Whatever the build leaves out of
  # every storage image (fmruby-core/config/storage_exclude_common.txt and
  # config/boards/<target>/storage_exclude.txt of the build's board: files put
  # over WiFi later, such as the test tones) is kept too (excluded_paths).
  KEEP = ["/home", "/app/usr", "/app/test", "/mnt", "/tmp", "/var", "/etc", "/cache"].freeze
  # How many of the left-over paths a summary names.
  LIST_HEAD = 8

  def initialize(fs, log)
    @fs = fs
    @log = log
    @lists = {}
  end

  # prune: delete what is left over from an older image (leftovers); with
  # dry_run it is only counted.
  def run(local_root, dry_run: false, conf: false, prune: false)
    raise ArgumentError, "#{local_root} is not a directory" unless File.directory?(local_root)
    skip = conf ? SKIP : SKIP + [CONF]
    extra = self.class.excluded_paths(local_root)
    sent = same = bytes = 0
    held = []
    local = {}
    Dir.glob("**/*", File::FNM_DOTMATCH, base: local_root).sort.each do |r|
      next if File.basename(r) == "." || File.basename(r) == ".."
      path = "/#{r}"
      next if skipped?(path, skip)
      full = File.join(local_root, r)
      local[path] = File.directory?(full) ? :dir : :file
      if File.directory?(full)
        @fs.mkdir(path) unless dry_run || board_entry(path)&.fetch("dir")
        next
      end
      have = board_entry(path)
      size = File.size(full)
      if have && !have["dir"] && have["size"] == size
        remote = @fs.md5(path)
        raise FmrbFs::DeviceError, "this firmware has no /fs/md5 (before 2026-11-15): sync cannot compare" if remote.nil?
        if remote["md5"] == Digest::MD5.file(full).hexdigest
          same += 1
          next
        end
      end
      @fs.put(path, File.binread(full)) unless dry_run
      sent += 1
      bytes += size
      @log.call("  #{dry_run ? 'would send' : 'sent'} #{path} (#{size} bytes)")
    end
    if !conf && File.file?(File.join(local_root, CONF.delete_prefix("/")))
      have = board_entry(CONF)
      remote = have && @fs.md5(CONF)
      if remote.nil? || remote["md5"] != Digest::MD5.file(File.join(local_root, CONF.delete_prefix("/"))).hexdigest
        held << CONF
      end
    end
    entries = @fs.walk("/", skip: ->(p) { skipped?(p, skip) || self.class.kept?(p, extra) })
    left = self.class.leftovers(local, entries.reject { |e| skipped?(e["path"], skip) }, extra)
    left[:deleted] = prune && !dry_run ? delete_leftovers(left) : 0
    { sent: sent, same: same, bytes: bytes, extra: left[:other], held: held, leftover: left,
      rescan: (dry_run || sent.zero?) ? nil : ask_rescan }
  end

  def self.kept?(path, extra = [])
    (KEEP + extra).any? { |k| path == k || path.start_with?("#{k}/") }
  end

  # What the build leaves out of its storage image, as board paths: the
  # lines of config/storage_exclude_common.txt and of the build's own board's
  # config/boards/<target>/storage_exclude.txt, next to the storage tree
  # (<fmruby-core>/build/storage_root -> <fmruby-core>/config). The board is
  # the build's FMRB_HW_TARGET (build/CMakeCache.txt; none set is the NARYA
  # v3, as CMakeLists.txt reads it). Only that board's list: another board's
  # (the AtomS3R leaves app/demo, app/python ... out) would keep those folders
  # here too, and an old demo in them would never count as left over. When
  # the build's board cannot be read, every board's list, as before (keeping
  # too much rather than deleting what a board was meant to keep). None when
  # the tree is somewhere else.
  def self.excluded_paths(local_root)
    dir = File.expand_path("../../config", local_root)
    board = build_board(local_root)
    boards = board ? [File.join(dir, "boards", board, "storage_exclude.txt")]
                   : Dir.glob(File.join(dir, "boards", "*", "storage_exclude.txt")).sort
    files = Dir.glob(File.join(dir, "storage_exclude_common.txt")) + boards.select { |f| File.file?(f) }
    files.flat_map do |f|
      File.readlines(f).map { |l| l.sub(/#.*/, "").strip }.reject(&:empty?).map { |l| "/#{l.chomp('/')}" }
    end.uniq
  end

  # The board the storage tree was built for, lower-cased as config/boards/
  # names it (from the build's CMakeCache.txt next to storage_root), or nil
  # when there is no cache to read.
  def self.build_board(local_root)
    cache = File.expand_path("../CMakeCache.txt", local_root)
    return nil unless File.file?(cache)
    line = File.foreach(cache).find { |l| l.start_with?("FMRB_HW_TARGET:") }
    target = line ? line.split("=", 2)[1].to_s.strip : ""
    target.empty? ? "naryav3" : target.downcase
  end

  # The system's part (PRUNE_AREAS, and /app/<folder> when the build has that
  # folder). local: the build's paths (=> :dir or :file).
  def self.prune_area?(path, local)
    return true if PRUNE_AREAS.any? { |a| path == a || path.start_with?("#{a}/") }
    return false unless path.start_with?("/app/")
    top = "/app/#{path.split('/')[2]}"
    local[top] == :dir
  end

  # What the board has and the build does not, from the board's walk
  # (entries: "path", "dir", "size"). :paths are the system's part, a folder
  # named once rather than each file inside (to delete); :files and :bytes
  # count every file among them; :other is the rest, left as it is. The
  # board's saved settings (CONF) and KEEP are never among them.
  def self.leftovers(local, entries, extra = [])
    gone = entries.reject { |e| local[e["path"]] || kept?(e["path"], extra) || e["path"] == CONF }
    # A folder that holds something kept is not left over (deleting it
    # would take what is kept with it).
    holds = (KEEP + extra).map { |k| k.split("/")[0..-2].join("/") }
    gone.reject! { |e| e["dir"] && holds.any? { |h| h == e["path"] || h.start_with?("#{e['path']}/") } }
    sys, other = gone.partition { |e| prune_area?(e["path"], local) }
    files = sys.reject { |e| e["dir"] }
    { paths: collapse(sys), files: files.size, bytes: files.sum { |e| e["size"].to_i },
      dirs: collapse(sys).select { |p| sys.any? { |e| e["path"] == p && e["dir"] } },
      other: collapse(other) }
  end

  def self.collapse(entries)
    paths = entries.map { |e| e["path"] }
    paths.reject { |p| paths.any? { |q| q != p && p.start_with?("#{q}/") } }
  end

  # The run's leftovers as lines for a person: how many, how big, the first
  # few, and what was done with them. Empty when there are none.
  def self.leftover_lines(left, prune:, dry_run: false, hint: "PRUNE=1")
    return [] if left[:paths].empty?
    head = "left over from an older image (in the system's part, not in the build): " \
           "#{left[:files]} files, #{left[:bytes]} bytes"
    lines = [head]
    left[:paths].first(LIST_HEAD).each do |p|
      lines << "  #{p}#{left[:dirs].include?(p) ? '/' : ''}"
    end
    lines << "  ... and #{left[:paths].size - LIST_HEAD} more" if left[:paths].size > LIST_HEAD
    lines << if !prune
               "left as they are (#{hint} deletes them)"
             elsif dry_run
               "would delete them (#{left[:files]} files)"
             else
               "deleted #{left[:deleted]} files"
             end
    lines
  end

  # What the launcher was told after a sync (run's :rescan), as a line for a
  # person: nil when nothing was sent.
  def self.rescan_note(rescan)
    case rescan
    when nil then nil
    when :asked
      "asked the launcher to read /app again (now if it is open, else when it next opens)"
    when :absent
      "this firmware has no /app/rescan (before 2026-11-17): the launcher still shows " \
        "its boot-time list until the board restarts (fmrb_rd_fs.rb <IP> reboot)"
    else
      "could not ask the launcher to read /app again (#{rescan}): it shows its " \
        "boot-time list until the board restarts (fmrb_rd_fs.rb <IP> reboot)"
    end
  end

  private

  # :asked, :absent (no such route) or the reason it failed. A failure here
  # does not fail the sync: the files are on the board either way.
  def ask_rescan
    @fs.rescan_apps ? :asked : :absent
  rescue FmrbFs::DeviceError, SystemCallError, Net::OpenTimeout, Net::ReadTimeout, SocketError => e
    e.message
  end

  def skipped?(path, skip)
    skip.any? { |s| path == s || path.start_with?("#{s}/") }
  end

  def board_list(dir)
    @lists[dir] ||= begin
      @fs.list(dir).to_h { |e| [e["name"], e] }
    rescue FmrbFs::DeviceError
      {}
    end
  end

  def board_entry(path)
    board_list(File.dirname(path))[File.basename(path)]
  end

  # The left-over files, a folder at a time. Returns how many files went (a
  # failed delete raises, as every other call to the board does).
  def delete_leftovers(left)
    left[:paths].each do |p|
      if left[:dirs].include?(p)
        @fs.rm_tree(p)
      else
        @fs.del(p)
      end
      @log.call("  deleted #{p}#{left[:dirs].include?(p) ? '/' : ''}")
    end
    left[:files]
  end
end

# Poll /status until the board answers. With after_reboot, first wait (up to
# 20 s) for it to stop answering: the reboot has not happened yet when
# /sys/reboot replies.
def wait_for_board(host, timeout:, name: nil, after_reboot: false, log: ->(_) {})
  deadline = Time.now + timeout
  if after_reboot
    down_by = [Time.now + 20, deadline].min
    while Time.now < down_by
      break unless (FmrbFs.new(host).status rescue nil)
      sleep 1
    end
  end
  silent_since = Time.now
  current = host
  while Time.now < deadline
    st = (FmrbFs.new(current).status rescue nil)
    return [current, st] if st
    if name && Time.now - silent_since > 15
      ip = FmrbBoard.resolve(name.end_with?(".local") ? name : "#{name}.local")
      if ip && ip != current
        log.call("#{current} is silent; #{name} now resolves to #{ip}")
        current = ip
      end
      silent_since = Time.now
    end
    sleep 2
  end
  nil
end

# ---- output helpers shared by both forms ----

def print_listing(entries)
  entries.sort_by { |e| [e["dir"] ? 0 : 1, e["name"]] }.each do |e|
    puts format("%s %10s  %s", e["dir"] ? "d" : "-", e["dir"] ? "" : e["size"], e["name"])
  end
end

def rate(bytes, seconds)
  seconds > 0 ? format("%.1f KB/s", bytes / 1024.0 / seconds) : "-"
end

def timed
  t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
  r = yield
  [r, Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0]
end

# ---- one-shot form ----

def one_shot(fs, cmd, args)
  force = args.delete("--force")
  case cmd
  when "ls"
    path = args.shift or abort "ls needs a path"
    print_listing(fs.list(path))
  when "get"
    path = args.shift or abort "get needs a path"
    local = args.shift || File.basename(path)
    data, dt = timed { fs.get(path) }
    File.binwrite(local, data)
    puts "#{path} -> #{local} (#{data.bytesize} bytes, #{rate(data.bytesize, dt)})"
  when "put"
    local = args.shift or abort "put needs a local file and a device path"
    path = args.shift or abort "put needs a device path"
    data = File.binread(local)
    _, dt = timed { fs.put(path, data) }
    puts "#{local} -> #{path} (#{data.bytesize} bytes, #{rate(data.bytesize, dt)})"
  when "del"
    path = args.shift or abort "del needs a path"
    fs.del(path)
    puts "deleted #{path}"
  when "mkdir"
    path = args.shift or abort "mkdir needs a path"
    doc = fs.mkdir(path)
    puts(doc["existed"] ? "exists #{path}" : "created #{path}")
  when "pull"
    path = args.shift or abort "pull needs a device path and a local directory"
    local = args.shift or abort "pull needs a local directory"
    n = fs.pull_tree(path, local, force, ->(s) { puts s })
    puts "pulled #{n} files from #{path} to #{local}"
  when "push"
    local = args.shift or abort "push needs a local directory and a device path"
    path = args.shift or abort "push needs a device path"
    abort "#{local} is not a directory" unless File.directory?(local)
    n = fs.push_tree(local, path, force, ->(s) { puts s })
    puts "pushed #{n} files from #{local} to #{path}"
  when "rmr"
    path = args.shift or abort "rmr needs a path"
    n = fs.rm_tree(path)
    puts "deleted #{n} entries under #{path}"
  when "backup"
    machine = option(args, "--machine")
    mac = option(args, "--mac")
    image = FmrbAppUsr.image_records(option(args, "--image"))
    dir = args.shift
    unless dir
      name = FmrbBoard.device_dir_name((fs.status rescue nil), machine: machine, mac: mac)
      dir = File.join(FmrbBoard::KEYS_DIR, name, "home_backup_#{Time.now.strftime('%Y%m%d-%H%M%S')}")
    end
    r, dt = timed { FmrbHome.new(fs, ->(s) { puts s }).backup(dir, image: image) }
    puts "not backed up, the image has the same version: #{r[:app_same].join(', ')}" unless r[:app_same].empty?
    puts "backed up /home: #{r[:files]} files, #{r[:dirs]} directories, #{r[:bytes]} bytes; " \
         "/app/usr: #{r[:app_names].size} apps, #{r[:app_files]} files, #{r[:app_bytes]} bytes " \
         "(#{r[:copied]} copied, #{r[:kept]} already there, #{format('%.0f', dt)} s)" \
         "#{r[:verified] ? ', each checked by MD5' : ', sizes only (no /fs/md5 on this firmware)'}"
    puts "backup=#{File.expand_path(dir)}"
  when "restore"
    dir = args.shift or abort "restore needs the backup directory"
    r, dt = timed { FmrbHome.new(fs, ->(s) { puts s }).restore(File.expand_path(dir), force) }
    puts "restored /home: #{r[:sent]} files sent (#{r[:bytes]} bytes), #{r[:same]} already the same " \
         "(#{format('%.0f', dt)} s)"
    FmrbAppUsr.restore_lines(r).each { |l| puts l }
    puts "reboot the board (reboot) so the launcher lists the apps written back" if r[:app_sent].positive?
    unless r[:extra].empty?
      puts "on the board but not in the backup (left as they are):"
      r[:extra].each { |p| puts "  #{p}" }
    end
  when "sync"
    root = args.shift or abort "sync needs the storage tree (fmruby-core/build/storage_root)"
    dry = args.delete("--dry-run")
    conf = args.delete("--conf")
    prune = args.delete("--prune")
    r, dt = timed { FmrbStorageSync.new(fs, ->(s) { puts s }).run(root, dry_run: dry, conf: conf, prune: prune) }
    puts "#{dry ? 'would send' : 'sent'} #{r[:sent]} files (#{r[:bytes]} bytes), " \
         "#{r[:same]} already the same (#{format('%.0f', dt)} s)"
    r[:held].each do |p|
      puts "#{p} differs and was kept: it holds the board's saved settings (--conf sends the build's)"
    end
    note = FmrbStorageSync.rescan_note(r[:rescan])
    puts note if note
    FmrbStorageSync.leftover_lines(r[:leftover], prune: prune, dry_run: dry, hint: "--prune").each { |l| puts l }
    unless r[:extra].empty?
      puts "on the board but not in the build (left as they are):"
      r[:extra].each { |p| puts "  #{p}" }
    end
  when "wait"
    timeout = (option(args, "--timeout") || "180").to_i
    name = option(args, "--name")
    after = args.delete("--after-reboot")
    got = wait_for_board(fs.host, timeout: timeout, name: name, after_reboot: after,
                         log: ->(s) { puts s })
    abort "the board did not answer /status within #{timeout} s" unless got
    puts "ip=#{got[0]}"
  when "reboot"
    fs.reboot
    puts "rebooting #{fs.host}"
  when "rescan"
    abort "this firmware has no /app/rescan (before 2026-11-17); reboot the board instead" unless fs.rescan_apps
    puts "asked the launcher to read /app again"
  when "pair"
    code = args.shift or abort "pair needs the number shown on the board (Config > Remote control > Pair a PC)"
    r = FmrbRdToken.pair(fs.host, code)
    if r[:guard] == "free"
      puts "#{r[:host]} is a development build: it needs no pairing"
    else
      puts "paired with #{r[:host]} (#{r[:board] || 'board'} at #{r[:ip]}); " \
           "the token is kept in #{FmrbRdToken.path}"
    end
  when "unpair"
    if FmrbRdToken.forget(fs.host)
      puts "forgot this PC's token for #{fs.host} (the board keeps its side until Config forgets it)"
    else
      puts "no token kept for #{fs.host}"
    end
  when "df"
    path = args.shift || "/"
    d = fs.df(path) or abort "this firmware has no /fs/df (before 2026-11-16)"
    puts "#{path}: #{d['free'] / 1024} KB free of #{d['total'] / 1024} KB"
  when "tests"
    flash = option(args, "--flash")
    reserve = (option(args, "--reserve") || FmrbDevFiles::RESERVE_KB).to_i
    dev = FmrbDevFiles.new(fs, ->(s) { puts s }, **(flash ? { flash: File.expand_path(flash) } : {}))
    case (sub = args.shift)
    when "push"
      r, dt = timed { dev.push_tests(args, reserve_kb: reserve) }
      puts "tests: sent #{r[:sent]} files (#{r[:bytes]} bytes), #{r[:same]} already there " \
           "(#{format('%.0f', dt)} s)"
    when "clean"
      n = dev.clean_tests
      puts(n.zero? ? "tests: no #{FmrbDevFiles::TEST_DIR} on the board" : "tests: deleted #{n} entries under #{FmrbDevFiles::TEST_DIR}")
    when "ls"
      dev.list_tests.each do |p, size, at|
        puts format("%8d  %-19s  %s", size, at ? at.strftime("%Y-%m-%d %H:%M:%S") : "-", p)
      end
    else
      abort "tests push [name...] [--reserve KB] [--flash DIR] | tests clean | tests ls (got #{sub.inspect})"
    end
  when "extra"
    flash = option(args, "--flash")
    remove = args.delete("--remove")
    dev = FmrbDevFiles.new(fs, ->(s) { puts s }, **(flash ? { flash: File.expand_path(flash) } : {}))
    if remove
      puts "extra: deleted #{dev.uninstall(args)} entries"
    else
      r, dt = timed { dev.install(args) }
      puts "extra: sent #{r[:sent]} files (#{r[:bytes]} bytes), #{r[:same]} already there " \
           "(#{format('%.0f', dt)} s); the launcher lists it after a rescan (right click on the desktop)"
    end
  else
    abort "unknown command #{cmd} (ls|get|put|del|mkdir|pull|push|rmr|backup|restore|sync|wait|reboot|rescan|df|tests|extra|pair|unpair)"
  end
end

# "--key value" out of args, or nil.
def option(args, key)
  i = args.index(key)
  return nil unless i
  args.delete_at(i)
  args.delete_at(i)
end

# ---- interactive form ----

HELP = <<~TEXT
  ls [path]            list (device)        lls [path]     list (PC)
  cd <path>            change dir (device)  lcd <path>     change dir (PC)
  pwd                  show both dirs
  get <file> [local]   download a file      put <local> [file]   upload a file
  pull <dir> <local>   download a tree      push <local> <dir>   upload a tree
  rm <path>            delete file/empty dir   rmr <dir>   delete a tree (asks)
  mkdir <path>         make a directory     cat <file>     show a text file
  launch <app.rb>      start an app (/app/launch)   ps    list apps
  help                 this text            quit / exit / Ctrl-D
  Device paths are relative to the device dir unless they start with "/";
  PC paths are relative to the PC dir. --force on pull/push copies everything.
TEXT

# Device-side path arithmetic: relative to base unless absolute, with "."
# and ".." folded so the device never sees them (it would refuse "..").
def resolve(base, p)
  return base if p.nil? || p == "."
  abs = p.start_with?("/") ? p : "#{base}/#{p}"
  parts = []
  abs.split("/").each do |seg|
    next if seg.empty? || seg == "."
    if seg == ".."
      parts.pop
    else
      parts << seg
    end
  end
  "/" + parts.join("/")
end

# The Nth word of the line, or an ArgumentError carrying the usage text.
def need(args, i, usage)
  args[i] or raise(ArgumentError, usage)
end

def interactive(host, fs)
  # Line editing and history on a terminal; plain reads when the input is a
  # pipe (a scripted session), where Reline would repaint every character.
  reader = nil
  if $stdin.tty?
    begin
      require "reline"
      reader = ->(prompt) { Reline.readline(prompt, true) }
    rescue LoadError
      reader = nil
    end
  end
  reader ||= ->(prompt) { print prompt; $stdout.flush; $stdin.gets&.chomp }
  cwd = "/mnt/sd"
  lcwd = Dir.pwd
  puts "connected to #{host}. type help for commands."
  loop do
    line = reader.call("#{cwd}> ")
    break if line.nil?
    args = line.strip.split(/\s+/)
    next if args.empty?
    cmd = args.shift
    force = args.delete("--force")
    begin
      case cmd
      when "ls"
        print_listing(fs.list(resolve(cwd, args[0])))
      when "lls"
        dir = File.expand_path(args[0] || ".", lcwd)
        Dir.children(dir).sort.each do |n|
          full = File.join(dir, n)
          puts format("%s %10s  %s", File.directory?(full) ? "d" : "-",
                      File.directory?(full) ? "" : File.size(full), n)
        end
      when "cd"
        target = resolve(cwd, args[0] || "/mnt/sd")
        fs.list(target)  # fails loudly if it is not a directory
        cwd = target
      when "lcd"
        lcwd = File.expand_path(args[0] || "~", lcwd)
        puts lcwd
      when "pwd"
        puts "device: #{cwd}\nPC:     #{lcwd}"
      when "get"
        path = resolve(cwd, need(args, 0, "get <file> [local]"))
        local = File.expand_path(args[1] || File.basename(path), lcwd)
        data, dt = timed { fs.get(path) }
        File.binwrite(local, data)
        puts "#{path} -> #{local} (#{data.bytesize} bytes, #{rate(data.bytesize, dt)})"
      when "put"
        local = File.expand_path(need(args, 0, "put <local> [file]"), lcwd)
        path = resolve(cwd, args[1] || File.basename(local))
        data = File.binread(local)
        _, dt = timed { fs.put(path, data) }
        puts "#{local} -> #{path} (#{data.bytesize} bytes, #{rate(data.bytesize, dt)})"
      when "pull"
        path = resolve(cwd, need(args, 0, "pull <dir> <local>"))
        local = File.expand_path(need(args, 1, "pull <dir> <local>"), lcwd)
        n = fs.pull_tree(path, local, force, ->(s) { puts s })
        puts "pulled #{n} files"
      when "push"
        local = File.expand_path(need(args, 0, "push <local> <dir>"), lcwd)
        path = resolve(cwd, need(args, 1, "push <local> <dir>"))
        raise ArgumentError, "#{local} is not a directory" unless File.directory?(local)
        n = fs.push_tree(local, path, force, ->(s) { puts s })
        puts "pushed #{n} files"
      when "rm", "del"
        path = resolve(cwd, need(args, 0, "rm <path>"))
        fs.del(path)
        puts "deleted #{path}"
      when "rmr"
        path = resolve(cwd, need(args, 0, "rmr <dir>"))
        print "delete everything under #{path}? [y/N] "
        $stdout.flush
        if $stdin.gets.to_s.strip.downcase == "y"
          puts "deleted #{fs.rm_tree(path)} entries"
        end
      when "mkdir"
        path = resolve(cwd, need(args, 0, "mkdir <path>"))
        doc = fs.mkdir(path)
        puts(doc["existed"] ? "exists #{path}" : "created #{path}")
      when "cat"
        path = resolve(cwd, need(args, 0, "cat <file>"))
        puts fs.get(path)
      when "launch"
        path = resolve(cwd, need(args, 0, "launch <app.rb>"))
        puts fs.launch(path).body
      when "ps"
        puts fs.app_list.body
      when "help", "?"
        puts HELP
      when "quit", "exit", "q"
        break
      else
        puts "unknown command #{cmd} (help for the list)"
      end
    rescue FmrbFs::DeviceError, FmrbRdToken::Denied, ArgumentError, Errno::ENOENT, Errno::EISDIR => e
      puts "error: #{e.message}"
    end
  end
end

# ---- files a board carries only while they are wanted ----
#
# No storage image carries the test apps (fmruby-core/flash/app/test) or the
# other files in fmruby-core config/storage_exclude_common.txt.
# A tool that runs a test app on a board puts it there first and takes the
# whole of /app/test away when its run is over (doc/flash_layout F1: kept
# while a series of tests goes on, gone at its end). Before sending, it looks
# at the free space (/fs/df) and, when sending would leave less than the
# reserve, deletes the test files put there earliest that this push does not
# need; /app/test/.pushed.json on the board records when each was put.
class FmrbDevFiles
  FLASH = File.expand_path(ENV["FMRB_FLASH_DIR"] || File.join(__dir__, "..", "fmruby-core", "flash"))
  TEST_DIR = "/app/test"
  MANIFEST = "/app/test/.pushed.json"
  BLOCK = 4096
  RESERVE_KB = 512
  # Optional apps by name: the paths under flash/ that make each one. None at
  # present: the last one (walk_scroller) moved to the app store
  # (fmruby-core doc/launcher_curation L6); extra takes paths under flash/.
  EXTRAS = {}.freeze

  def initialize(fs, log, flash: FLASH)
    @fs = fs
    @log = log
    @flash = flash
  end

  # The files under flash/ (relative paths) for the test apps named: an app's
  # base name ("ckpt_counter") takes every entry of that name in app/test
  # (.app.rb, .app.toml, a picture, a directory). None named: all of them.
  def test_files(names)
    root = File.join(@flash, "app/test")
    raise ArgumentError, "no #{root}" unless File.directory?(root)
    entries = Dir.children(root).sort
    picked = if names.nil? || names.empty?
               entries
             else
               names.flat_map do |n|
                 base = File.basename(n).sub(/\.app\.\w+\z/, "")
                 got = entries.select { |e| e == base || e.start_with?("#{base}.") }
                 raise ArgumentError, "no test app #{n} in #{root}" if got.empty?
                 got
               end.uniq
             end
    picked.flat_map { |e| expand("app/test/#{e}") }
  end

  # Put the test apps on the board (only what is missing or differs in size).
  def push_tests(names, reserve_kb: RESERVE_KB)
    files = test_files(names)
    manifest = read_manifest
    on_board = board_files(TEST_DIR)
    make_room(files, on_board, manifest, reserve_kb)
    r = send_files(files, on_board)
    now = Time.now.to_i
    files.each { |f| manifest["/#{f}"] = { "size" => File.size(File.join(@flash, f)), "at" => now } }
    @fs.put(MANIFEST, JSON.generate(manifest))
    r.merge(files: files.size)
  end

  # Take every test file away (all of /app/test: no image carries any).
  def clean_tests
    return 0 unless dir?(TEST_DIR)
    @fs.rm_tree(TEST_DIR)
  end

  # [path, size, put at (Time or nil)] of what the board has under /app/test.
  def list_tests
    manifest = read_manifest
    board_files(TEST_DIR).reject { |p, _| p == MANIFEST }.sort.map do |p, size|
      at = manifest.dig(p, "at")
      [p, size, at && Time.at(at)]
    end
  end

  # Put any path under flash/ (or an optional app in EXTRAS) on the board.
  def install(names)
    files = extra_paths(names).flat_map { |rel| expand(rel) }
    on_board = {}
    extra_paths(names).each { |rel| on_board.merge!(board_files("/#{rel}")) }
    r = send_files(files, on_board)
    r.merge(files: files.size)
  end

  # Delete what install put there.
  def uninstall(names)
    count = 0
    extra_paths(names).each do |rel|
      path = "/#{rel}"
      if dir?(path)
        count += @fs.rm_tree(path)
      elsif file?(path)
        @fs.del(path)
        count += 1
      end
    end
    count
  end

  private

  def extra_paths(names)
    raise ArgumentError, "name a path under flash/#{extras_hint}" if names.empty?
    names.flat_map do |n|
      next EXTRAS[n] if EXTRAS.key?(n)
      rel = n.sub(%r{\A/}, "")
      raise ArgumentError, "#{n}: not a path under #{@flash}#{extras_hint}" unless
        File.exist?(File.join(@flash, rel)) && !rel.split("/").include?("..")
      [rel]
    end
  end

  def extras_hint
    EXTRAS.empty? ? "" : " or an optional app (#{EXTRAS.keys.join(', ')})"
  end

  # rel (a file or a directory under flash/) -> the files under it.
  def expand(rel)
    full = File.join(@flash, rel)
    return [rel] if File.file?(full)
    Dir.glob("**/*", base: full).sort.select { |f| File.file?(File.join(full, f)) }.map { |f| "#{rel}/#{f}" }
  end

  # { "/app/test/x.app.rb" => size } of the files under path, or of path
  # itself when it is a file (none when it is missing).
  def board_files(path)
    entry = (@fs.list(File.dirname(path)).find { |e| e["name"] == File.basename(path) } rescue nil)
    return {} unless entry
    return { path => entry["size"] } unless entry["dir"]
    @fs.walk(path).reject { |e| e["dir"] }.to_h { |e| [e["path"], e["size"]] }
  rescue FmrbFs::DeviceError
    {}
  end

  def dir?(path)
    parent = File.dirname(path)
    @fs.list(parent).any? { |e| e["name"] == File.basename(path) && e["dir"] }
  rescue FmrbFs::DeviceError
    false
  end

  def file?(path)
    @fs.list(File.dirname(path)).any? { |e| e["name"] == File.basename(path) && !e["dir"] }
  rescue FmrbFs::DeviceError
    false
  end

  def read_manifest
    JSON.parse(@fs.get(MANIFEST))
  rescue FmrbFs::DeviceError, JSON::ParserError
    {}
  end

  def blocks(size)
    [(size + BLOCK - 1) / BLOCK, 1].max * BLOCK
  end

  # When sending would leave less than the reserve free, delete the test
  # files this push does not need, the earliest put first (those the manifest
  # does not know count as the earliest).
  def make_room(files, on_board, manifest, reserve_kb)
    need = files.sum do |f|
      size = File.size(File.join(@flash, f))
      on_board["/#{f}"] == size ? 0 : blocks(size)
    end
    df = @fs.df("/app")
    unless df
      @log.call("(this firmware has no /fs/df: the free space is not checked)")
      return
    end
    reserve = reserve_kb * 1024
    short = need + reserve - df["free"]
    return if short <= 0
    wanted = files.map { |f| "/#{f}" }
    old = on_board.keys.reject { |p| p == MANIFEST || wanted.include?(p) }
                  .sort_by { |p| [manifest.dig(p, "at") || 0, p] }
    old.each do |p|
      break if short <= 0
      @fs.del(p)
      manifest.delete(p)
      short -= blocks(on_board[p])
      @log.call("  deleted #{p} (put there earlier; making room)")
    end
    df = @fs.df("/app")
    return if need + reserve <= df["free"]
    raise FmrbFs::DeviceError, "not enough room: #{need / 1024} KB to send, #{df['free'] / 1024} KB free, " \
                               "#{reserve_kb} KB to keep free (--reserve KB)"
  end

  def send_files(files, on_board)
    sent = 0
    bytes = 0
    made = {}
    files.each do |f|
      local = File.join(@flash, f)
      path = "/#{f}"
      next if on_board[path] == File.size(local)
      dir = File.dirname(path)
      unless made[dir]
        mkdir_p(dir)
        made[dir] = true
      end
      data = File.binread(local)
      @fs.put(path, data)
      @log.call("  #{path} (#{data.bytesize} bytes)")
      sent += 1
      bytes += data.bytesize
    end
    { sent: sent, bytes: bytes, same: files.size - sent }
  end

  def mkdir_p(dir)
    parts = dir.split("/").reject(&:empty?)
    parts.each_index { |i| @fs.mkdir("/" + parts[0..i].join("/")) }
  end
end

# Loaded by tools/fmrb_flash_keep.rb for the classes above; run only as a command.
if $PROGRAM_NAME == __FILE__
  require_relative "fmrb_rd_find"
  # --board KIND|fmruby-XXXXXX in place of HOST picks one of several boards
  # (fmrb_rd_find.rb).
  host = FmrbRdFind.host_from_argv!(ARGV, "usage: fmrb_rd_fs.rb HOST|--board KIND|fmruby-XXXXXX [ls|get|put|del|mkdir|pull|push|rmr|backup|restore|sync|wait|reboot|rescan|df|tests|extra|pair|unpair ...]")
  host = FmrbBoard.resolve(host) || abort("cannot resolve #{host}")
  fs = FmrbFs.new(host)
  if ARGV.empty?
    interactive(host, fs)
  else
    begin
      one_shot(fs, ARGV.shift, ARGV)
    rescue FmrbFs::DeviceError, FmrbRdToken::Denied, ArgumentError => e
      warn "error: #{e.message}"
      exit 1
    rescue SystemCallError, Net::OpenTimeout, Net::ReadTimeout, SocketError => e
      warn "error: cannot reach #{host}: #{e.message}"
      exit 1
    end
  end
end
