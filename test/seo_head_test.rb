# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

class SeoHeadTest < Minitest::Test
  include WatchTestHelpers
  include SeoSnapshots

  Head = WatchClient::Seo::Head

  def setup
    @hub = FakeHub.new
    @dir = Dir.mktmpdir
    configure_for(@hub, seo_enabled: true, seo_origin: ORIGIN, seo_store_path: File.join(@dir, 'snap.json'),
                        seo_deny_paths: ['/account'], seo_public_pages: ['/pricing', '/account', { path: '/pricing', locale: 'nl' }],
                        seo_public_families: ['/blog/'])
    store(snapshot(sitemap: true, pages: snapshot['pages'] + [
      { 'path' => '/account', 'locale' => '', 'fields' => { 'title' => { 'value' => 'Never', 'source' => 'manual' } } },
      { 'path' => '/pricing', 'locale' => 'nl', 'fields' => { 'title' => { 'value' => 'Prijzen', 'source' => 'manual' } } }
    ]))
  end

  def teardown
    WatchClient.reset!
    @hub&.stop
    FileUtils.rm_rf(@dir)
  end

  def store(snap, fetched_at: Time.now.to_f)
    WatchClient::Seo.store.replace('binding' => WatchClient::Seo.binding_digest, 'revision' => snap['revision'],
                                   'checksum' => WatchClient::Seo::SnapshotValidator.checksum(snap),
                                   'snapshot' => snap, 'fetched_at' => fetched_at, 'max_stale' => 3600)
    WatchClient::Seo.state.refresh!
  end

  def test_precedence_locked_native_then_managed_then_native
    values = Head.resolve(path: '/pricing', native: { title: 'Own title', og_title: 'Own social' }, lock: [:description])
    assert_equal 'Managed <title>', values[:title]
    assert_equal 'Managed "description"', values[:description], 'a lock without an own value keeps the managed one'
    assert_equal 'Own social', values[:og_title]

    locked = Head.resolve(path: '/pricing', native: { title: 'Own title' }, lock: [:title])
    assert_equal 'Own title', locked[:title]
    assert_equal 'Prijzen', Head.resolve(path: '/pricing', locale: 'nl')[:title]
    assert_equal 'Own', Head.resolve(path: '/other', native: { title: 'Own' })[:title]
  end

  def test_tags_are_escaped_single_and_json_ld_cannot_close_its_script
    html = Head.tags(path: '/pricing', native: { title: 'Own' }, robots: 'noindex, nofollow')
    assert_includes html, '<title>Managed &lt;title&gt;</title>'
    assert_includes html, '<meta name="description" content="Managed &quot;description&quot;">'
    assert_includes html, '<meta name="robots" content="noindex, nofollow">'
    assert_includes html, %(<link rel="canonical" href="#{ORIGIN}/pricing">)
    assert_equal 1, html.scan('<title>').size
    script = html[%r{<script type="application/ld\+json">(.*)</script>}m, 1]
    refute_includes script, '</script'
    refute_includes script, '<'
    assert_equal '</script><script>alert(1)</script>', JSON.parse(script)['name']
  end

  def test_deny_paths_kill_switch_and_expiry_use_the_apps_own_values
    assert_equal 'Own', Head.resolve(path: '/account', native: { title: 'Own' })[:title]

    WatchClient.configuration.seo_enabled = false
    assert_equal 'Own', Head.resolve(path: '/pricing', native: { title: 'Own' })[:title], 'local kill switch'
    WatchClient.configuration.seo_enabled = true

    store(snapshot(revision: 2), fetched_at: Time.now.to_f - 7200)
    assert_equal 'Own', Head.resolve(path: '/pricing', native: { title: 'Own' })[:title], 'expired configuration'
  end

  def test_only_locally_declared_pages_get_managed_values
    store(snapshot(revision: 5, pages: [
                     { 'path' => '/undeclared', 'locale' => '',
                       'fields' => { 'title' => { 'value' => 'Watch says', 'source' => 'manual' } } },
                     { 'path' => '/blog/post', 'locale' => '', 'fields' => { 'title' => { 'value' => 'Blog post', 'source' => 'manual' } } }
                   ]))
    assert_equal 'Own', Head.resolve(path: '/undeclared', native: { title: 'Own' })[:title], 'Watch alone never makes a page public'
    assert_equal 'Blog post', Head.resolve(path: '/blog/post')[:title], 'a declared family counts'
    assert_equal 'Own', Head.resolve(path: '/blogger', native: { title: 'Own' })[:title]
  end

  def test_sitemap_lists_published_declared_pages_only_when_switched_on_in_watch
    assert_equal ["#{ORIGIN}/mine", "#{ORIGIN}/pricing"], WatchClient::Seo::Sitemap.merge(["#{ORIGIN}/mine"]),
                 'the denied /account is never listed'
    status, headers, body = WatchClient::Seo::Sitemap::App.new.call({})
    assert_equal 200, status
    assert_equal 'application/xml', headers['content-type']
    assert_includes body.join, "<loc>#{ORIGIN}/pricing</loc>"

    store(snapshot(revision: 3, sitemap: false))
    assert_empty WatchClient::Seo::Sitemap.urls
    assert_equal 404, WatchClient::Seo::Sitemap::App.new.call({}).first
  end

  def test_rendering_never_contacts_watch
    @hub.respond_with(500)
    Head.tags(path: '/pricing')
    assert_nil @hub.next_request(timeout: 0.2)
  end
end
