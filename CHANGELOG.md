# Changelog

## 0.10.0 (unreleased)

- Autonomous SEO (opt-in, `WATCH_SEO=true`): reports declared public pages and route families
  (`seo_public_pages`, `seo_public_families`; `POST /api/v1/seo/public_pages`), pulls the published configuration
  (`GET /api/v1/seo/configuration` with ETag, every ~5 minutes in a background thread, restarted after fork),
  validates it (schema, checksum, environment and website binding, replay floor, bounded values), stores it
  atomically (file store by default; `:active_record` with `rails generate watch_client:seo` for several servers)
  and acknowledges it per process. New `watch_seo_tags` view helper (own locked values, then published values,
  then own values; escaped; safe JSON-LD; never changes robots), `seo_deny_paths`, a 14-day maximum staleness,
  and an opt-in sitemap adapter (`WatchClient::Seo::Sitemap`). Nothing changes on pages without the helper.
  Managed values and sitemap entries only for pages declared in `seo_public_pages`/`seo_public_families`; the stored
  configuration is bound to Watch's URL, the key, the environment and the website; 204 and 401 stop using it while
  the replay floor stays. Servers the gem doesn't recognise at boot (Unicorn, Passenger, Falcon) start SEO at their
  first request. The Active Record store returns its database connection after every call, and its table holds
  snapshots up to 16 MB (MEDIUMTEXT on MySQL). `watch_seo_tags` without a request (a layout shared with mailers)
  renders the app's own values. An unknown `seo_store` name is a configuration problem. A 404 from Watch stays
  quiet; other refusals are reported once.

- Autonomous SEO foundation (opt-in, off by default): with `WATCH_SEO=true` and `WATCH_SEO_ORIGIN` (the app's public
  https website), the gem reports its SEO capabilities to Watch (`POST /api/v1/seo/capabilities`, a little after
  boot and then every 24 hours, retried a few times; a 404 from a Watch without SEO is quiet) and answers Watch's
  website check at `<browser_path>/seo-proof/<nonce>` with an HMAC proof derived from the API key
  (`WatchClient::Seo::OriginProof`, mounted only when SEO is on). It signs its configured origin, never the request's
  Host. No pages, metadata, sitemap or robots rules change. `WATCH_SEO=false` is the local kill switch. Protocol:
  Watch's `docs/SEO_PLUGIN_PROTOCOL.md`.
- Outside API calls per URL: every outgoing Net::HTTP call is also counted per host, method and path (`http_paths`),
  listed on the host's page in Watch (Performance > Outside APIs > host). Only the path is sent, without query string
  and with ID-like segments (numbers, UUIDs, Salesforce IDs, e-mail addresses) as `:id`; at most 500 paths per minute.
- Database monitoring and Solid Queue counts no longer print their SQL (`BEGIN`, `SET LOCAL statement_timeout`,
  `pg_stat_activity`, `pg_stat_statements`, ...) in the app's log or `rails console`: `ActiveRecord::Base.logger` is
  quieted for the sampling thread only, so the app's own queries are logged as before.
- Browser relay (on by default with `WATCH_BROWSER_KEY` and `WATCH_API_KEY`): `watch_tag` loads watch.js from the app's
  own website (`/watch/watch.js`, bundled with the gem), and its reports go to `/watch/browser_errors` and
  `/watch/browser_vitals` there. `WatchClient::BrowserRelay` (first in the middleware stack, after
  `OuterMiddleware`) checks them (same website, browser key, size, per-visitor and total limits per minute), answers
  at once and sends them to Watch's `/api/v1/browser_reports` with the server key, at most once a minute in batches of
  200 reports or 1 MB. Browser errors and page speed keep working where Watch's domain is blocked, and the page never
  waits for Watch. `WATCH_BROWSER_RELAY=false` loads watch.js from Watch as before; `WATCH_BROWSER_PATH` moves it.
- Expanded error capture in Watch:
  - a crash that ends the process (an initializer that can't reach Redis, a Sidekiq process that can't connect at
    start, `rails runner`): reported from one early `at_exit` hook, which also sends what is still queued;
  - errors from middleware in front of Rails' error handling: `WatchClient::OuterMiddleware` runs first in the stack;
  - failing rake tasks (cron `rake ...` jobs, `db:migrate`), sent right away.
  Each exception is still reported once.
