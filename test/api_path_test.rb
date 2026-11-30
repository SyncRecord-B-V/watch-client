# frozen_string_literal: true

require 'test_helper'

class ApiPathTest < Minitest::Test
  def test_drops_query_strings_and_ids
    assert_equal '/services/data/v59.0/sobjects/Contact/:id',
                 WatchClient::ApiPath.normalize('/services/data/v59.0/sobjects/Contact/0035g00000AbCdEAAZ?x=1')
    assert_equal '/v1/customers/:id/invoices/:id',
                 WatchClient::ApiPath.normalize('/v1/customers/123/invoices/9f1c2b3a-1111-4222-8333-444455556666')
    assert_equal '/users/:id/orders', WatchClient::ApiPath.normalize('/users/jane@example.com//orders/')
    assert_equal '/', WatchClient::ApiPath.normalize('')
  end

  def test_keeps_words_and_versions
    assert_equal '/api/v2/oauth2/sha256/items', WatchClient::ApiPath.normalize('/api/v2/oauth2/sha256/items')
  end
end
