# Changelog

## Unreleased

Instrumentation hooks for every job, worker and gRPC call, with testing helpers to match, structured logs, and a guide to operating busybee in production.

### New Features:

- **Lifecycle Hooks** – Attach your own code to every moment of a job, a worker and each gRPC call, as middleware or observation, wired into whichever APM or error reporter you run (Datadog, New Relic, Sentry and the like):
  - Job hooks: `on_job_activated`, `around_job_execution`, `on_job_executed`, `on_job_not_executed`; around your own code: `before_perform`, `around_perform`, `after_perform`
  - Worker hooks: `on_worker_started`, `on_worker_stop_requested`, `on_worker_stopping`, `on_worker_shutdown`
  - Call hooks: `before_call`, `around_call`, `after_call`, around every gRPC call
  - Each hook receives a lifecycle object (status, counters, timestamps, durations), with two ready-made projections: `context_tags` for metric labels, `logging_context` for structured logs
  - `perform.call` returns the job's result to every around hook (`perform`'s own return value, whatever it is, for a `complete_job_on_success false` worker), and `continue.call` the call's response; calling either again warns and returns the first outcome, without running the work twice
  - Declare the worker unhealthy from any hook with `raise Busybee::Worker::Shutdown`; `shutdown_on` escalates from job hooks, `Busybee.shutdown_on_errors` from call hooks
  - Any other `StandardError` from an observing hook is logged and swallowed, so one broken observer can't break job processing or shutdown

- **Hook Filters, Checked at Boot** – Register a hook only for the cases you care about, such as failed jobs:
  - Match lifecycle attributes by literal, Regexp, Class or Module, or an array of them; Strings and Symbols match alike
  - `worker_class: BillingWorker` covers its subclasses too, and a Module every class that includes it; a name, as in `worker_class: "BillingWorker"`, matches that class alone
  - A filter that could never fire is refused at boot, with the reason

- **Call Hooks That Shape the Request** – Rewrite an outbound request in `before_call`, once for every call of its kind: scrub sensitive error messages, adjust retries, add correlation ids:
  - A sent request is sealed, so `after_call` reports exactly what the engine received; retries carry your rewrites
  - A client call from inside a call hook raises `Busybee::ReentrantCall`

- **Perform Hooks That Follow Your Code** – `before_perform`, `around_perform` and `after_perform` belong to your `perform`; none fires on a job settled before `perform` is attempted:
  - `after_perform` runs however the attempt turned out, after automatic completion or failure
  - An error from any of the three takes the path an error from `perform` takes

- **Short-Circuit a Job From a Hook** – Resolve a job from any job hook with `complete!`, `fail!` or `throw_bpmn_error!`, and busybee skips `perform` and automatic completion or failure:
  - Gate jobs from `before_perform`: once one gate resolves the job, the `before_perform` hooks registered after it are skipped, so several gates never trip over each other
  - Your `around_perform` middleware never checks out a resource for a job a gate turned away
  - Your middleware keeps calling `perform.call` as always; `on_job_activated`, `around_job_execution` and `on_job_executed` still bracket the job
  - The `info` line reporting the skipped `perform` says when perform hooks were skipped with it
  - Resolving an already-resolved job still raises `Busybee::JobAlreadyHandled`

- **Shutdowns Your Instrumentation Can Count On** – Job and worker brackets close on every graceful shutdown, so gauges stay true across a deploy:
  - `on_job_not_executed` fires for a job handed back unworked; exactly one of it and `on_job_executed` fires per activated job, unless the stop is abandoned at `shutdown_wait_timeout`
  - Every worker that starts fires each of the four worker moments exactly once, unless its stop is abandoned at `shutdown_wait_timeout`, with `on_worker_stop_requested`, `on_worker_stopping` and `on_worker_shutdown` in that order
  - An escalation from `on_worker_stop_requested`, `on_worker_stopping` or `on_worker_shutdown` is recorded on `on_worker_shutdown`'s `status.error` while the shutdown finishes
  - An error arriving once a graceful stop is under way lets that stop finish; one other than a `StandardError` or a `Shutdown` makes the `busybee` command exit with status 1
  - A forced stop, a stop that outlives `shutdown_wait_timeout`, or an error other than a `StandardError` or a `Shutdown` may skip hooks to get out fast

