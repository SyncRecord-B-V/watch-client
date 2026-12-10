# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'securerandom'

module WatchClient
  module Seo
    # Where the last good configuration lives between requests and restarts. One record per binding (Watch
    # URL, API key, environment and website: Seo.binding_digest), so a changed connection never reuses
    # another one's configuration:
    #
    #   binding          the binding digest the record belongs to (checked again on every read)
    #   revision, checksum, snapshot
    #                    the active configuration; snapshot is nil after Watch said "nothing for you" (204) or
    #                    the key was refused (401)
    #   highest_revision the replay floor: never goes down, also not when the active configuration is cleared
    #   fetched_at       last successful sync (epoch seconds); max_stale: seconds a snapshot stays usable after it
    #
    # Every change happens under a lock (file lock, or a row lock with a retried first insert) and is
    # conditional, so an older concurrent answer never overwrites newer state.
    # FileStore suits one server; ActiveRecordStore (rails generate watch_client:seo) several.
    class FileStore
      attr_reader :path

      def initialize(path, binding:)
        @path = path.to_s
        @binding = binding
      end

      def read
        record = read_raw
        record && record['binding'] == @binding ? record : nil
      end

      # Replaces the active configuration when revision >= the floor. true when written.
      def replace(record)
        with_lock do
          current = read
          return false if current && record['revision'].to_i < current['highest_revision'].to_i

          floor = [record['revision'].to_i, current.to_h['highest_revision'].to_i].max
          write(record.merge('binding' => @binding, 'highest_revision' => floor))
          true
        end
      end

      # A sync without a new revision (304).
      def touch(fetched_at:)
        with_lock do
          current = read
          return false unless current

          write(current.merge('fetched_at' => fetched_at))
          true
        end
      end

      # Watch has nothing for this app (204) or refused the key (401): the active configuration goes, the
      # floor stays. Skipped when a newer revision than the one seen when the request started is stored.
      def clear_active(seen_revision:)
        with_lock do
          current = read
          return false unless current
          return false if current['revision'].to_i > seen_revision.to_i

          write(current.merge('snapshot' => nil, 'checksum' => nil))
          true
        end
      end

      def version_token
        File.mtime(@path).to_f
      rescue Errno::ENOENT
        nil
      end

      private

      def read_raw
        data = JSON.parse(File.read(@path))
        data.is_a?(Hash) ? data : nil
      rescue Errno::ENOENT, JSON::ParserError
        nil
      end

      def with_lock
        FileUtils.mkdir_p(File.dirname(@path))
        File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
          lock.flock(File::LOCK_EX)
          yield
        end
      end

      def write(record)
        temp = "#{@path}.#{Process.pid}.#{SecureRandom.hex(4)}.tmp"
        File.open(temp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write(JSON.generate(record))
          file.flush
          file.fsync
        end
        File.rename(temp, @path)
      ensure
        FileUtils.rm_f(temp) if temp && File.exist?(temp)
      end
    end

    # The same record in the host app's database (table watch_seo_snapshots, one row per binding), for apps
    # with several servers.
    class ActiveRecordStore
      def initialize(binding:)
        @binding = binding
      end

      def self.model
        @model ||= begin
          klass = Class.new(::ActiveRecord::Base) { self.table_name = 'watch_seo_snapshots' }
          WatchClient::Seo.const_set(:SnapshotRecord, klass) unless WatchClient::Seo.const_defined?(:SnapshotRecord, false)
          WatchClient::Seo::SnapshotRecord
        end
      end

      def read
        pooled do
          row = model.where(binding_digest: @binding).first
          row && to_record(row)
        end
      end

      def replace(record)
        locked_row(create: true) do |row|
          next false if row.persisted? && record['revision'].to_i < row.highest_revision.to_i

          row.assign_attributes(
            revision: record['revision'], checksum: record['checksum'], payload: JSON.generate(record['snapshot']),
            highest_revision: [record['revision'].to_i, row.highest_revision.to_i].max,
            fetched_at: Time.at(record['fetched_at'].to_f), max_stale_seconds: record['max_stale']
          )
          row.save!
          true
        end
      end

      def touch(fetched_at:)
        locked_row do |row|
          next false unless row

          row.update!(fetched_at: Time.at(fetched_at.to_f))
          true
        end
      end

      def clear_active(seen_revision:)
        locked_row do |row|
          next false if row.nil? || row.revision.to_i > seen_revision.to_i

          row.update!(payload: nil, checksum: nil)
          true
        end
      end

      def version_token
        pooled { model.where(binding_digest: @binding).pick(:updated_at)&.to_f }
      end

      private

      def model = self.class.model

      # Every call checks a connection out and back in: the sync thread lives forever, and on Rails 7.1 a thread
      # that queried keeps its connection until it dies (a request thread that holds one reuses it).
      def pooled(&) = model.connection_pool.with_connection(&)

      # Yields the row locked FOR UPDATE (or a new one with create: true, nil otherwise). Two processes creating
      # the first row at once: the loser retries and then finds and locks the row.
      def locked_row(create: false)
        attempts = 0
        pooled do
          model.transaction do
            row = model.lock.where(binding_digest: @binding).first
            row ||= model.new(binding_digest: @binding, revision: 0, highest_revision: 0, max_stale_seconds: 0) if create
            yield row
          end
        rescue ::ActiveRecord::RecordNotUnique
          attempts += 1
          retry if attempts < 3
          raise
        end
      end

      def to_record(row)
        snapshot = row.payload ? JSON.parse(row.payload) : nil
        { 'binding' => row.binding_digest, 'revision' => row.revision, 'checksum' => row.checksum, 'snapshot' => snapshot,
          'highest_revision' => row.highest_revision, 'fetched_at' => row.fetched_at&.to_f, 'max_stale' => row.max_stale_seconds }
      rescue JSON::ParserError
        nil
      end
    end
  end
end