- Outside Rails: `WatchClient.start!` installs what the Railtie does in a Rails app (outgoing HTTP timing and quotas,
  per-minute metrics, Sidekiq context and error handler, the gem list, flush at exit); `WatchClient::RackMiddleware`
  is now loaded without Rails too, and after `start!` it reports errors that escape the Rack app.
  `WatchClient.flush` and `WatchClient.shutdown` (also at exit) now send the buffered metrics too, within the given
  timeout, and `shutdown` stops the metrics thread, so a short script's last minute isn't lost. One delivery thread at
  a time: a flush that times out against a slow Watch is reused by the next flush, and `shutdown` stops it.
- Failed jobs: the error includes the job (class, id, queue, attempt). Its arguments only on opt-in, per job
  (`def self.watch_arguments(args)` picks what to send) or for all jobs (`config.send_job_arguments = true`,
  `WATCH_SEND_JOB_ARGUMENTS=true`): records as `Invoice#42`, hashes filtered, emails masked, strings cut before
  copying, at most 200 values / about 4 KB with cycle detection, and nothing at all while Watch is off.
  A hash key over 100 bytes is never cut (the filter could miss it): it is left out with its value (`[LONG KEY]`).
  Native Sidekiq jobs (not ActiveJob) send arguments only with `send_job_arguments`.