- **Every Job Its Own Rails Unit of Work** – In a Rails app, each job runs inside your app's executor, the way a request does: it starts with fresh `Current` attributes and the query cache on, so a tenant your middleware sets lasts for that job alone
  - Your specs see the same: `execute_worker` and `fire_busybee_hooks` run inside the executor too

- **Choose What Counts as Backpressure** – `Busybee.backpressure_statuses` (default `[:resource_exhausted]`) names the gRPC statuses that make polling and hybrid workers back off for `backpressure_delay` and retry

- **Stops With a Deadline** – A hook that never returns can't hold a deploy hostage: once `perform` finishes, a worker's stop gets `Busybee.shutdown_wait_timeout` (default 20 seconds), teardown hooks included:
  - Past it, the `busybee` command logs which worker it gave up on and where, then exits with the status the stop's reason gives; `at_exit` handlers run, unless a hook catches that exit and is still running 5 seconds later
  - Busybee's own work handing jobs back doesn't count toward it; your hooks' time there does
  - A multi-worker process stops taking jobs on every worker as soon as any worker's stop begins, leaving each only the `perform` it has in progress
  - Also `config.x.busybee.shutdown_wait_timeout` and top-level YAML

- **Dropped Connections Can't Stall a Stream** – HTTP/2 keepalive pings surface a silently dropped connection as a gateway error within about one interval plus one timeout (65 seconds at the defaults), so the worker stops and your orchestrator's restart reconnects it, instead of waiting on a dead stream forever:
  - Calls with no deadline, such as completing or failing a job, end the same way
  - On by default; tune with `Busybee.grpc_keepalive_interval` (45 seconds) and `Busybee.grpc_keepalive_timeout` (20 seconds), or set both to `false`

- **Structured Logs** – Every line follows your `log_format` and starts with `[busybee]`, so one parser handles them all:
  - JSON lines carry the `logging_context` of their job, worker or call, an error's `error_class` and `error_message`, and a `time` field
  - Worker starts and stops and job outcomes log at `info`, activations at `debug`
  - A logger that fails to write leaves your workers running and reports on stderr
  - Existing lines were reworded to name their job or worker; check any patterns you match on

- **Durations, Written However Reads Best** – Every duration in configuration, client calls and the worker DSL takes milliseconds as a number, an `ActiveSupport::Duration` (`30.seconds`), or a numeric String for `ENV`-sourced config:
  - Fractions are kept, so `buffer_throttle: 0.1` means what it says
  - A `Duration` reaches the wire and the worker's backoff at its true length

- **Worker YAML That Reads Your Environment** – `config/busybee.yml` runs through ERB first, as Rails' own YAML does, so one file serves every deployment: `max_jobs: <%= ENV.fetch("BUSYBEE_MAX_JOBS", 25) %>`

- **A Warning When a Duration Looks Like a Units Slip** – A setting such as `default_message_ttl = 30` logs a warning suggesting `30000` or `30.seconds` (in YAML, `30000`), and still applies your value

- **A Failed Job Comes Back for Its Remaining Retries** – When `perform` raises, or a worker or hook calls `fail!` without `retries:`, busybee sends one fewer retry than the job has, down to 0, so the job is tried again until its BPMN `retries` run out instead of raising an incident on the first failure; pass `retries:` to set the count yourself. `Client#fail_job` without `retries:` still sends 0

- **A Warning When a Job Starts Past Its Lease** – A worker logs `Starting <type> job #<key> <N> ms past its <M> ms job_timeout` for a job that waited longer than its `job_timeout`, behind its polled batch or in the buffer, so a worker falling behind its jobs shows in your logs; the job still runs

- **The Client, Right From `perform`** – `client` (delegating to `job.client`) makes any other gRPC call from inside your worker

