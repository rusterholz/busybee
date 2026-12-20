# Changelog

## Unreleased

Instrumentation hooks for every job, worker and gRPC call, with testing helpers to match, structured logs, and a guide to operating busybee in production.

### New Features:

- **Lifecycle Hooks** – Attach your own code to every moment of a job, a worker and each gRPC call, as middleware or observation, wired into whichever APM or error reporter you run (Datadog, New Relic, Sentry and the like):
  - Fourteen hooks, each handed a lifecycle object with ready-made `context_tags` for metric labels and `logging_context` for structured logs
  - Filters register a hook only for the cases you care about, such as failed jobs or one worker class; a filter that could never fire is refused at boot
  - Gate a job before `perform` by resolving it from a hook, or rewrite an outbound request in `before_call` to scrub sensitive data or add correlation ids
  - Job and worker hooks close their brackets on every graceful shutdown, so gauges stay true across a deploy, and a broken observer is logged without breaking job processing

- **Every Job Its Own Rails Unit of Work** – In a Rails app, each job runs inside your app's executor, as a request does, with fresh `Current` attributes and the query cache on, in your specs too

- **Stops With a Deadline** – A hook that never returns can't hold a deploy hostage: once `perform` finishes, a worker's stop gets `Busybee.shutdown_wait_timeout` (default 20 seconds), then the `busybee` command logs which worker it gave up on and exits

- **Dropped Connections Can't Stall a Stream** – HTTP/2 keepalive pings (`Busybee.grpc_keepalive_interval`, `grpc_keepalive_timeout`) surface a silently dropped connection as a gateway error, so the worker stops and your orchestrator's restart reconnects it

- **Choose What Counts as Backpressure** – `Busybee.backpressure_statuses` (default `[:resource_exhausted]`) names the gRPC statuses that make polling and hybrid workers back off and retry

- **Structured Logs** – Every line follows your `log_format` and starts with `[busybee]`; JSON lines carry the `logging_context` of their job, worker or call, a worker falling behind names each job that starts past its `job_timeout`, and a forced shutdown says how many jobs it dropped

- **A Failed Job Comes Back for Its Remaining Retries** – A job that fails is tried again until its BPMN `retries` run out, instead of raising an incident on the first failure (see Breaking Changes)

- **Durations, Written However Reads Best** – Every duration in configuration, client calls and the worker DSL takes milliseconds, an `ActiveSupport::Duration` (`30.seconds`) or a numeric String from `ENV`, and a value that looks like a units slip (`default_message_ttl = 30`) logs a warning

- **Worker YAML That Reads Your Environment** – `config/busybee.yml` runs through ERB first, so one file serves every deployment

- **The Client, Right From `perform`** – `client` makes any other gRPC call from inside your worker

- **Strict Output Validation** – A worker's result must match its `output` declarations, checked inside your `around_perform` middleware, so a result that breaks the contract rolls back a transaction instead of committing it

- **Testable Hooks** – Put every hook you register under test with no Zeebe and no network: `execute_worker` fires them in production order, `fire_busybee_hooks` fires one moment's, and `build_test_client` is a real `Busybee::Client` you program with `client.on`

- **Wait for Every Job a Step Creates** – `activate_jobs(type, expected: 3)` waits until all three are in hand, so no `sleep` before activating

- **Camunda Business IDs** – Start and correlate process instances by an identifier from your own domain (an order number, say): set Camunda's [business ID](https://docs.camunda.io/docs/components/concepts/process-instance-creation/#business-id) with `start_instance(…, business_id:)` (8.9+), or from a message, a job or the client (8.10+)

- **Job Priority** – Let urgent work go first (Camunda 8.10+): read a job's priority with `job.priority` and change it with `update_priority` or `client.update_job_priority`; it orders the jobs a poll fetches, in polling and hybrid workers alike, while a job stream delivers each job as it's created

