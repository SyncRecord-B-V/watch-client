# frozen_string_literal: true

require 'test_helper'

class SeoCapabilitiesTest < Minitest::Test
  include WatchTestHelpers

  API_KEY = 'lh_test_key'

  def setup
    @hub = FakeHub.new
    configure_for(@hub, seo_enabled: true, seo_origin: 'https://WWW.Example.com/')
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
  end

  def config = WatchClient.configuration

  def reporter(**options)
    WatchClient::Seo::Capabilities.new(config, sleeper: ->(_seconds) {}, first_delay: 0, **options)
  end

  def test_off_by_default_and_without_a_valid_origin
    WatchClient.reset!
    configure_for(@hub)
    refute config.seo?, 'SEO is opt-in'
    assert_nil WatchClient::Seo::Capabilities.install!(config)

    configure_for(@hub, seo_enabled: true, seo_origin: 'http://www.example.com')
    refute config.seo?, 'an http origin is refused'
    assert_includes config.validate!.join, 'seo_origin'

    configure_for(@hub, seo_enabled: true, seo_origin: 'https://www.example.com', enabled: false)
    refute config.seo?, 'nothing runs while the gem itself is off'
  end

  def test_environment_variables
    ENV['WATCH_SEO'] = 'true'
    ENV['WATCH_SEO_ORIGIN'] = 'https://shop.example.com'
    fresh = WatchClient::Configuration.new
    assert fresh.seo_enabled
    assert_equal 'https://shop.example.com', fresh.seo_origin
  ensure
    ENV.delete('WATCH_SEO')
    ENV.delete('WATCH_SEO_ORIGIN')
  end

  def test_canonical_origin_matches_watch
    seo = WatchClient::Seo
    assert_equal 'https://www.example.com', seo.canonical_origin('https://WWW.Example.com/')
    assert_equal 'https://www.example.com', seo.canonical_origin('https://www.example.com:443')
    [nil, '', 'http://www.example.com', 'https://www.example.com:8443', 'https://www.example.com/shop',
     'https://user@www.example.com', 'https://www.example.com/?q=1', 'https://127.0.0.1', 'https://localhost',
     'https://www.exa mple.com', 'https://www.example.com\\@evil.test'].each do |bad|
      assert_nil seo.canonical_origin(bad), bad.inspect
    end
  end

  def test_payload_carries_the_derived_key_never_the_api_key
    payload = reporter.payload
    assert_equal 1, payload['schema_version']
    assert_equal 'production', payload['environment']
    assert_equal 'https://www.example.com', payload['origin']
    assert_equal '/watch', payload['browser_path']
    assert_equal %w[origin_proof_v1 public_registry_v1 config_sync_v1 sitemap_v1], payload['capabilities']
    assert_match(/\A[0-9a-f]{64}\z/, payload['proof_key'])
    assert_equal OpenSSL::HMAC.hexdigest('SHA256', API_KEY, 'watch-seo-proof-key:v1'), payload['proof_key']
    refute_includes JSON.generate(payload), API_KEY
  end

  def test_reports_to_watch_with_the_server_key
    assert_equal :ok, reporter.report!
    request = @hub.next_request
    assert_equal '/api/v1/seo/capabilities', request.path
    assert_equal "Bearer #{API_KEY}", request.headers['authorization']
    assert_equal 'https://www.example.com', request.json['origin']
  end

  def test_a_watch_without_seo_is_quiet_and_not_retried
    @hub.respond_with(404)
    sleeps = []
    subject = WatchClient::Seo::Capabilities.new(config, sleeper: ->(seconds) { sleeps << seconds }, first_delay: 0)
    assert_equal :unsupported, subject.report_with_retries!
    assert_empty sleeps
    assert_empty config.diagnostics.string
  end

  def test_unreachable_watch_is_retried_a_few_times_with_backoff
    @hub.respond_with(503, 503, 202)
    sleeps = []
    subject = WatchClient::Seo::Capabilities.new(config, sleeper: ->(seconds) { sleeps << seconds }, first_delay: 0)
    assert_equal :ok, subject.report_with_retries!
    assert_equal [30, 120], sleeps
  end

  def test_a_refused_report_is_diagnosed_without_retrying
    @hub.respond_with(422)
    assert_equal :failed, reporter.report_with_retries!
    assert_includes config.diagnostics.string, 'SEO capabilities not accepted'
  end

  def test_refreshes_after_the_interval_in_the_background
    reports = Queue.new
    subject = WatchClient::Seo::Capabilities.new(config, sleeper: ->(seconds) { sleep([seconds, 0.05].min) }, first_delay: 0,
                                                         interval: 0, jitter: 0)
    subject.define_singleton_method(:report!) { reports << :report }
    subject.ensure_running
    3.times { reports.pop }
    assert subject.running?
  ensure
    subject&.stop
    refute subject&.running?
  end

  def test_ensure_running_starts_one_thread
    subject = reporter(first_delay: 60)
    subject.ensure_running
    thread = subject.instance_variable_get(:@thread)
    subject.ensure_running
    assert_same thread, subject.instance_variable_get(:@thread)
  ensure
    subject&.stop
  end

  def test_a_forked_child_starts_its_own_reporter
    skip 'fork not supported' unless Process.respond_to?(:fork)

    subject = reporter(first_delay: 60)
    subject.ensure_running
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      parent_thread = subject.instance_variable_get(:@thread)
      subject.ensure_running
      writer.write(subject.running? && !subject.instance_variable_get(:@thread).equal?(parent_thread) ? 'own' : 'none')
      writer.close
      exit!(0)
    end
    writer.close
    Process.wait(pid)
    assert_equal 'own', reader.read
  ensure
    subject&.stop
  end

  def test_reset_stops_the_reporter
    WatchClient::Seo::Capabilities.install!(config)
    assert WatchClient::Seo::Capabilities.instance.running?
    WatchClient.reset!
    assert_nil WatchClient::Seo::Capabilities.instance
  end
end
