# frozen_string_literal: true

require 'json'
require 'openssl'
require 'time'

module WatchClient
  module Seo
    # Checks a configuration answer from Watch before anything is stored (docs/SEO_PLUGIN_PROTOCOL.md):
    # schema, checksum over the canonical JSON, binding to this environment and website, a revision that only
    # goes up (replay floor), and bounded field values. A rejected snapshot never replaces the last good one.
    module SnapshotValidator
      SCHEMA_VERSION = 1
      FIELDS = %w[title description og_title og_description canonical_url structured_data].freeze
      LIMITS = { 'title' => 300, 'description' => 1000, 'og_title' => 300, 'og_description' => 1000, 'canonical_url' => 2048 }.freeze
      SOURCES = %w[manual generated].freeze
      MAX_PAGES = 500
      MAX_STRUCTURED_BYTES = 8192
      MAX_STALE = 14 * 24 * 3600

      Result = Struct.new(:ok, :error_code, :revision, :snapshot, :max_stale, keyword_init: true)

      module_function

      # Canonical JSON: object keys sorted at every level, no whitespace (Watch computes the checksum the same way).
      def canonical_json(value)
        JSON.generate(deep_sort(value))
      end

      def deep_sort(value)
        case value
        when Hash then value.to_h { |key, item| [key.to_s, item] }.sort.to_h { |key, item| [key, deep_sort(item)] }
        when Array then value.map { |item| deep_sort(item) }
        else value
        end
      end

      def checksum(snapshot)
        OpenSSL::Digest::SHA256.hexdigest(canonical_json(snapshot))
      end

      # body: the parsed 200 answer. floor: the highest revision this app ever accepted (persistent).
      def validate(body, environment:, origin:, floor:)
        revision = body['revision']
        snapshot = body['snapshot']
        return reject('invalid_snapshot') unless revision.is_a?(Integer) && revision.positive? && snapshot.is_a?(Hash)
        return reject('invalid_snapshot') unless body['checksum'].is_a?(String) && body['checksum'].match?(/\A[0-9a-f]{64}\z/)
        return reject('schema_unsupported') unless snapshot['schema_version'] == SCHEMA_VERSION
        return reject('checksum_mismatch') unless checksum(snapshot) == body['checksum']
        return reject('invalid_snapshot') unless snapshot['revision'] == revision
        return reject('binding_mismatch') unless snapshot['environment'] == environment.to_s && snapshot['origin'] == origin
        return reject('replayed') if floor && revision < floor

        error = check_pages(snapshot, origin)
        return reject(error) if error

        stale = body['max_stale_seconds']
        max_stale = stale.is_a?(Integer) && stale.positive? ? [stale, MAX_STALE].min : MAX_STALE
        Result.new(ok: true, revision: revision, snapshot: snapshot, max_stale: max_stale)
      end

      def check_pages(snapshot, origin)
        enabled = snapshot['enabled']
        pages = snapshot['pages']
        return 'invalid_snapshot' unless [true, false].include?(enabled) && pages.is_a?(Array) && pages.size <= MAX_PAGES
        return 'invalid_snapshot' if !enabled && !pages.empty?

        pages.each do |page|
          unless page.is_a?(Hash) && valid_path?(page['path']) && page['locale'].is_a?(String) && page['locale'].length <= 16
            return 'invalid_snapshot'
          end

          fields = page['fields']
          return 'invalid_snapshot' unless fields.is_a?(Hash) && (fields.keys - FIELDS).empty?

          fields.each { |name, entry| return 'invalid_snapshot' unless valid_field?(name, entry, origin) }
        end
        nil
      end

      def valid_path?(path)
        path.is_a?(String) && path.start_with?('/') && path.length <= 2048 && !path.start_with?('//') && !path.match?(/[\s<>"\\]/)
      end

      def valid_field?(name, entry, origin)
        return false unless entry.is_a?(Hash) && SOURCES.include?(entry['source'])

        value = entry['value']
        case name
        when 'structured_data'
          value.is_a?(Hash) && JSON.generate(value).bytesize <= MAX_STRUCTURED_BYTES
        when 'canonical_url'
          value.is_a?(String) && value.length <= LIMITS[name] && value.start_with?("#{origin}/") && !value.match?(/[\s<>"\\]/)
        else
          value.is_a?(String) && !value.empty? && value.length <= LIMITS[name] && value.valid_encoding?
        end
      rescue JSON::GeneratorError
        false
      end

      def reject(code)
        Result.new(ok: false, error_code: code)
      end
    end
  end
end
