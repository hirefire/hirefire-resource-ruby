# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Push-based metric collection: web, CPU, and job metrics are pushed to HireFire (`data.hirefire.io`) instead of answering inbound HTTP polls.
- Automatic sampling for worker libraries configured in the HireFire UI without requiring a `config.dyno` block.
- Automatic Request Queue Time and CPU Activity collection without `config.dyno(:web)`, plus `HIREFIRE_SERVICE_NAME` to override the detected process name.
- Automatic boot on Rails via `HireFire::Railtie` (outside `rails console`), plus `HireFire.boot`, `HireFire.reset`, and `config.token` to set the token in code (1.x read only `HIREFIRE_TOKEN`).
- `job_queue_working` macro and `skip_working: true` option on `job_queue_size` for Sidekiq, Solid Queue, Resque, Delayed Job, Que, Good Job, and Queue Classic (1.x supported `skip_working` on Sidekiq only).
- `min_priority` and `max_priority` options on Delayed Job `job_queue_size` and `job_queue_latency`.
- `connection:` and `reuse_connection:` options on `HireFire::Macro::Bunny.job_queue_size`, plus `HIREFIRE_BUNNY_URL` and `HIREFIRE_AMQP_URL` for UI-configured Bunny sampling.
- Support for Ruby 4.0, Sinatra 4, Hanami 3, Resque 3, Bunny 3, and Mongoid 9 for Delayed Job.
- Runtime dependency on `logger`, which is no longer a default gem in Ruby 4.0.

### Changed

- Breaking: Metrics are sent over HTTPS to `data.hirefire.io` from every web and worker process that collects them (1.x sent request queue time to `logdrain.hirefire.io` and answered inbound polls). Apps with restricted outbound traffic must allow `data.hirefire.io`.
- Breaking: `config.dyno` blocks run on a background thread in one process at a time (including workers), must return a non-negative number or plain numeric string, and allow only one block per case-insensitive dyno name (duplicates raise `HireFire::Errors::DuplicateDynoError`).
- Breaking: Request queue times above 60 seconds are clamped to 60 seconds instead of passing through uncapped.
- Breaking: Empty or blank queue names (such as `""` or `nil`) are ignored instead of matching a queue named `""`; macros that allow empty arguments sample all queues when only blank names are given (1.x returned `0`), and Bunny raises `HireFire::Errors::MissingQueueError`.
- Breaking: Good Job `job_queue_size` now includes running jobs by default (pass `skip_working: true` for waiting jobs only).
- Breaking: Delayed Job, Que, and Queue Classic `job_queue_latency` now measure waiting jobs only (1.x included running jobs).
- Breaking: Sidekiq `job_queue_size` and `job_queue_latency` stop scanning due scheduled and retry sets after 50,000 entries or 2 seconds (10,000 entries with `server: true`), counting unwalked due jobs toward size and using the stopped entry for latency when no matching job appeared earlier (1.x scanned every due entry).
- Breaking: Sidekiq `job_queue_size` ignores `max_scheduled:` when called without queue names on client lookups (1.x applied the cap), and `max_scheduled: 0` with `server: true` counts zero scheduled jobs instead of disabling the cap.
- Breaking: Sidekiq working-job reads stop after 20,000 jobs or 2 seconds and raise `HireFire::Errors::SampleIncompleteError` instead of returning a count; Resque delayed and worker reads stop after 50,000 jobs or 2 seconds and raise `HireFire::Errors::SampleIncompleteError` (1.x had no limit).
- Breaking: Deprecated `.queue` and Sidekiq `.latency` aliases remain silently through 2.x and forward to `job_queue_size` and `job_queue_latency` (legacy options such as Delayed Job `mapper:` and Bunny `durable:` or `x-max-priority:` are ignored, Resque `.queue` includes due delayed jobs, Sidekiq `.latency` includes due scheduled and retry jobs, Queue Classic `.queue` excludes future scheduled jobs, and Bunny `.queue` without queue names raises `HireFire::Errors::MissingQueueError` instead of returning `0`).
- Breaking: Solid Queue `job_queue_size` counts running jobs in paused queues (1.x excluded paused queues completely), and `job_queue_size` and `job_queue_latency` exclude expired concurrency-blocked jobs.
- Breaking: Good Job `job_queue_size` and `job_queue_latency` exclude waiting jobs in paused queues on Good Job 4.8+ with `enable_pauses`, while still counting running jobs.
- Breaking: `HireFire::Worker::MissingDynoBlockError` is replaced by `HireFire::Errors::MissingSamplerError`, and `HireFire::Worker::InvalidDynoNameError` is replaced by `ArgumentError`.
- Bunny `job_queue_size` counts missing queues as `0` with a one-time warning instead of raising.
- On Rails, `config.logger` defaults to `Rails.logger` when unset.

### Deprecated

- `config.log_queue_metrics = true` is deprecated (still emits `[hirefire:router] queue=<N>ms` for Logplex Queue Time). Migrate to HireFire Request Queue Time with `HIREFIRE_TOKEN` and remove the flag.
- Bare `config.dyno(:web)` without a block is deprecated and does nothing, since Request Queue Time is sampled automatically from HTTP traffic.

### Removed

- Polling endpoints `GET /hirefire/:token/info` and `GET /hirefire`.
- Support for Ruby 2.7 to 3.1 (`required_ruby_version` is now `>= 3.2.0`).
- Official support for Sidekiq 6, Good Job 2, Que 0, Solid Queue 0, and Mongoid 8 for Delayed Job (web framework support starts at Rails 7, Sinatra 3, and Hanami 2).
- `HireFire::Utility`, `HireFire::Macro::Bunny::ConnectionError`, and `HireFire.configuration=`.

### Fixed

- Forked web processes (such as Puma `fork_worker`) report Request Queue Time instead of retaining samples in memory.
- Duplicate `HireFire::Middleware` instances measure each request once.
- Sidekiq `server: true` and Resque replace blocking `KEYS` scans so large Redis instances do not stall.
- Bunny sampling sets a 5-second connection timeout.
- Good Job sampling fixes latency sorting for immediate jobs, supports Good Job 3.0 to 3.15, and counts jobs whose worker died mid-run.
- Resque excludes jobs from workers with expired heartbeats.
- Que latency uses the database clock to prevent negative values from clock skew.
- Sidekiq latency and `server: true` handle malformed or future timestamps safely instead of failing the sample.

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
- Add `.job_queue_size` / `.job_queue_latency` macros across all adapters (Sidekiq, GoodJob, Delayed::Job, Bunny, Resque, Que, QC), replacing the deprecated `.queue` / `.latency`.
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
- Deprecate the `.queue` and `.latency` macros across all adapters (use `.job_queue_size` / `.job_queue_latency`).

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

- Support GoodJob > 2.2 where the `Job` class is renamed to `Execution`.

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

### Fixed

- Attempt to fix an issue where the STDOUT IO stream was closed for an unknown reason, causing errors in applications with `log_queue_metrics` enabled after a random period of time.

## [0.7.3] - 2019-11-20

### Added

- Add priority queue support for Bunny message count via the `x-max-priority` option (`HireFire::Macro::Bunny.queue(queue, amqp_url: url, "x-max-priority": 10)`).

## [0.7.2] - 2019-07-13

### Changed

- Update Que macro query to take scheduled jobs into account.

## [0.7.1] - 2018-11-22

### Fixed

- Make the entire library threadsafe.

## [0.7.0] - 2018-11-06

### Changed

- Make `HireFire::Resource.log_queue_metrics` optional and disabled by default (enable with `log_queue_metrics = true`, required for `Manager::Web::Logplex::QueueTime`).
