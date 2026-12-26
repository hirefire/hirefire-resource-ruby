# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Push-based job queue metrics: apps send them to HireFire (`data.hirefire.io`) instead of answering inbound HTTP polls (1.x pushed only request queue time).
- Automatic sampling for worker libraries configured in the HireFire UI without requiring a `config.dyno` block.
- Automatic Request Queue Time and CPU Activity collection without `config.dyno(:web)` (CPU Activity is a new metric), plus `HIREFIRE_SERVICE_NAME` to set or override the process name.
- `HireFire.boot` and `HireFire.reset`, plus `config.token` to set the token in code (1.x read only `HIREFIRE_TOKEN`).
- Automatic boot on Rails via `HireFire::Railtie` when a process name resolves (outside `rails console`).
- `job_queue_working` macro and `skip_working: true` option on `job_queue_size` for Sidekiq, Solid Queue, Resque, Delayed Job, Que, Good Job, and Queue Classic (1.x supported `skip_working` on Sidekiq only).
- `connection:` and `reuse_connection:` options on `HireFire::Macro::Bunny.job_queue_size`, plus `HIREFIRE_BUNNY_URL` and `HIREFIRE_AMQP_URL` for UI-configured Bunny sampling.
- Official support for Ruby 4.0 and 4.1, Sinatra 4, Hanami 3, Resque 3, Bunny 3, and Mongoid 9 for Delayed Job.
- `min_priority` and `max_priority` options on Delayed Job `job_queue_size` and `job_queue_latency`.
- Runtime dependency on `logger`, which is no longer a default gem in Ruby 4.0.

### Changed

