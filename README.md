## HireFire Integration Library for Ruby Applications

This gem integrates Ruby applications running on [Heroku] with [HireFire]'s autoscalers. It collects HTTP, CPU, and job metrics so HireFire can scale web and worker processes based on Request Queue Time, Requests Per Minute, CPU Activity, Job Queue Latency, and Job Queue Size.

**Supported runtimes:**

- Ruby 3.1+

**Supported web frameworks:**

- Rails 7+
- Sinatra 3+
- Hanami 2+
- Rack 2+

**Supported worker libraries:**

- Solid Queue 1+
- Good Job 3+
- Delayed Job (Active Record 4+, Mongoid 3+)
- Sidekiq 7+
- Resque 2+ (size only, no job queue latency)
- Que 1+
- Queue Classic 4+
- Bunny 2+ (size only, no job queue latency)

Ruby 3.1+ is required and tested for the library core, Rack, Rails 7, Sinatra, Hanami 2, Sidekiq 7, Bunny, and Resque 2. Rails 8, Sidekiq 8, and Resque 3 require Ruby 3.2+. Hanami 3 requires Ruby 3.3+. Solid Queue, Good Job, Delayed Job, Que, and Queue Classic are tested with Rails 8 and follow that Ruby 3.2+ floor.

The test suite runs against the newest release of each supported major version of each runtime and library. Older versions may still work, but are not officially supported.

**Documentation:**

Changelog lives in [CHANGELOG.md](https://github.com/hirefire/hirefire-resource-ruby/blob/master/CHANGELOG.md). Setup instructions for supported web frameworks and worker libraries are provided in the HireFire UI during installation.

## Upgrading from 1.x

Version 2.0 pushes metrics to HireFire, where 1.x answered a poll. The app sends them to `data.hirefire.io` over HTTPS, so a network policy that limits outbound traffic has to allow that host.

- **Requirements:** Ruby 3.1 or later. Sidekiq 7, Good Job 3, Que 1, and Solid Queue 1 or later, and Mongoid 9 for Delayed Job on Mongoid.
- **Required changes:** None. A 1.x configuration runs unchanged.
- **Lines that can go:** `config.dyno(:web)` without a block, which does nothing now. `config.log_queue_metrics = true`, once the manager uses HireFire Request Queue Time in place of Logplex Request Queue Time.
- **Metrics that read differently:** Good Job `job_queue_size` includes running jobs, and `skip_working: true` leaves them out. Job queue latency of Delayed Job, Que, and Queue Classic measures waiting jobs only.

Every change is listed in [CHANGELOG.md](https://github.com/hirefire/hirefire-resource-ruby/blob/master/CHANGELOG.md).

## Development

Requires [Docker](https://www.docker.com/) and [mise](https://mise.jdx.dev/). PostgreSQL, MongoDB, Redis, and RabbitMQ for the macro tests run in containers, and mise installs the pinned Ruby versions from `.tool-versions` (Ruby 3.1.7 is included so the 3.1 CI cell can run locally). `bin/services up` starts them on Docker-assigned free host ports recorded in a git-ignored `.env` (read by the test suite). `bin/services down` stops them and removes `.env`. Because the ports are assigned fresh at startup, multiple worktrees can run side by side without conflicting with each other or with any system-wide databases.

- Run `bin/setup` to prepare the environment.
- Run `bin/services up` / `bin/services down` to start / stop PostgreSQL, MongoDB, Redis, and RabbitMQ.
- See `rake -T` for common tasks (`rake check`, `rake format`, `rake test`).
- Run `rake coverage` to run every appraisal with line and branch coverage. It prints the merged totals and fails below the floor in the `Rakefile`.
- See [`tools/README.md`](https://github.com/hirefire/hirefire-resource-ruby/blob/master/tools/README.md) for the checks beyond the test suite: mutation testing, the fault runs, the soak, and the golden copies of the public API and the wire requests.

## Release

A release is a tag on `master`, and Continuous Integration builds, checks, and publishes the gem. A release candidate takes the same steps with a prerelease version.

1. Update `HireFire::VERSION` in `lib/hirefire/version.rb` (release candidate: RubyGems form, e.g. `2.0.0.rc1`).
2. Run `bundle install`. The root `Gemfile.lock` holds the version of the gem, and CI installs with a frozen lockfile, so every job fails until the two agree. Appraisal `gemfiles/*.gemfile.lock` files are gitignored so CI re-resolves each matrix cell to the latest minor/patch on its major.
3. In `CHANGELOG.md`, rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` (the exact version and today's date, e.g. `## [2.0.0.rc1] - 2026-12-10`) and add a fresh empty `## [Unreleased]` above it. After a release candidate, move what `## [Unreleased]` gained into the section of the candidate and rename that heading, so that one section holds every change of the release.
4. Commit changes with `git commit`.
5. On `master`, create a `git tag` matching the new version (e.g., `v2.0.0` or `v2.0.0.rc1`). The publish job requires the tag to point at the tip of `origin/master`, so land nothing on `master` until the job has finished.
6. Push the new git tag. Continuous Integration will handle the distribution process. Prereleases are not installed by default (`gem install` needs `--pre` or a pin).

## License

This gem is licensed under the terms of the MIT license.

[HireFire]: https://hirefire.io/
[Heroku]: https://heroku.com/
