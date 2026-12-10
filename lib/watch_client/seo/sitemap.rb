# frozen_string_literal: true

require 'erb'

module WatchClient
  module Seo
    # Opt-in sitemap adapter: the approved public pages Watch published that the app itself also declares
    # public and doesn't deny, only when "watch_client lists approved pages in a sitemap" is on in Watch.
    # The app's own sitemap and robots.txt are never changed; an app either merges these URLs into its sitemap
    # or mounts the App:
    #
    #   urls = WatchClient::Seo::Sitemap.merge(my_sitemap_urls)          # deduplicated, own URLs first
    #   mount WatchClient::Seo::Sitemap::App.new => '/watch-sitemap.xml' # then list it in robots.txt yourself
    module Sitemap
      MAX_URLS = 500

      module_function

      def urls(config = WatchClient.configuration)
        return [] unless config.seo?

        snapshot = Seo.state(config).snapshot
        return [] unless snapshot && snapshot['sitemap'] == true

        origin = snapshot['origin']
        snapshot['pages'].select { |page| page['locale'].to_s.empty? && Seo.locally_public?(page['path'], nil, config) }
                         .map { |page| "#{origin}#{page['path']}" }.uniq.first(MAX_URLS)
      rescue StandardError
        []
      end

      def merge(existing, config = WatchClient.configuration)
        (Array(existing).map(&:to_s) + urls(config)).uniq
      end

      def xml(list)
        entries = list.map { |url| "  <url><loc>#{ERB::Util.html_escape(url)}</loc></url>" }
        %(<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n#{entries.join("\n")}\n</urlset>\n)
      end

      # A Rack app serving the list (404 while there is nothing to list).
      class App
        def call(_env)
          list = Sitemap.urls
          return [404, { 'content-type' => 'text/plain' }, ["not found\n"]] if list.empty?

          [200, { 'content-type' => 'application/xml', 'cache-control' => 'public, max-age=300' }, [Sitemap.xml(list)]]
        end
      end
    end
  end
end
