# frozen_string_literal: true

require "digest"
require "rubygems/package"
require "stringio"
require_relative "hosted_repository"

module NativePackages
  # A signed pacman repository for Arch Linux: a directory per architecture
  # (x86_64/, aarch64/) holds the .pkg.tar.zst files, each with a detached
  # .sig, and the databases pacman reads (REPO.db and REPO.files), written by
  # this class as repo-add writes them, without pacman's own tools. Static
  # hosts serve no symlinks, so REPO.db and REPO.db.tar.gz are two copies of
  # the same file, as are REPO.files and REPO.files.tar.gz. Beside the
  # architectures goes the public key (REPO.asc) for users to trust. With
  # `beta: true`, a second repository in beta/ holds the beta channel, named
  # REPO-beta.
  class PacmanRepository < HostedRepository
    SECTION = "pacman"
    KEYS = (HostedRepository::KEYS + %w[name bucket beta]).freeze
    CHANNELS = true
    # The architecture directories an `any` package goes into when the
    # repository has none yet.
    ARCHITECTURES = %w[x86_64 aarch64].freeze
    # .PKGINFO keys that may repeat, and the desc entries they become.
    LISTS = { "group" => "GROUPS", "license" => "LICENSE", "replaces" => "REPLACES", "conflict" => "CONFLICTS",
      "provides" => "PROVIDES", "depend" => "DEPENDS", "optdepend" => "OPTDEPENDS", "makedepend" => "MAKEDEPENDS",
      "checkdepend" => "CHECKDEPENDS" }.freeze
    PACKAGE = /\.pkg\.tar(?:\.(?:zst|xz|gz|bz2|lz4|lzo|lrz|Z))?\z/

    def self.validate(data)
      settings = data["pacman"]
      return if settings.nil?
      check(settings, "pacman", KEYS)
    end

    # The fields of the package at `path`, from its .PKGINFO: single values
    # as strings, repeatable ones as arrays.
    def self.info(path)
      text = Open3.capture3("bsdtar", "-xOqf", path.to_s, ".PKGINFO", binmode: true).then do |output, error, status|
        raise Error, "#{File.basename(path)} is not a pacman package: #{error.strip}" unless status.success? && !output.empty?
        output.force_encoding(Encoding::UTF_8)
      end
      fields = text.each_line.each_with_object(Hash.new { |hash, key| hash[key] = [] }) do |line, result|
        next if line.start_with?("#") || !line.include?("=")
        key, value = line.split("=", 2).map(&:strip)
        result[key] << value.gsub(/\s+/, " ")
      end
      %w[pkgname pkgver arch].each { |key| raise Error, "#{File.basename(path)}: .PKGINFO has no #{key}" if fields[key].empty? }
      fields.to_h { |key, values| [key, LISTS.key?(key) || key == "backup" ? values : values.last] }
    end

    # The files the package installs, as repo-add lists them.
    def self.contents(path)
      output, error, status = Open3.capture3("bsdtar", "--exclude=^.*", "-tf", path.to_s, binmode: true)
      raise Error, "#{File.basename(path)} could not be listed: #{error.strip}" unless status.success?
      output.force_encoding(Encoding::UTF_8).lines.map(&:chomp).reject(&:empty?).uniq.sort_by(&:b)
    end

    # pacman's version order (vercmp): -1, 0 or 1.
    def self.compare(left, right)
      return 0 if left == right
      left, right = [left, right].map do |version|
        epoch, rest = version.match?(/\A\d*:/) ? version.split(":", 2) : ["0", version]
        upstream, _, release = rest.include?("-") ? rest.rpartition("-") : [rest, nil, nil]
        [epoch.empty? ? "0" : epoch, upstream, release]
      end
      order = compare_part(left[0], right[0]).nonzero? || compare_part(left[1], right[1])
      return order unless order.zero? && left[2] && right[2]
      compare_part(left[2], right[2])
    end

    # Whether `pkgver` is a prerelease: native-packages writes 1.2.3-beta.1
    # as 1.2.3beta.1, which pacman sorts before 1.2.3, and stable versions
    # hold digits and dots alone.
    def self.prerelease?(pkgver)
      upstream = pkgver.sub(/\A\d*:/, "")
      upstream = upstream.rpartition("-").first if upstream.include?("-")
      upstream.match?(/[A-Za-z]/)
    end

    # libalpm's rpmvercmp, which differs from RPM's: no special tilde or
    # caret, a letter suffix sorts before the bare version (1.0a < 1.0), and
    # a longer separator wins.
    def self.compare_part(left, right)
      return 0 if left == right
      one, two = left, right
      until one.empty? || two.empty?
        separators = [one[/\A[^A-Za-z0-9]*/].length, two[/\A[^A-Za-z0-9]*/].length]
        one, two = one[separators[0]..], two[separators[1]..]
        break if one.empty? || two.empty?
        return separators[0] < separators[1] ? -1 : 1 unless separators[0] == separators[1]
        numeric = one.match?(/\A\d/)
        pattern = numeric ? /\A\d+/ : /\A[A-Za-z]+/
        mine, theirs = one[pattern], two[pattern]
        # A number is newer than letters.
        return numeric ? 1 : -1 unless theirs
        order = if numeric
          a, b = [mine, theirs].map { |number| number.sub(/\A0+/, "") }
          (a.length <=> b.length).nonzero? || (a <=> b)
        else
          mine <=> theirs
        end
        return order unless order.zero?
        one, two = one[mine.length..], two[theirs.length..]
      end
      return 0 if one.empty? && two.empty?
      # A remaining letter never beats the end.
      (one.empty? && !two.match?(/\A[A-Za-z]/)) || one.match?(/\A[A-Za-z]/) ? -1 : 1
    end

    def publish(packages, secret: nil, passphrase: nil)
      raise Error, "the build contains no Arch packages to publish --to pacman" if packages.empty?
      raise Error, "install bsdtar (libarchive) to publish --to pacman" unless available?("bsdtar")
      infos = packages.to_h { |path| [path, self.class.info(path)] }
      infos.each { |path, info| check_channel(path, info.fetch("pkgver"), self.class.prerelease?(info.fetch("pkgver"))) }
      present = published.map { |path| path.dirname.basename.to_s }.uniq
      built = infos.values.map { |info| info.fetch("arch") } - ["any"]
      architectures = (present | built).then { |found| found.empty? ? ARCHITECTURES : found }
      remaining = nil
      signer(secret: secret, passphrase: passphrase).session do |signing|
        infos.each do |path, info|
          (info.fetch("arch") == "any" ? architectures : [info.fetch("arch")]).each do |architecture|
            destination = directory / architecture / path.basename
            place(path, destination)
            signature = Pathname.new("#{destination}.sig")
            signing.detach_sign(destination, signature, armor: false) unless signature.exist?
          end
        end
        # Indexes cover every package in the directory, not only this build's.
        entries = published.to_h do |path|
          info = self.class.info(path)
          [path, [[path.dirname.basename.to_s, info.fetch("pkgname")], info.fetch("pkgver"), info]]
        end
        remaining = prune(entries) { |left, right| self.class.compare(left, right) }
        (entries.keys - remaining.keys).each do |path|
          signature = Pathname.new("#{path}.sig")
          signature.delete if signature.exist?
        end
        # pacman reads one version of each package from a database, the first
        # it finds, so the databases list only the newest: the older files
        # stay beside it for downgrades, as `keep` says.
        newest = remaining.group_by { |_, details| details.first }.values.to_h do |versions|
          versions.max { |left, right| self.class.compare(left.last[1], right.last[1]) }
        end
        newest.group_by { |path, _| path.dirname }.sort.each do |folder, rows|
          write_databases(folder, rows.to_h, signing)
        end
        write(directory / "#{repository}.asc", signing.public_key(armor: true))
      end
      puts "Published #{remaining.length} package#{"s" unless remaining.length == 1} to #{directory}. Install with:", *instructions(infos.values.map { |info| info.fetch("pkgname") }.uniq).map { |line| "  #{line}" }
    end

    # Packages and their signatures, which are written once; the databases
    # change.
    def immutable = published.flat_map { |path| [path, Pathname.new("#{path}.sig")] }.select(&:file?)

    def entry_points = Pathname.glob(directory / "*/#{repository}.{db,files}{,.tar.gz}{,.sig}").sort

    def instructions(packages = [name])
      fingerprint = OpenPGP.fingerprint(settings.fetch("signing_key"), "signing_key")
      ["curl -fsSL #{url}/#{repository}.asc | sudo pacman-key --add -",
        "sudo pacman-key --lsign-key #{fingerprint}",
        "printf '\\n[#{repository}]\\nSigLevel = Required\\nServer = #{url}/$arch\\n' | sudo tee -a /etc/pacman.conf",
        "sudo pacman -Syu #{packages.join(' ')}"]
    end

    private

    # Every package in the directory, whichever project published it.
    def published = Pathname.glob(directory / "*/*.pkg.tar*").select { |path| PACKAGE.match?(path.basename.to_s) }.sort

    # REPO.db and REPO.files in `folder`, as gzip-compressed tar archives,
    # each signed and written twice: once under each name pacman may ask for.
    def write_databases(folder, entries, signing)
      rows = entries.map { |path, (_, _, info)| [path, info, desc(path, info)] }.sort_by { |_, info, _| [info.fetch("pkgname"), info.fetch("pkgver")] }
      databases = {
        "db" => rows.map { |_, info, text| [entry(info), { "desc" => text }] },
        "files" => rows.map { |path, info, text| [entry(info), { "desc" => text, "files" => "%FILES%\n#{self.class.contents(path).map { |line| "#{line}\n" }.join}" }] }
      }
      databases.each do |kind, members|
        archive = gzip(tar(members))
        base = folder / "#{repository}.#{kind}"
        write(base, archive)
        signing.detach_sign(base, Pathname.new("#{base}.sig"), armor: false)
        write(Pathname.new("#{base}.tar.gz"), archive)
        write(Pathname.new("#{base}.tar.gz.sig"), Pathname.new("#{base}.sig").binread)
      end
    end

    def entry(info) = "#{info.fetch('pkgname')}-#{info.fetch('pkgver')}"

    # The package's desc entry, in repo-add's order. Signatures are served
    # beside the packages rather than embedded, as repo-add does by default.
    def desc(path, info)
      fields = [["FILENAME", path.basename.to_s], ["NAME", info["pkgname"]], ["BASE", info["pkgbase"]], ["VERSION", info["pkgver"]],
        ["DESC", info["pkgdesc"]], ["GROUPS", info["group"]], ["CSIZE", path.size.to_s], ["ISIZE", info["size"]],
        ["SHA256SUM", Digest::SHA256.file(path).hexdigest], ["URL", info["url"]], ["LICENSE", info["license"]], ["ARCH", info["arch"]],
        ["BUILDDATE", info["builddate"]], ["PACKAGER", info["packager"]], ["REPLACES", info["replaces"]], ["CONFLICTS", info["conflict"]],
        ["PROVIDES", info["provides"]], ["DEPENDS", info["depend"]], ["OPTDEPENDS", info["optdepend"]],
        ["MAKEDEPENDS", info["makedepend"]], ["CHECKDEPENDS", info["checkdepend"]]]
      fields.filter_map do |key, value|
        values = Array(value)
        next if values.empty? || values.first.to_s.empty?
        "%#{key}%\n#{values.map { |line| "#{line}\n" }.join}\n"
      end.join
    end

    # A tar archive of one directory per package, holding its entries.
    def tar(members)
      io = StringIO.new("".b)
      Gem::Package::TarWriter.new(io) do |writer|
        members.each do |folder, files|
          writer.mkdir(folder, 0o755)
          files.each do |file, text|
            bytes = text.b
            writer.add_file_simple("#{folder}/#{file}", 0o644, bytes.bytesize) { |stream| stream.write(bytes) }
          end
        end
      end
      io.string
    end
  end
end
