# frozen_string_literal: true

module WatchClient
  module Seo
    # Tells Watch that this app supports Autonomous SEO (POST /api/v1/seo/capabilities): a little after boot,
    # then every 24 hours (plus up to an hour of jitter), so Watch knows the support is current.
    #
    # One background thread per process, started again after a fork (Puma workers): ensure_running is called
    # by Seo::OriginProof on every request and only compares the pid. A failed report is retried a few
    # times; a 404 means this Watch doesn't support SEO (yet) and is quiet until the next scheduled report.
    # Nothing runs unless the gem is configured and SEO is switched on (Configuration#seo?).
    class Capabilities
      INTERVAL = 24 * 3600
      JITTER = 3600
      FIRST_DELAY = 20
      RETRY_DELAYS = [30, 120, 600].freeze

      class << self
        attr_reader :instance

        # From the Railtie (server and worker processes only).
        def install!(config = WatchClient.configuration)
          return nil unless config.seo?

          @instance ||= new(config)
          @instance.ensure_running
          @instance
        end

        def ensure_running
          @instance&.ensure_running
        rescue StandardError
          nil
        end

        def reset!
          @instance&.stop
          @instance = nil
        end
      end

      attr_reader :last_result

      # sleeper and the delays exist for tests.
      def initialize(config, transport: nil, sleeper: ->(seconds) { sleep(seconds) }, first_delay: FIRST_DELAY,
                     interval: INTERVAL, jitter: JITTER, retry_delays: RETRY_DELAYS)
        @config = config
        @transport = transport
        @sleeper = sleeper
        @first_delay = first_delay
        @interval = interval
        @jitter = jitter
        @retry_delays = retry_delays
        @mutex = Mutex.new
        @pid = nil
        @thread = nil
      end

      def payload
        {
          'schema_version' => SCHEMA_VERSION, 'environment' => @config.environment.to_s, 'plugin_version' => VERSION,
          'origin' => Seo.canonical_origin(@config.seo_origin), 'browser_path' => @config.browser_path,
          'capabilities' => CAPABILITIES, 'proof_key' => Seo.proof_key(@config.api_key)
        }
      end

      # The app's declared public pages and families (POST /api/v1/seo/public_pages), or nil without any.
      def registry_payload
        pages = Array(@config.seo_public_pages).filter_map do |page|
          if page.is_a?(Hash)
            path = page[:path] || page['path']
            locale = page[:locale] || page['locale']
            path.is_a?(String) ? { 'path' => path, 'locale' => locale.to_s }.reject { |_, value| value.empty? } : nil
          elsif page.is_a?(String) || page.is_a?(Symbol)
            page.to_s
          end
        end.first(500)
        families = Array(@config.seo_public_families).map(&:to_s).uniq.first(50)
        return nil if pages.empty? && families.empty?

        { 'environment' => @config.environment.to_s, 'pages' => pages, 'families' => families }
      end

      # One report (and the page list after it). :ok, :unsupported (404: this Watch has no SEO, or it is switched
      # off there), :retry or :failed.
      def report!
        result = transport.post(payload)
        report_registry! if result.ok?
        @last_result =
          if result.ok? then :ok
          elsif result.code == 404 then :unsupported
          elsif result.retry? then :retry
          else
            WatchClient.diagnose("SEO capabilities not accepted: #{result.error || "HTTP #{result.code}"}")
            :failed
          end
      rescue StandardError => e
        WatchClient.diagnose("SEO capabilities failed: #{e.class}: #{e.message}")
        @last_result = :retry
      end

      # A report now, retried after the retry delays while Watch can't be reached.
      def report_with_retries!
        outcome = report!
        @retry_delays.each do |delay|
          break unless outcome == :retry

          @sleeper.call(delay)
          outcome = report!
        end
        outcome
      end

      def ensure_running
        return if @pid == Process.pid && @thread&.alive?

        @mutex.synchronize do
          return if @pid == Process.pid && @thread&.alive?

          # After a fork the parent's connection and thread belong to the parent.
          if @pid && @pid != Process.pid
            @transport = @transport&.fresh
            @registry_transport = nil
          end
          @pid = Process.pid
          @thread = Thread.new { run }
          @thread.name = 'watch-seo' if @thread.respond_to?(:name=)
        end
      end

      def running?
        @thread&.alive? || false
      end

      def stop
        @mutex.synchronize do
          @thread&.kill
          @thread&.join(1)
          @thread = nil
          @transport&.close
        end
      rescue StandardError
        nil
      end

      def report_registry!
        body = registry_payload
        return nil unless body

        result = registry_transport.post(body)
        if result.drop? && result.code != 404
          WatchClient.diagnose("SEO public pages not accepted: #{result.error || "HTTP #{result.code}"}")
        end
        result
      rescue StandardError => e
        WatchClient.diagnose("SEO public pages failed: #{e.class}: #{e.message}")
        nil
      end

      private

      def registry_transport
        @registry_transport ||= Transport.new(@config, **Transport::SEO_PUBLIC_PAGES)
      end

      def run
        Thread.current[:watch_client_internal] = true
        @sleeper.call(@first_delay)
        loop do
          report_with_retries!
          @sleeper.call(@interval + rand(@jitter + 1))
        end
      rescue StandardError => e
        WatchClient.diagnose("SEO capabilities thread stopped: #{e.class}: #{e.message}")
      end

      def transport
        @transport ||= Transport.new(@config, **Transport::SEO_CAPABILITIES)
      end
    end
  end
end
