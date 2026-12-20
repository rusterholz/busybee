# Upgrading Busybee

Each section below covers one version hop: what changed in a way your code, configuration or specs may notice, and what to do about it. For everything a release adds, see the [CHANGELOG](../CHANGELOG.md).

## Table of Contents

- [Upgrading from v0.3 to v0.4](#upgrading-from-v03-to-v04)
  - [Workers](#workers)
  - [Configuration](#configuration)
  - [Logs](#logs)
  - [Specs](#specs)

## Upgrading from v0.3 to v0.4

Pin the new version in your Gemfile:

```ruby
gem "busybee", "~> 0.4.0"
```

Most of the changes below are loud: the worker class, the configuration or the Rails boot raises, naming what to fix. A few change behavior without raising, so read them even if nothing fails: [failed jobs retrying](#failed-jobs-retry-before-an-incident), [retired Rails keys](#duration-settings-renamed) (they warn, and the default applies), [flags giving way to your app's configuration](#busybee-flags-give-way-to-your-apps-configuration), [reworded log lines](#existing-lines-were-reworded), and in specs, [`execute_worker`](#execute_worker-returns-a-failed-job-instead-of-raising), [`and_fail`](#and_fail-spends-one-retry) and [`set_variables`](#set_variables-sets-variables-the-way-busybeeclient-does).

### Workers

#### Failed Jobs Retry Before an Incident

In v0.3, a job that failed, because `perform` raised or because your code called `fail!` without `retries:`, went to an incident at once. In v0.4 busybee sends one fewer retry than the job has, so the engine offers the job again until the BPMN task's `retries` run out, and whatever `perform` did before it failed runs again on each attempt.

- Make `perform` safe to run more than once (see [Workers: Retries and Duplicates](workers.md#retries-and-duplicates)).
- Where a job must not run twice, set the task's retries to `0` in the BPMN model, or pass `retries: 0` to `fail!`.
- `Client#fail_job` without `retries:` still sends 0.
- In workflow specs, `and_fail` changed the same way: see [`and_fail` spends one retry](#and_fail-spends-one-retry).

#### Strict Output Validation Is On by Default

A worker's result may carry only the keys it declares with `output`; any other raises `Busybee::UndeclaredOutput` and fails the job. Declare each key your workers return, or opt out with `strict_outputs false` in the worker or `Busybee.default_strict_outputs = false` (see [Workers: Strict Output Validation](workers.md#strict-output-validation)).

#### `complete!` Checks Required Outputs

`complete!` from inside a worker now checks the worker's `output` declarations, as automatic completion always has: a missing required output raises `Busybee::MissingOutput`. Pass every required output to `complete!`, or declare the output `required: false`.

#### `required:` Takes Only `true` or `false`

On `input`, `variable`, `header` and `output`, any other value (`"false"`, `nil`, `1`) raises `Busybee::InvalidWorkerDefinition` when the worker class loads. Replace it with a boolean.

#### Three More Names Are Taken by the Worker

Workers gained `client`, `worker_name` and `update_priority`, so an input with one of those names raises `Busybee::InvalidWorkerDefinition` when the class loads, as any name already taken by a method does. Give its accessor another name:

```ruby
variable :client, accessor_name: :client_name
```

#### `fail_job_on_error` Is Gone

Every failure escaping `perform` is now reported to the engine, and the declaration raises `NoMethodError` when the class loads. To resolve a failure your own way, rescue it inside `perform` (see [Workers: Reporting Failures Your Own Way](workers.md#reporting-failures-your-own-way)).

#### `Busybee::Worker::Shutdown` Is No Longer a `StandardError`

It is no longer a `Busybee::Error` either, so a `rescue => e` in `perform` no longer catches it and keeps an unhealthy worker running. If you rescued it on purpose, name it: `rescue Busybee::Worker::Shutdown`.

#### `shutdown_on` Takes Only `StandardError` Subclasses

`shutdown_on` raises `Busybee::InvalidWorkerDefinition` when the class loads, and `Busybee.shutdown_on_errors=` raises `ArgumentError`, for anything that isn't a `StandardError` subclass, such as `shutdown_on Exception`. Both also refuse `Busybee::Worker::Shutdown` and `Busybee::GRPC::Error`, which already stop the worker. Remove those entries and list the specific errors you mean, such as `PG::ConnectionBad`.

### Configuration

#### Duration Settings Renamed

| Setting in v0.3 | In v0.4 |
|-----------------|---------|
| `grpc_retry_delay_ms` | `grpc_retry_delay` |
| `default_job_lock_timeout` | `default_job_timeout` |
| `default_job_request_timeout` | `default_polling_request_timeout` |
| worker DSL and YAML `backoff` | `fail_job_backoff` |

The first three are module settings: `Busybee.configure`, direct assignment on `Busybee`, and `config.x.busybee`.

In Rails, the old `config.x.busybee` keys log a warning naming the new key, and the default applies until you rename them. Elsewhere the old names raise `NoMethodError`, and a YAML `backoff` stops `busybee` at start, listing the keys it accepts.

#### Durations Refuse a Negative, and Some Refuse Zero

A negative duration raises `ArgumentError` wherever you set it, except Zeebe's own `request_timeout`; in a worker class it raises `Busybee::InvalidWorkerDefinition` instead, and in YAML it stops `busybee` at start. `0` raises too for `job_timeout`, `backpressure_delay`, `shutdown_wait_timeout` and both keepalive settings; turn keepalive off with `false`. In specs that skipped the backpressure wait with `0`, use `1`. `job.update_timeout` and `Client#update_job_timeout` check their timeout the same way: `nil`, `0`, a negative or a non-numeric String raises instead of ending the job's lock at once.

#### A Misspelled `credential_type` or `log_format` Raises

A value outside the valid set raises `ArgumentError` naming the valid values, where v0.3 warned and kept the previous value. Fix the spelling where it's set:

- `Busybee.credential_type=` or `log_format=` raises where you assign it.
- `config.x.busybee.credential_type` or `log_format` stops the Rails boot, naming the key.
- `BUSYBEE_CREDENTIAL_TYPE` raises when busybee builds its first `Busybee::Client`.

#### Unknown Rails Settings Stop the Boot

A `config.x.busybee` key busybee doesn't read, a typo say, raises `ArgumentError` naming it. Fix or remove the key; see [Configuration: Available Railtie Settings](configuration.md#available-railtie-settings).

#### `config.x.busybee` Belongs in `config/application.rb` or an Environment File

The Railtie reads `config.x.busybee` while Rails boots, before your app's initializers run. Set it in `config/application.rb` or `config/environments/*.rb`; in an initializer, call `Busybee.configure` (see [Configuration: Separate Initializer](configuration.md#separate-initializer)).

#### Accepted Values Moved to `Busybee::Configure`

`Busybee::VALID_*`, `Busybee::RuntimeConfig::VALID_*` and `Busybee::Worker::Configuration::VALID_WORKER_MODES` are now `Busybee::Configure::VALID_CREDENTIAL_TYPES`, `VALID_LOG_FORMATS` and `VALID_WORKER_MODES`, and every value in them is a Symbol.

#### `busybee` Flags Give Way to Your App's Configuration

`--cluster-address`, `--worker-name` and `--log-format` apply only where your app sets nothing. If you relied on a flag to override your app's own setting, change the setting instead, or read it from `ENV` there (see [Configuration Precedence](configuration.md#configuration-precedence)).

### Logs

#### Existing Lines Were Reworded

Busybee's log lines now lead with what happened and name their job or worker, and the `busybee` command logs at `info` from its first line. Check any alert, dashboard or log query that matches on busybee's text; [Operating Busybee: What Busybee Logs](operating.md#what-busybee-logs) shows the lines as they read now.

### Specs

#### Testing Helpers Go Only Where You Ask for Them

Tag your workflow and worker specs `:busybee`, or include `Busybee::Testing::Helpers` yourself everywhere you want them (see [Testing: Opting In](testing.md#opting-in)).

#### Workflow Tests Work Only Their Own Instance's Jobs

Inside `with_process_instance`, `activate_job` and `activate_jobs` hand jobs of process instances the example didn't start, such as a call activity's child, back to the engine unworked and keep waiting. To work them, tag the group or example `busybee_foreign_jobs: :accept`, or wrap the code in `Busybee::Testing.accepting_foreign_jobs { ... }` (see [Testing: Jobs From Other Process Instances](testing.md#jobs-from-other-process-instances)).

#### `and_fail` Spends One Retry

`and_fail` without `retries:` sends one fewer retry than the job has, so the job comes back instead of raising an incident, as a worker's `fail!` does. Pass `retries: 0` where your spec expects the incident.

#### `execute_worker` Returns a Failed Job Instead of Raising

In v0.3, `execute_worker` re-raised a failure into your example. Now it returns the job: a failure's error is on `job.error`, and what your worker completed the job with on `job.result` (for a `complete_job_on_success false` worker, what `complete!` sent). A spec that asserts only a side effect, or `not_to raise_error`, now passes over a failed job, so assert the outcome:

```ruby
job = execute_worker(ProcessOrderWorker, variables: { order_id: order.id })
expect(job).to be_complete
```

Your hooks fire during `execute_worker` too. An error that would stop the worker still raises: one outside `StandardError`, or one your `shutdown_on` lists, which arrives as a `Busybee::Worker::Shutdown` whose `cause` is your error.

#### `build_test_job` Hands Back a Real Job

It returns a real `Busybee::Job` over a genuine `Busybee::GRPC::ActivatedJob`, so a field of the wrong type raises, and the job carries a real client built by `build_test_client`. Pass `client:` to supply your own.

#### `activate_jobs` Returns an Array

It activates once, when you call it, rather than returning an Enumerator, and `max_jobs:` takes only a positive Integer.

#### `assert_process_completed!` Raises `ProcessStillRunning`

It raises `Busybee::Testing::ProcessStillRunning` instead of `RuntimeError`; update any spec that expects a `RuntimeError` from it.

#### `have_activated` Is Gone

Use `activate_job(...).expect_variables(...).and_complete(...)`.

#### Helper Parameters Renamed

- `publish_message`: `variables:` → `vars:`, `ttl_ms:` → `ttl:`
- `zeebe_available?(timeout:)` → `zeebe_available?(wait:)`, in seconds

#### `set_variables` Sets Variables the Way `Busybee::Client` Does

They're no longer local to the scope by default; pass `local: true` to keep them on that scope alone.

#### Testing Helpers Keep Their Own Timings

The helpers no longer read `Busybee.default_polling_request_timeout`. Their timings are `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS`, `ACTIVATE_JOB_LOCK_MS` and `PUBLISH_MESSAGE_TTL_MS` (see [Testing: The Harness Picks Its Own Timings](testing.md#the-harness-picks-its-own-timings)).

#### `NoJobAvailable` Is Now `NoJobsAvailable`

`Busybee::Testing::NoJobAvailable` still works, as an alias. Both now sit under a new `Busybee::Testing::Error` base.
