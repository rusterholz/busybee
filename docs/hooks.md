# Hooks

Busybee's hook system lets you attach your own code to the lifecycle moments that matter in a worker process: a job arriving, your `perform` method running, a worker shutting down, a gRPC call going over the wire. Hooks serve two roles:

- **Middleware:** wrapping work with behavior of your own: database transactions around `perform`, tracing spans, tenancy scoping.
- **Observation:** feeding your metrics, logging, and error-reporting systems: Datadog distributions per call, Sentry reports per failed job, a worker-liveness dashboard.

You register hooks once at boot, typically in the same `Busybee.configure` block as the rest of your configuration. Each hook receives a single rich carrier object for its subject, and optional filters let a hook fire only for the slice of traffic it cares about.

> For a working example of a full observability integration built on hooks, see the [Dropship Co. demo app](../spec/demo/README.md): its monitoring UI is fed entirely by the hooks described here.

## Table of Contents

- [Hooks at a Glance](#hooks-at-a-glance)
- [The Three Subjects](#the-three-subjects)
- [Metrics and Logs: The Two Projections](#metrics-and-logs-the-two-projections)
- [Registering Hooks](#registering-hooks)
- [Filtering](#filtering)
  - [Filter Keys by Subject](#filter-keys-by-subject)
  - [How Filters Match](#how-filters-match)
  - [Matching on Errors](#matching-on-errors)
  - [Filter Scope by Moment](#filter-scope-by-moment)
  - [When a Filter Is Refused](#when-a-filter-is-refused)
- [Job Hooks](#job-hooks)
  - [Two Lifecycles, One Naming Rule](#two-lifecycles-one-naming-rule)
  - [The after_perform Hook](#the-after_perform-hook)
  - [Wrapping perform: Middleware](#wrapping-perform-middleware)
  - [What perform.call Returns](#what-performcall-returns)
  - [Short-Circuiting a Job](#short-circuiting-a-job)
  - [Calling complete! After perform Returns](#calling-complete-after-perform-returns)
  - [Rescuing an Error From perform.call](#rescuing-an-error-from-performcall)
  - [Resolving After perform Raises](#resolving-after-perform-raises)
  - [Gates Before, Middleware Around](#gates-before-middleware-around)
  - [Watching the System Lifecycle](#watching-the-system-lifecycle)
  - [What a Handback Looks Like](#what-a-handback-looks-like)
  - [Stops That Skip the Handback](#stops-that-skip-the-handback)
  - [Job Hooks Across Threads and Fibers](#job-hooks-across-threads-and-fibers)
  - [Reading the Job](#reading-the-job)
- [Worker Hooks](#worker-hooks)
  - [The Four Moments](#the-four-moments)
  - [Reading Worker::Status](#reading-workerstatus)
  - [Stop Reasons](#stop-reasons)
  - [When an Error Arrives During a Stop](#when-an-error-arrives-during-a-stop)
- [Call Hooks](#call-hooks)
  - [Reading the Call](#reading-the-call)
  - [Changing the Request Before It's Sent](#changing-the-request-before-its-sent)
  - [A Call Hook Can't Make a Call](#a-call-hook-cant-make-a-call)
  - [Fetching Is Observed at Dispatch](#fetching-is-observed-at-dispatch)
- [When Hooks Raise](#when-hooks-raise)
  - [Declaring the Worker Unhealthy From a Hook](#declaring-the-worker-unhealthy-from-a-hook)
  - [Raising an Error Your Worker Lists in shutdown_on](#raising-an-error-your-worker-lists-in-shutdown_on)
  - [Errors Outside StandardError](#errors-outside-standarderror)
  - [Errors From Hooks That Fire During a Shutdown](#errors-from-hooks-that-fire-during-a-shutdown)
  - [A Raised Error Stops the Hooks After It](#a-raised-error-stops-the-hooks-after-it)
  - [What the Swallow Doesn't Cover](#what-the-swallow-doesnt-cover)
- [Keep Hook Bodies Fast](#keep-hook-bodies-fast)
  - [Where on_worker_stop_requested Runs](#where-on_worker_stop_requested-runs)
- [Hooks and Threads: Own What You Spawn](#hooks-and-threads-own-what-you-spawn)
  - [The Failure Mode](#the-failure-mode)
  - [The Drain Pattern](#the-drain-pattern)
- [Observing Deferred Resolutions](#observing-deferred-resolutions)
- [Testing Your Hooks](#testing-your-hooks)
  - [Test Isolation](#test-isolation)

---

## Hooks at a Glance

```ruby
# config/initializers/busybee.rb (or anywhere during app boot)
Busybee.configure do |config|
  # Middleware: wrap every perform in a database transaction
  config.around_perform do |job, perform|
    ApplicationRecord.transaction { perform.call }
  end

  # Observation: report every failed job, with full structured context
  # (a fail!("card declined") carries a message but no exception)
  config.on_job_executed(status: :failed) do |job|
    Sentry.capture_exception(job.error || RuntimeError.new(job.error_message), extra: job.logging_context)
  end

  # Observation: time every gRPC call to the workflow engine
  config.after_call do |call|
    StatsD.distribution("zeebe.call_ms", call.network_ms, tags: call.context_tags)
  end

  # Observation: know why each worker process stopped
  config.on_worker_shutdown do |worker|
    Rails.logger.info("[workers] #{worker.worker_name} stopped: #{worker.reason}")
  end
end
```

Hooks run synchronously, on the thread doing the work they're attached to. [Keep them fast](#keep-hook-bodies-fast); if a hook needs to do something slow (network writes, disk flushes), hand the work to a thread or executor you own, and read [Hooks and Threads](#hooks-and-threads-own-what-you-spawn) before you do.

## The Three Subjects

Hooks attach to three subjects, and every hook receives its subject's **carrier**, one object holding everything there is to know at that moment:

| Subject | Hooks | Carrier | Character |
|---------|-------|---------|-----------|
| **Job** | `before_perform`, `around_perform`, `after_perform`, `on_job_activated`, `around_job_execution`, `on_job_executed`, `on_job_not_executed` | `Busybee::Job`, the live job object | Middleware + observation |
| **Worker** | `on_worker_started`, `on_worker_stop_requested`, `on_worker_stopping`, `on_worker_shutdown` | `Busybee::Worker::Status`, a frozen snapshot | Observation only |
| **Call** | `before_call`, `around_call`, `after_call` | `Busybee::Client::Call`, a per-operation record | Observation, plus a gate before the call |

Job hooks get the **live Job** because they are a control seam where middleware participates: wrap `perform` in a transaction, annotate the job's context, let an error propagate to fail the job. Worker hooks get the **frozen Worker::Status** because they are pure observation: the snapshot carries no `stop!`/`kill!` controls and is frozen, so a hook cannot steer the runner from inside an observation. Each firing gets a fresh snapshot; a `nil` reader means "not known yet" (for example, `reason` before the worker's stop begins).

## Metrics and Logs: The Two Projections

All three carriers expose the same pair of projections, so one observation pattern works everywhere:

- **`context_tags`**: a low-cardinality Hash, safe to use as **metric labels**: names (job type, BPMN process and element ids, worker class and mode, RPC), how a job arrived (source, buffered) and outcomes (status, stop reason, gRPC status, error class name). High-cardinality values such as keys, counts, timestamps, the hostname and messages are in its sibling, `logging_context`. A key with no value is left out.
- **`logging_context`**: a high-cardinality superset of `context_tags`, meant for **structured log fields**: keys, timestamps, counters, durations (on the worker and call carriers; a job's are [readers](#reading-the-job)), and an error as `error_class` and `error_message`. A job's `logging_context` never carries its `result`, which holds workflow-instance data; log what you need from it deliberately. It is also what busybee's own JSON log lines carry for the job, worker or call they concern.

Each carrier's `context_tags` keys:

| Carrier | `context_tags` keys |
|---------|---------------------|
| `Job` | `job_type`, `bpmn_process_id`, `element_id`, `worker_class`, `source`, `buffered`, `status`, `error_class` |
| `Worker::Status` | `worker_class`, `job_type`, `worker_mode`, `reason`, `error_class` |
| `Client::Call` | `rpc`, `status`, `grpc_status`, `error_class` |
| `Client::Call` inside a running worker | adds `worker_class`, `job_type`, `worker_mode` |
| `Client::Call` made with a job | adds `job_type`, `bpmn_process_id`, `element_id`, `source` |

```ruby
config.on_job_executed do |job|
  StatsD.increment("jobs.executed", tags: job.context_tags)          # bounded label set
  Rails.logger.info("job executed #{job.logging_context.to_json}")   # the full picture
end
```

The split exists because metrics systems price by label cardinality while log systems don't: send `logging_context` to a metrics backend and you'll blow out its index; send only `context_tags` to your logs and you'll wish you had the job key. Every key in `context_tags` also appears in `logging_context` with the same value.

## Registering Hooks

Every hook type is a method on the configuration surface: pass filters as keyword arguments, and the hook body as a block. The block receives the carrier.

```ruby
Busybee.configure do |config|
  config.before_perform { |job| ... }
  config.around_perform(job_type: "charge_card") { |job, perform| ... }
  config.after_call(rpc: :publish_message) { |call| ... }
end
```

Things worth knowing:

- **Register at boot.** Hooks are meant to be registered while your app boots (a Rails initializer is the natural home) and left alone; there is no supported way to add or remove hooks while workers are running.
- **Multiple hooks per type are fine** and run in registration order, whether you registered them in one `Busybee.configure` block, several, or through the `Busybee.before_perform`-style shorthand. An `around_*` chain nests: the first-registered hook is outermost. Hooks registered from separate Rails initializers follow the order Rails loads them in, sorted by path within `config/initializers/`.
- **Hooks are global, filters give them scope.** All workers in a process share one hook registry; use `worker_class:`/`job_type:` filters to scope a hook to particular workers.
- **Registration fails loudly.** An unknown hook name, an unknown filter key for that subject, or a filter *value* that could never match raises `ArgumentError` at boot, not silently at fire time. See [When a Filter Is Refused](#when-a-filter-is-refused).

## Filtering

Filters decide whether a registered hook fires for a given event. A hook with no filters always fires. A hook with several filters fires only when **all** of them match.

```ruby
# Only failed jobs of one type
config.after_perform(job_type: "charge_card", status: :failed) { |job| ... }

# Any signal-driven worker stop
config.on_worker_shutdown(reason: /\Asig/) { |worker| ... }

# Backpressure the engine answers a call with (a fetch's isn't seen here: see Fetching Is Observed at Dispatch)
config.after_call(grpc_status: :resource_exhausted) { |call| ... }
```

### Filter Keys by Subject

Each filter key reads the same-named attribute off the carrier:

| Subject | Filter keys |
|---------|-------------|
| Job | `job_type:`, `worker_class:`, `status:`, `bpmn_process_id:`, `source:`, `buffered:`, `error:` |
| Worker | `worker_class:`, `job_type:`, `worker_mode:`, `reason:`, `error:` |
| Call | `rpc:`, `status:`, `grpc_status:`, `error:` |

Useful value vocabularies: job `status:` is `:ready` / `:complete` / `:failed` / `:error`; job `source:` is `:poll` / `:stream`; call `status:` is `:pending` / `:succeeded` / `:errored`; worker `worker_mode:` is `:polling` / `:streaming` / `:hybrid`. For `reason:` see [Stop Reasons](#stop-reasons), and for `rpc:` see [Reading the Call](#reading-the-call).

### How Filters Match

A filter value can be more than a literal:

| Filter value | Matches when |
|--------------|--------------|
| Symbol / String | the attribute spells the same thing; the two are interchangeable, so `status: "failed"` and `status: :failed` are one filter, and `job_type: :charge_card` finds a job type of `"charge_card"`. A class matches by its exact name only, so `worker_class: "BillingWorker"` matches `BillingWorker` and none of its subclasses |
| Regexp | the attribute matches the pattern (Class attributes match on their name, so `worker_class: /\AOms::/` works) |
| Class or Module | the attribute is that class, a subclass of it, or a class that includes the Module (so `worker_class: BillingWorker` also matches every subclass of `BillingWorker`) |
| Array | **any** element matches; elements may mix all of the above |
| `nil` | always: `nil` means "don't filter on this key" |

The `nil` rule is there for programmatic composition: `config.on_worker_shutdown(reason: ENV["ONLY_REASON"]&.to_sym) { ... }` degrades to "fire for every reason" when the variable is unset, rather than never firing.

```ruby
# Array: either job type
config.around_perform(job_type: %w[create_shipment update_shipment_status]) { |job, perform| ... }

# Class: a base worker and every worker that inherits from it
config.on_job_executed(worker_class: BillingWorker) { |job| ... }

# Regexp against class names: every worker in one namespace
config.on_job_executed(worker_class: /\ALogistics::/) { |job| ... }
```

**In a Rails initializer, name your app's classes as Strings or Regexps.** They can't be autoloaded while initializers run, so `worker_class: BillingWorker` there raises `NameError` as the app boots. To keep the Class form, which also matches subclasses, register the hook in a `Rails.application.config.after_initialize` block.

**A namespace is not a superclass.** `worker_class: Logistics`, where `Logistics` is the module your workers are defined inside, matches none of them: `Logistics::ShipWorker` lives in that module but doesn't include it. Match a namespace by name, with `/\ALogistics::/`.

A filter takes no Proc: registering one raises `ArgumentError`. For a condition the matchers above can't express, test it inside the hook.

### Matching on Errors

The `error:` filter is available on all three subjects, and it has its own semantics: the filter describes the error, or its absence.

| `error:` value | Matches when |
|----------------|--------------|
| `false` | no error is present |
| `true` | any error is present |
| a Class or Module | `error.is_a?(...)`; inheritance and mixins count, like `rescue` |
| a String | the error's own class name, exactly |
| a Regexp | the error's own class name, by pattern |
| an Array | any element matches (elements may mix kinds; `nil` elements are rejected at registration) |

```ruby
# Any timeout raised by perform, by class hierarchy
config.after_perform(error: Faraday::TimeoutError) { |job| ... }

# Timeouts from any library, by name pattern
config.after_perform(error: /Timeout/) { |job| ... }

# Jobs that finished clean
config.on_job_executed(error: false) { |job| ... }
```

Two details to keep straight:

- **Name matchers don't see ancestry.** `error: "StandardError"` matches only an error whose class is literally named `StandardError`; to match a hierarchy, pass the Class itself. This mirrors `rescue`: hierarchy matching needs the live constant.
- With **no error present**, only `false` matches; every other matcher requires an error to exist.

Each carrier also has an `error_class` reader (the error's Class, or nil). Its name is the `error_class` label of [`context_tags`](#metrics-and-logs-the-two-projections). Filtering always goes through `error:`, matched against the exception itself.

### Filter Scope by Moment

A filter key belongs to a subject, but what the carrier can *hold* depends on when the hook fires. A hook that runs before the work has an outcome cannot be filtered on that outcome, and asking for one is refused at registration.

| Hook | What is already true when it fires |
|------|------------------------------------|
| `before_perform`, `around_perform`, `on_job_activated`, `around_job_execution` | `status:` is `:ready`; no error yet, so only `error: false` matches |
| `after_perform`, `on_job_executed` | any `status:`, including `:ready` for a job that never resolved; any error |
| `on_job_not_executed` | `status:` is `:ready` and there is no error: the job was handed back unworked, so nothing ever happened to it |
| `before_call`, `around_call` | `status:` is `:pending`; no `grpc_status:` and no error yet |
| `after_call` | `status:` is `:succeeded` or `:errored`; `grpc_status:` is set |
| `on_worker_started` | no `reason:` and no error; the worker has only just come up |
| `on_worker_stop_requested` | `reason:` is set; no error |
| `on_worker_stopping`, `on_worker_shutdown` | `reason:` is set; an error may or may not be present |

**The around-hooks are the ones that surprise people.** Filters are evaluated when busybee *selects* which hooks to run, which for an around-hook is before its block is entered, so an `around_call` sees a pending call, never a succeeded one. To act on an outcome, filter the matching `after_` hook, or branch on the carrier inside your block.

Three keys have **open** vocabularies and are only shape-checked: `job_type:` and `bpmn_process_id:` are yours, and `reason:` takes any Symbol, though the [stop reasons](#stop-reasons) busybee sets are a documented set.

### When a Filter Is Refused

Registration raises `ArgumentError` when a filter could not match anything, ever:

```ruby
config.after_perform(status: :completed) { |job| ... }
# ArgumentError: after_perform filter status: :completed can never match.
#                status is :ready, :complete, :failed or :error when after_perform fires.

config.before_perform(status: :complete) { |job| ... }
# ArgumentError: before_perform filter status: :complete can never match.
#                status is :ready when before_perform fires.

config.after_perform(job_type: 42) { |job| ... }
# ArgumentError: after_perform filter job_type: 42 cannot express a match.
#                job_type: accepts String, Symbol or Regexp, or an Array of these.
```

Arrays are checked element by element, so one bad entry is refused even when its neighbors are fine.

## Job Hooks

### Two Lifecycles, One Naming Rule

A job has two lifecycles, and the hook names tell you which one you're attaching to:

- **`perform` in the name → your code's lifecycle.** `before_perform`, `around_perform`, and `after_perform` are scoped tightly to your worker's `perform` method, the natural home for business-level middleware and outcome reporting.
- **`job` in the name → the system's lifecycle.** `on_job_activated`, `around_job_execution`, `on_job_executed`, and `on_job_not_executed` follow the job through busybee's machinery: activation, buffering, validation, automatic completion/failure, the response back to the engine.

Here is where each fires, in order:

```mermaid
sequenceDiagram
    participant E as Engine
    participant B as busybee
    participant H as Your hooks
    participant P as Your perform

    E->>B: a job, by poll or stream
    B->>H: on_job_activated
    Note over B: buffer wait (buffered workers only)
    alt a stop reached the job first
        rect rgba(230, 120, 30, 0.12)
            Note over E,P: Handed Back: nothing runs
            B->>E: hand the job back, retries kept
            B->>H: on_job_not_executed
        end
    else the job runs
        rect rgba(60, 130, 220, 0.10)
            Note over E,P: Executed
            B->>+H: around_job_execution opens
            Note over B: input validation
            B->>H: before_perform
            B->>+H: around_perform opens
            H->>+P: perform.call runs perform
            Note over B,P: output validation as perform returns (a failure raises, and auto-fails)
            P-->>-H: returns or raises
            H-->>-B: around_perform closes
            B->>E: auto-complete or auto-fail
            B->>H: after_perform, however perform exited
            H-->>-B: around_job_execution closes
            B->>H: on_job_executed
            Note over B,P: a hook that resolves the job early skips perform and the perform hooks<br/>still ahead of it, except middleware in an around_perform chain already open
        end
    end
```

A job the worker still had in hand when a shutdown arrived ends at `on_job_not_executed` instead of `on_job_executed`. Exactly one of the two fires for every job the runner activated, unless the worker's stop is [one that may skip hooks](#stops-that-skip-the-handback).

| Hook | Fires | Receives |
|------|-------|----------|
| `on_job_activated` | the moment the runner receives the job, before any buffer wait | `job` |
| `around_job_execution` | around the whole system envelope: validation, perform, automatic resolution | `job, perform` |
| `before_perform` | after input validation, before the `around_perform` chain opens | `job` |
| `around_perform` | wrapped immediately around `perform` | `job, perform` |
| `after_perform` | when the perform envelope exits, **however it exited** | `job` |
| `on_job_executed` | when the runner finishes with a job it ran, on every exit path short of a kill or an unrecoverable error | `job` |
| `on_job_not_executed` | when the runner hands a job back unworked instead of running it: a shutdown reached it first | `job` |

### The after_perform Hook

**`after_perform` is an `ensure` on your code.** Once `perform` was attempted, it fires however the attempt turned out: completed, failed, BPMN-errored, or still unresolved because the resolution call itself didn't reach the engine. It runs *after* automatic completion and failure, so the outcome is already on the job when you read `status` and `error`.

It doesn't fire when:

- **`perform` never ran**, because a hook [short-circuited](#short-circuiting-a-job) the job or a required input was missing. A hook that must observe every exit path, including those, belongs on `on_job_executed`.
- **The process ended mid-`perform`**, by a forced stop or a stop that outlives `shutdown_wait_timeout`.

**A job arriving here can still be yours to settle.** When the engine was never successfully told (a resolution call that failed, or a `perform` that handed the work to a background thread), `job.status` is `:ready`, and you can resolve it:

```ruby
config.after_perform do |job|
  job.fail!(job.error || "worker never resolved this job") if job.ready?
end
```

**An error you raise from `after_perform` propagates**, like the rest of the perform family. Where it lands depends on the worker and the job:

- **The worker is already stopping** on a `Shutdown` or an error that ends the process, raised before `after_perform` by `perform`, `before_perform`, `around_perform` or automatic completion: your error is only logged, whatever the job's state, and the job goes as that stop sends it.
- **Otherwise, if the job is still unresolved:** it's failed with your error.
- **Otherwise, if the job already settled:** your error is logged against the job rather than re-resolving it, and kept as `job.error` unless the job already carries one. An auto-completed job reaches `on_job_executed` as `:complete`, with your error.

### Wrapping perform: Middleware

`around_perform` and `around_job_execution` receive `(job, perform)`; calling `perform.call` runs the rest of the chain. **Call it exactly once, and always call it.**

```ruby
# A transaction around the business logic only
config.around_perform(job_type: "update_order_status") do |_job, perform|
  Oms::Record.transaction { perform.call }
end

# A tracing span around the whole system envelope, including auto-fail
config.around_job_execution do |job, perform|
  Datadog::Tracing.trace("busybee.job", resource: job.job_type) { perform.call }
end
```

Which of the two you want follows from the naming rule: a transaction belongs around *your code* (`around_perform`: an auto-fail gRPC call has no business inside it), while an APM span usually wants the *whole story* (`around_job_execution`, including validation failures and automatic resolution).

Scoping a job to its tenant works the same way. In a Rails app each job starts with fresh `Current` attributes ([Each Job in Its Own Unit of Work](workers.md#each-job-in-its-own-unit-of-work)), so a tenant set in middleware lasts for that job alone:

```ruby
config.around_job_execution do |job, perform|
  Current.tenant_id = job.variables["tenant_id"]
  perform.call
end
```

Rules of the middleware road:

- **The chain always descends.** If your middleware returns without calling `perform.call`, busybee logs a warning and runs the rest of the chain anyway. Skipping the yield is not how you cancel a job; [resolving it](#short-circuiting-a-job) is.
- **It descends only once.** A second `perform.call` logs a warning and hands back what the first one returned, or raises again what the first one raised, without running anything below your hook a second time.
- **Watch for wrappers that yield only sometimes**, such as a lock helper given a timeout (the with_advisory_lock gem's, given `timeout_seconds:`, skips its block when the lock is taken): the job runs anyway, without the lock. Resolve the job yourself when the wrapper doesn't yield.
- **The return value is safe.** Your worker's result is harvested from the job itself, not from the chain's return value, so middleware can't lose it by returning something else.
- **A hook can resolve the job**, and that's how you [short-circuit](#short-circuiting-a-job) one. `complete!`, `fail!`, and `throw_bpmn_error!` are legal from any job hook.
- **Adjusting the job short of resolving it is also yours.** `update_timeout` and `update_retries` are legal from every hook, so middleware that knows the work ahead is slow can buy it more time before yielding.
- **Errors your middleware raises** fail the job from `around_perform`, and are logged and swallowed from `around_job_execution`, which is observing (see [When Hooks Raise](#when-hooks-raise)).

### What perform.call Returns

Middleware can log or measure what the work produced without reaching back into the job. What `perform.call` returns depends on who completes the job:

| What happened | In a worker that auto-completes (the default) | In a `complete_job_on_success false` worker |
|---------------|-----------------------------------------------|---------------------------------------------|
| `perform` returned | the job's result: the vars a `complete!` in `perform` sent, otherwise the Hash `perform` returned, or nil if neither left one | what `perform` returned, as it was returned and whatever it is |
| a hook resolved the job before `perform` could run | the vars its `complete!` sent, or nil | the same |

In an auto-completing worker, if `perform` leaves no Hash and `around_perform` middleware then calls `complete!`, `perform.call` returns nil in the `around_perform` hooks and the vars that `complete!` sent in `around_job_execution`.

A job's result is a frozen `HashWithIndifferentAccess`.

When `perform` raises, in either kind of worker, `around_perform` middleware gets the error from `perform.call` (see [Rescuing an Error From perform.call](#rescuing-an-error-from-performcall)). In `around_job_execution`, busybee has already dealt with the error by then, and `perform.call` returns nil, as it does when `around_perform` middleware raised the error. The exception is an error that stops the worker, which `perform.call` raises there too: a `Busybee::Worker::Shutdown`, the form a `shutdown_on` match arrives in, or any other error that isn't a `StandardError`. It leaves your middleware even if you rescue it, so the worker still stops.

### Short-Circuiting a Job

Sometimes the right answer is "don't do this work." The job's already been fulfilled by an earlier attempt; the downstream service is in a known outage and trying would just burn a retry; this tenant is paused for maintenance. **Resolve the job from a hook and busybee stands down.** A gate like that belongs in `before_perform` (see [Gates Before, Middleware Around](#gates-before-middleware-around)):

```ruby
config.before_perform(job_type: "ship_order") do |job|
  # Already shipped by a previous attempt: tell the engine and skip the work.
  shipment = existing_shipment(job)
  job.complete!(tracking_number: shipment.tracking_number) if shipment
end
```

Resolving the job from `around_perform`, before `perform.call`, works too: busybee still skips `perform`, but not the `around_perform` middleware registered inside yours, because **the chain always descends**. Keep calling `perform.call` as you always would; whether work happens is decided by whether the job is still unresolved.

Once a hook resolves the job:

- **`perform` does not run**, and neither does automatic completion or automatic failure, nor input validation if the job was resolved before validation. Nothing runs against a job the engine already considers finished.
- **Later `before_perform` hooks are skipped.** If a `before_perform` hook resolves the job, every other `before_perform` hook registered after it is skipped, so two gates never both act on one job. Hooks run in [registration order](#registering-hooks), so the first gate you register is the first to decide.
- **The rest of the perform family stands down too.** The `around_perform` chain is entered only for a job still unresolved, and `after_perform` fires only once `perform` was attempted. So a short-circuit from `on_job_activated` means none of the three perform hooks fire, one from `before_perform` means the `around_perform` chain is never entered, and one from `around_perform` means `after_perform` doesn't fire. *perform* in the name means the hook belongs to your code's lifecycle.
- **The system-lifecycle hooks still fire**, every time. Nothing a `before_perform` hook does skips `on_job_activated`, `around_job_execution` or `on_job_executed`: they bracket every job that reached your process, short-circuited or not. That is where you observe this.
- **busybee logs it** at `info`: `Skipping perform for <type> job #<key>, already resolved by a hook`, or, when a perform hook registered for that job didn't fire, `Skipping perform and one or more perform hooks for <type> job #<key>, already resolved by a hook`.

**Scope your hook carefully.** A registration with no filters applies to every worker in the process, so a short-circuit meant for one job type will quietly skip all of them. Use the [filters](#filtering) (`job_type:`, `worker_class:`) and prefer the narrowest one that expresses the intent.

### Calling complete! After perform Returns

In a worker that auto-completes (the default), **once `perform` has returned a Hash, that Hash wins.** A `complete!` from `around_perform`, after `perform.call`, transmits the Hash `perform` returned, not the variables you pass, because the job's result is captured once and the work's own answer takes precedence. busybee warns when this discards variables you supplied. The variables you pass are still checked against the worker's [output contract](workers.md#strict-output-validation): if they break it, `complete!` raises and the job fails.

**A Hash that breaks the contract itself** (a required output missing, or an undeclared one present) fails the job. `perform.call` raises, as an error from `perform` itself would: the code after it doesn't run, and a transaction around it rolls back. Rescuing that error and calling `complete!` doesn't get the job through either: `complete!` checks the Hash `perform` returned as well as the variables you pass, raises, and the Hash is never sent.

In a `complete_job_on_success false` worker none of this applies: `perform`'s return isn't the job's result, so any `complete!` sends, and is checked on, the variables you pass it.

### Rescuing an Error From perform.call

**Rescuing `perform`'s error in `around_perform` middleware doesn't stop it.** When your middleware returns, the error leaves the chain anyway, outer middleware sees it, and the job fails with it. What `perform.call` raises, in every hook of the chain, is what `perform` raised, unless an error that ends the process is unwinding instead.

**Raising an error of your own over it doesn't replace it either.** Yours is logged and `perform`'s goes on, except in two cases:

- **Your error stops the worker:** a `Busybee::Worker::Shutdown`, or an error your worker lists in `shutdown_on`. busybee holds the stop until the chain exits, so middleware outside yours still sees `perform`'s error and the job fails with it, then the worker stops.
- **Your error ends the process:** anything that is neither a `StandardError` nor a `Shutdown`. It unwinds as itself.

To give the job a different outcome, resolve it before you return, as the next section shows.

**Retry through the engine, not in middleware.** Rescuing an error from `perform.call` and calling it again gets you the same error back, and the job fails with it. The engine already retries a failed job while it has retries left, after the job's [backoff](workers.md#fail_job_backoff); set the retry count in your process model (see [Retries, Incidents and Poison Pills](operating.md#retries-incidents-and-poison-pills)).

### Resolving After perform Raises

Middleware that rescues `perform`'s error can still decide what the engine hears, by resolving the job before it returns. The most useful form throws a BPMN error, so a Ruby exception becomes a boundary event your process model handles:

```ruby
config.around_perform(job_type: "lookup_customer") do |job, perform|
  perform.call
rescue Crm::NotFound => e
  job.throw_bpmn_error!("CUSTOMER_NOT_FOUND", e.message)
end
```

The engine gets the BPMN error, and the job carries it: `job.status` is `:error`, `job.error_code` is `"CUSTOMER_NOT_FOUND"`. `perform`'s error still leaves the chain, as [it always does](#rescuing-an-error-from-performcall), but busybee doesn't fail a job that is already settled. It logs the error at `info` (`Ignoring error from lookup_customer job #<key>, already error`) and still checks it against `shutdown_on`, so an error that should stop the worker stops it. Given a code, as here, rather than the exception, `throw_bpmn_error!` leaves `job.error` nil, so `after_perform` and `on_job_executed` read the code and message, and `perform`'s error is in that `info` line.

`complete!` settles the job the same way, for when the engine should see success while your app records a failure. `rescue Crm::NotFound; job.complete!(found: false)` completes the job, and both `job.result` (`{"found" => false}`) and `job.error` (the `Crm::NotFound`) are on the job for `after_perform` and `on_job_executed`. Letting the job fail and handling the incident in your process model is usually the clearer choice.

### Gates Before, Middleware Around

**Put skip logic in `before_perform`, and resources in `around_perform`.** The `around_perform` chain opens only once every `before_perform` hook has let the job through, so middleware that checks out a connection, takes a lock or opens a transaction never does it for a job that isn't going to run.

The flip side: `before_perform` runs *before* that chain, so a `before_perform` hook can't rely on anything `around_perform` middleware sets up, such as a checked-out connection, an open transaction, or a tenant or locale context. A gate that needs a resource checks it out and releases it on its own:

```ruby
config.before_perform(job_type: "ship_order") do |job|
  paused = Tenant.connection_pool.with_connection do
    Tenant.exists?(id: job.variables["tenant_id"], paused: true)
  end
  job.fail!("tenant paused for maintenance") if paused
end
```

### Watching the System Lifecycle

`on_job_activated` and `on_job_executed` bracket the job's whole visit to your process, and they're the natural feed for per-job records:

```ruby
config.on_job_activated     { |job| Monitoring.job_arrived(job) }
config.on_job_executed      { |job| Monitoring.job_finished(job) }
config.on_job_not_executed  { |job| Monitoring.job_handed_back(job) }
```

`on_job_activated` fires before any buffer wait, so on a streaming worker the gap between it and execution is visible as `job.buffer_latency_ms`. `on_job_executed` then fires for every job the worker actually ran, on every exit path: completed, failed, or left unresolved because the resolution call itself failed.

**A job the worker never got to run closes the bracket at `on_job_not_executed`.** When a shutdown arrives with jobs in hand (polled, streamed, or waiting in the buffer), busybee hands each one straight back to the engine rather than starting work it can't finish. That includes the job whose own `on_job_activated` hook declared the worker unhealthy, or whose `around_job_execution` middleware did before calling `perform.call`: it is in hand, and nothing has been tried.

Exactly one of `on_job_executed` and `on_job_not_executed` fires for every activated job, short of [a stop that may skip hooks](#stops-that-skip-the-handback). That is what makes an in-flight gauge come back to zero across a deploy:

```ruby
config.on_job_activated    { Gauge.increment(:in_flight) }
config.on_job_executed     { Gauge.decrement(:in_flight) }
config.on_job_not_executed { Gauge.decrement(:in_flight) }
```

### What a Handback Looks Like

**The engine sees a handback as a failure report.** busybee returns the job with a `fail_job` call carrying the message `Worker shutting down`, its retry count untouched, and the worker's [`fail_job_backoff`](workers.md#fail_job_backoff) (5 seconds by default), so the engine records a failed job and offers it again once that backoff has passed. A job activated with no retries left goes back with one, since a task's `retries` [counts attempts](workers.md#automatic-failure-error-handling). Your call hooks see `rpc: :fail_job` like any other failure report.

**On busybee's side nothing was attempted**, so `job.status` is still `:ready` and `job.error` is `nil`.

**If the handback call itself couldn't reach the engine**, the job goes back the slower way instead, when its activation times out. You can tell which happened by reading `job.worker_status.error`, because a failure there belongs to the shutting-down worker rather than to the job.

### Stops That Skip the Handback

After either of these two shutdowns, jobs that were activated but not yet started return to the engine only when their activation times out. busybee may also skip hooks of any kind, closing hooks included, rather than run more code in that state, so don't count on a particular hook firing:

- **`kill!`**, the forced stop behind a second termination signal, hands nothing back. It discards whatever is still buffered, and logs how many jobs it dropped; a worker partway through a batch it fetched by polling logs that it discards the rest, without a count.
- **Any error other than a `StandardError` or a `Shutdown`**, such as a `NoMemoryError` or a `NotImplementedError`, tells every worker in the process to exit immediately rather than make more calls in that state, so no worker hands anything back. That holds even when the error arrives after a graceful stop has begun. One that strikes a handback itself, in the call to the engine or in `on_job_not_executed`, then propagates, crashing the process.

A graceful stop can also be cut off partway: one the `busybee` command ends because it outlived [`shutdown_wait_timeout`](operating.md#what-a-stop-waits-for) skips whatever it hadn't reached yet, hooks included.

### Job Hooks Across Threads and Fibers

**Whenever a job is buffered** (the default on streaming and hybrid workers), its hooks run on two different threads. `on_job_activated` runs on the pump thread pulling jobs off the stream; every later hook runs on the thread that picks that job back out of the buffer. Anything thread-affine (a thread-local, an open span you meant to close, a connection checked out of a pool) will not survive the crossing. Hang it on [`job.context`](#reading-the-job) instead, which travels with the job. Polling workers, and streaming workers configured `buffer: false`, activate and execute on one thread; `job.buffered?` tells you which case you're in.

**The same caution applies to fibers, and more quietly.** busybee tracks which job and worker a client call belongs to in fiber-local storage, which is what makes `call.job` work without you passing anything. Under a fiber scheduler, such as `async` or `falcon`, work that hops between fibers leaves that behind, and nothing raises: calls simply stop being correlated to the job that made them. If you run workers that way, treat `job.context` as the carrier and don't rely on ambient correlation.

**A slow `on_job_activated` can overlap `on_job_not_executed` for the same job.** It takes a buffered worker whose pump thread is still in that hook when a stop's [`shutdown_wait_timeout`](configuration.md#shutdown_wait_timeout) runs out. Unless the `busybee` command ends the stop first, the worker then hands the job back itself and fires `on_job_not_executed` on its own thread. Each hook fires once, and `on_job_activated` starts first, unless the pump thread spent the whole timeout in busybee's own brief work between receiving the job and starting that hook, which only something like a log write that hangs could cause; then `on_job_not_executed` can start first.

### Reading the Job

The carrier is the same `Busybee::Job` your worker sees: everything in [Direct Job Access](workers.md#direct-job-access) applies: `key`, `type`, `variables`, `headers`, `retries`, `deadline`, the status predicates, and so on. Hooks get some additional context on top:

**Activation facts**, how the job got here:

| Reader | Value |
|--------|-------|
| `job.source` | `:poll` or `:stream`, the receive path that delivered it |
| `job.buffered?` | whether it waited in a runner buffer |
| `job.worker_class` | the worker class handling it |
| `job.worker` | the worker *instance* (available once perform setup begins) |
| `job.worker_status` | a [`Worker::Status`](#reading-workerstatus) snapshot of the worker processing it |

`job.worker_status` is how job hooks see worker-level gauges (buffer depth, job counters) as each job passes through, rather than only at the four worker-lifecycle moments. It is taken when the job is activated, when it starts executing and when it's done, or, for a job handed back, as the handback begins, before `on_job_not_executed`. It doesn't change during `perform`: its `reason` stays `nil` there even after the worker's stop has begun. To notice a stop from inside a long `perform`, have an `on_worker_stop_requested` hook set a flag your `perform` reads.

**Outcome:** `job.status`, `job.result`, `job.error`, `job.error_class`, `job.error_message`, `job.error_code`, and the predicates (`ready?`, `complete?`, `failed?`, `error?`, `resolved?`).

**Timestamps:** each lifecycle moment, readable as UTC (default) or monotonic (`job.executed_at(:monotonic)`); `nil` until stamped:

| Timestamp | Stamped when |
|-----------|--------------|
| `activated_at` | the runner took the job in: off the stream, or, for a polled job, as its turn in the batch came |
| `execution_started_at` | the execution envelope opened |
| `perform_started_at` | `perform` began |
| `perform_finished_at` | `perform` returned or raised |
| `resolved_at` | the job resolved (complete / fail / BPMN error) |
| `executed_at` | the runner finished with the job |

**Durations**, computed from the monotonic stamps, in milliseconds, `nil` until both ends exist:

| Reader | Measures |
|--------|----------|
| `buffer_latency_ms` | activation → execution start (the wait in a streaming or hybrid worker's buffer; a polled job's wait behind its batch comes before activation, so it isn't counted) |
| `setup_duration_ms` | execution start → perform start (validation, before-hooks) |
| `perform_duration_ms` | your `perform` method |
| `resolution_duration_ms` | execution start → resolved |
| `post_resolution_ms` | resolved → runner finished |
| `execution_duration_ms` | execution start → runner finished |
| `total_duration_ms` | activation → resolved |

**Cross-hook scratch:** `job.context` is a key/value bag for your hooks' own state, for carrying something from one hook to a later one. Here a feature flag is read once, as the job starts, so `perform` and every hook after it see the same answer even if the flag flips mid-job:

```ruby
config.around_job_execution do |job, perform|
  job.context[:pricing] = Flipper.enabled?(:new_pricing) ? "new" : "old"
  perform.call
end
config.on_job_executed { |job| StatsD.increment("jobs.executed", tags: ["pricing:#{job.context[:pricing]}"]) }
```

`around_job_execution` opens for every job that reaches `on_job_executed`, including one a hook short-circuits or one that fails input validation; a `before_perform` hook would miss those.

Primitive values you put in `job.context` also show up in `job.logging_context`; complex objects stay out of the logs.

Something you open and must close, such as a tracing span, belongs in one `around_perform` with an `ensure`, not in a `before_perform` and `after_perform` pair: a job a later `before_perform` resolves, or one whose `before_perform` raises, never reaches `after_perform`.

```ruby
config.around_perform do |job, perform|
  span = Tracer.start_span(job.job_type)
  perform.call
ensure
  span&.finish
end
```

## Worker Hooks

### The Four Moments

A worker process run has four observable moments, in order:

| Hook | Fires when |
|------|-----------|
| `on_worker_started` | the run began; the worker is about to start fetching jobs |
| `on_worker_stop_requested` | the worker's stop began, whatever began it: a signal, a health trigger, your code, the gateway ending the stream, or a crash |
| `on_worker_stopping` | the worker began its shutdown drain: intake is closed and the job in flight has finished; jobs still buffered go back next |
| `on_worker_shutdown` | the run is over; the closing snapshot carries the final counters, `reason`, and `error` |

Here is a whole run in order, with the job hooks its stop runs on the way out:

```mermaid
sequenceDiagram
    participant S as Whatever stops it
    participant R as busybee
    participant H as Your hooks
    participant E as Engine

    R->>H: on_worker_started
    loop until a stop begins
        E->>R: jobs, each run through the job hooks
    end
    S->>R: stop (a signal, a health trigger, your code, the gateway, a crash)
    Note over R: intake closes
    S->>H: on_worker_stop_requested, on the thread that began the stop or the worker's own
    Note over R: the job in flight finishes
    Note over R: on_worker_stop_requested finishes<br/>(waited up to shutdown_wait_timeout)
    loop each other job already in hand (such as the rest of a poll's batch)
        R->>E: hand the job back
        R->>H: on_job_not_executed
    end
    R->>H: on_worker_stopping
    loop each job still in the buffer (buffered streaming and hybrid workers)
        R->>E: hand the job back
        R->>H: on_job_not_executed
    end
    R->>H: on_worker_shutdown
```

Each fires exactly once per run, in the order above, except:

- **A stop landing as the worker is starting** may fire `on_worker_stop_requested` before `on_worker_started`.
- **After a forced `kill!`, or an error the process can't recover from**, busybee may skip any of them, or let them overlap, to get out fast.
- **A stop abandoned at `shutdown_wait_timeout`** skips the ones it hadn't reached (see [Operating Busybee: What a Stop Waits For](operating.md#what-a-stop-waits-for)).

**The rest of the stop waits for `on_worker_stop_requested`.** It fires on the thread that began the stop, or on the worker's own thread if it is ready to stop first. `on_worker_stopping`, and any job the worker hands back with its `on_job_not_executed`, wait for it to finish, for up to [`shutdown_wait_timeout`](configuration.md#shutdown_wait_timeout) (see [Where on_worker_stop_requested Runs](#where-on_worker_stop_requested-runs)).

Lifecycle hooks, these and the job hooks alike, are no substitute for logging and operational monitoring, and they aren't guaranteed to fire in every terminal situation.

Each firing receives a **fresh, frozen `Busybee::Worker::Status`** snapshot. When several workers run in one process, each worker's runner fires its own hooks; filter on `worker_class:` or `job_type:` to scope.

```ruby
config.on_worker_started  { |worker| Monitoring.worker_up(worker) }
config.on_worker_shutdown { |worker| Monitoring.worker_down(worker) }
```

### Reading Worker::Status

| Group | Readers |
|-------|---------|
| Identity | `worker_class`, `job_type`, `worker_mode`, `worker_name` (the process-level identity from `Busybee.worker_name`) |
| Declared contract | `inputs`, `outputs`, `description`: the worker class's DSL declarations, for registering worker metadata in external systems |
| Counters | `total_job_count`, `failed_job_count`, `backpressure_count` |
| Buffer gauges | `current_buffer_size`, `peak_buffer_size` (`nil` on non-buffering workers) |
| Timing | `started_at`, `stop_requested_at`, `stopping_at`, `shutdown_at`, `uptime_s`, `stop_latency_ms`, `stop_duration_ms` |
| Outcome | `reason`, `error`, `error_class`, `error_message` |
| Projections | `context_tags`, `logging_context` |

A `nil` reader means "not known yet": `reason` is `nil` until the worker's stop begins, `error` until a closing moment has one to report, `stop_duration_ms` until the drain finishes, and so on. Every run stamps all four moments, so `stop_requested_at` and `stop_latency_ms` are there even for a worker that crashed. `uptime_s` is live: it reads the clock each call, so it keeps ticking even on a snapshot taken earlier.

### Stop Reasons

The closing snapshot answers *why* the worker stopped, as a machine-readable Symbol. This vocabulary is a contract you can filter and alert on:

| `reason` | Meaning |
|----------|---------|
| `:signal` | a graceful stop with no stated cause, such as a [test worker's](workers.md#holding-the-worker-open) `stop!` |
| `:sigint` / `:sigterm` / `:sigquit` | the CLI received that signal |
| `:unhealthy` | the worker declared itself down: an error matched [`shutdown_on`](workers.md#shutdown-handling) |
| `:gateway_error` | an unrecovered gRPC failure: busybee couldn't reach the engine |
| `:gateway_closed` | the engine closed the job stream cleanly on its own |
| `:crash` | any other unhandled error ended the run |
| `:kill` | forced shutdown (`kill!`, or the CLI's second signal) |

Two prefix families make coarse filters easy: `reason: /\Asig/` matches every signal-driven stop, and `reason: /\Agateway/` matches both engine-driven endings.

**Don't build an alert on `:kill`.** The reason is set once, by whoever stops the worker first, and a forced stop almost always follows a graceful one: the CLI only escalates to `kill!` on a *second* signal, by which point `:sigterm` has already claimed the slot. Then the process exits immediately, and may skip the closing hooks too. In practice a kill shows up as the graceful reason you were already going to see, plus a log line saying how many jobs it discarded.

**`reason` and `error` are independent axes.** The reason classifies the ending; the error, when present, is the exception involved. An `:unhealthy` stop carries the error that triggered it, and a `:sigterm` stop usually carries none. Don't infer one from the other; read both.

```ruby
# Page only on stops that weren't asked for
config.on_worker_shutdown(reason: %i[unhealthy gateway_error crash]) do |worker|
  Alerting.page("worker down: #{worker.worker_name}", worker.logging_context)
end
```

That pages once for every worker that stops this way: a gateway restart, which stops every worker in the fleet with `:gateway_error`, pages once per worker, and a crash-looping process pages again on each restart. Send it through an alerting tool that groups related alerts, or count the stops in a metric and alert on the rate.

### When an Error Arrives During a Stop

**A graceful stop already under way finishes as one.** Once a stop has begun, while a deploy's SIGTERM is being handled, say, none of these turns it into a crash:

- `perform` or a hook declares the worker unhealthy, on any kind of worker, with a `Busybee::Worker::Shutdown` or an error matching `shutdown_on`
- the gateway fails the worker's fetch or its job stream
- a hook raises an error other than a `StandardError` or a `Shutdown` on the thread reading a streaming or hybrid worker's job stream, which runs `on_job_activated` and can run `on_worker_stop_requested`

The worker finishes the stop it was making and exits without raising the error. The `reason` stays the one that started the stop, and the error is logged and reaches `on_worker_shutdown` as `status.error`: one way a `:sigterm` stop can carry an error. When that error is anything other than a `StandardError` or a `Shutdown`, the worker [hands nothing back](#stops-that-skip-the-handback) from then on, and the `busybee` command still exits with status 1.

Any other `StandardError` from a hook is logged and swallowed, as usual.

**An error other than a `StandardError` or a `Shutdown` from `perform`, or from a hook on any other thread, is still raised:** it has already cut that stop short.

## Call Hooks

The client's gRPC operations (fetching jobs, completing them, publishing messages, deploying processes) run through the call seam:

| Hook | Fires | Character |
|------|-------|-----------|
| `before_call` | once, before the operation starts | **Gating:** an error raised here aborts the operation |
| `around_call` | around **each network attempt**; a retried call fires it per attempt | Observing |
| `after_call` | exactly once, when the operation resolves (success or error) | Observing |

`around_call` wraps each attempt rather than the whole operation, and busybee performs its own retries (they're never delegated to the gRPC layer), so every attempt is individually visible and `call.attempts` counts each one.

In `around_call`, `continue.call` returns the attempt's gRPC response, the same object as `call.result`, or nil when the attempt errored (the error still reaches the caller). Like `perform.call`, it runs once: a second `continue.call` logs a warning and returns the first one's response, without sending the request again or changing the attempt's outcome.

```ruby
# One metric per logical call, tagged with outcome
config.after_call { |call| StatsD.distribution("zeebe.call_ms", call.network_ms, tags: call.context_tags) }

# Spot retry storms
config.after_call(status: :succeeded) do |call|
  Rails.logger.warn("call succeeded after retry #{call.logging_context.to_json}") if call.attempts > 1
end
```

### Reading the Call

| Group | Readers |
|-------|---------|
| Identity | `rpc` (Symbol, see below), `request` (the protobuf request, writable until it is sent; see [Changing the Request](#changing-the-request-before-its-sent)) |
| Outcome | `status` (`:pending` / `:succeeded` / `:errored`), `pending?`, `succeeded?`, `errored?`, `resolved?`, `grpc_status` (`:ok` on success, the gRPC status Symbol like `:resource_exhausted` on failure), `result`, `error`, `error_class`, `error_message`, `attempts` |
| Timing | `network_ms` (this attempt on the wire), `cumulative_network_ms` (all attempts), `backoff_ms` (gap between retries), `queue_ms` (construction → first attempt), `total_ms` (whole logical call), plus `created_at` / `resolved_at` / `network_started_at` / `network_finished_at` moments |
| Correlation | `job`, the job this call ran on behalf of, when there is one; `worker_status`, the worker it ran in |
| Projections | `context_tags`, `logging_context` |

The `rpc` values mirror the engine's gateway API:

| Category | `rpc` |
|----------|-------|
| Job fetching | `:activate_jobs`, `:stream_activated_jobs` |
| Job resolution | `:complete_job`, `:fail_job`, `:throw_error` |
| Job maintenance | `:update_job_retries`, `:update_job_timeout`, `:update_job_priority` |
| Messaging | `:publish_message`, `:broadcast_signal` |
| Process control | `:create_process_instance`, `:cancel_process_instance`, `:assign_process_instance_business_id`, `:deploy_resource` |
| Variables & incidents | `:set_variables`, `:resolve_incident` |

Correlation is automatic: a call made during `perform` (including automatic completion/failure, and `job.complete!` from any thread) carries its `call.job`, and any call made inside a running worker carries `call.worker_status`; a call from a worker hook carries the status that hook received. A fetch call that precedes any job carries only the worker. The call's own `context_tags`/`logging_context` fold in a curated slice of both identities, so tagging a metric with `call.context_tags` already says which worker and job type produced it.

### Changing the Request Before It's Sent

`call.request` is the actual protobuf message on its way to the engine, and `before_call` may write to it. Most of what a request carries already has a busybee option: a business ID on `start_instance`, `retries:` and `backoff:` on `fail!`, a BPMN error thrown from middleware. Rewrite the request only when none of them covers what you need.

Keeping something out of the broker is one such case. Exception messages are the usual culprit: they carry whatever the failure happened to be holding, and a failed job's message is stored against the process instance, where anyone with Operate access can read it.

```ruby
Busybee.configure do |config|
  # Whatever the exception said, the engine only ever sees the scrubbed version.
  config.before_call(rpc: :fail_job) do |call|
    call.request.errorMessage = PiiScrubber.call(call.request.errorMessage)
  end
end
```

That cleans what the engine stores. busybee's own `Failed` log line is written from the error itself, so scrub your logs separately if they need it.

Every field the message type carries is writable, under the engine's own names, including the ones busybee never sets; the [gateway protocol](https://docs.camunda.io/docs/apis-tools/zeebe-api/grpc/) is the reference for what each request holds. On Camunda 8.8 and later, a new instance can carry tags, which Operate filters by:

```ruby
# Tag every instance this app starts, so Operate can filter by the app that started it.
config.before_call(rpc: :create_process_instance) do |call|
  call.request.tags << "app:storefront"
end
```

Zeebe rejects a tag outside its format and count limits with `grpc_status` `:invalid_argument`, so a bad tag here fails every start.

To tie an instance to one of your records, give it a [business ID](client.md#business-ids) (Camunda 8.9+). For an id a business ID doesn't cover, such as one on an older cluster or a request id kept alongside it, add it to every start as a variable:

```ruby
# A call hook sees the Current of whatever made the call: a request's, or a job's, which starts empty.
config.before_call(rpc: :create_process_instance) do |call|
  next unless Current.request_id

  variables = JSON.parse(call.request.variables)
  call.request.variables = variables.merge("correlationId" => Current.request_id).to_json
end
```

**Set a failure's `retries` and `backoff` through `fail!`'s keywords, not here** (see [Reporting Failures Your Own Way](workers.md#reporting-failures-your-own-way)): busybee's log line and `job.retries` take the retry count from `fail!`, not from the request.

**Put the rule in `before_call` unless you specifically want per-attempt behavior.** It runs once per logical call, and it is the only call hook that **propagates**: if your redaction raises, the call is abandoned rather than sending the unredacted request.

**A sent request is sealed.** Once an attempt has gone out, its request is frozen. `after_call`, and the part of `around_call` after `continue.call`, therefore read exactly what the engine was handed. Writing to it raises `FrozenError`:

```ruby
config.after_call { |call| call.request.errorMessage = "too late" } # raises FrozenError
```

Because those are observing hooks, the error is logged and swallowed rather than propagated (see [When Hooks Raise](#when-hooks-raise)). To see it fail a spec, fire the hook with [`fire_busybee_hooks`](#testing-your-hooks), which lets hook errors through.

**Retries get a fresh copy.** busybee performs its own retries and `around_call` fires once per attempt, so each attempt begins from a writable copy of what the previous one sent. A hook that writes to `call.request` there works on every attempt, not only the first:

```ruby
config.around_call(rpc: :fail_job) do |call, continue|
  call.request.errorMessage = "#{call.request.errorMessage} (attempt #{call.attempts})"
  continue.call
end
```

What `before_call` wrote carries across, because the copy is taken from the request as it was sent. What does not carry is the seal: each attempt gets a writable request and freezes it again at its own send.

### A Call Hook Can't Make a Call

Call hooks observe the client; they can't use it. A client call made from `before_call`, `around_call` or `after_call`, on the same thread and fiber as the hook, raises `Busybee::ReentrantCall`:

```ruby
# Doesn't work
config.after_call(status: :errored) do |call|
  client.publish_message("call-failed", correlation_key: call.rpc.to_s)
end
```

The alerting call would fire the same `after_call` hook, which would make another call, and so on, with no floor to the recursion. busybee refuses that second call with `Busybee::ReentrantCall`; since it is raised inside an `after_call`, it reaches your logs as a swallowed hook error rather than failing the job.

Job and worker hooks are unaffected: they don't run inside a call, so they're free to use the client. `on_job_not_executed` publishing a message, or `on_worker_shutdown` reporting a final tally, both work exactly as you'd expect.

### Fetching Is Observed at Dispatch

Job fetching is the one place where the seam currently sees less than the whole story, and it's worth knowing before you build a dashboard on it.

`:activate_jobs` and `:stream_activated_jobs` are server-streaming RPCs, and the call resolves when the stream **opens**, before a single job has arrived. The hooks all fire, and `before_call` can inspect or rewrite the request as usual, but what `after_call` reports is the dispatch: a `network_ms` near zero, a live enumerator as `result`, and `:succeeded` even when the broker goes on to report a failure while jobs are being read. Expect a steady trickle of them: a hybrid worker polls for its whole run, about once a minute when idle ([Workers: Hybrid](workers.md#hybrid)).

The gap is in the telemetry, not in the behavior. A fetch failure still reaches your worker as a `Busybee::GRPC::Error` with `grpc_status` intact; backpressure is still backed off and retried; the ending still arrives at `on_worker_shutdown` as `:gateway_error`. What you can't do today is watch a fetch fail *through `after_call`*, so alert on worker shutdown reasons rather than on fetch-call outcomes. Per-attempt fetch telemetry is planned for a later release.

## When Hooks Raise

What happens when a hook itself raises an error depends on the hook's character:

| Hooks | An error raised in the hook… |
|-------|------------------------------|
| `before_perform`, `around_perform`, `after_perform` | **propagates**: the job takes the same path as an error raised by `perform` itself (automatic failure, `shutdown_on` check), with the exceptions below |
| `before_call` | **propagates**: the client call never happens; the caller sees the error |
| `on_job_*`, `around_job_execution`, `on_worker_*`, `around_call`, `after_call` | is **logged and swallowed**: one misbehaving observer can't break job processing, other hooks, or shutdown |

Every swallowed error is logged with its class, message, and origin, so a broken hook is visible without being fatal.

An error propagating from a perform hook doesn't always fail the job:

- **On a job already settled**, by automatic completion say, it's logged instead, and kept as `job.error` if the job carries none, with the job left as it is.
- **From `around_perform`, over an error `perform` raised**, it doesn't replace that one (see [Rescuing an Error From perform.call](#rescuing-an-error-from-performcall)).
- **From `after_perform`, while the worker is already stopping** on an error raised before it, it's only logged (see [The after_perform Hook](#the-after_perform-hook)).

On a running worker, the swallowing has three exceptions, each covered below: a [`Shutdown`](#declaring-the-worker-unhealthy-from-a-hook), an error matching [`shutdown_on`](#raising-an-error-your-worker-lists-in-shutdown_on), and an error [outside `StandardError`](#errors-outside-standarderror).

### Declaring the Worker Unhealthy From a Hook

**In a worker, `Busybee::Worker::Shutdown` always ends the process gracefully**, raised from any hook, the observing ones included: the worker stops as `unhealthy`, hands back the jobs it hadn't started, and the process exits. Raising it is the supported way for a hook to declare the worker unhealthy, and it doesn't need an error to have happened first:

```ruby
config.on_job_activated do |job|
  raise Busybee::Worker::Shutdown, "read replica has fallen too far behind" if Replica.lagging?
end
```

**Once the job at hand has started, a `Shutdown` no longer hands it back.** Raised from `before_perform` or `around_perform` against a job still unresolved, it fails the job as an error from `perform` would.

**Rescuing it doesn't stop it.** An ordinary `rescue` in your code, around a client call say, lets it through, and when `around_job_execution` or `around_call` middleware rescues it from `perform.call` or `continue.call`, it leaves the hook anyway. A `Shutdown` or an ordinary error that middleware raises over it is logged, and the first goes on; an error of yours that ends the process unwinds as itself.

A worker already shutting down finishes the stop it was making instead (see [When an Error Arrives During a Stop](#when-an-error-arrives-during-a-stop)).

### Raising an Error Your Worker Lists in shutdown_on

**Errors matching `shutdown_on` escalate to a graceful shutdown**, from any hook: a hook that detects a dead database connection gets the same treatment as a `perform` that does. The demo app uses exactly this to simulate rolling restarts from an `around_perform` hook.

Which list applies depends on the hook:

- **Job and worker hooks** read the *worker's* `shutdown_on` list plus the gem-wide [`Busybee.shutdown_on_errors`](configuration.md#shutdown_on_errors).
- **Call hooks** themselves escalate only the gem-wide list. They have no worker to read: a client call can be made from a web request or a background job, where "shut this worker down" means nothing.

An error from `before_call` still reaches the caller, though, so on a call your `perform` makes, or one busybee makes to complete or fail the job, it then meets the worker's `shutdown_on` like any other error there. Put an error class in `Busybee.shutdown_on_errors` if you want it to escalate from anywhere.

**Don't rescue `Busybee::Worker::Shutdown`, or an error your worker lists in `shutdown_on`, in your hooks.** They exist to take the process out of service so your orchestrator can replace it. When a database moves to a new address, say, every existing connection pool stays broken while a fresh process connects fine, and `shutdown_on PG::ConnectionBad` turns that into a clean restart.

### Errors Outside StandardError

**The swallow covers `StandardError`**, which is every error you would normally raise or rescue. It does not cover the rest of Ruby's exception hierarchy: a `NoMemoryError` or a `SystemStackError` from an observation hook propagates like any other. One that reaches `around_job_execution` or `around_call` middleware from `perform.call` or `continue.call` leaves it even if the middleware rescues it, and whatever the middleware raises over it is logged.

**During a shutdown, such an error crashes the process.** From `on_job_not_executed`, `on_worker_stop_requested`, `on_worker_stopping` or `on_worker_shutdown`, an error other than a `StandardError` or a `Shutdown` first tells every worker in the process to exit immediately, as that error does anywhere. It then propagates from the thread the hook ran on, and the hooks still to come in that worker's shutdown may not fire. The exception is `on_worker_stop_requested` on a streaming or hybrid worker's stream reader, which hands the error to `on_worker_shutdown` instead (see [When an Error Arrives During a Stop](#when-an-error-arrives-during-a-stop)).

### Errors From Hooks That Fire During a Shutdown

**Once the worker is already shutting down, a `Shutdown` or a `shutdown_on` match is logged and swallowed** like any other hook error. That covers `on_worker_stop_requested`, `on_worker_stopping` and `on_worker_shutdown`, which all fire during teardown. The error is handed to `on_worker_shutdown` as `status.error` when the exception the worker is actually exiting on isn't already there.

The rest of the shutdown still runs: the drain that hands jobs back, the moments after it, and the worker's own record of having stopped.

`on_worker_started` is unaffected: an escalation there still aborts the start.

### A Raised Error Stops the Hooks After It

**An escalation ends that moment's run.** Hooks registered for the same moment run in registration order, and one that escalates, or raises anything that propagates, stops the ones after it from firing at all. If you rely on an observer seeing every event, don't register it behind a hook that might declare the worker unhealthy. A `before_perform` hook that [resolves the job](#short-circuiting-a-job) ends its moment's run the same way.

### What the Swallow Doesn't Cover

The table above is about errors raised **by a hook**. An error raised by the work a hook wrapped (your `perform`, or the client call underneath `around_call`) is a different animal, and the hook system has nothing to say about it. It travels on untouched, to whoever owns it: automatic failure for a job, the caller for a client call.

That distinction is why a `rescue` around `perform.call` is the wrong place to notice failures:

```ruby
# Don't do this
Busybee.around_job_execution do |job, perform|
  perform.call
rescue StandardError => e
  Metrics.increment("job.failed")
  raise
end
```

By the time an error reaches that `rescue`, everything busybee handles has already been handled: a `perform` that raised was caught and the job failed while the chain was still descending. What is left is the narrow set busybee itself could not handle, and quietly swallowing one of those hides a bug in the gem.

Read the outcome off the carrier instead:

```ruby
Busybee.on_job_executed do |job|
  Metrics.increment("job.finished", tags: ["outcome:#{job.status}"])
  ErrorReporter.notify(job.error || RuntimeError.new(job.error_message)) if job.failed?
end
```

`on_job_executed` fires for every job the worker ran, whatever became of it, and `job.status` and `job.error` say what that was, so you branch on the outcome rather than on catching something. The other nouns work the same way: `after_call` reads `call.status` and `call.error`, and the `on_worker_*` hooks read `status.reason` and `status.error`.

Rescuing inside a hook's *own* logic is fine. If your telemetry client can fail, rescue it, report it, and re-raise: that is your code and your error. The rule is about rescuing the descent, not about rescuing in hooks.

## Keep Hook Bodies Fast

Every hook runs synchronously, in the middle of something. A body that takes *t* costs *t* every time it fires, and how many times that is depends on the subject, so the same slow hook is a rounding error in one place and an outage in another. Modern metrics clients buffer and flush in the background, which is usually all you need; the cases below are what happens when something doesn't.

- **Perform hooks** spend *t* inside the job's lock. Enough of it and the job outlives its `job_timeout`, the engine decides the worker is gone, and the same job gets handed to somebody else while your worker is still busy with it. This is the one that costs correctness rather than throughput.
- **Call hooks** pay *t* on every one of busybee's client calls, including the long-poll that fetches work, and `around_call` pays it **per attempt**, so a retried call pays twice.
- **Job hooks** pay *t* per job. `on_job_activated` is worse than it looks on a buffered worker: it fires on the pump thread, so a slow one throttles everything coming off the stream, not just its own job.
- **Worker hooks** pay *t* once per worker per run, but all of a worker's teardown hooks share one [`shutdown_wait_timeout`](configuration.md#shutdown_wait_timeout) (20 seconds by default), and the `busybee` command ends a stop still running past it. **If you have slow teardown work, put it in `on_worker_stopping`**, not `on_worker_stop_requested`: it always runs on each worker's own thread, so several workers in one process run theirs concurrently.
- **Hooks on a handback** pay *t* per job handed back: your `on_job_not_executed`, any call hooks on the `fail_job` call, and `on_job_activated` for each remaining job of a batch fetched by polling count toward `shutdown_wait_timeout`. Busybee's own work there doesn't, but its calls carry no deadline and go one at a time, so a gateway that is slow to answer still uses up your orchestrator's grace period (see [Operating Busybee: What a Stop Waits For](operating.md#what-a-stop-waits-for)).

### Where on_worker_stop_requested Runs

The rest of a worker's stop [waits for this hook](#the-four-moments), for no longer than `shutdown_wait_timeout`. One that runs longer, on another thread than the worker's own, overlaps the moments after it.

With [several workers in one process](workers.md#multiple-workers-in-one-process), a stop signal stops every worker from taking jobs, then fires each worker's `on_worker_stop_requested` in turn, on one thread. A worker ready to stop before its turn comes fires its own on its own thread instead, possibly a moment before the other workers have stopped taking jobs. So a slow `on_worker_stop_requested` delays no other worker's stop.

## Hooks and Threads: Own What You Spawn

Hooks run synchronously on busybee's worker threads, so observability hooks often hand their real work (database writes, HTTP posts to a telemetry endpoint) to a background thread or executor. That's the right instinct, with one obligation attached: **any thread your hooks spawn needs an owner who shuts it down. Busybee cannot do it for you, and the failure mode of skipping it is severe.**

### The Failure Mode

Ruby's process exit runs in a fixed order: `at_exit` handlers first, then **all remaining threads are killed wherever they stand**, then finalizers run. A writer thread killed mid-write inside a native extension (a database driver, a compressor) can die while holding a native lock. The finalizer pass then tries to close that same resource, blocks on the orphaned lock, and the process hangs *after* its Ruby code has finished, forever.

The resulting zombie is nasty to operate against:

- The crash output (if any) has already printed, but the process never exits.
- `SIGTERM`/`SIGINT` do nothing: the VM is past the point of dispatching traps.
- Container restart policies never fire, because the process never dies; a liveness check that only asks "is the process up?" stays green.
- Meanwhile the worker fetches nothing, and its job types starve.

If you see a worker in that state (exit initiated, process alive, signals inert, and, if you attach a debugger, the main thread parked in a native mutex wait under the VM's cleanup/finalizer frames), suspect an unowned thread killed while holding a native lock.

### The Drain Pattern

Give every hook-spawned thread a drain path that runs *before* the thread-kill step. `at_exit` handlers run first, which makes them the natural home:

```ruby
# The executor your observation hooks post writes to
WRITER = Concurrent::SingleThreadExecutor.new(fallback_policy: :discard)

# Drain before Ruby starts killing threads
at_exit do
  WRITER.shutdown
  WRITER.wait_for_termination(10)
end
```

Pair it with a flush on `on_worker_shutdown` so the final observations of a stopping worker land deterministically, even though other workers in the process may still be running:

```ruby
config.on_worker_shutdown do |_worker|
  latch = Concurrent::CountDownLatch.new(1)
  WRITER.post { latch.count_down }
  latch.wait(5) # everything posted before this point has been written
end
```

For a complete worked example (snapshot synchronously then post, out-of-order-safe writes, the `at_exit` drain, and the shutdown flush), see the demo app's [`Monitoring::Recorder`](../spec/demo/app/services/monitoring/recorder.rb) and the conditional upsert it writes with, [`Monitoring::GuardedUpsert`](../spec/demo/app/services/monitoring/guarded_upsert.rb).

## Observing Deferred Resolutions

`on_job_executed` marks the moment `perform` returned and the runner moved on. Usually the job has resolved by then, but if your worker resolves jobs *later* (calling `job.complete!` from another thread after `perform` returns), no job hook fires at that later moment.

The resolution is still observable: it's a gRPC call, and call hooks see every one of them. Job resolution calls carry their `call.job` even from another thread, so you can fold the outcome into your own records:

```ruby
RESOLUTION_OUTCOMES = { complete_job: "complete", fail_job: "failed", throw_error: "error" }.freeze

config.after_call(rpc: RESOLUTION_OUTCOMES.keys, status: :succeeded) do |call|
  next unless call.job # resolution calls made outside any job context

  Monitoring.job_resolved(call.job.key, RESOLUTION_OUTCOMES.fetch(call.rpc))
end
```

The demo app's recorder uses this exact fold to keep its per-job records accurate for asynchronously-resolved jobs. A first-class resolution hook is planned alongside broader async-worker support in a future version; until then, `after_call` on the three resolution RPCs is the reliable signal.

A resolution from another thread lands whenever it's made, even while the runner is still working through `on_job_executed` for that same job. If you also register `after_perform`, it fires as soon as `perform` returns, so the job it hands you may still be `:ready`. Don't resolve a job from `after_perform` for a job type you resolve later: the two are racing for the same job. `on_job_executed` fires as always, at the moment the runner lets go, which may be before your resolution lands.

## Testing Your Hooks

`busybee/testing` gives you two ways to put the hooks you register under test, in any spec tagged `:busybee` (see [Opting In](testing.md#opting-in)), and [Testing Workers](workers.md#testing-workers) covers the worker side in full.

**Fire one moment with `fire_busybee_hooks`.** Build the carrier in the state you care about, name the moment, and assert on what your code did. Every hook you registered for that moment whose filters accept the carrier runs, exactly as busybee would run it there, so one example checks both that your filters select the job and that the hook body does the right thing:

```ruby
it "counts failed shipments" do
  fire_busybee_hooks(:on_job_executed, build_test_job(type: "ship_order", status: :failed))

  expect(RelicDog.count("shipments.failed")).to eq(1)
end

it "leaves other job types alone" do
  fire_busybee_hooks(:on_job_executed, build_test_job(type: "send_invoice", status: :failed))

  expect(RelicDog.count("shipments.failed")).to eq(0)
end
```

- The carrier is a `Busybee::Job`, `Busybee::Worker::Status` or `Busybee::Client::Call`, whichever the moment's hooks receive; `build_test_job`, `build_test_worker_status` and `build_test_call` build each. For worker moments you can also pass a test worker from `start_test_worker`, which stands in for its current status. A carrier of the wrong kind raises `ArgumentError`.
- For an `around_*` moment, the block is what your hook wraps: `fire_busybee_hooks(:around_perform, job) { expect(Order.connection.transaction_open?).to be(true) }`.
- Pass `build_test_job` the worker it serves (`worker_class:`): the job takes that worker's type unless you pass `type:`, and a `fail!` from your hook sends that worker's DSL [`fail_job_backoff`](workers.md#fail_job_backoff); without it, or where the class sets none, `Busybee.default_fail_job_backoff`. Values from your YAML config don't apply. The worker also decides what `perform.call` returns around a `complete_job_on_success false` worker; a job of no known worker fires as one that auto-completes.
- An error your hook raises propagates to the example, from every moment, the observing ones included. So does an error from your block, a `Shutdown` or one that ends the process included, even past a hook that rescues it.
- At `before_perform`, a hook that resolves the job skips the ones registered after it, as in a worker. A job you build already resolved fires every one.
- It fires only the moment you name, and only your hooks for it. `without_busybee_hooks` still applies; if it has silenced the moment entirely, `fire_busybee_hooks` raises rather than quietly running nothing.
- In a Rails app, a job or worker moment fires inside your app's executor, as it does in a worker ([Each Job in Its Own Unit of Work](workers.md#each-job-in-its-own-unit-of-work)), so your hook sees fresh `Current` attributes, not ones your example set before the call. Call moments get no unit of work of their own, as in a worker.

**Run the whole worker with `execute_worker`.** When the question is about your worker, with your middleware around it, `execute_worker` runs it the way a worker process does and every hook fires in the order shown in [Two Lifecycles, One Naming Rule](#two-lifecycles-one-naming-rule) and [The Four Moments](#the-four-moments). Subtract the ones that aren't the point of the spec with `without_busybee_hooks(:job, :worker, :call)`, or the `without_busybee_hooks:` metadata for a whole group, which works in any spec, tagged `:busybee` or not; your `perform` hooks keep wrapping `perform`. To see what your hooks do when the broker misbehaves, program the call on a `build_test_client`, as in `client.on(:complete_job) { raise GRPC::Unavailable }`, and build the job on that client.

### Test Isolation

Hook registrations are global and survive across examples. `isolate_busybee_hooks { ... }` puts the registry back when the block ends, so observers registered inside it can't leak into the next example, and `without_busybee_hooks` restores whatever it silenced. When a spec needs a registry with nothing in it, `without_busybee_hooks(:all) { ... }` empties it, your application's own hooks included; hooks you register inside the block still run, and are gone when it ends.
