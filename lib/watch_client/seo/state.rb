# frozen_string_literal: true

module WatchClient
  module Seo
    # The configuration this process renders from: the store's record, read again when the store changed
    # (checked at most every REFRESH seconds), so all processes sharing a store follow within seconds. Rendering
    # only ever reads this local state: it never contacts Watch.
    class State
      REFRESH = 10

      # binding: the current connection's Seo.binding_digest; a record of another binding is never used.
      def initialize(store, binding: nil, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, now: -> { Time.now.to_f })
        @store = store
        @binding = binding
        @clock = clock
        @now = now
        @mutex = Mutex.new
        @record = nil
        @token = :unread
        @checked_at = nil
      end

      def record
        @mutex.synchronize do
          if @checked_at.nil? || @clock.call - @checked_at >= REFRESH
            @checked_at = @clock.call
            token = @store.version_token
            if token != @token
              @token = token
              @record = @store.read
              @record = nil if @record && @binding && @record['binding'] != @binding
              @pages = nil
            end
          end
          @record
        end
      rescue StandardError => e
        WatchClient.diagnose("SEO state unreadable: #{e.class}: #{e.message}")
        nil
      end

      def refresh!
        @mutex.synchronize { @checked_at = nil }
        record
      end

      # The usable snapshot: enabled, and synced within its maximum staleness. Otherwise nil: the app's own
      # metadata is used (expiry, SEO turned off in Watch, nothing published).
      def snapshot
        current = record
        snapshot = current && current['snapshot']
        return nil unless snapshot.is_a?(Hash) && snapshot['enabled'] == true

        age = @now.call - current['fetched_at'].to_f
        age <= current['max_stale'].to_i ? snapshot : nil
      end

      # field => value for one page (exact locale first, then the page without a locale), or nil.
      def fields_for(path, locale = nil)
        current = snapshot
        return nil unless current

        pages = @mutex.synchronize do
          @pages = nil unless @pages_for.equal?(current)
          @pages_for = current
          @pages ||= current['pages'].to_h { |page| [[page['path'], page['locale'].to_s], page['fields']] }
        end
        entry = (locale && pages[[path, locale.to_s]]) || pages[[path, '']]
        entry&.transform_values { |field| field['value'] }
      end
    end
  end
end
