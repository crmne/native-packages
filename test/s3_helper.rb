# frozen_string_literal: true

require "digest"
require "socket"
require "uri"

# A small S3-compatible server for tests: path-style objects in memory,
# ListObjectsV2 with pagination, If-None-Match: * on PUT and If-Match on
# DELETE. It records every write, in order, and checks no signatures; a real
# server (MinIO) does in the integration test.
class FakeS3
  Item = Struct.new(:body, :etag, :content_type, :cache_control)
  attr_reader :objects, :log, :port

  def initialize(bucket, page: 1000)
    @bucket = bucket
    @page = page
    @objects = {}
    @log = []
    @mutex = Mutex.new
    @server = TCPServer.new("127.0.0.1", 0)
    @port = @server.addr[1]
    @thread = Thread.new { loop { Thread.new(@server.accept) { |client| serve(client) } } }
  end

  def endpoint = "http://127.0.0.1:#{port}"

  def stop
    @thread.kill
    @server.close
  end

  def store(key, body, etag: Digest::MD5.hexdigest(body))
    @mutex.synchronize { @objects[key] = Item.new(body.b, etag, "application/octet-stream", nil) }
  end

  private

  def serve(client)
    loop do
      line = client.gets or break
      method, target, = line.split(" ")
      headers = {}
      while (header = client.gets) && header != "\r\n"
        name, value = header.split(":", 2)
        headers[name.downcase] = value.strip
      end
      body = client.read(headers.fetch("content-length", "0").to_i).to_s
      status, response_headers, response = handle(method, URI(target), headers, body)
      client.write("HTTP/1.1 #{status} X\r\nContent-Length: #{response.bytesize}\r\n" +
        response_headers.map { |name, value| "#{name}: #{value}\r\n" }.join + "\r\n")
      client.write(response) unless method == "HEAD"
    end
  rescue IOError, SystemCallError
    nil
  ensure
    client.close
  end

  def handle(method, uri, headers, body)
    _, bucket, key = uri.path.split("/", 3)
    return [404, {}, "<Error><Code>NoSuchBucket</Code></Error>"] unless bucket == @bucket
    key = key && URI.decode_www_form_component(key.gsub("+", "%2B"))
    @mutex.synchronize do
      return list(URI.decode_www_form(uri.query.to_s).to_h) if method == "GET" && key.nil?
      item = @objects[key]
      case method
      when "GET", "HEAD"
        return [404, {}, "<Error><Code>NoSuchKey</Code></Error>"] unless item
        [200, { "ETag" => %("#{item.etag}"), "Content-Type" => item.content_type, "Cache-Control" => item.cache_control.to_s }, item.body]
      when "PUT"
        return [412, {}, "<Error><Code>PreconditionFailed</Code></Error>"] if headers["if-none-match"] == "*" && item
        @objects[key] = Item.new(body.b, Digest::MD5.hexdigest(body), headers["content-type"], headers["cache-control"])
        @log << ["PUT", key]
        [200, { "ETag" => %("#{@objects[key].etag}") }, ""]
      when "DELETE"
        return [412, {}, "<Error><Code>PreconditionFailed</Code></Error>"] if item && headers["if-match"] && headers["if-match"] != %("#{item.etag}")
        @objects.delete(key)
        @log << ["DELETE", key]
        [204, {}, ""]
      else [405, {}, ""]
      end
    end
  end

  def list(query)
    keys = @objects.keys.select { |key| key.start_with?(query.fetch("prefix", "")) }.sort
    keys = keys.select { |key| key > query["continuation-token"] } if query["continuation-token"]
    page = keys.first(@page)
    truncated = keys.length > page.length
    escape = ->(text) { text.gsub("&", "&amp;").gsub("<", "&lt;").gsub(">", "&gt;") }
    contents = page.map do |key|
      "<Contents><Key>#{escape.call(key)}</Key><Size>#{@objects[key].body.bytesize}</Size><ETag>&quot;#{@objects[key].etag}&quot;</ETag></Contents>"
    end
    xml = %(<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><IsTruncated>#{truncated}</IsTruncated>#{contents.join}) +
      (truncated ? "<NextContinuationToken>#{escape.call(page.last)}</NextContinuationToken>" : "") + "</ListBucketResult>"
    [200, { "Content-Type" => "application/xml" }, xml]
  end
end
