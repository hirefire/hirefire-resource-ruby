# HireFire Integration Library for Ruby

Collects HTTP request queue time, CPU activity, and job queue metrics (size, latency, and running jobs) from Ruby applications and reports them to [HireFire] for autoscaling.

**Metrics collected:**

- **Request Queue Time:** time incoming HTTP requests spend queued before reaching the application.
- **CPU Activity:** CPU use of the application's container, as a percentage of the CPU available to it.
- **Job Queue Size:** waiting background jobs, plus running jobs where supported.
- **Job Queue Latency:** how long the oldest waiting background job has been waiting.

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
- Delayed Job (delayed_job_active_record 4+, delayed_job_mongoid 3+ with Mongoid 9+)
- Sidekiq 7+
- Resque 2+ (size only, no job queue latency)
- Que 1+
- Queue Classic 4+
- Bunny 2+ (size only, no job queue latency or running jobs)

Hanami 3 requires Ruby 3.3+. The test suite runs against each supported major version, at or near its newest release. Older versions may still work, but are not officially supported.

**Documentation:**

Setup instructions for each supported web framework and worker library are in the HireFire UI. Release notes and breaking changes are in [CHANGELOG.md](https://github.com/hirefire/hirefire-resource-ruby/blob/master/CHANGELOG.md).

## Development

Requires [Docker](https://www.docker.com/) and [mise](https://mise.jdx.dev/). Test databases and brokers run in containers, and mise installs the pinned Ruby versions from `.tool-versions`.

- Run `bin/setup` to prepare the environment.
- Run `bin/services up` / `bin/services down` to start / stop PostgreSQL, MongoDB, Redis, and RabbitMQ.
- See `bundle exec rake -T` for common tasks (`bundle exec rake check`, `bundle exec rake format`, `bundle exec rake test`, `bundle exec rake coverage`).

## Release

Releases are published by pushing a git tag on `master`. A release candidate follows the same steps with a prerelease version.

1. Update `HireFire::VERSION` in `lib/hirefire/version.rb` (release candidate: RubyGems form, e.g. `2.0.0.rc1`).
2. Run `bundle install` so `Gemfile.lock` matches the new gem version.
3. In `CHANGELOG.md`, rename `## [Unreleased]` to `## [X.Y.Z] - YYYY-MM-DD` (the exact version and today's date, e.g. `## [2.0.0.rc1] - 2026-12-10`) and add a new empty `## [Unreleased]` above it. For a later candidate or the final release, merge any new `[Unreleased]` entries into the candidate section and rename its heading so the release stays in one section.
4. Commit the changes on a branch, push it, and merge a pull request into `master`.
5. On `master`, create a `git tag` matching the new version (e.g. `v2.0.0` or `v2.0.0.rc1`). The publish job checks that the tag points to the tip of `origin/master`, so do not merge anything else to `master` until the job finishes.
6. Push the tag. CI builds, checks, and publishes the gem. Prereleases are not installed by default (`gem install` needs `--pre` or a pin).

## License

This gem is licensed under the terms of the MIT license.

[HireFire]: https://hirefire.io/
