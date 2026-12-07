# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"
require "rbconfig"
require "securerandom"
require_relative "openpgp_helper"
require_relative "s3_helper"

# Hosted repositories published into an S3-compatible bucket. The tests run
# against FakeS3, or against a real server (MinIO in CI) when
# NATIVE_PACKAGES_S3_ENDPOINT names one, with NATIVE_PACKAGES_S3_BUCKET,
# NATIVE_PACKAGES_S3_REGION and the AWS_ACCESS_KEY_ID and
# AWS_SECRET_ACCESS_KEY it accepts.
class BucketTest < Minitest::Test
  LIB = File.expand_path("../lib", __dir__)
  EXE = File.expand_path("../exe/native-packages", __dir__)
  CREDENTIALS = { access: ENV.fetch(NativePackages::Bucket::ACCESS, "test-access"), secret: ENV.fetch(NativePackages::Bucket::SECRET, "test-secret") }.freeze

  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-bucket-test-"))
    @server = ENV["NATIVE_PACKAGES_S3_ENDPOINT"] ? nil : FakeS3.new("packages")
    @endpoint = ENV.fetch("NATIVE_PACKAGES_S3_ENDPOINT") { @server.endpoint }
    @bucket_name = ENV.fetch("NATIVE_PACKAGES_S3_BUCKET", "packages")
    # A folder of its own, so tests sharing a real bucket stay apart.
    @prefix = "test-#{SecureRandom.hex(4)}"
    @old_epoch = ENV["SOURCE_DATE_EPOCH"]
    @old_path = ENV["PATH"]
    ENV["SOURCE_DATE_EPOCH"] = "1767225600"
  end

  def teardown
    @server&.stop
    ENV["SOURCE_DATE_EPOCH"] = @old_epoch
    ENV["PATH"] = @old_path
    ENV.delete(NativePackages::OpenPGP::KEY)
    ENV.delete(NativePackages::Bucket::ACCESS)
    ENV.delete(NativePackages::Bucket::SECRET)
    FileUtils.remove_entry(@root)
  end

  def settings(folder, **extra)
    region = ENV["NATIVE_PACKAGES_S3_REGION"] ? { "region" => ENV["NATIVE_PACKAGES_S3_REGION"] } : {}
    { "endpoint" => @endpoint, "name" => @bucket_name, "prefix" => "#{@prefix}/#{folder}", **region }.merge(extra)
  end
  def bucket(folder = "apt", **extra) = NativePackages::Bucket.new(settings(folder, **extra), **CREDENTIALS)
  def fake! = (skip "inspects FakeS3's records" unless @server)

  def project(name, version, formats: %w[deb archlinux], keep: 3, content: name, beta: false)
    skip "requires gpg" unless OpenPGPTestKey.available?
    directory = @root / "#{name}-#{version}-#{SecureRandom.hex(2)}"
    (directory / "payload").mkpath
    (directory / "payload/#{name}.txt").write("#{content}\n")
    repository = ->(folder) { { "url" => "https://example.org/#{folder}", "name" => "example", "keep" => keep,
      "signing_key" => OpenPGPTestKey.key.first, "bucket" => settings(folder, "lock_timeout" => 120), **(beta ? { "beta" => true } : {}) } }
    data = { "schema" => 1, "tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "nfpm" => { "name" => name, "maintainer" => "Test <test@example.org>", "description" => name, "license" => "MIT",
        "contents" => [{ "src" => "@PAYLOAD@/#{name}.txt", "dst" => "/usr/share/#{name}/#{name}.txt" }] },
      "targets" => { "linux-amd64" => { "kind" => "data", "platform" => "linux", "arch" => "amd64", "formats" => formats,
        "input" => { "local" => "payload", "kind" => "directory" } } },
      "apt" => repository.call("apt"), "pacman" => repository.call("arch") }
    data["dnf"] = repository.call("rpm") if formats.include?("rpm")
    data["release"] = { "prereleases" => true } if beta
    (directory / "native-packages.yaml").write(YAML.dump(data))
    build = NativePackages::Build.new(NativePackages::Configuration.new(directory / "native-packages.yaml"))
    missing = %w[nfpm readelf bsdtar].reject { |tool| build.available?(tool) }
    skip "requires #{missing.join(', ')}" unless missing.empty?
    begin
      build.nfpm_version
    rescue NativePackages::Error => error
      skip "requires a working nFPM #{NativePackages::Configuration::NFPM_VERSION}: #{error.message}"
    end
    capture_io { build.run_build(value: version, output: directory / "dist") }
    [build, directory / "dist"]
  end

  def environment
    { NativePackages::OpenPGP::KEY => OpenPGPTestKey.key.last, NativePackages::Bucket::ACCESS => CREDENTIALS[:access],
      NativePackages::Bucket::SECRET => CREDENTIALS[:secret] }
  end

  def publish(build, output, destinations = %w[apt pacman])
    ENV.update(environment)
    capture_io { build.publish(output, destinations) }
  end

  # Without createrepo_c installed, a stand-in writes repomd.xml and one
  # metadata file named after its checksum, as createrepo_c does.
  def createrepo
    return if Object.new.extend(NativePackages::Support).available?("createrepo_c")
    bin = @root / "bin"
    bin.mkpath
    (bin / "createrepo_c").write(<<~SH)
      #!/bin/sh
      for last; do :; done
      rm -rf "$last/repodata"
      mkdir -p "$last/repodata"
      ls "$last/packages" > "$last/repodata/repomd.xml"
      ls "$last/packages" | gzip -n > "$last/repodata/#{'0' * 64}-primary.xml.gz"
    SH
    (bin / "createrepo_c").chmod(0o755)
    ENV["PATH"] = "#{bin}#{File::PATH_SEPARATOR}#{@old_path}"
  end

  def read(folder, relative) = bucket(folder).get("#{@prefix}/#{folder}/#{relative}")&.first

  def listed(folder) = bucket(folder).list.keys.map { |key| key.delete_prefix("#{@prefix}/#{folder}/") }.sort

  def pacman_entries
    archive = read("arch", "x86_64/example.db") or return []
    Gem::Package::TarReader.new(StringIO.new(Zlib.gunzip(archive))).map(&:full_name).grep(%r{/desc\z}).sort
  end

  def test_lists_every_page_and_unescapes_keys
    fake!
    server = FakeS3.new("packages", page: 2)
    keys = ["#{@prefix}/apt/a&b.txt", "#{@prefix}/apt/b c.txt", "#{@prefix}/apt/c+d.txt", "#{@prefix}/apt/d.txt", "#{@prefix}/other.txt"]
    keys.each { |key| server.store(key, key) }
    found = NativePackages::Bucket.new(settings("apt", "endpoint" => server.endpoint), **CREDENTIALS).list
    assert_equal keys.first(4), found.keys.sort
    assert_equal [keys.first.bytesize, Digest::MD5.hexdigest(keys.first)], found.fetch(keys.first)
  ensure
    server&.stop
  end

  def test_the_lock_is_exclusive_and_a_stale_one_is_broken
    other = bucket("apt", "lock_timeout" => 0)
    held = JSON.generate("owner" => "another run", "created" => Time.now.utc.iso8601, "token" => "theirs")
    assert other.put("#{@prefix}/apt/.lock", held, content_type: "application/json", cache_control: "no-store", create: true)
    refute other.put("#{@prefix}/apt/.lock", held, content_type: "application/json", cache_control: "no-store", create: true)
    error = assert_raises(NativePackages::Error) { capture_io { other.locked { flunk "ran without the lock" } } }
    assert_includes error.message, "is locked by another run since"
    other.delete("#{@prefix}/apt/.lock")
    stale = JSON.generate("owner" => "a dead run", "created" => (Time.now.utc - 3600).iso8601, "token" => "theirs")
    other.put("#{@prefix}/apt/.lock", stale, content_type: "application/json", cache_control: "no-store")
    ran = false
    _, stderr = capture_io { other.locked { ran = JSON.parse(read("apt", ".lock")).fetch("token") != "theirs" } }
    assert ran, "the block runs holding a lock of its own"
    assert_includes stderr, "WARNING: breaking the lock on #{@bucket_name}/#{@prefix}/apt, held by a dead run"
    assert_nil read("apt", ".lock"), "the lock is released"
  end

  def test_uploads_packages_before_indexes_with_cache_headers
    createrepo
    build, output = project("first-app", "1.0.0", formats: %w[deb rpm archlinux])
    publish(build, output, %w[apt dnf pacman])
    refute ENV.key?(NativePackages::Bucket::SECRET), "the credentials must not reach later subprocesses"
    assert_includes listed("apt"), "pool/main/f/first-app/first-app_1.0.0_amd64.deb"
    assert_includes listed("apt"), "dists/stable/InRelease"
    refute_includes listed("apt"), ".lock"
    assert_includes read("apt", ".published"), "  pool/main/f/first-app/first-app_1.0.0_amd64.deb\n"
    assert_equal ["x86_64/example.db", "x86_64/example.db.sig", "x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst"],
      listed("arch") & ["x86_64/example.db", "x86_64/example.db.sig", "x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst"]
    {
      ["apt", "pool/main/f/first-app/first-app_1.0.0_amd64.deb"] => ["application/vnd.debian.binary-package", NativePackages::HostedRepository::IMMUTABLE],
      ["arch", "x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst"] => ["application/zstd", NativePackages::HostedRepository::IMMUTABLE],
      ["arch", "x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst.sig"] => ["application/pgp-signature", NativePackages::HostedRepository::IMMUTABLE],
      ["rpm", "packages/first-app-1.0.0-1.x86_64.rpm"] => ["application/x-rpm", NativePackages::HostedRepository::IMMUTABLE],
      ["apt", "dists/stable/main/binary-amd64/Packages"] => ["text/plain; charset=utf-8", NativePackages::HostedRepository::MUTABLE],
      ["apt", "dists/stable/InRelease"] => ["text/plain; charset=utf-8", NativePackages::HostedRepository::MUTABLE],
      ["apt", "dists/stable/Release.gpg"] => ["application/pgp-signature", NativePackages::HostedRepository::MUTABLE],
      ["apt", "example.gpg"] => ["application/pgp-keys", NativePackages::HostedRepository::MUTABLE],
      ["arch", "x86_64/example.db"] => ["application/gzip", NativePackages::HostedRepository::MUTABLE],
      ["rpm", "repodata/repomd.xml"] => ["application/xml", NativePackages::HostedRepository::MUTABLE],
      ["rpm", "repodata/repomd.xml.asc"] => ["application/pgp-signature", NativePackages::HostedRepository::MUTABLE]
    }.each do |(folder, relative), (type, cache)|
      assert_equal({ "content-type" => type, "cache-control" => cache }, bucket(folder).head("#{@prefix}/#{folder}/#{relative}"), relative)
    end
    if @server
      metadata = listed("rpm").grep(%r{\Arepodata/\h{64}-})
      refute_empty metadata
      assert_equal NativePackages::HostedRepository::IMMUTABLE, @server.objects.fetch("#{@prefix}/rpm/#{metadata.first}").cache_control
      order = @server.log.map(&:last)
      position = ->(relative, folder = "apt") { order.index("#{@prefix}/#{folder}/#{relative}") or flunk "#{relative} was not uploaded" }
      assert_operator position.call("pool/main/f/first-app/first-app_1.0.0_amd64.deb"), :<, position.call("dists/stable/main/binary-amd64/Packages")
      assert_operator position.call("dists/stable/main/binary-amd64/Packages"), :<, position.call("dists/stable/InRelease")
      assert_operator position.call(".published"), :<, position.call("dists/stable/main/binary-amd64/Packages")
      assert_operator position.call("x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst.sig", "arch"), :<, position.call("x86_64/example.db", "arch")
      assert_operator position.call(metadata.first, "rpm"), :<, position.call("repodata/repomd.xml", "rpm")
    end
  end

  def test_deletes_pruned_packages_after_the_indexes
    fake!
    build, output = project("first-app", "1.0.0", keep: 1)
    publish(build, output)
    @server.log.clear
    build, output = project("first-app", "2.0.0", keep: 1)
    publish(build, output)
    order = @server.log
    old = ["DELETE", "#{@prefix}/apt/pool/main/f/first-app/first-app_1.0.0_amd64.deb"]
    assert_includes order, old
    assert_operator order.index(["PUT", "#{@prefix}/apt/dists/stable/InRelease"]), :<, order.index(old)
    assert_operator order.index(["PUT", "#{@prefix}/arch/x86_64/example.files.sig"]), :<, order.index(["DELETE", "#{@prefix}/arch/x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst"])
    assert_includes order, ["DELETE", "#{@prefix}/arch/x86_64/first-app-1.0.0-1-x86_64.pkg.tar.zst.sig"]
    refute_includes listed("apt"), "pool/main/f/first-app/first-app_1.0.0_amd64.deb"
    assert_equal ["Package: first-app"], read("apt", "dists/stable/main/binary-amd64/Packages").scan(/^Package: .*$/)
    # Files the bucket already holds are not uploaded again.
    refute_includes order, ["PUT", "#{@prefix}/apt/example.gpg"]
  end

  # Two apps release at the same moment: the second waits for the first's
  # lock, then publishes on top of it, so both are listed.
  def test_two_publishers_at_once_both_end_up_in_the_indexes
    jobs = [project("first-app", "1.0.0"), project("second-app", "2.0.0")].map do |build, output|
      log = output.dirname / "publish.log"
      pid = Process.spawn(environment, RbConfig.ruby, "-I", LIB, EXE, "--config", (output.dirname / "native-packages.yaml").to_s,
        "publish", "--from", output.to_s, "--to", "apt,pacman", out: log.to_s, err: [:child, :out])
      [pid, log]
    end
    jobs.each do |pid, log|
      _, status = Process.wait2(pid)
      assert status.success?, log.read
    end
    assert jobs.any? { |_, log| log.read.include?("Waiting for") }, "one publication waited for the other"
    assert_equal ["Package: first-app", "Package: second-app"], read("apt", "dists/stable/main/binary-amd64/Packages").scan(/^Package: .*$/).sort
    assert_equal %w[first-app-1.0.0-1/desc second-app-2.0.0-1/desc], pacman_entries
    assert_nil read("apt", ".lock")
    assert_nil read("arch", ".lock")
  end

  # The beta channel is a repository of its own in the beta/ folder, with
  # its own lock: the stable publication neither lists nor touches it.
  def test_the_beta_channel_publishes_into_its_own_folder
    build, output = project("first-app", "1.0.0", beta: true)
    publish(build, output)
    build, output = project("first-app", "1.1.0-beta.1", beta: true)
    publish(build, output)
    assert_equal ["Version: 1.0.0"], read("apt", "dists/stable/main/binary-amd64/Packages").scan(/^Version: .*$/)
    assert_equal ["Version: 1.0.0", "Version: 1.1.0~beta.1"], read("apt/beta", "dists/beta/main/binary-amd64/Packages").scan(/^Version: .*$/).sort
    assert_includes listed("apt"), "beta/pool/main/f/first-app/first-app_1.1.0~beta.1_amd64.deb"
    refute listed("apt").any? { |key| key.start_with?("pool/") && key.include?("~") }, "stable never holds a prerelease"
    assert_includes Zlib.gunzip(read("arch/beta", "x86_64/example-beta.db")).b, "first-app-1.1.0beta.1-1/desc".b
    # A stable release afterwards keeps the beta channel's files, and adds itself to both.
    build, output = project("first-app", "1.1.0", beta: true)
    publish(build, output)
    assert_equal ["Version: 1.0.0", "Version: 1.1.0"], read("apt", "dists/stable/main/binary-amd64/Packages").scan(/^Version: .*$/).sort
    assert_equal ["Version: 1.0.0", "Version: 1.1.0", "Version: 1.1.0~beta.1"],
      read("apt/beta", "dists/beta/main/binary-amd64/Packages").scan(/^Version: .*$/).sort
    %w[apt apt/beta arch arch/beta].each { |folder| assert_nil read(folder, ".lock"), folder }
  end

  def test_refuses_to_replace_a_package_in_the_bucket
    build, output = project("first-app", "1.0.0")
    deb = "#{@prefix}/apt/pool/main/f/first-app/first-app_1.0.0_amd64.deb"
    bucket.put(deb, "other bytes", content_type: "application/octet-stream", cache_control: "no-store")
    error = assert_raises(NativePackages::Error) { publish(build, output, %w[apt]) }
    assert_includes error.message, "first-app_1.0.0_amd64.deb is already published with different contents"
    assert_equal "other bytes", read("apt", "pool/main/f/first-app/first-app_1.0.0_amd64.deb")
    assert_nil read("apt", ".lock"), "the lock is released after a failure"
    refute_includes listed("apt"), "dists/stable/InRelease"
  end

  # Caches may hold a package for a year: one deleted from the bucket and
  # published again with other contents would reach users mixed with the old.
  def test_refuses_to_publish_a_package_again_with_other_contents
    build, output = project("first-app", "1.0.0")
    publish(build, output, %w[apt])
    deb = "pool/main/f/first-app/first-app_1.0.0_amd64.deb"
    bucket.delete("#{@prefix}/apt/#{deb}")
    build, output = project("first-app", "1.0.0", content: "changed")
    error = assert_raises(NativePackages::Error) { publish(build, output, %w[apt]) }
    assert_includes error.message, "#{deb} was published before with different contents"
    refute_includes listed("apt"), deb
    assert_nil read("apt", ".lock")
  end

  def test_validation
    base = { "url" => "https://example.org/apt", "signing_key" => "a" * 40, "bucket" => settings("apt") }
    NativePackages::AptRepository.validate("apt" => base)
    [
      [{ "bucket" => settings("apt").merge("endpoint" => "http://example.org") }, "apt.bucket.endpoint"],
      [{ "bucket" => settings("apt").merge("endpoint" => "https://example.org/path") }, "apt.bucket.endpoint"],
      [{ "bucket" => settings("apt").merge("prefix" => "") }, "apt.bucket.prefix"],
      [{ "bucket" => settings("apt").merge("prefix" => "a/../b") }, "apt.bucket.prefix"],
      [{ "bucket" => settings("apt").merge("name" => "A") }, "apt.bucket.name"],
      [{ "bucket" => settings("apt").merge("lock_timeout" => "5m") }, "apt.bucket.lock_timeout"],
      [{ "bucket" => settings("apt").merge("key" => "secret") }, "apt.bucket: unknown fields key"],
      [{ "bucket" => nil }, "apt.directory"]
    ].each do |change, message|
      error = assert_raises(NativePackages::Error) { NativePackages::AptRepository.validate("apt" => base.merge(change).compact) }
      assert_includes error.message, message
    end
    error = assert_raises(NativePackages::Error) do
      NativePackages::Bucket.check_overlaps("apt" => base, "pacman" => base.merge("bucket" => settings("apt/arch")))
    end
    assert_includes error.message, "give each repository a prefix of its own"
    assert_nil NativePackages::Bucket.check_overlaps("apt" => base, "pacman" => base.merge("bucket" => settings("aptitude")))
    error = assert_raises(NativePackages::Error) { NativePackages::Bucket.new(settings("apt"), access: "", secret: nil) }
    assert_includes error.message, "set AWS_ACCESS_KEY_ID and AWS_SECRET_ACCESS_KEY"
  end
end
