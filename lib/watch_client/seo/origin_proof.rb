# frozen_string_literal: true

module WatchClient
  module Seo
    # Answers Watch's website check: GET <browser_path>/seo-proof/<nonce> (default /watch/seo-proof/...)
    # returns the proof for this app's configured origin (WATCH_SEO_ORIGIN) and environment, never for the
    # request's Host or X-Forwarded-* headers. Only mounted with SEO switched on (Configuration#seo?).
    #
    # Constant, tiny work: no database, no network, no session or app code; the answer is never cached
    # (no-store) and never indexed. Anything else passes straight to the app, and a failure here never
    # reaches the app's visitors: the request then goes on to the app as if this middleware wasn't there.
    class OriginProof
      HEADERS = { 'content-type' => 'text/plain', 'cache-control' => 'no-store', 'x-robots-tag' => 'noindex',
                  'content-length' => '64' }.freeze

      def initialize(app)
        @app = app
      end

      def call(env)
        # A forked worker starts its own capability reports and sync here (only a pid check otherwise). Servers
        # the Railtie doesn't recognise at boot (Unicorn, Passenger, Falcon...) start them at their first request.
        start_seo
        answer(env) || @app.call(env)
      end

      private

      def start_seo
        Seo.ensure_running(install: true)
      rescue StandardError => e # never in the visitor's way
        WatchClient.diagnose("SEO start failed: #{e.class}: #{e.message}")
      end

      # The proof response, or nil to let the app handle the request.
      def answer(env)
        config = WatchClient.configuration
        prefix = "#{config.browser_path}/seo-proof/"
        path = env['PATH_INFO'].to_s
        return nil unless path.start_with?(prefix) && config.seo?

        nonce = path.delete_prefix(prefix)
        return [404, { 'content-type' => 'text/plain' }, ["not found\n"]] unless nonce.match?(NONCE_FORMAT)
        return [405, { 'content-type' => 'text/plain', 'allow' => 'GET, HEAD' }, []] unless %w[GET HEAD].include?(env['REQUEST_METHOD'])

        proof = Seo.proof(Seo.proof_key(config.api_key), origin: Seo.canonical_origin(config.seo_origin),
                                                         environment: config.environment.to_s, nonce: nonce)
        [200, HEADERS.dup, env['REQUEST_METHOD'] == 'HEAD' ? [] : [proof]]
      rescue StandardError => e
        WatchClient.diagnose("SEO proof failed: #{e.class}: #{e.message}")
        nil
      end
    end
  end
end
