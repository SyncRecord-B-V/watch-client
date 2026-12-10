# frozen_string_literal: true

require 'test_helper'
require_relative 'seo_test_support'

class SeoStoreTest < Minitest::Test
  include SeoSnapshots

  BINDING = 'a' * 64

  def setup
    @dir = Dir.mktmpdir
    @store = WatchClient::Seo::FileStore.new(File.join(@dir, 'nested', 'production.json'), binding: BINDING)
  end

  def teardown
    FileUtils.rm_rf(@dir)
  end

  def record(revision)
    { 'revision' => revision, 'checksum' => 'c' * 64, 'snapshot' => snapshot(revision: revision), 'fetched_at' => 1.0, 'max_stale' => 60 }
  end

  def test_atomic_replace_with_a_floor_that_never_goes_down
    assert_nil @store.read
    assert @store.replace(record(2))
    assert_equal 2, @store.read['highest_revision']
    refute @store.replace(record(1)), 'an older revision is refused'
    assert_equal 2, @store.read['revision']
    assert @store.replace(record(3))
    assert @store.touch(fetched_at: 99.0)
    assert_in_delta 99.0, @store.read['fetched_at']
    assert_equal 3, @store.read['revision']
    assert_equal 0o600, File.stat(@store.path).mode & 0o777
    assert_empty Dir.glob(File.join(@dir, 'nested', '*.tmp'))
  end

  def test_clearing_keeps_the_floor_and_never_undoes_a_newer_revision
    @store.replace(record(5))
    refute @store.clear_active(seen_revision: 4), 'an answer older than the stored revision clears nothing'
    assert_equal snapshot(revision: 5), @store.read['snapshot']

    assert @store.clear_active(seen_revision: 5)
    cleared = @store.read
    assert_nil cleared['snapshot']
    assert_equal 5, cleared['highest_revision']
    refute @store.replace(record(4)), 'the replay floor survives clearing'
    assert @store.replace(record(6))
  end

  def test_a_record_of_another_binding_is_never_read
    @store.replace(record(1))
    other = WatchClient::Seo::FileStore.new(@store.path, binding: 'b' * 64)
    assert_nil other.read
    refute other.touch(fetched_at: 5.0)
  end

  def test_a_broken_file_reads_as_nothing
    @store.replace(record(1))
    File.write(@store.path, '{broken')
    assert_nil @store.read
  end

  def test_two_processes_share_one_store
    skip 'fork not supported' unless Process.respond_to?(:fork)

    readers = Array.new(2) do |index|
      reader, writer = IO.pipe
      pid = fork do
        reader.close
        store = WatchClient::Seo::FileStore.new(@store.path, binding: BINDING)
        store.replace(record(10 + index))
        store.clear_active(seen_revision: 9) # an older answer arriving late: must not clear
        writer.write(store.read['highest_revision'].to_s)
        writer.close
        exit!(0)
      end
      writer.close
      [pid, reader]
    end
    readers.each do |pid, reader|
      Process.wait(pid)
      reader.close
    end
    assert_equal 11, @store.read['highest_revision'], 'the floor is the highest revision of any process'
    refute_nil @store.read['snapshot']
  end
end
