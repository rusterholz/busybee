# Busybee Internals

This document describes the internal architecture of the busybee gem. It is for maintainers and contributors who need to understand how the pieces fit together.

**Note:** This document is not linked from the README. For development setup, running tests, and release procedures, see [docs/development.md](development.md).

## Architecture Overview

```
exe/
└── busybee                  # CLI executable (thin shim)
lib/busybee/
├── backoff.rb               # Backoff: capped geometric delays, computed, never slept
├── cli.rb                   # CLI entry point: arg parsing, process-wide config, signal handling, runner wiring
├── cli/
│   ├── abort_stop.rb        # CLI::AbortStop: the busybee command giving up on a stop past its deadline
│   ├── load_environment.rb  # Brings the app up alongside busybee; Rails is the one strategy
│   ├── log_formatter.rb     # The CLI's own logger's formatter: stdlib line, or bare JSON
│   ├── stopping.rb          # CLI::Stopping: signals, the forced exit, and who ends a stop
│   └── watchdog.rb          # CLI::Watchdog: ends a stop past its teardown deadline
├── configure.rb             # Validated setters for gem-level config (included into Busybee singleton)
├── client.rb                # Client class - main user-facing API
├── client/                  # Client operation modules + the call seam
│   ├── call.rb              # Per-call hook carrier and execution seam (attempt)
│   ├── call/
│   │   ├── correlation.rb   # Thread-local job/worker seeding (Call.with_job etc.)
│   │   └── timestamps.rb    # Logical span + per-attempt network windows
│   ├── error_handling.rb    # Retry logic and error wrapping
│   ├── job_operations.rb    # complete_job, fail_job, with_each_job, etc.
│   ├── message_operations.rb # publish_message, broadcast_signal
│   ├── process_operations.rb # deploy_process, start_instance, cancel_instance
│   └── variable_operations.rb # set_variables, resolve_incident
├── credentials.rb           # Credentials base class and factory
├── credentials/             # Credential implementations
│   ├── camunda_cloud.rb     # Camunda Cloud OAuth (auto-configured)
│   ├── insecure.rb          # Local development (no TLS)
│   ├── oauth.rb             # Generic OAuth2 client credentials
│   └── tls.rb               # TLS with an optional CA certificate
├── defaults.rb              # Default values (timeouts, retry delays, etc.)
├── durations.rb             # The one home for reading duration input + converting at consumption
├── error.rb                 # Base error class and subclasses
├── grpc.rb                  # GRPC module entry point
├── grpc/                    # Generated protocol buffer classes
│   ├── error.rb             # GRPC::Error wrapper
│   ├── gateway_pb.rb        # Message definitions (generated)
│   └── gateway_services_pb.rb # Service stubs (generated)
├── hooks.rb                 # Hooks module: registration, prefilter matching, invocation
├── hooks/                   # Hook system internals
│   ├── chain.rb             # Builds the nested around-hook lambda chain (propagating + safe forms)
│   ├── filters.rb           # Hooks::Filters: the prefilters' vocabulary, validation and matching
│   ├── metering.rb          # Hooks::Metering: times hook code alone against a meter (a stop's handbacks)
│   └── timing.rb            # Hooks::Timing: stamp pairs and duration math, shared by the three carriers' Timestamps
├── job.rb                   # Job: the authoritative lifecycle object (wraps the protobuf, owns the POROs below)
├── job/                     # Job's typed helper POROs
│   ├── activation.rb        # Receive-time facts: source, buffered, worker, worker_class, worker_status, fail_job_backoff
│   ├── business_id.rb       # The process instance's business ID: the one received, and one staged for complete!
│   ├── context.rb           # Arbitrary cross-hook scratch + cardinality-aware projections
│   ├── error_formatting.rb  # Error message/code formatting (mixed into Job)
│   ├── payload.rb           # Wraps the GRPC ActivatedJob: key, type, variables, headers, retries, deadline
│   ├── resolution.rb        # Outcome: status, result, error trio; resolve_to / set_result / set_error
│   └── timestamps.rb        # Monotonic + UTC lifecycle stamps and duration projections
├── job_stream.rb            # JobStream for streaming job activation
├── logging.rb               # Logging module (text/JSON, thread-safe)
├── railtie.rb               # Rails integration
├── runtime_config.rb        # Operator-specified runtime overrides (CLI/YAML → resolved config)
├── runner.rb                # Runner base class, factory method, shared shutdown logic
├── runner/                  # Runner implementations
│   ├── app_boundary.rb      # Runner::AppBoundary: the host app's wrapper around each piece of user code
│   ├── exit_immediately.rb  # Runner::ExitImmediately (the process-wide fire alarm, pulls_fire_alarm?), RECOVERABLE_ERRORS
│   ├── handback.rb          # Runner::Handback: a job in hand at a stop goes back unworked (handle_shutdown_job)
│   ├── hybrid.rb            # Hybrid runner (Streaming subclass, polls between buffered jobs all run long)
│   ├── multi.rb             # Multi runner (thread pool managing multiple single-worker runners)
│   ├── polled_batches.rb    # Runner::PolledBatches: the kill's discard line for a polled batch (Polling, Hybrid)
│   ├── polling.rb           # Polling runner (with_each_job loop)
│   ├── stopping.rb          # Runner::Stopping: a stop's claim, announcement and reason; fetch loops' gRPC policy
│   ├── stream_watch.rb      # Runner::StreamWatch: Hybrid's count of paused polls finding jobs the stream didn't bring
│   ├── streaming.rb         # Streaming runner (open_job_stream, pump thread + queue)
│   ├── teardown.rb          # Runner::Teardown: run!'s ensure (T2, the drain, T3)
│   └── teardown_clock.rb    # Runner::TeardownClock: the teardown's one deadline, standing still for handbacks, except their hooks
├── serialization.rb         # JSON serialization/deserialization
├── testing.rb               # Testing module entry point
├── testing/                 # RSpec integration
│   ├── activated_job.rb     # Fluent job wrapper for tests
│   ├── client.rb            # Real Client over an in-process stub
│   ├── error.rb             # Testing::Error and the errors the helpers raise
│   ├── foreign_jobs.rb      # Which jobs a workflow test hands back; accepting_foreign_jobs
│   ├── helpers.rb           # deploy_process, with_process_instance, etc.
│   ├── helpers/
│   │   ├── builders.rb      # build_test_job / _raw_job / _worker_status / _call / _client
│   │   ├── execution.rb     # execute_worker (unit testing workers)
│   │   ├── hook_firing.rb   # fire_busybee_hooks
│   │   ├── hook_scoping.rb  # without_busybee_hooks / isolate_busybee_hooks
│   │   └── support.rb       # Private helper methods
│   ├── hook_registry.rb     # Snapshots and swaps Hooks' registry for the hook helpers
│   ├── runner.rb            # Synchronous test worker (build_test_worker / start_test_worker)
│   ├── timings.rb           # The harness's own duration defaults, not the gem's
│   └── matchers/            # Busybee::Testing::Matchers, included by Helpers
│       ├── complete_job.rb  # expect(Worker).to complete_job(job).with_vars(...)
│       ├── fail_job.rb      # expect(Worker).to fail_job(job).with_error(...)
│       ├── have_available_jobs.rb
│       ├── have_received_headers.rb
│       ├── have_received_variables.rb
│       └── throw_bpmn_error_on.rb  # expect(Worker).to throw_bpmn_error_on(job).with_code(...)
├── version.rb               # Gem version
├── worker.rb                # Worker base class, perform_job lifecycle
└── worker/                  # Worker support classes
    ├── configuration.rb     # Stores DSL-declared metadata per worker class
    ├── contract.rb          # Checks a job's inputs and outputs against those declarations
    ├── dsl.rb               # Class-level DSL methods (job_type, input, output, etc.)
    ├── shutdown.rb          # Worker::Shutdown, and what matches shutdown_on (triggered_by?)
    ├── status.rb            # Worker::Status: the frozen snapshot worker hooks receive
    ├── timestamps.rb        # The four worker moments' stamps
    └── whereabouts.rb       # Where a job goes after its resolution call failed, for the log line
```

## Component Dependencies

```
                    ┌─────────────────┐
                    │  Busybee::GRPC  │  (generated, lowest level)
                    └────────┬────────┘
                             │
              ┌──────────────┼──────────────┐
              │              │              │
              ▼              │              │
    ┌─────────────┐          │              │
    │   Testing   │          │              │
    └─────────────┘          │              │
                             ▼              │
                    ┌─────────────┐         │
                    │   Client    │         │
                    └──────┬──────┘         │
                           │                │
                    ┌──────┴──────┐         │
                    │   Worker    │ ────────┘
                    │             │  (also uses GRPC for streaming)
                    └──────┬──────┘
                           │
                    ┌──────┴──────┐
                    │   Runner    │  (uses Client + Worker)
                    └──────┬──────┘
                           │
                    ┌──────┴──────┐
                    │     CLI     │  (uses Client + Runner + RuntimeConfig)
                    └─────────────┘

    ┌─────────────┐
    │   Railtie   │  (optional, configures Client/Worker/Runner from Rails)
    └─────────────┘
```

- **GRPC** is the foundation; all other components build on it
- **Testing** has two halves: the workflow helpers (`with_process_instance`, `activate_job` and kin) call a raw GRPC stub, while the worker harness (`execute_worker`, `build_test_job`) is a real `Client` and `Runner` (`Testing::Client < Busybee::Client`, `Testing::Runner < Busybee::Runner`) over an in-process transport
- **Client** wraps GRPC with Ruby-idiomatic interface
- **Worker** defines job handling logic; uses Client for job operations (complete, fail), plus GRPC directly for streaming
- **Runner** orchestrates Workers: uses Client to fetch/stream jobs, dispatches to Worker's `perform_job`
- **Railtie** is optional; it reads Rails config and sets up gem-level configuration for Client, Worker, and Runner defaults. `busybee.rb` requires it at once when Rails is already loaded, and otherwise from an ActiveSupport `:before_configuration` load hook, which Rails runs as the app class is defined, before `initialize!` collects Railtie initializers

## Gem-Level Configuration

Gem-level configuration (`Busybee.cluster_address`, `Busybee.default_message_ttl`, etc.) is split across two files:

- **`busybee.rb`**: readers, defaults, and `configure`. This is the public surface: reading the file shows what config exists and what the defaults are.
- **`configure.rb`**: the `Busybee::Configure` module, with validated setters, included into Busybee's singleton class (`class << self; include Configure`). It also holds what other surfaces share:
  - **The configuration vocabularies** (`VALID_CREDENTIAL_TYPES`, `VALID_LOG_FORMATS`, `VALID_WORKER_MODES`, all Symbols), each defined only here; `RuntimeConfig`, the worker DSL and the hook filters read them too.
  - **Two validators as module methods:** `validate_positive_integer!` (YAML's and the worker DSL's `max_jobs`) and `validate_buffer_throttle!` (YAML's `buffer_throttle`).
  - **`boolean_from`,** the lenient reading of a toggle for `config.x.busybee` and YAML's `buffer`: `false` or `"false"` is false, any other value true, `nil` or a blank String unset. The setters themselves take only `true` or `false`.

All setters but `logger=` validate their inputs and raise `ArgumentError` with messages naming the config attribute and expected types. `nil` resets to the default, except for the logger (below). Validation patterns:

- **Duration:** Integer, Duration or numeric String, within its `Durations::FLOORS` floor. Stored as written, fractions included, and converted where it's consumed (see [Durations Module](#durations-module)); one below its `IMPLAUSIBLE_BELOW_MS` threshold logs a units warning.
- **Boolean**
- **String:** String or Symbol.
- **Buffer throttle:** Numeric, boolean or numeric String.
- **Worker mode, credential type and log format:** a Symbol or String from their vocabulary.
- **Error class list:** an Array of exception classes for `grpc_retry_errors`; of `StandardError` subclasses for `shutdown_on_errors`, which also refuses what busybee handles on its own (see [Error Policy](#error-policy)).

Numeric-looking Strings from ENV are coerced, and YAML's go through the same validators (see [YAML Parsing](#yaml-parsing)).

The Railtie passes Rails config values through these setters. It reads booleans with `Configure.boolean_from`, so an ENV `"false"` is false, but otherwise relies on the setters for validation. A setter treats `nil` as "reset to default", so an unguarded assignment would wipe a value configured before boot. Every assignment is therefore guarded on the key being meaningfully present:

- **`present?`** for most keys.
- **`Railtie.unset?`** for logger, keepalive and buffer throttle, where `false` is a value.
- **`boolean_from`'s `nil`** for the booleans.

The last two both treat `nil` and a blank String as unset.

Before applying anything, `Railtie.check_keys!` compares `config.x.busybee`'s keys with `Railtie::KNOWN_KEYS`, every key the initializer reads. A key in `Railtie::RETIRED_KEYS` (old name → replacement) logs a warning and is not read; any other unknown key raises `ArgumentError`, after the warnings. A key set to `nil` counts. A new `config.x.busybee` key goes into `KNOWN_KEYS` with the line that reads it; renaming one moves its old name into `RETIRED_KEYS`.

The logger is the exception to "`nil` resets": `Busybee.logger=` records that a logger was configured, `nil` included, and `nil` then means no logging. A default goes in through `_default_logger=` (internal), which sets the logger only while none is configured: the CLI's stdout logger first, then the Railtie's `Rails.logger`, which replaces the CLI's. So a logger the app assigns before boot, `nil` included, stays.

## Logging Module

`Busybee::Logging` is the only path from busybee to `Busybee.logger`: no other code in `lib/` calls the logger, and no call site writes the `[busybee]` prefix, which `Logging` adds. With no logger, a line goes nowhere; the CLI and the Railtie each supply a default (see [Gem-Level Configuration](#gem-level-configuration)).

**The call.** `Logging.debug/info/warn/error(message, carrier = nil, error: nil, **context)`. A carrier is anything answering `logging_context`: in practice a `Job`, a `Worker::Status` or a `Client::Call`. `error:` takes an `Exception`. Anything else in either raises an `ArgumentError` inside the call, which is contained and reported like any other failure (below).

**The message reads on its own.** It leads with its verb, `-ing` for what busybee does next and past tense for a finished event, and explains busybee rather than the engine. The call site interpolates the values an operator needs, the job (`process_order job #123456`), the worker, the stop's reason, and `Logging` appends an `error:` as ` (Class: message)`, in both formats, so a text-format line is complete without its context; call sites never interpolate the error themselves. In JSON the same values also arrive as fields, from the carrier or the error. Explicit `**context` is only for a salient value that would be awkward to interpolate; a value the message already carries is never passed again as context. No call site passes any today.

**Rendering.**
- **Text:** the prefixed message, its error suffix, then the explicit `**context` as `(key: value, ...)`, each value `inspect`ed. The carrier is not rendered.
- **JSON:** one object, layered so later layers win: the carrier's `logging_context`, then the explicit `**context`, then the `error:` expansion (`error_class`, `error_message`, and `error_location`, its first backtrace frame, only for an error that doesn't pull the fire alarm, since materializing such an error's backtrace is one more allocation the process may not survive), then `message` (with its error suffix), `level` and `time`, which always win. A `job.context` primitive named `message`, `level` or `time` therefore never appears in busybee's own lines.
- **Exception values**, anywhere in the context, render as `Class: message`, never an object dump.
- **Lines on an unrecoverable path** (the stream reader's post-stop error, the CLI's alarm exit) pass no carrier, since building a status snapshot allocates; their JSON carries the message and the error's fields. The lifecycle lines below drop their status carrier the same way once the fire alarm is up.

**Ordinary conditions** log at `info`, once each:
- `Started <Worker> (<mode>, job type <type>)`: `Runner#start!`, right after `on_worker_started`, unless that escalates (a `Testing::Runner`, which has no mode, too);
- `Stopping <Worker> (<reason>)`: `announce_stop`, on whichever thread announces the stop (see T1), once its own intake is closed, so a slow write holds no stream open;
- `Stopped <Worker> before it started (<reason>)`: `stop!`, in place of the other three, for a worker stopped before its run was accepted;
- `Stopped <Worker> (<reason>)`: the end of the teardown, after `on_worker_shutdown`;
- `Completed`, `Failed ..., <n> retries left` and `Threw BPMN error <code> on` `<type> job #<key>`: `Job#complete!`, `#fail!` and `#throw_bpmn_error!`, once the engine has taken the call, so the worker's automatic resolution and a direct call each log once;
- `Handed back <type> job #<key>, <Worker> shutting down (<reason>)`: `Runner#hand_back`, once the handback call succeeds (a failed one logs only its warning).

`Activated <type> job #<key>` logs at `debug` from `Runner#activate_job`, before `on_job_activated`, for every intake. `Multi` logs none of these itself; each child does.

`Starting <type> job #<key> <N> ms past its <M> ms job_timeout` logs at `warn` from `Runner#warn_of_late_start`, in `execute_job`'s `around_job_execution` core just before `perform_job`, for a job that arrived longer ago than the resolved `job_timeout`. A handback never logs it. Arrival is `Job::Timestamps#_waiting_since`:

- **For a polled job,** the moment its poll answer arrived, which `Client#with_each_job` stamps through the `_received_at!` seam. A batch's jobs are built, and activated, one at a time as the loop reaches them, so `activated_at` would miss the wait behind the batch.
- **Otherwise,** `activated_at`.

The receive stamp has no reader and stays out of `timestamp_hash`, so it shows in none of `activated_at`, `buffer_latency_ms` and the logged timestamps. Counted on our clock, the lateness may read short by the job's transit (the lease starts at the broker).

**A call returns nil and never raises**, so a log line may sit anywhere, a `rescue` clause included, without changing what that clause does. Whatever fails inside it, of any class, is rescued (`rescue Exception`, as at the gem's other containment sites):

1. An error that pulls the [fire alarm](#fire-alarm) first raises it (`:crash`), since raising it allocates nothing.
2. One line goes to stderr, `[busybee] Failed to log (<Class>: <message>): <original message>`, and if that fails too, nothing.

**Interrupts.** The containment covers failures of logging itself, not interrupts aimed at the thread:

- **A raise or kill sent from another thread** mid-call waits until the line is written and the call returns, then lands in the caller, outside the containment. The whole call runs with asynchronous interrupts held (Ruby's interrupt masking, `Object => :never`, outermost).
- **A real signal is not held that way.** A SIGINT under Ruby's default handler raises `Interrupt` inside the call, where it is contained like any other error: it raises the fire alarm, and the Ctrl-C is lost.

**Encoding.** Before rendering, the message and each top-level String value that is BINARY or not valid UTF-8 (gRPC hands back status details as BINARY) is copied as UTF-8 with bad bytes replaced. Clean and ASCII-only strings pass through untouched, and nothing nested is inspected.

**Thread safety.** Each call reads `Busybee.logger` and `Busybee.log_format` once, so a logger swapped mid-call can't leave it writing to nil, and renders its line before taking the lock.

- **`LOCK`,** a `Mutex` created at load, covers only the logger's write, so concurrent lines can't interleave even on a logger with no lock of its own (stdlib `Logger` has one; not every logger does), and nothing that can yield runs under it.
- **It is taken with `try_lock || lock`.** Where `lock` raises `ThreadError` (in a signal trap, from a logger whose write itself logs, or while a sibling fiber on the same thread holds it) the line is written unlocked rather than lost.
- **Since interrupts are held for the whole call,** none lands between taking the lock and the `ensure` that releases it, and a thread killed while waiting its turn dies once it has written its line.

Holding interrupts has two costs:

- **A logger write that blocks forever** leaves its thread unkillable until the write returns.
- **The mask is per thread, not per fiber.** A write that gives up its fiber mid-call (a `Fiber.yield`, or IO under a fiber scheduler) leaves the other fibers on that thread with raises and kills held until the logging fiber resumes, or forever if it never does. busybee runs no fibers itself, so only an adopter logging from fiber-scheduled code meets this.

## Durations Module

`Busybee::Durations` is the one place that interprets duration-ish input, and the discipline it exists to enforce is **convert exactly once, at the point of consumption**.

`validate!` runs at config boundaries (gem setters, the worker DSL, YAML), and at call time where a caller's duration goes straight to the wire (`Client#update_job_timeout` and the testing module's `ActivatedJob#update_timeout`, both as `job_timeout`). It refuses a value below its knob's floor in `FLOORS`: positive for a lease, pause or grace period (`job_timeout`, `backpressure_delay`, `max_poll_backoff`, the keepalive pair, `shutdown_wait_timeout`), any value for `request_timeout`, whose `0` and negatives are Zeebe's, and zero and up for every other name. `duration_knobs_spec.rb` finds each knob by probing the setters and the DSL, so a new one can't miss its row. It is non-normalizing: an Integer, a Float, and an `ActiveSupport::Duration` are all stored as written. Rounding a value at the setter would force `buffer_throttle`, whose sub-millisecond values are a feature, to maintain a parallel validator with a subtly different contract, so truncation happens only where a value must become an integer, which is the wire.

Consumers then convert for their own destination:

- `milliseconds_from`: every protobuf duration field, and the late-start warning's `job_timeout`. Truncates, because those fields are `int64` milliseconds.
- `seconds_from`: every wait (the backpressure back-off in `handle_grpc_error`, Hybrid's `max_poll_backoff`, the teardown's deadline, `ErrorHandling#with_retry`, the streaming pump's throttle) and `Job#update_timeout`'s deadline arithmetic. Returns a Float; it must, since `0.25.seconds` truncated to `0` is the difference between waiting and not.

A hand-rolled conversion at a sleep site goes wrong for some shape the config layer accepts: milliseconds taken as seconds, or an `ActiveSupport::Duration`, already in seconds, divided again. That bug lives at the *consumption* end, so a spec that exercises only the *input* end, or asserts the value it just passed in, cannot catch it.

`IMPLAUSIBLE_BELOW_MS` maps knob names to the threshold below which a configured value warns. Both spellings of a knob (`backpressure_delay`, `default_backpressure_delay`) are listed rather than derived, since `default_polling_request_timeout`/`request_timeout` do not share a stem. Only a positive value warns; `buffer_throttle` has no threshold. The remedy follows `validate!`'s `surface:`: `use 30000 or 30.seconds` from Ruby, `write 30000` from YAML.

## Backoff

`Busybee::Backoff` is the one formula for a growing delay: `min(cap, initial × factor^n)`, in seconds, with `initial` 1 and `factor` 2 by default (`factor: 1` is a constant delay). It computes and never waits: the caller picks a wait a stop can cut short. `delay(n)` is the pure delay for zero-based step `n`; `next_delay` returns the current step's delay and advances, no further once capped; `reset` returns to step 0. It has no jitter. Its one user so far is Hybrid's pause between empty polls (see [Hybrid's Polls](#hybrids-polls)).

## Worker Module

`Busybee::Worker` is the base class for user-defined job workers. A Worker subclass declares its metadata via a class-level DSL and implements `perform` to handle jobs.

### Job and Client Access

Worker delegates `variables`, `headers`, `client`, `fail!`, `throw_bpmn_error!`, `update_retries`, `update_timeout`, and `update_priority` to `job`. The `job` reader is also public. `complete!` is defined on Worker (not delegated): it validates required and undeclared outputs before delegating to `job.complete!`.

`Job#client` exposes the `Busybee::Client` instance that fetched the job. Workers can use `client` inside `perform` for direct API access, e.g. `client.publish_message(...)` for message correlation. The client reuses the existing gRPC connection, so there's no additional connection overhead.

### Structure

```
Worker                      # Base class: perform_job lifecycle, job delegation
├── Worker::DSL             # Class-level DSL methods (extended into Worker subclasses)
├── Worker::Configuration   # Stores all DSL-declared metadata per worker class
│   ├── Configuration::Input   # Struct for declared inputs
│   └── Configuration::Output  # Struct for declared outputs
└── Worker::Shutdown        # Error class signaling runner should shut down
```

**Configuration** is lazily instantiated per worker class (`@_configuration ||= Configuration.new(self)`). The DSL module's class methods (e.g., `job_type`, `input`, `streaming`) delegate to Configuration, which validates and stores the values. It resolves nothing: `RuntimeConfig#resolve_for` merges them with YAML and the gem-level defaults.

**Strict outputs** (`strict_outputs` DSL, `Busybee.default_strict_outputs` gem-level) rejects undeclared output keys on completion. Default: `true`. Per-worker `strict_outputs false` disables the check for that worker. `Busybee.default_strict_outputs = false` disables gem-wide. The resolved value uses a three-state pattern: `nil` (DSL default) falls back to the gem-level setting via `Configuration#strict_outputs?`. Validation runs on both auto-complete and manual `complete!` calls (see below).

### perform_job Lifecycle

`Worker.perform_job(job)` is the entry point called by Runners. Its contract:

- **Returns normally:** job was handled (completed, failed, or BPMN-errored). Runner continues.
- **Raises `Worker::Shutdown`:** worker is unhealthy (matched `shutdown_on` exception). Runner should shut down.

Steps:
1. Instantiate worker with job
2. Validate required inputs (raises `MissingInput` listing all missing names)
3. Call `instance.perform`, at the `around_perform` core (`record_perform`). With `complete_job_on_success` on, a Hash it returns is recorded as the job's result (set-once). With it off, nothing is recorded, so a later `complete!` sends its own vars, and `perform.call` returns perform's own value in both job around chains.
4. **On success,** if `complete_job_on_success` and `job.ready?`, [validate the outputs, then complete](#automatic-completion).
5. **On error,** [fail the job, or log the error](#automatic-failure).
6. **Then escalate:** a `Shutdown` re-raises; an error matching `shutdown_on` (see `Shutdown.triggered_by?` under [Error Policy](#error-policy)) is wrapped as a `Shutdown`, with the error as its `cause`, and raised. The job keeps the error as raised, not the cause that matched.
7. **Always, if `perform` was attempted,** [run `after_perform`](#after_perform-on-the-way-out).

The `job.ready?` guard on both auto-complete and auto-fail respects manual `complete!`/`fail!`/`throw_bpmn_error!` calls within `perform`, and is what makes step 7's second pass safe.

#### Automatic Completion

1. **Validate,** at the `around_perform` core (`record_perform`), once perform's result is recorded: required outputs (`MissingOutput`), and no undeclared outputs when `strict_outputs` is enabled (`UndeclaredOutput`). A violation raises from `perform.call` and unwinds the middleware as perform's own error would, leaving the chain even if a middleware rescues it.
2. **Complete,** outside perform's rescue: call `job.complete!`.

A failed `complete!` never fails the job. It is recorded on the job, and then:

- **normally,** logged with where the job goes: left to time out, unless the engine no longer has it, another activation resolved it, or its business ID was refused;
- **for a `Shutdown` or a `shutdown_on` match** (the worker's or the gem-wide list), it stops the worker, with the job unresolved.

#### Automatic Failure

**If `job.ready?`,** call `job.fail!` with the job's outcome: the error already on the job, if any (perform's, when a hook's held `Shutdown` or fire alarm left the `around_perform` chain in its place; see [Errors Through a Chain](#errors-through-a-chain)), else the one raised. A bare `Shutdown` takes this step too, so it fails its job, spending a retry, as an error matching `shutdown_on` does. A failing `fail!` is logged as a failing `complete!` is, with the same `Shutdown` and `shutdown_on` exception.

**Otherwise,** log that the error arrived after the job was already resolved, naming perform's error when there is one (even when middleware failed the job with an error of its own):

- **at `info`** when that error is perform's and the job was resolved after `perform` finished: middleware that rescued perform's error and settled the job itself;
- **at `warn`** otherwise, as for a hook's own error raised over a job it settled.

For perform's error, this and the escalation after it run once perform's rescue has closed, so nothing they raise takes that error as its `cause`.

#### after_perform on the Way Out

`after_perform` runs whenever `perform` was attempted, unless its thread is being killed (`Thread.current.status == "aborting"`: the process exiting past a stop the command abandoned, or `Multi#kill!`'s pool kill). What becomes of its own error depends on what is already unwinding:

- **Nothing:** it propagates. An error there leaves the envelope and meets an outer rescue that sends it back through steps 5 and 6, failing the job if it is still unresolved, logging it against the job if it settled. A `Shutdown` passes that rescue untouched rather than being reported twice.
- **A `Shutdown`, or an error that pulls the fire alarm** (a `StandardError` never gets this far): it runs contained. Its own `StandardError` or `Shutdown` is logged as a swallowed hook error, and the first carries on. Its own non-`StandardError` replaces the first, which stays on as its `cause`.

#### Output Validation on Manual `complete!`

`Job#complete!` runs `validate_required_outputs!` and `validate_undeclared_outputs!` against the worker attached to the job, so validation applies exactly when there is a worker whose contract to apply, and a Job used outside a worker context has none. It checks the vars passed and, when a result is already recorded, that result too, since the result is what it sends.

`Worker#complete!` keeps its own copy of the same two checks against `self.class` rather than delegating: an instance built outside `perform_job` is not attached to its job, so the Job-side check would find no contract and silently pass. The two overlap harmlessly on the normal path, and between them no route to completion skips validation while a worker is in play.

Validation errors raised inside `perform` flow through `perform_and_resolve`'s rescue and auto-fail the job; raised from an `after_perform` hook, they take the same path via `perform_job`'s outer rescue.

### Job Execution Flows

Job execution flows (receive-to-runner-return walkthroughs for typical and edge-case lifecycle paths) are documented in [`internal/job_execution_flows.md`](internal/job_execution_flows.md).

## Runtime Configuration

`Busybee::RuntimeConfig` holds operator-specified overrides, typically from CLI flags or YAML config. It has a two-phase lifecycle:

1. **Constructed sparse**: only fields the operator explicitly set. Per-worker overrides keyed by class name.
2. **Resolved via `resolve_for(worker_class)`**: returns a new RuntimeConfig with every worker-scoped value populated through the precedence chain: per-worker RuntimeConfig → global RuntimeConfig → worker DSL → gem defaults.

Runners hold the resolved config at runtime. The resolved config is a flat RuntimeConfig (no per-worker nesting) with every worker-scoped field set and the process-wide ones left `nil`.

### Fields

RuntimeConfig fields are divided into two categories:

**Worker-scoped**: participate in the full 4-level precedence chain (per-worker RC → global RC → worker DSL → gem default). Only `worker_mode` has a CLI flag (`-m`); the rest are YAML-only:
- `worker_mode`: `:polling`, `:streaming`, or `:hybrid`
- `backpressure_delay`: how long to back off on a backpressure status, unless a stop comes first (see [gRPC Errors](#grpc-errors))
- `max_jobs`: max jobs per poll request
- `request_timeout`: long-poll timeout in ms
- `max_poll_backoff`: the cap on Hybrid's pause between empty polls, in ms
- `buffer`: whether the streaming pump+buffer is used (`true` by default)
- `buffer_throttle`: pump thread delay in ms (`false` = no throttle)
- `job_timeout`: job lock timeout in ms
- `fail_job_backoff`: fail-job backoff in ms

**Process-wide**: apply globally, no per-worker overrides. The CLI sets the global RC's values on gem config (`apply_global_config!`) and `resolve_for` leaves them out, so everything reads them from `Busybee.*`:
- `log_format`: `:text` or `:json`
- `worker_name`: identifier for this worker process
- `cluster_address`: Zeebe gateway address
- `shutdown_wait_timeout`: the length, in ms, of a teardown's one deadline (see [Teardown Deadline](#teardown-deadline)); one value for every runner in the process, `Multi`'s children included. Runners read `Busybee.shutdown_wait_timeout`, never this field: the field only carries a YAML value to the CLI's `apply_global_config!`, whose validating setter converts a String and warns under the floor

### Precedence Chains

All worker-scoped fields use the same 4-level chain:

```
Per-worker RuntimeConfig override   (highest priority)
         ↓
Global RuntimeConfig value
         ↓
Worker DSL (worker_class.configuration)
         ↓
Gem default (Busybee.default_*)     (lowest priority)
```

Process-wide fields have no chain of their own: a value the CLI was given is set on `Busybee`, whose readers supply the default otherwise.

Resolution uses `first_non_nil` semantics: `0` and `false` are valid explicit values (`buffer_throttle: false` means "no throttle", and `fail_job_backoff: 0` "retry at once").

### YAML Parsing

`RuntimeConfig.parse_yaml(path)` renders a YAML config file through ERB (`trim_mode: "-"`, with the file's name for template errors), reads the result with `YAML.safe_load`, and returns a kwargs hash suitable for `RuntimeConfig.new(**result)`.

**Valid YAML keys:** All worker-scoped fields (`worker_mode`, `backpressure_delay`, `max_jobs`, `request_timeout`, `max_poll_backoff`, `buffer`, `buffer_throttle`, `job_timeout`, `fail_job_backoff`) plus `workers`, and one process-wide field, `shutdown_wait_timeout`, at the top level only. The other process-wide fields (`log_format`, `worker_name`, `cluster_address`) are CLI-only and rejected in YAML.

**Workers format:** The `workers` key is a YAML list. Each entry is either a bare string (worker class name, no overrides) or a mapping with the worker name as key and overrides nested beneath it:

```yaml
workers:
  - SimpleWorker
  - TunedWorker:
      max_jobs: 32
      worker_mode: polling
```

`parse_workers` normalizes both forms into a hash keyed by worker name: `{ "SimpleWorker" => {}, "TunedWorker" => { max_jobs: 32, worker_mode: :polling } }`.

**Key validation:** `parse_yaml` validates top-level keys (rejects unrecognized keys and the CLI-only fields) and per-worker override keys (rejects anything not in the worker-scoped set). Errors include the invalid key name; those for an unrecognized key list valid options.

**Value validation:** Each value, top level and per worker, `shutdown_wait_timeout` included, goes through the validator its `Busybee.*` setter uses (`validate_yaml_value!`), which converts it (`"32"` → 32) or raises that setter's `ArgumentError`, prefixed with the worker's name in a `workers:` entry. An empty value stays `nil`. By kind:

- **Durations** pass `surface: :yaml`, so a units-slip warning suggests `30000`, not `30.seconds`.
- **`buffer`** reads through `Configure.boolean_from`, as `config.x.busybee`'s toggles do.
- **`worker_mode`** reads through `RuntimeConfig.coerce_symbol!` (`"polling"` → `:polling`), as the `-m` flag does.

**A `buffer_throttle` beside `buffer: false`** raises, as the streaming DSL does (`refuse_unbuffered_throttles!`): at the top level, and for a worker's own `buffer_throttle` under its own `buffer` or else the top level's. A top-level `buffer_throttle` beside one worker's `buffer: false` is accepted, a default for the workers that buffer.

**What the CLI adds:**

- It applies the already-read `shutdown_wait_timeout` without running its setter again (`_apply_from_cli(…, validated: true)`), so it warns once.
- It logs what goes wrong in an entry that names the config file or the flag, then raises it, for exit 1: any `StandardError` or `ScriptError` from loading the file (a missing file, a YAML syntax error, and Ruby in the ERB that raises or doesn't parse included), and any refusal from the `-m` and `--log-format` flags (`logging_refusal`).

**String-to-symbol coercion:** The constructor accepts strings for `worker_mode` and `log_format` (`YAML.safe_load` and the command line both produce strings). Each value is converted with `to_s.to_sym` and checked against `Busybee::Configure`'s Symbol vocabulary; anything else raises `ArgumentError`. Both strings and symbols are accepted.

### Integration Points

- **`Runner.for`** accepts `runtime_config:`, calls `resolve_for` to determine runner class and build the resolved config passed to the runner.
- **`Runner::Multi`** calls `resolve_for` per worker class, so each child runner gets its own resolved config.
- **CLI** constructs a RuntimeConfig from parsed flags (or YAML config) and passes it to `Runner.for`. Process-wide fields (`log_format`, `worker_name`, `cluster_address`) are applied to gem config during initialization.
- **YAML config** (`--config` / `-c`): `RuntimeConfig.parse_yaml(path)` reads a YAML file and returns a kwargs hash. The CLI merges process-wide CLI flags into the YAML-sourced kwargs and constructs RuntimeConfig from the result.

## Runner Module

Runners are long-lived objects that fetch jobs and dispatch them to Workers. All runner types inherit from `Busybee::Runner`, providing a uniform interface for the CLI.

### Class Hierarchy

```
Runner                    # Base class: run!, stop!, stopping?, stop_reason, running?, kill!, worker_class, factory
├── Runner::Polling       # Loop using client.with_each_job
├── Runner::Streaming     # Loop using client.open_job_stream (dual-mode: inline or pump+queue)
│   └── Runner::Hybrid    # Subclass of Streaming, polls between buffered jobs for the whole run
└── Runner::Multi         # Thread pool managing multiple single-worker runners
```

`Hybrid` subclasses `Streaming`, not `Runner`: its unique contribution is its polls, and all pump thread and queue machinery is inherited.

### Threading Model

**Sequential processing guarantee:** Each runner calls `perform_job` for one job at a time, on the **run's thread**: the one that called `run!` (under `Multi`, one pool thread per listed worker). So a worker's `perform` never runs concurrently with itself.

| Mode | Threads | How jobs reach `perform_job` |
|------|---------|------------------------------|
| Polling | one | `with_each_job` yields jobs sequentially |
| Streaming, inline (`buffer: false`) | one | `stream.each` calls `perform_job` directly |
| Streaming, buffered (`buffer: true`, the default) | two | A **pump thread** reads from the gRPC stream into a `Queue`; the run's thread pops and processes. The pump thread never calls `perform_job` |
| Hybrid | two, inherited from buffered Streaming | The run's thread works the buffer and polls, in one loop for the whole run (`poll_while_working_the_buffer`) |

#### The Pump's Job in Hand

Between reading a job and buffering it, the pump holds it as `@pump_job`, under `@job_handoff_lock`. `take_job` gives it to exactly one taker:

- **The pump's own buffering.** Its push stays under the lock, so a job the drain could take never lands after the drain's sweep.
- **`activate_job`'s handback**, when `on_job_activated` escalates.
- **The drain** (`drain_on_shutdown`), when its bounded join gives up on a pump still in `on_job_activated`. It reads and takes the job in one hold of the lock. With two holds, a pump that buffered that job and read the next in between would leave the first one both in the buffer and with the drain.

`Runner#take_job` is `true` everywhere else.

A job the pump has read but not yet recorded when the join gives up escapes all three ([flows doc](internal/job_execution_flows.md#one-closer-per-activated-job)). No later job follows: the teardown has closed the stream before the drain, and a canceled call yields no further message, even one already sent (grpc-ruby's `remote_read` comes back empty and the read loop ends on `CANCELLED`).

The drain hands the pump's job back from the run's thread, metered like any handback. So its `on_job_not_executed` can overlap the pump's still-running `on_job_activated`. It can start before that hook only if the pump stalled for the whole deadline in busybee's own work ahead of it: a hung log write, which the handback's own log line then waits behind.

#### Hybrid's Polls

A poll goes out only when one is due and the buffer is empty, whichever comes second, so the stream always comes first. `process_buffered_jobs(wait_until:)` waits on the buffer's one pop with a timeout measured to a fixed deadline, working each job that arrives. It returns once the deadline has passed with nothing buffered, or at the `:stop` every intake close pushes. Within a polled batch, each job is followed by any stream jobs buffered meanwhile.

What each poll's answer does to the next:

| Answer | Next poll |
|--------|-----------|
| Jobs | Due at once, and the `Backoff` resets. The start-up drain is a run of these |
| Empty | Due after a `Backoff` capped at `max_poll_backoff` |
| Refused | Due at once: the backpressure wait has passed. The `Backoff` stays where it was |

The polls are `request_timeout: -1`, answered at once, so a stop never waits on one. They are how Hybrid gets timed-out and yielded jobs, which the engine hands only to pollers since camunda#46641 (8.8.15, 8.7.24, 8.6.37, all of 8.9 and 8.10).

#### Watching for a Silent Stream

`Runner::StreamWatch` reads each poll's answer for signs the stream isn't delivering. It counts polls that followed a pause and found jobs:

- **Skipped:** the first poll after start-up to follow a pause and be answered. Its jobs may predate the stream's registering.
- **Resets the count:** a paused poll that finds nothing, or any job the pump has read since (`@streamed_job_count`, bumped by the pump).
- **Leaves it alone:** an immediate poll. The poll right after a backpressure wait counts as immediate, so backpressure neither adds to the count nor resets it: that poll finds a backlog the refusals held back, not evidence about the stream.

At 2, 4, 8 ... it logs `Found <n> <type> jobs over <k> polls with none from <Worker>'s job stream: ...` at `warn`, with the worker status. It never stops or reconnects anything.

### Host-App Boundary

Every piece of user code a runner runs on its own threads enters `Runner::AppBoundary.around(source)` (`runner/app_boundary.rb`):

| Boundary | Entered by | `source` |
|----------|------------|----------|
| A job's execution: `execute_job`'s whole body, the `around_job_execution` chain through the ensure's `on_job_executed` | `execute_job` | `"job.busybee"` |
| Each firing of `on_job_activated` and `on_job_not_executed` | `Runner#fire_job_hooks` | `"job.busybee"` |
| Each worker moment | `Teardown#fire_worker_hooks` | `"worker.busybee"` |

Call hooks get none of their own: they run in whatever boundary makes the call.

**The wrapper.** `AppBoundary` has one process-wide `wrapper`, which yields by default. The Railtie sets it to `Rails.application.executor.wrap`, passing `source:` where `wrap` takes it (7.1+), so in a Rails app each unit of work gets fresh `CurrentAttributes`, the query cache and a returned connection. `wrap` is re-entrant (`return yield if active?`), so a boundary inside a running executor adds nothing. Once the [fire alarm](#fire-alarm) is up, `around` yields bare, skipping the host's code.

**What escapes it:**

- **A `Worker::Shutdown`** leaves the wrapper as a return and is re-raised just outside, the same object, so `wrap` never reports it to `Rails.error`.
- **Everything else** escapes through `wrap`, which reports `StandardError`s on 7.0/7.1 and every `Exception` from 7.2.
- **An error the host's own code raises there** (an executor callback, as the boundary opens or closes) escapes the same way, like a bug in busybee's own code: it ends `run!` as `:crash`, and a job whose boundary failed to open fires no closer ([flows doc](internal/job_execution_flows.md#one-closer-per-activated-job)).

### Shutdown Sequence

Three ways a run stops, and what each does to jobs and hooks. T0 to T3 are the four worker moments, `on_worker_started`, `on_worker_stop_requested`, `on_worker_stopping` and `on_worker_shutdown` (see [Run Lifecycle & Worker Hooks](#run-lifecycle--worker-hooks)).

```mermaid
flowchart TD
    G["<b>stop!</b> a signal, unhealthy, your code, the gateway"]
    K["<b>kill!</b> the CLI's second signal"]
    X["<b>an error that pulls the fire alarm</b> (NoMemoryError, say), on any runner thread"]

    G --> G1["intake closes; T1 fires"]
    G1 --> G2["the job in flight finishes, with its job hooks; other jobs in hand are handed back"]
    G2 --> G3["T2; the drain hands back each buffered job, firing on_job_not_executed"]
    G3 --> G4["T3"]

    K --> A
    K --> K1["Streaming: the pump thread is killed and the buffer discarded, its count logged"]
    K1 --> K2["the CLI calls exit!(1) after a bounded wait: a job in flight is abandoned; T2 and T3 may be skipped or cut off"]

    X --> A
    A{{"the fire alarm, process-wide"}}
    A --> A1["every runner skips handbacks, the drain, on_job_activated and on_job_executed; closing hooks may be skipped"]
    A1 --> A2["unresolved jobs return to the engine when their activation times out"]
```

#### Graceful (`stop!`)

1. **Claim.** `@stop_reason.compare_and_set(nil, reason)`: the set-once reason is the gate, so a stop happens once (see [Claiming a Stop](#claiming-a-stop)).
2. **Announce.** Stamp `stop_requested_at`, `cease_intake` (streaming and hybrid: close the stream, push the `:stop` sentinel), log `Stopping`, and fire T1.
3. **Finish the loop.** An in-progress `perform_job` completes. Jobs already in hand, including any a poll yielded after the stop, are handed back inside the loop via `handle_shutdown_job`, preserving the retry count, floored at 1: the engine raises an incident for a handback carrying none. Any the pump read as the stop began wait in the buffer for the drain.
4. **Tear down.** `run!`'s `ensure` waits for T1 to finish, until the [teardown deadline](#teardown-deadline), then fires T2.
5. **Drain.** Streaming and hybrid hand back what is left in the buffer; a polling worker has no buffer, so nothing.
6. **Close.** T3 fires.

#### Forced (`kill!`)

1. **The base class** raises the fire alarm, so no runner in the process hands back or runs job hooks after it. It then calls `stop!` with the reason it was given: `:kill` by default, or, from `Multi`'s non-recoverable cascade, the crash's.
2. **Streaming** also kills the pump thread, logs how many activated jobs it is discarding, and flushes the queue (resetting the buffer gauge). The clear doubles as the drain's early exit: a graceful drain running when the kill lands finds no job on its next non-blocking pops and breaks, so the loop needs no separate guard.
3. **A runner caught inside a batch it fetched by polling** (Polling, and Hybrid's polls, through `Runner::PolledBatches`' `@in_batch`) logs that it discards any of the batch's jobs not yet started, uncounted, since `with_each_job` yields them one at a time.
4. **Multi** kills all child runners and the thread pool.

**What a kill leaves behind.** The log lines above are the only record of the jobs it discards. On the real path, `cli.rb`'s second signal (past its `@signalled` flag):

- **T1 doesn't re-fire.** The first signal's graceful stop has almost always won `stop!`'s reason already, so `:kill` is a stop reason alerts effectively never see.
- **T2 and T3 may be skipped or cut off.** The CLI's `exit!(1)` follows as soon as `kill!` returns, or once its bounded wait is up, and skips every `at_exit` and `ensure`. What a teardown does until then depends on where the run's thread is:
  - **In a `perform`, in a single runner:** both are held off for as long as it runs.
  - **Out of `perform`, in a single runner:** the teardown goes on, or begins. `kill!` releases one still waiting on another thread's T1.
  - **Not yet in its teardown, under `Multi`:** the pool kill ends whatever the thread is doing, a `perform` included, and the thread unwinds into its teardown.
  - **Already in its teardown, under `Multi`:** the pool kill ends the teardown where it stands, and what remains of it is skipped, whether or not the process exits.

  A teardown that does run on skips the drain, the alarm being up, and goes on to T2 and T3, racing the exit, which may cut them off.

### Run Lifecycle & Worker Hooks

`Runner#run!` is a template method owning the run lifecycle; subclasses fill `run_loop` (the fetch loop) and optionally `cease_intake` / `drain_on_shutdown`. It fires the four observation-only worker hooks, each with a fresh frozen `Worker::Status` snapshot (identity, timing, counters, buffer gauges, outcome):

| Moment | Hook | Fired from |
|--------|------|------------|
| **T0** | `on_worker_started` | `run!`, via the private `start!` and `Teardown#fire_worker_started`, once the run is accepted |
| **T1** | `on_worker_stop_requested` | `announce_stop`, on whichever thread announces the stop |
| **T2** | `on_worker_stopping` | `run!`'s `ensure`, before the drain |
| **T3** | `on_worker_shutdown` | `run!`'s `ensure`, after the drain |

#### T0: An Escalation Aborts the Start

T0 sits outside `run!`'s `begin/ensure`, so an escalation from it (a `Worker::Shutdown`, a `shutdown_on` match, or an error that pulls the fire alarm) aborts the start. `fire_worker_started` runs the teardown itself, so T1, T2 and T3 still fire with every counter at zero, then re-raises.

A `Shutdown` goes through `declare_unhealthy` first, as on any other path. Where a stop was already claimed while T0 ran (a signal, or `Multi`'s cascade), it is a post-stop error, reported at T3 and not raised, and `start!` returns false.

Either way `run_loop` never runs and the `Started` line is never logged.

#### T1: Once per Run, on Which Thread

T1 fires exactly once per run (an `@announcing` flag), unless the stop is abandoned.

- **Normally on the claiming thread:** the one whose claim won the stop reason, through `stop!` or `claim_stop`, at once, even while T0 is still running.
- **Otherwise on the worker's own thread.** Every run passes T1: a teardown or a handback that finds nothing announced announces it there (`announce_stop_here`). That covers a crash claimed only there, a loop returning without a stop, and `Multi`'s `stop_intake!` leaving it owed (see [Multi Runner](#multi-runner)).
- **A race can move it there too.** A thread reaching `announce_stop_here` between another thread's claim and that thread's `announce_stop` wins `@announcing`. So a single worker's T1 can also run on its own thread, and in `Multi` a moment before a sibling's close lands (see [The Gap Before a Sibling's Close](#the-gap-before-a-siblings-close)).

Its order against the other moments:

- **A `stop!` claimed before the run was accepted** fires nothing: that worker never runs (see [Single-Entry Gate](#single-entry-gate)).
- **A `stop!` landing as the run is accepted, before T0 fires,** may announce before T0. Its status already carries `started_at`, and all four still fire, once each.
- **T1 precedes T2, even when another thread announced.** `announce_stop` sets `@stop_announced` (a `Concurrent::Event`) when it finishes. The teardown waits on it before T2, as does any handback (`await_stop_before_handback`), bounded by what is left of the deadline and skipped once the process must exit immediately. `kill!` sets it too, releasing a teardown still waiting on a T1 running elsewhere.

### Single-Entry Gate

One `Concurrent::AtomicReference`, `@run_state`, carries the run:

| State | Meaning |
|-------|---------|
| `nil` | Nothing has decided it yet |
| `:accepted` | The run is under way, its teardown included |
| `:finished` | The run is over |
| `:refused` | A stop came first; the run never happens |

**One-shot.** The state never returns to `nil`, so any later `run!`, during the run or after it, is a no-op that fires nothing. Without the gate, two callers would each block in their own `run_loop`.

**Accepting.** `start!` accepts the run (`accept_run`) and reports whether *this* call won it; `run!` does `return unless start!` before its `begin/ensure`. That placement makes the moments fire all-or-none: the teardown is reached, from the `ensure` or from T0's escalation, only once `start!` has won.

**One step under `@run_lock`,** a `Mutex` held for deciding the run and never across a hook. `accept_run` moves `nil` to `:accepted` and stamps `started_at` together; `refuse_run` moves `nil` to `:refused`. So whoever sees the run accepted, through `running?` or a stop's announcement, sees its `started_at` too, and a refusal can never land between the two. `Multi#run!` takes the same gate as a plain compare-and-set to `:accepted`, since it stamps nothing and nothing refuses it.

**A stop contends for the same state.** `stop!`, once it has won the stop reason, tries to refuse the run, so the run and the stop agree on one order:

- **Run accepted first:** `refuse_run` loses, and `stop!` announces as usual.
- **Stop first:** the run was never accepted and never will be. It fires no worker moments and logs `Stopped <Worker> before it started (<reason>)` instead, and a later `start!` loses and returns false, even one already past `run!`'s `return if stopping?`. In a `Multi` this is the usual fate of a sibling whose pool thread hasn't reached `run!` when a cascade stops it.

**`running?`** is `@run_state == :accepted`, true from the instant the run is accepted. The teardown's `ensure` sets `:finished` whatever happens there, so `running?` answers accurately before, during and after the run.

### Claiming a Stop

`stop!(reason:)` gates on `@stop_reason.compare_and_set(nil, reason)`. The set-once reason *is* the gate, so T1 fires once across repeated signals and per-job `Shutdown`s.

Two readers ask about it:

- **`stopping?`** is true once that reason is set **or** the fire alarm is raised. So every loop and handback branch that asks it also leaves, or declines, once the process must exit immediately, even before this runner has a reason of its own.
- **`stop_reason`** reads the reason alone, `nil` until one is claimed.

#### Exit Error or Post-Stop Error

A `Worker::Shutdown`, a gRPC error (other than backpressure) that a fetch loop rescues, and whatever ends the pump claim the stop through `Stopping#claim_stop(reason, error, exit_immediately: false)`, by one rule on every runner and thread. Any other error propagates out of `run!` even when a stop is under way, and the teardown takes a reason from it only if nothing has claimed one (see [Other Errors](#other-errors)).

What becomes of a claiming error depends on whether its claim wins:

- **The claim wins the stop reason:** the error caused the stop. It goes in the **exit slot**, raised at loop exit by `raise_exit_error`. So it reaches the teardown as the run's own exit error, under its own reason, and is classified like any other.
- **A stop was already under way:** the error is a **post-stop error**. A graceful stop in flight wins, so the error is never raised, the winning reason stands, and T3 reports it as `status.error`. An error that is already the exit error (an activation escalation re-raised to its caller's rescue) isn't recorded again.

Whoever claims owns both the reason and the slot, and an error racing it loses the claim and becomes a post-stop error rather than vanishing.

**The claim and the record are one step,** under `synchronize_claim`: `@stop_lock` on a streaming worker, a plain `yield` where only one thread records. `raise_exit_error` and `post_stop_error` take it too, so an error's outcome never depends on which side of a read it lands.

**With `exit_immediately: true`** (`end_pump`, for an error that pulls the fire alarm) the claim raises the fire alarm under its reason, won or lost, as the first step inside that lock. Whatever sees the claim, through `stopping?` or the announcement, already sees the alarm, and a reader the alarm woke first waits on the lock for the record.

**Logging.** Every new post-stop error is logged, once the lock is released:

- a `warn` naming the worker, the winning reason and the error, carrying the worker's status; or
- for an error that pulls the fire alarm (only the pump contains one), an `error` naming the same three, with no status snapshot.

An error claimed twice in a row (an activation escalation, then the loop it ends) is logged once. T3 still reports only the first.

#### The Pump's Errors

Whatever ends the pump, of any class, is classified by `Streaming#end_pump` at the moment it claims the stop, by the same rule: a winner is stashed for the run's thread to raise, a loser is a post-stop error. `end_pump` raises the fire alarm for an error that pulls it either way, and `drain_on_shutdown` joins the pump before handing anything back, so such an error lands in time for every handback to decline.

The pump never dies by exception, and it is the one thread that contains a T1 hook's non-recoverable error. `ending_pump_on_error` wraps both the pump's loop and its `ensure`'s stop, so there are two ways a T1 hook's error gets there:

- T1 fired from the `ensure` (the gateway closed the stream cleanly): the error comes to `end_pump` like any pump error.
- T1 fired by the announcement of `end_pump`'s own won claim: the error is rescued in `end_pump`.

Either way that error meets a stop already claimed, so it is a post-stop error. The run returns without raising it, it is logged as above (the one record of it when a failed stream's gateway error is what the run raises), and the CLI exits 1 on the alarm it raised. That line is best-effort: under the alarm nothing waits for the pump, so the process may exit before the pump writes it.

### Closing Intake Before T1

`cease_intake` closes the stream and pushes the `:stop` sentinel. `announce_stop` runs it *before* the `Stopping` line and T1, so a propagating observer can never skip the close and wedge shutdown, and a slow log write keeps no stream open. The pump buffers a job it reads between the claim and the close like any other, and the drain hands it back.

**The teardown claims before it closes.** It claims the reason for its exit exception *before* anything of its own closes intake, since closing the stream wakes the pump, whose clean-close claim (`:gateway_closed`) would otherwise race it. Its own `cease_intake` call is an idempotent backstop for an announcement still under way on another thread.

**A stop while the stream is still opening** finds nothing to close. So `Streaming#run_loop` assigns the opened stream under `@stop_lock`, which `cease_intake` also takes, then checks `intake_closed?`:

- A stop sets its reason, and a sibling's `close_intake!` its flag, before its `cease_intake` takes the lock. So either that close sees the stream, or the check sees the stop and closes the stream there, unread, before the run goes on to its teardown.
- The check has to close it itself for a sibling's sake: a closed sibling's teardown first waits for the cascade, so its own close would come only after the claiming worker's whole stop.
- The fire alarm seen there does the same, and the teardown claims the fire's reason if nothing has claimed a stop.
- A stop just after the assignment closes a stream not yet read, whose first read then raises `StreamAlreadyClosed`. Only busybee's own close produces that, so `each_streamed_job` takes it as a clean end, for the pump and inline alike.

### Stop Reasons

The closing `Worker::Status` carries two independent axes: `reason` names *why* the run stopped (a low-cardinality Symbol); `error` carries the exception, if any. They don't collapse into one another: a `:rollover` that errors mid-drain reports `reason: :rollover, error: <exception>`.

The reason is set once, through the `@stop_reason` gate; `stop!` defaults it to `:signal` and accepts only a Symbol (`ArgumentError` otherwise). Canonical values and who sets each:

| reason | set by |
|--------|--------|
| `:signal` | a bare `stop!`: a graceful stop with no stated cause (the default) |
| `:sigint` / `:sigterm` / `:sigquit` | the CLI signal handler (`STOP_SIGNALS`, mapped `sig` + lowercased name) |
| `:unhealthy` | the worker declared itself down: a `shutdown_on` error surfaced as `Worker::Shutdown`, caught by a fetch/pump rescue |
| `:gateway_error` | an unrecovered gRPC failure: busybee couldn't reach the engine |
| `:gateway_closed` | the streaming pump's backstop: the gateway closed the stream cleanly on its own |
| `:crash` | any other unhandled error |
| `:kill` | `kill!` (forced shutdown) |
| *(app-supplied)* | any Symbol a caller passes, e.g. a demo's `:rollover` |

**Two families share a prefix.** `on_worker_shutdown(reason: /\Asig/)` matches every signal-driven stop, and `reason: /\Agateway/` matches both engine-driven endings (errored vs. clean close).

**`:signal` is never fabricated:** it only ever arrives via `stop!`'s default param. For a run that exits *without* any `stop!` (a raw fetch-loop error), `run!`'s `ensure` fills the reason from the in-flight exception via `reason_for` (`Worker::Shutdown → :unhealthy`, `Busybee::GRPC::Error → :gateway_error`, else `:crash`), using `compare_and_set` so a caller-set reason survives a coexisting exit error.

**The `error` axis is the *unwrapped* triggering cause,** `Worker::Shutdown.unwrap` of the exit exception (the wrapped `cause`, or the Shutdown itself), while the reason classifies the raw exception.

**Multi is transparent:** a reasoned `stop!` cascades the reason to every child, and a child crash makes the container adopt `reason_for(error)`.

### Teardown Deadline

Each runner has one `Runner::TeardownClock` (`teardown_clock`), started once, for `shutdown_wait_timeout`. Every bounded wait after that takes what is left (`teardown_seconds_left`): the wait for T1 on another thread, then the pump join, so the two share one timeout.

#### What Starts the Clock

Whichever of these comes first, always on the run's own thread:

| Started by | When | Why there |
|------------|------|-----------|
| `announce_stop` | The stop is announced on the run's own thread | No `perform` is in progress there. So T1 counts, as does whatever the run's thread does before its teardown (a batch's activations up to its first handback, after a self-stop mid-batch) |
| `await_stop_before_handback` | The run's thread makes its first handback, whoever announced | After a handback that thread starts no `perform` |
| `begin_teardown` | Otherwise | `perform` is done |

A `perform` is never on the clock. A handback on the pump's thread starts nothing, since the run's thread may be in `perform` then.

#### What the Clock Counts

Outside a handback, the clock runs. Within each handback, once past its wait for T1 (`await_stop_before_handback`), `timing_hooks_alone` stands the clock still (`pause`) and meters the handback's hook runs with it (`Hooks::Metering.metered_by`). From there the clock runs only while a hook's own code does (`counting`):

| During a handback | Clock |
|-------------------|-------|
| `on_job_not_executed`, and the call hooks on the `fail_job` | runs |
| An around hook's descent, and any write through `Logging`, even one a hook makes (`not_counting`) | stands still |
| The wire call, which has no deadline of its own | stands still |
| Filter matching and the rest of busybee's work there | stands still |

**A polled batch is one long handback.** A batch (`PolledBatches`) that hands one job back hands back the rest. So on the run's thread its first handback, once past the wait for T1, holds a pause open to the batch's end (`pause!`, and `resume!` in `each_polled_job`'s `ensure`) and meters each later `activate_job`:

- the engine's reads of the next jobs, and busybee's work activating them, stand still;
- `on_job_activated` counts.

**Across threads.** Concurrent pauses (the pump's handback beside the drain's) count once, and the clock runs while any thread counts.

**Reading through a pause.** `remaining(through_pauses: true)` reads the clock as if the pause in progress had not happened (finished ones have already moved the deadline out), for a reader that has stopped honoring it: the [watchdog](#the-watchdog), under the fire alarm.

### Errors During Teardown

**The ensure completes, short of an error the process can't recover from.** T1, T2 and T3 all fire inside `contain_teardown_hooks`, which rescues what a `safe: true` run lets past, and records it in `@teardown_error` (first wins):

| Escapes the hook run | What happens |
|----------------------|--------------|
| A `Worker::Shutdown`, raised outright or wrapped around a `shutdown_on` match | Recorded and logged; the teardown carries on |
| Any other `StandardError` (a fault in busybee's own filter matching, say) | Recorded; the teardown carries on |
| An error that pulls the fire alarm | Recorded, then raises the alarm and propagates, out of `run!` on the runner's thread, or out of `stop!` on whichever thread announced. Raised inside the teardown, it skips the rest of it; from a T1 announced earlier, the teardown still fires T2 and T3 |

Once teardown has begun the worker cannot be made more stopped, so escalation buys nothing while costing the drain and the later moments. It would also *replace* the exception the worker was exiting on, leaving it only down the new error's `cause` chain.

- **T3 reports the recorded error** as `Worker::Status#error` only where the exit exception, or a post-stop error, is not already there.
- **The record comes before the alarm:** a teardown on another thread stops waiting once the alarm is up, so a T1 hook's error on the stream reader still reaches T3.
- **The run state becomes `:finished`** in the teardown's own `ensure` regardless, so a runner whose teardown crashed still reads as stopped.
- **T0 is not contained:** aborting a start is a real outcome, and its escalation still propagates once the teardown has run.

**The drain** is contained the same way, by `drain_within_teardown`, since a failing wire call would otherwise skip T3 exactly as an escalating hook would:

- **A recoverable failure** is recorded and logged, and the teardown carries on.
- **Once the process must exit immediately,** the drain is skipped outright: under `NoMemoryError` its own calls are the ones about to fail again, and those jobs come back on activation timeout anyway.
- **An error that pulls the fire alarm** inside it raises the alarm and propagates, abandoning the rest of the teardown. A handback raises the alarm for its own such error, then propagates it, wherever the handback runs (see the Shutdown path in [job_execution_flows.md](internal/job_execution_flows.md#the-shutdown-path)).

### Fire Alarm

The fire alarm is the process-wide signal that every runner must stop without cleaning up: an error the process can't recover from has struck, or an operator forced the exit.

`Runner::ExitImmediately` (`runner/exit_immediately.rb`) holds it as one set-once `Concurrent::AtomicReference`, `EXIT_IMMEDIATELY_REASON`, allocated at load so raising it allocates nothing. The alarm is up exactly when it holds a reason. `exit_immediately!(reason: :crash)` sets it by compare-and-set, so the first fire's reason stands, and a nil reason becomes `:crash` rather than leaving the alarm down.

#### Which Errors Pull It

`pulls_fire_alarm?(error)` is the one test: true for anything outside `Runner::RECOVERABLE_ERRORS` (defined in the same file), except a `Worker::Shutdown`, which stops its own worker gracefully on every path. A runner asks its own `Stopping#pulls_fire_alarm?`, which is false once the busybee command has abandoned its stop (`abandon_stop!`): what unwinds then is the command's exit, and no runner code names the CLI's class.

The call seam's `Client::Call::RECORDED_ERRORS` is a separate constant, and each names the other.

#### Who Raises It

A runner raises it at the first runner code such an error passes, before the error propagates, so no consumer classifies errors:

| Raised by | For |
|-----------|-----|
| `execute_job`'s ensure | an error escaping a job |
| the teardown | an exit exception that pulls it, a T0 hook's included |
| `Streaming#end_pump`, inside its claim | a pump error, whether or not the claim won |
| `handle_shutdown_job` | a handback's error, wherever the handback runs |
| `drain_within_teardown` | an error from the rest of a drain |
| `contain_teardown_hooks` | a T1, T2 or T3 hook's error |
| `Multi`'s pool rescues | a child's error, or one escaping its cascade |
| `Logging` | an error inside a log call that pulls it (see [Logging Module](#logging-module)) |
| `kill!` | unconditionally |

`kill!` passes its own reason (`:kill` by default); every other raiser's is `:crash` for each such error today, the runners' through `reason_for`.

#### What It Changes

Once it is raised, in every runner in the process:

- **Jobs:** the drain and every handback are skipped (`handle_shutdown_job` neither calls the engine nor fires `on_job_not_executed`), and no `on_job_activated` or `on_job_executed` fires. The job whose own `perform` raised the error skips `on_job_executed` too; `after_perform`, fired in `Worker`'s own ensure before any runner code, still runs.
- **Loops:** `stopping?` counts it, so each runner's loops leave and its activation branch stops starting new work, without waiting for `Multi`'s cascade to reach it. A runner not yet started never starts and fires no worker moments.
- **The CLI** consults `Runner.exit_immediately?` when joining its signal threads, and again to exit 1 once the run has returned (see [Signal Handling](#signal-handling)).

**It claims no runner's stop,** since a claim comes with a T1 to announce. Instead, every place a runner claims its own stop on the way out asks `ending_reason`, which is the fire's reason once the alarm is raised, and its `otherwise:` until then:

- the pump's `ensure` and inline streaming's clean end (`otherwise: :gateway_closed`);
- the teardown's no-claim case (none).

So in a `Multi` every sibling reports the fire that took the process down: `:kill` where an operator forced it, `:crash` where a worker died of an unrecoverable error.

#### Reaching It

- `Runner` and `Logging` both extend the module, so `Runner.exit_immediately?`, `Runner.exit_immediately!` and `Runner.exit_immediately_reason` are its methods, and `Logging` asks about its own failures without loading the runners.
- Runner instances reach them through `Stopping`'s private delegation to the class.
- `Busybee::Testing` clears the reason before every example, reaching the private constant itself.

### Error Handling

From the Runner's perspective, `perform_job` has a simple two-outcome contract (returns or raises `Shutdown`). Every other `StandardError` is handled inside `perform_job`. The fetch loop meets three kinds of error:

#### gRPC Errors

A poll's wrapped `Busybee::GRPC::Error` goes to the shared `handle_grpc_error` (in `Runner::Stopping`).

**Backpressure** is any whose `grpc_status` is in `Busybee.backpressure_statuses` (default `[:resource_exhausted]`). It is matched by status *symbol*, so it catches the backpressure outcome however the gateway raised it. The runner increments `@backpressure_count`, backs off for `backpressure_delay` (converted to seconds on its way to `back_off`), and retries the fetch. A stop ends the back-off early:

- **Polling** waits on `@stop_announced`.
- **Hybrid** (whose `back_off` is called once its poll's rescue has closed) waits on the buffer's timed pop, working stream jobs as they arrive until the delay is up, ended early by the `:stop` an intake close pushes. A refused poll leaves Hybrid's `Backoff` where it was.

**Any other gRPC error** claims the stop as `:gateway_error` (`claim_stop`). A won claim announces the stop, T1 firing on the fetching thread, then raises the error; a lost one met a stop under way and becomes a post-stop error. Inline streaming's stream errors take the same claim.

**Fetching needs *two* translation points.** The dispatch runs through the call seam, but `ActivateJobs` is server-streaming, and grpc hands back a lazy enumerator whose status error surfaces while the responses are read, after the seam has closed. So `with_each_job` rescues `::GRPC::BadStatus` around the enumeration itself. Without that second point the raw status matches neither polling loop's rescue, and backpressure reads as a crash. A job stream has its own pair, both in `JobStream`: the open, since `operation.execute` sends eagerly and an unreachable gateway fails it there, and each read in `#each`.

#### `Worker::Shutdown`

`declare_unhealthy` claims the stop as `:unhealthy` and returns whether the claim won.

- **A winner** is kept for the run to re-raise, recorded through `claim_stop` before the stop is announced, since the announcement wakes the run's thread (on a buffered streaming worker, under the lock that thread reads by; see [Claiming a Stop](#claiming-a-stop)). It is raised at loop exit and reaches `run!`'s `ensure`, where `error` is recorded as its unwrapped cause (see [Stop Reasons](#stop-reasons)).
- **A loser** met a stop already under way, so it is a post-stop error: never raised, reported at T3, the winning reason standing.

**One raised before the job was worked,** from `on_job_activated`, or from `around_job_execution` before its core reaches `perform_job`, is declared in `activate_job` (or `execute_job`) first. So the job in hand goes back through `handle_shutdown_job` already reading `reason: :unhealthy`. It is then re-raised for the caller's rescue. On the pump that rescue is `end_pump`: an escalation whose claim won is already the exit error and is skipped, and one whose claim lost becomes a post-stop error.

#### Other Errors

They propagate up (to Multi/CLI). Likely fatal (auth, config).

### Counters

| Counter | Incremented by | When |
|---------|----------------|------|
| `@total_job_count` | `execute_job` | per attempt, but not for a job handed back because a `Shutdown` escaped before `perform_job` began |
| `@failed_job_count` | `execute_job` | when `job.failed?` (`:failed` only; BPMN `:error` is a business outcome, not a worker fault) |
| `@backpressure_count` | `handle_grpc_error` | per poll refused under backpressure |

All three read into every `Worker::Status`. Multi is transparent: no process-wide rollup; operators sum by `worker_name`.

### Buffer Throttle

When `buffer_throttle` is configured on a worker, the pump thread sleeps between stream reads. This controls the trade-off between buffer growth (affecting memory) and job latency:

- `false` (default): no sleep, pump reads as fast as possible
- `0`: `sleep(0)`, minimal throttle (yields thread via nanosleep, ~1-5µs)
- Positive Numeric: explicit delay in milliseconds (e.g., `0.5` = 500µs)

Point of use: `sleep(Busybee::Durations.seconds_from(delay)) if delay` works because `false` is falsey, `0` is truthy in Ruby.

### Multi Runner

`Runner::Multi` manages multiple worker types in a single process. Each worker class gets its own child runner (Polling, Streaming, or Hybrid, resolved via `Runner.for`) running in a dedicated thread.

**Threads.** A `Concurrent::FixedThreadPool` sized to the number of worker classes. Each thread calls `runner.run!` on its child runner, then cascades its end to the siblings. The thread that called `Multi#run!` waits twice:

1. on `@children_returned`, a `CountDownLatch` each pool task counts down once its child's `run!` has returned and any error is recorded, however long a `perform` takes;
2. on `thread_pool.wait_for_termination`, bounded by the latest child's remaining teardown deadline (`children_seconds_left`). A cascade still stuck in a sibling's T1 at that point is left behind; its error, if it ever raises one, is then not re-raised.

**Shared client.** All child runners share the same `Busybee::Client` instance, passed through `Runner.for`. HTTP/2 multiplexing allows a single gRPC connection to serve all runners.

**ActiveRecord connection pool check.** On initialization, if `ActiveRecord` is defined, Multi compares `connection_pool.size` against the number of worker classes. It logs an error if the pool is undersized (common misconfiguration), or an info message confirming adequate pool size.

**Its own `stopping?` and `kill!`.** `stopping?` is true only when *all* child runners are stopping (each counting the fire alarm, so all are once it is raised). `kill!` kills all child runners, then calls `thread_pool.kill` (immediate termination).

#### How One Child's End Stops the Rest

A job type is never left unworked while its siblings keep the process alive:

| The child's `run!` | Siblings, with the fire alarm down | Siblings, with it already up | `Multi#run!` |
|--------------------|------------------------------------|------------------------------|--------------|
| raises a recoverable error or a `Shutdown` (`cascade_after_failure`) | stopped gracefully (`stop!`), under the error's `reason_for` | killed, under the fire's reason | re-raises |
| raises anything else | the child's own error has raised it, so the next column applies | killed (`kill_children`) under the fire's reason: this crash's, or an earlier fire's | re-raises |
| returns normally (`cascade_after_return`) | stopped gracefully under the child's own `stop_reason` (a clean stream close, say) | killed, under the fire's reason: the child's own error never left it | returns, with no error from this child |

When a child raises, Multi logs the error before cascading. A `Concurrent::AtomicReference` captures the first error from any child thread (first-error-wins via `update { |prev| prev || e }`), and that is the one re-raised after the pool terminates.

#### `stop!` in Two Passes

1. **The first pass claims every child's stop.** `stop_intake!` on every child claims the stop under the run lock. An accepted run is left owed its announcement (`@announcement_owed`), and its intake is closed, firing nothing; one not yet accepted is refused.
2. **Between the passes, the pool is shut:** `thread_pool.shutdown`.
3. **The second pass announces each child's stop.** `finish_stop!` on each child in turn, on this thread, announces what the first pass claimed (T1), or stops it as `stop!` does.

So no child takes a job while a T1 that `finish_stop!` fires runs; one a child fires itself can start just before a later child's close (see [below](#the-gap-before-a-siblings-close)).

**An owed announcement is delivered once,** by compare-and-set on `@announcement_owed` (`deliver_owed_announcement`), by whichever gets there first:

- `finish_stop!`'s turn on the stopping thread;
- `kill!`;
- the child itself, on its run's thread, once it reaches a handback or its teardown (`announce_stop_here`).

A child's own `stop!` (its pump's clean-close claim, say) never delivers it.

**A sibling's hung T1 delays no other child's:** each fires its own when ready, and nothing is dropped. One claimed and running on another thread is waited for until the child's deadline, then the child goes on. In programmatic `Multi`, with no watchdog, a T1 a child fires itself holds its run as long as the hook does, as T2 and T3 do.

**A `stop!` landing just as `run!` begins** can shut the pool before `run!` has posted to it. The post's `RejectedExecutionError` is then taken as that stop, since every child is already stopped, and `run!` returns normally under its reason.

#### Closing the Siblings' Intake

A child's own stop closes the rest's intake at once:

1. **The claim calls back.** Each child is registered with `when_stop_claimed`. Whichever thread wins a child's reason (`stop!`, `claim_stop`, or the teardown's own claim) calls back right after its claim, and `close_intake_beside` runs `close_intake!` on every other child: a flag plus `cease_intake`, with no reason and no hooks.
2. **A closed child's loops leave** as if stopping (`intake_closed?`), and its stream's end claims nothing (`claim_clean_close`).
3. **It waits for its reason.** A handback or its teardown first waits (`await_stop_claim`, on `@stop_claimed`) for the reason the cascade brings through `stop_intake!` or `kill!`. So a closed sibling's reason is still the cascade's, a later fire's included, its T1 is still owed to `finish_stop!`, and its clock starts only once the reason arrives. The one exception is a run that ended on an exception: its teardown doesn't wait, and takes its reason from the exception unless the cascade's has already arrived.
4. **A handback then needs that T1, as T2 does** (`await_stop_before_handback`). It fires it itself if still owed, or waits, until the deadline, for one running on another thread. So `on_job_not_executed` never precedes `on_worker_stop_requested`.
5. **On the run's own thread, the handback also starts the clock,** if nothing has, and names itself as where the stop is (`"handing back jobs"`), leaving the teardown to name its own moments.

**A cascade that never comes,** because the claiming child hangs, ends with the process: the [watchdog](#the-watchdog) sees a running child with no clock and ends the process at the hung child's deadline.

#### The Gap Before a Sibling's Close

A T1 can begin just before the siblings' close lands, two ways:

- **A child's own claim.** The claim makes the child `stopping?` before `report_stop_claimed` runs, so its run's thread or pump can win `@announcing` in between (from `begin_teardown`, or a handback's `announce_stop_here`).
- **`stop!`'s first pass.** It claims children one at a time, so a child claimed early can fire its owed T1 itself before the pass reaches the next.

Either way the close is already under way on a thread that runs no hook code, so it lands microseconds later, even if that T1 hangs. The only job a sibling can take once that T1 has begun is one it takes inside that gap, and the job then runs, or goes back, like any other in hand at a stop.

No guarantee rests on the order; closing first only makes it rarer for the watchdog's deadline to find a sibling mid-`perform`.

### Concurrency Primitives

| Primitive | Used For |
|-----------|----------|
| `Concurrent::AtomicBoolean` | Runner: `@announcing` (T1 at most once per run), `@announcement_owed` (a `stop_intake!` claim awaiting its T1), `@intake_closed` (a sibling's stop closed this intake), `@stop_abandoned`, `@in_batch` (a polled batch in progress). CLI: `@signalled`, `@exiting`, and the watchdog's `@disarmed` |
| `Concurrent::AtomicFixnum` | Job counters (`@total_job_count`, `@failed_job_count`, `@backpressure_count`), the streaming buffer gauge (`@buffered_job_count`, `@peak_buffer_size`), and `@streamed_job_count` (every job the pump has read) |
| `Concurrent::AtomicReference` | `@run_state` (see [Single-Entry Gate](#single-entry-gate)); `@stop_reason` (set once; the stop gate); `@teardown_error` and `@thread_error` (Multi), first-error-wins; `@teardown_moment` (where a stop is, for the watchdog's log line); `EXIT_IMMEDIATELY_REASON`, the fire alarm |
| `Concurrent::Event` | Runner: `@stop_announced` (T1 finished), `@stop_claimed` (a reason is set). CLI: `@run_left` (the run's thread is out of `run_to_exit`), and the watchdog's `@wake` |
| `Concurrent::CountDownLatch` | `@children_returned` (Multi): every child's `run!` has returned |
| `Concurrent::IVar` | `@abandoned` (CLI): the `AbortStop` the watchdog raised |
| `Concurrent::FixedThreadPool` | Multi runner: one thread per child runner |
| Ruby `Monitor` | `@stop_lock` (Streaming/Hybrid): a stop claim and its record as one step, and the only access to the exit and post-stop error slots, which are plain ivars (other runners record on one thread, needing no lock); also orders assigning the opened stream against `cease_intake`'s close. `@job_handoff_lock` (buffered): who takes the pump's job in hand |
| Ruby `Mutex` | `@run_lock` (deciding the run), the `TeardownClock`'s own lock, and `Logging`'s `LOCK` |
| Ruby `Queue` | Job queue between pump thread and run's thread (thread-safe) |

## CLI Module

`Busybee::CLI` is the entry point for the `busybee` executable. It parses arguments, loads the environment, resolves worker classes, and runs the appropriate runner.

### Structure

```
exe/busybee                         # Thin shim: require "busybee" + CLI.main(ARGV)
lib/busybee/cli.rb                  # CLI class: initialize (setup) + run (execution)
lib/busybee/cli/abort_stop.rb       # CLI::AbortStop, raised into the run's thread to give up on a stop
lib/busybee/cli/load_environment.rb # CLI::LoadEnvironment, which brings the app up (Rails today)
lib/busybee/cli/log_formatter.rb    # CLI::LogFormatter, its default logger's formatter
lib/busybee/cli/stopping.rb         # CLI::Stopping: signals, the forced exit, and who ends a stop
lib/busybee/cli/watchdog.rb         # CLI::Watchdog, which times a stop against its teardown deadline
```

### Lifecycle

1. **`CLI.main(args)`**: class method entry point; instantiates and calls `run`.
2. **`initialize(args)`** -- all setup: parse options (`OptionParser`), install the default logger, extract workers from YAML if `--config`, build `RuntimeConfig`, apply process-wide config (`--log-format` first), load the app's environment (`CLI::LoadEnvironment.call`), load worker classes.
3. **`run`**: creates `Client`, calls `Runner.for` to get the appropriate runner, installs signal handlers, calls `runner.run!` (blocks), joins the signal threads by the teardown deadline, then exits 1 if the fire alarm is up (see [Signal Handling](#signal-handling)). A [watchdog](#the-watchdog) armed alongside ends a stop that outlives that deadline.

### CLI Flags

The CLI exposes 5 flags, besides `--version` and `--help`. Worker-scoped tuning knobs (backpressure_delay, max_jobs, request_timeout, max_poll_backoff, buffer, buffer_throttle, job_timeout, fail_job_backoff) are YAML-only: they're per-worker concerns that don't belong on a command line.

- `--config` / `-c`: YAML configuration file path
- `--worker-mode` / `-m`: `:polling`, `:streaming`, or `:hybrid`
- `--log-format` / `-l`: `:text` or `:json`
- `--worker-name` / `-n`: worker process identifier
- `--cluster-address` / `-a`: Zeebe gateway address

**Mutual exclusions:** `--config` is mutually exclusive with `--worker-mode` (set worker_mode in YAML instead) and with positional worker args (list workers in YAML instead). Process-wide flags (`-l`, `-n`, `-a`) are allowed alongside `--config`.

**YAML config flow:** When `--config` is provided, the CLI calls `RuntimeConfig.parse_yaml` to get YAML-sourced kwargs, extracts worker class names from the `workers:` keys, merges CLI process-wide flags into the kwargs, and constructs RuntimeConfig from the result.

**Process-wide application:** `apply_global_config!` applies process-wide flags, and the YAML's top-level `shutdown_wait_timeout`, to gem config before `LoadEnvironment.call` (e.g., `Busybee.log_format = :json`), `--log-format` first, so every line of the boot follows it. Each goes through `Busybee._apply_from_cli`, which fills only a raw slot nothing has set, recording the flag or YAML key it came from. The app has the last word either way, as with Sidekiq's flags:

- **A value already in the slot** (an app's config file run ahead of the command, say) stands. The setter still validates the flag (YAML's value was validated at parse), and the slot gets the app's value back. Where the two differ, `apply_global_setting!` then logs `Overriding <flag> <value> with Busybee.<field> <value>`, so a `--log-format` giving way logs in the format kept.
- **In a Rails app, `config.x.busybee`** replaces a value the command applied, through the Railtie's `apply_over_cli`. While `Busybee._cli_source` shows the command's value still in place, and the new one differs, it logs `Overriding <flag> <value> with config.x.busybee.<field> <value>`.
- **An initializer** replaces it silently.

YAML parses before the boot too, since worker class names stay strings until `load_workers!`.

**Default logger:** before loading Rails, the CLI sets `$stdout.sync` and installs `Logger.new($stdout)` at `info` through `Busybee._default_logger=`. Its `CLI::LogFormatter` reads `Busybee.log_format` per line: stdlib's line under `:text`, the bare JSON object under `:json`, so a format set after it was installed (by `--log-format`, or by the app as it boots) still applies. It stands only where no logger was configured, and the Railtie's `Rails.logger` default replaces it (see [Gem-Level Configuration](#gem-level-configuration)). Outside Rails it stays the process's logger.

### Signal Handling

The CLI traps `INT`, `QUIT` and `TERM`, all mapped to the same handler:

- **First signal** → `runner.stop!` (graceful shutdown)
- **Any later signal** → `runner.kill!`, then `exit!(1)` (forced shutdown, see [The Second Signal](#the-second-signal))

Three threads can end the process: the run's thread (the one that called `CLI#run`, and so the runner's `run!`), a later signal's, and the watchdog's.

#### Handling a Signal Outside the Trap

The trap block hands the handling to a thread of its own (Ruby forbids mutex and thread-pool operations in trap context) and returns **without joining it**. Ruby runs the trap on the main thread on top of whatever it interrupted, a write holding the logger's lock included, and the handler's `stop!`, its T1 hooks and their log lines may need that very lock. Joining from the trap would deadlock the process.

The new thread takes interrupts immediately, whatever its creator deferred. A thread inherits its creator's interrupt mask, and a trap landing inside `Logging`'s deferral would otherwise leave a thread that the process's exit can't kill, hanging it after `at_exit` while a hook sleeps there.

#### Joining the Signal Threads

`CLI#run` keeps those threads and joins them after `run!` returns, unless the exit is already [claimed](#who-gets-to-end-the-process), since Ruby kills unjoined threads at exit and T1 may still be running on one past the teardown's own wait.

- **Each join waits** until the latest teardown deadline (`stop_seconds_left`), or not at all under `Runner.exit_immediately?`.
- **A thread still announcing at the bound** is left behind, to be killed at exit.
- **A thread that died of an error** re-raises it.

So a T1 hook that never returns holds the exit no later than the deadline, and a second signal's `exit!(1)` ends it sooner.

**Exiting on the fire alarm.** Once `run!` has returned and the joins have raised nothing, `CLI#run` checks the alarm. If it is up, `CLI#run` logs one `error` line naming its reason (`Runner.exit_immediately_reason`) and calls `exit(1)`, at_exit handlers included. So an error contained on another thread (the stream reader's, or one on a thread the join missed) still fails the process.

#### The Second Signal

Any later signal runs `force_exit`: `runner.kill!` on a thread of its own, waited for no longer than `FORCED_EXIT_WAIT_SECONDS` (a fixed 5 s, no setting), then `exit!(1)` whatever it did. That is a non-zero exit code that skips at_exit handlers. The kill's own `stop!` can claim a `Multi` child the first signal hasn't reached and run that child's T1 hooks; the bound keeps a hung one from holding the exit.

The CLI tells the signals apart by its own set-once `@signalled` flag, created in `initialize` before any trap can fire, not by `runner.stopping?`. With no join in the trap, a second signal can arrive while the first's stop is still under way, and `Multi#stopping?` (every child stopping) stays false until the first pass has claimed every child.

### The Watchdog

The watchdog (`CLI::Watchdog`, with `CLI::Stopping`) ends a stop that outlives its [teardown deadline](#teardown-deadline). `run` arms one for every run, signaled or not, on a thread of its own; it moves no hook.

#### When It Fires

It registers an `Event` with the `TeardownClock` of each watched runner (the runner, or `Multi`'s children), then watches in two stages:

| Stage | Watches | Fires when |
|-------|---------|------------|
| Until every clock has started or been canceled (`cancel!`, for a run refused before it began) | Only the runners whose run is still under way (`running?`) | the first of those is past its deadline |
| After that | Every watched runner | the latest deadline has passed |

Either way it allows a 0.5 s grace more, which lets the run's own bounded waits end it first.

- **Why the first stage can fire at all:** a `Multi` child stuck in its own teardown never returns to cascade, so its siblings would otherwise never begin theirs. A sibling still in `perform` dies with the process, firing no `after_perform`.
- **A runner whose run has finished doesn't count** in that stage, even with its T1 still running on a signal's thread, so that T1 never cuts a sibling's `perform` short.
- **A clock can start before the teardown** ([What Starts the Clock](#what-starts-the-clock)), at a stop announced on the run's own thread (`@run_thread`, recorded by `accept_run`) or that thread's first handback. No `perform` is in progress there, and T1 or an `on_job_not_executed` may be what hangs.
- **Pauses count as pauses:** a clock standing still for a handback doesn't run out. Under the fire alarm the watchdog reads through a pause still in progress; time already given back for finished handbacks stays given back.

#### Who Gets to End the Process

Ending the process is claimed once, by compare-and-set on `@exiting`:

| Claimant | When | Then |
|----------|------|------|
| The run's thread | In `run_to_exit`'s `ensure`, after its joins | Disarms the watchdog, logs any stop still running (below), and leaves as the run ended |
| The watchdog | At expiry | Abandons the stop ([next section](#abandoning-the-stop)) |
| `force_exit` | On a later signal | Kills the runner and calls `exit!(1)`, whoever claimed first |

A run's thread that finds the exit already claimed ends as the winner decided. If the watchdog claimed it, that thread raises the watchdog's `AbortStop` itself (again, where a hook swallowed it), unless it is already unwinding with it. If `force_exit` did, it sleeps until that `exit!`.

**The line that says where it hung.** On claiming, the run's thread or the watchdog logs `Abandoning <Worker>'s stop (<reason>) after <ms> ms, still in <moment>` at `warn` for each watched runner whose `stop_moment` is non-nil (`force_exit` logs none):

- T1, still running somewhere, or the teardown waiting for it (`await_announcement`);
- `handing back jobs`: a handback on the run's thread, or the drain;
- T2 or T3.

#### Abandoning the Stop

At expiry, having claimed the exit, the watchdog:

1. **Abandons it.** `abandon_stop!` on the runner; `Multi` passes it to every child. From then on that runner begins and continues no teardown: `run!` skips it, one under way skips its remaining T2, drain, T3 and `Stopped` line, `announce_stop` announces nothing, and no job hook fires.
2. **Says where it hung,** in the line above. When no runner's `stop_moment` says, one line still goes out, without its `still in`, for the last watched runner whose clock has started.
3. **Prints the stop's `exit_error`** to stderr as Ruby would an uncaught error, since the exit replaces it.
4. **Logs `Exiting process immediately due to <reason>`** at `error`, if the fire alarm is up.
5. **Raises `CLI::AbortStop`** (`cli/abort_stop.rb`, outside `StandardError`), carrying the exit status, into the thread that called `run`. The runner was flagged abandoned first, so the rescue sites it passes don't raise the alarm (see [Which Errors Pull It](#which-errors-pull-it)).
6. **Publishes the exception** (`@abandoned`, an `IVar`) for the run's thread to raise itself. Publishing after raising is what delivers it once.
7. **Forces the exit, under `CLI.main` only** (`run(owns_process: true)`): a run's thread that hasn't left `run_to_exit` within `FORCED_EXIT_WAIT_SECONDS` (5) gets `exit!` with the same status. Any other caller of `run` keeps its process, the watchdog's part ending with step 6.

**Why step 1 matters most for the threads the exit kills** (pool, pump, signal): a kill is no `Exception`, so it unwinds through every `ensure`, `run!`'s included, after the at_exit handlers. A hook that ran there could hold the process open.

**`AbortStop` is not a `SystemExit`.** Only `CLI.main`, the command's entry point, turns it into `exit(status)`. So `ensure` blocks and at_exit handlers run in the command, while an in-process caller of `CLI#run` (a spec) gets an error rather than an exit.

**The exit status** is 0 only when at least one stop reason has been claimed and every one that has, the process's and each watched runner's, is in `CLEAN_EXIT_REASONS`. It is 1 otherwise, or under the fire alarm, which is read once for both the status and step 4.

### Rails Environment Loading

`CLI::LoadEnvironment.call` brings the rest of the app up alongside busybee, before the workers load; Rails is its one strategy. It tells three cases apart, by the `path` a `LoadError` names where one is involved, never by its message:

1. **`BUSYBEE_SKIP_RAILS` set, or no rails in the bundle** (`require "rails"` raises a `LoadError` whose `path` is `"rails"`): skips Rails silently. The env var is checked before any `require`, since gem config, which the Railtie sets, doesn't exist yet.
2. **Rails loads, but there's no `./config/environment`** (a `LoadError` whose `path` is `"./config/environment"`): logs `Continuing without Rails, no config/environment.rb in <dir>` at `info` and carries on.
3. **Anything else**, from `require "rails"` or the app's boot (a `StandardError`, or a `ScriptError` such as a `SyntaxError` or a `LoadError` naming another path): logs `Failed to load Rails environment in <dir>; set BUSYBEE_SKIP_RAILS=1 if this is not a Rails app` at `error`, with the error, then re-raises it. Ruby reports it with its backtrace on stderr, and the process exits 1. The line goes wherever `Busybee.logger` points by then: once the Railtie has run, `Rails.logger`, or nowhere under `config.x.busybee.logger = false`. Ruby's report reaches stderr regardless.

`SignalException`, `SystemExit` and `NoMemoryError` aren't rescued. Before loading the app, it requires `busybee/railtie` as a backstop (the `:before_configuration` hook should already have registered it).

### Error Classes

- **`Busybee::NoWorkersSpecified`**: no positional arguments given
- **`Busybee::WorkerNotFound`**: `Kernel.const_get` fails for a worker class name

## Serialization Module

`Busybee::Serialization` centralizes JSON handling for GRPC communication. This is **internal API** and may change without notice.

### Purpose

All Client methods and the Job class route JSON through this module to ensure:

1. **Consistent `as_json` behavior:** Serialization calls `as_json` before `JSON.generate`, so ActiveRecord models, Time objects, and custom classes serialize their JSON-friendly representation
2. **Consistent deserialization:** Parsing returns `HashWithIndifferentAccess` with the `HashAccess` module mixed in for method-style access
3. **Immutability:** Deserialized hashes are deeply frozen to prevent accidental mutation

### API

```ruby
# Serialization: Ruby → JSON string
Busybee::Serialization.to_json({ orderId: 123, user: User.find(1) })
# => '{"orderId":123,"user":{"id":1,"name":"Alice",...}}'

# Deserialization: JSON string → frozen hash with method access
hash = Busybee::Serialization.from_json('{"orderId":123}')
hash[:orderId]     # => 123
hash["orderId"]    # => 123
hash.orderId       # => 123
hash.order_id      # => 123 (snake_case → camelCase lookup)
hash.frozen?       # => true
```

### HashAccess Module

The `Busybee::Serialization::HashAccess` module provides method-style access with automatic snake_case to camelCase conversion:

- `hash.order_id` looks for `"order_id"` first, then `"orderId"`
- Nested hashes also get this behavior
- Only responds to methods that correspond to existing keys (no silent `nil` returns)

All Client operation modules, Job, and Testing helpers route through this module. Grep for `Serialization.to_json` and `Serialization.from_json` to find call sites.

## Hooks Module

`Busybee::Hooks` is the instrumentation system: lifecycle hooks enabling middleware (transactions, retry logic) and observation (metrics, tracing, error reporting). Hooks fire around three nouns, each with its own carrier: **jobs** (`Busybee::Job`), **workers** (`Busybee::Worker::Status`), and **calls** (`Busybee::Client::Call`). Job hooks are the richest (wrapping + observing); worker hooks are observation-only; call hooks observe as well, except `before_call`, which propagates and can therefore stop a call from reaching the wire. Each carrier exposes `context_tags` (low-cardinality metric labels) and `logging_context` (high-cardinality log fields), the uniform projection a hook reads to emit metrics or structured logs.

### Job as the Hook Target

Job hooks receive the `Busybee::Job` itself:

```ruby
Busybee.configure do |c|
  c.before_perform { |job| job.context[:span] = tracer.start_span(job.type) }
  c.after_perform(status: :failed) { |job| Sentry.capture_exception(job.error) }
end
```

Job is the authoritative lifecycle object; there is no separate "event" mirror. The concerns a hook reads or annotates live on the Job through typed helper POROs, with readers delegated onto Job and writers kept internal to the POROs:

- **`Job::Payload`**: immutable facts from the activation protobuf: `key`, `type`, `variables`, `headers`, `retries`, `priority`, `deadline`, `process_instance_business_id`.
- **`Job::BusinessId`**: the business ID the job arrived with and one staged through `Job#process_instance_business_id=`, which `complete!` sends; it mirrors Zeebe's own rejections at staging time, since the completion that would hit them comes later. Job owns the reader and the setter.
- **`Job::Activation`**: receive-time context: `source`, `buffered`, `worker`, `worker_class`, `worker_status`, `fail_job_backoff`. Populated by the Runner and Worker as the job is dispatched; `fail_job_backoff`, like `worker_status`, is no label and stays out of `context_tags` and `logging_context`.
- **`Job::Resolution`**, the outcome: `status` (starts `:ready`), `result`, and the error trio (`error`, `error_message`, `error_code`), plus predicates (`ready?`, `completed?`, `failed?`, `errored?`, `resolved?`). Advanced exactly once, by the Job lifecycle methods (`complete!` / `fail!` / `throw_bpmn_error!`).
- **`Job::Timestamps`**: monotonic + UTC stamp pairs and the duration projections derived from them (see [Job Lifecycle Timestamps](#job-lifecycle-timestamps)).
- **`Job::Context`**: an opaque key/value bag for cross-hook scratch (the tracing-span use case above).

Hooks don't write framework state on the Job: there are no public setters for status or result, and the framework records outcomes through an underscore seam (`_record_result` / `_record_error`, the idiom `Client::Call` uses).

Two cardinality-aware projections aggregate state across the POROs for instrumentation:

- `job.context_tags`: low-cardinality, safe for metric labels (the per-carrier key sets are the table in [hooks.md](hooks.md#metrics-and-logs-the-two-projections), pinned by `spec/busybee/hooks/context_tags_table_spec.rb`)
- `job.logging_context`: high-cardinality superset, for structured log fields; never the `result` (workflow-instance data), and an error as `error_class` + `error_message`, like `Client::Call`

#### Short-Circuiting a Job

Hooks **may resolve the job**, and that is the supported way to short-circuit it. The safety property isn't "the job must not be resolved"; it's "perform must not run against a resolved job, and automatic resolution must not fire on top of a manual one." Both are `ready?` questions, so each step asks `ready?` at the moment it arrives:

| Asked by | Gates |
|----------|-------|
| `run_hooked_perform` | `validate_inputs!` |
| `run_perform_hooks` | `before_perform`, then the `around_perform` chain |
| `Hooks.run`, before each `before_perform` hook (`STANDS_DOWN`) | every `before_perform` hook registered after one that resolves the job |
| `record_perform`, the chain's core | `timed_perform` |
| `complete_automatically` / `handle_perform_exception` | automatic completion / failure |

`after_perform` is gated only on `perform_started_at` (and a thread not being killed), so it fires however the attempt ended. `resolved? && !perform_started_at` is `log_short_circuit`'s test.

Gating per line item rather than once on entry is what makes the invariant temporal: once a `before_perform` resolves the job, the later `before_perform` hooks and the whole `around_perform` chain are skipped, because by then there is nothing to gate or wrap. The invariant it buys is **no perform-like hook fires on a job settled before perform was attempted**, which is the naming law (`*_perform` = usercode lifecycle, `*_job_*` = system lifecycle) made mechanical. The system-lifecycle hooks are ungated and bracket every activated job.

Resolving is the only short-circuit: skipping a yield cancels nothing (see [Around Chains](#around-chains)). And `Job#complete!` warns when the result axis was already claimed by perform's return value, since set-once precedence otherwise drops caller-supplied variables silently.

### Job Lifecycle Timestamps

`Job::Timestamps` captures six monotonic + UTC timestamp pairs, written via `job.timestamps.stamp!(name)`:

| Name | Stamped |
|------|---------|
| `activated_at` | Runner receives the job |
| `execution_started_at` | `perform_job` begins |
| `perform_started_at` | right before `instance.perform` |
| `perform_finished_at` | right after `instance.perform` returns or raises (stamped in an `ensure`) |
| `resolved_at` | top of `resolve!` (complete / fail / throw) |
| `executed_at` | Runner finishes the job (`execute_job`) |

Per-moment readers are forwarded on Job (`job.activated_at`, `job.executed_at`, …), default `:utc`, pass `:monotonic` for the raw clock. Monotonic values back the seven duration projections (`perform_duration_ms`, `execution_duration_ms`, `total_duration_ms`, etc.); UTC values appear in structured log output. Accessors return `nil` before stamping.

### Hook Registration

The hook names encode which of the Job carrier's two lifecycles a hook belongs to: **`perform` in the name means the usercode lifecycle** (`before_perform` / `around_perform` / `after_perform`, tightly scoped to the worker's `perform` method), while **`job` in the name means the job's system lifecycle** (`on_job_activated` / `on_job_executed` / `on_job_not_executed` / `around_job_execution`, the distributed-system view: activation, buffering, validation, the response back to the engine). This mirrors the `perform_*` vs `execution_*` timestamp families.

`after_perform` fires at perform-envelope exit whenever perform was attempted (`perform_started_at` is set), however the attempt ended, short of a kill of its thread. A job a hook short-circuited, or that failed input validation, never reaches it, so a hook that must fire on every exit path is `on_job_executed`. `on_job_not_executed` is that hook's complement: exactly one of the two closes every activated job's bracket, with the exceptions listed in [One Closer per Activated Job](internal/job_execution_flows.md#one-closer-per-activated-job).

Hooks are registered via `Busybee.configure`, which delegates to `Busybee::Hooks` (one registration method per `HOOK_TYPES` entry):

```ruby
Busybee.configure do |c|
  c.before_perform { |job| ... }
  c.after_perform(status: :failed) { |job| Sentry.capture_exception(job.error) }
  c.around_perform { |job, perform| Datadog::Tracing.trace(job.type) { perform.call } }
end
```

Storage is plain arrays (one per hook type). Each entry is `{ callback:, filters: }`. FIFO ordering. No locking or concurrent data structures: hooks are registered at configure time and never modified after workers start.

The arrays live in a hash behind the private `Hooks.registry` accessor, which `hooks_for` reads. `Hooks` has no test-isolation API of its own: `Busybee::Testing::HookRegistry` is the one place that reaches the accessor, to snapshot, swap and restore the registry for the testing helpers.

### Prefiltering

The whole filter concern (vocabulary, validation, and matching) lives in `Busybee::Hooks::Filters`, whose `matches?` is what `Hooks` calls to select the hooks a target fires. `FILTERS` declares, per noun, each key's **domain** (`:name`, `:class`, `:boolean`, `:error`) and its **vocabulary** where one is closed:

- **Job hooks:** `job_type:`, `worker_class:`, `status:`, `bpmn_process_id:`, `source:`, `buffered:`, `error:`
- **Worker hooks:** `worker_class:`, `job_type:`, `worker_mode:`, `reason:`, `error:`
- **Call hooks:** `rpc:`, `status:`, `grpc_status:`, `error:`

A top-level `nil` filter value is dropped at registration: `nil` means "don't filter on this key," so programmatic composition (`reason: maybe_reason`) degrades to no-op rather than never-fire.

**Registration refuses a filter that could never match**, under one rule: *a filter is invalid if it cannot match any value the key can hold at that hook's moment*. The check runs the real matcher against those values, so validation and matching cannot disagree. It has two inputs: the key's vocabulary from `FILTERS`, and `MOMENTS`, which narrows a vocabulary where the carrier has not filled it in yet (`before_call` sees `status: :pending` and nothing else). Arrays are validated element by element. **A Proc is refused** on every key, so all matching is busybee's own code. Shape is checked separately against `SHAPES`, which is what rejects a value no matcher rule could consume.

`MOMENTS` is also the source of `hooks.md`'s [Filter Scope by Moment](hooks.md#filter-scope-by-moment) table. Around-hooks appear in it because `run_chain` selects matching hooks *before* building the chain, so their filters see the entry state.

At fire time, `Filters.matches?(hook, target)` reads each filter key off the target (`target.public_send(key)`, nil-safe) and applies `match?`. A Class value (`worker_class:`) matches a Module filter it is, descends from or includes (`klass <= filter`), and a String, Symbol or Regexp by its own name exactly, so `worker_class: "OrderWorker"` or `/Order/` work regardless of load order and never reach a subclass. Any other value matches by **name equivalence**, under which String and Symbol are interchangeable (`status: "failed"` matches `:failed`, and `job_type: :charge_card` matches `"charge_card"`), or a Regexp by pattern, or a boolean by equality. Matching calls the plain methods, `klass <= filter`, `value.is_a?`, `klass.name` and `error.class.name`, so a class that overrides `name` matches by the name it gives, the same name its default job type comes from; never the filter's `===`. A `name` that isn't a String (nil for an anonymous class) matches no name. A raise while matching is busybee's crash, handled as any busybee error at that site. Empty filters match everything (vacuous truth). A filter value may also be an **array**, which matches if any element matches: `job_type: %w[create_shipment assign_driver]` fires for either, and the elements may mix matcher types.

**`error:` is the one error filter, and it has its own semantic table** (`error_match?`, not the generic layers): the filter describes the error, or its absence. Uniform across all three nouns:

| `error:` filter | matches when |
|-----------------|--------------|
| `false` | no error present |
| `true` | any error present |
| Class / Module | `error.is_a?(filter)`: hierarchy and mixin, like `rescue` |
| String | the error's own class name, exactly |
| Regexp | the error's own class name, by pattern |
| Array | any element matches (mixed kinds fine; `nil` elements rejected at registration) |

Name-domain matchers (String/Regexp) never see ancestry; hierarchy matching takes the live constant. With no error present, only `false` matches. Values outside the table are rejected loudly at registration. The carriers' `error_class` *readers* serve the projections (`context_tags`' scalar label), not filtering.

Because filters resolve by sending the key name to the target, every filter key must name a real reader on its noun's carrier (`Job`, `Worker::Status`, or `Client::Call`). Most line up directly; the exception is `job_type`, whose underlying protobuf field is `type`: `Job::Payload` aliases `job_type` to `type` (and `Job` delegates it) so `job_type:` filters resolve. A filter key that the target does not respond to reads as `nil` and silently never matches.

### Hook Invocation

Worker and Runner call `Hooks` directly at each job lifecycle moment (e.g. `Hooks.run(:on_job_executed, job, safe: true)`). See the [flows doc](internal/job_execution_flows.md) for which hook fires where, and which run safe.

| Entry point | What it does |
|-------------|--------------|
| `Hooks.run(type, target, safe: false)` | Runs all matching hooks of a type, in registration order ([Flat Runs](#flat-runs)) |
| `Hooks.would_fire?(type, target)` | Whether any hook of a moment the target never reached matches it ([Flat Runs](#flat-runs)) |
| `Hooks.run_chain(type, target, safe:, &core)` | Nests the matching around hooks around the core block ([Around Chains](#around-chains)) |
| `Hooks.classify_hook_error(target, safe:)` | Decides what a hook's error does ([Error Policy](#error-policy)) |
| `Hooks::Metering.metered_by(meter)` | Times hook code alone ([Metering](#metering)) |

#### Flat Runs

**`run`** takes one of two policies:

- **`safe: false`** (the default) lets errors propagate: the perform triple's `before_perform` and `after_perform`, and `before_call`.
- **`safe: true`** logs and continues to the next hook: the observing hooks, which are the `on_*` family and `after_call`.

For a moment in `STANDS_DOWN` (`before_perform`, read through `ready?`), a hook that settles a target still open when the run began stops the run, and `run` returns how many matching hooks it skipped (0 otherwise). A target already settled on entry fires every hook, which is what `fire_busybee_hooks` gets for a job built resolved.

**`would_fire?`** reads the keys that moment pins in `Filters::MOMENTS` as met. It backs the short-circuit line's "and one or more perform hooks" clause: `Worker.run_perform_hooks` asks it of `before_perform` (when the job arrived resolved) and `around_perform` (when the chain is skipped whole), and `log_short_circuit` asks it of `after_perform`.

#### Around Chains

`run_chain` builds a nested lambda chain from the matching around hooks (via `Busybee::Hooks::Chain`) and wraps the core block. The first-registered hook is outermost. There are two forms: **propagating** (`Chain.build_propagating`, for `around_perform`) and **safe** (`Chain.build_safe`, for `around_job_execution` and `around_call`). With zero matching hooks a safe chain is its classifying core alone (see [Error Policy](#error-policy)); a propagating chain is the bare core.

**Results live on the carrier.** The chain knows nothing about any carrier's outcome and `run_chain` returns `nil`. A core whose result matters records it on its carrier, as `Worker.record_perform` does with `job._record_result` and `Client::Call#attempt`'s with `_record_result` / `_record_error`. So middleware can't "forget" the result: it's read back from the carrier, never from the chain's return value.

**What `perform.call` returns.** Every link returns the value of the continuation below it, so each hook's `perform.call` returns the core's value whatever the hooks between return:

| Core | Value |
|------|-------|
| Both job cores | `job.result` as it stands before automatic completion: the vars a `complete!` sent from perform or a hook, otherwise perform's Hash return. `nil` when neither left a Hash, though automatic completion then records `{}` |
| Both job cores, with `complete_job_on_success` off | perform's own return, once it ran. `record_perform` hands it back unrecorded, and `run_perform_hooks` catches it from inside the chain for `perform_job` to return |
| `around_job_execution`'s, after an error | `nil` after any error `perform_job` handles. A `Shutdown` (a `shutdown_on` match among them) and an error outside `StandardError` raise through it instead |
| The call core | The attempt's response, `nil` when it errored |

**The chain always descends, once.** Both forms hold to it:

- **At least once.** A hook that returns without yielding has its continuation forced, so skipping a yield is never a cancellation: the one way to short-circuit is to resolve the job. In a propagating chain, a hook that raises before it yields does stop the descent; in a safe chain, a swallowed one doesn't.
- **At most once** per link invocation. A link's continuation records its first descent's value or error, of any class, in a per-invocation `Chain::Descent`. A repeat logs a warning and returns that value or re-raises that same error object, so nothing below the link runs twice, and the safe chain's identity check still treats the error as one from below. A repeat made from another thread while the first descent is still running returns nil.

#### Errors Through a Chain

**Propagating: seen from where it is entered, the chain raises what its core raised.** Each link reads its `Descent`'s error once its hook is done:

- **The hook returned** (normally, or after a forced continuation): the error is raised again. So rescuing `perform.call` never swallows it, and every outer link sees the same object.
- **The hook raised its own error over it:** that error goes to `settle_behind`, and the link then raises the error from below in its place, outside the hook's rescue so the hook's error never becomes its `cause`.
- **Nothing came from below** (the hook raised before the descent, or after a good one): its own error passes as raised.

**Safe: a link classifies only its own error.** `safe:` describes *hook*-error policy, not what becomes of an error raised by the work; swallowing one would report it as `Ignoring error raised by a hook` with a source location pointing into the worker. So each link tells an error from below by identity, against its `Descent`:

- **An error from below that the hook lets out** is re-raised untouched.
- **A `StandardError` from below that the hook swallows** stays swallowed.
- **A `StandardError` from below that the hook raises its own error over** stays swallowed too, and the hook's error is classified as if nothing had come from below: an ordinary one is logged; a `Shutdown` or a `shutdown_on` match leaves the link at once, not held; a fire alarm is raised as itself.
- **A `Shutdown` or a fire alarm from below** leaves the link even when the hook rescued it, so `around_job_execution` or `around_call` middleware can't keep the worker from stopping or the process from exiting. A hook's own error raised over one goes to `settle_behind`.

**`settle_behind`** decides what a hook's own error does when raised over an error from below, by busybee's three tiers. A *fire alarm* here is an error that is neither a `StandardError` nor a `Shutdown`:

| From below | The hook's ordinary error | Its `Shutdown`, or `shutdown_on` match | Its fire alarm |
|------------|---------------------------|----------------------------------------|----------------|
| An ordinary error (propagating chain only) | logged | held | raised as itself |
| A `Shutdown` | logged | logged | raised as itself |
| A fire alarm | logged | logged | logged |

- **Logged** means as a swallowed hook error.
- **Held** means kept in the chain run's `Chain::Held`, the first one only (any later one is logged), and raised by the chain's outer lambda as it exits, unless a fire alarm is leaving instead. A `shutdown_on` match is found by `classify_hook_error`, read from `$!` inside the hook's rescue, and it is the `Shutdown` wrap that is held.
- **Raised as itself,** a fire alarm is passed on by every outer link.

**Keeping perform's error as the job's outcome** is `Worker.run_around_perform`'s part, since `Chain` knows no carrier. Its core block remembers the error it raised. When the chain exits on a different exception (a held `Shutdown`, or a hook's fire alarm), it records that error on the job first. `perform_and_resolve` then hands `handle_perform_exception` the job's recorded error as the outcome to fail the job with, and the exception that left the chain as the one to escalate.

#### Error Policy

**`classify_hook_error(target, safe:)`** is the single error policy, so it can't drift between invocation sites:

- `Busybee::Worker::Shutdown` always propagates.
- An error matching the target's `shutdown_on` classes (worker config and gem-level) is wrapped in `Shutdown` and propagated.
- Anything else propagates when `safe: false` and is logged and swallowed when `safe: true`.

**It must be called from inside a `rescue`**: it reads the in-flight exception from `$!`, which is what lets its bare `raise`s re-raise the original and the `Shutdown` wrap pick that up as `cause`.

**`protect_allowing_shutdowns(target, safe:, &block)`** is the catch half: it runs the block and routes any `StandardError` it raises through `classify_hook_error` (a `Shutdown`, or a fire alarm, passes untouched). `run` uses it. Propagating chains bypass it: their errors classify later, at `perform_and_resolve`'s rescue, so autofail runs before the Shutdown wrap (the E3 ordering in the flows doc). The one exception is a hook's own error raised over the core's, which `settle_behind` classifies at once, holding the wrap until the chain exits.

**`Chain`'s classifying core.** `build_safe` seeds its fold with the core wrapped in the same policy at `safe: false`, so the classification boundary exists even when no hook is registered. Without it, an error matching `shutdown_on` that escaped `perform_job` would escalate to a graceful shutdown only when some unrelated hook happened to be listening, and otherwise report the worker as crashed (`:crash` rather than `:unhealthy`).

**`Worker::Shutdown.triggered_by?(error, worker_class)`** is what "matches `shutdown_on`" means everywhere, for [`perform_job`](#perform_job-lifecycle) (steps 4 to 6) and `classify_hook_error` alike. An error matches when it, or any error down its `cause` chain, is an instance of a class in the worker's `shutdown_on` or `Busybee.shutdown_on_errors` (a nil or configuration-less worker class leaves only the gem-wide list). Each error is visited once, so a cycle ends. The walk stops at a class busybee handles on its own (`Shutdown::HANDLED_BY_BUSYBEE`, which `Configure.shutdown_on_refusal` also reads, so the setters refuse the same list):

- **a `Shutdown`,** since an error raised while one unwinds (a hook's, during a stop) carries it as `cause` and is not its trigger;
- **a `Busybee::GRPC::Error`,** so a listed raw gRPC status matches the adopter's own gRPC calls, never busybee's.

#### Metering

`Hooks::Metering.metered_by(meter)` (`hooks/metering.rb`) times hook code alone, for its block, on this thread (a fiber-local):

- **Counted:** every callback `run` or `Chain` calls runs inside `meter.counting` (`as_user_code`).
- **Not counted:** busybee's own work nested in one runs inside `meter.not_counting` (`as_busybee_code`): an around hook's descent through its continuation, and every `Logging` write.
- **Outside it:** filter matching and error classification.

So nested hooks are timed once, and a `metered_by` nested in a counted hook starts uncounted, so it never undoes a count its meter didn't take. Where metering itself raises in `Logging` (a trap can't take the clock's lock), the line is written unmetered.

The runner meters a handback with its `TeardownClock` (see [Teardown Deadline](#teardown-deadline)); everywhere else no meter is set, and `as_user_code` and `as_busybee_code` are each a plain `yield`. The module requires nothing, so `Logging` loads it without the hooks.

### Worker and Call Hooks

Worker- and call-level hooks are observing rather than wrapping, each with its own carrier, with one gate among them, noted below:

- **Worker hooks** (`on_worker_started`, `on_worker_stop_requested`, `on_worker_stopping`, `on_worker_shutdown`) fire from `Runner#run!` / `#stop!` at the four lifecycle moments, each with a fresh frozen `Worker::Status` snapshot. See [Runner Module](#runner-module) for the run lifecycle and where each fires.
- **Call hooks** (`before_call`, `around_call`, `after_call`) fire through the `Client::Call` seam: `before_call`/`after_call` bracket the logical operation, `around_call` wraps each attempt. Each receives the `Client::Call` carrying the rpc, resolved status, gRPC status, attempt count, and durations. `before_call` runs propagating (`Hooks.run` without `safe:`), and that is the gate: an error raised there aborts the call before any attempt, and the caller sees it. `around_call` and `after_call` are safe chains, so an error in either is logged and swallowed while the call proceeds.

  **No reentry.** `Client#run_hooked` wraps the whole seam in `Call.without_reentry`, a fiber-local latch that raises `Busybee::ReentrantCall` for a client call made while one is already in progress on this thread. Since a client call is synchronous, that condition is reachable only from inside one of its own hooks, so the latch forbids exactly the call-hook case and leaves job and worker hooks free to use the client. Unguarded, a hook that calls recurses without a floor and terminates in `SystemStackError`, which is not a `StandardError` and pierces every safe layer. `Call` exposes no client, but a hook can still reach one through `call.job.client`. The guard raises *before* claiming the latch, so a refusal cannot clear the outer call's.

**Retries stay busybee-owned.** gRPC's service-config retry policy (`grpc.enable_retries` + a retry-policy JSON) is not used in place of `with_retry`: retries performed inside the gRPC core are invisible to the `Call` carrier, so `attempts` would undercount, `backoff_ms` would lie, and the call seam would lose its per-attempt view ("how many attempts, and why"). Every retry busybee performs runs through `Call#attempt`, wrapped by `around_call`, counted on the carrier. If retry needs grow, extend the visible layer (e.g. a retry-count knob on `with_retry`, today hardcoded to a single retry when `grpc_retry_enabled`) rather than delegating to the invisible one.

### The Request's Writable Window

`Call#request` is the protobuf message the stub is handed, and hooks may write to it. The invariant is that **the freeze belongs to the wire, not to the call**: each attempt begins with a writable request and seals it the instant the send returns, success or failure. Both halves live in `Call#attempt`: `reopen_request` ahead of the `around_call` chain, `@request.freeze` in an `ensure` on the chain's core, so a non-recoverable error still seals what was sent.

That places the whole writable window ahead of each send and none of it after, which is what lets `after_call` be trusted as a record of what the engine received. Each simpler placement leaves a hole: freezing when `before_call` returns forbids `around_call` from writing at all; freezing at resolution leaves post-yield `around_call` past the wire and still writable; freezing only on success leaves a *failed* call's request writable though it went out. The wire runs on every attempt, so freezing at or before it is undone by the retry, and freezing after it would have to wait out the retries; a per-attempt copy is the one placement that needs no conditional.

**`reopen_request` must round-trip through the wire format.** `Google::Protobuf` returns a **frozen** copy from both `dup` and `clone` (a deliberate deviation from Ruby's own contract, where `dup` drops frozen state and only `clone` keeps it), and it propagates to repeated fields and nested messages. The writable copy comes from `Google::Protobuf`'s own codec instead (encode the message, parse it straight back), at roughly 2.6 µs; `Call#reopen_request` holds the expression. Substituting `dup` degrades **silently**: the retry's request comes back frozen, the `FrozenError` from a hook writing to it is swallowed by the observing chain, and the retry quietly sends the previous attempt's message. `spec/busybee/client/request_mutation_spec.rb` pins it by asserting distinct per-attempt values, which is the assertion `dup` cannot satisfy.

**`Client#run_hooked` reads `call.request` at each send** rather than closing over its argument. Under a per-attempt copy the local would pin the first attempt's message and discard every hook that ran after it.

From `before_call` a `FrozenError` would propagate, but the hooks that can meet a sealed request are the observing ones, so in practice it is logged and swallowed under the ordinary hook-error policy. grpc-ruby serializes a frozen message without complaint, and no busybee request type carries a map field, the one shape whose freeze semantics would need proving apart from repeated and nested fields.

### Call Correlation Context

A `Client::Call` correlates itself to the executing Job and the runner's `Worker::Status` by capturing them from thread-locals at construction (exposed as `call.job` / `call.worker_status`). They are seeded per single-carrier window by class methods on `Call`, `Call.with_job(job)` / `Call.with_worker_status(ws)`, read via `Call.current_job` / `Call.current_worker_status`, each restored to its prior value on block exit. **Fall-through safety** lives in the reader: when a job is present, `current_worker_status` returns `job.worker_status` (a separately-seeded status can't override it), so a Call's two carriers can never disagree. The correlation lives on `Call`, not `Hooks`: only `Call#initialize` reads it.

The carriers seed with different **window widths**:

- **`job`: narrow (the perform-only crutch).** `Worker.perform_job` wraps its whole body in `Call.with_job(job)`, so `before/around/after_perform`, `perform`, and autofail/autocomplete (everything that "runs as part of perform") correlate to the job. It is *not* seeded for the runner-level `around_job_execution` middleware, which sit *outside* `perform_job` and already hold the Job as their carrier.
- **`worker_status`: wide (every job-in-scope window).** Nothing but `job.worker_status` reaches the runner's snapshot, so each per-job window seeds it through `Runner#with_fresh_worker_status(job)`: stamp a fresh point-in-time `Worker::Status` onto the job, then `Call.with_worker_status(job.worker_status)`: one object in both places. It runs at activation, at execution (wrapping the `around_job_execution` chain and `perform`), again around `on_job_executed` (a fresh re-stamp, so completion-time gauges are reported rather than the possibly long-ago start), and twice on the handback path: once around the wire call, once around `on_job_not_executed` carrying any handback error on the worker's own axis. A job-less **fetch scope** (`Call.with_worker_status(worker_status)` around polling `with_each_job`, stream open, Hybrid's polls) attributes the `ActivateJobs`/stream-open Call to the worker before any job exists. Each worker moment's firing (`Runner#fire_worker_hooks`, all four `on_worker_*`) seeds the very status its hooks receive, on whichever thread fires it.

A Call folds a **curated** correlation subset, not the carriers' full `context_tags`/`logging_context` (those stay right for logging the Job and Worker *directly*). It takes worker identity (`worker_class`, `job_type`, `worker_mode`; `worker_name` logging-only, since it can be per-run-unique) and job identity (`job_type`, `bpmn_process_id`, `element_id`, `source`; `job_key` / `process_instance_key` / `process_instance_business_id` logging-only (the last only when the job has one)), the worker's `job_type` winning where both are present, and excludes lifecycle telemetry: job timestamps, worker gauges, and `retries` (which reads like the call's `attempts` but means the engine's retry budget). The composition lives in `Call#{worker,job}_correlation_{tags,logging}`.

## Testing Module

`Busybee::Testing` provides RSpec integration for both BPMN integration tests (against a real Zeebe cluster) and unit tests (no Zeebe required).

### Architecture

- `testing.rb`: Entry point. When RSpec is defined, loads the helpers, includes `Helpers` into examples tagged `:busybee`, and installs the `around`s behind the `without_busybee_hooks:` and `busybee_foreign_jobs:` metadata, which apply to every example whether it opted in or not. It also clears the process-wide [fire alarm](#fire-alarm) before every example.
- `testing/helpers.rb`: Integration test helpers (`deploy_process`, `with_process_instance`, `activate_job`, etc.) that talk to Zeebe via gRPC. `Helpers` also includes the other helper modules and `Matchers`, so it is the one module an example needs. `with_process_instance` keeps its key in a local for its own cancel, and pushes it on the example's enclosure stack (`busybee_process_instances`, outermost first), whose top is `process_instance_key`.
- `testing/foreign_jobs.rb`: `Testing::ForeignJobs`, which activated jobs a workflow test hands back (see [Foreign Jobs](#foreign-jobs)).
- `testing/error.rb`: `Testing::Error`, a `StandardError` outside the `Busybee::Error` family, and its subclasses. `NoJobsAvailable`, with `NoJobAvailable` as an alias, is raised by `activate_job` and `activate_jobs(expected:)`, and rescued by `have_available_jobs`, which lets any other error through. `ProcessStillRunning` and `NoCurrentProcessInstance` are raised by `assert_process_completed!`.
- `testing/helpers/builders.rb`: The carrier builders (`build_test_job`, `build_test_raw_job`, `build_test_worker_status`, `build_test_call`, `build_test_client`), and the test worker's (`build_test_worker`, `start_test_worker`). See [Carrier Builders](#carrier-builders).
- `testing/client.rb`: `Testing::Client`, a real `Busybee::Client` subclass that overrides the private `stub`. Everything above the wire is genuine: a doubled client sits *above* `run_hooked`, the seam call hooks hang off, so with one in place no call hook can fire. Programming keeps grpc-ruby's contract (`client.on(:rpc) { … }`), matching the internal `FaultInjectionGateway` so both sides teach one vocabulary. Unprogrammed, every RPC in `Hooks::Filters::RPCS` answers from `DEFAULT_RESPONSES` with an empty response (a spec pins the two lists together), except `stream_activated_jobs`, a known gap: `open_job_stream` asks for `return_op: true` and `JobStream` executes and cancels the operation it gets back, which no default message can stand in for.
- `testing/runner.rb`: `Testing::Runner`, the test worker behind `build_test_worker` / `start_test_worker`. A `Runner` subclass run synchronously in the spec's thread: `start` fires T0 through the shared `start!`, `activate(jobs)` runs Polling's per-job intake minus the fetch (`activate_job`, then `execute_job` or the hand-back once stopping), and `stop!` fires T1 and then the shared `Runner#teardown`. Everything past intake is base-class code. It reports no `worker_mode` (overriding `Runner#worker_mode`) and activates with `source: nil`, since no transport stands behind it; `run!` raises.
- `testing/helpers/execution.rb`: `execute_worker`, over a worker class (start, activate, stop, so all four hook levels fire) or a held test worker (activate only).
- `testing/hook_registry.rb`: `Testing::HookRegistry`, the only code that reaches `Hooks`' private registry: `isolated` snapshots and restores it, `with_only` swaps in a registry holding only the named types and records what it suppressed. Not a helper itself; the helpers below are built on it.
- `testing/helpers/hook_scoping.rb`: `without_busybee_hooks` and `isolate_busybee_hooks`; a registry swap through `Testing::HookRegistry` keyed by the word in the hook's name. `testing.rb` installs an `around` that applies it from `without_busybee_hooks:` metadata, through the module-level `HookScoping.without`, since that example may not include the helpers. `HookRegistry` also records what is currently suppressed, as `HookRegistry.suppressed?(type)`.
- `testing/helpers/hook_firing.rb`: `fire_busybee_hooks`, one moment fired against a built carrier (see [Firing One Moment](#firing-one-moment)).
- `testing/helpers/support.rb`: Private module-level helpers shared by integration test methods.
- `testing/timings.rb`: The durations the harness defaults to, and the only place they are written down. Separate from `Busybee::Defaults`, which an adopter sizes for production in an initializer the test environment usually loads too. Named after the helpers that read them (`ACTIVATE_JOB_TIMEOUT_MS`, not `DEFAULT_POLLING_REQUEST_TIMEOUT_MS`).
- `testing/matchers/`: Custom RSpec matchers for both integration and unit testing, defined on `Busybee::Testing::Matchers` with `RSpec::Matchers::DSL` rather than on `RSpec::Matchers`, so they reach only the examples that include `Helpers`.

#### Foreign Jobs

`ForeignJobs` is built per activation from the enclosure stack and the mode. Inside a `with_process_instance` block, it refuses:

- **By default (`:refuse`),** any job whose `processInstanceKey` isn't the top's.
- **Accepting (`:accept`),** only the enclosing blocks' jobs.

The mode is module state on `Busybee::Testing`, set and restored by `with_foreign_jobs`, behind both the metadata and `accepting_foreign_jobs`.

`Helpers.activate_own_jobs` (in `helpers/support.rb`) activates until enough of its own jobs are in hand (one for `activate_job` and `max_jobs:`, N for `expected:`), a poll comes back empty, or the wait runs out. It asks each poll only for what's still missing and keeps its own by key, since a lock lapsing mid-wait re-offers a job.

It hands each foreign one back through `fail_job` with:

- **its own retries,** at least one, since the engine raises an incident for a handback carrying none;
- **a backoff** of `FOREIGN_JOB_BACKOFF_MS` times the distinct jobs refused so far in that activation, capped at `FOREIGN_JOB_MAX_BACKOFF_MS`. With no backoff, a refused older job would win every activation and starve the example's own; with a flat one, the oldest few come back before the rest of a long queue has been seen.

#### Carrier Builders

Nothing the builders return is doubled: a real `ActivatedJob` proto, a real `Status`, a real `Call` driven through its underscore seam, so a hook under test reads the real projections. For `build_test_job`:

- **No hooks fire while it builds.** Job fixtures are built under `HookRegistry.with_only` (every hook suppressed), since resolving one runs a real call and would otherwise fire the hooks the spec is about to observe.
- **Given a `worker_class:`,** it takes that class's `job_type` when no `type:` is passed (as `build_test_worker_status` derives its `job_type`), and its resolved `fail_job_backoff` (`RuntimeConfig.new.resolve_for`, as `Testing::Runner` resolves it), the value `Runner#activate_job` would hand it.
- **With `status: :failed` and no `error:`,** it fails with a `RuntimeError` raised in the builder, so it carries a backtrace like one out of `perform`.

#### Firing One Moment

`fire_busybee_hooks` goes through `Hooks.run` / `Hooks.run_chain` with `safe: false`, inside the scopes the runner would set for that moment: the host-app boundary (for job and worker moments), and the correlation context (the job's worker status; for the perform triple, the job too; for a worker moment, the status fired). A test worker converts to its `status`. Because the `before_perform` re-check lives in `Hooks.run`, a hook that resolves the job skips the later ones here too.

On a job, an around moment's continuation stands in for perform, and what it returns goes where production's would:

- **Normally,** a Hash it returns is recorded as the job's result, and `perform.call` returns that result.
- **For a `complete_job_on_success false` worker** (the job's `worker_class`, else its attached worker; none known reads as on), nothing is recorded and `perform.call` returns the continuation's own value, or the job's result when a hook had resolved the job before the continuation's turn, as when perform never runs.

It raises on a carrier of the wrong noun, and when `HookRegistry.suppressed?` says the moment was emptied rather than never registered.

### Worker Unit Testing

`execute_worker` raises nothing a job's failure would: the job carries its outcome (`status`, `result`, `error`, `error_code`, `error_message`), and the three worker matchers (`fail_job`, `complete_job`, `throw_bpmn_error_on`) call `execute_worker` and then read those off the job. A `Worker::Shutdown` does propagate, as it would from `run!`.

### When to Use Matchers vs. execute_worker Directly

The matchers cover the common case: assert job status and optionally verify error/vars/code. Use `execute_worker` directly when you need to:
- Check what reached the wire, via `client.received(:publish_message)` on the job's `build_test_client`
- Inspect side effects between execution and assertion
- Hold the worker open across several runs (`start_test_worker`)
- Test retry/idempotency scenarios that call `perform_job` directly

`spec/demo/spec/workers/delivery/complete_driver_delivery_worker_spec.rb` is the long form, reading `publish_message` requests back off the test client.

### Matchers

| Matcher | Subject | Chains | Purpose |
|---------|---------|--------|---------|
| `fail_job(job)` | Worker class | `.with_error(class, msg)` | Asserts job failed with optional error match |
| `complete_job(job)` | Worker class | `.with_vars(hash)`, `.with_no_vars` | Asserts job completed with optional return value match |
| `throw_bpmn_error_on(job)` | Worker class | `.with_code(code, message: msg)` | Asserts BPMN error thrown with optional code/message match |
| `have_available_jobs` | Block | none | Integration: asserts jobs exist |
| `have_received_variables(hash)` | ActivatedJob | none | Integration: asserts job variables |
| `have_received_headers(hash)` | ActivatedJob | none | Integration: asserts job headers |