- **A Guide to Operating Busybee** – `docs/operating.md` covers logs, exit statuses, shutdown timing, health probes and troubleshooting for the `busybee` command, and the RubyGems page links the docs for the version you run

- **Runs on Ruby 4.0 and Camunda 8.9 and 8.10** – Tested on every change against Ruby 3.2 through 4.0, Rails 7.0 through 8.1 and without Rails, and self-managed Camunda 8.8, 8.9 and 8.10

### Bug Fixes:

- **Hybrid Workers Pick Up Jobs That Come Back** – On recent Camunda patches (8.8.15 and later, every 8.9 and 8.10), a job whose lease lapsed or that a busy stream couldn't take goes only to a worker that polls, so hybrid workers now poll for their whole run, backing off up to `max_poll_backoff` (one request a minute by default) when idle
- **Workers Ride Out Gateway Backpressure** – `RESOURCE_EXHAUSTED` makes a polling or hybrid worker back off and retry instead of crashing it and its siblings
- **Every Delay and Batch Matches What You Configured** – `backpressure_delay` waits milliseconds, not seconds; failures send the worker's `fail_job_backoff`; a `Duration` keeps its length, sub-second ones included; `with_each_job` fetches `Busybee.default_max_jobs`
- **A Deploy's Shutdown Stays Graceful** – A gateway error or unhealthy declaration during a stop is logged instead of raised as a crash; a backoff, or a stream still connecting, ends as the stop arrives; a job that lands as the stop begins is handed back, not left for its `job_timeout`
- **A Worker That Can't Go On Takes Its Process Down** – In a multi-worker process, a worker whose stream ends, whose gateway is unreachable, or that dies of an error outside `StandardError` stops its siblings, so your orchestrator replaces the process
- **`shutdown_on` Catches the Errors ActiveRecord Wraps** – An error matches through its `cause` chain, so `shutdown_on PG::ConnectionBad` stops the worker whichever ActiveRecord error wraps it
- **Rails and Environment Settings Apply as Written** – The Railtie loads whichever of busybee and Rails is required first and leaves settings it doesn't mention alone; `"false"` turns a toggle off, an empty environment variable counts as unset, and a configured cluster address wins over `CLUSTER_ADDRESS`
- **A Bad Setting Stops `busybee` at Start, Saying Why** – A bad YAML value, a config file that's missing or doesn't parse, a refused `--log-format` or `--worker-mode`, or a Rails app that fails to boot is logged and exits with status 1, instead of leaving a worker that polls for nothing
- **Workflow Specs Check What You Meant** – Job matchers accept a Regexp or any matcher; nested `with_process_instance` blocks each clean up their own instance; `not_to have_available_jobs` raises any error but `NoJobsAvailable`; `update_timeout(5.minutes)` asks for five minutes
- **Credentials and Tokens Work as Documented** – `Credentials::TLS.new(...)` and its siblings work after `require "busybee"`, and on ActiveSupport 7.0 an OAuth token refreshes by its `expires_in` instead of being kept for 50 minutes
- **Processes Named in Any Language Deploy** – BPMN with umlauts, accents or Modeler's typographic quotes deploys from the client and the testing module
- **JSON Logs Work on json 3 Without Rails** – A service on ActiveSupport 8.0 or older with json 3 gets its JSON log lines

### Breaking Changes:

