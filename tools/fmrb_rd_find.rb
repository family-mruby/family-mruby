# Which Modern board to talk to, when several share the network.
#
# Every board answers to the shared mDNS name fmruby.local, so with two or
# more on one LAN that name reaches whichever replies first. Each board also
# has a name of its own, fmruby-XXXXXX.local (the last three bytes of its
# WiFi MAC), and its /status says what it is: "board" (tab5, corep4x,
# naryav4, ...) and "host" (its fmruby-XXXXXX name).
#
# A selector is either of those:
#
#   "corep4x"                         a machine kind: the board on the LAN
#                                     whose /status "board" is that
#   "fmruby-XXXXXX" / "...local"      a host name: that board and no other
#
# The boards are found by asking mDNS for the _http._tcp service they
# advertise (a plain multicast query from Ruby: no avahi needed, and it works
# on WSL in mirrored networking), by the names this PC already knows (paired
# boards in ~/.config/fmrb/remote_tokens.json, ~/.config/fmrb/devices.json,
# and whatever the caller adds), and -- only when those find nothing -- by
# resolving the known names one by one. Every candidate is checked against
# its own /status before it counts.
#
# Shared by tools/fmrb_rd_*.rb (--board) and the MCP server's tab5_* tools
# (board:). Standard library only.
require "ipaddr"
require "json"
require "socket"
require_relative "fmrb_rd_token"

