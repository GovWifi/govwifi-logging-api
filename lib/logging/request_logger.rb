# frozen_string_literal: true

require "ipaddr"
require "rack/request"
require "securerandom"

module Logging
  # Rack middleware that reproduces the request-logging behaviour of the
  # sensible_logging gem, built on top of semantic_logger.
  #
  # sensible_logging is unmaintained and pulls in an outdated (and vulnerable)
  # version of activesupport, so it has been removed. This middleware keeps the
  # same observable behaviour for every request:
  #
  #   * an X-Request-Id header is added when the caller does not supply one
  #   * every log entry for the request is tagged with the subdomain, the
  #     RACK_ENV, the request id and the request body
  #   * a single request-line entry (method, path, client, status, duration and
  #     GET params) is written once the response has been generated
  #
  # The request body is read for logging and then rewound so the route handler
  # can still read it (this is what broke production in the earlier attempt).
  class RequestLogger
    def initialize(app, options = {})
      @app = app
      @exclude_params = options.fetch(:exclude_params, [])
      @tld_length = options.fetch(:tld_length, 1)
    end

    def call(env)
      request = Rack::Request.new(env)
      request_id = env["HTTP_X_REQUEST_ID"] || SecureRandom.uuid
      env["request_id"] = request_id

      status = nil
      response_headers = nil
      body = nil
      SemanticLogger.tagged(*tags(request_id, request)) do
        start_time = Time.now
        status, response_headers, body = @app.call(env)
        log_request_line(request, status, Time.now - start_time)
      end

      [status, response_headers, body]
    end

  private

    def tags(request_id, request)
      [
        subdomain(request.host, @tld_length),
        ENV.fetch("RACK_ENV", nil),
        request_id,
        body_tag(request),
      ].compact
    end

    # Reads the request body for logging, then rewinds it so the route handler
    # is able to read the body again.
    def body_tag(request)
      input = request.body
      return nil unless input

      input.rewind
      body = input.read
      input.rewind
      body
    end

    def log_request_line(request, status, duration)
      params = filter_params(request)
      message =
        "method=#{request.request_method} " \
        "path=#{request.path} " \
        "client=#{request.ip || 'n/a'} " \
        "status=#{status} " \
        "duration=#{duration}"
      message += " params=#{params}" if request.get? && !params.empty?

      SemanticLogger["Rack"].info(message)
    end

    def filter_params(request)
      request.params.reject { |key| @exclude_params.include?(key) }
    rescue Rack::Multipart::MultipartPartLimitError
      # Let Sinatra handle the multipart limit error. We do not have the params
      # in this case, so do not log them.
      {}
    end

    def subdomain(host, tld_length)
      IPAddr.new(host)
    rescue IPAddr::InvalidAddressError
      parse_subdomain(host, tld_length)
    end

    def parse_subdomain(host, tld_length)
      parts = host.split(".")
      main_domain_length = tld_length + 1
      subdomain_length = parts.size - main_domain_length
      subdomain_parts = parts[0...subdomain_length]
      return nil if subdomain_parts.empty?

      subdomain_parts.join(".")
    end
  end
end
