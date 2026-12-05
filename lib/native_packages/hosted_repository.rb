# frozen_string_literal: true

require "stringio"
require "zlib"
require_relative "openpgp"

module NativePackages
  # A signed package repository that native-packages writes into a directory,
  # such as a GitHub Pages checkout, to be served as static files. Writing is
  # all it does: the release process commits and pushes the directory.
  class HostedRepository
    include Support
    KEYS = %w[directory url keep signing_key].freeze
    KEEP = 3
    # A repository name: a file name and, for DNF and pacman, a section name.
    NAME = /\A[a-z0-9][a-z0-9_-]*\z/
    attr_reader :root, :name, :settings, :directory

    # Checks the settings shared by every hosted repository, under `label`.
    def self.check(settings, label, keys)
      raise Error, "#{label}: expected a mapping" unless settings.is_a?(Hash)
      unknown = settings.keys - keys
      raise Error, "#{label}: unknown fields #{unknown.join(', ')}" unless unknown.empty?
      raise Error, "#{label}.directory: name the directory to write the repository into" unless settings["directory"].is_a?(String) && !settings["directory"].empty?
      unless settings["url"].is_a?(String) && %r{\Ahttps://[^\s/]+(?:/\S*)?\z}.match?(settings["url"])
        raise Error, "#{label}.url: expected the https:// URL the directory is served at"
      end
      keep = settings.fetch("keep", KEEP)
      raise Error, "#{label}.keep: expected how many versions of each package to keep (1 or more)" unless keep.is_a?(Integer) && keep.positive?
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
    # name; a repository shared by several apps names itself.
    def initialize(settings, root:, package: nil)
      @root = Pathname.new(root)
      @name = package
      @settings = settings
      @directory = Pathname.new(settings.fetch("directory")).expand_path(root)
    end

    def url = settings.fetch("url").chomp("/")
    def keep = settings.fetch("keep", KEEP)

    # The name of the files users install (key, source list) and of the
    # repository itself, shared by every app that publishes into it. Defaults
    # to the package name.
    def repository = settings.fetch("name") { name or raise Error, "#{self.class::SECTION}.name: name the repository" }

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
