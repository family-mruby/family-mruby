#!/usr/bin/env ruby
# frozen_string_literal: true
#
# Looks for the Japanese wording that doc/agent_workflow.md chapter 10 rules
# out: loanwords forced into Japanese, and emphasis that adds no fact.
#
#   ruby tools/wording_check.rb [REPO]            lines added since the upstream
#                                                 branch, uncommitted ones and
#                                                 new files too
#   ruby tools/wording_check.rb [REPO] --all [PATH...]   every tracked line
#
# Exit 1 when something is found. A line that has to name the word itself (a
# rule, a quotation) carries "wording:ok".

require "open3"

TEXT = %w[.md .html .rb .rbs .rake .toml .js .mjs .ts .c .h .yml .yaml .txt].freeze
SKIP = %r{\A(vendor|node_modules)/|(\A|/)doc/archive/|\Adoc/agent_workflow\.md\z|\Atools/wording_check\.rb\z}

# A kind of build is a name and stays: ブラウザ版, ネイティブ版, 日本語版, "Linux 版".
RULES = [
  [/(?:[のいた(（\d]|同じ|別|前|旧|新|各|全|両|次|現行|最新) ?版(?![画権])|(?:\A|(?<![A-Za-z])\s|[、。|・「])版(?=[はがをにのでと番数])|版(?:番号|数)/, "バージョン"],
  [/機体/, "端末"],
  [/(?<!ハン)窓(?!口|関数)/, "Window"],
  [/(?<![約結拘収])束(?![縛ね])/, "バンドル"],
  [/呼び返し/, "コールバック"],
  [/確かめ/, "確認"],
  [/無線の部品/, "無線チップ (C6)"],
  [/(?:呼ぶ|呼び出しの|受ける|答える|送る|公開の|オブジェクトの)口(?![頭座調])/, "queryable・トピック・メソッドなど元の語"],
  [/だけです|だけでよい|だけで(?:いい|OK)|だけでいい/, "強調に読める。何が起きるかを書く (範囲を示すなら wording:ok)"],
  [/もちろん|なんと|驚くほど|圧倒的|完璧|迷ったら/, "強調・呼びかけを外し、事実を書く"]
].freeze

def git(repo, *args)
  out, st = Open3.capture2("git", "-C", repo, "-c", "core.quotepath=off", *args)
  abort "wording_check: git #{args.first} failed in #{repo}" unless st.success?
  out.force_encoding("UTF-8").scrub
end

def target?(path) = TEXT.include?(File.extname(path)) && !path.match?(SKIP)

def whole(repo, paths)
  paths.select { |p| target?(p) && File.file?(File.join(repo, p)) }.flat_map do |p|
    File.read(File.join(repo, p), encoding: "UTF-8").scrub.lines.each_with_index.map { |l, i| [p, i + 1, l] }
  end
end

def added(repo)
  base = %w[@{upstream} origin/develop origin/main].find do |b|
    system("git", "-C", repo, "rev-parse", "-q", "--verify", b, out: File::NULL, err: File::NULL)
  end or abort "wording_check: no upstream branch in #{repo}: use --all"
  path = nil
  at = 0
  rows = []
  git(repo, "diff", "-U0", "--no-ext-diff", "--ignore-submodules", git(repo, "merge-base", base, "HEAD").strip).each_line do |l|
    case l
    when %r{\A\+\+\+ (?:b/(.*)|/dev/null)} then path = Regexp.last_match(1)&.chomp
    when /\A@@ -\S+ \+(\d+)/ then at = Regexp.last_match(1).to_i
    when /\A\+/
      rows << [path, at, l[1..]] if path && target?(path)
      at += 1
    end
  end
  rows + whole(repo, git(repo, "ls-files", "--others", "--exclude-standard").lines(chomp: true))
end

if $PROGRAM_NAME == __FILE__
  args = ARGV.dup
  all = args.index("--all")
  paths = all ? args.slice!(all..)[1..] : []
  repo = args.shift || "."
  rows = all ? whole(repo, git(repo, "ls-files", "--", *paths).lines(chomp: true)) : added(repo)
  found = 0
  rows.each do |path, line, text|
    next if text.include?("wording:ok")
    RULES.each do |re, use|
      m = re.match(text) or next
      found += 1
      puts "#{path}:#{line}: #{m[0].strip} -> #{use}\n    #{text.strip[0, 120]}"
    end
  end
  puts "wording_check: #{rows.size} lines, #{found} found"
  exit 1 if found.positive?
end
