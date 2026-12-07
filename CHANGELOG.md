# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Job metrics are pushed to HireFire instead of being read from an HTTP poll of the app.
- Worker libraries configured in the HireFire UI are sampled automatically without a `config.dyno` block in the app.
- CPU activity is sampled automatically on supported platforms when the process is identified, and HTTP request counts (Requests Per Minute) are collected alongside Request Queue Time.
- `HireFire.configure` and `HireFire.boot` start metric collection when a token is set, except in `heroku run` dynos and the Heroku release phase. `HireFire.reset` stops the dispatcher and clears configuration.
- `config.token` sets the HireFire token in code. 1.x read only `HIREFIRE_TOKEN`.
- `HIREFIRE_SERVICE_NAME` overrides the platform-provided process name. On Heroku the name comes from `DYNO`, and a warning is logged when `HIREFIRE_SERVICE_NAME` disagrees with `DYNO`.
- `job_queue_working` reports in-progress job counts for Sidekiq, Solid Queue, Resque, Delayed Job, Que, Good Job, and Queue Classic.
- `job_queue_size` accepts `skip_working: true` to count waiting jobs only for Solid Queue, Delayed Job, Que, Queue Classic, Good Job, and Resque. 1.x supported the option for Sidekiq only.
- Delayed Job `job_queue_size` and `job_queue_latency` accept `min_priority` and `max_priority` to measure one priority band.
- `HireFire::Macro::Bunny.job_queue_size` accepts `connection:` and `reuse_connection:`, and `HIREFIRE_BUNNY_URL` and `HIREFIRE_AMQP_URL` configure the AMQP URL for UI-configured Bunny samples (direct `job_queue_size` calls do not read them).
- Support Ruby 4.0, Sinatra 4, Hanami 3, Resque 3, Bunny 3, and Mongoid 9 for Delayed Job.

### Changed

- Request queue time and request counts are sampled automatically from HTTP traffic. `config.dyno(:web)` is not required.
- Breaking: Metrics are sent to `data.hirefire.io` over HTTPS from every web and worker process that collects them. 1.x sent request queue time to `logdrain.hirefire.io` and answered polls for job metrics. Apps that restrict outbound traffic must allow `data.hirefire.io`.
- A `config.dyno` block runs on a background thread in one process of the app at a time, which can be a worker. 1.x called it in the web process while answering the poll.
- Breaking: A `config.dyno` block must return a non-negative number, or a plain decimal numeric string such as `"5"` or `"1.5"`. Any other return value, such as `nil`, `"-1"`, or `"5 jobs"`, is logged and no sample is sent.
- Breaking: A second `config.dyno` block for the same name (case-insensitive) raises `HireFire::Errors::DuplicateDynoError`. 1.x kept both. A `HireFire.configure` block that declares dyno names cannot run twice in the same process.
- Breaking: Good Job `job_queue_size` now includes running jobs. 1.x counted waiting jobs only. Pass `skip_working: true` to count waiting jobs only.
- Breaking: Job queue latency for Delayed Job, Que, and Queue Classic measures waiting jobs only, matching Sidekiq. 1.x included running jobs.
- Breaking: Sidekiq `job_queue_size` and `job_queue_working` with queue names raise `HireFire::Errors::SampleIncompleteError` (and the dispatcher drops the sample) when more than 20,000 jobs are running or counting them exceeds two seconds. Pass `skip_working: true` to skip running jobs, or `server: true` to count in Redis without that limit.
- The deprecated `.queue` methods are aliases of `job_queue_size`, and Sidekiq `.latency` is an alias of `job_queue_latency`, for the 2.x line. Queue Classic `.queue` counts due jobs only, Bunny `durable` and `x-max-priority` and Delayed Job `mapper` have no effect, and explicit `nil` Delayed Job priority bounds mean no bound.
- Breaking: Because `.queue` and `.latency` alias `job_queue_size` and `job_queue_latency`, Resque `.queue` now counts due delayed jobs and all workers (when called without queue names) and raises `HireFire::Errors::SampleIncompleteError` over budget, and Sidekiq `.latency` now includes due scheduled and retry jobs.
- Solid Queue `job_queue_size` and `job_queue_latency` exclude blocked jobs whose concurrency limit has expired, and `job_queue_size` counts jobs still running in paused queues while excluding their waiting jobs. 1.x omitted paused queues completely.
- Good Job `job_queue_size` and `job_queue_latency` exclude waiting jobs of paused queues, job classes, or labels when `enable_pauses` is set (Good Job 4.8+), while still counting jobs in progress.
- Bunny `job_queue_size` counts missing queues as `0` and logs a warning once instead of raising. Other RabbitMQ not-found errors, such as a down queue node, still fail the sample.
- Sidekiq `job_queue_latency` returns a `Float`. 1.x truncated live-queue latency to an `Integer`.
- Sidekiq `job_queue_size` without queue names ignores `max_scheduled` and counts all due scheduled jobs unless `server: true` is set.
- Blank queue names are ignored, and a call with only blank names measures all queues. Bunny still requires at least one queue name and raises `HireFire::Errors::MissingQueueError`.
- Solid Queue counts samples without queue names or with wildcards directly in the database instead of fetching all distinct queue names first.
- On Rails, HireFire defaults to `Rails.logger` when `config.logger` is not set.
- Official web framework support starts at Rails 7+, Sinatra 3+, and Hanami 2+. 1.x named no minimum versions.
- Process names accept any non-empty string up to 128 bytes, removing the 1.x letter-start charset and 63-character limit. Invalid names raise `ArgumentError` instead of `HireFire::Worker::InvalidDynoNameError`.
- `config.dyno` without a sampler block raises `HireFire::Errors::MissingSamplerError` except for `web` (1.x raised `HireFire::Worker::MissingDynoBlockError`). A `web` declaration with a block is sampled like any other name instead of being ignored.