- **Strict Output Validation** – A worker's outputs must match its `output` declarations; an undeclared key raises `Busybee::UndeclaredOutput`:
  - Opt out with `strict_outputs false` per worker or `Busybee.default_strict_outputs = false`
  - On by default (see Breaking Changes)
  - Checked as `perform` returns, inside your `around_perform` middleware, so a result that breaks the contract (`MissingOutput` included) rolls back a transaction middleware instead of committing it

- **Testable Hooks** – Put every hook you register under test, with no Zeebe and no network:
  - `execute_worker` runs your worker's full lifecycle, so its hooks fire in production order
  - `fire_busybee_hooks` fires one moment's hooks, filters included; `without_busybee_hooks` (or `without_busybee_hooks:` metadata) subtracts them; `isolate_busybee_hooks` keeps a spec's registrations from leaking
  - `start_test_worker` holds a worker open to test its lifecycle
  - `build_test_client` is a real `Busybee::Client` with an in-process transport: every call but opening a job stream succeeds until you program it with `client.on`; read what was sent with `client.received`
  - `build_test_worker_status` and `build_test_call` build the other carriers; `build_test_job` adds `worker_class:` (whose job type it takes unless you pass `type:`), `worker_status:`, `source:`, `buffered:`, `status:`, `error:` (the exception a failed job carries) and `key:`

- **Wait for Every Job a Step Creates** – `activate_jobs(type, expected: 3)` waits until all three are in hand, so no `sleep` before activating:
  - `max_jobs:` succeeds with fewer, none included
  - Shortfalls raise `Busybee::Testing::NoJobsAvailable` (formerly `NoJobAvailable`, which still works), under a new `Busybee::Testing::Error` base

- **Camunda Business IDs** – Access to Camunda's [business ID](https://docs.camunda.io/docs/components/concepts/process-instance-creation/#business-id), a process instance's identifier from your own domain (an order number, say) that you can search by:
  - Set it as an instance starts: `start_instance(…, business_id:)` (Camunda 8.9+), or `publish_message(…, business_id:)` to a message start event (8.10+)
  - Assign it later: `job.process_instance_business_id ||= order.number` rides along with the job's completion and is dropped if the job fails, and `client.assign_business_id` or `client.complete_job(…, business_id:)` set it on a running instance (8.10+)
  - Read it with `job.process_instance_business_id`, and hand one to your worker specs with `build_test_job(process_instance_business_id:)`
  - On 8.10, a message published with a business ID correlates only to instances with that ID; 8.8 and 8.9 drop the field, so the message reaches any instance waiting with its correlation key

- **Job Priority** – Let urgent work go first (Camunda 8.10+):
  - `job.priority` reads the priority a BPMN task gave its job, `0` from an older gateway
  - `update_priority` in a worker, `job.update_priority` or `client.update_job_priority` changes it, and a job that's retried keeps its new priority
  - `build_test_job(priority:)` hands one to your worker specs

- **A Guide to Operating Busybee** – `docs/operating.md` covers logs, exit statuses, shutdown timing, health probes and troubleshooting for the `busybee` command

- **Runs on Ruby 4.0 and Camunda 8.9 and 8.10** – Tested on every change against:
  - Ruby 3.2, 3.3, 3.4 and 4.0
  - Rails 7.0 through 8.1, and without Rails
  - Self-managed Camunda 8.8, 8.9 and 8.10

- **Docs for the Version You Run** – The RubyGems page links the docs for your installed version (`documentation_uri`); the gem no longer ships them

### Bug Fixes:

- **Hybrid Workers Pick Up Jobs That Come Back** – On Camunda 8.8.15 and later (also 8.7.24 and 8.6.37 onward, and every 8.9 and 8.10), a job whose `job_timeout` lapsed, or that the engine couldn't deliver to a busy stream, goes only to a worker that polls; hybrid workers now poll for their whole run, so those jobs get worked instead of waiting:
  - A poll goes out only once the buffer is empty: at once after one that found jobs, otherwise after 1 second, then 2, 4 and so on up to `max_poll_backoff` (default 60 seconds), so an idle worker sends about one request a minute
  - Set it with `polling max_poll_backoff:`, YAML, `Busybee.default_max_poll_backoff` or `config.x.busybee.default_max_poll_backoff`
  - A warning names the worker when its polls keep finding jobs its stream didn't bring, so a stream that may have dropped shows in your logs
  - Streaming workers still don't poll: give a job type they serve at least one polling or hybrid worker
