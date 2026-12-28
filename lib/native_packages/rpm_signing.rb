# frozen_string_literal: true

module NativePackages
  # Signs the RPM files themselves, as they are built, with the key that signs
  # the DNF repository (`dnf.signing_key`). It happens when that key is in
  # NATIVE_PACKAGES_GPG_KEY during `build`; without it RPMs stay unsigned, as
  # does a configuration that names its own `rpm.signature`, which nFPM
  # follows by itself.
  class RpmSigning
    include Support

    def initialize(configuration, secret: nil, passphrase: nil)
      @configuration = configuration
      @secret = secret
      @passphrase = passphrase
    end

    # Yields nFPM's definition and environment for this package. The key is a
    # private file in `directory` only while nFPM runs.
    def for(package, format, directory)
      return yield(package, {}) unless format == "rpm" && active? && !package.dig("rpm", "signature")
      @signed = true
      key = Pathname.new(directory) / "rpm-signing-key.asc"
      begin
        File.open(key, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.write(@secret) }
        definition = package.merge("rpm" => package.fetch("rpm", {}).merge("signature" => { "key_file" => key.to_s }))
        yield definition, @passphrase.to_s.empty? ? {} : { "NFPM_RPM_PASSPHRASE" => @passphrase }
      ensure
        key.delete if key.exist?
      end
    end

    # Fails unless a package signed here carries the configured key's
    # signature over its header, which holds the checksum of its files.
    def verify(path)
      return unless @signed
      @signed = false
      header, signature = DnfRepository.signed_header(path)
      raise Error, "#{path.basename} was not signed" unless signature
      Dir.mktmpdir("native-packages-rpm-") do |directory|
        data = Pathname.new(directory) / path.basename
        detached = Pathname.new(directory) / "header.sig"
        data.binwrite(header)
        detached.binwrite(signature)
        OpenPGP.new(fingerprint, secret: @secret, passphrase: @passphrase).session { |signing| signing.verify(detached, data) }
      end
    end

    private

    def active? = !@secret.to_s.empty? && !settings["signing_key"].to_s.empty?

    def settings = @configuration.data["dnf"] || {}

    def fingerprint = OpenPGP.fingerprint(settings.fetch("signing_key"), "dnf.signing_key")
  end
end
