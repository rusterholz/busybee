# Upgrading Busybee

Each section below covers one version hop: what changed in a way your code, configuration or specs may notice, and what to do about it. For everything a release adds, see the [CHANGELOG](../CHANGELOG.md).

## Table of Contents

- [Upgrading from v0.3 to v0.4](#upgrading-from-v03-to-v04)
  - [Stricter Checks on What You Pass In](#stricter-checks-on-what-you-pass-in)
  - [Workers](#workers)
  - [Configuration](#configuration)
  - [Logs](#logs)
  - [Specs](#specs)

## Upgrading from v0.3 to v0.4

Pin the new version in your Gemfile:

```ruby
gem "busybee", "~> 0.4.0"
```

Most of the changes below are loud: the worker class, the configuration or the Rails boot raises, naming what to fix. A few change behavior without raising, so read them even if nothing fails: [failed jobs honoring their retries](#failed-jobs-honor-their-bpmn-retries), [retired Rails keys](#duration-settings-renamed) (they warn, and the default applies), [flags giving way to your app's configuration](#busybee-flags-give-way-to-your-apps-configuration), [reworded log lines](#existing-lines-were-reworded), and in specs, [`execute_worker`](#execute_worker-returns-a-failed-job-instead-of-raising), [`and_fail`](#and_fail-honors-the-jobs-retries) and [`set_variables`](#set_variables-sets-variables-the-way-busybeeclient-does).

### Stricter Checks on What You Pass In

Busybee now refuses some values it used to let pass, such as a negative duration, a misspelled `log_format`, an unknown `config.x.busybee` key or `shutdown_on Exception`. Each raises as soon as busybee reads it, naming the value. If you hit one, check what you meant it to do; if you still think it should work that way, [open an issue](https://github.com/rusterholz/busybee/issues).

### Workers

#### Failed Jobs Honor Their BPMN Retries

A failed job now honors the BPMN task's `retries`: when `perform` raises, or your code calls `fail!` without `retries:`, the engine offers the job again until they run out, so `perform` runs again on each attempt. Where a job must not run twice, set the task's retries to `0` in the BPMN model, or pass `retries: 0` to `fail!` (see [Workers: Automatic Failure](workers.md#automatic-failure-error-handling)).

#### Strict Output Validation Is On by Default

A worker's result may carry only the keys it declares with `output`; any other raises `Busybee::UndeclaredOutput` and fails the job. Declare each key your workers return, or opt out with `strict_outputs false` in the worker or `Busybee.default_strict_outputs = false` (see [Workers: Strict Output Validation](workers.md#strict-output-validation)).

#### `complete!` Checks Required Outputs

`complete!` from inside a worker now checks the worker's `output` declarations, as automatic completion always has: a missing required output raises `Busybee::MissingOutput`. Pass every required output to `complete!`, or declare the output `required: false`.

#### Three More Names Are Taken by the Worker

Workers gained `client`, `worker_name` and `update_priority`, so an input with one of those names raises `Busybee::InvalidWorkerDefinition` when the class loads, as any name already taken by a method does. Give its accessor another name:

```ruby
variable :client, accessor_name: :client_name
```

#### Every Error From `perform` Fails the Job

Every error escaping `perform` is reported to the engine, with no opt-out: `fail_job_on_error` is gone, and declaring it raises `NoMethodError` when the class loads. To resolve a failure your own way, rescue it inside `perform` (see [Workers: Reporting Failures Your Own Way](workers.md#reporting-failures-your-own-way)).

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

#### A Zero `backpressure_delay` Raises

`backpressure_delay` now takes only a positive duration. In specs that skipped the backpressure wait with `0`, use `1`.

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

#### `and_fail` Honors the Job's Retries

`and_fail` without `retries:` now leaves the job its remaining retries, as a worker's `fail!` does, so the job comes back instead of raising an incident. Pass `retries: 0` where your spec expects the incident.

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

It activates once, when you call it, rather than returning an Enumerator.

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
