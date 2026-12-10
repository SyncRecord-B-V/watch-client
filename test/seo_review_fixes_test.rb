# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

# Regressions from the Phase 1 self-review (the generator test is in seo_active_record_store_test.rb): start-up
# on other servers, quiet 404s, the helper without a request and the store option check.
class SeoReviewFixesTest < Minitest::Test
  include WatchTestHelpers
  include SeoSnapshots

  def setup
    @hub = FakeHub.new
    @dir = Dir.mktmpdir
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_store_path: File.join(@dir, 'snap.json'), seo_public_pages: ['/pricing'])
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
    FileUtils.rm_rf(@dir)
  end

  def test_a_server_the_railtie_did_not_recognise_starts_seo_at_its_first_request
    assert_nil WatchClient::Seo::Capabilities.instance
    app = ->(_env) { [200, {}, ['ok']] }
    WatchClient::Seo::OriginProof.new(app).call('PATH_INFO' => '/', 'REQUEST_METHOD' => 'GET')
    assert WatchClient::Seo::Capabilities.instance&.running?
    assert WatchClient::Seo::Synchronizer.instance
  end

  def test_an_old_watch_404_is_quiet_and_other_refusals_are_reported_once
    http = Class.new do
      def initialize(answers) = @answers = answers
      def fetch(**) = @answers.shift
    end.new([[:drop, 'HTTP 404'], [:drop, 'HTTP 404'], [:drop, 'HTTP 403'], [:drop, 'HTTP 403']])
    sync = WatchClient::Seo::Synchronizer.new(WatchClient.configuration, store: WatchClient::Seo.store, http: http,
                                                                         ack_transport: Object.new.tap { |t| def t.post(_) = true })
    4.times { sync.sync! }
    log = WatchClient.configuration.diagnostics.string
    refute_includes log, 'HTTP 404'
    assert_equal 1, log.scan('HTTP 403').size
  end

  def test_the_helper_without_a_request_renders_the_apps_own_values
    view = Object.new.extend(WatchClient::Seo::Head::Helper)
    html = view.watch_seo_tags(title: 'Welcome')
    assert_includes html.to_s, '<title>Welcome</title>'
  end

  def test_an_unknown_store_name_is_a_configuration_problem
    WatchClient.configuration.seo_store = :activerecord
    assert(WatchClient.configuration.validate!.any? { |problem| problem.include?('seo_store') })
    WatchClient.configuration.seo_store = :active_record
    assert(WatchClient.configuration.validate!.none? { |problem| problem.include?('seo_store') })
  end
end