module FmrbRdFind
  SHARED = "fmruby.local"
  KINDS = %w[tab5 corep4x naryav4].freeze   # the Modern boards known today
  MDNS_ADDR = "224.0.0.251"
  MDNS_PORT = 5353
  SERVICE = "_http._tcp.local"

  # Not found, or more than one: the message lists what was seen.
  class Error < StandardError; end

  module_function

  # nil (no selector), { kind: "corep4x" } or { host: "fmruby-xxxxxx" }.
  def parse(sel)
    s = sel.to_s.strip.downcase
    return nil if s.empty?
    s = s.delete_suffix(".local")
    return { host: s } if s.start_with?("fmruby-") || s.include?(".")
    return { kind: s } if s =~ /\A[a-z0-9_]+\z/
    raise Error, "board: #{sel.inspect} is neither a machine kind (#{KINDS.join(', ')}) " \
                 "nor a host name (fmruby-XXXXXX)"
  end

  # The key a selector is cached under.
  def key(sel)
    p = parse(sel)
    return "" unless p
    p[:kind] ? "kind:#{p[:kind]}" : "host:#{p[:host]}"
  end

  # --- finding ----------------------------------------------------------------

  # Returns { ip:, host:, board:, status:, how:, others: [...] } for the one
  # board the selector names. hints: [{ host:, ip: }] the caller already knows
  # (a cache, a serial log). Raises Error when none or several match.
  def find(sel, hints: [])
    p = parse(sel) or raise Error, "no board selector given"
    p[:host] ? find_host(p[:host], hints) : find_kind(p[:kind], hints)
  end

  def find_host(host, hints)
    cands = (hints + known_hosts).select { |c| bare(c[:host]) == host && c[:ip] }
    cands.map { |c| c[:ip] }.uniq.each do |ip|
      st = status(ip)
      return hit(ip, st, "known address") if st && st["host"] == host
    end
    seen = survey(hints)
    b = seen.find { |s| s[:host] == host }
    return hit(b[:ip], b[:status], b[:how]) if b
    # Not in the browse (or no multicast here): the name itself. Slow on WSL
    # when nothing answers it, so last.
    ip = resolve_name("#{host}.local")
    if ip
      st = status(ip) or raise Error, "#{host}.local resolved to #{ip}, which does not answer /status"
      unless st["host"].nil? || st["host"] == host
        raise Error, "#{host}.local resolved to #{ip}, but the board there says it is #{st['host']}"
      end
      return hit(ip, st, "mDNS name")
    end
    raise Error, "cannot find #{host} on the network. #{seen_text(seen)}"
  end

  def find_kind(kind, hints)
    seen = survey(hints)
    match = seen.select { |s| s[:board] == kind }
    if match.empty?
      # Once more. When the browse worked, a board that missed it gets a
      # second chance; when it found nothing at all (no multicast route here),
      # the known names are looked up one by one instead -- slow on WSL, so
      # only then.
      browsed = seen.any? { |s| s[:how] == "mDNS browse" }
      seen = survey(hints, deep: !browsed)
      match = seen.select { |s| s[:board] == kind }
    end
    if match.size > 1
      raise Error, "#{match.size} boards are a #{kind}: #{match.map { |m| m[:host] }.join(', ')}. " \
                   "Pass one of those host names as the board instead."
    end
    if match.empty?
      raise Error, "no #{kind} answered. #{seen_text(seen)}"
    end
    m = match.first
    r = hit(m[:ip], m[:status], m[:how])
    r[:others] = (seen - match).map { |s| describe(s) }
    r
  end

  # Every board that answers: [{ host:, ip:, board:, status:, how: }], one per
  # board (by the host its /status gives). deep: also resolve the known names
  # that no address answered for (slow on WSL: one Windows lookup each).
  def survey(hints = [], deep: false)
    cands = browse.map { |c| c.merge(how: "mDNS browse") } +
            (hints + known_hosts).map { |c| c.merge(how: "known address") }
    found = probe_all(cands.select { |c| c[:ip] })
    if deep
      named = found.map { |f| f[:host] }
      names = cands.map { |c| bare(c[:host]) }.compact.uniq.reject { |h| h.empty? || named.include?(h) }
      names << bare(SHARED)
      looked = parallel(names) do |h|
        ip = resolve_name("#{h}.local")
        ip && { host: h, ip: ip, how: h == bare(SHARED) ? "shared name #{SHARED}" : "mDNS name" }
      end.compact
      found += probe_all(looked).reject { |f| found.any? { |g| g[:host] == f[:host] } }
    end
    found
  end

  # Ask each address for /status at once; keep one entry per board.
  def probe_all(cands)
    by_ip = cands.group_by { |c| c[:ip] }
    rows = parallel(by_ip.keys) do |ip|
      st = status(ip)
      next nil unless st.is_a?(Hash)
      want = by_ip[ip].map { |c| bare(c[:host]) }.compact
      host = st["host"] || want.first
      # A stored address another board now holds counts as that board, never
      # as the one the hint named.
      { host: host, ip: ip, board: st["board"], status: st, how: by_ip[ip].first[:how] }
    end.compact
    rows.uniq { |r| r[:host] || r[:ip] }
  end

  def hit(ip, st, how)
    { ip: ip, host: st && st["host"], board: st && st["board"], status: st, how: how }
  end

  def describe(s)
    "#{s[:board] || 'unknown'} (#{s[:host] || s[:ip]})"
  end

  def seen_text(seen)
    return "No board answered at all (is it on, and on this WiFi?)." if seen.empty?
    "Boards that answered: #{seen.map { |s| describe(s) }.join(', ')}."
  end

  # --- sources ------------------------------------------------------------------

  # Names this PC already knows, with the address each was last reached at:
  # paired boards (tools/fmrb_rd_token.rb) and the devices the apps
  # repository's tools keep (devices.json). Only names and addresses are read.
  def known_hosts
    list = FmrbRdToken.load["boards"].map { |name, e| { host: name, ip: e["ip"] } }
    begin
      doc = JSON.parse(File.read(File.join(FmrbRdToken.dir, "devices.json")))
      (doc["devices"] || {}).each_value do |d|
        next unless d.is_a?(Hash) && d["host"]
        list << { host: bare(d["host"]), ip: d["ip"] }
      end
    rescue StandardError
      nil
    end
    list
  end

  # The boards that answer an mDNS query for the _http._tcp service:
  # [{ host: "fmruby-xxxxxx", ip: }]. Empty when multicast cannot be used here
  # (FMRB_RD_NO_BROWSE=1 turns it off, for tests).
  def browse(timeout: 1.5)
    return [] if ENV["FMRB_RD_NO_BROWSE"] == "1"
    sock = mdns_socket or return []
    answers = []
    query = [0, 0, 1, 0, 0, 0].pack("n6") + qname(SERVICE) + [12, 1].pack("nn")
    begin
      sock.send(query, 0, MDNS_ADDR, MDNS_PORT)
      deadline = Time.now + timeout
      while (left = deadline - Time.now) > 0
        break unless IO.select([sock], nil, nil, left)
        data, = sock.recvfrom(9000)
        answers.concat(parse_records(data))
      end
    rescue StandardError
      nil
    ensure
      sock.close rescue nil
    end
    boards_from(answers)
  end

  # Port 5353 so multicast answers reach us (shared with any other responder
  # on this box); a private port otherwise, which still gets the unicast
  # answers a "legacy" query is owed.
  def mdns_socket
    s = UDPSocket.new
    s.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEADDR, true)
    s.setsockopt(Socket::SOL_SOCKET, Socket::SO_REUSEPORT, true) rescue nil
    begin
      s.bind("0.0.0.0", MDNS_PORT)
      mreq = IPAddr.new(MDNS_ADDR).hton + IPAddr.new("0.0.0.0").hton
      s.setsockopt(Socket::IPPROTO_IP, Socket::IP_ADD_MEMBERSHIP, mreq)
    rescue StandardError
      s.close rescue nil
      s = UDPSocket.new
      s.bind("0.0.0.0", 0)
    end
    s.setsockopt(Socket::IPPROTO_IP, Socket::IP_MULTICAST_TTL, 255) rescue nil
    s
  rescue StandardError
    nil
  end

  def qname(name)
    name.split(".").map { |l| [l.bytesize].pack("C") + l }.join + "\x00"
  end

  # [[name, type, value]] for every record of a DNS message (answers and
  # additionals). value: the target name for PTR/SRV, the address for A.
  def parse_records(msg)
    msg = msg.b
    _, _, qd, an, ns, ar = msg.unpack("n6")
    pos = 12
    qd.times do
      _, pos = read_name(msg, pos)
      pos += 4
    end
    out = []
    (an + ns + ar).times do
      name, pos = read_name(msg, pos)
      type, _cls, _ttl, len = msg[pos, 10].unpack("nnNn")
      rdata = pos + 10
      value = case type
              when 1 then msg[rdata, 4].bytes.join(".") if len == 4
              when 12 then read_name(msg, rdata)[0]
              when 33 then read_name(msg, rdata + 6)[0]
              end
      out << [name.downcase, type, value] if value
      pos = rdata + len
    end
    out
  rescue StandardError
    out || []
  end

  def read_name(msg, pos)
    labels = []
    jumped = nil
    hops = 0
    loop do
      len = msg.getbyte(pos) or raise ArgumentError, "truncated name"
      if len & 0xC0 == 0xC0
        jumped ||= pos + 2
        pos = ((len & 0x3F) << 8) | msg.getbyte(pos + 1)
        raise ArgumentError, "name loop" if (hops += 1) > 32
      elsif len.zero?
        pos += 1
        break
      else
        labels << msg[pos + 1, len].force_encoding("UTF-8")
        pos += 1 + len
      end
    end
    [labels.join("."), jumped || pos]
  end

  # The fmruby-XXXXXX hosts among the records, with an address when one came.
  def boards_from(records)
    addr = {}
    records.each { |name, type, v| addr[name] ||= v if type == 1 }
    hosts = records.filter_map do |name, type, v|
      case type
      when 1 then name
      when 33 then v.downcase
      end
    end
    hosts.map { |h| bare(h) }.uniq.select { |h| h.start_with?("fmruby-") }
         .map { |h| { host: h, ip: addr["#{h}.local"] } }
  end

  # mDNS has no single spelling. WSL borrows the Windows resolver; a native
  # Linux box usually has avahi behind getent. Returns [name, argv] pairs.
  def resolvers(host)
    list = []
    if wsl?
      list << ["powershell mDNS", ["powershell.exe", "-NoProfile", "-Command",
                                   "(Resolve-DnsName #{host} -ErrorAction SilentlyContinue | " \
                                   "Where-Object Type -eq 'A').IPAddress"]]
    end
    list << ["getent", ["getent", "hosts", host]]
    list << ["avahi", ["avahi-resolve", "-4", "-n", host]]
    list
  end

  def wsl?
    return true if ENV["WSL_DISTRO_NAME"]
    File.exist?("/proc/sys/fs/binfmt_misc/WSLInterop")
  end

  # The first address any resolver gives for a name, or nil.
  def resolve_name(host)
    resolvers(host).each do |_, cmd|
      out = begin
        IO.popen(cmd, err: File::NULL, &:read)
      rescue SystemCallError
        next
      end
      ip = out.to_s[/\b(?:\d{1,3}\.){3}\d{1,3}\b/]
      return ip if ip
    end
    nil
  end

  # /status of an address, or nil. Short timeouts: a stored address that
  # nothing holds any more should cost seconds, not tens of them.
  def status(ip)
    require "net/http"
    res = Net::HTTP.start(ip, 80, open_timeout: 2, read_timeout: 3) do |h|
      h.get("/status")
    end
    doc = res.code == "200" ? JSON.parse(res.body) : nil
    doc.is_a?(Hash) ? doc : nil
  rescue StandardError
    nil
  end

  def bare(name)
    name.to_s.downcase.delete_suffix(".local")
  end

  def parallel(items, &blk)
    items.map { |i| Thread.new { blk.call(i) rescue nil } }.map(&:value)
  end

  # --- command line -------------------------------------------------------------

  # For the fmrb_rd_*.rb tools: "--board SEL" (or --board=SEL) in the HOST's
  # place picks the board; otherwise the first word is the HOST, as before.
  # Only the first word is looked at, so the rest of the line (file names,
  # input commands) is never taken for the option. Returns the address (or
  # the HOST as given). Aborts with the reason when no one board matches.
  def host_from_argv!(argv, usage)
    first = argv.first.to_s
    return(argv.shift or abort(usage)) unless first == "--board" || first.start_with?("--board=")
    a = argv.shift
    sel = a.include?("=") ? a.split("=", 2)[1] : argv.shift
    abort usage if sel.to_s.empty?
    begin
      r = find(sel)
    rescue Error => e
      abort "error: #{e.message}"
    end
    warn "#{sel}: #{r[:board] || 'board'} #{r[:host]} at #{r[:ip]}"
    r[:ip]
  end
end
