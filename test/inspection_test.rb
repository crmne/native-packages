# frozen_string_literal: true

require "minitest/autorun"
require "native_packages"
require "tmpdir"

# A binary's RPM depends on the libraries it links by their soname
# capabilities, which Fedora and openSUSE both provide under their own
# package names; its DEB names Debian's packages.
class InspectionTest < Minitest::Test
  def test_rpm_depends_on_sonames_and_deb_on_packages
    Dir.mktmpdir("native-packages-inspection-") do |dir|
      root = Pathname.new(dir)
      inspection = NativePackages::Inspection.new(root)
      skip "needs a C compiler and readelf" unless system("command -v cc readelf >/dev/null 2>&1")
      (root / "main.c").write("int main(void) { return 0; }\n")
      (root / "payload").mkpath
      system("cc", (root / "main.c").to_s, "-o", (root / "payload" / "app").to_s, "-Wl,--no-as-needed", "-lgcc_s", exception: true)
      machine = (root / "payload" / "app").binread(20).byteslice(18, 2).unpack1("S<")
      skip "needs amd64 or arm64" unless [62, 183].include?(machine)
      target = { "platform" => "linux", "arch" => machine == 62 ? "amd64" : "arm64", "libc" => "glibc" }
      package = { "contents" => [{ "src" => "payload/app", "dst" => "/usr/bin/app" }] }
      inspection.check(package, target, "rpm")
      inspection.check(package, target, "deb")
      rpm = package.dig("overrides", "rpm", "depends")
      deb = package.dig("overrides", "deb", "depends")
      assert_includes rpm, "libgcc_s.so.1()(64bit)"
      assert(rpm.none? { |value| value == "libgcc" }, "a Fedora package name: #{rpm}")
      assert(rpm.any? { |value| value.start_with?("glibc >= ") }, rpm.inspect)
      assert_includes deb, "libgcc-s1"
    end
  end

  def test_a_mapping_still_names_an_rpm_package
    Dir.mktmpdir("native-packages-inspection-") do |dir|
      root = Pathname.new(dir)
      skip "needs a C compiler and readelf" unless system("command -v cc readelf >/dev/null 2>&1")
      (root / "main.c").write("int main(void) { return 0; }\n")
      (root / "payload").mkpath
      system("cc", (root / "main.c").to_s, "-o", (root / "payload" / "app").to_s, "-Wl,--no-as-needed", "-lgcc_s", exception: true)
      machine = (root / "payload" / "app").binread(20).byteslice(18, 2).unpack1("S<")
      skip "needs amd64 or arm64" unless [62, 183].include?(machine)
      target = { "platform" => "linux", "arch" => machine == 62 ? "amd64" : "arm64", "libc" => "glibc" }
      package = { "contents" => [{ "src" => "payload/app", "dst" => "/usr/bin/app" }] }
      NativePackages::Inspection.new(root, "libgcc_s.so.1" => { "rpm" => "my-libgcc" }).check(package, target, "rpm")
      assert_includes package.dig("overrides", "rpm", "depends"), "my-libgcc"
    end
  end
end