- **Workers Survive Gateway Backpressure** – `RESOURCE_EXHAUSTED` no longer crashes a polling or hybrid worker and its siblings; it arrives as a `Busybee::GRPC::Error`, and the worker backs off and retries
  - `Client#with_each_job` raises `Busybee::GRPC::Error` for every gateway status, as documented
  - A hybrid worker keeps working jobs from its stream while it backs off, including one started under backpressure
- **Backoff and Retry Delays Wait the Length You Configured** – `backpressure_delay` waits milliseconds, not seconds; `grpc_retry_delay` and `buffer_throttle` honor a `Duration`; a sub-second `Duration` no longer rounds to zero
- **A Failed Job Waits the Backoff You Configured** – Automatic failures and `fail!` (from `perform` or a hook) now send the worker's `fail_job_backoff`, YAML top-level and per-worker values included; `fail!` had sent the gem default even over the DSL's. A `backoff:` you pass still wins
- **`with_each_job` Fetches the Batch Size You Configured** – Without `max_jobs:`, it asks for `Busybee.default_max_jobs`, not a fixed 25
- **Extending a Job's Lock in a Test Accepts a Duration** – The testing module's `update_timeout(5.minutes)` asks for five minutes
- **Job Matchers Accept a Regexp or Any Matcher** – In `have_received_variables` and `have_received_headers`
- **Workflow Tests Leave No Instance Behind, Nested or Not** – Each `with_process_instance` cancels its own instance and restores the outer one; `assert_process_completed!` outside one raises `Busybee::Testing::NoCurrentProcessInstance`
- **`not_to have_available_jobs` No Longer Passes on an Error** – Only `NoJobsAvailable` counts as no jobs; any other error raises through
- **A Failing Worker Can No Longer Take a Container Down Quietly** – A worker dying of an error outside `StandardError` in a multi-worker process is logged, stops its siblings and ends the process
- **A Deploy's Shutdown Stays Graceful** – A gateway error or unhealthy declaration during a stop is logged and reported to `on_worker_shutdown`, not raised as a crash; a backpressure backoff ends when a stop arrives; a job that reaches a streaming or hybrid worker as its stop begins is handed back rather than left for its `job_timeout`
- **`shutdown_on` Catches the Errors ActiveRecord Wraps** – An error matches when it, or any error down its `cause` chain, is one you listed, so `shutdown_on PG::ConnectionBad` stops the worker whether ActiveRecord raises `ConnectionNotEstablished` at connect or `ConnectionFailed` mid-query
- **A Streaming Worker Stops Even While It Connects** – A stop that arrives while the job stream opens takes effect at once
- **An Unreachable Gateway Reads as a Gateway Error** – `Client#open_job_stream` raises `Busybee::GRPC::Error`, and the worker stops as `:gateway_error`
- **A Worker Whose Stream Ends Takes the Process Down With It** – In a multi-worker process, the others stop too, so your orchestrator replaces the process
- **A Forced Shutdown Says What It Threw Away** – The forced stop behind a second termination signal logs how many buffered jobs it dropped, and a worker partway through a polled batch that it dropped the rest
- **Rails Settings Apply Whichever Loads First** – The Railtie loads whether busybee or Rails is required first; set `config.x.busybee` in `config/application.rb` or `config/environments/*.rb`, not an initializer
- **Rails Config No Longer Overwrites Settings It Doesn't Mention** – Including `cluster_address`, `worker_name` and a logger set before Rails boots (`nil` included); a blank value counts as unset
- **`"false"` Turns a Toggle Off** – In `config.x.busybee` and YAML's `buffer`, so a value from `ENV` reads as you meant it
- **YAML Settings Are Checked Like Every Other Setting** – A bad `max_jobs`, `buffer_throttle` or duration stops `busybee` at start, naming the setting, instead of a worker that polls for nothing or a 30 ms lock, and a file that's missing or doesn't parse logs why the same way; `polling max_jobs:` in a worker class is checked the same way
- **A Refused `--log-format` or `--worker-mode` Says Which** – `--log-format xml` or `-m pumping` logs `Failed to apply --log-format` (or `--worker-mode`) with the reason, then exits with status 1
- **A Rails App That Fails to Boot Stops the `busybee` Command** – It logs why and exits with status 1; `busybee` logs from its first line, to stdout until your app's logger takes over
- **Empty Environment Variables Count as Unset** – `CLUSTER_ADDRESS`, `BUSYBEE_WORKER_NAME`, `BUSYBEE_CREDENTIAL_TYPE`, the credential variables and `BUSYBEE_SKIP_RAILS`
- **A Configured Cluster Address Wins Over `CLUSTER_ADDRESS`** – `Busybee.cluster_address` or `--cluster-address` takes precedence; `CLUSTER_ADDRESS` still applies when neither is set
- **Credentials Can Be Built by Hand** – `Busybee::Credentials::Insecure`, `TLS`, `OAuth` and `CamundaCloud` are available after `require "busybee"`, so `Credentials::TLS.new(...)` works without a `NameError`
- **OAuth Tokens Refresh When Your Identity Provider Says, on Rails 7.0 Too** – On ActiveSupport 7.0, the first token is refreshed by its `expires_in`, as every later one is, instead of being kept for 50 minutes, so a token issued for five minutes is never sent after it expires
- **Processes Named in Any Language Deploy** – `Client#deploy_process` and the testing module's `deploy_process` accept BPMN with umlauts, accents or the typographic quotes and dashes Modeler writes, instead of raising `Encoding::UndefinedConversionError`; in the testing module, a process id outside ASCII comes back equal to the one in your file, and works as a `uniquify:` id
- **JSON Logs Work on json 3 Without Rails** – A service on ActiveSupport 8.0 or older with json 3 gets its JSON log lines, not a `[busybee] Failed to log …` notice on stderr for each one

