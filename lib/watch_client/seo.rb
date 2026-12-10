# frozen_string_literal: true

require 'openssl'
require 'uri'

module WatchClient
  # Autonomous SEO support (opt-in: WATCH_SEO=true and WATCH_SEO_ORIGIN). The gem
  #
  #   - tells Watch it supports SEO and which pages are public (Seo::Capabilities: at boot, then about every
  #     24 hours, with config.seo_public_pages and seo_public_families),
  #   - answers Watch's website check (Seo::OriginProof at <browser_path>/seo-proof/<nonce>), which proves
  #     that the public website is served by an app holding this app's API key,
  #   - pulls the configuration published in Watch (Seo::Synchronizer) into a local store, and
  #   - renders it where the app asks: watch_seo_tags in the layout (Seo::Head), the optional sitemap
  #     adapter (Seo::Sitemap).
  #
  # Nothing changes on a page that doesn't use watch_seo_tags. The protocol is described in Watch's
  # docs/SEO_PLUGIN_PROTOCOL.md; both sides must compute exactly the same values.
  module Seo
    SCHEMA_VERSION = 1
    CAPABILITIES = %w[origin_proof_v1 public_registry_v1 config_sync_v1 sitemap_v1].freeze
    KEY_LABEL = 'watch-seo-proof-key:v1'
    PROOF_LABEL = 'watch-seo-proof:v1'
    NONCE_FORMAT = /\A[0-9a-f]{64}\z/
    LABEL = /[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?/
    HOST = /\A(?:#{LABEL}\.)+[a-z][a-z0-9-]{0,61}[a-z0-9]\z/

    module_function

    # "https://www.example.com" (lowercase host, no port, path, query or user name), or nil when the
    # value isn't a public https origin. Watch canonicalizes the website it checks the same way.
    def canonical_origin(value)
      text = value.to_s.strip
      return nil if text.empty? || text.length > 255 || text.match?(/[\s\\]/)

      uri = URI.parse(text)
      return nil unless uri.is_a?(URI::HTTPS) && uri.userinfo.nil? && uri.query.nil? && uri.fragment.nil?
      return nil unless (uri.path.empty? || uri.path == '/') && uri.port == 443

      host = uri.host.to_s.downcase.chomp('.')
      host.length <= 253 && host.match?(HOST) ? "https://#{host}" : nil
    rescue URI::Error
      nil
    end

    # The 32-byte proof key derived from the API key, as 64 lowercase hex characters. Reveals nothing about
    # the API key; changes when the key is rotated.
    def proof_key(api_key)
      OpenSSL::HMAC.hexdigest('SHA256', api_key.to_s, KEY_LABEL)
    end

    # The answer to one website check: lowercase hex HMAC-SHA256 with the decoded proof key.
    def proof(proof_key_hex, origin:, environment:, nonce:)
      OpenSSL::HMAC.hexdigest('SHA256', [proof_key_hex].pack('H*'), [PROOF_LABEL, origin, environment, nonce].join('|'))
    end

    STORE_MUTEX = Mutex.new

    # Identifies the connection a stored configuration belongs to: Watch's URL, the API key (through the derived
    # proof key, never the key itself), the environment and the website. Another binding never sees it.
    def binding_digest(config = WatchClient.configuration)
      OpenSSL::Digest::SHA256.hexdigest(['watch-seo-binding:v1', config.url.to_s.chomp('/'), proof_key(config.api_key),
                                         config.environment.to_s, canonical_origin(config.seo_origin).to_s].join('|'))
    end

    # The configured store: config.seo_store = :file (default, tmp/watch_seo/<environment>-<binding>.json),
    # :active_record, or an object with read/replace/touch/clear_active/version_token. Rebuilt when the binding
    # changes (WatchClient.configure with another key, URL, environment or website).
    def store(config = WatchClient.configuration)
      digest = binding_digest(config)
      STORE_MUTEX.synchronize do
        if @store.nil? || @store_binding != digest
          @store_binding = digest
          @state = nil
          @store =
            case config.seo_store
            when nil, :file then FileStore.new(config.seo_store_path || default_store_path(config, digest), binding: digest)
            when :active_record then ActiveRecordStore.new(binding: digest)
            else config.seo_store
            end
        end
        @store
      end
    end

    def state(config = WatchClient.configuration)
      current = store(config)
      @state || begin
        built = State.new(current, binding: @store_binding)
        STORE_MUTEX.synchronize { @state ||= built }
      end
    end

    def state_built? = !@state.nil?

    def default_store_path(config, digest = binding_digest(config))
      root = config.app_root || Dir.pwd
      File.join(root, 'tmp', 'watch_seo', "#{config.environment.to_s.gsub(/[^A-Za-z0-9._-]/, '_')}-#{digest[0, 16]}.json")
    end

    # Pages the app itself declares public (seo_public_pages, or under seo_public_families) and doesn't deny
    # (seo_deny_paths). Only these ever get managed metadata or a sitemap entry, whatever Watch publishes.
    def locally_public?(path, locale = nil, config = WatchClient.configuration)
      return false unless path.is_a?(String) && path.start_with?('/')
      return false if under_any?(path, config.seo_deny_paths)

      declared = Array(config.seo_public_pages).any? do |page|
        if page.is_a?(Hash)
          page_path = (page[:path] || page['path']).to_s
          page_locale = (page[:locale] || page['locale']).to_s
          page_path == path && (page_locale.empty? || page_locale == locale.to_s)
        else
          page.to_s == path
        end
      end
      declared || under_any?(path, config.seo_public_families)
    end

    def under_any?(path, prefixes)
      Array(prefixes).any? do |prefix|
        stem = prefix.to_s.chomp('/')
        stem.empty? || path == stem || path.start_with?("#{stem}/")
      end
    end

    # Background work after a fork (called on requests by OriginProof; only a pid check otherwise).
    def ensure_running(install: false)
      if install && (Capabilities.instance.nil? || Synchronizer.instance.nil?)
        Capabilities.install!
        Synchronizer.install!
      else
        Capabilities.ensure_running
        Synchronizer.ensure_running
      end
    end

    def reset!
      Capabilities.reset!
      Synchronizer.reset!
      STORE_MUTEX.synchronize do
        @store = nil
        @store_binding = nil
        @state = nil
      end
    end
  end
end

require 'watch_client/seo/capabilities'
require 'watch_client/seo/origin_proof'
require 'watch_client/seo/http'
require 'watch_client/seo/snapshot_validator'
require 'watch_client/seo/store'
require 'watch_client/seo/state'
require 'watch_client/seo/synchronizer'
require 'watch_client/seo/head'
require 'watch_client/seo/sitemap'
