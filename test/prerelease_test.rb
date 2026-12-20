# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"

class PrereleasePackagingTest < Minitest::Test
  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-preview-"))
    (@root / "payload").mkpath
    (@root / "payload/notice.txt").write("test data\n")
    @data = { "schema" => 1, "tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "nfpm" => { "name" => "preview-fixture", "maintainer" => "Tests <test@example.org>", "description" => "Fixture", "license" => "MIT",
        "contents" => [{ "src" => "@PAYLOAD@/notice.txt", "dst" => "/usr/share/preview-fixture/notice.txt" }] },
      "targets" => { "linux" => { "platform" => "linux", "arch" => "amd64", "kind" => "data", "formats" => %w[deb rpm],
        "input" => { "kind" => "directory", "local" => "payload" } } },
      "release" => { "repository" => "example/preview-fixture" } }
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def builder
    (@root / "native-packages.yaml").write(YAML.dump(@data))
    NativePackages::Build.new(NativePackages::Configuration.new(@root / "native-packages.yaml"))
  end

  def test_prereleases_require_explicit_opt_in_and_preserve_strict_legacy_versions
    assert_raises(NativePackages::Error) { builder.version("1.2.3-alpha.1", nil) }
    @data["release"]["prereleases"] = true
    build = builder
    %w[alpha beta rc].each { |channel| assert_equal "1.2.3-#{channel}.2", build.version("v1.2.3-#{channel}.2", nil) }
    %w[1.2.3-alpha.0 1.2.3-alpha.01 1.2.3-preview.1 1.2.3-alpha.1+private 01.2.3-alpha.1].each do |version|
      assert_raises(NativePackages::Error) { build.version(version, nil) }
    end
    assert_raises(NativePackages::Error) { build.project.version_arg("1.2.3-alpha.1") }
    assert_raises(NativePackages::Error) { build.version("1.2.3-alpha.1", "v1.2.3-alpha.2") }
    @data["release"]["prereleases"] = "true"
    assert_raises(NativePackages::Error) { builder.configuration.validate }
  end

  # A prerelease builds from the stable release's configuration: the formats
  # prereleases are not built as and the downstream recipes are left out,
  # and the build says so, so no second configuration is needed.
  def test_prerelease_leaves_other_formats_and_recipes_to_stable_releases
    @data["release"]["prereleases"] = true
    @data["targets"]["linux"]["formats"] = %w[deb archlinux apk]
    (@root / "recipe.txt").write("@VERSION@\n")
    @data["templates"] = { "recipe.txt" => "recipe.txt" }
    plan = JSON.parse(capture_io { builder.run_build(value: "1.2.3-alpha.1", dry_run: true) }.first)
    assert_equal ["deb"], plan.fetch("targets").fetch("linux").fetch("formats")
    assert_equal "skipped", plan.fetch("recipes")
    assert_equal "Prerelease 1.2.3-alpha.1: no archlinux, apk packages or downstream recipes, which stable releases build",
      builder.configuration.prerelease_skips("1.2.3-alpha.1")
    stable = JSON.parse(capture_io { builder.run_build(value: "1.2.3", dry_run: true) }.first)
    assert_equal %w[deb archlinux apk], stable.fetch("targets").fetch("linux").fetch("formats")
    assert_equal "included", stable.fetch("recipes")
    assert_nil builder.configuration.prerelease_skips("1.2.3")
    # Arch packages once they have a beta channel to go to.
    @data["pacman"] = { "url" => "https://example.org/arch", "name" => "fixture", "signing_key" => "0123456789ABCDEF0123456789ABCDEF01234567",
      "directory" => "repo/arch", "beta" => true }
    plan = JSON.parse(capture_io { builder.run_build(value: "1.2.3-alpha.1", dry_run: true) }.first)
    assert_equal %w[deb archlinux], plan.fetch("targets").fetch("linux").fetch("formats")
    @data.delete("pacman")
    # Nothing a prerelease is built as: an error, not an empty build.
    @data["targets"]["linux"]["formats"] = %w[apk]
    assert_includes assert_raises(NativePackages::Error) { builder.run_build(value: "1.2.3-alpha.1", dry_run: true) }.message, "prereleases are built as"
    assert_includes assert_raises(NativePackages::Error) { builder.run_build(value: "1.2.3-alpha.1", formats: ["apk"], dry_run: true) }.message, "prereleases are built as"
    refute_path_exists @root / "dist"
  end

  def test_real_prerelease_from_a_configuration_with_recipes_has_none
    @data["release"]["prereleases"] = true
    @data["targets"]["linux"]["formats"] = %w[deb apk]
    (@root / "recipe.txt").write("@VERSION@\n")
    @data["templates"] = { "recipe.txt" => "recipe.txt" }
    build = builder
    skip "requires nfpm and bsdtar" unless %w[nfpm bsdtar].all? { |tool| build.available?(tool) }
    output = @root / "preview"
    _, said = capture_io { build.run_build(value: "1.2.3-alpha.1", output: output) }
    assert_includes said, "no apk packages or downstream recipes"
    manifest = build.verify(output)
    assert_equal({ "linux" => ["deb"] }, manifest.fetch("targets"))
    assert_equal ["deb"], manifest.fetch("packages").map { |entry| entry.fetch("format") }
    refute_path_exists output / "recipes/recipe.txt"
    assert_empty Pathname.glob(output / "*-packaging.tar.xz")
    # A recipe slipped into the build is refused, never staged.
    (output / "recipes/recipe.txt").write("1.2.3-alpha.1\n")
    manifest["files"]["recipes/recipe.txt"] = build.sha256(output / "recipes/recipe.txt")
    (output / "build.json").write(JSON.pretty_generate(manifest) + "\n")
    assert_includes assert_raises(NativePackages::Error) { build.verify(output) }.message, "prerelease build holds recipes"
  end

  def test_deferred_prerelease_with_stable_recipes_finalizes_without_them
    @data["release"]["prereleases"] = true
    (@root / "recipe.txt").write("@VERSION@\n")
    @data["templates"] = { "recipe.txt" => "recipe.txt" }
    build = builder
    skip "requires nfpm" unless build.available?("nfpm")
    output = @root / "deferred"
    capture_io { build.run_build(value: "1.2.3-alpha.1", output: output, defer_recipes: true) }
    assert_equal "deferred", build.verify(output, complete: false).fetch("recipes").fetch("state")
    refute_path_exists output / "recipes"
    assert_includes assert_raises(NativePackages::Error) { build.publish(output, ["github"]) }.message, "recipes are deferred"
    capture_io { build.aggregate([output], output: @root / "final", finalize_recipes: true) }
    final = build.verify(@root / "final")
    refute final.key?("recipes")
    refute_path_exists @root / "final/recipes/recipe.txt"
    assert_empty Pathname.glob(@root / "final/*-packaging.tar.xz")
  end

  def test_real_deb_rpm_keep_preview_version_and_verify_before_upload
    @data["release"]["prereleases"] = true
    build = builder
    skip "requires nfpm and bsdtar" unless %w[nfpm bsdtar].all? { |tool| build.available?(tool) }
    output = @root / "preview"
    capture_io { build.run_build(value: "1.2.3-alpha.1", output: output) }
    manifest = build.verify(output)
    assert_equal "1.2.3-alpha.1", manifest.fetch("version")
    packages = manifest.fetch("packages").to_h { |entry| [entry.fetch("format"), output / entry.fetch("path")] }
    assert_includes packages.fetch("rpm").basename.to_s, "1.2.3~alpha.1"
    control = @root / "control"
    control.mkpath
    build.capture("bsdtar", "-xf", packages.fetch("deb"), "-C", control)
    archive = Pathname.glob(control / "control.tar*").fetch(0)
    assert_includes build.capture("bsdtar", "-xOf", archive, "./control"), "Version: 1.2.3~alpha.1"
    calls = []
    marked = "false"
    build.define_singleton_method(:capture) { |*args, **| calls << args; marked }
    build.define_singleton_method(:run) { |*args, **| calls << args }
    assert_includes assert_raises(NativePackages::Error) { build.publish(output, ["github"]) }.message, "marked prerelease"
    refute calls.any? { |args| args.include?("upload") }
    marked = "true"
    build.publish(output, ["github"])
    upload = calls.find { |args| args.include?("upload") }
    assert_equal "v1.2.3-alpha.1", upload[3]
    packages.fetch("deb").write("tampered")
    calls.clear
    assert_raises(NativePackages::Error) { build.publish(output, ["github"]) }
    assert_empty calls
  end
end
