# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

class SeoSyncTest < Minitest::Test
  include WatchTestHelpers
  include SeoSnapshots

  def setup
    @hub = FakeHub.new
    @dir = Dir.mktmpdir
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_store_path: File.join(@dir, 'snap.json'), seo_public_pages: ['/pricing'])
    @now = 1_000.0
    @store = WatchClient::Seo.store
    @acks = FakeTransport.new
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
    FileUtils.rm_rf(@dir)
  end

  def sync(*answers)
    @http ||= FakeHttp.new
    @http.push(*answers)
    @sync ||= WatchClient::Seo::Synchronizer.new(WatchClient.configuration, store: @store, http: @http, ack_transport: @acks,
                                                                            now: -> { @now })
    @sync.sync!
  end

  def state
    @state ||= WatchClient::Seo::State.new(@store, binding: WatchClient::Seo.binding_digest, now: -> { @now })
  end

  def test_applies_acknowledges_once_and_uses_etags
    assert_equal :applied, sync([:ok, envelope, '"1-x"'])
    assert_equal 'Managed <title>', state.fields_for('/pricing')['title']
    assert_equal [{ 'revision' => 1, 'environment' => 'production', 'instance_id' => @sync.instance_id, 'status' => 'applied',
                    'plugin_version' => WatchClient::VERSION }], @acks.posts

    assert_equal :unchanged, sync([:not_modified])
    assert_equal %("1-#{envelope['checksum']}"), @http.etags.last
    assert_equal 1, @acks.posts.size, 'acknowledged once per revision and process'
  end

  def test_rejected_snapshots_never_replace_the_good_one
    sync([:ok, envelope(snapshot(revision: 2)), nil])
    assert_equal :rejected, sync([:ok, envelope(snapshot(revision: 3), checksum: 'f' * 64), nil])
    assert_equal :rejected, sync([:ok, envelope(snapshot(revision: 1)), nil])
    assert_equal 2, @store.read['revision']
    statuses = @acks.posts.map { |post| [post['revision'], post['status'], post['error_code']] }
    assert_equal [[2, 'applied', nil], [3, 'rejected', 'checksum_mismatch'], [1, 'rejected', 'replayed']], statuses
  end

  def test_watch_outage_keeps_the_last_good_configuration_until_it_is_too_old
    sync([:ok, envelope(max_stale: 3600), nil])
    assert_equal :retry, sync([:retry, 'HTTP 503'])
    @now += 3000
    assert state.refresh! && state.fields_for('/pricing'), 'still within its maximum staleness'
    @now += 1000
    assert_nil state.fields_for('/pricing'), 'expired: the app\'s own metadata again'
  end

  def test_disabled_revision_and_unbound_environment_return_to_native_metadata
    sync([:ok, envelope(snapshot(revision: 1)), nil])
    sync([:ok, envelope(snapshot(revision: 2, enabled: false)), nil])
    state.refresh!
    assert_nil state.fields_for('/pricing')
    sync([:none])
    assert_nil @store.read['snapshot']
    assert_equal 2, @store.read['highest_revision'], '204 keeps the replay floor'
    assert_equal :rejected, sync([:ok, envelope(snapshot(revision: 1)), nil]), 'an old revision is still refused after a 204'
  end

  def test_a_refused_key_stops_using_the_configuration
    sync([:ok, envelope(snapshot(revision: 3)), nil])
    sync([:drop, 'HTTP 401'])
    assert_nil @store.read['snapshot']
    assert_equal 3, @store.read['highest_revision']
  end

  def test_another_connection_never_uses_this_configuration
    sync([:ok, envelope, nil])
    assert state.fields_for('/pricing')

    WatchClient.configuration.api_key = 'lh_other_key'
    other = WatchClient::Seo.store
    refute_same @store, other
    assert_nil other.read
    assert_nil WatchClient::Seo.state.fields_for('/pricing')

    shared = WatchClient::Seo::FileStore.new(@store.path, binding: WatchClient::Seo.binding_digest)
    assert_nil shared.read, 'even the same file is ignored under another binding'
  end

  def test_failed_acknowledgements_are_retried_at_the_next_sync
    @acks = FakeTransport.new(:retry)
    sync([:ok, envelope, nil])
    refute_nil @sync.pending_ack
    sync([:not_modified])
    assert_nil @sync.pending_ack
    assert_equal 2, @acks.posts.size
  end

  def test_nothing_runs_when_seo_is_off_and_an_old_watch_is_quiet
    WatchClient.reset!
    configure_for(@hub)
    assert_nil WatchClient::Seo::Synchronizer.install!(WatchClient.configuration)
    assert_empty(Thread.list.select { |thread| thread.name == 'watch-seo-sync' })

    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_store_path: File.join(@dir, 'snap.json'))
    @sync = nil
    @store = WatchClient::Seo.store
    assert_equal :drop, sync([:drop, 'HTTP 404'])
    assert_nil @store.read
  end

  def test_a_forked_process_is_its_own_instance
    skip 'fork not supported' unless Process.respond_to?(:fork)

    sync([:ok, envelope, nil])
    parent_id = @sync.instance_id
    reader, writer = IO.pipe
    pid = fork do
      reader.close
      writer.write(@sync.instance_id)
      writer.close
      exit!(0)
    end
    writer.close
    child_id = reader.read
    Process.wait(pid)
    refute_equal parent_id, child_id
    assert_match(/\A[0-9a-f]{32}\z/, child_id)
  end

  def test_http_client_against_a_hub
    WatchClient.reset!
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN)
    @hub.respond_with(204)
    assert_equal [:none], WatchClient::Seo::Http.new(WatchClient.configuration).fetch(etag: '"1-x"')
    request = @hub.next_request
    assert_equal 'GET', request.method
    assert_equal '/api/v1/seo/configuration?environment=production', request.path
    assert_equal '"1-x"', request.headers['if-none-match']
    assert_equal 'Bearer lh_test_key', request.headers['authorization']

    @hub.respond_with(404)
    assert_equal :drop, WatchClient::Seo::Http.new(WatchClient.configuration).fetch.first

    insecure = WatchClient.configuration.dup
    insecure.url = 'http://watch.example.com'
    assert_equal :drop, WatchClient::Seo::Http.new(insecure).fetch.first
  end
end
