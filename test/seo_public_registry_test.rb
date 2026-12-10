# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

class SeoPublicRegistryTest < Minitest::Test
  include WatchTestHelpers
  include SeoSnapshots

  def setup
    @hub = FakeHub.new
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
  end

  def reporter
    WatchClient::Seo::Capabilities.new(WatchClient.configuration, sleeper: ->(_) {}, first_delay: 0)
  end

  def test_sends_declared_pages_and_families_after_the_capability_report
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_public_pages: ['/', { path: '/pricing', locale: 'nl' }, 42],
                        seo_public_families: ['/blog/'])
    assert_equal :ok, reporter.report!
    assert_equal '/api/v1/seo/capabilities', @hub.next_request.path
    registry = @hub.next_request
    assert_equal '/api/v1/seo/public_pages', registry.path
    assert_equal({ 'environment' => 'production', 'pages' => ['/', { 'path' => '/pricing', 'locale' => 'nl' }], 'families' => ['/blog/'] },
                 registry.json)
  end

  def test_sends_nothing_without_declared_pages_or_after_a_refused_report
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN)
    reporter.report!
    @hub.next_request
    assert_nil @hub.next_request(timeout: 0.2)

    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_public_pages: ['/'])
    @hub.respond_with(404)
    assert_equal :unsupported, reporter.report!
    @hub.next_request
    assert_nil @hub.next_request(timeout: 0.2)
  end
end