### Deprecated

- `config.log_queue_metrics = true` is deprecated. It still prints `[hirefire:router] queue=<N>ms` so Logplex Request Queue Time keeps working. Switch to HireFire Request Queue Time:
  - Remove `config.log_queue_metrics = true`
  - Change the manager in the HireFire UI from `Logplex - Request Queue Time` to `HireFire - Request Queue Time`
  - Ensure `HIREFIRE_TOKEN` is set in the Heroku app environment
- Bare `config.dyno(:web)` without a block is deprecated and does nothing, since request queue time is sampled automatically from HTTP traffic.

### Removed

- Polling endpoints `GET /hirefire/:token/info` and `GET /hirefire`.
- Official support for Ruby 2.7, 3.0, and 3.1.
- Official support for Sidekiq 6, Good Job 2, Que 0, Solid Queue 0, and Mongoid 8 for Delayed Job.
- `HireFire::Macro::Bunny::ConnectionError` (1.x never raised it). Connection failures continue to raise Bunny errors or `Timeout::Error`.
- Internal classes, accessors, and errors that 1.x left public (`HireFire::Web`, `HireFire::Worker`, `HireFire::Utility`, `HireFire::Configuration::LogQueueMetricsUnsupportedError`, `config.web`, `config.workers`, `HireFire.configuration=`, and internal macro helper modules and constants).

### Fixed

- Request queue time caps waits over 60 seconds at 60 seconds so a forged or stale request-start header cannot report an unbounded queue time.
- A request that passes through `HireFire::Middleware` twice is measured once.
- Forked web processes, such as Puma workers under `fork_worker`, now report request queue time instead of retaining measurements in memory.
- Named Sidekiq scheduled and retry samples stop after 50,000 jobs or two seconds and count unread due jobs as waiting so results never undercount.
- Named Resque delayed samples stop after 50,000 jobs or two seconds and raise `HireFire::Errors::SampleIncompleteError` (dropping the sample) instead of walking unboundedly. All-queues Resque samples stop after two seconds.
- Bunny samples time out after five seconds when RabbitMQ accepts a connection without responding, instead of waiting for Bunny's 30-second default.
- Bunny treats empty `AMQP_URL`, `RABBITMQ_URL`, `RABBITMQ_BIGWIG_URL`, and `CLOUDAMQP_URL` values as unset and checks the next variable.
- Sidekiq latency reads `enqueued_at` in both seconds (Sidekiq 7) and milliseconds (Sidekiq 8).
- Sidekiq latency treats malformed timestamps or payloads and future timestamps as `0` instead of failing the sample.
- Sidekiq `server: true` counts scheduled jobs due in the current second and skips corrupt schedule, retry, or working members instead of failing the sample.
- Sidekiq `server: true` caps per-sample Lua reads at 10,000 scheduled and 10,000 retry jobs, counting unread due jobs as waiting instead of blocking Redis on unbounded sets.
- Good Job latency sorts by scheduled time falling back to created time so immediate jobs are not sorted last.
- Good Job 3.0 to 3.15 no longer queries a discard column absent from those versions.
- Good Job size and latency include jobs whose worker died mid-run.
- Resque `job_queue_size` excludes jobs of workers whose heartbeat has expired.
- Resque named-queue size skips corrupt delayed payloads instead of failing the sample.
- Resque all-queues size and Sidekiq `server: true` all-queues listing read their queue sets instead of scanning Redis with `KEYS`.
- Que latency uses the database clock so a lagging app clock cannot return a negative value.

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

- Add redis 5 (gem) support to HireFire::Macro::Resque

## [0.10.0] - 2021-12-14

### Added

- Support Latency (Sidekiq)

### Changed

- Rename the "quantity" property to "value" in JSON response ("quantity" is still supported)

## [0.9.1] - 2021-09-17

### Added

- Support GoodJob > 2.2 where Job class is renamed to Execution

## [0.9.0] - 2020-10-17

### Added

- Add `skip_working` to Sidekiq macro

### Changed

- Use separate queries for Que 0.x and 1.x

## [0.8.1] - 2020-09-19

### Fixed

- Correct GoodJob macro to not count finished jobs.

## [0.8.0] - 2020-09-10

### Added

- Add GoodJob macro for `good_job` adapter. https://github.com/bensheldon/good_job

## [0.7.5] - 2020-08-30

### Fixed

- Fix compatibility issue with Que 1.x (backwards-compatible with Que 0.x).

## [0.7.4] - 2020-01-29

### Fixed

- Attempt to fix an issue where the STDOUT IO Stream has been closed for an unknown reason. This resulted in errors in an application with `log_queue_metrics` enabled after a random period of time.

## [0.7.3] - 2019-11-20

### Added

- Added priority queue support for bunny message count. Allows for passing in the `x-max-priority` option when opening up a queue to check the messages remaining. Usage: `HireFire::Macro::Bunny.queue(queue, amqp_url: url, "x-max-priority": 10 )`.

## [0.7.2] - 2019-07-13

### Changed

- Changed Que macro to query take into account scheduled jobs.

## [0.7.1] - 2018-11-22

### Fixed

- Made entire library threadsafe.

## [0.7.0] - 2018-11-06

### Changed

- Made `HireFire::Resource.log_queue_metrics` optional. This is now disabled by default. Enable by setting `log_queue_metrics = true`. Required when using the `Manager::Web::Logplex::QueueTime` autoscaling strategy.