- Breaking: Metrics are sent over HTTPS to `data.hirefire.io` from every web and worker process that collects them (1.x sent request queue time to `logdrain.hirefire.io` and answered inbound polls). Apps with restricted outbound traffic must allow `data.hirefire.io`.
- Breaking: Every app needs its own `HIREFIRE_TOKEN`. Apps now send their job queue metrics themselves, so a staging app or local environment with the token of production can report its queues as those of production (1.x polled only the app's own domain).
- Breaking: Request Queue Time requires a resolved process name (such as from `DYNO` or `HIREFIRE_SERVICE_NAME`, at most 128 bytes) and drops samples without one, and Heroku `run` and `release` dynos no longer collect or send metrics (1.x reported Request Queue Time with only `HIREFIRE_TOKEN` and `config.dyno(:web)`).
- Breaking: `HireFire.configure` starts background dispatch immediately when a token is set (1.x started on the first HTTP request) and returns the configuration, and `config.dyno(:web) { ... }` registers a job-queue sampler named `web` instead of enabling Request Queue Time.
- Breaking: `config.dyno` blocks run on a background thread in one process at a time (including workers), must return a non-negative number or plain numeric string, and allow only one block per case-insensitive dyno name (duplicates raise `HireFire::Errors::DuplicateDynoError`).
- Breaking: `config.dyno` raises `HireFire::Errors::MissingSamplerError` without a block for any dyno other than bare `:web` (1.x raised `HireFire::Worker::MissingDynoBlockError`), and `ArgumentError` for a blank name or one over 128 bytes (1.x raised `HireFire::Worker::InvalidDynoNameError` and allowed 63 characters).
- Breaking: Request queue times above 60 seconds are clamped to 60 seconds instead of passing through uncapped.
- Breaking: Request Queue Time is an average instead of a 95th percentile. Each process sends the average and count of its requests per second (1.x sent the queue time of every request), and HireFire scales on the average of the last 10 seconds. Most apps read lower values, so thresholds may need to be lowered.
- Breaking: Blank queue names (such as `""` or `nil`) are ignored. When only blank names are given, Bunny raises `HireFire::Errors::MissingQueueError` (1.x raised `Bunny::NotFound`) and all other macros sample every queue (1.x queried a queue named `""`, or an empty array on Queue Classic).
- Breaking: Good Job `job_queue_size` includes running jobs by default (pass `skip_working: true` for waiting jobs only).
- Breaking: Delayed Job, Que, and Queue Classic `job_queue_latency` measure waiting jobs only (1.x included running jobs).
- Breaking: Good Job `job_queue_size` and `job_queue_latency` exclude waiting jobs paused by queue, job class, or label on Good Job 4.8+ with `enable_pauses`. Running jobs still count toward the size.
- Breaking: Solid Queue `job_queue_size` counts running jobs in paused queues (1.x left paused queues out completely), and `job_queue_size` and `job_queue_latency` exclude jobs whose concurrency block has expired (1.x included them).
- Breaking: Sidekiq `job_queue_size` and `job_queue_latency` with queue names stop reading due scheduled and retry jobs after 49,999 entries or 2 seconds per set (`job_queue_size` with `server: true` stops after 10,000 entries with no time limit). All remaining due jobs then count toward the size (up to `max_scheduled:` if set), and the latency is that of the first unread entry unless an earlier job matched (1.x had no limit).
- Breaking: Sidekiq `job_queue_size` with queue names raises `HireFire::Errors::SampleIncompleteError` when more than 20,000 jobs are running or reading them takes 2 seconds, unless `server: true` or `skip_working: true` is passed (1.x had no limit).
- Breaking: Resque `job_queue_size` raises `HireFire::Errors::SampleIncompleteError` when it reads 50,000 running jobs (unless `skip_working: true`) or 50,000 due delayed jobs with queue names, or when reading running jobs or due delayed jobs takes 2 seconds (1.x had no limit).
- Breaking: Sidekiq `job_queue_size` ignores `max_scheduled:` when called without queue names and without `server: true` (1.x applied the cap), and `max_scheduled: 0` with `server: true` counts zero scheduled jobs instead of disabling the cap.
- Breaking: The deprecated `.queue` macros and Sidekiq `.latency` return what `job_queue_size` and `job_queue_latency` return: Resque `.queue` includes due delayed jobs, Sidekiq `.latency` includes due scheduled and retry jobs, Queue Classic `.queue` excludes jobs scheduled for later, and Bunny `.queue` no longer creates missing queues and raises `HireFire::Errors::MissingQueueError` without queue names (1.x returned `0` or raised `ArgumentError`). Delayed Job `mapper:` and Bunny `durable:` and `x-max-priority:` are ignored. The aliases stay through 2.x.
- Breaking: Queue Classic macros query through `ActiveRecord::Base.connection_pool` when ActiveRecord is loaded unless `QC_RAILS_DATABASE=false` is set (1.x always used `QC.default_conn_adapter`), and check `pg_stat_activity` to identify active workers for `job_queue_latency`, `job_queue_size` with `skip_working: true`, and `job_queue_working`.
- Breaking: Requests to HireFire connect directly even when `http_proxy` or `HTTP_PROXY` is set (1.x sent them through the proxy). Apps that reach the internet only through a proxy must allow direct connections to `data.hirefire.io`.
- Bunny `job_queue_size` counts missing queues as `0` with a one-time warning instead of raising.
- On Rails, `config.logger` defaults to `Rails.logger` when unset.

### Deprecated

- Bare `config.dyno(:web)` without a block is deprecated and does nothing, since Request Queue Time is sampled automatically from HTTP traffic.
- `config.log_queue_metrics = true` is deprecated (still emits `[hirefire:router] queue=<N>ms` for Logplex Queue Time). Migrate to HireFire Request Queue Time with `HIREFIRE_TOKEN` and remove the flag.

### Removed

- Polling endpoints `GET /hirefire/:token/info` and `GET /hirefire`.
- Support for Ruby 2.7 to 3.1 (`required_ruby_version` is now `>= 3.2.0`).
- Support for Sidekiq 6 and Que 0, on which the macros now raise errors.
- Official support for Good Job 2, Solid Queue 0, Mongoid 8 for Delayed Job, and web frameworks before Rails 7, Sinatra 3, and Hanami 2.
- `HireFire.configuration=` and `HireFire::Macro::Bunny::ConnectionError`.

### Fixed

- Duplicate `HireFire::Middleware` instances measure each request once.
- Forked web processes (such as Puma `fork_worker`) report Request Queue Time instead of retaining samples in memory.
- Sidekiq `job_queue_latency` is correct on Sidekiq 8 for jobs that Sidekiq 7 enqueued, and no longer negative for jobs with a future timestamp.
- Sidekiq `job_queue_latency`, Sidekiq `job_queue_size` (with `server: true` or on scheduled and retry sets), and Resque `job_queue_size` no longer fail on malformed jobs.
- Sidekiq `server: true` and Resque replace blocking `KEYS` scans so large Redis instances do not stall.
- Resque `job_queue_size` excludes jobs of workers with an expired heartbeat.
- Good Job sampling fixes latency sorting for immediate jobs, supports Good Job 3.0 to 3.15, and counts jobs whose worker died mid-run.
- Que `job_queue_latency` uses the database clock to prevent negative values from clock skew.
- Que and Queue Classic macros safely bind queue names so names containing quotes, commas, or backslashes no longer cause SQL errors or misread queues.
- Bunny sampling sets 5-second timeouts on the connections that it opens.

## [1.0.8] - 2025-08-04

### Fixed

- Fix issue with range notation in ActiveRecord queries for old Rails versions that caused Delayed Job and Good Job macros to always return 0.

## [1.0.7] - 2025-03-24

### Added

- Add support for Sidekiq 8.

## [1.0.6] - 2024-12-12

### Fixed

- Ensure that discarded jobs are not used when measuring queue size and latency with Good Job v3 and v4.

## [1.0.5] - 2024-11-15

### Added

- Support solid_queue 1.x.

### Changed

- Increase process name length constraint from 30 to 63.

## [1.0.4] - 2024-07-26

### Added

- Add support for `good_job ~> 4`, for the `job_queue_size`, `job_queue_latency` and `queue` (deprecated) macros.

### Changed

- `HireFire::Macro::GoodJob.job_queue_size` and `job_queue_latency` no longer include running jobs.

## [1.0.3] - 2024-05-23

### Added

- Add support for `que ~> 0` and `que ~> 1`, in addition to `que ~> 2`, for both the `job_queue_size` and `job_queue_latency` macros.

## [1.0.2] - 2024-03-13

### Added

- Add support for dashes in `HireFire::Worker` names to match the Procfile process naming format. `HireFire::Worker` is implicitly used when configuring HireFire using the `HireFire::Configuration#dyno` method.

## [1.0.1] - 2024-02-01

### Fixed

- Fix issue where jobs that were enqueued using `sidekiq < 7.2.1` and then processed with `sidekiq >= 7.2.1` (after updating) resulted in a `NoMethodError: undefined method 'queue' for Hash` error during checkups.

## [1.0.0] - 2024-01-23

### Added

- Use `HireFire` as the primary configuration entrypoint (`HireFire::Resource` kept as a backward-compatible alias).
- Add a configurable logger option, defaulting to `Logger.new($stdout)`.
- Introduce `dyno(:web)` for the new `HireFire - Request Queue Time` autoscaling strategy.
- Add SolidQueue support (`.job_queue_size`, `.job_queue_latency`).
- Add the `.job_queue_size` macro to all adapters (Sidekiq, GoodJob, Delayed::Job, Bunny, Resque, Que, QC) and the `.job_queue_latency` macro to all but Bunny and Resque, replacing the deprecated `.queue` / `.latency`.
- `HireFire::Macro::Sidekiq.job_queue_latency` considers scheduled and retry sets, accepts `:skip_scheduled` / `:skip_retries`, accepts multiple queues, and infers all queues when none are given.
- `HireFire::Macro::Sidekiq.job_queue_size` accepts `:server` to perform the lookup on the Redis server using Lua, and optimizes client-side counting of the scheduled and retry sets.
- `HireFire::Macro::Resque.job_queue_size` considers scheduled (`resque-scheduler`) and failed (`resque-retry`) jobs.
- `HireFire::Macro::QC.job_queue_size` accepts multiple queues and considers scheduled jobs.

### Changed

- Switch to the MIT license.
- `HireFire::Macro::Bunny.job_queue_size`: `:amqp_url` now defaults, in order, to `AMQP_URL`, `RABBITMQ_URL`, `RABBITMQ_BIGWIG_URL`, `CLOUDAMQP_URL`, and `amqp://guest:guest@localhost:5672`. Queue size is measured in passive mode to avoid queue configuration conflicts, and an error is raised when no queue is provided.
- Support the latest versions of Ruby and all integrations.

### Deprecated

- Deprecate `HireFire::Resource` (use `HireFire`).
- Deprecate the `.queue` macro across all adapters and `HireFire::Macro::Sidekiq.latency` (use `.job_queue_size` / `.job_queue_latency`).

### Removed

- `HireFire::Macro::Delayed::Job.job_queue_size`: remove the `:mapper` option (now inferred from the adapter) and the `:min_priority` / `:max_priority` options.
- `HireFire::Macro::Bunny.job_queue_size`: remove the `:"x-max-priority"`, `:connection`, and `:durable` options.
- Drop support for Ruby 2.6, delayed_job 2, delayed_job_mongoid 2, que 0 and 1, and qu.

## [0.10.1] - 2022-10-20

### Added

- Add `redis` 5 gem support to `HireFire::Macro::Resque`.

## [0.10.0] - 2021-12-14

### Added

- Support job queue latency for Sidekiq.

### Changed

- Rename the `"quantity"` property to `"value"` in the JSON response (`"quantity"` is still supported).

## [0.9.1] - 2021-09-17

### Added

- Support GoodJob 2.2+, where the `Job` class is renamed to `Execution`.

## [0.9.0] - 2020-10-17

### Added

- Add `skip_working` to the Sidekiq macro.

### Changed

- Use separate queries for Que 0.x and 1.x.

## [0.8.1] - 2020-09-19

### Fixed

- Correct GoodJob macro to not count finished jobs.

## [0.8.0] - 2020-09-10

### Added

- Add GoodJob macro for the [`good_job`](https://github.com/bensheldon/good_job) adapter.

## [0.7.5] - 2020-08-30

### Fixed

- Fix compatibility issue with Que 1.x (backwards-compatible with Que 0.x).

## [0.7.4] - 2020-01-29

### Changed

- Read the Bunny `x-max-priority` option from a symbol key (`"x-max-priority": 10`) instead of a string key.

### Fixed

- Attempt to fix an issue where the STDOUT IO stream was closed for an unknown reason, causing errors in applications with `log_queue_metrics` enabled after a random period of time.

## [0.7.3] - 2019-11-20

### Added

- Add priority queue support for Bunny message count via the `x-max-priority` option (`HireFire::Macro::Bunny.queue(queue, amqp_url: url, "x-max-priority" => 10)`).

## [0.7.2] - 2019-07-13

### Changed

- Update Que macro query to take scheduled jobs into account.

## [0.7.1] - 2018-11-22

### Fixed

- Make the entire library threadsafe.

## [0.7.0] - 2018-11-06

### Changed

- Make `HireFire::Resource.log_queue_metrics` optional and disabled by default (enable with `log_queue_metrics = true`, required for `Manager::Web::Logplex::QueueTime`).
