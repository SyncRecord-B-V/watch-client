# frozen_string_literal: true

require 'net/http'
require 'uri'
require 'json'

module WatchClient
  module Seo
    # GET /api/v1/seo/configuration with ETag (If-None-Match). Like Transport, it never sends the API key over
    # plain HTTP to a remote host, has the gem's timeouts and reads at most MAX_BYTES. Answers:
    #   [:ok, body_hash, etag]  [:not_modified]  [:none] (204: nothing for this environment)
    #   [:retry, error]  [:drop, error] (4xx: an old Watch answers 404, a paused app 403)
    class Http
      PATH = '/api/v1/seo/configuration'
      MAX_BYTES = 2 * 1024 * 1024

      def initialize(config)
        @config = config
      end

      def fetch(etag: nil)
        uri = URI("#{@config.url.to_s.chomp('/')}#{PATH}?#{URI.encode_www_form(environment: @config.environment.to_s)}")
        return [:drop, 'refusing to send the API key over http'] unless @config.secure_url?(uri.to_s)

        request = Net::HTTP::Get.new(uri.request_uri)
        request['Authorization'] = "Bearer #{@config.api_key}"
        request['Accept'] = 'application/json'
        request['User-Agent'] = "watch_client/#{VERSION} ruby/#{RUBY_VERSION}"
        request['If-None-Match'] = etag if etag
        response, body = perform(uri, request)
        classify(response, body)
      rescue *Transport::NETWORK_ERRORS => e
        [:retry, "#{e.class}: #{e.message}"]
      end

      private

      def perform(uri, request)
        Thread.current[:watch_client_internal] = true
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == 'https'
        http.open_timeout = @config.timeout
        http.read_timeout = @config.timeout
        body = +''
        answer = nil
        http.start do |connection|
          connection.request(request) do |response|
            answer = response
            response.read_body do |chunk|
              body << chunk
              raise IOError, 'configuration too large' if body.bytesize > MAX_BYTES
            end
          end
        end
        [answer, body]
      ensure
        Thread.current[:watch_client_internal] = nil
      end

      def classify(response, body)
        code = response.code.to_i
        case code
        when 200
          data = JSON.parse(body)
          data.is_a?(Hash) ? [:ok, data, response['ETag']] : [:drop, 'not a JSON object']
        when 204 then [:none]
        when 304 then [:not_modified]
        when *Transport::RETRYABLE_CODES then [:retry, "HTTP #{code}"]
        else [:drop, "HTTP #{code}"]
        end
      rescue JSON::ParserError
        [:drop, 'invalid JSON']
      end
    end
  end
end
