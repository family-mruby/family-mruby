#!/usr/bin/env ruby
# Host tests for picking one of several Modern boards on the LAN
# (tools/fmrb_rd_find.rb): the selector, reading an mDNS answer, and the
# choice by kind or host name -- with the network replaced by fakes (the
# browse, /status and the name resolvers are stubbed). Nothing here touches
# the network or ~/.config/fmrb.
#
#   ruby tools/fmrb_rd_find_test.rb
#
# The MCP tools on top (board: on tab5_*) are covered end to end by
# tools/mcp/selftest_tab5.rb.
require "minitest/autorun"
require "json"
require "tmpdir"

ENV["FMRB_CONFIG_DIR"] = File.join(Dir.mktmpdir("fmrb-find-test"), "conf")
require_relative "fmrb_rd_find"

# A LAN of fake boards: ip => /status. browse lists [{host:, ip:}];
# names maps "fmruby-xxxxxx.local" => ip for the slow per-name lookup.
module FakeLan
  def self.install(boards:, browse: nil, names: {}, known: [])
    calls = Hash.new(0)
    FmrbRdFind.define_singleton_method(:browse) do |**|
      calls[:browse] += 1
      browse || boards.map { |ip, st| { host: st["host"], ip: ip } }
    end
    FmrbRdFind.define_singleton_method(:status) { |ip| calls[:status] += 1; boards[ip] }
    FmrbRdFind.define_singleton_method(:resolve_name) { |h| calls[:resolve] += 1; names[h] }
    FmrbRdFind.define_singleton_method(:known_hosts) { known }
    calls
  end

  def self.board(kind, host, ip)
    { "board" => kind, "host" => host, "ip" => ip, "mode" => "mjpeg" }
  end
end

