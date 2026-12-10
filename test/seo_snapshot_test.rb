# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

class SeoSnapshotTest < Minitest::Test
  include SeoSnapshots

  V = WatchClient::Seo::SnapshotValidator

  def validate(body, floor: nil, environment: 'production', origin: ORIGIN)
    V.validate(body, environment: environment, origin: origin, floor: floor)
  end

  def test_accepts_a_good_snapshot_and_caps_staleness
    result = validate(envelope(max_stale: 99 * 24 * 3600))
    assert result.ok
    assert_equal 1, result.revision
    assert_equal 14 * 24 * 3600, result.max_stale
  end

  def test_canonical_json_matches_watch_also_for_false_and_key_order
    a = { 'b' => false, 'a' => { 'z' => nil, 'y' => [1, { 'd' => true, 'c' => 'x' }] } }
    b = { a: { y: [1, { c: 'x', d: true }], z: nil }, b: false }
    assert_equal '{"a":{"y":[1,{"c":"x","d":true}],"z":null},"b":false}', V.canonical_json(a)
    assert_equal V.canonical_json(a), V.canonical_json(b)
  end

  def test_refuses_tampering_binding_replay_and_unknown_schema
    assert_equal 'checksum_mismatch', validate(envelope(checksum: '0' * 64)).error_code
    tampered = envelope
    tampered['snapshot']['pages'][0]['fields']['title']['value'] = 'Evil'
    assert_equal 'checksum_mismatch', validate(tampered).error_code
    assert_equal 'binding_mismatch', validate(envelope(snapshot(environment: 'staging'))).error_code
    assert_equal 'binding_mismatch', validate(envelope, origin: 'https://other.example.com').error_code
    assert_equal 'replayed', validate(envelope(snapshot(revision: 3)), floor: 4).error_code
    assert validate(envelope(snapshot(revision: 4)), floor: 4).ok, 'the same revision again is fine'
    future = snapshot.merge('schema_version' => 2)
    assert_equal 'schema_unsupported', validate(envelope(future)).error_code
    mismatch = envelope
    mismatch['revision'] = 2
    assert_equal 'invalid_snapshot', validate(mismatch).error_code
  end

  def test_refuses_unbounded_or_foreign_values
    bad_pages = [
      [{ 'path' => 'no-slash', 'locale' => '', 'fields' => {} }],
      [{ 'path' => '//evil.example/x', 'locale' => '', 'fields' => {} }],
      [{ 'path' => '/x', 'locale' => '', 'fields' => { 'keywords' => { 'value' => 'a', 'source' => 'generated' } } }],
      [{ 'path' => '/x', 'locale' => '', 'fields' => { 'title' => { 'value' => 'x' * 301, 'source' => 'generated' } } }],
      [{ 'path' => '/x', 'locale' => '', 'fields' => { 'title' => { 'value' => 'x', 'source' => 'ai' } } }],
      [{ 'path' => '/x', 'locale' => '',
         'fields' => { 'canonical_url' => { 'value' => 'https://evil.example/x', 'source' => 'manual' } } }],
      [{ 'path' => '/x', 'locale' => '', 'fields' => { 'structured_data' => { 'value' => { 'a' => 'x' * 9000 }, 'source' => 'manual' } } }]
    ]
    bad_pages.each do |pages|
      assert_equal 'invalid_snapshot', validate(envelope(snapshot(pages: pages))).error_code, pages.inspect
    end
    disabled_with_pages = snapshot(enabled: false).merge('pages' => snapshot['pages'])
    assert_equal 'invalid_snapshot', validate(envelope(disabled_with_pages)).error_code
  end
end