- Jobs: each run's time in SQL (and number of queries) and in outgoing HTTP calls is sent with the job numbers
  (Watch shows "where the time goes" per job class), and outgoing calls are also counted per job class and host
  (which job uses an API's quota).
- Outside API quotas: every outgoing call's rate-limit headers are read (nothing else from the answer) and sent with
  the per-host numbers: limit, remaining and reset per quota (`RateLimit-*`, `X-RateLimit-*`, Salesforce
  `Sforce-Limit-Info`, Shopify, HubSpot, Exact Online per minute and per day), plus a count of 429 answers. Watch shows
  them under Performance > Outside APIs and alerts when a quota runs low. No code needed in the app.
  Quota headers over 256 bytes are ignored before any parsing, numbers are bounded and the free-form `RateLimit`
  header is read field by field (at most 8), so a hostile API can't slow the app down through these headers.
- Fix: an error reported through `Rails.error` inside a job was shown "in" the last nested job instead (e.g.
  `in SolidCable::TrimJob` after a broadcast): Rails doesn't restore its job context after a nested `perform_now`.
  The job running at the time (watch_client's own context) now wins.
- **Renamed to `watch_client`** (repository: github.com/SyncRecord-B-V/watch-client), a clean break with no old names
  kept. Watch is its own product (powered by SyncRecord):
  - gem `watch_client`, `require "watch_client"`, module `WatchClient`
  - environment variables `WATCH_*` (`WATCH_URL`, `WATCH_API_KEY`, `WATCH_BROWSER_KEY`, …)
  - view helper `watch_tag` (loads `watch.js`), rake tasks `watch:*`, generator `watch_client:install`,
    initializer `config/initializers/watch_client.rb`
  - removed: `syncrecord_watch` / `SyncRecordWatch`, `SYNCRECORD_WATCH_*`, `syncrecord_watch_tag`, and the older
    `loghub_client` / `LoghubClient`, `LOGHUB_*`, `loghub_browser_tag`, `loghub:*` names. See "Upgrading" in the README.
- Security (review, 13 October 2026):
  - Structured logs: fields are filtered before the fallback message text is built from them, so
    `logger.info(password: "x")` no longer shows the value in the message.
  - `with_context` fields go through the filter list too (an `api_key` in the context is masked).
  - One SQL-aware sanitizer for breadcrumbs, slow, top and longest-running queries: handles `E'...'` backslash
    escapes, `''`, dollar quotes, nested and line comments (removed), `$1` bind params and cut-off values.
    Breadcrumb SQL now shows `?` instead of `$1`.
  - Error reports: the request URL, referrer, `Referer` header, `QUERY_STRING`, `REQUEST_URI` and
    `ORIGINAL_FULLPATH` have secret or personal query values masked (filter list plus token, key, auth, code,
    email, name, phone, address, postcode, IBAN, birth date) and the `#fragment` removed.
  - Filtering supports every Rails `filter_parameters` rule: in Rails it uses `ActiveSupport::ParameterFilter`
    (procs, dotted rules like `"account.credential"`, regexps); without Rails the same rules are applied. Hashes
    inside nested arrays are filtered at every level. A rule that raises hides all values.
  - HTTPS required: an `http://` `WATCH_URL` or ping URL is refused (one warning, nothing sent) unless the host is
    local (`localhost`, `127.0.0.1`, `::1`, `*.localhost`, `*.test`) or `WATCH_ALLOW_HTTP=true` is set.
- Security (second review):
  - Warning breadcrumbs use the filtered log text (`logger.warn(password: "x")` no longer keeps the value, also
    with `send_logs = false`), and breadcrumb metadata goes through the filter list.
  - SQL is sanitized per database: MySQL / MariaDB / Trilogy connections treat `"..."` as values, `` `...` `` as
    identifiers and `#` as a comment. A string whose end depends on backslash settings (`'O\'...'`) is dropped
    with everything after it, in every dialect.
  - Request summary lines pass their path through Watch's URL filter (filter list, procs, personal values).
  - URL query parameters go through the full filter (procs, and `account[credential]` matches the dotted rule
    `account.credential`).
  - Memory: one log line is capped at 64 KB (large fields become `[TRUNCATED: n bytes]`), and each buffer at
    `max_queue_bytes` (16 MB) on top of `max_queue`.
- Security (third and fourth review):
  - Never raises into the app on hostile data: every conversion of app data (`json_safe`) is bounded (20 levels,
    deeper becomes `"[TOO DEEP]"`), detects cycles (`"[CIRCULAR]"`) and turns `NaN` / `Infinity` into text.
    The fallback filter stops at 32 levels.
  - An entry JSON can't encode (e.g. a `before_send` / `before_notify` callback added circular data) is dropped
    and counted as `dropped_unencodable`; the queue and its byte count are untouched.
  - URL query strings are parsed like Rack (nesting, `ids[]` arrays, a repeated name keeps its last value) and
    filtered as one params hash, so procs that look at other parameters (`->(key, value, params)`) work in URLs.
    Every occurrence of a masked parameter is masked. Names Rack would read differently (`a[][b]`, `a=1&a[b]=2`)
    mask every value. A query over 4 KB, 100 parameters or 8 levels of nesting is left out entirely.
  - Core columns (`user_id`, `request_id`, `host`...) are capped at 255 characters, so a log line always fits 64 KB.

## 0.9.0

- Renamed from loghub_client to syncrecord_watch (superseded by 0.10.0).
- Privacy (security review, 8 October 2026):
  - Rails' default filter list (passwords, emails, tokens, keys, OTP, card codes, plus IBAN) is always masked, also
    when the app has no `filter_parameters` of its own.
  - Headers that repeat the visitor's IP (`X-Forwarded-For`, `X-Real-IP`, `CF-Connecting-IP`, `True-Client-IP`,
    `Forwarded`) and the CSRF token are no longer sent; the IP is sent once, as `remote_ip`.
  - SQL: tagged dollar quotes (`$body$...$body$`) are replaced too, and a query cut off in the middle of a value
    (pg_stat_activity stops at 1 KB) is cut before that value.
  - watch.js 1.2.1: click breadcrumbs only name buttons and links, never what was typed or picked in a field;
    `data-watch-mask` hides an element's text; query values that look personal (email, name, phone, address,
    postcode, IBAN, birth date) are masked in URLs.

## 0.8.0 (unreleased)

- Background jobs: every ActiveJob job (any adapter) and native Sidekiq job is timed per job class: runs,
  failures, response-time histogram and the time it waited in the queue. Queue sizes and the oldest job's wait,
  plus failed / retrying / dead / scheduled counts, are read from Solid Queue or Sidekiq once a minute.
