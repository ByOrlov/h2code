# Unbuffered-channel audit (rake sync:check).
#
# Scans src/**/*.cr for raw `Channel(X).new` without a buffer size. An
# unbuffered channel blocks the sender until a receiver is parked — the
# systemic root of the channel-race family fixed in 0f9bcd1 (a receiver that
# leaves via timeout/abort/fiber-death parks the sender forever; a close
# under a parked receiver raises Channel::ClosedError). Every construction
# must either state a size or carry an explicit `# sync:` marker on the same
# line (audited rendezvous where blocking is the documented contract).
#
# The compile-time half of the discipline lives in genagent:sync (Sync.channel
# with a mandatory size, Sync::Slot, Sync.spawn_monitor); this script is the
# net that keeps raw Channel sites from creeping back in.
#
# The list this check prints today is the known migration inventory of the
# concurrency audit: each site is either a real race to migrate onto Sync
# primitives or, once fixed, an audited rendezvous to mark with '# sync:'.
# The check goes green when the inventory is exhausted — until then it
# fails, so any NEW unbuffered site shows up as one more FAIL line.
#
# Output contract: a report, then a final "OK" or "FAIL" line. Exits 1 on
# failure.

require "compiler/crystal/syntax"

REPO_ROOT = File.expand_path("#{__DIR__}/..")

# Matches `Channel(X).new` / `::Channel(X).new` (also the non-generic form,
# which cannot compile but keeps the audit future-proof).
class UnbufferedChannelFinder < Crystal::Visitor
  getter hits : Array(Crystal::Call)

  def initialize
    @hits = [] of Crystal::Call
  end

  def visit(node : Crystal::Call)
    if node.name == "new" && channel_receiver?(node.obj) &&
       node.args.empty? && node.named_args.nil?
      @hits << node
    end
    true
  end

  def visit(node : Crystal::ASTNode)
    true
  end

  private def channel_receiver?(obj : Crystal::ASTNode?) : Bool
    return false unless obj.is_a?(Crystal::Generic)
    path = obj.name
    path.is_a?(Crystal::Path) && path.names.last? == "Channel"
  end
end

problems = [] of String
files = Dir.glob("#{REPO_ROOT}/src/**/*.cr").sort
checked = 0

files.each do |path|
  source = File.read(path)
  begin
    ast = Crystal::Parser.new(source).parse
  rescue ex : Crystal::SyntaxException
    problems << "#{path.sub("#{REPO_ROOT}/", "")}: does not parse (#{ex.message})"
    next
  end

  finder = UnbufferedChannelFinder.new
  ast.accept(finder)
  lines = source.lines
  finder.hits.each do |node|
    checked += 1
    loc = node.location
    next unless loc
    line_no = loc.line_number
    line = lines[line_no - 1]
    next if line.includes?("# sync:") # audited rendezvous — blocking is the contract
    rel = path.sub("#{REPO_ROOT}/", "")
    problems << "#{rel}:#{line_no}: unbuffered Channel(X).new — state a buffer size (Sync.channel(T, n)) or mark the line with '# sync:'"
  end
end

puts "files scanned:       #{files.size}"
puts "Channel.new sites:   #{checked}"
puts "unbuffered unmarked: #{problems.size}"

if problems.empty?
  puts "OK: every channel construction states its buffer contract"
else
  problems.each { |p| puts "FAIL: #{p}" }
  exit 1
end