### Breaking Changes:

- **Strict Output Validation Is On by Default** – Undeclared output keys raise `Busybee::UndeclaredOutput`; declare them, or add `strict_outputs false`
- **`job.complete!` Checks Required Outputs From Inside a Worker** – A missing required output raises `Busybee::MissingOutput`
- **`required:` Takes Only `true` or `false`** – On `input`, `variable`, `header` and `output`, any other value (`"false"`, `nil`, `1`) raises `Busybee::InvalidWorkerDefinition` when the worker class loads, instead of being read for its truthiness
- **`fail_job_on_error` Is Gone: Every Failure Is Reported** – The declaration raises `NoMethodError` at load; to resolve a failure your way, rescue inside `perform`
- **An Ordinary `rescue` Can't Swallow a Shutdown** – `Busybee::Worker::Shutdown` is no longer a `StandardError` or a `Busybee::Error`, so a `rescue => e` in `perform`, around a client call say, no longer keeps the worker running
- **`shutdown_on` Lists Only What Busybee Doesn't Already Stop For** – `shutdown_on` and `Busybee.shutdown_on_errors` refuse `Busybee::Worker::Shutdown` and `Busybee::GRPC::Error`, raising at configuration; a failing gateway already stops the worker as `:gateway_error`
- **Duration Settings Renamed So Each One Names What It Sets**:
  - `Busybee.grpc_retry_delay_ms` → `Busybee.grpc_retry_delay`
  - `Busybee.default_job_lock_timeout` → `Busybee.default_job_timeout`
  - `Busybee.default_job_request_timeout` → `Busybee.default_polling_request_timeout`
  - Worker DSL and YAML `backoff` → `fail_job_backoff`
  - In Rails, `config.x.busybee.grpc_retry_delay_ms`, `default_job_lock_timeout` and `default_job_request_timeout` log a warning naming the new key; the default applies until you rename them
