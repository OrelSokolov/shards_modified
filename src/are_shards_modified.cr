require "./shards_modified"
require "option_parser"

directory = Dir.current
remote = false
quiet = false
depth = ShardsModified::DEFAULT_DEPTH

parser = OptionParser.new do |parser|
  parser.banner = <<-BANNER
    Usage: are_shards_modified [directory] [options]

    Reports which Crystal shards in lib/ are locally modified and differ
    from their locked remote versions. The directory is searched for
    Crystal projects (shard.lock or lib/.shards.info), by default up to
    5 levels deep; without arguments the current directory is searched.
    BANNER

  parser.on("-r", "--remote", "Also check the live remotes via git ls-remote (network)") { remote = true }
  parser.on("-q", "--quiet", "Print only the names of modified shards") { quiet = true }
  parser.on("-d DEPTH", "--deep DEPTH", "Search DEPTH levels below the directory (default: 5, 0 = only the directory itself)") do |value|
    levels = value.to_i?
    unless levels && levels >= 0
      STDERR.puts "error: --deep expects a non-negative integer, got: #{value}"
      exit 2
    end
    depth = levels
  end
  parser.on("-h", "--help", "Show this help") { puts parser; exit 0 }
  parser.on("-v", "--version", "Print the version") { puts ShardsModified::VERSION; exit 0 }
  parser.unknown_args do |args|
    if args.size > 1
      STDERR.puts "error: unexpected argument: #{args[1]}"
      exit 2
    end
    directory = args.first unless args.empty?
  end
end

begin
  parser.parse
rescue ex : OptionParser::InvalidOption
  STDERR.puts "error: #{ex.message}"
  STDERR.puts parser
  exit 2
end

unless ShardsModified.git_available?
  STDERR.puts "error: git is required but not found in PATH"
  exit 2
end

begin
  scan = ShardsModified.scan(directory, remote: remote, depth: depth)
rescue ex : ShardsModified::Error
  STDERR.puts "error: #{ex.message}"
  exit 2
end

# In quiet mode stdout carries names only; errors go to stderr.
if quiet
  scan.errors.each do |dir, message|
    STDERR.puts "error: #{dir}: #{message}"
  end
end

print ShardsModified.format(scan, quiet: quiet, color: STDOUT.tty?)
exit scan.modified.empty? ? (scan.errors.empty? ? 0 : 2) : 1