- Process health: memory (RSS), garbage collection (runs, time), threads, uptime and, in Puma, busy threads and
  backlog, once a minute per process. New settings `job_queue_monitoring`, `process_monitoring`.

## 0.7.0 (unreleased)

- Performance monitoring, on by default: per controller action, request count, 5xx, response-time histogram
  (for p50 / p95 / p99) and the time spent in the database, views and outgoing HTTP; per outside host the app
  calls (Net::HTTP, so Faraday and most SDKs): calls, 5xx / 4xx, timeouts, connection failures and response
  times. Added up per minute in the app and sent to `POST /api/v1/metrics`. Setting `performance_monitoring`.
- Vulnerable gem alerts: the gem list from Gemfile.lock (names and versions only) plus Ruby and Rails versions,
  sent once when a server or worker starts (`POST /api/v1/dependencies`). Setting `report_dependencies`;
  `bin/rails loghub:dependencies [SEND=1]`.
- Page speed: `loghub_browser_tag` passes `browser_vitals` / `vitals_sample_rate` to loghub.js 1.1, which
  measures Core Web Vitals of real visits.

## 0.6.0 (unreleased)

- Database monitoring (PostgreSQL), on by default: slow queries (`slow_query_ms`, default 500 ms) grouped by
  SQL with values removed and the app line that ran them; a sample every minute of connections, the Rails
  connection pool, transactions, cache hit ratio, deadlocks, long-running queries, locks, size and replica lag;
  the 20 heaviest queries from `pg_stat_statements` every 5 minutes; table and index sizes every hour.
  Sent to `POST /api/v1/database`. New settings `database_monitoring`, `slow_query_ms`, `before_send_query`,
  `database_interval`. `bin/rails loghub:database` prints a sample.

## 0.5.0 (unreleased)

- Heartbeat check-ins: `LoghubClient.check_in(token)` tells Log Hub a cron job or worker ran; with a block it
  pings when the block succeeds and reports a failure (with the error) when it raises. Also
  `bin/rails loghub:check_in TOKEN=...`. New setting `check_ins_enabled` (off in the test environment).

## 0.4.0 (unreleased)

- Browser error tracking: `<%= loghub_browser_tag %>` in the layout loads loghub.js from Log Hub, which reports
  JavaScript errors and unhandled promise rejections (with clicks, page changes, console errors and failed requests
  as breadcrumbs). New setting `browser_key` (`LOGHUB_BROWSER_KEY`); `browser_enabled` to force it on or off.

## 0.3.0 (unreleased)

- Error notices now include: code around your app's backtrace lines, breadcrumbs (SQL with values removed,
  renders, jobs enqueued, mails, cache reads, outgoing HTTP calls, warnings), session (filtered), cookie names
  (values hidden by default), request headers and CGI variables (filtered), remote IP, referrer, user agent,
  application environment (host, PID, Ruby/Rails, revision, memory, load) and client library info.
- New options: `breadcrumbs`, `breadcrumbs_max`, `send_session`, `send_cookie_values`, `source_frames`, `source_lines`.

## 0.2.0 (unreleased)

- Error tracking: `LoghubClient.notify`, `Rails.error` subscriber, DebugExceptions interceptor,
  Sidekiq error handler; once per exception; request, job and user context; causes; ignore list; `before_notify`.
- Deploy tracking: `LoghubClient.notify_deploy`, `bin/rails loghub:deploy`.
- `bin/rails loghub:test_error`.

## 0.1.0 (unreleased)

- Sends Rails logs to Log Hub (`POST /api/v1/logs`, gzip JSON, API key).
- Background batching (500 lines or 3 s), capped buffer, retries with backoff, fork-safe.
- Request context: request ID (incoming `X-Request-ID` respected), optional user ID.
- One structured summary line per request; 5xx logged as errors.
- ActiveJob and Sidekiq: request ID carried into jobs; job ID and class on every line.
- `X-Request-ID` added to outgoing Net::HTTP / Faraday calls.
- Masks the app's `filter_parameters` in structured fields.
- `bin/rails generate loghub_client:install`, `bin/rails loghub:test`, `bin/rails loghub:config`.
