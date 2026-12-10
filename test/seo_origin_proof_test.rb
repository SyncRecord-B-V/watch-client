# frozen_string_literal: true

require 'test_helper'

class SeoOriginProofTest < Minitest::Test
  include WatchTestHelpers

  NONCE = 'ab' * 32
  APP = ->(_env) { [200, { 'content-type' => 'text/html' }, ['the app']] }

  def setup
    @hub = FakeHub.new
    configure_for(@hub, seo_enabled: true, seo_origin: 'https://www.example.com')
    @middleware = WatchClient::Seo::OriginProof.new(APP)
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
  end

  def call(path, method: 'GET', **headers)
    @middleware.call({ 'PATH_INFO' => path, 'REQUEST_METHOD' => method }.merge(headers))
  end

  def expected_proof(origin: 'https://www.example.com', environment: 'production', nonce: NONCE)
    key = OpenSSL::HMAC.hexdigest('SHA256', 'lh_test_key', 'watch-seo-proof-key:v1')
    OpenSSL::HMAC.hexdigest('SHA256', [key].pack('H*'), "watch-seo-proof:v1|#{origin}|#{environment}|#{nonce}")
  end

  def test_answers_the_proof_for_the_configured_origin_and_environment
    status, headers, body = call("/watch/seo-proof/#{NONCE}")
    assert_equal 200, status
    assert_equal 'text/plain', headers['content-type']
    assert_equal 'no-store', headers['cache-control']
    assert_equal 'noindex', headers['x-robots-tag']
    assert_equal [expected_proof], body
    assert_match(/\A[0-9a-f]{64}\z/, body.first)
  end

  def test_ignores_the_requests_host_and_forwarded_headers
    _, _, body = call("/watch/seo-proof/#{NONCE}", 'HTTP_HOST' => 'evil.example.net',
                                                   'HTTP_X_FORWARDED_HOST' => 'evil.example.net')
    assert_equal [expected_proof], body
  end

  def test_follows_a_custom_browser_path
    WatchClient.configuration.browser_path = '/assets/watch'
    assert_equal 200, call("/assets/watch/seo-proof/#{NONCE}").first
    assert_equal ['the app'], call("/watch/seo-proof/#{NONCE}").last
  end

  def test_refuses_malformed_nonces_and_other_methods
    assert_equal 404, call('/watch/seo-proof/short').first
    assert_equal 404, call("/watch/seo-proof/#{NONCE.upcase}").first, 'uppercase hex is not the wire format'
    assert_equal 404, call("/watch/seo-proof/#{NONCE}/extra").first
    assert_equal 405, call("/watch/seo-proof/#{NONCE}", method: 'POST').first
    status, _, body = call("/watch/seo-proof/#{NONCE}", method: 'HEAD')
    assert_equal [200, []], [status, body]
  end

  def test_other_paths_go_to_the_app
    assert_equal ['the app'], call('/products').last
    assert_equal ['the app'], call('/watch/watch.js').last
  end

  def test_passes_through_when_seo_is_switched_off_locally
    WatchClient.configuration.seo_enabled = false
    assert_equal ['the app'], call("/watch/seo-proof/#{NONCE}").last
  end

  def test_a_failure_here_never_reaches_the_visitor
    WatchClient.configuration.define_singleton_method(:environment) { raise ArgumentError, 'boom' }
    assert_equal ['the app'], call("/watch/seo-proof/#{NONCE}").last
    assert_includes WatchClient.configuration.diagnostics.string, 'SEO proof failed'
  end

  def test_works_without_an_installed_reporter
    assert_nil WatchClient::Seo::Capabilities.instance
    assert_equal 200, call("/watch/seo-proof/#{NONCE}").first
  end
end