class FmrbRdFindTest < Minitest::Test
  A = "192.0.2.10"
  B = "192.0.2.11"
  C = "192.0.2.12"

  def lan
    { A => FakeLan.board("tab5", "fmruby-aaaaaa", A),
      B => FakeLan.board("corep4x", "fmruby-bbbbbb", B) }
  end

  # --- the selector -----------------------------------------------------------

  def test_parse_kinds_and_hosts
    assert_nil FmrbRdFind.parse(nil)
    assert_nil FmrbRdFind.parse("  ")
    assert_equal({ kind: "corep4x" }, FmrbRdFind.parse("CoreP4X"))
    assert_equal({ host: "fmruby-abc123" }, FmrbRdFind.parse("fmruby-abc123"))
    assert_equal({ host: "fmruby-abc123" }, FmrbRdFind.parse("fmruby-ABC123.local"))
    assert_raises(FmrbRdFind::Error) { FmrbRdFind.parse("tab 5!") }
  end

  def test_each_selector_has_its_own_cache_key
    assert_equal "", FmrbRdFind.key(nil)
    assert_equal "kind:tab5", FmrbRdFind.key("tab5")
    assert_equal "host:fmruby-abc123", FmrbRdFind.key("fmruby-abc123.local")
    refute_equal FmrbRdFind.key("tab5"), FmrbRdFind.key("corep4x")
  end

  # --- reading an mDNS answer -------------------------------------------------

  def dns_name(n)
    n.split(".").map { |l| [l.bytesize].pack("C") + l }.join + "\x00"
  end

  def rr(owner, type, rdata)
    owner + [type, 0x8001, 120, rdata.bytesize].pack("nnNn") + rdata
  end

  # PTR -> instance, SRV -> host (as a compression pointer), A -> address:
  # what an ESP-IDF board sends for _http._tcp.local.
  def test_parse_answer_with_compression
    hdr = [0, 0x8400, 0, 3, 0, 0].pack("n6")
    ptr = rr(dns_name("_http._tcp.local"), 12, dns_name("Family mruby OS._http._tcp.local"))
    host_name = dns_name("fmruby-c0ffee.local")
    srv_owner = dns_name("Family mruby OS._http._tcp.local")
    srv = rr(srv_owner, 33, [0, 0, 80].pack("n3") + host_name)
    # The A record's owner points back at the host name inside the SRV rdata.
    host_off = hdr.bytesize + ptr.bytesize + srv_owner.bytesize + 10 + 6
    a = rr([0xC000 | host_off].pack("n"), 1, [192, 0, 2, 77].pack("C4"))
    msg = hdr + ptr + srv + a
    recs = FmrbRdFind.parse_records(msg)
    assert_includes recs, ["fmruby-c0ffee.local", 1, "192.0.2.77"]
    assert_equal [{ host: "fmruby-c0ffee", ip: "192.0.2.77" }], FmrbRdFind.boards_from(recs)
  end

  def test_shared_name_and_other_services_are_not_boards
    recs = [["fmruby.local", 1, "192.0.2.5"], ["printer.local", 1, "192.0.2.6"],
            ["x._http._tcp.local", 33, "fmruby-abcdef.local"]]
    assert_equal [{ host: "fmruby-abcdef", ip: nil }], FmrbRdFind.boards_from(recs)
  end

  def test_garbage_does_not_raise
    assert_equal [], FmrbRdFind.parse_records("\x00\x01".b)
    assert_equal [], FmrbRdFind.parse_records(([0, 0, 0, 5, 0, 0].pack("n6") + "\xC0\x0C").b)
  end

  # --- by kind ------------------------------------------------------------------

  def test_kind_picks_the_matching_board_and_lists_the_others
    FakeLan.install(boards: lan)
    r = FmrbRdFind.find("corep4x")
    assert_equal B, r[:ip]
    assert_equal "fmruby-bbbbbb", r[:host]
    assert_equal ["tab5 (fmruby-aaaaaa)"], r[:others]
  end

  def test_kind_shared_by_two_boards_is_an_error_naming_both
    boards = lan.merge(C => FakeLan.board("tab5", "fmruby-cccccc", C))
    FakeLan.install(boards: boards)
    e = assert_raises(FmrbRdFind::Error) { FmrbRdFind.find("tab5") }
    assert_match(/2 boards are a tab5/, e.message)
    assert_match(/fmruby-aaaaaa/, e.message)
    assert_match(/fmruby-cccccc/, e.message)
  end

  def test_kind_nobody_has_says_what_answered
    calls = FakeLan.install(boards: lan)
    e = assert_raises(FmrbRdFind::Error) { FmrbRdFind.find("naryav4") }
    assert_match(/no naryav4 answered/, e.message)
    assert_match(/corep4x \(fmruby-bbbbbb\)/, e.message)
    # The browse worked, so the slow per-name lookups were not made.
    assert_equal 0, calls[:resolve]
    assert_equal 2, calls[:browse]
  end

  def test_kind_without_multicast_falls_back_to_known_names
    calls = FakeLan.install(boards: lan, browse: [],
                            known: [{ host: "fmruby-bbbbbb", ip: nil }],
                            names: { "fmruby-bbbbbb.local" => B })
    r = FmrbRdFind.find("corep4x")
    assert_equal B, r[:ip]
    assert_operator calls[:resolve], :>=, 1
  end

  def test_stale_known_address_now_held_by_another_board
    # The token store says fmruby-bbbbbb was at A; A is the Tab5 now.
    FakeLan.install(boards: lan, browse: [], known: [{ host: "fmruby-bbbbbb", ip: A }])
    r = FmrbRdFind.find("tab5")
    assert_equal A, r[:ip]
    assert_equal "fmruby-aaaaaa", r[:host]
  end

  # --- by host name ---------------------------------------------------------------

  def test_host_from_a_known_address
    calls = FakeLan.install(boards: lan, known: [{ host: "fmruby-aaaaaa", ip: A }])
    r = FmrbRdFind.find("fmruby-aaaaaa.local")
    assert_equal A, r[:ip]
    assert_equal 0, calls[:browse]
  end

  def test_host_from_the_browse
    FakeLan.install(boards: lan)
    assert_equal B, FmrbRdFind.find("fmruby-bbbbbb")[:ip]
  end

  def test_host_whose_name_resolves_to_another_board_is_refused
    FakeLan.install(boards: lan, browse: [], names: { "fmruby-dddddd.local" => A })
    e = assert_raises(FmrbRdFind::Error) { FmrbRdFind.find("fmruby-dddddd") }
    assert_match(/says it is fmruby-aaaaaa/, e.message)
  end

  def test_host_nowhere
    FakeLan.install(boards: lan)
    e = assert_raises(FmrbRdFind::Error) { FmrbRdFind.find("fmruby-eeeeee") }
    assert_match(/cannot find fmruby-eeeeee/, e.message)
  end

  # --- the command line ------------------------------------------------------------

  def test_argv_without_board_is_the_host_as_before
    argv = ["192.0.2.1", "ls", "/app"]
    assert_equal "192.0.2.1", FmrbRdFind.host_from_argv!(argv, "usage")
    assert_equal %w[ls /app], argv
  end

  def test_argv_board_stands_for_the_host
    FakeLan.install(boards: lan)
    argv = ["--board", "corep4x", "ls", "/app"]
    _, err = capture_io { assert_equal B, FmrbRdFind.host_from_argv!(argv, "usage") }
    assert_equal %w[ls /app], argv
    assert_match(/corep4x/, err)
    argv = ["--board=fmruby-aaaaaa", "key", "--board"]
    capture_io { assert_equal A, FmrbRdFind.host_from_argv!(argv, "usage") }
    # Only the first word is the option; the rest of the line is left alone.
    assert_equal %w[key --board], argv
  end
end