Each has its own entry, with what to do, in [Upgrading from v0.3 to v0.4](docs/upgrading.md#upgrading-from-v03-to-v04).

- **Failed Jobs Retry Before an Incident** – `fail!` without `retries:`, an error from `perform` and the testing helper `and_fail` send one fewer retry than the job has, so make `perform` safe to run again, or pass `retries: 0`
- **Strict Output Validation Is On by Default** – An undeclared output raises `Busybee::UndeclaredOutput`, and a `complete!` from inside a worker missing a required output raises `Busybee::MissingOutput`; opt out with `strict_outputs false` or `Busybee.default_strict_outputs = false`
- **Worker Classes Refuse Ambiguous Declarations at Load** – `required:` takes only `true` or `false`; `shutdown_on` and `Busybee.shutdown_on_errors` take only `StandardError` subclasses other than `Busybee::Worker::Shutdown` and `Busybee::GRPC::Error`; `client`, `worker_name` and `update_priority` need `accessor_name:`
- **`fail_job_on_error` Is Gone: Every Failure Is Reported** – Rescue inside `perform` to resolve a failure your way
- **An Ordinary `rescue` Can't Swallow a Shutdown** – `Busybee::Worker::Shutdown` is no longer a `StandardError` or a `Busybee::Error`
- **Duration Settings Renamed So Each One Names What It Sets** – `grpc_retry_delay`, `default_job_timeout`, `default_polling_request_timeout` and `fail_job_backoff`
- **Durations Refuse a Negative, and a Zero Where It Would Mean No Wait at All** – Including `job.update_timeout` and `Client#update_job_timeout`
- **A Configuration Typo Raises, Naming It** – A misspelled `credential_type` or `log_format`, or a `config.x.busybee` key busybee doesn't read, raises `ArgumentError` instead of being ignored
- **Accepted Configuration Values Have One Home** – `Busybee::Configure::VALID_CREDENTIAL_TYPES`, `VALID_LOG_FORMATS` and `VALID_WORKER_MODES`, all Symbols
- **`busybee` Flags Give Way to Your App's Own Configuration** – `--cluster-address`, `--worker-name` and `--log-format` apply only where your app sets nothing
- **Log Lines Reworded to Name Their Job or Worker** – Check any alert or query that matches on busybee's text
- **Testing Helpers Go Only Where You Ask for Them** – Tag specs `:busybee`, or include `Busybee::Testing::Helpers` yourself
- **Workflow Tests Work Only Their Own Instance's Jobs** – Accept others with `busybee_foreign_jobs: :accept`
- **`execute_worker` Hands Back the Job** – A failure comes back as a failed job with its error on `job.error`, so assert `be_complete` or `be_failed`; only an error that would stop the worker still raises
- **`build_test_job` Hands Back a Real Job, and a Real Client With It** – Field types are checked; pass `client:` to supply your own
- **Workflow Test Helpers Return and Raise What They Name** – `activate_jobs` returns an Array, `assert_process_completed!` raises `ProcessStillRunning`, and `have_activated` is gone
- **Testing Helpers Take New Arguments and Timings** – `publish_message(vars:, ttl:)`, `zeebe_available?(wait:)` in seconds, `set_variables` not local by default, and the helpers' own `Busybee::Testing::*_MS` timings

## v0.3.0 (2026-03-13)

Worker Pattern Framework and CLI, with testing helpers and YAML configuration support.

### New Features:

- **Worker Pattern** (`Busybee::Worker`) – Define job handlers as Ruby classes with a clean DSL:
  - Declarative inputs (`variable`, `header`) and outputs with type hints, defaults, and validation
  - Accessor methods for inputs – use `order_id` directly in `perform` instead of `variables[:order_id]`
  - Automatic job completion on success and failure reporting on exception (`complete_job_on_success`, `fail_job_on_error`)
  - Manual lifecycle control via `complete!`, `fail!`, `throw_bpmn_error!` for complex flows
  - Configurable `shutdown_on` for exceptions that should trigger graceful process shutdown (e.g., `PG::ConnectionBad`)
  - Per-worker configuration via DSL (`worker_mode`, `polling`, `streaming`, `job_timeout`, `backoff`, `backpressure_delay`)

- **CLI** (`bundle exec busybee`) – Run workers as long-lived processes:
  - Positional args: `busybee Worker1 Worker2 Worker3`
  - YAML config: `busybee --config config/busybee.yml`
  - Flags: `--worker-mode`, `--log-format`, `--worker-name`, `--cluster-address`
  - Automatic Rails environment loading (skip with `BUSYBEE_SKIP_RAILS=1`)
  - Graceful shutdown on INT/TERM/QUIT; force shutdown on second signal

- **Three Worker Modes:**
  - **Polling** – long-polls the Zeebe gateway for available jobs
  - **Streaming** – persistent gRPC stream for lowest-latency job delivery, with optional in-memory buffer and throttle
  - **Hybrid** (default) – combines streaming with polling to handle both new jobs and pre-existing backlogs while still guaranteeing sequential execution

- **Multiple Workers:** – run multiple worker classes in a single process, each in its own thread with independently-resolved configuration

- **YAML Configuration** – define workers and per-worker configuration in a config file. Top-level settings apply to all workers; per-worker overrides take precedence

- **Worker Testing Helpers:**
  - `execute_worker(WorkerClass, variables: {...})` – run a worker's full lifecycle against a test job without Zeebe
  - `build_test_job(variables: {...})` – construct a test job backed by a stub client for state inspection
  - RSpec matchers: `complete_job(job)`, `fail_job(job)`, `throw_bpmn_error_on(job)` with chainable assertions (`.with_vars`, `.with_error`, `.with_code`)

## v0.2.0 (2026-02-05)

Production-ready Client API with Rails integration.

### New Features:

- **Client Class** (`Busybee::Client`) - a Ruby-idiomatic wrapper around the Zeebe gRPC API:
  - Pluggable authentication with four credential types: `Insecure`, `TLS`, `OAuth`, and `CamundaCloud`
    - Automatic credential type detection from parameters
  - Almost all GRPC operations, including `deploy_process`, `start_instance`, `cancel_instance`, `publish_message`, `broadcast_signal` `set_variables`, `resolve_incident`, `complete_job`, `fail_job`, `throw_bpmn_error`, `update_job_retries`, `update_job_timeout`
  - Two job activation methods: `with_each_job` (long-polling), and `open_job_stream` (continuous stream) with Enumerable wrapper class
  - Rich wrapper class (`Busybee::Job`) for activated jobs:
    - `variables` and `headers` with indifferent access (string or symbol keys)
    - Status tracking (`:ready`, `:complete`, `:failed`) to prevent double-completion
    - Action methods: `complete!`, `fail!`, `throw_bpmn_error!`
  - Variable serialization handles ActiveRecord or other custom objects

- **Rails Integration** - Automatic configuration from `config.x.busybee.*`, works seamlessly with Rails secrets
  - Defaults to using Rails logger
  - Structured logs with a `[busybee]` prefix, supporting text or JSON modes

- **Testing::Helpers:**
  - Now uses `Busybee.cluster_address` instead of `Busybee::Testing.address`, which has been removed
  - Was refactored for namespace safety and some methods are no longer accessible within specs

## v0.1.0 (2025-12-29)

Initial public release with foundational components for testing BPMN workflows.

### New Features:

- **Testing Module** (`Busybee::Testing`) - RSpec helpers and matchers for testing BPMN workflows against Zeebe:
  - `deploy_process` - Deploy BPMN files with optional unique IDs for test isolation
  - `with_process_instance` - Create process instances with automatic cleanup
  - `activate_job` / `activate_jobs` - Activate jobs for assertions
  - `publish_message` - Trigger message catch events
  - `set_variables` - Update process variables
  - `assert_process_completed!` - Verify workflow completion
  - `ActivatedJob` fluent API with `expect_variables`, `expect_headers`, `and_complete`, `and_fail`, `and_throw_error_event`
  - RSpec matchers: `have_activated`, `have_received_variables`, `have_received_headers`

- **GRPC Layer** (`Busybee::GRPC`) - Generated protocol buffer classes from the Zeebe 8.8 proto definition for direct Zeebe API access

## v0.0.1 (2025-12-03)

- Initial development, not released


