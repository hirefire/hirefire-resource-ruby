# Changelog

All notable changes to this project are documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/), and this project adheres to [Semantic Versioning](https://semver.org/).

## [Unreleased]

### Added

- Job metrics are pushed to HireFire instead of being read from a poll of the app.
- A worker library that is set up in the HireFire UI is sampled without a `config.dyno` block in the app.
- CPU activity is sampled automatically on supported platforms when the process is identified.
- `HireFire.configure` and `HireFire.boot` start metric collection when a token is set, except in a `heroku run` dyno and in the release phase of Heroku. `HireFire.reset` stops the dispatcher and clears configuration.
- `config.token` can set the HireFire token in code. 1.x read only `HIREFIRE_TOKEN`.
- `HIREFIRE_SERVICE_NAME` sets the process name and overrides the name that the platform provides. On Heroku the name comes from `DYNO`, so the variable is not needed there. A Heroku config var applies to every dyno of the app, and a warning is logged when the variable and `DYNO` disagree.
- `job_queue_working` reports how many jobs are currently in progress for Sidekiq, Solid Queue, Resque, Delayed Job, Que, Good Job, and Queue Classic.
- Support Ruby 4.0.
- Support Sinatra 4 and Hanami 3.
- Support Resque 3 and Bunny 3.
- Support Mongoid 9 for Delayed Job.
- `HireFire::Macro::Bunny.job_queue_size` accepts `connection:` and `reuse_connection:`.
- Delayed Job `job_queue_size` and `job_queue_latency` take `min_priority` and `max_priority`, to count or measure one priority band.
- `HIREFIRE_BUNNY_URL` and `HIREFIRE_AMQP_URL` set the AMQP URL for the Bunny samples of a worker library that is set up in the HireFire UI. A `job_queue_size` call in the app does not read them.
- The Bunny samples of a worker library that is set up in the HireFire UI log once, at info, which RabbitMQ they read: `[HireFire] Plan samples for "bunny" read amqps://***@host/vhost.`, without the credentials, query, or fragment of the address.
- A line that the client logs for an error hides the credentials, query, and fragment of any URL that the error quotes.
- `job_queue_size` accepts `skip_working: true` to count waiting jobs only, for Solid Queue, Delayed Job, Que, Queue Classic, Good Job, and Resque. 1.x had the option for Sidekiq only.

### Changed

- Request queue time is sampled automatically from HTTP traffic. `config.dyno(:web)` is not required.
- Breaking: Metrics go to `data.hirefire.io` over HTTPS, from every process that collects them, web and worker alike. 1.x sent request queue time to `logdrain.hirefire.io` and answered a poll for job metrics. An app that limits outbound traffic has to allow the new host.
- A `config.dyno` block runs on a thread of the library, in one process of the app at a time, which can be a worker. 1.x called it in the web process while it answered the poll.
- Breaking: A `config.dyno` block has to return a non-negative number, or a string that holds one in plain decimal digits, such as `"5"` or `"1.5"`, which is sent as that number. Any other result, such as `nil`, `"-1"`, or `"5 jobs"`, is logged and no sample is sent. 1.x put the result into its response without a check, and HireFire read a string as the number at its start.
- Breaking: Good Job `job_queue_size` now includes running jobs. 1.x counted waiting jobs only. Pass `skip_working: true` to count waiting jobs only.
- Breaking: Job queue latency for Delayed Job, Que, and Queue Classic measures waiting jobs only, as it does for Sidekiq. 1.x also measured jobs that were already running.
- Solid Queue size and latency no longer include a blocked job whose concurrency limit has expired. 1.x counted it as waiting.
- Solid Queue `job_queue_size` counts the jobs being processed in a paused queue until they finish. Its waiting jobs stay out of size and latency. 1.x left a paused queue out completely.
- Good Job `job_queue_size` and `job_queue_latency` leave out the waiting jobs of a paused queue, job class, or label when `enable_pauses` is set (Good Job 4.8+). Jobs being processed still count. 1.x counted the waiting jobs of a pause.
- The deprecated `.queue` methods are aliases of `job_queue_size`, and the deprecated Sidekiq `.latency` is an alias of `job_queue_latency`. Existing calls keep working with the same arguments, and the aliases stay for the whole 2.x line.
- Bunny `.queue` no longer creates a queue that does not exist. It counts the queue as 0. `durable` and `x-max-priority` have no effect, and a call without queue names raises `HireFire::Errors::MissingQueueError`.
- Delayed Job `.queue` detects the mapper, so `mapper` has no effect, and an explicit `nil` priority bound means no bound.
- Queue Classic `.queue` counts due jobs only. 1.x counted every job in the queue.
- Breaking: Resque `.queue` also counts delayed jobs that are due, counts the job of every worker when called without queue names, and raises when reading the delayed jobs exceeds its budget.
- Breaking: Sidekiq `.latency` also measures scheduled and retry jobs that are due. Sidekiq `.queue` with queue names raises when the running jobs cannot be read within their budget.
- Breaking: A Sidekiq `job_queue_size` or `job_queue_working` sample with queue names is dropped when more than 20,000 jobs are running, or when counting them takes two seconds. The client counts the running jobs before it reads them, so a sample over the limit does not read them, and a sample round counts them once. A size with `skip_working: true` does not read them, and `server: true` counts them in Redis without that limit. 1.x read them however long that took.
- Bunny `job_queue_size` counts a queue that does not exist as 0 and logs a warning once, where it raised. Any other answer of RabbitMQ that a queue is not found, such as for a queue whose node is down, still fails the sample.
- Sidekiq `job_queue_latency` returns a Float. 1.x truncated live-queue latency to an Integer.
- Sidekiq `job_queue_size` without queue names ignores `max_scheduled` and counts every scheduled job that is due, unless `server: true` is set. 1.x applied the cap to that count as well.
- A blank queue name is ignored, and a call whose names are all blank measures every queue. 1.x looked for a queue with an empty name. Bunny needs a queue name and raises `HireFire::Errors::MissingQueueError` for such a call.
- Solid Queue counts a sample without queue names, or with a wildcard, straight from the jobs that wait and run, and matches a wildcard in the database. 1.x read the names of all queues from the job rows first, for every such sample.
- On Rails, HireFire uses `Rails.logger` when `config.logger` is not set.
- Official Rails support is 7+, Sinatra support is 3+, and Hanami support is 2+. 1.x named no versions.
- Process names may be any non-empty string up to 128 bytes. The 1.x letter-start charset and 63-character cap are gone. An invalid name raises `ArgumentError` (1.x raised `HireFire::Worker::InvalidDynoNameError`).
- `config.dyno` without a sampler raises `HireFire::Errors::MissingSamplerError` except when the name is `web` (1.x raised `HireFire::Worker::MissingDynoBlockError`). A `web` that has a block is sampled like any other name, where 1.x ignored the block.
- Breaking: A second `config.dyno` block for the same name raises `HireFire::Errors::DuplicateDynoError`, and names are compared without case. 1.x kept both. A `HireFire.configure` block that runs twice in a process declares its names twice.
- Requests to HireFire carry `User-Agent: hirefire-resource-ruby/<version>`. 1.x sent `Ruby`, the default of Net::HTTP.
- Requests to HireFire carry the token in `Authorization: Bearer <token>`. 1.x sent it in `HireFire-Token`.

### Deprecated

- When using Logplex Request Queue Time, `config.log_queue_metrics = true` is deprecated. It still prints `[hirefire:router] queue=<N>ms`, so Logplex Request Queue Time keeps working. Switch to HireFire Request Queue Time:
  - Remove `config.log_queue_metrics = true`
  - In the HireFire UI, change the manager from `Logplex - Request Queue Time` to `HireFire - Request Queue Time`
  - Ensure `HIREFIRE_TOKEN` is set in the Heroku app env
- Bare `config.dyno(:web)` (no sampler) is deprecated. It does nothing. Request queue time is sampled automatically from HTTP traffic. The line can be removed. Leaving it does not break anything.

### Removed

- Serving `GET /hirefire/:token/info` and `GET /hirefire` when the token matched.
- Official support for Ruby 2.7, 3.0, and 3.1. Ruby 3.1 reached its end of life in March 2025, and an app on it stays on 1.x.
- Official support for Sidekiq 6, Good Job 2, Que 0, Solid Queue 0, and Mongoid 8 for Delayed Job.
- `HireFire::Macro::Bunny::ConnectionError`. 1.x never raised it. A failed connection raises the error of Bunny or `Timeout::Error`, as before.
- Internal names that 1.x left public: the classes `HireFire::Web` and `HireFire::Worker`, the module `HireFire::Utility`, the error `HireFire::Configuration::LogQueueMetricsUnsupportedError`, the accessors `config.web`, `config.workers`, and `HireFire.configuration=`, the constants `HireFire::Macro::Resque::SIZE_METHODS`, `HireFire::Macro::SolidQueue::SIZE_METHODS`, `HireFire::Macro::SolidQueue::LATENCY_METHODS`, and `HireFire::Macro::Que::VERSION_1_0_0`, the Good Job helper module `HireFire::Macro::Helpers::GoodJob`, the Good Job helper method `error_event_supported?`, which is private, and `discarded_enum`, `interrupted_enum`, `unhandled_enum`, `handled_enum`, `retried_enum`, and `retry_stopped_enum`, which are gone.

### Fixed

- Request queue time counts a wait of more than 60 seconds as 60 seconds, so a request start far in the past, such as one in a forged header, cannot report an unbounded queue time. 1.x reported every wait as measured.
- A request that passes `HireFire::Middleware` twice is measured once. On Rails this happened when an application mounted the middleware that HireFire already inserts.
- A web process that is forked from one that already served a request, such as a Puma worker under `fork_worker`, reports its request queue time. In 1.x it never sent, and its measurements stayed in memory.
- Named Sidekiq scheduled and retry samples stop after 50,000 jobs or two seconds instead of reading every due job, and count the due jobs they did not read as waiting, so the result is never too low.
- Named Resque delayed samples stop after 50,000 jobs or two seconds and are dropped, where 1.x read every due delayed job however long that took. A Resque sample without queue names is dropped only when it takes longer than two seconds.
- Bunny samples give up after five seconds when RabbitMQ accepts the connection and does not answer. 1.x waited 30 seconds, the default of Bunny.
- Bunny treats an empty `AMQP_URL`, `RABBITMQ_URL`, `RABBITMQ_BIGWIG_URL`, or `CLOUDAMQP_URL` as not set and reads the next one.
- Sidekiq job queue latency reads `enqueued_at` in seconds (Sidekiq 7) and in milliseconds (Sidekiq 8) on either version. 1.x on Sidekiq 8 reported a latency of decades for a job that Sidekiq 7 had enqueued.
- Sidekiq job queue latency counts a malformed timestamp or payload as zero instead of failing the sample, and treats a future timestamp as zero.
- Sidekiq `server: true` counts scheduled jobs that become due in the current second, and skips corrupt schedule, retry, or working members instead of aborting the sample.
- Sidekiq `server: true` reads at most 10,000 scheduled and 10,000 retry jobs per sample and counts the due jobs beyond that as waiting. 1.x read every due job of both sets while Redis served no other client.
- Good Job latency reads the oldest job by its scheduled time, or by its created time when it has none, so immediate jobs are not sorted last.
- Good Job 3.0 to 3.15 no longer queries a discard column that those versions do not have.
- Resque `job_queue_size` no longer counts the job of a worker whose heartbeat has expired. 1.x counted it until Resque removed the worker.
- Resque all-queues size uses Resque's queue list instead of scanning Redis with `KEYS`.
- Sidekiq `server: true` all-queues listing uses Sidekiq's queue set instead of scanning Redis with `KEYS`.
- Resque named-queue size skips corrupt delayed payloads instead of aborting the sample.
- Que latency uses the database clock so a lagging app clock cannot return a negative value.
- Good Job size and latency include a job whose worker died mid-run, which Good Job runs again. 1.x left it out.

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
