# frozen_string_literal: true

require "set"
require_relative "flatpak"
require_relative "hosted_repository"

module NativePackages
  # A signed, self-hosted Flatpak repository: an OSTree repository that the
  # build's bundles are imported into, served as static files, with a
  # REPOSITORY.flatpakrepo and an ID.flatpakref beside it for users to add.
  #
  # With a bucket, several apps publish into one repository, each from its
  # own release: publishing takes the bucket's lock, downloads only the
  # repository's metadata (config, refs, summaries, the commits the refs
  # point at with their root directories, and the static deltas'
  # superblocks), imports the bundles, and uploads what changed. Objects are content-addressed and never deleted
  # from the bucket, so no app's files can disappear under another's ref.
  #
  # This is not Flathub. Flathub does not accept AI-assisted manifests or
  # submissions, so native-packages neither writes nor submits one.
  class FlatpakRepository < HostedRepository
    SECTION = "flatpak.repository"
    # Each bundle is a commit without a parent, so a ref has no history to
    # keep: the repository serves the newest commit of each app.
    KEYS = (HostedRepository::KEYS - %w[keep] + %w[name bucket title homepage]).freeze
    # The files a client reads first, which name the rest. Everything else
    # in the repository is named after its contents.
    ENTRY_POINTS = %w[summary summary.sig summary.idx summary.idx.sig].freeze
    # Content-addressed files, which never change once published.
    LASTING = %r{\A(?:objects|deltas|summaries)/}
    # What a release downloads besides the refs' commits. build-update-repo
    # takes each commit's sizes and metadata from the summary it replaces,
    # and makes summary deltas from the old summaries.
    METADATA = %r{\A(?:config|summary(?:\.sig|\.idx|\.idx\.sig)?|refs/heads/.+|summaries/.+|delta-indexes/.+|deltas/[^/]+/[^/]+/superblock)\z}
    # The repository's files in the bucket; OSTree's .lock and working
    # directories (tmp/, state/) stay on the machine.
    SERVED = %r{\A(?:config|summary(?:\.sig|\.idx|\.idx\.sig)?|refs/heads/.+|(?:objects|deltas|delta-indexes|summaries)/.+|[^/]+\.flatpak(?:repo|ref))\z}

    def self.validate(data)
      settings = data["flatpak"].is_a?(Hash) ? data["flatpak"]["repository"] : nil
      return if settings.nil?
      check(settings, "flatpak.repository", KEYS)
      %w[title homepage].each do |key|
        raise Error, "flatpak.repository.#{key}: expected a string" if settings.key?(key) && !settings[key].is_a?(String)
      end
      if settings.key?("homepage") && !settings["homepage"].start_with?("https://")
        raise Error, "flatpak.repository.homepage: expected an https:// URL"
      end
      # The bucket holds other apps' objects, which a release never
      # downloads: a directory could not keep a whole copy.
      if settings.key?("bucket") && settings.key?("directory")
        raise Error, "flatpak.repository.directory: a repository in a bucket is published from a temporary copy; remove directory"
      end
    end

    def self.for(configuration) = new(configuration)

    def initialize(configuration)
      settings = configuration.data.fetch("flatpak", {})["repository"]
      raise Error, "configure flatpak.repository to publish --to flatpak" unless settings
      super(settings, root: configuration.root, package: configuration.name)
      @flatpak = Flatpak.new(configuration)
    end

    def title = settings.fetch("title", repository)

    # Publishes into the directory, or into the bucket when one is
    # configured.
    def release(bundles, signing: {}, credentials: {})
      return publish(bundles, **signing) unless settings["bucket"]
      prepare(bundles)
      bucket = Bucket.new(settings.fetch("bucket"), **credentials)
      Dir.mktmpdir("native-packages-flatpak-repository-") do |copy|
        @directory = Pathname.new(copy)
        bucket.locked { synchronize(bucket, bundles, signing) }
      ensure
        @directory = nil
      end
    end

    # Imports `bundles` into the directory's repository, which holds every
    # object, and prunes what no ref reaches.
    def publish(bundles, secret: nil, passphrase: nil)
      prepare(bundles)
      directory.mkpath
      run "ostree", "init", "--mode=archive-z2", "--repo=#{directory}" unless (directory / "config").file?
      update(bundles, signer(secret: secret, passphrase: passphrase), full: true)
      puts "Published #{bundles.length} Flatpak bundle#{"s" unless bundles.length == 1} to #{directory}. Install with:", *instructions.map { |line| "  #{line}" }
    end

    def instructions
      ["flatpak remote-add --user --if-not-exists #{repository} #{url}/#{repository}.flatpakrepo",
        "flatpak install --user #{repository} #{@flatpak.id}"]
    end

    # The commit a static delta named NAME (its path under deltas/, without
    # the slash) leads to. OSTree names deltas after the commits' checksums
    # in base64, with _ for /: FROM-TO, or TO alone for one from scratch.
    def self.delta_target(name)
      encoded = name.split("-").last.tr("_", "/")
      "#{encoded}=".unpack1("m0").unpack1("H*") if encoded.match?(%r{\A[A-Za-z0-9+/]{43}\z})
    end

    # The checksums of the root directory's tree and metadata objects that
    # the commit object at `path` names: the last two members of its
    # GVariant, (a{sv}aya(say)sstayay), two 32-byte arrays right before the
    # framing offsets of the six variable-sized members that precede them.
    def self.root(path)
      bytes = path.binread
      width = bytes.bytesize <= 0xff ? 1 : bytes.bytesize <= 0xffff ? 2 : bytes.bytesize <= 0xffffffff ? 4 : 8
      body = bytes.byteslice(0, bytes.bytesize - (6 * width))
      [body.byteslice(-64, 32).unpack1("H*"), body.byteslice(-32, 32).unpack1("H*")]
    end

    private

    # The commit each ref names: ref => checksum.
    def refs
      heads = directory / "refs/heads"
      files(heads).to_h { |path| [path.relative_path_from(heads).to_s, path.read.strip] }
    end

    def prepare(bundles)
      raise Error, "the build contains no Flatpak bundles to publish --to flatpak" if bundles.empty?
      missing = %w[flatpak ostree].reject { |tool| available?(tool) }
      raise Error, "install #{missing.join(' and ')} to publish --to flatpak" unless missing.empty?
    end

    # `full` repositories hold every object: build-update-repo prunes what
    # no ref reaches and writes the appstream branches. A copy of a bucket
    # holds the metadata alone, so it skips both. Either way it drops the
    # static deltas to commits no ref names any more.
    def update(bundles, signer, full:)
      signer.session do |signing|
        bundles.each { |bundle| run "flatpak", "build-import-bundle", "--no-update-summary", *signing.flatpak_options, directory, bundle }
        options = full ? ["--prune"] : ["--no-update-appstream"]
        run "flatpak", "build-update-repo", *signing.flatpak_options, "--title=#{title}", "--default-branch=#{@flatpak.branch}",
          *options, "--generate-static-deltas", directory
        key = [signing.public_key].pack("m0")
        homepage = settings["homepage"] ? ["Homepage=#{settings['homepage']}"] : []
        write(directory / "#{repository}.flatpakrepo", (["[Flatpak Repo]", "Title=#{title}", "Url=#{url}/", *homepage,
          "DefaultBranch=#{@flatpak.branch}", "GPGKey=#{key}"].join("\n") + "\n"))
        runtime = @flatpak.settings["runtime_repo"] ? ["RuntimeRepo=#{@flatpak.settings['runtime_repo']}"] : []
        write(directory / "#{@flatpak.id}.flatpakref", (["[Flatpak Ref]", "Name=#{@flatpak.id}", "Branch=#{@flatpak.branch}", "Title=#{title}",
          "Url=#{url}/", "SuggestRemoteName=#{repository}", *homepage, *runtime, "IsRuntime=false", "GPGKey=#{key}"].join("\n") + "\n"))
      end
    end

    def synchronize(bucket, bundles, signing)
      remote = bucket.list.filter_map do |key, (size, etag)|
        relative = key.delete_prefix("#{bucket.prefix}/")
        [relative, [size, etag]] if SERVED.match?(relative)
      end.to_h
      run "ostree", "init", "--mode=archive-z2", "--repo=#{directory}"
      wanted = remote.keys.grep(METADATA)
      wanted.each { |relative| bucket.download(bucket.key(relative), directory / relative_path(relative), remote.fetch(relative).last) }
      # build-update-repo reads each ref's commit, its signatures and, where
      # the old summary has no entry for it, its root directory.
      fetch = ->(relative) { bucket.download(bucket.key(relative), directory / relative_path(relative), remote.fetch(relative).last) }
      object = ->(checksum, type) { "objects/#{checksum[0, 2]}/#{checksum[2..]}.#{type}" }
      commits = refs.values.uniq.flat_map do |commit|
        relative = object.call(commit, "commit")
        raise Error, "#{relative} is missing from the bucket, though a ref names it" unless remote.key?(relative)
        fetch.call(relative)
        tree, meta = self.class.root(directory / relative)
        roots = [object.call(tree, "dirtree"), object.call(meta, "dirmeta")]
        roots.each { |root| raise Error, "#{root} is missing from the bucket, though commit #{commit} names it" unless remote.key?(root) }
        [*roots, object.call(commit, "commitmeta")].select { |path| remote.key?(path) }.each(&fetch)
        [relative, *roots]
      end
      puts "Downloaded #{wanted.length + commits.length} of #{remote.length} files from the bucket"
      before = refs.values.to_set
      update(bundles, signer(**signing), full: false)
      upload(bucket, remote, before)
      puts "Published #{bundles.length} Flatpak bundle#{"s" unless bundles.length == 1} to #{url}/. Install with:", *instructions.map { |line| "  #{line}" }
    end

    # Uploads new objects and deltas first, then the refs, the summaries
    # and the .flatpakrepo and .flatpakref files that point at them, then
    # deletes the summaries build-update-repo dropped, and the static deltas
    # it dropped to commits that no ref named before this release either:
    # a client may still hold the summary that listed them. Objects are
    # never deleted: the copy of the bucket never holds every ref's
    # objects, so it cannot tell which ones no ref reaches.
    def upload(bucket, remote, before)
      local = files(directory).filter_map do |path|
        relative = path.relative_path_from(directory).to_s
        [relative, path] if SERVED.match?(relative)
      end.to_h
      changed = local.reject do |relative, path|
        size, etag = remote[relative]
        next false unless size
        # Named after their contents: the same name holds the same data.
        next true if LASTING.match?(relative)
        size == path.size && (!etag.match?(/\A\h{32}\z/) || Digest::MD5.file(path).hexdigest == etag)
      end
      rank = lambda do |relative|
        if relative.start_with?("objects/")
          # A commit after the objects it lists.
          relative.end_with?(".commit", ".commitmeta") ? 1 : 0
        elsif relative.start_with?("deltas/") then relative.end_with?("/superblock") ? 3 : 2
        elsif relative.start_with?("summaries/") then 4
        elsif relative.start_with?("delta-indexes/") || relative == "config" then 5
        elsif relative.start_with?("refs/") then 6
        elsif ENTRY_POINTS.include?(relative) then 7 + ENTRY_POINTS.index(relative)
        else 20
        end
      end
      bucket.check_lock
      changed.keys.sort_by { |relative| [rank.call(relative), relative] }.each do |relative|
        bucket.put(bucket.key(relative), local.fetch(relative).binread, content_type: content_type(relative),
          cache_control: LASTING.match?(relative) ? IMMUTABLE : MUTABLE)
      end
      removed = remote.keys.select do |relative|
        parts = relative.split("/")
        case parts.first
        when "summaries" then !local.key?(relative)
        when "deltas", "delta-indexes"
          target = self.class.delta_target("#{parts[1]}#{parts[2].to_s.delete_suffix('.index')}")
          gone = parts.first == "deltas" ? !(directory / relative_path(parts.first(3).join("/"))).directory? : !local.key?(relative)
          gone && target && !before.include?(target)
        else false
        end
      end.sort
      removed.each { |relative| bucket.delete(bucket.key(relative)) }
      puts "Uploaded #{changed.length} and deleted #{removed.length} files in the bucket under #{bucket.prefix}/"
    end

    def content_type(relative)
      case File.extname(relative)
      when ".flatpakrepo" then "application/vnd.flatpak.repo"
      when ".flatpakref" then "application/vnd.flatpak.ref"
      else relative == "config" ? "text/plain; charset=utf-8" : "application/octet-stream"
      end
    end
  end
end
