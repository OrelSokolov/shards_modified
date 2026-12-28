require "./spec_helper"

# Git helper that fails loudly — fixtures must build correctly.
private def git(dir : String, *args : String) : String
  output = IO::Memory.new
  status = Process.run("git", args: args.to_a, chdir: dir, output: output)
  status.success? || raise("git #{args.join(' ')} failed in #{dir}")
  output.to_s.strip
end

private def tmpdir : String
  dir = File.join(Dir.tempdir, "shards_modified_#{Random::Secure.hex(8)}")
  Dir.mkdir(dir)
  dir
end

# A pristine "remote" repository, a bare shards cache holding its tag,
# and a project with the dependency installed from it.
private def fixture_project
  root = tmpdir

  src = File.join(root, "remote")
  Dir.mkdir(src)
  File.write(File.join(src, "hello.cr"), "puts 1\n")
  Dir.mkdir(File.join(src, "nested"))
  File.write(File.join(src, "nested", "deep.txt"), "deep\n")
  git(src, "init", "--quiet")
  git(src, "config", "user.email", "spec@example.com")
  git(src, "config", "user.name", "Spec")
  git(src, "add", ".")
  git(src, "commit", "--quiet", "-m", "init")
  git(src, "tag", "v1.2.3")

  cache = File.join(root, "cache", "example.com", "acme")
  Dir.mkdir_p(cache)
  git(src, "clone", "--quiet", "--bare", src, File.join(cache, "widget.git"))

  project = File.join(root, "project")
  widget = File.join(project, "lib", "widget")
  Dir.mkdir_p(widget)
  File.write(File.join(project, "shard.lock"), <<-LOCK)
  version: 2.0
  shards:
    widget:
      git: https://example.com/acme/widget.git
      version: 1.2.3
  LOCK
  File.write(File.join(widget, "hello.cr"), "puts 1\n")
  Dir.mkdir(File.join(widget, "nested"))
  File.write(File.join(widget, "nested", "deep.txt"), "deep\n")

  {root, project}
end

