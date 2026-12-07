# frozen_string_literal: true

require "stringio"
require "zlib"
require "set"
require_relative "bucket"
require_relative "openpgp"

module NativePackages
  # A signed package repository that native-packages writes into a directory,
  # such as a GitHub Pages checkout, to be served as static files. Without a
  # bucket, writing is all it does: the release process commits and pushes
  # the directory. With one, publishing takes the bucket's lock, mirrors the
  # repository into the directory, publishes there and uploads the changes.
  class HostedRepository
    include Support
    KEYS = %w[directory url keep signing_key].freeze
    KEEP = 3
    # A repository name: a file name and, for DNF and pacman, a section name.
    NAME = /\A[a-z0-9][a-z0-9_-]*\z/
    # Files that never change once published, and everything else.
    IMMUTABLE = "public, max-age=31536000, immutable"
    MUTABLE = "public, max-age=60"
    # Bucket objects that are not part of the repository's files.
    LOCK = ".lock"
    MANIFEST = ".published"
    # The beta channel's folder inside the repository's: a repository of its
    # own, with its own lock, for repositories that offer one.
    BETA = "beta"
    CHANNELS = false
    TYPES = { ".deb" => "application/vnd.debian.binary-package", ".rpm" => "application/x-rpm", ".zst" => "application/zstd",
      ".xz" => "application/x-xz", ".gz" => "application/gzip", ".xml" => "application/xml", ".sig" => "application/pgp-signature",
      ".asc" => "application/pgp-keys", ".gpg" => "application/pgp-keys", ".sources" => "text/plain; charset=utf-8",
      ".repo" => "text/plain; charset=utf-8", ".db" => "application/gzip", ".files" => "application/gzip" }.freeze
    attr_reader :root, :name, :settings, :directory, :channel

    # Checks the settings shared by every hosted repository, under `label`.
    def self.check(settings, label, keys)
      raise Error, "#{label}: expected a mapping" unless settings.is_a?(Hash)
      unknown = settings.keys - keys
      raise Error, "#{label}: unknown fields #{unknown.join(', ')}" unless unknown.empty?
      if settings.key?("bucket")
        Bucket.check(settings["bucket"], "#{label}.bucket")
        raise Error, "#{label}.directory: expected a directory to keep a copy of the bucket in" if settings.key?("directory") && !(settings["directory"].is_a?(String) && !settings["directory"].empty?)
      else
        raise Error, "#{label}.directory: name the directory to write the repository into" unless settings["directory"].is_a?(String) && !settings["directory"].empty?
      end
      unless settings["url"].is_a?(String) && %r{\Ahttps://[^\s/]+(?:/\S*)?\z}.match?(settings["url"])
        raise Error, "#{label}.url: expected the https:// URL the directory is served at"
      end
      keep = settings.fetch("keep", KEEP)
      raise Error, "#{label}.keep: expected how many versions of each package to keep (1 or more)" unless keep.is_a?(Integer) && keep.positive?
      if settings.key?("beta") && ![true, false].include?(settings["beta"])
        raise Error, "#{label}.beta: expected true or false"
      end
      if settings.key?("name") && !NAME.match?(settings["name"].to_s)
        raise Error, "#{label}.name: use lowercase letters, digits, underscores or hyphens"
      end
      OpenPGP.fingerprint(settings["signing_key"], "#{label}.signing_key")
    end

    # The repository a project's configuration sets up under SECTION.
    def self.for(configuration)
      settings = configuration.data.fetch(self::SECTION) { raise Error, "configure #{self::SECTION} to publish --to #{self::SECTION}" }
      new(settings, root: configuration.root, package: configuration.name)
    end

    # `settings` is the repository's section, with its directory relative to
    # `root`. `package`, the app's package name, is the default repository
    # name; a repository shared by several apps names itself. `channel` is
    # "stable", or BETA for the beta channel's own repository.
    def initialize(settings, root:, package: nil, channel: "stable")
      @root = Pathname.new(root)
      @name = package
      @settings = settings
      @channel = channel
      @directory = settings["directory"] && Pathname.new(settings.fetch("directory")).expand_path(root)
    end

    # Publishes `packages` into the directory, or into the bucket when one
    # is configured, with `signing` (OpenPGP.environment) and `credentials`
    # (Bucket.environment). With `beta: true` set, a stable release goes to
    # the stable and the beta channel, so beta always offers the newest
    # release, and a prerelease to the beta channel alone; without it,
    # prereleases are refused.
    def release(packages, prerelease: false, signing: {}, credentials: {})
      if prerelease && !beta?
        raise Error, "#{self.class::SECTION}: set #{self.class::SECTION}.beta: true to publish prereleases, into a beta channel"
      end
      release_channel(packages, signing, credentials) unless prerelease
      beta.release_channel(packages, signing, credentials) if beta?
    end

    # Whether the repository offers a beta channel.
    def beta? = self.class::CHANNELS && channel == "stable" && settings["beta"] == true

    # The beta channel: a repository of its own in the BETA folder of this
    # one's directory, bucket folder and URL, signed with the same key and
    # named NAME-beta, so it sits beside the stable one on a user's system.
    def beta
      @beta ||= self.class.new(beta_settings, root: root, package: name, channel: BETA)
    end

    # Publishes `packages` into this channel alone.
    def release_channel(packages, signing, credentials)
      return publish(packages, **signing) unless settings["bucket"]
      bucket = Bucket.new(settings.fetch("bucket"), **credentials)
      return synchronize(bucket, packages, signing) if directory
      Dir.mktmpdir("native-packages-repository-") do |copy|
        @directory = Pathname.new(copy)
        synchronize(bucket, packages, signing)
      ensure
        @directory = nil
      end
    end

    # The files that never change once published, which caches may keep.
    def immutable = []

    # The files clients read first, which point at the rest: uploaded last.
    def entry_points = []

    def url = settings.fetch("url").chomp("/")
    def keep = settings.fetch("keep", KEEP)

    # The name of the files users install (key, source list) and of the
    # repository itself, shared by every app that publishes into it. Defaults
    # to the package name.
    def repository = settings.fetch("name") { name or raise Error, "#{self.class::SECTION}.name: name the repository" }

    # Refuses a prerelease `version` of `file` outside the beta channel.
    def check_channel(file, version, prerelease)
      return if channel == BETA || !prerelease
      raise Error, "#{File.basename(file)} is a prerelease (#{version}); prereleases go to the beta channel only"
    end

    def signer(secret: nil, passphrase: nil)
      OpenPGP.new(OpenPGP.fingerprint(settings.fetch("signing_key"), "signing_key"), secret: secret, passphrase: passphrase)
    end

    # Copies `path` to `destination`, refusing to change a published file.
    def place(path, destination)
      if destination.exist?
        raise Error, "#{destination.relative_path_from(directory)} is already published with different contents" unless sha256(destination) == sha256(path)
        return
      end
      destination.dirname.mkpath
      FileUtils.cp(path, destination)
      destination.chmod(0o644)
    end

    # Deletes all but the newest `keep` versions in each group of `entries`
    # (path => [group, version, ...]), ordered by `compare`, and returns
    # the entries that remain.
    def prune(entries, &compare)
      removed = entries.group_by { |_, details| details.first }.values.flat_map do |versions|
        versions.sort { |left, right| compare.call(right.last[1], left.last[1]) }.drop(keep).map(&:first)
      end
      removed.each do |path|
        path.delete
        puts "Removed #{path.relative_path_from(directory)}"
        parent = path.dirname
        while parent != directory && parent.empty?
          parent.rmdir
          parent = parent.dirname
        end
      end
      entries.except(*removed)
    end

    private

    def beta_settings
      settings.except("beta").merge("url" => "#{url}/#{BETA}", "name" => "#{repository}-#{BETA}").tap do |result|
        result["directory"] = File.join(settings["directory"], BETA) if settings["directory"]
        result["bucket"] = settings["bucket"].merge("prefix" => "#{settings['bucket'].fetch('prefix')}/#{BETA}") if settings["bucket"]
      end
    end

    # Whether `relative` belongs to the beta channel nested in this
    # repository's folder, which its own publication, under its own lock,
    # looks after.
    def nested?(relative) = self.class::CHANNELS && channel == "stable" && relative.start_with?("#{BETA}/")

    # The repository's own files in the directory.
    def own_files = files(directory).reject { |path| nested?(path.relative_path_from(directory).to_s) }

    def synchronize(bucket, packages, signing)
      bucket.locked do
        remote = bucket.list.filter_map do |key, (size, etag)|
          relative = key.delete_prefix("#{bucket.prefix}/")
          [relative, [size, etag]] unless [LOCK, MANIFEST].include?(relative) || relative.end_with?("/") || nested?(relative)
        end.to_h
        mirror(bucket, remote)
        history = bucket.get(bucket.key(MANIFEST))&.first.to_s.lines.to_h { |line| line.chomp.split("  ", 2).reverse }
        publish(packages, **signing)
        upload(bucket, remote, history)
      end
    end

    # Makes the directory hold exactly the bucket's files, downloading only
    # those it lacks or holds in another version.
    def mirror(bucket, remote)
      directory.mkpath
      own_files.each { |path| path.delete unless remote.key?(path.relative_path_from(directory).to_s) }
      count = 0
      remote.each do |relative, (size, etag)|
        path = directory / relative_path(relative)
        next if path.file? && path.size == size && (!etag.match?(/\A\h{32}\z/) || Digest::MD5.file(path).hexdigest == etag)
        bucket.download(bucket.key(relative), path, etag)
        count += 1
      end
      puts "Downloaded #{count} of #{remote.length} files from the bucket"
    end

    # Uploads what publishing added or changed, package files first and the
    # files that point at them last, then deletes what it removed.
    def upload(bucket, remote, history)
      local = own_files.to_h { |path| [path.relative_path_from(directory).to_s, path] }
      fixed = immutable.to_set { |path| path.relative_path_from(directory).to_s }
      changed = local.reject do |relative, path|
        size, etag = remote[relative]
        # Mirrored files are as the bucket holds them when publishing left them alone.
        size == path.size && (etag.match?(/\A\h{32}\z/) ? Digest::MD5.file(path).hexdigest == etag : fixed.include?(relative))
      end
      packages = changed.keys.select { |relative| fixed.include?(relative) && !relative.end_with?(".sig") && !relative.include?("repodata/") }
      changed.each_key do |relative|
        next unless fixed.include?(relative)
        raise Error, "#{relative} is already in the bucket with different contents" if remote.key?(relative)
        digest = Digest::SHA256.file(local.fetch(relative)).hexdigest
        if packages.include?(relative) && history.key?(relative) && history[relative] != digest
          raise Error, "#{relative} was published before with different contents, and caches may still hold it; publish it with a new version or release number"
        end
      end
      bucket.check_lock
      first = entry_points.to_set { |path| path.relative_path_from(directory).to_s }
      ordered = changed.keys.sort_by { |relative| [first.include?(relative) ? 1 : 0, relative] }
      lasting, current = ordered.partition { |relative| fixed.include?(relative) }
      put = ->(relative, cache) { bucket.put(bucket.key(relative), local.fetch(relative).binread, content_type: content_type(relative), cache_control: cache) }
      lasting.each { |relative| put.call(relative, IMMUTABLE) }
      unless packages.empty?
        # Recorded for good, so a package pruned and published again with
        # other contents is refused while caches may still hold the old one.
        packages.each { |relative| history[relative] = Digest::SHA256.file(local.fetch(relative)).hexdigest }
        bucket.put(bucket.key(MANIFEST), history.sort.map { |relative, digest| "#{digest}  #{relative}\n" }.join,
          content_type: "text/plain; charset=utf-8", cache_control: "no-store")
      end
      # Indexes after the packages they list, and the files that point at
      # the indexes last.
      current.each { |relative| put.call(relative, MUTABLE) }
      removed = (remote.keys - local.keys).sort
      removed.each { |relative| bucket.delete(bucket.key(relative)) }
      puts "Uploaded #{changed.length} and deleted #{removed.length} files in the bucket under #{bucket.prefix}/"
    end

    def content_type(relative)
      name = File.basename(relative)
      return "application/pgp-signature" if name.end_with?(".gpg", ".asc") && %w[Release.gpg repomd.xml.asc].include?(name)
      return "text/plain; charset=utf-8" if %w[Release InRelease Packages].include?(name)
      TYPES.fetch(File.extname(name), "application/octet-stream")
    end

    # The same bytes for the same index: no name or time in the header.
    def gzip(text)
      io = StringIO.new("".b)
      writer = Zlib::GzipWriter.new(io, Zlib::BEST_COMPRESSION)
      writer.mtime = 0
      writer.write(text)
      writer.finish
      io.string
    end
  end
end
