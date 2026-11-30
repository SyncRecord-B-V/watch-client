# frozen_string_literal: true

require 'time'
require 'watch_client/histogram'
require 'watch_client/api_quota'
require 'watch_client/api_path'
require 'watch_client/process_stats'
require 'watch_client/job_queues'

module WatchClient
  # Performance numbers, added up per minute and sent once a minute to
  # POST /api/v1/metrics by a background thread (one per process, started by the
  # first request or outgoing call in that process):
  #   requests: per controller action: count, 5xx errors, total / slowest time,
  #             time in the database, views and outgoing HTTP, response-time histogram
  #   http:     per outside host the app calls: count, 5xx / 4xx, failures (timeouts,
  #             connection errors), total / slowest time, histogram, answers 429 (rate limited)
  #             and the API's quota from its headers (ApiQuota: latest limit / remaining / reset)
  #   jobs:     per job class: runs, failures, total / slowest time, histogram, time waited in the queue,
  #             time in SQL (and number of queries) and in outgoing HTTP calls (JobTimer)
  #   job_http: outgoing calls per job class and host: count, failures, 429s, total time (which job uses an API)
  #   http_paths: outgoing calls per host, method and path (ApiPath: IDs as ":id", no query string):
  #             count, 5xx / 4xx, failures, 429s, total / slowest time, histogram
  #   queues:   queue sizes and oldest job's wait, failed / retrying / dead / scheduled (job backend)
  #   process:  memory, garbage collection, threads, Puma busy threads and backlog
  class Metrics
    MAX_ENDPOINTS = 300
    MAX_HOSTS = 100
    MAX_JOB_CLASSES = 200
    MAX_JOB_HOSTS = 500
    MAX_HTTP_PATHS = 500
    MIN_INTERVAL = 15

    class << self
      attr_reader :instance

      def install!(config = WatchClient.configuration)
        @instance ||= new(config) if config.performance_monitoring
      end

      def uninstall!
        @instance&.stop
        @instance = nil
      end

      # Called from the request subscriber and the Net::HTTP hook; cheap when off.
      def record_request(**fields)
        @instance&.record_request(**fields)
      end

      def record_http(**fields)
        @instance&.record_http(**fields)
      end

      def record_job(**fields)
        @instance&.record_job(**fields)
      end
    end

    def initialize(config, transport: nil)
      @config = config
      @transport = transport
      @mutex = Mutex.new
      @requests = {}
      @http = {}
      @jobs = {}
      @job_http = {}
      @http_paths = {}
      @process = ProcessStats.new
      @thread = nil
      @pid = nil
    end

    def record_request(endpoint:, duration_ms:, status: nil, db_ms: nil, view_ms: nil, http_ms: nil)
      discard_inherited!
      return if endpoint.to_s.empty?

      @mutex.synchronize do
        row = @requests[endpoint] ||= begin
          return if @requests.size >= MAX_ENDPOINTS

          new_row.merge('db_ms' => 0.0, 'view_ms' => 0.0, 'http_ms' => 0.0)
        end
        add(row, duration_ms)
        row['errors'] += 1 if status.to_i >= 500
        row['db_ms'] += db_ms.to_f
        row['view_ms'] += view_ms.to_f
        row['http_ms'] += http_ms.to_f
      end
      ensure_running
    rescue StandardError
      nil
    end

    # failure: "timeout" or "connection" when the call raised instead of answering.
    # quotas: ApiQuota.parse of the answer's headers (the latest one per name is kept).
    # method / path: the call's HTTP method and URL path (counted per host and path when given).
    def record_http(host:, duration_ms:, status: nil, failure: nil, quotas: nil, method: nil, path: nil)
      discard_inherited!
      return if host.to_s.empty?

      @mutex.synchronize do
        row = @http[host] ||= begin
          return if @http.size >= MAX_HOSTS

          new_row.merge('client_errors' => 0, 'timeouts' => 0, 'failures' => 0, 'rate_limited' => 0, 'quotas' => {})
        end
        add(row, duration_ms)
        code = status.to_i
        row['errors'] += 1 if code >= 500 || failure
        row['client_errors'] += 1 if code.between?(400, 499)
        row['rate_limited'] += 1 if code == 429
        row['failures'] += 1 if failure
        row['timeouts'] += 1 if failure == 'timeout'
        Array(quotas).each { |quota| row['quotas'][quota['name']] = quota }
        record_job_http(host, duration_ms, code, failure)
        record_http_path(host, method, path, duration_ms, code, failure) if path
      end
      ensure_running
    rescue StandardError
      nil
    end

    # wait_ms: time between enqueue (or the scheduled time) and the start of the run.
    # db_ms / queries / http_ms: where the run's time went (JobTimer).
    def record_job(job_class:, duration_ms:, queue: nil, failed: false, wait_ms: nil, db_ms: nil, queries: nil, http_ms: nil)
      discard_inherited!
      return if job_class.to_s.empty?

      @mutex.synchronize do
        row = @jobs[job_class] ||= begin
          return if @jobs.size >= MAX_JOB_CLASSES

          new_row.merge('queue' => queue.to_s, 'wait_ms' => 0.0, 'wait_max_ms' => 0.0, 'db_ms' => 0.0, 'http_ms' => 0.0, 'queries' => 0)
        end
        add(row, duration_ms)
        row['errors'] += 1 if failed
        row['db_ms'] += db_ms.to_f
        row['http_ms'] += http_ms.to_f
        row['queries'] += queries.to_i
        if wait_ms
          wait = [wait_ms.to_f, 0].max
          row['wait_ms'] += wait
          row['wait_max_ms'] = wait if wait > row['wait_max_ms']
        end
      end
      ensure_running
    rescue StandardError
      nil
    end

    # The minute's numbers, emptying the buffers. Public for tests.
    def build_payload(now: Time.now)
      requests, http, jobs, job_http, http_paths = @mutex.synchronize do
        taken = [@requests, @http, @jobs, @job_http, @http_paths]
        @requests = {}
        @http = {}
        @jobs = {}
        @job_http = {}
        @http_paths = {}
        taken
      end
      {
        'sampled_at' => now.utc.iso8601, 'host' => @config.host.to_s, 'pid' => Process.pid,
        'environment' => @config.environment.to_s, 'version' => @config.app_version,
        'requests' => requests.map { |name, row| finish(row).merge('endpoint' => name) },
        'http' => http.map { |name, row| finish(row).merge('host' => name, 'quotas' => row['quotas'].values) },
        'jobs' => jobs.map { |name, row| finish(row).merge('job_class' => name) },
        'job_http' => job_http.map { |(job_class, host), row| finish(row).merge('job_class' => job_class, 'host' => host) },
        'http_paths' => http_paths.map do |(host, method, path), row|
          finish(row).merge('host' => host, 'method' => method, 'path' => path)
        end,
        'queues' => (@config.job_queue_monitoring ? JobQueues.sample : nil),
        'process' => (@config.process_monitoring ? @process.sample : nil)
      }.compact
    end

    def send_once(now: Time.now)
      payload = build_payload(now: now)
      return true if %w[requests http jobs job_http http_paths].all? do |key|
        payload[key].empty?
      end && !payload['process'] && !payload['queues']

      result = transport.post(payload)
      result = transport.post(payload) if result.retry?
      WatchClient.diagnose("metrics not sent: #{result.error || "HTTP #{result.code}"}") unless result.ok?
      result.ok?
    rescue StandardError => e
      WatchClient.diagnose("metrics failed: #{e.class}: #{e.message}")
      false
    end

    def ensure_running
      return if @pid == Process.pid && @thread&.alive?

      @mutex.synchronize do
        return if @pid == Process.pid && @thread&.alive?

        @pid = Process.pid
        @thread = Thread.new { run }
        @thread.name = 'watch-metrics' if @thread.respond_to?(:name=)
      end
    end

    # Sends what is buffered now (e.g. a short script about to exit), waiting at most `timeout`
    # seconds. One delivery thread at a time: while an earlier flush is still sending (a slow
    # Watch), this waits for that one instead of starting another. Returns true when there was
    # nothing to send or it was accepted.
    #
    # Numbers recorded while a delivery was running are sent right after it, within the same
    # timeout: a successful flush leaves nothing buffered.
    def flush(timeout: @config.shutdown_timeout)
      deadline = monotonic + timeout.to_f
      loop do
        sender = current_sender
        remaining = deadline - monotonic
        return false unless remaining.positive? && sender.join(remaining)

        result = sender.value
        @mutex.synchronize { @sender = nil if @sender.equal?(sender) }
        return result unless result && pending?
      end
    rescue StandardError
      false
    end

    # Anything recorded but not sent yet.
    def pending?
      @mutex.synchronize { [@requests, @http, @jobs, @job_http, @http_paths].any? { |rows| !rows.empty? } }
    end

    # Stops the worker, sends what is left within `timeout`, and stops a delivery that is still
    # running after that: nothing of ours keeps running after shutdown.
    def shutdown(timeout: @config.shutdown_timeout)
      discard_inherited!
      stop
      result = flush(timeout: timeout)
      sender = @mutex.synchronize { @sender }
      if sender&.alive?
        sender.kill
        sender.join(1)
      end
      @mutex.synchronize { @sender = nil }
      result
    end

    def sending?
      @sender&.alive? || false
    end

    def running?
      @thread&.alive? || false
    end

    # A forked child starts with the parent's numbers: they are the parent's to send. Dropped before
    # the child records its first number (and at shutdown).
    def discard_inherited!
      return unless @pid && @pid != Process.pid

      @mutex.synchronize do
        next unless @pid && @pid != Process.pid

        @requests = {}
        @http = {}
        @jobs = {}
        @job_http = {}
        @http_paths = {}
        @thread = nil
        @sender = nil
      end
    end

    def stop
      @thread&.kill
      @thread&.join(1)
      @thread = nil
    end

    private

    # Called with the mutex held, for a call made while a job runs (its class is in the log context).
    def record_job_http(host, duration_ms, code, failure)
      job_class = Context.current[:job_class]
      return if job_class.nil? || job_class.to_s.empty?

      row = @job_http[[job_class.to_s, host]] ||= begin
        return if @job_http.size >= MAX_JOB_HOSTS

        { 'count' => 0, 'errors' => 0, 'rate_limited' => 0, 'total_ms' => 0.0 }
      end
      row['count'] += 1
      row['errors'] += 1 if code >= 500 || failure
      row['rate_limited'] += 1 if code == 429
      row['total_ms'] += duration_ms.to_f
    end

    # Called with the mutex held. Paths over MAX_HTTP_PATHS are counted under their host only.
    def record_http_path(host, method, path, duration_ms, code, failure)
      key = [host, method.to_s.upcase, ApiPath.normalize(path)]
      row = @http_paths[key] ||= begin
        return if @http_paths.size >= MAX_HTTP_PATHS

        new_row.merge('client_errors' => 0, 'failures' => 0, 'timeouts' => 0, 'rate_limited' => 0)
      end
      add(row, duration_ms)
      row['errors'] += 1 if code >= 500 || failure
      row['client_errors'] += 1 if code.between?(400, 499)
      row['rate_limited'] += 1 if code == 429
      row['failures'] += 1 if failure
      row['timeouts'] += 1 if failure == 'timeout'
    end

    def new_row
      { 'count' => 0, 'errors' => 0, 'total_ms' => 0.0, 'max_ms' => 0.0, 'buckets' => Histogram.empty }
    end

    def add(row, duration_ms)
      ms = duration_ms.to_f
      row['count'] += 1
      row['total_ms'] += ms
      row['max_ms'] = ms if ms > row['max_ms']
      row['buckets'][Histogram.index(ms)] += 1
    end

    def finish(row)
      row.transform_values { |value| value.is_a?(Float) ? value.round(1) : value }
    end

    def interval
      [@config.database_interval.to_i, MIN_INTERVAL].max
    end

    # The running delivery, or a new one (one at a time).
    def current_sender
      @mutex.synchronize do
        @sender = nil unless @sender&.alive?
        @sender ||= Thread.new { send_once }.tap do |thread|
          thread.report_on_exception = false
          thread.name = 'watch-metrics-flush' if thread.respond_to?(:name=)
        end
      end
    end

    def monotonic
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def run
      loop do
        sleep(interval)
        send_once
      end
    rescue StandardError => e
      WatchClient.diagnose("metrics thread stopped: #{e.class}: #{e.message}")
    end

    def transport
      @transport ||= Transport.new(@config, **Transport::METRICS)
    end
  end
end
