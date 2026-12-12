# HireFire Integration Library for Ruby

Ruby integration library for [HireFire] autoscaling. Collects HTTP request queue time, CPU activity, and job queue metrics (queue size, queue latency, and running jobs) and reports them to HireFire.

**Metrics collected:**

- **Request Queue Time:** time incoming HTTP requests spend queued before reaching the application.
- **CPU Activity:** process CPU utilization on supported platforms.
- **Job Queue Size:** waiting background jobs per queue, plus in-progress jobs where supported.
- **Job Queue Latency:** age of the oldest waiting background job per queue.

**Supported runtimes:**

- Ruby 3.2+

**Supported web frameworks:**

- Rails 7+
- Sinatra 3+
- Hanami 2+
- Rack 2+

**Supported worker libraries:**

- Solid Queue 1+
- Good Job 3+
- Delayed Job (Active Record 4+, delayed_job_mongoid 3+ with Mongoid 9+)
- Sidekiq 7+
- Resque 2+ (size only, no job queue latency)
- Que 1+
- Queue Classic 4+
- Bunny 2+ (size only, no job queue latency)

Hanami 3 requires Ruby 3.3+. The test suite runs against the newest release of each supported major version. Older versions may still work, but are not officially supported.

**Documentation:**

Setup instructions for supported web frameworks and worker libraries are provided in the HireFire UI. Release notes and breaking changes live in [CHANGELOG.md](https://github.com/hirefire/hirefire-resource-ruby/blob/master/CHANGELOG.md).

## Development

Requires [Docker](https://www.docker.com/) and [mise](https://mise.jdx.dev/). Test databases and brokers run in containers, and mise installs the pinned Ruby versions from `.tool-versions`.

- Run `bin/setup` to prepare the environment.
- Run `bin/services up` / `bin/services down` to start / stop PostgreSQL, MongoDB, Redis, and RabbitMQ.
- See `rake -T` for common tasks (`rake check`, `rake format`, `rake test`, `rake coverage`).

## Release

A release is a tag on `master`, and Continuous Integration builds, checks, and publishes the gem. A release candidate takes the same steps with a prerelease version.

1. Update `HireFire::VERSION` in `lib/hirefire/version.rb` (release candidate: RubyGems form, e.g. `2.0.0.rc1`).
2. Run `bundle install` so `Gemfile.lock` matches the new gem version.
3. In `CHANGELOG.md`, rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` (the exact version and today's date, e.g. `## [2.0.0.rc1] - 2026-12-10`) and add a fresh empty `## [Unreleased]` above it. After a release candidate, move what `## [Unreleased]` gained into the section of the candidate and rename that heading, so that one section holds every change of the release.
4. Commit the changes on a branch, push it, and merge a pull request into `master`.
5. On `master`, create a `git tag` matching the new version (e.g. `v2.0.0` or `v2.0.0.rc1`). The publish job requires the tag to point at the tip of `origin/master`, so land nothing on `master` until the job has finished.
6. Push the new git tag. Continuous Integration builds, verifies, and publishes the gem. Prereleases are not installed by default (`gem install` needs `--pre` or a pin).

## License

This gem is licensed under the terms of the MIT license.

[HireFire]: https://hirefire.io/