describe ShardsModified do
  describe "read_lock" do
    it "parses git dependencies from shard.lock" do
      root, project = fixture_project
      begin
        deps, path = ShardsModified.read_lock(project).not_nil!
        deps.size.should eq(1)
        dep = deps.first
        dep.name.should eq("widget")
        dep.git.should eq("https://example.com/acme/widget.git")
        dep.version.should eq("1.2.3")
        File.basename(path).should eq("shard.lock")
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "extracts pinned commits from +git.commit versions" do
      pinned = ShardsModified::Dependency.new(
        "g", "u", "1.8.0+git.commit.b076fb4e91969efd5ee0b2be2ee4cbd74c983548")
      pinned.pinned_commit.should eq("b076fb4e91969efd5ee0b2be2ee4cbd74c983548")
      plain = ShardsModified::Dependency.new("g", "u", "0.2.2")
      plain.pinned_commit.should be_nil
    end

    it "falls back to lib/.shards.info" do
      root, project = fixture_project
      begin
        File.delete(File.join(project, "shard.lock"))
        File.write(File.join(project, "lib", ".shards.info"), <<-INFO)
        ---
        version: 1.0
        shards:
          widget:
            git: https://example.com/acme/widget.git
            version: 1.2.3
        INFO
        deps, path = ShardsModified.read_lock(project).not_nil!
        deps.size.should eq(1)
        File.basename(path).should eq(".shards.info")
      ensure
        FileUtils.rm_rf(root)
      end
    end

    it "returns nil for a project without lock files" do
      dir = tmpdir
      begin
        ShardsModified.read_lock(dir).should be_nil
      ensure
        FileUtils.rm_rf(dir)
      end
    end
  end

  describe "cache_repo_for" do
    it "maps git urls onto the shards cache" do
      ShardsModified.cache_root = File.join("tmp", "cache-root")
      begin
        ShardsModified.cache_repo_for("https://github.com/acme/widget.git")
          .should eq(File.join("tmp", "cache-root", "github.com", "acme", "widget.git"))
        ShardsModified.cache_repo_for("git@github.com:acme/widget.git")
          .should eq(File.join("tmp", "cache-root", "github.com", "acme", "widget.git"))
        ShardsModified.cache_repo_for("ssh://git@gitlab.com/acme/widget.git")
          .should eq(File.join("tmp", "cache-root", "gitlab.com", "acme", "widget.git"))
        ShardsModified.cache_repo_for("https://gitlab.com/acme/widget.git?ref=HEAD")
          .should eq(File.join("tmp", "cache-root", "gitlab.com", "acme", "widget.git"))
        ShardsModified.cache_repo_for("https://github.com/acme/widget.git/")
          .should eq(File.join("tmp", "cache-root", "github.com", "acme", "widget.git"))
      ensure
        ShardsModified.cache_root = nil
      end
    end
  end

  describe "blob_sha" do
    it "matches git hash-object" do
      root, _project = fixture_project
      begin
        file = File.join(root, "remote", "hello.cr")
        ShardsModified.blob_sha(file).should eq(git(root, "hash-object", file))
      ensure
        FileUtils.rm_rf(root)
      end
    end
  end

  describe "parse_status" do
    it "parses porcelain status lines" do
      changes = ShardsModified.parse_status(" M src/a.cr\n?? new.txt\n D gone.cr\n")
      changes.map(&.label).should eq(["modified", "added", "removed"])
      changes.map(&.path).should eq(["src/a.cr", "new.txt", "gone.cr"])
    end

    it "unescapes quoted non-ASCII paths" do
      # git quotes/octal-escapes them: \320\274 is UTF-8 for "м"
      changes = ShardsModified.parse_status(%( M "a\\320\\274b.html"\n))
      changes.first.path.should eq("aмb.html")
    end

    it "keeps escaped backslashes and quotes in paths" do
      changes = ShardsModified.parse_status(" M \"a\\\\b\\\"c.txt\"\n")
      changes.first.path.should eq("a\\b\"c.txt")
    end
  end

  describe "check" do
    it "reports a pristine project as clean" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        report = ShardsModified.check(project)
        report.checks.size.should eq(1)
        report.checks.first.status.should eq(ShardsModified::Status::Clean)
        report.modified.should be_empty
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "detects modified, added and removed files" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        File.write(File.join(project, "lib", "widget", "hello.cr"), "puts 42\n")
        File.write(File.join(project, "lib", "widget", "notes.txt"), "scratch\n")
        File.delete(File.join(project, "lib", "widget", "nested", "deep.txt"))

        report = ShardsModified.check(project)
        report.modified.size.should eq(1)
        check = report.modified.first
        check.name.should eq("widget")
        changes = check.changes
        changes.map(&.label).sort.should eq(["added", "modified", "removed"])
        changes.map(&.path).should contain("hello.cr")
        changes.map(&.path).should contain("notes.txt")
        changes.map(&.path).should contain("nested/deep.txt")
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "treats a non-ASCII file name as clean (no phantom rename)" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        # The same unicode-named file in the remote tag and the installed
        # copy: git prints it quoted+octal-escaped in ls-tree/status
        # output, which used to surface as removed+added of the same file.
        name = "страница.html"
        File.write(File.join(root, "remote", "nested", name), "<html></html>\n")
        File.write(File.join(project, "lib", "widget", "nested", name), "<html></html>\n")
        remote = File.join(root, "remote")
        git(remote, "add", ".")
        git(remote, "commit", "--quiet", "-m", "unicode file")
        git(remote, "tag", "-f", "v1.2.3")
        git(File.join(root, "cache", "example.com", "acme", "widget.git"),
          "fetch", "--quiet", "--force", remote, "refs/tags/v1.2.3:refs/tags/v1.2.3")

        report = ShardsModified.check(project)
        report.checks.first.status.should eq(ShardsModified::Status::Clean)
        report.checks.first.changes.should be_empty
        report.modified.should be_empty
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "verifies commit-pinned versions" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        # Move the remote forward and make the bare cache know about it.
        File.write(File.join(root, "remote", "hello.cr"), "puts 2\n")
        git(File.join(root, "remote"), "add", ".")
        git(File.join(root, "remote"), "commit", "--quiet", "-m", "second")
        pin = git(File.join(root, "remote"), "rev-parse", "HEAD")
        git(File.join(root, "cache", "example.com", "acme", "widget.git"),
          "fetch", "--quiet", File.join(root, "remote"))

        File.write(File.join(project, "shard.lock"), <<-LOCK)
        version: 2.0
        shards:
          widget:
            git: https://example.com/acme/widget.git
            version: 1.2.3+git.commit.#{pin}
        LOCK

        # The installed tree still matches the pinned commit's parent —
        # i.e. it differs from the pin, which is a modification.
        report = ShardsModified.check(project)
        report.modified.size.should eq(1)
        report.checks.first.revision.should eq(pin)

        # Bring the installed tree to the pinned state: clean again.
        File.write(File.join(project, "lib", "widget", "hello.cr"), "puts 2\n")
        report = ShardsModified.check(project)
        report.checks.first.status.should eq(ShardsModified::Status::Clean)
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "flags a missing dependency" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        FileUtils.rm_rf(File.join(project, "lib", "widget"))
        report = ShardsModified.check(project)
        report.checks.first.status.should eq(ShardsModified::Status::Missing)
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "detects a diverged HEAD in a full git clone" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        # Replace the .git-less tree with a real clone (old shards layout).
        FileUtils.rm_rf(File.join(project, "lib", "widget"))
        git(File.join(project, "lib"), "clone", "--quiet",
          File.join(root, "remote"), "widget")
        report = ShardsModified.check(project)
        report.checks.first.status.should eq(ShardsModified::Status::Clean)

        # A local commit moves HEAD away from the locked revision.
        widget = File.join(project, "lib", "widget")
        git(widget, "config", "user.email", "spec@example.com")
        git(widget, "config", "user.name", "Spec")
        File.write(File.join(widget, "hello.cr"), "puts 3\n")
        git(widget, "add", ".")
        git(widget, "commit", "--quiet", "-m", "local patch")
        report = ShardsModified.check(project)
        report.modified.size.should eq(1)
        report.modified.first.note.not_nil!.should contain("local commits")
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "reports extra directories in lib/" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        rogue = File.join(project, "lib", "rogue")
        Dir.mkdir(rogue)
        File.write(File.join(rogue, "a.txt"), "x\n")

        report = ShardsModified.check(project)
        extra = report.checks.find(&.name.==("rogue")).not_nil!
        extra.status.should eq(ShardsModified::Status::Extra)

        # A dirty git checkout that is not in the lock is a modification.
        git(rogue, "init", "--quiet")
        git(rogue, "config", "user.email", "spec@example.com")
        git(rogue, "config", "user.name", "Spec")
        git(rogue, "add", ".")
        git(rogue, "commit", "--quiet", "-m", "init")
        File.write(File.join(rogue, "b.txt"), "y\n")

        report = ShardsModified.check(project)
        rogue_check = report.checks.find(&.name.==("rogue")).not_nil!
        rogue_check.status.should eq(ShardsModified::Status::Modified)
        rogue_check.note.not_nil!.should contain("not in shard.lock")
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "raises for a directory without lock files" do
      dir = tmpdir
      begin
        expect_raises(ShardsModified::Error) do
          ShardsModified.check(dir)
        end
      ensure
        FileUtils.rm_rf(dir)
      end
    end

    {% if flag?(:unix) %}
      it "ignores the shards-managed lib symlink" do
        root, project = fixture_project
        begin
          ShardsModified.cache_root = File.join(root, "cache")
          File.symlink("..", File.join(project, "lib", "widget", "lib"))
          report = ShardsModified.check(project)
          report.checks.first.status.should eq(ShardsModified::Status::Clean)
        ensure
          ShardsModified.cache_root = nil
          FileUtils.rm_rf(root)
        end
      end

      it "reports path dependencies as skipped" do
        root, project = fixture_project
        begin
          ShardsModified.cache_root = File.join(root, "cache")
          FileUtils.rm_rf(File.join(project, "lib", "widget"))
          File.symlink(File.join(root, "remote"), File.join(project, "lib", "widget"))
          report = ShardsModified.check(project)
          report.checks.first.status.should eq(ShardsModified::Status::PathDep)
        ensure
          ShardsModified.cache_root = nil
          FileUtils.rm_rf(root)
        end
      end

      it "detects permission-mode changes" do
        root, project = fixture_project
        begin
          ShardsModified.cache_root = File.join(root, "cache")
          File.chmod(File.join(project, "lib", "widget", "hello.cr"), 0o755)
          report = ShardsModified.check(project)
          check = report.checks.first
          check.status.should eq(ShardsModified::Status::Modified)
          check.changes.first.note.should eq("mode")
        ensure
          ShardsModified.cache_root = nil
          FileUtils.rm_rf(root)
        end
      end
    {% else %}
      pending "ignores the shards-managed lib symlink (unix only)"
      pending "reports path dependencies as skipped (unix only)"
      pending "detects permission-mode changes (unix only)"
    {% end %}
  end

  describe "format" do
    it "quiet output lists only the names of modified shards" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        File.write(File.join(project, "lib", "widget", "hello.cr"), "puts 42\n")
        report = ShardsModified.check(project)
        ShardsModified.format(report, quiet: true).should eq("widget\n")
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end

    it "reports the modified count in verbose output" do
      root, project = fixture_project
      begin
        ShardsModified.cache_root = File.join(root, "cache")
        File.write(File.join(project, "lib", "widget", "hello.cr"), "puts 42\n")
        report = ShardsModified.check(project)
        text = ShardsModified.format(report)
        text.should contain("1 of 1 shards modified")
        text.should contain("MODIFIED")
        text.should contain("modified:")
      ensure
        ShardsModified.cache_root = nil
        FileUtils.rm_rf(root)
      end
    end
  end
end
