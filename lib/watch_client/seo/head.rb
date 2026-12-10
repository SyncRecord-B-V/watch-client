# frozen_string_literal: true

require 'erb'
require 'json'

module WatchClient
  module Seo
    # The head tags of a page: title, description, social title/description, canonical link and JSON-LD,
    # each exactly once. Use it INSTEAD of the app's own tags for these fields (in the layout):
    #
    #   <%= watch_seo_tags title: content_for(:title), description: @description, lock: [:title] %>
    #
    # Per field: the app's own value when the field is locked, else the value published in Watch (manual
    # values over generated ones, decided in Watch), else the app's own value. Managed values only on pages the
    # app itself declares public (seo_public_pages, seo_public_families) and doesn't deny (seo_deny_paths);
    # SEO switched off locally or an expired configuration: the app's own values only. A robots value is
    # printed as given and never changed: Watch never loosens noindex. Values are HTML-escaped; JSON-LD is
    # serialized so it can't close its script element. Rendering reads local state only.
    module Head
      FIELDS = %i[title description og_title og_description canonical_url structured_data].freeze

      module_function

      # Values per field after precedence (strings, or a Hash for structured_data).
      def resolve(path:, locale: nil, native: {}, lock: [], config: WatchClient.configuration)
        native = native.transform_keys(&:to_sym)
        locked = Array(lock).map(&:to_sym)
        managed = managed_fields(path, locale, config)
        FIELDS.to_h do |field|
          own = native[field]
          own = nil if own.respond_to?(:empty?) && own.empty?
          value = locked.include?(field) && own ? own : (managed && managed[field.to_s]) || own
          [field, value]
        end
      end

      def managed_fields(path, locale, config)
        return nil unless config.seo? && path.is_a?(String)
        return nil unless Seo.locally_public?(path, locale, config)

        Seo.state(config).fields_for(path, locale)
      rescue StandardError => e
        WatchClient.diagnose("SEO tags fell back to the app's own: #{e.class}: #{e.message}")
        nil
      end

      def tags(path:, locale: nil, native: {}, lock: [], robots: nil, config: WatchClient.configuration)
        values = resolve(path: path, locale: locale, native: native, lock: lock, config: config)
        html = []
        html << "<title>#{h(values[:title])}</title>" if present?(values[:title])
        html << %(<meta name="description" content="#{h(values[:description])}">) if present?(values[:description])
        html << %(<meta name="robots" content="#{h(robots)}">) if present?(robots)
        html << %(<meta property="og:title" content="#{h(values[:og_title])}">) if present?(values[:og_title])
        html << %(<meta property="og:description" content="#{h(values[:og_description])}">) if present?(values[:og_description])
        html << %(<link rel="canonical" href="#{h(values[:canonical_url])}">) if present?(values[:canonical_url])
        html << %(<script type="application/ld+json">#{json_ld(values[:structured_data])}</script>) if values[:structured_data].is_a?(Hash)
        html.join("\n")
      end

      # JSON that is safe inside <script>: no "<", ">", "&" or line separators survive unescaped.
      def json_ld(data)
        JSON.generate(data).gsub(/[<>&\u2028\u2029]/) { |char| format(%q(\u%04x), char.ord) }
      end

      def h(value) = ERB::Util.html_escape(value.to_s)

      def present?(value) = !value.nil? && !(value.respond_to?(:empty?) && value.empty?)

      # Included in Action View by the Railtie.
      module Helper
        def watch_seo_tags(title: nil, description: nil, og_title: nil, og_description: nil, canonical_url: nil,
                           structured_data: nil, lock: [], robots: nil)
          # Without a request (a layout shared with mailers) only the app's own values are rendered.
          current = respond_to?(:request) ? request : nil
          locale = defined?(::I18n) ? ::I18n.locale.to_s : nil
          native = { title: title, description: description, og_title: og_title, og_description: og_description,
                     canonical_url: canonical_url, structured_data: structured_data }
          html = Head.tags(path: current&.path, locale: locale, native: native, lock: lock, robots: robots)
          html.respond_to?(:html_safe) ? html.html_safe : html
        end
      end
    end
  end
end
