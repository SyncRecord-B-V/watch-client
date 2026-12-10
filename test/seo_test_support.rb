# frozen_string_literal: true

require 'tmpdir'

# Builds configuration answers the way Watch does (docs/SEO_PLUGIN_PROTOCOL.md).
module SeoSnapshots
  ORIGIN = 'https://www.example.com'

  def snapshot(revision: 1, enabled: true, environment: 'production', origin: ORIGIN, pages: nil, sitemap: false)
    pages ||= [{ 'path' => '/pricing', 'locale' => '',
                 'fields' => { 'title' => { 'value' => 'Managed <title>', 'source' => 'manual' },
                               'description' => { 'value' => 'Managed "description"', 'source' => 'generated' },
                               'canonical_url' => { 'value' => "#{ORIGIN}/pricing", 'source' => 'generated' },
                               'structured_data' => { 'value' => { '@context' => 'https://schema.org', '@type' => 'WebPage',
                                                                   'name' => '</script><script>alert(1)</script>' },
                                                      'source' => 'generated' } } }]
    { 'schema_version' => 1, 'revision' => revision, 'enabled' => enabled, 'environment' => environment, 'origin' => origin,
      'generator_version' => 'gen-test', 'created_at' => '2026-12-10T00:00:00Z', 'sitemap' => sitemap,
      'pages' => enabled ? pages : [] }
  end

  def envelope(snap = snapshot, checksum: nil, max_stale: 14 * 24 * 3600)
    { 'revision' => snap['revision'], 'checksum' => checksum || WatchClient::Seo::SnapshotValidator.checksum(snap),
      'issued_at' => '2026-12-10T00:00:00Z', 'max_stale_seconds' => max_stale, 'snapshot' => snap }
  end

  # Stand-in for Seo::Http: a queue of answers; records the ETags it was sent.
  class FakeHttp
    attr_reader :etags

    def initialize(*answers)
      @answers = answers
      @etags = []
    end

    def push(*answers) = @answers.concat(answers)

    def fetch(etag: nil)
      @etags << etag
      @answers.shift || [:retry, 'no answer']
    end
  end

  # Stand-in for Transport: records posts, answers ok (or the given statuses).
  class FakeTransport
    attr_reader :posts

    def initialize(*statuses)
      @statuses = statuses
      @posts = []
    end

    def post(payload)
      @posts << payload
      WatchClient::Transport::Result.new(status: @statuses.shift || :ok, code: 202)
    end

    def fresh = self
    def close = nil
  end
end
