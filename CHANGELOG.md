# Changelog

## Unreleased

Lifecycle hooks for jobs, workers and gRPC calls, with testing helpers to match, and a guide to operating busybee.

### New Features:

- **Lifecycle Hooks** – Attach your own code to every moment of a job, a worker and each gRPC call, wired into whichever APM or error reporter you run (Datadog, New Relic, Sentry and the like):
  - Ready-made `context_tags` for metric labels and `logging_context` for structured logs
  - Filters that register a hook only for the cases you care about, such as failed jobs or one worker class
  - Gate a job before `perform`, or rewrite an outbound request in `before_call`
  - A broken observer is logged, never breaks job processing

- **Testable Hooks** – Put every hook you register under test, with no Zeebe and no network:
  - `execute_worker` fires them in production order
  - `fire_busybee_hooks` fires one moment's hooks
  - `build_test_client` is a real `Busybee::Client` you program with `client.on`

- **Every Job Its Own Rails Unit of Work** – Each job runs inside your Rails app's executor, as a request does, with fresh `Current` attributes and the query cache on, in your specs too

- **Stops With a Deadline** – A hook that never returns can't hold a deploy hostage: once `perform` finishes, a stop waits at most `Busybee.shutdown_wait_timeout` (default 20 seconds), then `busybee` exits

- **Dropped Connections Can't Stall a Stream** – HTTP/2 keepalive pings (`Busybee.grpc_keepalive_interval`, `grpc_keepalive_timeout`) surface a silently dropped connection as a gateway error, so your orchestrator's restart reconnects the worker

- **Choose What Counts as Backpressure** – `Busybee.backpressure_statuses` (default `[:resource_exhausted]`) names the gRPC statuses that make polling and hybrid workers back off and retry

- **Logs With Context** – JSON lines carry the `logging_context` of their job, worker or call, and a worker falling behind names each job that starts past its `job_timeout`

- **Durations, Written However Reads Best** – Milliseconds, an `ActiveSupport::Duration` (`30.seconds`) or a numeric String from `ENV`, everywhere a duration goes, with a warning for one that looks like a units slip

- **Worker YAML That Reads Your Environment** – `config/busybee.yml` runs through ERB first, so one file serves every deployment

- **The Client, Right From `perform`** – `client` makes any other gRPC call from inside your worker

- **Strict Output Validation** – A worker's result must match its `output` declarations, checked inside your `around_perform` middleware, so a broken contract rolls back its transaction

- **Wait for Every Job a Step Creates** – `activate_jobs(type, expected: 3)` waits until all three are in hand, so no `sleep` before activating

- **Camunda Business IDs** – Start and correlate process instances by your own identifier, such as an order number: Camunda's [business ID](https://docs.camunda.io/docs/components/concepts/process-instance-creation/#business-id), from `start_instance(…, business_id:)` on 8.9+, and from messages, jobs and the client on 8.10+

- **Job Priority** – Let urgent work go first (Camunda 8.10+): read `job.priority`, and change it with `update_priority` or `client.update_job_priority`

- **A Guide to Operating Busybee** – `docs/operating.md` covers logs, exit statuses, shutdown timing, health probes and troubleshooting for the `busybee` command

- **Runs on Ruby 4.0 and Camunda 8.9 and 8.10** – Tested on every change against Ruby 3.2 through 4.0, Rails 7.0 through 8.1 and without Rails, and self-managed Camunda 8.8, 8.9 and 8.10

### Bug Fixes:

