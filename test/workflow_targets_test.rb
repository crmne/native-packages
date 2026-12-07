# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"

class WorkflowTargetsTest < Minitest::Test
  def setup
    @root = Pathname.new(Dir.mktmpdir("native-packages-workflow-"))
    @workflow = YAML.safe_load_file(File.expand_path("../.github/workflows/package.yml", __dir__), aliases: true)
  end

  def teardown
    FileUtils.remove_entry(@root)
  end

  def test_configuration_normalizes_known_targets_and_rejects_unknown_input
    config = @root / "project config.yaml"
    config.write(YAML.dump("tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" },
      "targets" => { "linux-amd64" => {}, "linux-arm64" => {}, "macos" => {} }))
    script = @workflow.fetch("jobs").fetch("configuration").fetch("steps").find { |step| step["id"] == "read" }.fetch("run")
    output = @root / "outputs"
    env = { "CONFIG" => config.to_s, "GITHUB_OUTPUT" => output.to_s, "TARGETS" => "linux-arm64, linux-amd64\nlinux-arm64" }
    _stdout, stderr, status = Open3.capture3(env, "bash", "-e", "-c", script, chdir: @root)
    assert status.success?, stderr
    assert_includes output.read, "targets=linux-amd64,linux-arm64\n"
    _stdout, stderr, status = Open3.capture3(env.merge("TARGETS" => "missing"), "bash", "-e", "-c", script, chdir: @root)
    refute status.success?
    assert_includes stderr, "unknown targets: missing"
  end

  def test_build_and_publish_steps_pass_the_same_target_arguments
    bin = @root / "bin"
    bin.mkpath
    (bin / "native-packages").write("#!#{RbConfig.ruby}\nrequire 'json'\nFile.write(ENV.fetch('CAPTURE'), ARGV.to_json)\n")
    File.chmod(0o755, bin / "native-packages")
    steps = @workflow.fetch("jobs").fetch("packages").fetch("steps")
    names = ["Build packages from published release", "Build packages from local artifacts", "Attach packages to GitHub release"]
    ["", "linux-amd64,linux-arm64"].each do |targets|
      names.each do |name|
        script = steps.find { |step| step["name"] == name }.fetch("run")
        capture = @root / "argv.json"
        env = { "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}", "CAPTURE" => capture.to_s,
          "TARGETS" => targets, "CONFIG" => "project config.yaml", "VERSION" => "v1.2.3" }
        _stdout, stderr, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", script, chdir: @root)
        assert status.success?, stderr
        argv = JSON.parse(capture.read)
        assert_equal ["--config", "project config.yaml"], argv.first(2)
        actual = argv.each_index.filter_map { |index| argv[index + 1] if argv[index] == "--target" }
        assert_equal targets.split(","), actual
      end
    end
  end

  def test_configuration_lists_hosted_repositories_in_a_bucket
    (@root / "packaging").mkpath
    config = @root / "packaging/native-packages.yaml"
    bucket = { "endpoint" => "https://example.r2.cloudflarestorage.com", "name" => "packages", "prefix" => "apt" }
    config.write(YAML.dump("tool" => { "version" => NativePackages::VERSION, "nfpm" => "2.47.0" }, "targets" => { "linux-amd64" => {} },
      "apt" => { "directory" => "../cache/apt", "bucket" => bucket, "beta" => true }, "dnf" => { "directory" => "site/rpm", "beta" => true },
      "pacman" => { "bucket" => bucket.merge("prefix" => "arch") }, "flatpak" => { "repository" => { "bucket" => bucket.merge("prefix" => "flatpak") } }))
    script = @workflow.fetch("jobs").fetch("configuration").fetch("steps").find { |step| step["id"] == "read" }.fetch("run")
    output = @root / "outputs"
    _stdout, stderr, status = Open3.capture3({ "CONFIG" => "packaging/native-packages.yaml", "GITHUB_OUTPUT" => output.to_s, "TARGETS" => "" },
      "bash", "-e", "-c", script, chdir: @root)
    assert status.success?, stderr
    # dnf writes only into a directory, which a runner would lose.
    text = output.read
    assert_includes text, "hosted=apt,pacman,flatpak\nhosted-beta=apt\nhosted-directories<<NATIVE_PACKAGES_DIRECTORIES\ncache/apt\nNATIVE_PACKAGES_DIRECTORIES\n"
  end

  def hosted_step(env)
    bin = @root / "bin"
    bin.mkpath
    (bin / "native-packages").write("#!#{RbConfig.ruby}\nrequire 'json'\nFile.write(ENV.fetch('CAPTURE'), JSON.generate(argv: ARGV, " \
      "passphrase: ENV.key?('NATIVE_PACKAGES_GPG_PASSPHRASE')))\n")
    File.chmod(0o755, bin / "native-packages")
    capture = @root / "hosted.json"
    FileUtils.rm_f(capture)
    script = @workflow.fetch("jobs").fetch("packages").fetch("steps").find { |step| step["name"] == "Publish hosted repositories" }.fetch("run")
    env = { "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}", "CAPTURE" => capture.to_s, "TARGETS" => "linux-amd64",
      "CONFIG" => "config.yaml", "HOSTED" => "apt,pacman", "NATIVE_PACKAGES_GPG_KEY" => "KEY", "NATIVE_PACKAGES_GPG_PASSPHRASE" => "",
      "AWS_ACCESS_KEY_ID" => "id", "AWS_SECRET_ACCESS_KEY" => "secret" }.merge(env)
    stdout, _stderr, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", script, chdir: @root)
    [status, stdout, capture.exist? ? JSON.parse(capture.read) : nil]
  end

  def test_hosted_repositories_publish_after_the_release_assets
    steps = @workflow.fetch("jobs").fetch("packages").fetch("steps").map { |step| step["name"] }
    assert_equal steps.index("Attach packages to GitHub release") + 1, steps.index("Install hosted repository tools")
    step = @workflow.fetch("jobs").fetch("packages").fetch("steps").find { |entry| entry["name"] == "Publish hosted repositories" }
    assert_includes step.fetch("if"), "vars.PUBLISH_HOSTED == 'true'"
    assert_includes step.fetch("if"), "(!contains(inputs.version, '-') || needs.configuration.outputs.hosted-beta != '')"
    status, _stdout, call = hosted_step({})
    assert status.success?
    assert_equal ["--config", "config.yaml", "publish", "--from", "dist/native-packages", "--to", "apt,pacman", "--target", "linux-amd64"], call.fetch("argv")
    refute call.fetch("passphrase"), "an empty passphrase secret is no passphrase"
    status, stdout, call = hosted_step("AWS_SECRET_ACCESS_KEY" => "", "NATIVE_PACKAGES_GPG_KEY" => "")
    refute status.success?
    assert_nil call
    assert_includes stdout, "::error::Set the secrets NATIVE_PACKAGES_GPG_KEY AWS_SECRET_ACCESS_KEY to publish hosted repositories"
    status, stdout, = hosted_step("HOSTED" => "")
    refute status.success?
    assert_includes stdout, "has no apt, dnf, pacman or flatpak.repository section with a bucket"
  end

  # publish refuses every destination but github and the hosted
  # repositories with a beta channel for a prerelease, so the workflow
  # attaches prerelease assets, publishes to those beta channels and
  # nothing else.
  def test_only_the_release_assets_and_beta_channels_publish_for_a_prerelease
    steps = @workflow.fetch("jobs").fetch("packages").fetch("steps").select { |step| step["run"].to_s.include?("publish --from") }
    downstream = steps.reject { |step| step.fetch("run").include?("--to github") }
    assert_equal ["Publish hosted repositories", "Publish AUR recipes", "Publish Homebrew recipe"], downstream.map { |step| step["name"] }
    downstream.each { |step| assert_includes step.fetch("if"), "!contains(inputs.version, '-')", step["name"] }
    attach = steps.find { |step| step["name"] == "Attach packages to GitHub release" }
    refute_includes attach.fetch("if"), "contains(inputs.version"
    status, _stdout, call = hosted_step("VERSION" => "1.3.0-beta.1", "HOSTED" => "apt,dnf,pacman,flatpak", "HOSTED_BETA" => "apt,pacman")
    assert status.success?
    assert_equal %w[--to apt,pacman], call.fetch("argv")[5, 2]
    status, _stdout, call = hosted_step("VERSION" => "1.3.0", "HOSTED" => "apt,dnf,pacman,flatpak", "HOSTED_BETA" => "apt,pacman")
    assert status.success?
    assert_equal %w[--to apt,dnf,pacman,flatpak], call.fetch("argv")[5, 2]
  end

  def homebrew_step(env)
    home = @root / "home"
    bin = @root / "bin"
    [home, bin].each(&:mkpath)
    log = @root / "calls.log"
    FileUtils.rm_f(log)
    { "native-packages" => "", "gh" => "", "git" => "",
      "curl" => "echo '{\"ssh_keys\":[\"ssh-ed25519 AAAAhost\"]}'" }.each do |name, body|
      (bin / name).write("#!/bin/bash\necho \"#{name} $*\" >> #{log}\n#{body}\n")
      File.chmod(0o755, bin / name)
    end
    script = @workflow.fetch("jobs").fetch("packages").fetch("steps")
      .find { |step| step["name"] == "Publish Homebrew recipe" }.fetch("run")
    env = { "PATH" => "#{bin}#{File::PATH_SEPARATOR}#{ENV.fetch('PATH')}", "HOME" => home.to_s,
      "TARGETS" => "", "CONFIG" => "config.yaml", "GH_TOKEN" => "", "HOMEBREW_TAP_SSH_KEY" => "",
      "META_TOKEN" => "meta" }.merge(env)
    _stdout, stderr, status = Open3.capture3(env, "bash", "-e", "-o", "pipefail", "-c", script, chdir: @root)
    [status, stderr, log.exist? ? log.read : "", home]
  end

  def test_homebrew_publishes_with_a_deploy_key_over_ssh
    status, stderr, calls, home = homebrew_step("HOMEBREW_TAP_SSH_KEY" => "PRIVATE KEY")
    assert status.success?, stderr
    assert_equal "PRIVATE KEY\n", (home / ".ssh/homebrew_tap").read
    assert_equal "github.com ssh-ed25519 AAAAhost\n", (home / ".ssh/github_known_hosts").read
    assert_includes calls, "git config --global url.ssh://git@github.com/.insteadOf https://github.com/"
    refute_includes calls, "gh auth"
    assert_includes calls, "native-packages --config config.yaml publish --from dist/native-packages --to homebrew"
  end

  def test_homebrew_falls_back_to_a_token_and_requires_one_credential
    status, stderr, calls, = homebrew_step("GH_TOKEN" => "token")
    assert status.success?, stderr
    assert_includes calls, "gh auth setup-git"
    refute_includes calls, "insteadOf"
    status, stderr, calls, = homebrew_step({})
    refute status.success?
    assert_includes stderr, "HOMEBREW_TAP_SSH_KEY"
    refute_includes calls, "native-packages"
  end
end
