# frozen_string_literal: true

require 'securerandom'

module WatchClient
  module Seo
    # Pulls the published SEO configuration from Watch (GET /api/v1/seo/configuration) about every
    # INTERVAL seconds, validates it (SnapshotValidator), stores it atomically (the Store) and acknowledges it
    # (POST /api/v1/seo/acknowledgements, retried at the next sync until Watch has it).
    #
    # One background thread per process, started again after a fork, never in the request path. A failed or
    # refused sync keeps the last good configuration; it stays in use until its maximum staleness (at most 14
    # days) and then the app's own metadata is used. Nothing runs unless SEO is switched on (Configuration#seo?).
    class Synchronizer
      INTERVAL = 300
      JITTER = 30
      FIRST_DELAY = 15
      BACKOFF = [30, 120, 600, 1800].freeze

      class << self
        attr_reader :instance

        def install!(config = WatchClient.configuration)
          return nil unless config.seo?

          @instance ||= new(config, store: Seo.store(config))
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

      attr_reader :last_outcome, :pending_ack

      def initialize(config, store:, http: nil, ack_transport: nil, sleeper: ->(seconds) { sleep(seconds) },
                     now: -> { Time.now.to_f }, first_delay: FIRST_DELAY, interval: INTERVAL, jitter: JITTER)
        @config = config
        @store = store
        @http = http
        @ack_transport = ack_transport
        @sleeper = sleeper
        @now = now
        @first_delay = first_delay
        @interval = interval
        @jitter = jitter
        @mutex = Mutex.new
        @acked = Set.new
        @pending_ack = nil
        @pid = nil
        @thread = nil
        @instance_id = SecureRandom.hex(16)
      end

      def instance_id
        renew_identity
        @instance_id
      end

      # One sync. :applied, :unchanged, :none, :rejected, :retry or :drop.
      def sync!
        renew_identity
        record = @store.read
        etag = record && record['snapshot'] ? %("#{record['revision']}-#{record['checksum']}") : nil
        status, body, = http.fetch(etag: etag)
        @last_outcome =
          case status
          when :ok then apply(body, record)
          when :not_modified
            @store.touch(fetched_at: @now.call)
            queue_ack(record['revision'], 'applied') if record
            :unchanged
          when :none
            @store.clear_active(seen_revision: record&.fetch('revision', 0))
            :none
          else
            # The key was refused (rotated in Watch): stop using what it delivered; the replay floor stays.
            @store.clear_active(seen_revision: record&.fetch('revision', 0)) if status == :drop && body == 'HTTP 401'
            diagnose_drop(body) if status == :drop
            status
          end
        flush_ack
        @last_outcome
      rescue StandardError => e
        WatchClient.diagnose("SEO configuration sync failed: #{e.class}: #{e.message}")
        @last_outcome = :retry
      end

      # A Watch without Autonomous SEO answers 404 (quiet); other refusals are reported once until they change.
      def diagnose_drop(message)
        return if ['HTTP 404', @last_drop].include?(message)

        @last_drop = message
        WatchClient.diagnose("SEO configuration sync: #{message}")
      end

      def ensure_running
        return if @pid == Process.pid && @thread&.alive?

        @mutex.synchronize do
          return if @pid == Process.pid && @thread&.alive?

          @ack_transport = @ack_transport&.fresh if @pid && @pid != Process.pid
          @pid = Process.pid
          @thread = Thread.new { run }
          @thread.name = 'watch-seo-sync' if @thread.respond_to?(:name=)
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
          @ack_transport&.close
        end
      rescue StandardError
        nil
      end

      private

      def apply(body, record)
        origin = Seo.canonical_origin(@config.seo_origin)
        result = SnapshotValidator.validate(body, environment: @config.environment, origin: origin,
                                                  floor: record&.fetch('highest_revision', nil))
        unless result.ok
          WatchClient.diagnose("SEO configuration refused: #{result.error_code}")
          queue_ack(body['revision'], 'rejected', result.error_code) if body['revision'].is_a?(Integer) && body['revision'].positive?
          return :rejected
        end

        if record && record['revision'] == result.revision && record['checksum'] == body['checksum'] && record['snapshot']
          @store.touch(fetched_at: @now.call)
          queue_ack(result.revision, 'applied')
          return :unchanged
        end

        written = @store.replace('binding' => Seo.binding_digest(@config), 'revision' => result.revision, 'checksum' => body['checksum'],
                                 'snapshot' => result.snapshot, 'fetched_at' => @now.call, 'max_stale' => result.max_stale)
        unless written
          queue_ack(result.revision, 'rejected', 'replayed')
          return :rejected
        end

        Seo.state(@config).refresh! if Seo.state_built?
        queue_ack(result.revision, 'applied')
        :applied
      rescue StandardError => e
        WatchClient.diagnose("SEO configuration not stored: #{e.class}: #{e.message}")
        queue_ack(body['revision'], 'rejected', 'store_failed') if body['revision'].is_a?(Integer)
        :rejected
      end

      def queue_ack(revision, status, error_code = nil)
        key = [revision, status, error_code]
        @pending_ack = key unless @acked.include?(key)
      end

      def flush_ack
        return unless @pending_ack

        revision, status, error_code = @pending_ack
        payload = { 'revision' => revision, 'environment' => @config.environment.to_s, 'instance_id' => @instance_id,
                    'status' => status, 'plugin_version' => VERSION }
        payload['error_code'] = error_code if error_code
        result = ack_transport.post(payload)
        if result.ok? || result.drop?
          @acked << @pending_ack
          @pending_ack = nil
        end
      rescue StandardError
        nil
      end

      # A forked process is another instance: its own id and its own acknowledgements.
      def renew_identity
        return if @identity_pid == Process.pid

        @instance_id = SecureRandom.hex(16) if @identity_pid
        @identity_pid = Process.pid
        @acked = Set.new
      end

      def run
        Thread.current[:watch_client_internal] = true
        @sleeper.call(@first_delay)
        failures = 0
        loop do
          outcome = sync!
          failures = outcome == :retry ? failures + 1 : 0
          delay = failures.positive? ? BACKOFF[[failures - 1, BACKOFF.size - 1].min] : @interval + rand(@jitter + 1)
          @sleeper.call(delay)
        end
      rescue StandardError => e
        WatchClient.diagnose("SEO configuration thread stopped: #{e.class}: #{e.message}")
      end

      def http
        @http ||= Http.new(@config)
      end

      def ack_transport
        @ack_transport ||= Transport.new(@config, **Transport::SEO_ACKNOWLEDGEMENTS)
      end
    end
  end
end
