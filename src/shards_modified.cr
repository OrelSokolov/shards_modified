require "yaml"
require "digest/sha1"

# Detects locally modified Crystal shards: dependencies in lib/ whose
# working trees differ from the pristine remote versions recorded in
# shard.lock — the "someone patched a shard in lib/ and everybody
# forgot" check.
#
# Modern shards (0.18+) installs git dependencies as .git-less trees
# copied from bare repositories kept in ~/.cache/shards/<host>/<owner>/
# <repo>.git. The pristine tree is read straight from that cache with
# `git ls-tree` and compared with lib/<name> file by file, using git
# blob hashes computed locally — offline and read-only. Older layouts
# where lib/<name> is a full git clone are verified through git status
# and HEAD-vs-locked-revision comparison instead.
#
# `scan` walks a directory tree (by default five levels deep), checks
# every Crystal project it finds and aggregates the reports.
module ShardsModified
  VERSION = {{ env("SHARD_VERSION") || "0.1.0" }}

  class Error < Exception
  end

  # ------------------------------------------------------------------
  # Lock data
  # ------------------------------------------------------------------

  # A git dependency as recorded in shard.lock / lib/.shards.info.
  struct Dependency
    getter name : String
    getter git : String
    getter version : String

    def initialize(@name : String, @git : String, @version : String)
    end

    # Commit sha of a commit-pinned entry ("1.8.0+git.commit.<sha>");
    # nil for plain tag versions.
    def pinned_commit : String?
      match = version.match(/\+git\.commit\.([0-9a-f]{7,40})/)
      match ? match[1] : nil
    end
  end

  # ------------------------------------------------------------------
  # Results
  # ------------------------------------------------------------------

  enum Status
    Clean      # verified: identical to the locked remote version
    Modified   # verified: differs from the locked remote version
    NoCache    # shards cache repository missing — cannot verify
    NoRevision # locked version not found in the cache — cannot verify
    Missing    # locked dependency absent from lib/
    PathDep    # lib/<name> is a symlink (path dependency) — skipped
    Extra      # directory in lib/ that shard.lock knows nothing about
  end

  enum Change
    Modified
    Added
    Removed

    def label : String
      case self
      in Modified then "modified"
      in Added    then "added"
      in Removed  then "removed"
      end
    end
  end

  struct FileChange
    getter change : Change
    getter path : String
    getter note : String?

    def initialize(@change : Change, @path : String, @note : String? = nil)
    end

    def label : String
      change.label
    end
  end

  struct ShardCheck
    getter name : String
    getter version : String?
    getter status : Status
    getter changes : Array(FileChange)
    getter revision : String? # locked commit, when resolved
    getter head : String?     # actual HEAD (git-clone layouts)
    getter note : String?
    getter remote_note : String?

    def initialize(@name : String, @status : Status, @version : String? = nil,
                   @changes : Array(FileChange) = [] of FileChange,
                   @revision : String? = nil, @head : String? = nil,
                   @note : String? = nil, @remote_note : String? = nil)
    end

    def modified? : Bool
      status == Status::Modified
    end
  end

  struct Report
    getter project_dir : String
    getter lock_path : String?
    getter checks : Array(ShardCheck)

    def initialize(@project_dir : String, @lock_path : String?, @checks : Array(ShardCheck))
    end

    def modified : Array(ShardCheck)
      checks.select(&.modified?)
    end
  end

  # ------------------------------------------------------------------
  # Recursive scan
  # ------------------------------------------------------------------

  # How many levels below the given directory `scan` looks for projects
  # unless told otherwise.
  DEFAULT_DEPTH = 5

  # One recursive run over a directory tree: a report per project found,
  # plus the projects that could not be checked and the reason why.
  struct Scan
    getter root : String
    getter depth : Int32
    getter reports : Array(Report)
    getter errors : Array({String, String}) # {project dir, message}

    def initialize(@root : String, @depth : Int32,
                   @reports : Array(Report), @errors : Array({String, String}))
    end

    # All modified shards across all reports.
    def modified : Array(ShardCheck)
      reports.flat_map(&.modified)
    end
  end

  # ------------------------------------------------------------------
  # Shards cache
  # ------------------------------------------------------------------

  @@cache_root : String? = nil

  # Override the shards cache root (specs point this at their fixtures).
  def self.cache_root=(path : String?)
    @@cache_root = path
  end

  def self.shards_cache : String
    if root = @@cache_root
      root
    else
      base = ENV["XDG_CACHE_HOME"]? || File.join(home_dir, ".cache")
      File.join(base, "shards")
    end
  end

  private def self.home_dir : String
    ENV["HOME"]? || ENV["USERPROFILE"]? || "."
  end

  # Map a git URL onto the bare repository path shards keeps in its
  # cache: https://github.com/owner/repo.git and
  # git@github.com:owner/repo.git both become
  # ~/.cache/shards/github.com/owner/repo.git.
  def self.cache_repo_for(git_url : String) : String?
    url = git_url.strip.split('?').first
    if match = url.match(/\Agit@([^:\/]+):(.+)\z/)
      host = match[1]
      path = match[2]
    else
      url = url.sub(/\A[a-z][a-z0-9+.\-]*:\/\//i, "")
      parts = url.split('/', remove_empty: true)
      return nil if parts.size < 2
      host = parts.shift
      path = parts.join('/')
    end
    host = host.sub(/\Agit@/, "")
    path = path.chomp('/')
    return nil if host.empty? || path.empty?
    # split the repo path so File.join produces the native separator on Windows
    File.join([shards_cache, host] + path.split('/'))
  end

  # ------------------------------------------------------------------
  # Git plumbing
  # ------------------------------------------------------------------

  def self.git_available? : Bool
    !run_git(".", "--version").nil?
  end

  private def self.run_git(dir : String, *args : String) : String?
    run_git(dir, args.to_a)
  end

  private def self.run_git(dir : String, args : Array(String)) : String?
    output = IO::Memory.new
    status = Process.run("git", args: args, chdir: dir, output: output)
    status.success? ? output.to_s.strip : nil
  end

  # Memoized across the projects of a scan: many projects lock the same
  # shard at the same version, so its commit and pristine tree are
  # resolved and read from the cache once instead of once per project.
  # Only hits are cached - a miss may still be repaired by a fetch.
  @@revisions = {} of {String, String} => String              # {repo, version} -> commit
  @@trees = {} of {String, String} => Hash(String, TreeEntry) # {repo, commit} -> tree

  # Resolve the locked version to a commit sha inside a git repository
  # (the shards cache, or a full clone). nil when not resolvable.
  def self.resolve_revision(repo_dir : String, dep : Dependency) : String?
    return nil unless Dir.exists?(repo_dir)
    key = {repo_dir, dep.version}
    @@revisions[key]? || begin
      sha = lookup_revision(repo_dir, dep)
      @@revisions[key] = sha if sha
      sha
    end
  end

  private def self.lookup_revision(repo_dir : String, dep : Dependency) : String?
    if commit = dep.pinned_commit
      run_git(repo_dir, "cat-file", "-e", "#{commit}^{commit}") ? commit : nil
    else
      {"v#{dep.version}", dep.version}.each do |tag|
        if sha = run_git(repo_dir, "rev-parse", "--verify", "--quiet", "#{tag}^{commit}")
          return sha
        end
      end
      nil
    end
  end

  # One blob of the pristine tree.
  struct TreeEntry
    getter mode : String # git file mode: 100644, 100755, 120000, ...
    getter sha : String  # blob sha

    def initialize(@mode : String, @sha : String)
    end

    def executable? : Bool
      @mode == "100755"
    end
  end

  # `git ls-tree -r -z <revision>` of a cache repository: path -> entry.
  # A commit's tree is immutable, so the memo never goes stale.
  # Submodule entries are skipped (not plain tree blobs). -z separates
  # records with NUL and prints paths raw — without it git quotes
  # non-ASCII names (core.quotepath) as "a/\320\241..." octal escapes,
  # which then never match the raw names walk_tree reads from disk
  # and show up as a phantom removed+added pair.
  def self.cache_tree(repo_dir : String, revision : String) : Hash(String, TreeEntry)?
    key = {repo_dir, revision}
    @@trees[key]? || begin
      tree = read_tree(repo_dir, revision)
      @@trees[key] = tree if tree
      tree
    end
  end

  private def self.read_tree(repo_dir : String, revision : String) : Hash(String, TreeEntry)?
    output = run_git(repo_dir, "ls-tree", "-r", "-z", revision)
    return nil unless output
    tree = {} of String => TreeEntry
    output.split('\0').each do |record|
      next if record.empty?
      # "<mode> <type> <sha>\t<path>"
      next unless match = record.match(/\A(\d{6}) (?:blob|commit) ([0-9a-f]{40})\t(.+)\z/m)
      next if match[1] == "160000" # submodule
      tree[match[3]] = TreeEntry.new(match[1], match[2])
    end
    tree
  end

  # One local file of the installed shard tree.
  struct LocalEntry
    getter sha : String?
    getter executable : Bool
    getter symlink : Bool

    def initialize(@sha : String?, @executable : Bool, @symlink : Bool)
    end
  end

  # Walk an installed shard tree: path relative to the shard root ->
  # entry. .git directories are skipped; everything else (symlinks
  # included, hashed by their target) is compared.
  def self.local_tree(shard_dir : String) : Hash(String, LocalEntry)
    entries = {} of String => LocalEntry
    walk_tree(shard_dir, "", entries) if Dir.exists?(shard_dir)
    entries
  end

  private def self.walk_tree(dir : String, rel : String,
                             entries : Hash(String, LocalEntry)) : Nil
    Dir.each_child(dir) do |name|
      next if name == ".git"
      path = File.join(dir, name)
      child_rel = rel.empty? ? name : "#{rel}/#{name}"
      if File.symlink?(path)
        entries[child_rel] = LocalEntry.new(blob_sha(path), false, true)
      elsif Dir.exists?(path)
        walk_tree(path, child_rel, entries)
      else
        entries[child_rel] = LocalEntry.new(blob_sha(path), executable?(path), false)
      end
    end
  end

  # git blob sha of a file (or of a symlink's target string), computed
  # locally exactly the way `git hash-object` does.
  def self.blob_sha(path : String) : String?
    content =
      if File.symlink?(path)
        File.readlink(path).to_slice
      else
        File.open(path, "rb") { |file| file.getb_to_end }
      end
    blob_sha(content)
  rescue File::Error
    nil
  end

  def self.blob_sha(content : Bytes) : String
    digest = Digest::SHA1.new
    digest.update("blob #{content.size}\0")
    digest.update(content)
    digest.hexfinal
  end

  {% if flag?(:unix) %}
    private def self.executable?(path : String) : Bool
      (File.info(path).permissions.value & 0o111) != 0
    rescue File::Error
      false
    end
  {% else %}
    private def self.executable?(path : String) : Bool
      false
    end
  {% end %}

  # ------------------------------------------------------------------
  # Comparison
  # ------------------------------------------------------------------

  # Compare an installed tree against the pristine one.
  def self.diff_trees(tree : Hash(String, TreeEntry),
                      local : Hash(String, LocalEntry)) : Array(FileChange)
    # shards creates a "lib" symlink inside every installed dependency;
    # pristine trees never carry it, so it must not count as an addition
    # (when the pristine tree does have one, it is compared normally).
    if (lib_entry = local["lib"]?) && lib_entry.symlink && !tree.has_key?("lib")
      local = local.dup
      local.delete("lib")
    end

    changes = [] of FileChange
    local.each do |path, entry|
      pristine = tree[path]?
      if pristine.nil?
        changes << FileChange.new(Change::Added, path)
      elsif entry.sha != pristine.sha
        changes << FileChange.new(Change::Modified, path)
      elsif executable_bit_changed?(pristine, entry)
        changes << FileChange.new(Change::Modified, path, "mode")
      end
    end
    tree.each do |path, _|
      changes << FileChange.new(Change::Removed, path) unless local.has_key?(path)
    end
    changes.sort_by(&.path)
  end

  private def self.executable_bit_changed?(pristine : TreeEntry, local : LocalEntry) : Bool
    {% if flag?(:unix) %}
      pristine.executable? != local.executable
    {% else %}
      false
    {% end %}
  end

  # `git status --porcelain` lines -> file changes.
  def self.parse_status(output : String?) : Array(FileChange)
    changes = [] of FileChange
    return changes unless output
    output.each_line do |line|
      next unless line.size > 3
      code = line[0, 2]
      path = line[3..].strip
      if path.size >= 2 && path.starts_with?('"') && path.ends_with?('"')
        path = unescape_git_path(path[1...-1])
      end
      change =
        if code.starts_with?('?') || code.starts_with?('A')
          Change::Added
        elsif code.includes?('D')
          Change::Removed
        else
          Change::Modified
        end
      changes << FileChange.new(change, path)
    end
    changes
  end

  # Unescape the body of a git-quoted path (the core.quotepath=on
  # format `git status --porcelain` prints for non-ASCII names):
  # \NNN octal byte sequences, \\ and \". ls-tree is read with -z, so
  # only porcelain lines carry quoting.
  private def self.unescape_git_path(quoted : String) : String
    return quoted unless quoted.includes?('\\')
    src = quoted.to_slice
    bytes = [] of UInt8
    i = 0
    while i < src.size
      byte = src[i]
      if byte == 92 && i + 3 < src.size &&
         (48 <= src[i + 1] <= 55) && (48 <= src[i + 2] <= 55) && (48 <= src[i + 3] <= 55)
        octal = (src[i + 1] - 48) * 64 + (src[i + 2] - 48) * 8 + (src[i + 3] - 48)
        bytes << octal.to_u8
        i += 4
      elsif byte == 92 && i + 1 < src.size
        bytes << src[i + 1]
        i += 2
      else
        bytes << byte
        i += 1
      end
    end
    String.new(bytes.to_unsafe, bytes.size)
  end

  # ------------------------------------------------------------------
  # Remote check (--remote): one `git ls-remote` call per shard
  # ------------------------------------------------------------------

  private def self.remote_refs(git_url : String) : Hash(String, String)?
    output = run_git(".", "ls-remote", git_url, "refs/tags/*", "HEAD")
    return nil unless output
    refs = {} of String => String
    output.each_line do |line|
      next unless match = line.match(/\A([0-9a-f]{40})\t(\S+)\z/)
      next if match[2].ends_with?("^{}")
      refs[match[2]] = match[1]
    end
    refs
  end

  private def self.remote_note(dep : Dependency, revision : String?) : String?
    refs = remote_refs(dep.git)
    return "remote unreachable" unless refs

    if commit = dep.pinned_commit
      if head = refs["HEAD"]?
        return "remote HEAD is #{short_sha(head)}, pin is #{short_sha(commit)}" if head != commit
      end
    else
      tag_sha = refs["refs/tags/v#{dep.version}"]? || refs["refs/tags/#{dep.version}"]?
      if tag_sha && revision && tag_sha != revision
        return "remote tag moved: #{short_sha(tag_sha)} (locked #{short_sha(revision)})"
      end
      if latest = newest_remote_version(refs)
        locked = version_tuple(dep.version)
        newest = version_tuple(latest)
        if locked && newest && (newest <=> locked) > 0
          return "newer version on remote: #{latest} (locked #{dep.version})"
        end
      end
    end
    nil
  end

  # Highest numeric dotted version among the tags of a remote.
  private def self.newest_remote_version(refs : Hash(String, String)) : String?
    best_version : String? = nil
    best_tuple : Array(Int32)? = nil
    refs.each_key do |ref|
      next unless ref.starts_with?("refs/tags/")
      version = ref["refs/tags/".size..].sub(/\Av/, "")
      next unless version =~ /\A\d+(\.\d+)*\z/
      tuple = version_tuple(version)
      next unless tuple
      if best_tuple.nil? || (tuple <=> best_tuple) > 0
        best_version = version
        best_tuple = tuple
      end
    end
    best_version
  end

  private def self.version_tuple(version : String) : Array(Int32)?
    parts = version.split('.')
    return nil unless parts.all? { |part| part =~ /\A\d+\z/ }
    parts.map(&.to_i)
  end

  private def self.short_sha(sha : String) : String
    sha[0, 7]
  end

  # ------------------------------------------------------------------
  # Entry point
  # ------------------------------------------------------------------

  # Check every Crystal project under `root`, down to `depth` levels
  # below it (the root itself is level 0). Projects that cannot be
  # checked are collected in `Scan#errors` instead of aborting the run.
  def self.scan(root : String, remote : Bool = false, depth : Int32 = DEFAULT_DEPTH) : Scan
    dir = File.expand_path(root)
    raise Error.new("#{root}: not a directory") unless Dir.exists?(dir)

    projects = find_projects(dir, depth)
    if projects.empty?
      levels = depth > 0 ? "up to #{depth} level#{depth == 1 ? "" : "s"} deep" : "depth 0"
      raise Error.new("no Crystal projects (shard.lock or lib/.shards.info) found under #{dir} - searched #{levels}")
    end

    reports = [] of Report
    errors = [] of {String, String}
    projects.each do |project|
      begin
        reports << check(project, remote)
      rescue ex : Error
        errors << {project, ex.message.to_s}
      end
    end
    Scan.new(dir, depth, reports, errors)
  end

  # Directories that hold installed dependencies rather than the user's
  # own projects: shards' lib/ and the install directories of the package
  # managers commonly found next to Crystal code. Walking them is pure
  # overhead - node_modules/ alone can hold tens of thousands of entries.
  SKIP_DIRS = {"lib", "node_modules", "bower_components", "vendor", "deps", "Pods"}

  # Every Crystal project (a directory holding shard.lock or
  # lib/.shards.info) under `root`, itself included, down to `depth`
  # levels below it. Hidden directories, symlinks and SKIP_DIRS are
  # not searched. The result is in depth-first order with the children
  # of every directory sorted.
  def self.find_projects(root : String, depth : Int32 = DEFAULT_DEPTH) : Array(String)
    projects = [] of String
    collect_projects(File.expand_path(root), depth, projects)
    projects
  end

  private def self.collect_projects(dir : String, depth : Int32,
                                    projects : Array(String)) : Nil
    projects << dir if project?(dir)
    return if depth <= 0

    Dir.children(dir).sort.each do |name|
      next if name.starts_with?('.') || SKIP_DIRS.includes?(name)
      # one lstat per entry: symlinks are never followed, so the type
      # of the link itself is what matters (not what it points at)
      path = File.join(dir, name)
      info = File.info?(path, follow_symlinks: false)
      next unless info && info.type.directory?
      collect_projects(path, depth - 1, projects)
    end
  rescue File::Error
    # unreadable directory - skip it, keep scanning the rest
  end

  private def self.project?(dir : String) : Bool
    File.exists?(File.join(dir, "shard.lock")) ||
      File.exists?(File.join(dir, "lib", ".shards.info"))
  end

  def self.check(project_dir : String, remote : Bool = false) : Report
    dir = File.expand_path(project_dir)
    raise Error.new("#{project_dir}: not a directory") unless Dir.exists?(dir)

    deps, lock_path = read_lock(dir) || raise Error.new(
      "no shard.lock or lib/.shards.info in #{dir} - is it a Crystal project? (run shards install)")

    lib_dir = File.join(dir, "lib")
    checks =
      if Dir.exists?(lib_dir)
        deps.map { |dep| check_shard(dir, dep, remote) }.tap do |list|
          # Extra directories in lib/ the lock knows nothing about.
          known = deps.map(&.name)
          Dir.children(lib_dir).sort.each do |name|
            next if name == ".shards.info" || known.includes?(name)
            list << check_extra(File.join(lib_dir, name), name)
          end
        end
      else
        deps.map { |dep| ShardCheck.new(dep.name, Status::Missing, version: dep.version) }
      end

    Report.new(dir, lock_path, checks)
  end

  private def self.check_shard(project_dir : String, dep : Dependency,
                               remote : Bool) : ShardCheck
    shard_dir = File.join(project_dir, "lib", dep.name)

    unless File.exists?(shard_dir)
      return ShardCheck.new(dep.name, Status::Missing, version: dep.version)
    end
    if File.symlink?(shard_dir)
      return ShardCheck.new(dep.name, Status::PathDep, version: dep.version)
    end

    cache = cache_repo_for(dep.git)
    revision = cache ? resolve_revision(cache, dep) : nil

    if Dir.exists?(File.join(shard_dir, ".git"))
      # A full git clone (older shards layouts): let git compare.
      head = run_git(shard_dir, "rev-parse", "HEAD")
      changes = parse_status(run_git(shard_dir, "status", "--porcelain"))
      revision = resolve_revision(shard_dir, dep) if revision.nil?

      status = Status::Clean
      note = nil
      if changes.empty?
        if revision && head && revision != head
          status = Status::Modified
          note = "HEAD #{short_sha(head)} is not the locked #{short_sha(revision)} (local commits)"
        elsif revision.nil?
          status = Status::NoRevision
          note = "HEAD #{head ? short_sha(head) : "unknown"} - locked version unresolved"
        end
      else
        status = Status::Modified
      end

      return ShardCheck.new(dep.name, status, version: dep.version, changes: changes,
        revision: revision, head: head, note: note,
        remote_note: remote ? remote_note(dep, revision) : nil)
    end

    # Modern layout: a .git-less tree copied from the shards cache.
    if cache.nil? || !Dir.exists?(cache)
      note = cache ? "no shards cache at #{cache} (run shards install)" : "cannot map #{dep.git} onto the shards cache"
      return ShardCheck.new(dep.name, Status::NoCache, version: dep.version, note: note,
        remote_note: remote ? remote_note(dep, revision) : nil)
    end

    if revision.nil?
      if remote
        run_git(cache, "fetch", "--quiet", "origin")
        revision = resolve_revision(cache, dep)
      end
      if revision.nil?
        return ShardCheck.new(dep.name, Status::NoRevision, version: dep.version,
          remote_note: remote ? remote_note(dep, nil) : nil)
      end
    end

    tree = cache_tree(cache.not_nil!, revision.not_nil!)
    unless tree
      return ShardCheck.new(dep.name, Status::NoRevision, version: dep.version, revision: revision)
    end

    changes = diff_trees(tree, local_tree(shard_dir))
    ShardCheck.new(dep.name, changes.empty? ? Status::Clean : Status::Modified,
      version: dep.version, changes: changes, revision: revision,
      remote_note: remote ? remote_note(dep, revision) : nil)
  end

  private def self.check_extra(path : String, name : String) : ShardCheck
    if File.symlink?(path)
      ShardCheck.new(name, Status::PathDep, note: "symlink in lib/, not in shard.lock")
    elsif Dir.exists?(File.join(path, ".git"))
      changes = parse_status(run_git(path, "status", "--porcelain"))
      status = changes.empty? ? Status::Extra : Status::Modified
      ShardCheck.new(name, status, changes: changes, note: "not in shard.lock")
    else
      ShardCheck.new(name, Status::Extra, note: "not in shard.lock")
    end
  end

  # ------------------------------------------------------------------
  # Lock parsing
  # ------------------------------------------------------------------

  # Parse shard.lock (preferred) or lib/.shards.info (fallback).
  def self.read_lock(project_dir : String) : {Array(Dependency), String}?
    candidates = [
      File.join(project_dir, "shard.lock"),
      File.join(project_dir, "lib", ".shards.info"),
    ]
    path = candidates.find { |candidate| File.exists?(candidate) }
    return nil unless path

    deps = [] of Dependency
    begin
      doc = YAML.parse(File.read(path))
      if shards = doc["shards"]?
        shards.as_h.each do |name, info|
          git = info["git"]?.try(&.as_s?)
          version = info["version"]?.try(&.as_s?)
          if git && version # path dependencies carry no git entry
            deps << Dependency.new(name.as_s, git, version)
          end
        end
      end
    rescue ex : YAML::ParseException | TypeCastError
      raise Error.new("cannot parse #{path}: #{ex.message}")
    end
    {deps.sort_by(&.name), path}
  end

  # ------------------------------------------------------------------
  # Output
  # ------------------------------------------------------------------

  ANSI = {
    red:    "\e[31m",
    green:  "\e[32m",
    yellow: "\e[33m",
    dim:    "\e[2m",
    bold:   "\e[1m",
    reset:  "\e[0m",
  }

  STATUS_WORDS = {
    Status::Modified    => "MODIFIED",
    Status::Clean       => "ok",
    Status::NoCache     => "unverified",
    Status::NoRevision  => "unverified",
    Status::Missing     => "missing",
    Status::PathDep     => "path-dep",
    Status::Extra       => "extra",
  }

  def self.format(report : Report, quiet : Bool = false, color : Bool = false) : String
    String.build do |io|
      modified = report.modified

      if quiet
        modified.each { |check| io << check.name << '\n' }
      else
        io << paint(color, ANSI[:bold], report.project_dir)
        if lock_path = report.lock_path
          io << " (" << File.basename(lock_path) << ": " << report.checks.size << " shards)"
        end
        io << '\n' << '\n'

        report.checks.each do |check|
          word = STATUS_WORDS[check.status]
          code =
            case check.status
            when Status::Modified then ANSI[:red]
            when Status::Clean    then ANSI[:green]
            when Status::PathDep  then ANSI[:dim]
            else                       ANSI[:yellow]
            end
          # pad to 9 plus a separator: a 10-letter word ("unverified")
          # would otherwise run straight into the shard name
          io << "  " << paint(color, code, pad(word, 9)) << ' ' << check.name
          if version = check.version
            io << " (" << version << ")"
          end
          if detail = check.note || status_detail(check)
            io << " - " << detail
          end
          io << '\n'

          show_changes(io, check.changes, color) if check.modified?
          if remote_note = check.remote_note
            io << "    " << pad("remote:", 12) << remote_note << '\n'
          end
        end

        io << '\n'
        total = report.checks.size
        if total.zero?
          io << "no shards - nothing to check\n"
        elsif modified.empty?
          io << paint(color, ANSI[:green], "all #{total} shards match their locked remote versions") << '\n'
        else
          io << paint(color, ANSI[:red], "#{modified.size} of #{total} shards modified") << '\n'
        end
      end
    end
  end

  # A scan of several projects: one status line per project, then only
  # its modified and extra shards (clean, path-dep, missing and
  # unverified ones are not listed; the latter two are summed up on the
  # project line).
  # A scan that checked exactly one project keeps the classic
  # single-project layout of `format(report)`.
  def self.format(scan : Scan, quiet : Bool = false, color : Bool = false) : String
    reports = scan.reports
    return format(reports.first, quiet: quiet, color: color) if reports.size == 1 && scan.errors.empty?

    String.build do |io|
      if quiet
        reports.each do |report|
          report.modified.each do |check|
            io << report.project_dir << ": " << check.name << '\n'
          end
        end
        next
      end

      io << paint(color, ANSI[:bold], scan.root)
      io << " - " << (reports.size + scan.errors.size) << " projects, searched "
      io << scan.depth << " level#{scan.depth == 1 ? "" : "s"} deep\n\n"

      reports.each { |report| show_project(io, report, color) }
      scan.errors.each do |dir, message|
        io << "  " << paint(color, ANSI[:yellow], pad("error", 9)) << ' ' << dir << " - " << message << '\n'
      end

      unless reports.empty?
        io << '\n'
        total = reports.size
        modified_count = reports.count(&.modified.any?)
        unverified_count = total - modified_count - reports.count { |report| verified_clean?(report) }
        io << if modified_count.zero? && unverified_count.zero?
                paint(color, ANSI[:green], "all #{total} projects match their locked remote versions")
              elsif modified_count.zero?
                paint(color, ANSI[:yellow], "no modified shards in #{total} projects")
              else
                paint(color, ANSI[:red], "#{modified_count} of #{total} projects modified")
              end
        notes = [] of String
        notes << "#{unverified_count} unverified" if unverified_count > 0
        notes << "#{scan.errors.size} could not be checked" unless scan.errors.empty?
        io << paint(color, ANSI[:yellow], " (#{notes.join(", ")})") unless notes.empty?
        io << '\n'
      end
    end
  end

  # A project whose every shard was verified clean (path dependencies
  # are skipped, so they do not count against it).
  private def self.verified_clean?(report : Report) : Bool
    report.checks.all? { |check| check.status == Status::Clean || check.status == Status::PathDep }
  end

  # One project of a multi-project scan: a status line, then only the
  # shards worth a look - the modified and the extra ones. Shards that
  # are merely not installed or could not be verified are summed up on
  # the status line instead of getting a line each.
  private def self.show_project(io, report : Report, color : Bool) : Nil
    word, code =
      if report.modified.any?
        {"MODIFIED", ANSI[:red]}
      elsif verified_clean?(report)
        {"ok", ANSI[:green]}
      else
        {"unverified", ANSI[:yellow]}
      end
    io << "  " << paint(color, code, pad(word, 9)) << ' ' << report.project_dir
    if lock_path = report.lock_path
      io << " (" << File.basename(lock_path) << ": " << report.checks.size << " shards)"
    end
    unless (notes = project_notes(report)).empty?
      io << " - " << notes.join(", ")
    end
    io << '\n'

    report.checks.each do |check|
      next unless check.modified? || check.status == Status::Extra
      detail_code = check.modified? ? ANSI[:red] : ANSI[:yellow]
      io << "    " << paint(color, detail_code, pad(STATUS_WORDS[check.status], 9)) << ' ' << check.name
      if version = check.version
        io << " (" << version << ")"
      end
      if detail = check.note || status_detail(check)
        io << " - " << detail
      end
      io << '\n'
      next unless check.modified?
      show_changes(io, check.changes, color, "      ")
      if remote_note = check.remote_note
        io << "      " << pad("remote:", 12) << remote_note << '\n'
      end
    end
  end

  # The shards a scan does not list one by one: the unverified ones with
  # the reason why, and how many are not installed.
  private def self.project_notes(report : Report) : Array(String)
    notes = [] of String
    unverified = report.checks.select do |check|
      check.status == Status::NoCache || check.status == Status::NoRevision
    end
    unless unverified.empty?
      notes << unverified.map { |check| "#{check.name}: #{unverified_reason(check)}" }.join(", ")
    end
    missing = report.checks.count { |check| check.status == Status::Missing }
    notes << "#{missing} shard#{missing == 1 ? "" : "s"} not installed" if missing > 0
    notes
  end

  private def self.unverified_reason(check : ShardCheck) : String
    check.status == Status::NoCache ? "no shards cache" : "locked version not found"
  end

  private def self.show_changes(io, changes : Array(FileChange), color : Bool,
                                indent : String = "    ") : Nil
    changes.first(10).each do |change|
      io << indent << pad("#{change.label}:", 12) << change.path
      if note = change.note
        io << " (" << note << ")"
      end
      io << '\n'
    end
    if changes.size > 10
      io << indent << pad("...", 12) << (changes.size - 10) << " more\n"
    end
  end

  private def self.status_detail(check : ShardCheck) : String?
    case check.status
    when Status::NoCache    then "no shards cache for it - cannot verify (run shards install, or try --remote)"
    when Status::NoRevision then "locked version not found in the shards cache (try --remote)"
    when Status::Missing    then "not installed (run shards install)"
    when Status::PathDep    then "path dependency (symlink), skipped"
    when Status::Extra      then "not in shard.lock"
    else                         nil
    end
  end

  private def self.paint(color : Bool, code : String, text : String) : String
    color ? "#{code}#{text}#{ANSI[:reset]}" : text
  end

  private def self.pad(text : String, width : Int32) : String
    text.size >= width ? text : text + " " * (width - text.size)
  end
end