- **Failed Jobs Honor Their BPMN Retries** – A job failed from `perform`, by `fail!` or by the testing helper `and_fail` comes back until its BPMN `retries` run out, instead of raising an incident on the first failure
- **Hybrid Workers Pick Up Jobs That Come Back** – Hybrid workers poll for their whole run, backing off up to `max_poll_backoff` when idle, so they still get a job whose lease lapsed, which Camunda 8.8.15 and later hand only to a poll
- **Workers Ride Out Gateway Backpressure** – `RESOURCE_EXHAUSTED` makes a polling or hybrid worker back off and retry instead of crashing it and its siblings
- **Every Delay and Batch Matches What You Configured** – `backpressure_delay` waits milliseconds, not seconds, and `fail_job_backoff`, a `Duration` of any length and `Busybee.default_max_jobs` take effect as set
- **A Deploy's Shutdown Stays Graceful** – An error during a stop is logged instead of raised as a crash, and a job that lands as the stop begins is handed back instead of waiting out its `job_timeout`
- **A Worker That Can't Go On Takes Its Process Down** – In a multi-worker process it stops its siblings too, so your orchestrator replaces the process
- **`shutdown_on` Catches the Errors ActiveRecord Wraps** – An error matches through its `cause` chain, so `shutdown_on PG::ConnectionBad` stops the worker whichever ActiveRecord error wraps it
- **Rails and Environment Settings Apply as Written** – `"false"` turns a toggle off, an empty environment variable counts as unset, and the Railtie works whichever of busybee and Rails is required first
- **A Bad Setting Stops `busybee` at Start, Saying Why** – A bad config file, flag or YAML value, or a Rails app that fails to boot, is logged and exits with status 1, instead of leaving a worker that polls for nothing
- **Workflow Specs Check What You Meant** – Job matchers accept a Regexp or any RSpec matcher, and nested `with_process_instance` blocks each clean up their own instance
- **Credentials and Tokens Work as Documented** – `Credentials::TLS` and its siblings load with `require "busybee"`, and on ActiveSupport 7.0 an OAuth token refreshes by its `expires_in`
- **Processes Named in Any Language Deploy** – BPMN with umlauts, accents or Modeler's typographic quotes deploys from the client and the testing module
- **JSON Logs Work on json 3 Without Rails** – A service on ActiveSupport 8.0 or older with json 3 gets its JSON log lines

### Breaking Changes:

[Upgrading from v0.3 to v0.4](docs/upgrading.md#upgrading-from-v03-to-v04) says what to do about each.

- **Strict Output Validation Is On by Default** – An undeclared output raises `Busybee::UndeclaredOutput`, unless you opt out with `strict_outputs false` or `Busybee.default_strict_outputs = false`
- **`complete!` Checks Required Outputs** – Called from inside a worker, it raises `Busybee::MissingOutput` for a missing required output, as automatic completion always has
- **Three More Names Are Taken by the Worker** – An input named `client`, `worker_name` or `update_priority` needs `accessor_name:`
- **Every Error From `perform` Fails the Job** – `fail_job_on_error` is gone: rescue inside `perform` to resolve a failure your way
- **An Ordinary `rescue` Can't Swallow a Shutdown** – `Busybee::Worker::Shutdown` is no longer a `StandardError` or a `Busybee::Error`
- **Duration Settings Renamed So Each One Names What It Sets** – `grpc_retry_delay`, `default_job_timeout`, `default_polling_request_timeout` and `fail_job_backoff`
- **Stricter Checks on What You Pass In** – A negative duration, `backpressure_delay 0`, a misspelled `log_format`, an unknown `config.x.busybee` key and the like now raise, naming the value
- **Accepted Configuration Values Have One Home** – `Busybee::Configure::VALID_CREDENTIAL_TYPES`, `VALID_LOG_FORMATS` and `VALID_WORKER_MODES`, all Symbols
- **`busybee` Flags Give Way to Your App's Own Configuration** – `--cluster-address`, `--worker-name` and `--log-format` apply only where your app sets nothing
- **Log Lines Reworded to Name Their Job or Worker** – Check any alert or query that matches on busybee's text
- **Testing Helpers Go Only Where You Ask for Them** – Tag specs `:busybee`, or include `Busybee::Testing::Helpers` yourself
- **Workflow Tests Work Only Their Own Instance's Jobs** – Accept others with `busybee_foreign_jobs: :accept`
- **`execute_worker` Hands Back the Job** – A failure comes back as a failed job with its error on `job.error`, so assert `be_complete` or `be_failed`
- **`build_test_job` Hands Back a Real Job, and a Real Client With It** – Field types are checked, and `client:` supplies your own
- **Workflow Test Helpers Return and Raise What They Name** – `activate_jobs` returns an Array, `assert_process_completed!` raises `ProcessStillRunning`, and `have_activated` is gone
- **Testing Helpers Take New Arguments and Timings:**
  - `publish_message(vars:, ttl:)`, and `zeebe_available?(wait:)` in seconds
  - `set_variables` no longer sets local variables by default
  - The helpers' own `Busybee::Testing::*_MS` timings, not `Busybee.default_polling_request_timeout`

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


