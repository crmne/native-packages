# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"
require_relative "openpgp_helper"

class DnfRepositoryTest < Minitest::Test
  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-dnf-test-"))
    (@root / "payload").mkpath
    (@root / "payload/sample.txt").write("hello\n")
    @data = { "schema" => 1, "tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "nfpm" => { "name" => "sample-app", "maintainer" => "Test <test@example.org>", "description" => "Sample app", "license" => "MIT",
        "contents" => [{ "src" => "@PAYLOAD@/sample.txt", "dst" => "/usr/share/sample-app/sample.txt" }] },
      "targets" => { "linux-amd64" => { "kind" => "data", "platform" => "linux", "arch" => "amd64", "formats" => %w[rpm],
        "input" => { "local" => "payload", "kind" => "directory" } } },
      "dnf" => { "directory" => "site/rpm", "url" => "https://example.org/rpm", "keep" => 2 } }
    @old_epoch = ENV["SOURCE_DATE_EPOCH"]
    @old_path = ENV["PATH"]
    ENV["SOURCE_DATE_EPOCH"] = "1767225600"
  end

  def teardown
    ENV["SOURCE_DATE_EPOCH"] = @old_epoch
    ENV["PATH"] = @old_path
    ENV.delete(NativePackages::OpenPGP::KEY)
    FileUtils.remove_entry(@root)
  end

  def configure
    (@root / "native-packages.yaml").write(YAML.dump(@data))
    NativePackages::Build.new(NativePackages::Configuration.new(@root / "native-packages.yaml"))
  end

  def build(version, name: version)
    skip "requires gpg" unless OpenPGPTestKey.available?
    @data["dnf"]["signing_key"] = OpenPGPTestKey.key.first
    build = configure
    missing = %w[nfpm readelf].reject { |tool| build.available?(tool) }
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

  def test_signs_the_packages_it_builds_with_the_repository_key
    createrepo
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    build, output = build("1.2.3")
    refute ENV.key?(NativePackages::OpenPGP::KEY), "the key must not reach later subprocesses"
    package = output.glob("packages/**/*.rpm").first
    assert NativePackages::DnfRepository.header(package).fetch("signed")
    if build.available?("rpmkeys")
      Dir.mktmpdir("native-packages-rpmdb-") do |database|
        key = Pathname.new(database) / "key.asc"
        NativePackages::OpenPGP.new(OpenPGPTestKey.key.first, secret: OpenPGPTestKey.key.last).session { |signing| key.binwrite(signing.public_key(armor: true)) }
        assert system("rpmkeys", "--dbpath", database, "--import", key.to_s)
        stdout, = Open3.capture2e("rpmkeys", "--dbpath", database, "--checksig", package.to_s)
        assert_match(/digests signatures OK/, stdout)
      end
    end
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    capture_io { build.publish(output, ["dnf"]) }
    published = @root / "site/rpm/packages" / package.basename
    assert_includes (@root / "site/rpm/sample-app.repo").read, "\ngpgcheck=1\n"
    before = published.binread

    # Built and signed again a moment later, as a repeated release is.
    sleep 1.1
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    build, output = build("1.2.3", name: "again")
    refute_equal before, output.glob("packages/**/*.rpm").first.binread
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    capture_io { build.publish(output, ["dnf"]) }
    assert_equal before, published.binread
  end

  def test_refuses_a_key_other_than_the_repository_key
    createrepo
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    @data["dnf"]["signing_key"] = "A" * 40
    build = configure
    skip "requires nfpm, readelf and gpg" unless %w[nfpm readelf gpg].all? { |tool| build.available?(tool) }
    assert_raises(NativePackages::Error) { capture_io { build.run_build(value: "1.2.3", output: @root / "dist/other") } }
    refute_path_exists @root / "dist/other"
  end

  # Without createrepo_c installed, a stand-in writes repomd.xml so the rest
  # of the publication can be checked.
  def createrepo
    return if configure.available?("createrepo_c") && ENV["NATIVE_PACKAGES_FAKE_CREATEREPO"].nil?
    bin = @root / "bin"
    bin.mkpath
    (bin / "createrepo_c").write(<<~SH)
      #!/bin/sh
      list=; previous=
      for last; do [ "$previous" = --pkglist ] && list=$last; previous=$last; done
      mkdir -p "$last/repodata"
      if [ -n "$list" ]; then cat "$list"; else ls "$last/packages"; fi > "$last/repodata/repomd.xml"
    SH
    (bin / "createrepo_c").chmod(0o755)
    ENV["PATH"] = "#{bin}#{File::PATH_SEPARATOR}#{@old_path}"
  end

  def test_writes_a_signed_repository_that_keeps_the_newest_versions
    createrepo
    stdout = nil
    %w[1.2.3 1.10.0 1.9.0].each do |version|
      build, output = build(version)
      ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
      stdout = capture_io { build.publish(output, ["dnf"]) }.first
    end
    repository = @root / "site/rpm"
    assert_equal %w[sample-app-1.10.0-1.x86_64.rpm sample-app-1.9.0-1.x86_64.rpm],
      (repository / "packages").children.map { |path| path.basename.to_s }.sort
    assert_includes stdout, "Removed packages/sample-app-1.2.3-1.x86_64.rpm"
    assert_path_exists repository / "repodata/repomd.xml"
    assert_includes (repository / "repodata/repomd.xml.asc").read, "-----BEGIN PGP SIGNATURE-----"
    assert_includes (repository / "sample-app.asc").read, "-----BEGIN PGP PUBLIC KEY BLOCK-----"
    # nFPM signs no RPM here, so dnf checks the metadata's signature only.
    assert_equal <<~REPO, (repository / "sample-app.repo").read
      [sample-app]
      name=sample-app
      baseurl=https://example.org/rpm
      enabled=1
      repo_gpgcheck=1
      gpgcheck=0
      gpgkey=https://example.org/rpm/sample-app.asc
    REPO
    assert_includes stdout, "sudo curl -fsSLo /etc/yum.repos.d/sample-app.repo https://example.org/rpm/sample-app.repo"
    Dir.mktmpdir("native-packages-dnf-verify-") do |home|
      gpg = ["gpg", "--homedir", home, "--batch", "--status-fd", "1"]
      Open3.capture3(*gpg, "--import", (repository / "sample-app.asc").to_s)
      status = Open3.capture3(*gpg, "--verify", (repository / "repodata/repomd.xml.asc").to_s, (repository / "repodata/repomd.xml").to_s).first
      assert_includes status, "VALIDSIG #{OpenPGPTestKey.key.first}"
      Open3.capture3("gpgconf", "--homedir", home, "--kill", "all")
    end
  end

  # Several projects share one repository: createrepo_c indexes every RPM
  # in packages/, whichever project published it.
  def test_keeps_other_projects_packages_in_a_shared_directory
    createrepo
    @data["dnf"]["name"] = "example"
    build, output = build("1.2.3")
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    capture_io { build.publish(output, ["dnf"]) }
    @data["nfpm"]["name"] = "other-app"
    @data["nfpm"]["contents"] = [{ "src" => "@PAYLOAD@/sample.txt", "dst" => "/usr/share/other-app/sample.txt" }]
    build, output = build("4.5.6", name: "other")
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    stdout = capture_io { build.publish(output, ["dnf"]) }.first
    repository = @root / "site/rpm"
    assert_equal %w[other-app-4.5.6-1.x86_64.rpm sample-app-1.2.3-1.x86_64.rpm],
      (repository / "packages").children.map { |path| path.basename.to_s }.sort
    primary = Pathname.glob(repository / "repodata/*primary.xml.gz").first
    index = primary ? Zlib.gunzip(primary.binread) : (repository / "repodata/repomd.xml").read
    %w[sample-app other-app].each { |name| assert_includes index, name }
    # Both apps share the repository's name, not their own.
    assert_equal %w[example.asc example.repo packages repodata], repository.children.map { |path| path.basename.to_s }.sort
    assert (repository / "example.repo").read.start_with?("[example]\nname=example\nbaseurl=https://example.org/rpm\n")
    assert_includes (repository / "example.repo").read, "gpgkey=https://example.org/rpm/example.asc\n"
    assert_includes stdout, "sudo curl -fsSLo /etc/yum.repos.d/example.repo https://example.org/rpm/example.repo"
    assert_includes stdout, "sudo dnf install other-app"
  end

  # The packages a repository's metadata lists: from createrepo_c's
  # primary.xml, or the stand-in's repomd.xml. primary.xml also names each
  # package's source RPM, which no repository holds, so those are left out.
  def indexed(repository)
    primary = Pathname.glob(repository / "repodata/*primary.xml.gz").first
    index = primary ? Zlib.gunzip(primary.binread) : (repository / "repodata/repomd.xml").read
    index.scan(/sample-app-[^"\s<]*?\.rpm/).reject { |name| name.end_with?(".src.rpm") }.uniq.sort
  end

  # A prerelease reaches only the beta channel, and only when the app opts
  # in; a stable release goes to stable and beta, so beta offers the newest.
  def test_prereleases_publish_only_to_the_beta_channel
    createrepo
    @data["release"] = { "prereleases" => true }
    build, output = build("1.3.0-beta.1", name: "unopted")
    ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
    error = assert_raises(NativePackages::Error) { capture_io { build.publish(output, ["dnf"]) } }
    assert_includes error.message, "dnf.beta: true"
    refute_path_exists @root / "site/rpm"

    @data["dnf"]["beta"] = true
    stdout = nil
    %w[1.2.3 1.3.0-beta.1 1.3.0-beta.2 1.3.0].each do |version|
      build, output = build(version)
      ENV[NativePackages::OpenPGP::KEY] = OpenPGPTestKey.key.last
      stdout = capture_io { build.publish(output, ["dnf"]) }.first
    end
    stable = @root / "site/rpm"
    beta = stable / "beta"
    assert_equal %w[sample-app-1.2.3-1.x86_64.rpm sample-app-1.3.0-1.x86_64.rpm], (stable / "packages").children.map { |path| path.basename.to_s }.sort
    # keep: 2. Stable's metadata leaves out the beta channel's packages in beta/.
    assert_equal %w[sample-app-1.2.3-1.x86_64.rpm sample-app-1.3.0-1.x86_64.rpm], indexed(stable)
    assert_equal %w[sample-app-1.3.0-1.x86_64.rpm sample-app-1.3.0~beta.2-1.x86_64.rpm], (beta / "packages").children.map { |path| path.basename.to_s }.sort
    assert_equal %w[sample-app-1.3.0-1.x86_64.rpm sample-app-1.3.0~beta.2-1.x86_64.rpm], indexed(beta)
    assert_equal %w[beta packages repodata sample-app.asc sample-app.repo], stable.children.map { |path| path.basename.to_s }.sort
    assert_equal <<~REPO, (beta / "sample-app-beta.repo").read
      [sample-app-beta]
      name=sample-app-beta
      baseurl=https://example.org/rpm/beta
      enabled=1
      repo_gpgcheck=1
      gpgcheck=0
      gpgkey=https://example.org/rpm/beta/sample-app-beta.asc
    REPO
    assert_includes (beta / "repodata/repomd.xml.asc").read, "-----BEGIN PGP SIGNATURE-----"
    assert_includes stdout, "sudo curl -fsSLo /etc/yum.repos.d/sample-app-beta.repo https://example.org/rpm/beta/sample-app-beta.repo"
  end

  def test_reads_the_rpm_header
    _, output = build("1.2.3")
    header = NativePackages::DnfRepository.header(output / "packages/linux-amd64/rpm/sample-app-1.2.3-1.x86_64.rpm")
    assert_equal({ "name" => "sample-app", "version" => "1.2.3", "release" => "1", "epoch" => 0, "arch" => "x86_64",
      "signed" => false }, header.except("sourcerpm"))
    error = assert_raises(NativePackages::Error) { NativePackages::DnfRepository.header(@root / "native-packages.yaml") }
    assert_includes error.message, "not an RPM package"
  end

  def test_validation
    @data["dnf"]["signing_key"] = "a" * 64
    assert configure.configuration.validate
    @data["dnf"]["name"] = "example"
    assert configure.configuration.validate
    @data["dnf"]["name"] = "Example Repo"
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "dnf.name"
    @data["dnf"]["name"] = "example"
    @data["dnf"]["keep"] = "3"
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "dnf.keep"
    @data["dnf"]["keep"] = 3
    @data["dnf"]["beta"] = 1
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "dnf.beta: expected true or false"
  end

  def test_rpm_version_order
    [%w[1.2.3 1.10.0], %w[1.0~rc1 1.0], %w[1.0 1.0^git1], %w[1.0^git1 1.0.1], %w[1.0a 1.0.1], %w[1.0 1.0.0], %w[2 10], %w[a 1]].each do |older, newer|
      assert_equal(-1, NativePackages::DnfRepository.compare(older, newer), "#{older} < #{newer}")
      assert_equal 1, NativePackages::DnfRepository.compare(newer, older), "#{newer} > #{older}"
    end
    assert_equal 0, NativePackages::DnfRepository.compare("1.01", "1.1")
  end

  # nFPM writes semver prereleases with a tilde, which sorts before the end.
  def test_prerelease_version_order
    [%w[1.0.0~beta.14 1.0.0], %w[1.0.0~alpha.3 1.0.0~beta.1], %w[1.0.0~beta.2 1.0.0~beta.14], %w[1.0.0~beta.14 1.0.0~rc.1],
      %w[1.0.0~rc.1 1.0.0], %w[1.0.0 1.0.1~alpha.1]].each do |older, newer|
      assert_equal(-1, NativePackages::DnfRepository.compare(older, newer), "#{older} < #{newer}")
      assert_equal 1, NativePackages::DnfRepository.compare(newer, older), "#{newer} > #{older}"
    end
  end
end
