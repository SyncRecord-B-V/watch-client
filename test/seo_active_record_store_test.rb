# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

# The shared store for apps with several servers. Needs Active Record and a PostgreSQL test database:
#   WATCH_CLIENT_SEO_PG=postgres:///watch_client_seo_test ruby -Ilib -Itest test/seo_active_record_store_test.rb
# Skipped otherwise (Active Record is not a dependency of the gem).
begin
  require 'active_record'
rescue LoadError
  nil
end

class SeoActiveRecordStoreTest < Minitest::Test
  include SeoSnapshots

  def setup
    skip 'set WATCH_CLIENT_SEO_PG to run' unless defined?(ActiveRecord::Base) && ENV['WATCH_CLIENT_SEO_PG']

    ActiveRecord::Base.establish_connection(ENV.fetch('WATCH_CLIENT_SEO_PG'))
    ActiveRecord::Migration.verbose = false
    migration = generated_migration
    ActiveRecord::Base.connection.drop_table(:watch_seo_snapshots, if_exists: true)
    eval(migration, binding, 'create_watch_seo_snapshots.rb') # rubocop:disable Security/Eval
    CreateWatchSeoSnapshots.new.migrate(:up)
    @store = WatchClient::Seo::ActiveRecordStore.new(binding: 'a' * 64)
  end

  # The migration exactly as `rails generate watch_client:seo` writes it.
  def generated_migration
    require 'rails/generators'
    require 'generators/watch_client/seo/seo_generator'
    Dir.mktmpdir do |dir|
      capture_io { Rails::Generators.invoke('watch_client:seo', [], destination_root: dir) }
      file = Dir[File.join(dir, 'db/migrate/*_create_watch_seo_snapshots.rb')].first
      File.read(file)
    end
  end

  def test_the_generator_writes_a_migration_for_this_rails_version
    source = generated_migration
    assert_includes source, "ActiveRecord::Migration[#{ActiveRecord::VERSION::MAJOR}.#{ActiveRecord::VERSION::MINOR}]"
    assert_includes source, 't.text :payload, limit: 16_777_215'
  end

  def teardown
    return unless defined?(ActiveRecord::Base) && ENV['WATCH_CLIENT_SEO_PG']

    ActiveRecord::Base.connection.drop_table(:watch_seo_snapshots,
                                             if_exists: true)
  end

  def record(revision)
    { 'revision' => revision, 'checksum' => 'c' * 64, 'snapshot' => snapshot(revision: revision), 'fetched_at' => 1000.0,
      'max_stale' => 60 }
  end

  def test_replace_touch_floor_clear_and_isolation_per_binding
    assert_nil @store.read
    assert @store.replace(record(2))
    refute @store.replace(record(1))
    assert_equal 2, @store.read['revision']
    assert_equal snapshot(revision: 2), @store.read['snapshot']
    assert @store.touch(fetched_at: 2000.0)
    assert_in_delta 2000.0, @store.read['fetched_at'], 0.001
    assert_nil WatchClient::Seo::ActiveRecordStore.new(binding: 'b' * 64).read

    refute @store.clear_active(seen_revision: 1), 'an older answer clears nothing'
    assert @store.clear_active(seen_revision: 2)
    assert_nil @store.read['snapshot']
    assert_equal 2, @store.read['highest_revision']
    refute @store.replace(record(1)), 'the floor survives clearing'
  end

  def test_concurrent_writers_never_lower_the_floor
    threads = (1..8).map do |revision|
      Thread.new { ActiveRecord::Base.connection_pool.with_connection { @store.replace(record(revision)) } }
    end
    threads.each(&:join)
    assert_equal 8, @store.read['highest_revision']
    assert_equal 8, @store.read['revision']
  end

  def test_late_clears_never_remove_a_newer_revision
    @store.replace(record(1))
    threads = (2..6).flat_map do |revision|
      [Thread.new { ActiveRecord::Base.connection_pool.with_connection { @store.replace(record(revision)) } },
       Thread.new { ActiveRecord::Base.connection_pool.with_connection { @store.clear_active(seen_revision: 1) } }]
    end
    threads.each(&:join)
    current = @store.read
    assert_equal 6, current['highest_revision']
    assert_equal 6, current['revision']
    refute_nil current['snapshot'], 'a clear that saw revision 1 never removes revision 6'
  end
end