- **Durations Refuse a Negative, and a Zero Where It Would Mean No Wait at All** – A negative duration raises `ArgumentError` wherever you set it (setters, `config.x.busybee`, the worker DSL, YAML), except Zeebe's own `request_timeout`, so a typo'd sign can't turn a retry delay into an error or backpressure into a tight loop:
  - `0` raises too for `job_timeout`, `backpressure_delay`, `shutdown_wait_timeout` and both keepalive settings (`false` still turns keepalive off), where it would mean a lease, a pause or a grace period of nothing; in specs that skipped the backpressure wait with `0`, use `1`
  - `"-1"` reads as `-1`, so `request_timeout` takes it from `ENV` too
  - `job.update_timeout`, in a worker or on a job from `activate_job`, and `Client#update_job_timeout` check their timeout as `job_timeout` is: `nil`, `0`, a negative or a non-numeric String raises instead of ending the job's lock at once, and `job.update_timeout("120000")` now works
- **A Misspelled `credential_type` or `log_format` Raises** – A value outside the set raises `ArgumentError` naming the valid values, instead of warning and keeping the previous value. Fix the spelling where it's set:
  - `Busybee.credential_type = :tsl` or `log_format = "jsn"` raises where you assign it
  - `config.x.busybee.credential_type` or `log_format` stops the Rails boot, naming the key
  - `BUSYBEE_CREDENTIAL_TYPE` raises when busybee builds its first `Busybee::Client`: as the `busybee` command starts its workers, or in a Rails app, at the app's first client (at boot, if `config.x.busybee` sets credential parameters)
- **Unknown Rails Settings Stop the Boot** – A `config.x.busybee` key Busybee doesn't read, a typo say, raises `ArgumentError` naming it, instead of leaving that setting on its default
- **Accepted Configuration Values Have One Home** – `Busybee::VALID_*`, `Busybee::RuntimeConfig::VALID_*` and `Busybee::Worker::Configuration::VALID_WORKER_MODES` → `Busybee::Configure::VALID_CREDENTIAL_TYPES`, `VALID_LOG_FORMATS`, `VALID_WORKER_MODES`, all Symbols
- **`busybee` Flags Give Way to Your App's Own Configuration** – `--cluster-address`, `--worker-name` and `--log-format` apply only where your app sets nothing
- **Testing Helpers Go Only Where You Ask for Them** – Tag specs `:busybee`, or include `Busybee::Testing::Helpers` everywhere yourself
- **Workflow Tests Work Only Their Own Instance's Jobs** – Other instances' jobs are handed back; accept them with `busybee_foreign_jobs: :accept` or `Busybee::Testing.accepting_foreign_jobs`
- **`activate_jobs` Activates Once, When You Call It, and Returns an Array** – Not an Enumerator; `max_jobs:` takes only a positive Integer
- **`assert_process_completed!` Raises `Busybee::Testing::ProcessStillRunning`** – Instead of `RuntimeError`
- **`have_activated` Is Gone** – Use `activate_job(...).expect_variables(...).and_complete(...)`
- **`build_test_job` Hands Back a Real Job, and a Real Client With It** – A genuine `ActivatedJob` that validates field types; pass `client:` to supply your own
- **`execute_worker` Hands Back the Job** – `perform`'s return value is on `job.result`, a failure's error on `job.error`; your hooks fire too
  - With `complete_job_on_success false`, `job.result` is what your `complete!` sent, nil until it does
- **Testing Helpers Keep Their Own Timings** – `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS`, `ACTIVATE_JOB_LOCK_MS` and `PUBLISH_MESSAGE_TTL_MS`, no longer `Busybee.default_polling_request_timeout`
- **Testing Helper `publish_message` Parameters Renamed** – `variables:` → `vars:`, `ttl_ms:` → `ttl:`
- **Testing Helper `zeebe_available?(timeout:)` Is Now `zeebe_available?(wait:)`** – In seconds
- **Testing Helper `set_variables` Sets Variables the Way `Busybee::Client` Does** – Not local to the scope by default; pass `local: true` to keep them on that scope alone
- **Testing Helper `and_fail` Spends One Retry, as a Worker's `fail!` Does** – `mark_failed`/`and_fail` with no `retries:` sends one fewer than the job has, so the job comes back instead of raising an incident; pass `retries: 0` for the incident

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


