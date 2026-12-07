# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"
require_relative "openpgp_helper"
require_relative "s3_helper"

class FlatpakRepositoryTest < Minitest::Test
  ID = "org.example.SampleApp"

  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-flatpak-repository-test-"))
    @payload = @root / "payload"
    @payload.mkpath
    @data = { "schema" => 1, "tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "nfpm" => { "name" => "sample-app", "maintainer" => "Test <test@example.org>", "description" => "Sample app", "license" => "MIT",
        "contents" => [{ "src" => "@PAYLOAD@/sample-app", "dst" => "/usr/bin/sample-app", "file_info" => { "mode" => 0o755 } }] },
      "targets" => { "linux-amd64" => { "platform" => "linux", "arch" => "amd64", "libc" => "static", "formats" => ["flatpak"],
        "input" => { "local" => "payload", "kind" => "directory" } } },
      "flatpak" => { "id" => ID, "runtime" => "org.freedesktop.Platform", "runtime_version" => "24.08", "command" => "sample-app",
        "runtime_repo" => "https://dl.flathub.org/repo/flathub.flatpakrepo",
        "repository" => { "directory" => "site/flatpak", "url" => "https://example.org/flatpak", "title" => "Sample" } } }
    @old_epoch = ENV["SOURCE_DATE_EPOCH"]
  end

  def teardown
    @server&.stop
    ENV["SOURCE_DATE_EPOCH"] = @old_epoch
    [NativePackages::OpenPGP::KEY, NativePackages::Bucket::ACCESS, NativePackages::Bucket::SECRET].each { |name| ENV.delete(name) }
    FileUtils.remove_entry(@root)
  end

  def configure(root = @root, data = @data)
    (root / "native-packages.yaml").write(YAML.dump(data))
    NativePackages::Build.new(NativePackages::Configuration.new(root / "native-packages.yaml"))
  end

  def build(version, epoch, root: @root, data: @data)
    ENV["SOURCE_DATE_EPOCH"] = epoch.to_s
    build = configure(root, data)
    (root / "payload").mkpath
    (root / "main.c").write("#include <stdio.h>\nint main(void) { puts(\"#{version}\"); return 0; }\n")
    build.capture("cc", "-static", root / "main.c", "-o", root / "payload/sample-app")
    output = root / "dist" / version
    capture_io { build.run_build(value: version, output: output) }
    [build, output]
  end

  # Builds `version` of the app `id` and publishes it into the shared
  # repository in a FakeS3 bucket.
  def release(id, version, epoch)
    skip "requires gpg" unless OpenPGPTestKey.available?
    missing = %w[cc readelf flatpak ostree].reject { |tool| configure.available?(tool) }
    skip "requires #{missing.join(', ')}" unless missing.empty?
    @server ||= FakeS3.new("packages")
    fingerprint, secret = OpenPGPTestKey.key
    data = Marshal.load(Marshal.dump(@data))
    data["nfpm"]["name"] = id.split(".").last.downcase
    data["flatpak"]["id"] = id
    data["flatpak"]["repository"] = { "url" => "https://example.org/flatpak", "name" => "plenty", "title" => "Plenty",
      "signing_key" => fingerprint, "bucket" => { "endpoint" => @server.endpoint, "name" => "packages", "prefix" => "flatpak" } }
    root = @root / "#{id}-#{version}"
    root.mkpath
    build, output = build(version, epoch, root: root, data: data)
    ENV.update(NativePackages::OpenPGP::KEY => secret, NativePackages::Bucket::ACCESS => "access", NativePackages::Bucket::SECRET => "secret")
    capture_io { build.publish(output, ["flatpak"]) }.first
  end

  def bucket_files = @server.objects.keys.map { |key| key.delete_prefix("flatpak/") }.sort

  # Pulls `refs` from a copy of the bucket as a client would, checking the
  # commits' and the summary's signatures with the key in the .flatpakrepo.
  def pull(*refs)
    served = @root / "served"
    FileUtils.rm_rf(served)
    @server.objects.each do |key, item|
      (served / key).dirname.mkpath
      (served / key).binwrite(item.body)
    end
    client = @root / "client"
    FileUtils.rm_rf(client)
    build = configure
    build.capture("ostree", "init", "--mode=bare-user", "--repo=#{client}")
    key = @root / "key.gpg"
    key.binwrite((served / "flatpak/plenty.flatpakrepo").read[/^GPGKey=(.*)$/, 1].unpack1("m"))
    build.capture("ostree", "remote", "add", "--repo=#{client}", "--gpg-import=#{key}", "--set=gpg-verify-summary=true", "plenty", "file://#{served}/flatpak")
    build.capture("ostree", "pull", "--repo=#{client}", "plenty", *refs)
    build.capture("ostree", "fsck", "--repo=#{client}")
  end

  def test_imports_bundles_into_a_signed_repository_with_a_flatpakref
    skip "requires gpg" unless OpenPGPTestKey.available?
    fingerprint, secret = OpenPGPTestKey.key
    @data["flatpak"]["repository"]["signing_key"] = fingerprint
    missing = %w[cc readelf flatpak ostree].reject { |tool| configure.available?(tool) }
    skip "requires #{missing.join(', ')}" unless missing.empty?
    stdout = nil
    [["1.0.0", 1_767_225_600], ["1.1.0", 1_767_312_000], ["1.2.0", 1_767_398_400]].each do |version, epoch|
      build, output = build(version, epoch)
      ENV[NativePackages::OpenPGP::KEY] = secret
      stdout = capture_io { build.publish(output, ["flatpak"]) }.first
    end
    repository = @root / "site/flatpak"
    ref = "app/#{ID}/x86_64/stable"
    log = configure.capture("ostree", "log", "--repo=#{repository}", ref)
    # Bundles carry no history: the ref holds the newest commit alone.
    assert_equal 1, log.scan(/^commit /).length, log
    assert_includes log, "Export org.example.SampleApp"
    assert_includes configure.capture("ostree", "show", "--repo=#{repository}", ref), "Found 1 signature"
    flatpakref = (repository / "#{ID}.flatpakref").read
    assert_includes flatpakref, "[Flatpak Ref]\nName=#{ID}\nBranch=stable\nTitle=Sample\nUrl=https://example.org/flatpak/\n"
    assert_includes flatpakref, "RuntimeRepo=https://dl.flathub.org/repo/flathub.flatpakrepo\n"
    assert_match(/^GPGKey=[A-Za-z0-9+\/=]{40,}$/, flatpakref)
    assert_includes (repository / "sample-app.flatpakrepo").read, "[Flatpak Repo]\nTitle=Sample\nUrl=https://example.org/flatpak/\n"
    assert_includes stdout, "flatpak remote-add --user --if-not-exists sample-app https://example.org/flatpak/sample-app.flatpakrepo"
    assert_includes stdout, "flatpak install --user sample-app #{ID}"
  end

  # Apps release into one repository at different times: each keeps the
  # others' refs and objects, and uploads its objects before the refs and
  # summary that point at them.
  def test_apps_share_a_repository_in_a_bucket
    stdout = release("org.example.First", "1.0.0", 1_767_225_600)
    assert_includes stdout, "flatpak remote-add --user --if-not-exists plenty https://example.org/flatpak/plenty.flatpakrepo"
    assert_includes stdout, "flatpak install --user plenty org.example.First"
    first = @server.objects.fetch("flatpak/refs/heads/app/org.example.First/x86_64/stable").body.strip
    before = bucket_files.grep(%r{\Aobjects/})
    @server.log.clear
    release("org.example.Second", "2.0.0", 1_767_312_000)
    files = bucket_files
    assert_equal first, @server.objects.fetch("flatpak/refs/heads/app/org.example.First/x86_64/stable").body.strip
    assert_includes files, "refs/heads/app/org.example.Second/x86_64/stable"
    assert_empty before - files, "the first app's objects stay"
    assert_empty @server.log.select { |method, key| method == "DELETE" && key.start_with?("flatpak/objects/") }
    refute_includes files, ".lock", "OSTree's lock file stays on the machine, and the bucket's is released"
    %w[config plenty.flatpakrepo org.example.First.flatpakref org.example.Second.flatpakref summary summary.sig].each { |file| assert_includes files, file }
    assert_includes @server.objects.fetch("flatpak/org.example.Second.flatpakref").body, "SuggestRemoteName=plenty\n"
    assert_includes @server.objects.fetch("flatpak/plenty.flatpakrepo").body, "[Flatpak Repo]\nTitle=Plenty\nUrl=https://example.org/flatpak/\n"
    order = @server.log.select { |method, _| method == "PUT" }.map { |_, key| key.delete_prefix("flatpak/") }
    objects = order.grep(%r{\A(?:objects|deltas)/})
    refute_empty objects
    # Only what the second release added: the first app's objects are not uploaded again.
    assert_empty objects & before
    assert_operator order.index(objects.last), :<, order.index("refs/heads/app/org.example.Second/x86_64/stable")
    assert_operator order.index("refs/heads/app/org.example.Second/x86_64/stable"), :<, order.index("summary")
    assert_operator order.index("summary"), :<, order.index("summary.sig")
    {
      "summary" => NativePackages::HostedRepository::MUTABLE, "summary.sig" => NativePackages::HostedRepository::MUTABLE,
      "config" => NativePackages::HostedRepository::MUTABLE, "plenty.flatpakrepo" => NativePackages::HostedRepository::MUTABLE,
      "refs/heads/app/org.example.Second/x86_64/stable" => NativePackages::HostedRepository::MUTABLE,
      objects.first => NativePackages::HostedRepository::IMMUTABLE
    }.each { |file, cache| assert_equal cache, @server.objects.fetch("flatpak/#{file}").cache_control, file }
    assert_equal "application/vnd.flatpak.repo", @server.objects.fetch("flatpak/plenty.flatpakrepo").content_type
    pull("app/org.example.First/x86_64/stable", "app/org.example.Second/x86_64/stable")
  end

  # A static delta to a commit no ref names any more goes one release after
  # the ref moved on, after the summary that no longer lists it.
  def test_drops_deltas_to_replaced_commits_a_release_later
    release("org.example.First", "1.0.0", 1_767_225_600)
    deltas = -> { bucket_files.grep(%r{\Adeltas/[^/]+/[^/]+/superblock\z}).map { |file| NativePackages::FlatpakRepository.delta_target(file.split("/")[1, 2].join) }.sort }
    ref = -> { @server.objects.fetch("flatpak/refs/heads/app/org.example.First/x86_64/stable").body.strip }
    one = ref.call
    assert_equal [one], deltas.call
    # Without the old summary's entries, build-update-repo reads the commit's root directory instead.
    %w[summary summary.sig summary.idx summary.idx.sig].each { |file| @server.objects.delete("flatpak/#{file}") }
    release("org.example.First", "1.1.0", 1_767_312_000)
    two = ref.call
    assert_equal [one, two].sort, deltas.call
    @server.log.clear
    release("org.example.First", "1.2.0", 1_767_398_400)
    assert_equal [two, ref.call].sort, deltas.call
    order = @server.log
    dropped = order.index { |method, key| method == "DELETE" && key.start_with?("flatpak/deltas/") }
    assert dropped, "the delta to the first commit was deleted"
    assert_operator order.index(["PUT", "flatpak/summary"]), :<, dropped
    assert_includes bucket_files, "objects/#{one[0, 2]}/#{one[2..]}.commit", "objects are never deleted"
    pull("app/org.example.First/x86_64/stable")
  end

  def test_validation
    @data["flatpak"]["repository"]["signing_key"] = "b" * 40
    assert configure.configuration.validate
    @data["flatpak"]["repository"]["homepage"] = "http://example.org"
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "flatpak.repository.homepage"
    @data["flatpak"]["repository"].merge!("homepage" => "https://example.org", "keep" => 2)
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "unknown fields keep"
    @data["flatpak"]["repository"] = { "url" => "https://example.org/flatpak", "signing_key" => "b" * 40 }
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "flatpak.repository.directory"
    bucket = { "endpoint" => "https://example.r2.cloudflarestorage.com", "name" => "pkgs", "prefix" => "flatpak" }
    @data["flatpak"]["repository"].merge!("name" => "plenty", "title" => "Plenty", "bucket" => bucket)
    assert configure.configuration.validate
    @data["flatpak"]["repository"]["directory"] = "site/flatpak"
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "a repository in a bucket is published from a temporary copy"
    @data["flatpak"]["repository"].delete("directory")
    @data["apt"] = { "url" => "https://example.org/apt", "signing_key" => "b" * 40, "bucket" => bucket.merge("prefix" => "flatpak/apt") }
    assert_includes assert_raises(NativePackages::Error) { configure.configuration.validate }.message, "give each repository a prefix of its own"
  end
end
