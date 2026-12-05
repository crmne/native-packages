# frozen_string_literal: true

require "digest"
require "etc"
require "json"
require "net/http"
require "openssl"
require "securerandom"
require "socket"
require "time"
require "uri"

module NativePackages
  # An S3-compatible bucket, such as Cloudflare R2 or Amazon S3, spoken to
  # with plain HTTP requests signed with AWS Signature Version 4. Keys are
  # addressed path-style (ENDPOINT/BUCKET/KEY), which R2, S3 and MinIO all
  # accept.
  class Bucket
    KEYS = %w[endpoint name prefix region lock_timeout].freeze
    ACCESS = "AWS_ACCESS_KEY_ID"
    SECRET = "AWS_SECRET_ACCESS_KEY"
    SESSION = "AWS_SESSION_TOKEN"
    NAME = /\A[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]\z/
    PREFIX = %r{\A[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\z}
    LOCK_TIMEOUT = 15 * 60
    # A lock older than this belongs to a publication that died.
    STALE = 30 * 60
    ATTEMPTS = 4

    # The credentials from the environment, removed from it so that no later
    # subprocess inherits them.
    def self.environment = { access: ENV.delete(ACCESS), secret: ENV.delete(SECRET), session: ENV.delete(SESSION) }

    def self.check(settings, label)
      raise Error, "#{label}: expected a mapping" unless settings.is_a?(Hash)
      unknown = settings.keys - KEYS
      raise Error, "#{label}: unknown fields #{unknown.join(', ')}" unless unknown.empty?
      endpoint = settings["endpoint"]
      # Plain HTTP only reaches a server on this machine, such as a test one.
      unless endpoint.is_a?(String) && (%r{\Ahttps://[^\s/]+/?\z}.match?(endpoint) || %r{\Ahttp://(?:localhost|127\.0\.0\.1|\[::1\])(?::\d+)?/?\z}.match?(endpoint))
        raise Error, "#{label}.endpoint: expected the bucket service's https:// URL, without a path"
      end
      raise Error, "#{label}.name: expected the bucket's name" unless NAME.match?(settings["name"].to_s)
      # Publishing deletes what the repository no longer holds under the
      # prefix, so the repository never shares the bucket's root.
      unless PREFIX.match?(settings["prefix"].to_s) && settings["prefix"].split("/").none? { |part| %w[. ..].include?(part) }
        raise Error, "#{label}.prefix: name the folder in the bucket that holds this repository alone, such as apt"
      end
      raise Error, "#{label}.region: expected a string" if settings.key?("region") && !settings["region"].is_a?(String)
      timeout = settings.fetch("lock_timeout", LOCK_TIMEOUT)
      raise Error, "#{label}.lock_timeout: expected seconds to wait for another publication (0 or more)" unless timeout.is_a?(Integer) && !timeout.negative?
    end

    # Fails if two repositories write into the same bucket folder, or one into
    # another's, since each deletes what it does not hold.
    def self.check_overlaps(sections)
      places = sections.filter_map do |label, settings|
        bucket = settings.is_a?(Hash) && settings["bucket"]
        [label, bucket["endpoint"].to_s.chomp("/"), bucket["name"], "#{bucket['prefix']}/"] if bucket.is_a?(Hash)
      end
      places.combination(2).each do |(first, *one), (second, *other)|
        next unless one[0, 2] == other[0, 2] && (one[2].start_with?(other[2]) || other[2].start_with?(one[2]))
        raise Error, "#{first}.bucket and #{second}.bucket: give each repository a prefix of its own"
      end
      nil
    end

    attr_reader :prefix, :lock_timeout

    def initialize(settings, access: nil, secret: nil, session: nil)
      missing = [[ACCESS, access], [SECRET, secret]].select { |_, value| value.to_s.empty? }.map(&:first)
      raise Error, "set #{missing.join(' and ')} to publish to the bucket" unless missing.empty?
      @endpoint = URI(settings.fetch("endpoint").chomp("/"))
      @bucket = settings.fetch("name")
      @prefix = settings.fetch("prefix")
      @region = settings.fetch("region", "auto")
      @lock_timeout = settings.fetch("lock_timeout", LOCK_TIMEOUT)
      @access, @secret, @session = access, secret, session
    end

    def key(relative) = "#{prefix}/#{relative}"

    # Every object under the prefix: key => [size, ETag without quotes].
    def list
      objects = {}
      token = nil
      loop do
        query = { "list-type" => "2", "prefix" => "#{prefix}/" }
        query["continuation-token"] = token if token
        body = request("GET", nil, query: query, expect: [200]).body
        body.scan(%r{<Contents>(.*?)</Contents>}m).each do |(entry)|
          objects[text(entry, "Key")] = [Integer(text(entry, "Size")), text(entry, "ETag").delete('"')]
        end
        break unless text(body, "IsTruncated") == "true"
        token = text(body, "NextContinuationToken")
      end
      objects
    end

    # The object's bytes, or nil if there is none.
    def get(key)
      response = request("GET", key, expect: [200, 404])
      response.code == "404" ? nil : [response.body, response["etag"].to_s.delete('"')]
    end

    # The object's Content-Type and Cache-Control, or nil if there is none.
    def head(key)
      response = request("HEAD", key, expect: [200, 404])
      response.code == "404" ? nil : { "content-type" => response["content-type"], "cache-control" => response["cache-control"] }
    end

    # Writes the object at `key` to `destination`, checking its MD5 against
    # the ETag when that is one.
    def download(key, destination, etag)
      body, = get(key)
      raise Error, "#{key} disappeared from the bucket while it was locked" unless body
      raise Error, "#{key} arrived damaged" if etag.match?(/\A\h{32}\z/) && Digest::MD5.hexdigest(body) != etag
      destination.dirname.mkpath
      destination.binwrite(body)
    end

    # Stores `body` at `key`. With `create`, only if there is no such object
    # yet: returns false if there was one.
    def put(key, body, content_type:, cache_control:, create: false)
      headers = { "content-type" => content_type, "cache-control" => cache_control }
      headers["if-none-match"] = "*" if create
      response = request("PUT", key, body: body, headers: headers, expect: create ? [200, 409, 412] : [200])
      response.code == "200"
    end

    # Deletes `key`; with `etag`, only that version of it.
    def delete(key, etag: nil)
      request("DELETE", key, headers: etag ? { "if-match" => %("#{etag}") } : {}, expect: [200, 204, 404, 412])
    end

    # Runs the block holding the lock at PREFIX/.lock, which only one writer
    # can create: others wait for it, up to `lock_timeout` seconds, and one
    # older than STALE is broken, loudly.
    def locked
      token = SecureRandom.hex(16)
      owner = ENV["GITHUB_REPOSITORY"] && ENV["GITHUB_RUN_ID"] ? "#{ENV['GITHUB_SERVER_URL'] || 'https://github.com'}/#{ENV['GITHUB_REPOSITORY']}/actions/runs/#{ENV['GITHUB_RUN_ID']}" : "#{Etc.getlogin || 'someone'}@#{Socket.gethostname} (pid #{Process.pid})"
      body = JSON.generate("owner" => owner, "created" => Time.now.utc.iso8601, "token" => token)
      deadline = monotonic + lock_timeout
      delay = 1.0
      until put(key(".lock"), body, content_type: "application/json", cache_control: "no-store", create: true)
        held, etag = get(key(".lock"))
        if held
          details = begin
            JSON.parse(held)
          rescue JSON::ParserError
            {}
          end
          created = Time.iso8601(details["created"].to_s) rescue Time.at(0)
          if Time.now - created > STALE
            warn "native-packages: WARNING: breaking the lock on #{@bucket}/#{prefix}, held by #{details['owner'] || 'unknown'} since #{details['created'] || 'an unknown time'}, more than #{STALE / 60} minutes ago"
            delete(key(".lock"), etag: etag)
            next
          end
          if monotonic + delay > deadline
            raise Error, "#{@bucket}/#{prefix} is locked by #{details['owner'] || 'another publication'} since #{details['created']}; gave up after #{lock_timeout} seconds"
          end
          puts "Waiting for #{details['owner'] || 'another publication'} to finish publishing to #{@bucket}/#{prefix}"
          sleep delay
          delay = [delay * 2, 30.0].min
        end
      end
      @token = token
      begin
        yield
      ensure
        @token = nil
        held, etag = get(key(".lock"))
        if held && (JSON.parse(held)["token"] rescue nil) == token
          delete(key(".lock"), etag: etag)
        else
          warn "native-packages: WARNING: the lock on #{@bucket}/#{prefix} was broken by another publication while this one held it"
        end
      end
    end

    # Fails unless this publication still holds the lock.
    def check_lock
      held, = get(key(".lock"))
      owned = held && (JSON.parse(held)["token"] rescue nil) == @token
      raise Error, "lost the lock on #{@bucket}/#{prefix} to another publication; nothing was uploaded" unless owned
    end

    private

    def monotonic = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    def text(xml, tag)
      value = xml[%r{<#{tag}>(.*?)</#{tag}>}m, 1]
      value&.gsub(/&(lt|gt|quot|apos|amp|#(\d+)|#x(\h+));/) do
        { "lt" => "<", "gt" => ">", "quot" => '"', "apos" => "'", "amp" => "&" }.fetch(Regexp.last_match(1)) do
          (Regexp.last_match(2) ? Regexp.last_match(2).to_i : Regexp.last_match(3).to_i(16)).chr(Encoding::UTF_8)
        end
      end
    end

    # RFC 3986 encoding, as Signature Version 4 requires.
    def escape(value, slash: true)
      value.to_s.b.gsub(/[^A-Za-z0-9_.~\-#{slash ? '/' : ''}]/n) { |byte| format("%%%02X", byte.ord) }
    end

    def connection
      @connection ||= Net::HTTP.new(@endpoint.host, @endpoint.port).tap do |http|
        http.use_ssl = @endpoint.scheme == "https"
        http.open_timeout = 30
        http.read_timeout = 300
        http.write_timeout = 300
      end
    end

    # A signed request, retried on server and network errors. Fails on any
    # status outside `expect`, naming the bucket's error code.
    def request(method, key, query: {}, body: "", headers: {}, expect: [200])
      path = "/#{escape(@bucket)}#{key ? "/#{escape(key)}" : ''}"
      canonical_query = query.sort.map { |name, value| "#{escape(name, slash: false)}=#{escape(value, slash: false)}" }.join("&")
      attempt = 0
      begin
        attempt += 1
        signed = sign(method, path, canonical_query, body, headers)
        request = Net::HTTPGenericRequest.new(method, !body.empty?, method != "HEAD", canonical_query.empty? ? path : "#{path}?#{canonical_query}")
        signed.each { |name, value| request[name] = value }
        # Objects such as Packages.gz arrive as stored, never decompressed.
        request["accept-encoding"] = "identity"
        request.body = body unless body.empty?
        response = connection.request(request)
        raise Retry, "#{method} #{key || @bucket}: HTTP #{response.code}" if response.code.start_with?("5") && attempt < ATTEMPTS
        unless expect.include?(response.code.to_i)
          code = response.body.to_s[%r{<Code>(.*?)</Code>}, 1]
          raise Error, "bucket #{method} #{key || @bucket} failed: HTTP #{response.code}#{code ? " #{code}" : ''}"
        end
        response
      rescue Retry, IOError, SystemCallError, Timeout::Error, OpenSSL::SSL::SSLError, Net::HTTPBadResponse => error
        raise Error, "bucket #{method} #{key || @bucket} failed: #{error.message}" if attempt >= ATTEMPTS
        @connection&.finish rescue nil
        @connection = nil
        sleep 2**attempt
        retry
      end
    end

    class Retry < StandardError; end

    def sign(method, path, query, body, extra)
      time = Time.now.utc
      stamp = time.strftime("%Y%m%dT%H%M%SZ")
      date = stamp[0, 8]
      payload = Digest::SHA256.hexdigest(body)
      default_port = @endpoint.port == (@endpoint.scheme == "https" ? 443 : 80)
      headers = extra.merge("host" => default_port ? @endpoint.host : "#{@endpoint.host}:#{@endpoint.port}",
        "x-amz-date" => stamp, "x-amz-content-sha256" => payload)
      headers["x-amz-security-token"] = @session if @session && !@session.empty?
      names = headers.keys.map(&:downcase).sort
      canonical = [method, path, query, names.map { |name| "#{name}:#{headers.fetch(name).to_s.strip}\n" }.join, names.join(";"), payload].join("\n")
      scope = "#{date}/#{@region}/s3/aws4_request"
      digest = OpenSSL::Digest.new("SHA256")
      signing_key = ["AWS4#{@secret}", date, @region, "s3", "aws4_request"].reduce { |key, part| OpenSSL::HMAC.digest(digest, key, part) }
      signature = OpenSSL::HMAC.hexdigest(digest, signing_key, ["AWS4-HMAC-SHA256", stamp, scope, Digest::SHA256.hexdigest(canonical)].join("\n"))
      headers.merge("authorization" => "AWS4-HMAC-SHA256 Credential=#{@access}/#{scope}, SignedHeaders=#{names.join(';')}, Signature=#{signature}")
    end
  end
end
