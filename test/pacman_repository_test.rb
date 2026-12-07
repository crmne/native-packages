# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"
require_relative "openpgp_helper"

class PacmanRepositoryTest < Minitest::Test
  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-pacman-test-"))
    (@root / "payload").mkpath
    (@root / "payload/sample.txt").write("hello\n")
    @data = { "schema" => 1, "tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "nfpm" => { "name" => "sample-app", "maintainer" => "Test <test@example.org>", "description" => "Sample app",
        "license" => "MIT", "homepage" => "https://example.org/sample-app", "depends" => ["glibc"],
        "contents" => [{ "src" => "@PAYLOAD@/sample.txt", "dst" => "/usr/share/sample-app/sample.txt" }] },
      "targets" => {
        "linux-amd64" => { "kind" => "data", "platform" => "linux", "arch" => "amd64", "formats" => %w[archlinux],
          "input" => { "local" => "payload", "kind" => "directory" } },
        "linux-arm64" => { "kind" => "data", "platform" => "linux", "arch" => "arm64", "formats" => %w[archlinux],
          "input" => { "local" => "payload", "kind" => "directory" } }
      },
      "pacman" => { "directory" => "site/arch", "url" => "https://example.org/arch/", "name" => "example", "keep" => 2 } }
    @old_epoch = ENV["SOURCE_DATE_EPOCH"]
    ENV["SOURCE_DATE_EPOCH"] = "1767225600"
  end

  def teardown
    ENV["SOURCE_DATE_EPOCH"] = @old_epoch
    ENV.delete(NativePackages::OpenPGP::KEY)
    FileUtils.remove_entry(@root)
  end

  def configure
    (@root / "native-packages.yaml").write(YAML.dump(@data))
    NativePackages::Build.new(NativePackages::Configuration.new(@root / "native-packages.yaml"))
  end

  def build(version, name: version)
    skip "requires gpg" unless OpenPGPTestKey.available?
    @data["pacman"]["signing_key"] = OpenPGPTestKey.key.first
    build = configure
    missing = %w[nfpm readelf bsdtar].reject { |tool| build.available?(tool) }
    skip "requires #{missing.join(', ')}" unless missing.empty?
    begin
      build.nfpm_version
    rescue NativePackages::Error => error
      skip "requires a working nFPM #{NativePackages::Configuration::NFPM_VERSION}: #{error.message}"
    end
    output = @root / "dist" / name
    capture_io { build.run_build(value: version, output: output) }
    [build, output]
  end

  def publish(build, output)
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    capture_io { build.publish(output, ["pacman"]) }.first
  end

  # The members of a gzip-compressed tar database, by name.
  def database(path)
    reader = Gem::Package::TarReader.new(StringIO.new(Zlib.gunzip(path.binread)))
    reader.each_with_object({}) { |entry, result| result[entry.full_name] = entry.file? ? entry.read.force_encoding(Encoding::UTF_8) : :directory }
  end

  def verify(home, signature, data)
    Open3.capture3("gpg", "--homedir", home, "--batch", "--status-fd", "1", "--verify", signature.to_s, data.to_s).first
  end

  def test_writes_a_signed_repository_that_keeps_the_newest_versions
    stdout = nil
    %w[1.2.3 1.10.0 1.9.0].each do |version|
      build, output = build(version)
      stdout = publish(build, output)
    end
    refute ENV.key?(NativePackages::OpenPGP::KEY), "the key must not reach later subprocesses"
    repository = @root / "site/arch"
    assert_equal %w[aarch64 example.asc x86_64], repository.children.map { |path| path.basename.to_s }.sort
    x86 = repository / "x86_64"
    # 1.10.0 is newer than 1.9.0, which is newer than 1.2.3; keep: 2.
    assert_equal %w[example.db example.db.sig example.db.tar.gz example.db.tar.gz.sig example.files example.files.sig
      example.files.tar.gz example.files.tar.gz.sig sample-app-1.10.0-1-x86_64.pkg.tar.zst sample-app-1.10.0-1-x86_64.pkg.tar.zst.sig
      sample-app-1.9.0-1-x86_64.pkg.tar.zst sample-app-1.9.0-1-x86_64.pkg.tar.zst.sig], x86.children.map { |path| path.basename.to_s }.sort
    assert_includes stdout, "Removed x86_64/sample-app-1.2.3-1-x86_64.pkg.tar.zst"
    refute_path_exists x86 / "sample-app-1.2.3-1-x86_64.pkg.tar.zst.sig"
    # Real files, not links: static hosting serves no symlinks.
    refute (x86 / "example.db").symlink?
    assert_equal (x86 / "example.db").binread, (x86 / "example.db.tar.gz").binread
    assert_equal (x86 / "example.files").binread, (x86 / "example.files.tar.gz").binread

    db = database(x86 / "example.db")
    # pacman takes the first entry of a package it finds, so the database
    # lists only the newest, and 1.9.0 stays on disk for downgrades.
    assert_equal ["sample-app-1.10.0-1/", "sample-app-1.10.0-1/desc"],
      db.keys.map { |key| db[key] == :directory ? "#{key.chomp('/')}/" : key }.sort
    package = x86 / "sample-app-1.10.0-1-x86_64.pkg.tar.zst"
    desc = db.fetch("sample-app-1.10.0-1/desc")
    assert desc.start_with?("%FILENAME%\nsample-app-1.10.0-1-x86_64.pkg.tar.zst\n\n%NAME%\nsample-app\n\n"), desc
    assert_includes desc, "%VERSION%\n1.10.0-1\n\n%DESC%\nSample app\n\n"
    assert_includes desc, "%CSIZE%\n#{package.size}\n\n"
    assert_includes desc, "%SHA256SUM%\n#{Digest::SHA256.file(package).hexdigest}\n\n"
    assert_includes desc, "%URL%\nhttps://example.org/sample-app\n\n%LICENSE%\nMIT\n\n%ARCH%\nx86_64\n\n"
    assert_includes desc, "%DEPENDS%\nglibc\n\n"
    refute_includes desc, "%PGPSIG%"
    files = database(x86 / "example.files")
    assert_equal desc, files.fetch("sample-app-1.10.0-1/desc")
    assert_includes files.fetch("sample-app-1.10.0-1/files"), "%FILES%\n"
    assert_includes files.fetch("sample-app-1.10.0-1/files"), "usr/share/sample-app/sample.txt\n"
    refute_includes files.fetch("sample-app-1.10.0-1/files"), ".PKGINFO"
    assert_equal "aarch64", database(repository / "aarch64/example.db").fetch("sample-app-1.10.0-1/desc")[/%ARCH%\n(.*)\n/, 1]

    assert_includes (repository / "example.asc").read, "-----BEGIN PGP PUBLIC KEY BLOCK-----"
    assert_includes stdout, "curl -fsSL https://example.org/arch/example.asc | sudo pacman-key --add -"
    assert_includes stdout, "sudo pacman-key --lsign-key #{OpenPGPTestKey.key.first}"
    assert_includes stdout, "[example]\\nSigLevel = Required\\nServer = https://example.org/arch/$arch\\n"
    assert_includes stdout, "sudo pacman -Syu sample-app"
    Dir.mktmpdir("native-packages-pacman-verify-") do |home|
      Open3.capture3("gpg", "--homedir", home, "--batch", "--import", (repository / "example.asc").to_s)
      %W[example.db example.db.tar.gz example.files example.files.tar.gz #{package.basename}].each do |file|
        signature = x86 / "#{file}.sig"
        # pacman reads binary signatures only.
        refute signature.binread.start_with?("-----BEGIN"), "#{file}.sig is armored"
        assert_includes verify(home, signature, x86 / file), "VALIDSIG #{OpenPGPTestKey.key.first}"
      end
      Open3.capture3("gpgconf", "--homedir", home, "--kill", "all")
    end
  end

  # repo-add is pacman's own tool: the entries must match what it writes.
  def test_entries_match_repo_add
    build, output = build("1.2.3")
    skip "requires repo-add" unless build.available?("repo-add")
    publish(build, output)
    x86 = @root / "site/arch/x86_64"
    package = x86 / "sample-app-1.2.3-1-x86_64.pkg.tar.zst"
    Dir.mktmpdir("native-packages-repo-add-") do |directory|
      reference = Pathname.new(directory) / "reference.db.tar.gz"
      _, error, status = Open3.capture3("repo-add", "--quiet", "--nocolor", reference.to_s, package.to_s)
      assert status.success?, error
      expected = database(reference)
      actual = database(x86 / "example.db")
      assert_equal expected.fetch("sample-app-1.2.3-1/desc"), actual.fetch("sample-app-1.2.3-1/desc")
      assert_equal database(Pathname.new(directory) / "reference.files.tar.gz").fetch("sample-app-1.2.3-1/files"),
        database(x86 / "example.files").fetch("sample-app-1.2.3-1/files")
    end
  end

  def test_keeps_other_projects_packages_in_a_shared_directory
    build, output = build("1.2.3")
    publish(build, output)
    @data["nfpm"]["name"] = "other-app"
    @data["nfpm"]["contents"] = [{ "src" => "@PAYLOAD@/sample.txt", "dst" => "/usr/share/other-app/sample.txt" }]
    build, output = build("4.5.6", name: "other")
    publish(build, output)
    x86 = @root / "site/arch/x86_64"
    assert_path_exists x86 / "sample-app-1.2.3-1-x86_64.pkg.tar.zst"
    assert_path_exists x86 / "sample-app-1.2.3-1-x86_64.pkg.tar.zst.sig"
    %w[example.db example.files].each do |file|
      names = database(x86 / file).keys.select { |key| key.end_with?("/desc") }.sort
      assert_equal %w[other-app-4.5.6-1/desc sample-app-1.2.3-1/desc], names, file
    end
  end

  def newest(database) = database(database).keys.grep(%r{/desc\z}).sort

  def x86(repository) = repository.children.map { |path| path.basename.to_s }.grep(/\.pkg\.tar\.zst\z/).sort

  # A prerelease reaches only the beta channel, and only when the app opts
  # in; a stable release goes to stable and beta, so beta offers the newest.
  def test_prereleases_publish_only_to_the_beta_channel
    @data["release"] = { "prereleases" => true }
    error = assert_raises(NativePackages::Error) { build("1.3.0-beta.1", name: "unopted") }
    assert_includes error.message, "archlinux with pacman.beta: true"

    @data["pacman"]["beta"] = true
    stdout = nil
    %w[1.2.3 1.3.0-beta.1 1.3.0-beta.2].each do |version|
      build, output = build(version)
      stdout = publish(build, output)
    end
    stable = @root / "site/arch"
    beta = stable / "beta"
    assert_equal %w[sample-app-1.2.3-1-x86_64.pkg.tar.zst], x86(stable / "x86_64")
    assert_equal ["sample-app-1.2.3-1/desc"], newest(stable / "x86_64/example.db")
    # keep: 2. pkgver holds the prerelease without a dot, as 1.3.0beta.2.
    assert_equal %w[sample-app-1.3.0beta.1-1-x86_64.pkg.tar.zst sample-app-1.3.0beta.2-1-x86_64.pkg.tar.zst], x86(beta / "x86_64")
    assert_equal ["sample-app-1.3.0beta.2-1/desc"], newest(beta / "x86_64/example-beta.db")
    assert_includes database(beta / "x86_64/example-beta.db").fetch("sample-app-1.3.0beta.2-1/desc"), "%VERSION%\n1.3.0beta.2-1\n"
    assert_equal %w[aarch64 beta example.asc x86_64], stable.children.map { |path| path.basename.to_s }.sort
    assert_equal %w[aarch64 example-beta.asc x86_64], beta.children.map { |path| path.basename.to_s }.sort
    assert_includes stdout, "curl -fsSL https://example.org/arch/beta/example-beta.asc | sudo pacman-key --add -"
    assert_includes stdout, "[example-beta]\\nSigLevel = Required\\nServer = https://example.org/arch/beta/$arch\\n"

    build, output = build("1.3.0")
    publish(build, output)
    assert_equal %w[sample-app-1.2.3-1-x86_64.pkg.tar.zst sample-app-1.3.0-1-x86_64.pkg.tar.zst], x86(stable / "x86_64")
    assert_equal ["sample-app-1.3.0-1/desc"], newest(stable / "x86_64/example.db")
    assert_equal %w[sample-app-1.3.0-1-x86_64.pkg.tar.zst sample-app-1.3.0beta.2-1-x86_64.pkg.tar.zst], x86(beta / "x86_64")
    assert_equal ["sample-app-1.3.0-1/desc"], newest(beta / "x86_64/example-beta.db")
    assert_equal ["sample-app-1.3.0-1/desc"], newest(beta / "aarch64/example-beta.db")
  end

  def test_refuses_to_replace_a_published_package_with_different_bytes
    build, output = build("1.2.3")
    publish(build, output)
    (@root / "payload/sample.txt").write("changed\n")
    build, output = build("1.2.3", name: "again")
    error = assert_raises(NativePackages::Error) { publish(build, output) }
    assert_includes error.message, "sample-app-1.2.3-1-x86_64.pkg.tar.zst is already published with different contents"
  end

  def test_validation
    @data["pacman"]["signing_key"] = "a" * 40
    assert configure.configuration.validate
    @data["pacman"].delete("name")
    assert configure.configuration.validate
    assert_equal "sample-app", NativePackages::PacmanRepository.for(configure.configuration).repository
    [
      [-> { @data["pacman"]["url"] = "http://example.org/arch" }, "pacman.url"],
      [-> { @data["pacman"].delete("directory") }, "pacman.directory"],
      [-> { @data["pacman"]["keep"] = 0 }, "pacman.keep"],
      [-> { @data["pacman"]["signing_key"] = "ABCD1234" }, "pacman.signing_key"],
      [-> { @data["pacman"]["name"] = "My Repo" }, "pacman.name"],
      [-> { @data["pacman"]["name"] = "repo.db" }, "pacman.name"],
      [-> { @data["pacman"]["suite"] = "stable" }, "unknown fields suite"],
      [-> { @data["pacman"]["beta"] = "true" }, "pacman.beta: expected true or false"],
      [-> { @data["repositories"] = { "pacman" => { "publish" => "manual", "url" => "https://example.org" } } }, "repositories.pacman"]
    ].each do |change, message|
      saved = Marshal.load(Marshal.dump(@data))
      change.call
      error = assert_raises(NativePackages::Error) { configure.configuration.validate }
      assert_includes error.message, message
      @data = saved
    end
  end

  def test_pacman_version_order
    [%w[1.2.3-1 1.10.0-1], %w[1.0-1 1.0-2], %w[1.0a-1 1.0-1], %w[1.0-1 1.0.1-1], %w[1.0rc1 1.0], %w[2.0-1 1:1.0-1],
      %w[1.0.a 1.0.1], %w[1.0 1.0.0], %w[2 10], %w[a 1], %w[1.0_1 1.0..1]].each do |older, newer|
      assert_equal(-1, NativePackages::PacmanRepository.compare(older, newer), "#{older} < #{newer}")
      assert_equal 1, NativePackages::PacmanRepository.compare(newer, older), "#{newer} > #{older}"
    end
    assert_equal 0, NativePackages::PacmanRepository.compare("1.01-1", "1.1-1")
    # Without a release on one side, only the versions are compared.
    assert_equal 0, NativePackages::PacmanRepository.compare("1.0", "1.0-3")
  end

  # Prereleases are written 1.0.0beta.14: a letter after the version sorts
  # before its end. The dotted 1.0.0.beta.1 would sort after 1.0.0.
  def test_prerelease_version_order
    [%w[1.0.0beta.1 1.0.0], %w[1.0.0beta.14-1 1.0.0-1], %w[1.0.0alpha.3 1.0.0beta.1], %w[1.0.0beta.2 1.0.0beta.14],
      %w[1.0.0beta.14 1.0.0rc.1], %w[1.0.0rc.1-1 1.0.0-1], %w[1.0.0-1 1.0.1alpha.1-1]].each do |older, newer|
      assert_equal(-1, NativePackages::PacmanRepository.compare(older, newer), "#{older} < #{newer}")
      assert_equal 1, NativePackages::PacmanRepository.compare(newer, older), "#{newer} > #{older}"
    end
    assert_equal 1, NativePackages::PacmanRepository.compare("1.0.0.beta.1", "1.0.0")
    assert NativePackages::PacmanRepository.prerelease?("1:1.0.0beta.14-1")
    refute NativePackages::PacmanRepository.prerelease?("1:1.0.0-1")
  end
end
