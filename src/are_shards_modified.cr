require "./shards_modified"
require "option_parser"

directory = Dir.current
remote = false
quiet = false

parser = OptionParser.new do |parser|
  parser.banner = <<-BANNER
    Usage: are_shards_modified [directory] [options]

    Reports which Crystal shards in lib/ are locally modified and differ
    from their locked remote versions. Without arguments, the current
    directory is checked.
    BANNER

  parser.on("-r", "--remote", "Also check the live remotes via git ls-remote (network)") { remote = true }
  parser.on("-q", "--quiet", "Print only the names of modified shards") { quiet = true }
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
  report = ShardsModified.check(directory, remote)
rescue ex : ShardsModified::Error
  STDERR.puts "error: #{ex.message}"
  exit 2
end

print ShardsModified.format(report, quiet: quiet, color: STDOUT.tty?)
exit report.modified.empty? ? 0 : 1
