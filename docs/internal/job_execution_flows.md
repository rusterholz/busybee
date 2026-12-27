# Job Execution Flows

Maintainer-facing reference tracing every salient moment in a job's execution from gRPC receive to runner-return. The document is organized into two top-level sections: **Typical Lifecycle** covers the four normal-operation variants (auto-complete, manual complete, autofail, manual fail / BPMN error), and **Lifecycle Edge Cases** covers the unusual paths (`Busybee::Worker::Shutdown` propagation, short-circuiting by resolving from a hook, GRPC call failures, and serious non-StandardError exceptions). Each variant is presented in two paired formats: a condensed at-a-glance summary, followed by a step-by-step walkthrough.

## Notation

Short forms in this document use compact line-per-moment notation. Each line is either a labeled flag (`GRPC`, `TIMESTAMP`, `HOOK`, `MIDDLEWARE`, `VALIDATION`, `STATUS CHANGE`) marking a category of user-facing salience, or a `-- text --` item marking an uncategorized point of interest. Error-semantic annotations on safe/unsafe hooks and middleware:

- `(safe)`: errors are logged and swallowed (`run` safe-mode).
- `(safe*)`: post-resolution period; errors propagate but the resolution stands and the lifecycle continues to ensure-block hooks.
- `(unsafe)`: errors propagate; uncaught errors in Variants A/B trigger autofail (Variant C).

Long forms walk the same lifecycle in narrative + code-reference detail, organized into numbered steps. Step numbering is shared across variants: every variant starts at step 8 (the branch point), since steps 1–7 are the common preamble.

## Typical Lifecycle

The four variants of normal operation: Variant A (auto-complete, the happy path), Variant B (manual `complete!` mid-perform), Variant C (autofail when perform raises a `StandardError`), and Variant D (manual `fail!` / `throw_bpmn_error!` mid-perform). The common preamble (steps 1–7) applies to all four; the branch point is `instance.perform`, after which each variant continues from step 8.

### Common Preamble (1–7)

These seven steps run before the branch point and apply to all four variants.

**At a glance:**

```
GRPC: job yielded (engine sees it as activated)
TIMESTAMP: activated_at
HOOK: on_job_activated (safe)
-- possible buffer delay (streamed/buffered runners) --
-- the job's host-app boundary opens --
MIDDLEWARE: around_job_execution start (safe)
-- warning, if job_timeout has passed since the job arrived --
TIMESTAMP: execution_started_at
VALIDATION: required inputs (unsafe)
HOOK: before_perform (unsafe)
MIDDLEWARE: around_perform start (unsafe)
TIMESTAMP: perform_started_at
-- instance.perform starts --
```

**Walkthrough:**

1. GRPC CALL: A job is yielded from the workflow engine at one of the Runner receive points: `Polling#process_all_available_jobs`, `Streaming#run_inline`, `Streaming#pump_stream_into_buffer`, or `Hybrid#poll_for_jobs`. At this point the workflow engine has marked the job activated.
2. `Runner#activate_job(job, source:, buffered:)`:
   - TIMESTAMP: `activated_at`.
   - `job.set_context(source:, buffered:, worker_class:, fail_job_backoff:)` routes through Job's typed POROs; all four land on `Activation`. (Buffer *depth* isn't an Activation fact; it rides the `Worker::Status` stamped onto the job, as `current_buffer_size`.)
   - `fail_job_backoff` is `@runtime_config.fail_job_backoff`, the worker's resolved backoff, which every `fail!` on this job sends when it names none, from here on (this step's hook included). A job no runner takes in has none, so its `fail!` sends `Busybee.default_fail_job_backoff`.
   - HOOKS: `on_job_activated` (safe: errors are logged and swallowed), in a host-app boundary of its own (`fire_job_hooks`; see [internal.md](../internal.md#host-app-boundary)). This hook may resolve the job; doing so short-circuits it, and the trace continues as **Variant F**.
3. If the receive point is `Streaming#pump_stream_into_buffer`, the pump thread pushes the job onto `@job_buffer` and the run's thread pops it. A job the pump reads as a stop begins is pushed too, and the drain's sweep hands it back. The Job carries all its state (POROs, timestamps, status) across the thread boundary.
4. `Runner#execute_job(job)`:
   - Opens the job's host-app boundary (`AppBoundary.around("job.busybee")`), which holds everything through the ensure block's `on_job_executed`.
   - HOOKS: `around_job_execution` middleware, portions before yield (safe: errors are logged and swallowed; downstream still runs, since a `Chain.build_safe` link whose `Chain::Descent` shows no descent makes it itself).
   - The chain descends unconditionally, even for a job step 2 already resolved: middleware brackets every job that was activated, and only the innermost gate decides whether work happens.
5. Inside the `around_job_execution` middleware chain core:
   - `warn_of_late_start` logs `Starting <type> job #<key> <N> ms past its <M> ms job_timeout` at `warn` once more than the resolved `job_timeout` has passed since the job arrived (its poll answer's arrival for a polled job, else `activated_at`), typically a job that waited out its lease in the buffer or behind its batch. The job runs regardless.
   - `Worker.perform_job(job)`:
     - TIMESTAMP: `execution_started_at`.
     - `job.set_context(worker: instance)` captures the worker instance on `Activation` so hooks can see it.
6. `run_hooked_perform(instance)`: **every step here is gated on `job.ready?`, asked afresh at each one.** The gates are what keep every perform-like hook off a job settled before perform was attempted; a hook that resolves the job stops everything below it. An invalid job reaches none of the gates after validation, which raises (**F5**).
   - GATE: `job.ready?`, false only if step 2 or step 4 already resolved the job.
   - VALIDATION: required inputs (errors here propagate, jumping to Variant C and failing the job).
   - GATE: `job.ready?` (in `run_perform_hooks`), then again before each `before_perform` hook (in `Hooks.run`): once one resolves the job, every hook registered after it is skipped.
   - HOOKS: `before_perform`, in registration order, each behind that gate (unsafe: errors propagate, jump to Variant C, and fail the job, as if they were from inside perform). May resolve the job → **Variant F**.
   - GATE: `job.ready?`, false if `before_perform` just resolved, in which case the `around_perform` chain is not entered at all.
   - HOOKS: `around_perform` middleware, portions before yield (unsafe: errors propagate, jump to Variant C, and fail the job). May resolve the job → **Variant F**.
7. Inside the `around_perform` middleware chain core:
   - GATE: `job.ready?`, false if pre-yield middleware just resolved. The chain still descends to the core (forced continuation, `Chain.build_propagating`); this gate is what skips the work.
   - `timed_perform(instance)`:
     - TIMESTAMP: `perform_started_at`.
     - `instance.perform` runs: **this is the branch point.**

### Variant A: Auto-Complete (Happy Path)

At the branch point, `instance.perform` exits normally, returning a Hash (or anything else; non-Hash return values are coerced to `{}` later, for validation and completion).

**At a glance:**

```
-- instance.perform returns --
TIMESTAMP: perform_finished_at
-- result captured to Job --
VALIDATION: required outputs (unsafe)
VALIDATION: undeclared outputs (unsafe)
MIDDLEWARE: around_perform finish (unsafe)
-- automatic completion, outside perform's rescue --
GRPC: job completed (engine sees it as completed)
TIMESTAMP: resolved_at
STATUS CHANGE: -> complete
HOOK: after_perform (unsafe)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
```

**Walkthrough:**

A8. Continuing the `around_perform` middleware chain core:
  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at` (stamped in `timed_perform`'s ensure as perform exits; fires regardless of how perform exits, so this same step happens in every variant).
  - With `complete_job_on_success` on (the core's value is the job's result, `perform.call`'s in both chains):
    - `job._record_result(raw_result)` (the core block's wrapper around perform's return):
      - `resolution.set_result(raw_result)`: set-once, accepts only Hash values; coerces to a frozen `HashWithIndifferentAccess`. **Result is now set.** A non-Hash perform return is silently rejected here, leaving the result axis open: `complete_automatically` passes `{}` instead, and A11 records it.
    - `validate_completion!(job, job.result, config)`, still inside the core, after the result is recorded (so `after_perform` sees the result beside any violation):
      - Exits early if the job is no longer `ready?` (perform resolved it itself: Variant B or D).
      - VALIDATION: required outputs, then undeclared outputs. A violation raises out of `perform.call`, so middleware unwinds through it as through perform's own error (C8): no post-yield code runs, a transaction middleware rolls back, and a middleware that rescues it still sees it leave the chain. Errors jump to Variant C and fail the job.
  - With `complete_job_on_success` off, the core records and checks nothing and returns `raw_result`: `perform.call` hands `around_perform` perform's own value, and `run_perform_hooks` catches it as `perform_job`'s return (`around_job_execution`'s `perform.call`, A13). The result axis stays open for the worker's own `complete!` (A9).

A9. Continuing `run_hooked_perform`:
  - HOOKS: Continuing `around_perform` middleware, portions after yield (unsafe: errors propagate, jump to Variant C, and fail the job).
  - A `job.complete!` from here checks the vars it is given and then perform's recorded result, which is what it sends (A11). A violation in that result already raised at A8, so this check meets it only in a middleware that rescued it; it raises again there, and the chain raises A8's violation in its place (C8). With `complete_job_on_success` off, A8 recorded nothing, so this `complete!` sends, and checks, only its own vars.

A10. `complete_automatically(job, result, config)`:
  - Called by `perform_and_resolve` after perform's rescue has closed, only once everything through A9 has returned without raising, so it sits outside that rescue: a failed completion never fails the job.
  - Exits early if `complete_job_on_success` is off or the job is no longer `ready?`.
  - Calls `job.complete!` (A11) with the result, or `{}` in place of a non-Hash.
  - If `job.complete!` raises (G1), the job is still `:ready`; the rescue records the error on its error axis, then:
    - re-raises a `Shutdown` (from a `complete_job` call hook), or wraps and raises an error matching the worker's `shutdown_on` or `Busybee.shutdown_on_errors` (`escalate_unhealthy`, the check C14 makes for perform's own errors): either stops the worker, and the trace continues as E1 from `after_perform`;
    - otherwise logs and swallows the error, leaving the activation to time out.

A11. `job.complete!(result)`:
  - VALIDATION: required outputs, then undeclared outputs, against the worker attached to the job: on the vars passed, then on the recorded result whenever one is set, since that is what the call sends. Here A10 passes the result itself, so the one object is checked once. A Job with no worker attached skips both. Errors propagate to A10's rescue.
  - `resolution.set_result(vars)`: a silent no-op when A8 set the result (set-once). After a non-Hash perform return it records `vars`, so `job.result` is a frozen, empty `HashWithIndifferentAccess`, and that is what `after_perform` sees.
  - GRPC CALL: `client.complete_job(key, vars: resolution.result || {})`. **Workflow engine now sees the job as completed.**
  - `resolve!(:complete)`:
    - TIMESTAMP: `resolved_at`.
    - STATUS CHANGE: `Resolution#resolve_to(:complete)` → `@status = :complete` (fire-once enforced).

A12. Continuing `Worker.perform_job(job)`:
  - run_perform_envelope's ensure block:
    - HOOKS: `after_perform` via `Hooks.run(:after_perform, job)` (propagating; see C15). Fires because `perform_started_at` is set; perform was attempted, so the hook runs however the attempt turned out.

A13. Continuing `Runner#execute_job(job)`:
  - HOOKS: Continuing `around_job_execution` middleware, portions after yield (safe: errors are logged and swallowed).
  - execute_job's ensure block:
    - TIMESTAMP: `executed_at`.
    - Job counters increment; a fresh `Worker::Status` is re-stamped onto the job (completion-time counters and buffer gauges for the hook below).
    - HOOKS: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe).
  - The job's host-app boundary closes.

Runner continues to the next job.

### Variant B: Manual Complete

At the branch point, `instance.perform` runs user code which calls `complete!(result)` (delegated through `Worker#complete!`).

**At a glance:**

```
-- instance.perform calls complete!(result) --
VALIDATION: required outputs (unsafe)
VALIDATION: undeclared outputs (unsafe)
-- result captured to Job --
GRPC: job completed (engine sees it as completed)
TIMESTAMP: resolved_at
STATUS CHANGE: -> complete
-- remainder of instance.perform runs; return value ignored (safe*) --
TIMESTAMP: perform_finished_at
MIDDLEWARE: around_perform finish (safe*)
HOOK: after_perform (unsafe)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
```

**Walkthrough:**

B8. `Worker#complete!(result)`:
  - VALIDATION: required outputs, then undeclared outputs, against `self.class` (errors propagate, jump to Variant C, fail the job).
  - Calls `job.complete!(vars)`.

B9. `job.complete!(result)`:
  - VALIDATION: the same two checks again, this time against the worker attached to the job: a no-op repeat here, and the only check at all when something resolves the job without going through `Worker#complete!`. A Job with no worker attached has no contract and skips both.
  - `resolution.set_result(vars)`: set-once, accepts only Hash values; coerces to a frozen `HashWithIndifferentAccess`. **Result is now set.**
  - GRPC CALL: `client.complete_job(key, vars: resolution.result || {})`. **Workflow engine now sees the job as completed.**
  - `resolve!(:complete)`:
    - TIMESTAMP: `resolved_at`.
    - STATUS CHANGE: `Resolution#resolve_to(:complete)` → `@status = :complete` (fire-once enforced).

B10. Continuing `instance.perform`:
  - Any portion after `complete!(result)` (return value is ignored; errors here are safe because the job is already complete: they propagate to `perform_and_resolve`'s rescue, get logged as post-resolution via `log_post_resolution_error`, and the lifecycle continues at B13 below).

B11. Continuing the `around_perform` middleware chain core:
  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at`.
  - `job._record_result(raw_result)`:
    - `resolution.set_result(raw_result)`: silent no-op (set-once; already set in B9). The raw perform return value is discarded.
    - Skipped, with the check below, when `complete_job_on_success` is off (A8).
  - `validate_completion!` exits early (no-op) because `!job.ready?`: B9 already checked the outputs it sent.

B12. Continuing `run_hooked_perform`:
  - HOOKS: Continuing `around_perform` middleware, portions after yield (safe in this variant because the job is already complete: errors propagate to `perform_and_resolve`'s rescue, get logged as post-resolution, and the lifecycle continues at B13 below).

B13. Continuing `Worker.perform_job(job)`:
  - On a normal return, `perform_and_resolve` calls `complete_automatically`, which exits early (no-op) because `!job.ready?`.
  - run_perform_envelope's ensure block:
    - HOOKS: `after_perform` via `Hooks.run(:after_perform, job)` (propagating; see C15). Fires because `perform_started_at` is set; perform was attempted, so the hook runs however the attempt turned out.

B14. Continuing `Runner#execute_job(job)`:
  - HOOKS: Continuing `around_job_execution` middleware, portions after yield (safe: errors are logged and swallowed).
  - execute_job's ensure block:
    - TIMESTAMP: `executed_at`.
    - Job counters increment; a fresh `Worker::Status` is re-stamped onto the job (completion-time counters and buffer gauges for the hook below).
    - HOOKS: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe).
  - The job's host-app boundary closes.

Runner continues to the next job.

### Variant C: Auto-Fail (Perform Raises)

At the branch point, `instance.perform` raises some subclass of `StandardError`. This variant can also be reached from any of the "errors propagate, jump to Variant C" points elsewhere in the lifecycle: Common preamble (step 6: `validate_inputs!`, `before_perform`, `around_perform` middleware pre-yield), Variant A (A8: `validate_completion!` output validations at the chain's core, which unwind the chain as perform's own error does; A9: `around_perform` middleware post-yield), and Variant B (B9: `job.complete!` output validations). **All secondary entry points land at step C10: `perform_and_resolve`'s rescue is the common catch point; C8 and C9 describe the primary case where the error unwinds through `timed_perform` and the `around_perform` chain.**

**At a glance:**

```
-- instance.perform raises StandardError --
TIMESTAMP: perform_finished_at
-- around_perform middleware post-yield NOT run, unless it rescues; the error leaves the chain either way --
-- error captured to Job (early in handle_perform_exception) --
-- autofail attempted (if ready?) --
GRPC: job failed (engine sees it as failed)
TIMESTAMP: resolved_at
STATUS CHANGE: -> failed
HOOK: after_perform (unsafe)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
```

**Walkthrough:**

C8. Continuing the `around_perform` middleware chain core:
  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at` (stamped in `timed_perform`'s ensure regardless of how perform exited).
  - The error propagates past `job._record_result` (the core block's wrapper around perform's return); no result is captured.
  - The error propagates through the chain (`Chain.build_propagating`): portions of `around_perform` middleware after yield **do not get run**, unless the middleware rescues it, and it leaves the chain either way:
    - A link whose hook rescues it and returns raises it again on the way out, so every outer `perform.call` raises it too. A hook that rescued it may have resolved the job first (C11's early exit).
    - A hook raising its own error over it has that error logged (`Ignoring error raised by a hook`), and this one raised in its place. One the worker shuts down on (`classify_hook_error`) is wrapped in a `Shutdown` first, and treated as the next case.
    - A `Shutdown` a hook raises over it is held (the first, if several), every outer link still raises perform's error, and the chain raises the held `Shutdown` as it exits (C9). One raised over a `Shutdown` from `perform` is logged instead.
    - An error that pulls the fire alarm, from a hook, unwinds as itself through every outer link; anything a hook raises over one is logged.

C9. Continuing `run_perform_hooks` (`run_around_perform`):
  - When the chain exits on something other than perform's error (a held `Shutdown`, or a hook's fire alarm), `run_around_perform` records perform's error on the job's error axis first, so it stays the job's outcome: the error `fail_job` carries (C12), and `job.error` for `after_perform` and `on_job_executed`. A fire alarm then leaves `perform_job` with no autofail, as one from `perform` would.
  - The error propagates through `run_hooked_perform`.

C10. Continuing `Worker.perform_job(job)`:
  - `perform_and_resolve`'s `rescue StandardError, Shutdown` only captures the error, so `complete_automatically` (A10) never runs.
  - `run_hooked_perform`'s block hands `perform_and_resolve` the core's own error, perform's (C9), when there is one.
  - `handle_perform_exception(job, exception, outcome:, ignored:, level:)` runs after that rescue has closed, so nothing `fail!` or its call hooks raise in C11–C13 takes the perform error as its implicit `cause`:
    - IGNORED: perform's own error, else `exception`, through `Shutdown.unwrap`: what C11 logs if the job has already settled. `Shutdown.unwrap` reduces a `Shutdown` to its `cause`; every other error passes through untouched. `exception` itself is what C14 escalates.
    - OUTCOME: the error already on the job (C9's, or the exception a `fail!(error)` or `throw_bpmn_error!(error)` recorded before its call raised), else IGNORED. The message and code forms, `fail!("message")` and `throw_bpmn_error!("CODE")`, claim the error axis without setting `job.error`, so after one of those the outcome is IGNORED too.
    - LEVEL: `info` when there is a perform error and the job was resolved after perform finished (`settled_after_perform?`: middleware rescued perform's error and settled the job itself), else `warn`.
    - EARLY ERROR CAPTURE: `job._record_error(outcome)`: records the outcome on the error axis before C11, so `after_perform` sees it even when the job had already resolved and autofail never runs (C11). A failed autofail (C12) is covered by `fail!`'s own pre-GRPC capture.

C11. Continuing `handle_perform_exception`, on `job.ready?`:
  - When the job is no longer `ready?`, reachable from the multi-variant interactions where Variant B's `complete!` or Variant D's `fail!`/`throw_bpmn_error!` succeeded before `instance.perform` raised, or where `around_perform` middleware resolved the job (C8), `log_post_resolution_error` logs IGNORED at LEVEL, and no autofail runs. So a middleware that rescues perform's error and fails the job with one of its own logs perform's. C14's checks still run, so a `Shutdown` or `shutdown_on` match still stops the worker.
  - Otherwise calls `attempt_auto_fail(job, outcome)`.

C12. `attempt_auto_fail(job, error)`:
  - Calls `job.fail!(Shutdown.unwrap(error))` (C13), naming no backoff. `Shutdown.unwrap` extracts a Shutdown's `cause` (or returns the error itself) so the engine sees the real failure cause, not the Shutdown wrapper. See **E5** for the full unwrap callout and **E3** for the inverse direction (where the Shutdown wrap is created in the first place).
  - If `job.fail!` raises (e.g., the fail-job GRPC also fails: G3), the job is still `:ready`, C10's capture still on its error axis, and the `rescue StandardError`:
    - wraps and raises a failure matching the worker's `shutdown_on` or `Busybee.shutdown_on_errors` (`escalate_unhealthy`, the check C14 makes for perform's own errors), stopping the worker: C14 never runs, and the trace continues as E1 from `after_perform`;
    - otherwise logs a warning and swallows it; execution continues back into `handle_perform_exception` (C14).
  - A `Shutdown` from a `fail_job` call hook is outside that rescue, so it escapes the same way, also stopping the worker with the job still `:ready`.

C13. `job.fail!(error)`:
  - `resolution.set_error({error: ...})` is a no-op (set-once on the error axis; already set by C10's early capture).
  - GRPC CALL: `client.fail_job(key, message, retries: <count - 1>, backoff: <the worker's fail_job_backoff>)`: a bare fail sends one less than the current retry count (see the Retries accounting callout in Category G), and the backoff the runner handed the job at step 2. **Workflow engine now sees the job as failed, with one retry drained.**
  - `resolve!(:failed)`:
    - TIMESTAMP: `resolved_at`.
    - STATUS CHANGE: `Resolution#resolve_to(:failed)` → `@status = :failed` (fire-once enforced).

C14. Continuing `handle_perform_exception`:
  - Re-raises if exception is `Busybee::Worker::Shutdown` (the one error special-cased to propagate past `perform_job`, since the worker declaring itself down outranks any per-job handling).
  - MATCHING (`Shutdown.triggered_by?`, the one check behind every `shutdown_on` match in this document): an error matches when it, or any error down its `cause` chain, is an instance of a class in the worker's `shutdown_on` or `Busybee.shutdown_on_errors`. The walk visits each error once, so a cycle ends, and stops at a class busybee handles on its own (`Shutdown::HANDLED_BY_BUSYBEE`, the list the setters refuse): a `Shutdown`, since an error raised while one unwinds (a hook's, say) carries it as `cause` and is not its trigger; and a `Busybee::GRPC::Error`, so a listed raw gRPC status (`GRPC::Unavailable`) matches the adopter's own gRPC calls, never busybee's.
  - Wraps in `Shutdown.new(worker_class: self)`, with the exception as its explicit `cause`, and raises, if the exception matches.
  - Otherwise returns, and `perform_job` returns normally: the failure has already been reported to the engine at C13, so the runner moves on to the next job.

C15. Continuing `Worker.perform_job(job)`:
  - run_perform_envelope's ensure block:
    - HOOKS: `after_perform` via `Hooks.run(:after_perform, job)`. Fires whenever `perform_started_at` is set: an `ensure` on perform-plus-auto-resolution, so it runs here whether `attempt_auto_fail` succeeded or its GRPC also failed (C12). When the job is `:ready` it still carries the error captured in C10 **and is still resolvable**, which is the case the hook exists to reach.
    - Errors from the hook propagate out of `run_perform_envelope` into `perform_job`'s outer rescue, which routes them back through `handle_perform_exception`: against an unresolved job a hook error autofails it, and against a resolved one it is logged via `log_post_resolution_error` without re-resolving.
    - A `Shutdown` passes straight through that rescue untouched, so an escalation on its way out is not re-reported as a second error.

C16. Continuing `Runner#execute_job(job)`:
  - If a `Shutdown` left `perform_job` (escalated in C12, or re-raised or wrapped in C14), it propagates through the `around_job_execution` chain, and bubbles out of `Runner#execute_job` after the ensure block completes. So does anything else that escapes `perform_job`.
    - The chain is `safe: true`, but `safe:` governs *hook* errors only: a link knows an error from below it by identity and re-raises it untouched, and the shared policy re-raises `Shutdown` in any case.
    - A middleware that rescues the Shutdown, or raises its own error or `Shutdown` over it (logged), doesn't keep it: the link raises it once the hook returns. Only the middleware's own fire alarm leaves instead.
    - The chain's innermost boundary still classifies what passes through it: an escaping error matching `shutdown_on` becomes a `Shutdown` there even when no hook is registered.
  - Otherwise: HOOKS: Continuing `around_job_execution` middleware, portions after yield (safe: errors are logged and swallowed).
  - execute_job's ensure block (runs regardless of whether Shutdown bubbled):
    - TIMESTAMP: `executed_at`.
    - Job counters increment; a fresh `Worker::Status` is re-stamped onto the job (completion-time counters and buffer gauges for the hook below).
    - HOOKS: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe).
  - The job's host-app boundary closes; a Shutdown leaves it as in E1.

If a Shutdown left `perform_job` (C12 or C14), it bubbles up to the Runner after C16's ensure and begins terminating the runner. Otherwise, Runner continues to the next job.

### Variant D: Manual Fail

At the branch point, `instance.perform` runs user code that calls `fail!(error)` or `throw_bpmn_error!(code_or_exception, message)` (both are delegated through `Worker` directly to `Job`, with no Worker-level intervention, in contrast to `complete!`'s output-validation step). The `throw_bpmn_error!` flow is identical to `fail!` below except for the GRPC call (`throw_bpmn_error` instead of `fail_job`), the resulting status (`:error` instead of `:failed`), and the error_data shape (`{error_code: code, error_message: message}` plus `{error: exception}` when an Exception is passed).

**At a glance:**

```
-- instance.perform calls fail!(error) --
-- error captured to Job --
GRPC: job failed (engine sees it as failed)
TIMESTAMP: resolved_at
STATUS CHANGE: -> failed
-- remainder of instance.perform runs; Hash return value captured to Job.result (safe*) --
TIMESTAMP: perform_finished_at
MIDDLEWARE: around_perform finish (safe*)
HOOK: after_perform (unsafe)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
```

For the `throw_bpmn_error!` variant, substitute `GRPC: job error (throw_bpmn_error, engine sees it as terminated by BPMN error)` and `STATUS CHANGE: -> error` in the lines above.

**Walkthrough:**

D8. `job.fail!(error)`:
  - `ensure_resolvable!("fail")`: the `ready?` check passes; nothing has resolved this job yet.
  - `message = format_error_message(error)` (formats Exception → `"[ClassName] message (caused by: ...)"`; strings pass through).
  - `resolution.set_error(error_data)`: error_data is `{error: exception}` for Exception args or `{error_message: string}` for non-Exception args. **Captures the error to Resolution before the GRPC, so the data is on Job even if the GRPC fails.**
  - GRPC CALL: `client.fail_job(key, message, retries: <count - 1>, backoff: <the worker's fail_job_backoff>)`: a bare `fail!` sends one less than the current retry count (see the Retries accounting callout in Category G), and the backoff the runner handed the job at step 2; a `backoff:` passed to `fail!` goes instead. **Workflow engine now sees the job as failed, with one retry drained.**
  - `resolve!(:failed)`:
    - TIMESTAMP: `resolved_at`.
    - STATUS CHANGE: `Resolution#resolve_to(:failed)` → `@status = :failed` (fire-once enforced).

D9. Continuing `instance.perform`:
  - Any portion after `fail!(error)` runs normally; if perform later returns a Hash, that Hash is captured to `job.result` at D10. Errors here are safe: they propagate to `perform_and_resolve`'s rescue, get logged as post-resolution via `log_post_resolution_error` (C11's early-return), and the lifecycle continues at D12 below.

D10. Continuing the `around_perform` middleware chain core:
  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at`.
  - `job._record_result(raw_result)`:
    - `resolution.set_result(raw_result)`: set-once on the result axis. `result_set?` is false at this point because D8 touched only the error axis (`@error_set`); the result axis is untouched. If perform happens to return a Hash, that Hash is captured as `job.result` alongside the error data captured in D8. Non-Hash returns silently no-op. **Resolution's orthogonal model allows it: the result axis records "what perform returned" and the error axis records "what perform signaled," and Variant D legitimately lands both (manual fail then a partial-payload hash for telemetry/audit). `after_perform` hooks can read both.**
    - Skipped, with the check below, when `complete_job_on_success` is off (A8): no Hash lands on `job.result`.
  - `validate_completion!` exits early (no-op) because `!job.ready?`.

D11. Continuing `run_hooked_perform`:
  - HOOKS: Continuing `around_perform` middleware, portions after yield (safe in this variant because the job is already failed: errors propagate to `perform_and_resolve`'s rescue, get logged as post-resolution, and the lifecycle continues at D12 below).

D12. Continuing `Worker.perform_job(job)`:
  - On a normal return, `perform_and_resolve` calls `complete_automatically`, which exits early (no-op) because `!job.ready?`.
  - run_perform_envelope's ensure block:
    - HOOKS: `after_perform` via `Hooks.run(:after_perform, job)` (propagating; see C15). Fires because `perform_started_at` is set.

D13. Continuing `Runner#execute_job(job)`:
  - HOOKS: Continuing `around_job_execution` middleware, portions after yield (safe: errors are logged and swallowed).
  - execute_job's ensure block:
    - TIMESTAMP: `executed_at`.
    - Job counters increment; a fresh `Worker::Status` is re-stamped onto the job (completion-time counters and buffer gauges for the hook below).
    - HOOKS: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe).
  - The job's host-app boundary closes.

Runner continues to the next job.

## Lifecycle Edge Cases

The categories below trace what happens at the boundaries of the four typical-lifecycle variants. Sub-variants that differ only by originating site cross-link to a shared trace rather than duplicating prose, the same convention as Variants A–D's "errors jump to Variant C" / "errors come in at C10 from A/B" cross-links.

### The Shutdown Path

Every variant above enters through `Runner#execute_job`, whose ensure stamps `executed_at` and fires `on_job_executed`. A job that is activated but never executed reaches neither, and closes its bracket at **`on_job_not_executed`** instead. One method takes it there, `handle_shutdown_job`, called from:

| Thread | Caller | The job |
|--------|--------|---------|
| The run's | A run loop: polling, the inline stream, the buffer's consumer, or Hybrid's polls | In hand when the loop finds intake closed (`intake_closed?`) |
| The run's | `execute_job` | A `Shutdown` escaped before the `around_job_execution` core reached `perform_job`, and the job is still `:ready` (E4) |
| Whichever activates it | `activate_job` | An `on_job_activated` hook escalated (E4) |
| The run's | `drain_on_shutdown` | Still in `on_job_activated` on the pump when the drain's join gives up |
| The run's | `drain_on_shutdown` | Left in the buffer |

A pump job whose `on_job_activated` escalates as the drain gives up on it is in two of these rows at once; `take_job` lets only one of them hand it back.

**What a handback does.**

- **The call:** `Client#fail_job` directly, not `Job#fail!`. No resolution is recorded, so `status` stays `:ready` and the error axis stays empty.
- **The hook:** `on_job_not_executed` fires after a call that succeeded, and after one that failed recoverably or had a call hook raise a `Shutdown`, so that handback is observed too.

**When something in it goes wrong.**

- **The call fails recoverably, or one of its call hooks raises a `Shutdown`** (or a `shutdown_on` match): the error is recorded on the **worker** carrier (`job.worker_status.error`), never on the job: the job was never attempted, and the handback is worker-lifecycle work. The error goes no further: no alarm, and nothing for T3 to report.
- **`on_job_not_executed` raises a `Shutdown`** (or a `shutdown_on` match): it is declared right there. A stop is already under way, so it becomes a post-stop error reported at T3, and the handbacks carry on, in the loop and the drain alike.
- **The call or `on_job_not_executed` raises an error that pulls the fire alarm:** `handle_shutdown_job` itself raises the fire alarm, then the error propagates. From a handback on the run's thread, in the loop or in the drain, it goes out of `run!`; from one on the pump's, to `end_pump`, like any pump error.

The `Shutdown` that made `activate_job` or `execute_job` hand a job back is raised outside `handle_shutdown_job`, so it still re-raises after the handback.

**A sibling's job in the close's gap.** In a multi-worker process, one worker's `on_worker_stop_requested` can begin a moment before `Multi`'s close reaches the others ([internal.md](../internal.md#the-gap-before-a-siblings-close)). A job a sibling activates in that gap is an ordinary job in hand: its loop's next `intake_closed?` check decides, so it runs to completion if it got past the check first, and otherwise goes back through `handle_shutdown_job`.

### One Closer per Activated Job

Every activated job fires exactly one of `on_job_executed` / `on_job_not_executed`, with the exceptions below. A job that fires neither returns to the engine when its activation times out, unless it was already resolved or handed back.

**Three things drop closers across a whole runner or process,** for the jobs not yet started and for any job in flight:

1. **`kill!`** raises the fire alarm (next), so no job hook runs after it: a stuck process is the worst place to run adopter code. The kill's own log lines are the only record of the jobs it discards: `Streaming#kill!` logs the buffer's count as it clears it, and a runner caught inside a polled batch logs, uncounted, that it discards the jobs not yet started. T2 and T3 may be skipped or cut off: a single runner's `perform` still in progress holds them off, `Multi`'s pool kill ends a teardown already under way, and a teardown that does run on races the CLI's exit ([internal.md](../internal.md#forced-kill)).
2. **The fire alarm** ([internal.md](../internal.md#fire-alarm)), raised by an error other than a `StandardError` or a `Worker::Shutdown` anywhere in the process. Every runner then skips the drain, every handback and the job hooks, since its wire calls are the ones about to fail. What happens to a job, by where the error struck:
   - **its own `perform`:** `execute_job`'s ensure raises the alarm, and the job ends with no closer (H1), as does any other job still in flight once the alarm is up;
   - **its `on_job_activated`:** the job is left where it is (H3), as buffered jobs are;
   - **the streaming pump:** `end_pump` raises the alarm, whether its claim wins the stop reason or the error is a post-stop error;
   - **a teardown hook (T1, T2 or T3):** the hook's containment raises the alarm, and the error propagates. From T2, T3, or a T1 the teardown itself announces, it ends the teardown. From an earlier T1 it leaves `stop!` or the run loop instead, and the teardown still fires T2 and T3. On the pump, a T1 hook's error is contained like any pump error and reported at T3, and the CLI exits 1 on the alarm once the run returns.
3. **The `busybee` command abandoning a stop** at `shutdown_wait_timeout` (`abandon_stop!`): `job_hooks_skipped?` is true from then on, so no handback runs and no job hook fires, and the process exits.

**Two more drop a single job's closer:**

- **The host app's own code raises at a host-app boundary,** such as a Rails executor callback raising as the boundary opens. The error escapes like a bug in busybee's own code: from a job's activation or execution, it ends `run!` as `:crash`, and the teardown runs as for any crash. The job whose boundary failed to open, for its activation, its execution or its handback, fires no closer.
- **The drain's join gives up on a pump caught between reading a job and recording it.** In `Streaming#pump_jobs`, a job exists from the moment `JobStream#each` yields it, but the drain can see it only once the pump has recorded it as `@pump_job` under `@job_handoff_lock`. If `drain_on_shutdown`'s bounded join gives up between the two, the drain finds no pump job to take and doesn't find it in the buffer either. The pump then activates the job and buffers it after the sweep: `on_job_activated` fires, and no closer follows.

### E. `Busybee::Worker::Shutdown` Propagation

`Busybee::Worker::Shutdown` (an `Exception`, outside `StandardError`) signals that the worker process is unhealthy and must terminate. It propagates past every safe layer: `Hooks.run(safe:)` and the safe chain's classifying core rescue only `StandardError`, and the chain's links let a Shutdown out again, whether raised there or traveling up from below. Once Shutdown leaves `Runner#execute_job`, it bubbles to the Runner's run loop and ends the run.

**E1. Raised directly from `instance.perform`.**

**At a glance:**

```
-- instance.perform raises Shutdown --
TIMESTAMP: perform_finished_at
-- around_perform middleware post-yield NOT run (unsafe: Shutdown propagates) --
-- error captured to Job (early, via Shutdown.unwrap -> Shutdown.cause) --
-- autofail attempted (if ready?) --
GRPC: job failed (engine sees Shutdown.cause)
TIMESTAMP: resolved_at
STATUS CHANGE: -> failed
HOOK: after_perform (contained: its StandardError or Shutdown is logged behind the unwinding Shutdown)
MIDDLEWARE: around_job_execution finish (safe: Shutdown bypasses swallow, post-yield NOT run)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- Shutdown held inside the host-app boundary; the boundary closes, unreported; the Shutdown is raised again just outside --
-- Shutdown bubbles to Runner's run loop, worker terminates --
```

**Walkthrough:**

  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at` (stamped in `timed_perform`'s ensure as perform exits, same as A8/B11/C8/D10).
  - MIDDLEWARE: `around_perform` finish (unsafe: Shutdown propagates through the chain; post-yield does NOT run, and a middleware that rescues it, `rescue Exception` included, still sees it leave its link: C8).
  - The error is rescued by the perform envelope's `rescue StandardError, Shutdown` (`perform_and_resolve`, inside `run_perform_envelope`).
  - `handle_perform_exception(job, shutdown)`:
    - EARLY ERROR CAPTURE: `job._record_error(Shutdown.unwrap(shutdown))` captures `shutdown.cause` (not the wrapper). See E5.
    - `attempt_auto_fail` → `job.fail!(Shutdown.unwrap(shutdown))` (when `job.ready?`):
      - GRPC CALL: `client.fail_job(key, message, retries: <count - 1>, backoff: <the worker's fail_job_backoff>)`. **Workflow engine now sees the job as failed with the Shutdown's underlying cause, one retry drained.**
      - TIMESTAMP: `resolved_at`.
      - STATUS CHANGE: `Resolution#resolve_to(:failed)` → `@status = :failed`.
    - Explicit `raise if exception.is_a?(Shutdown)` re-raises past `perform_job`.
  - `run_perform_envelope`'s ensure block:
    - HOOK: `after_perform` via `fire_after_perform`, whether or not autofail succeeded. The Job carries the early-captured error either way.
    - The hook runs contained: a Shutdown is unwinding, so the hook's own `StandardError` or Shutdown is logged, never replacing this one.
    - The in-flight Shutdown resumes propagating once the hooks return, and `perform_job`'s outer rescue lets it past untouched.
  - MIDDLEWARE: `around_job_execution` finish (safe: a Shutdown arriving from below is re-raised untouched, so middleware post-yield does NOT run; a middleware that rescues it still sees it leave its link once it returns).
  - `execute_job`'s ensure block:
    - TIMESTAMP: `executed_at`.
    - Job counters increment; fresh `Worker::Status` re-stamp.
    - HOOK: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe).
  - `AppBoundary.around` rescues the Shutdown inside the host's wrapper, so the boundary closes as on a clean return and the host never reports it (under Rails, `Rails.error` sees nothing), then raises the same object again just outside ([internal.md](../internal.md#host-app-boundary)).
  - Shutdown bubbles out of `Runner#execute_job` to the Runner's run loop, whose rescue claims the stop as `:unhealthy` (`declare_unhealthy`). A won claim begins terminating and raises the Shutdown at loop exit; one meeting a stop already under way is a post-stop error, never raised, reported at T3.

**E2. Raised from an unsafe hook (`before_perform`, `around_perform` pre-yield, `around_perform` post-yield).**

The three origin sites converge on E1's "rescued by the perform envelope's `rescue StandardError, Shutdown`"; from there, **the trace continues as E1**. The pre-rescue prefix differs per site:

  - From `before_perform` (Common 6): `Hooks.run(:before_perform, ..., safe: false)` lets it through, rescuing only `StandardError`. The around chain never starts; `perform_started_at` and `perform_finished_at` are NOT stamped, so `after_perform` does NOT fire.
  - From `around_perform` pre-yield (Common 6): `Chain.build_propagating` lets a hook's own error through as raised when nothing came up from below, so Shutdown propagates straight out. The around chain's core block was never entered: `perform_started_at` and `perform_finished_at` are NOT stamped, so `after_perform` does NOT fire.
  - From `around_perform` post-yield: `perform_started_at` and `perform_finished_at` ARE stamped, so `after_perform` fires. After a good `perform`, the result axis may carry whatever `perform` returned: `job._record_result` ran in the core block before the offending middleware's post-yield code.
  - From `around_perform` post-yield, raised over perform's error (or a `shutdown_on` match, wrapped): held until the chain exits, every outer middleware's `perform.call` still raising perform's error (C8). `run_around_perform` records perform's error on the job (C9), so the job is failed with it, and the held Shutdown is the exception that reaches E1's rescue and escalates. Raised over a `Shutdown` from `perform`, it is logged instead, and perform's Shutdown goes on.

**E3. Triggered by `shutdown_on` match: a non-Shutdown `StandardError` matches the worker's `shutdown_on` configuration.**

Wrap site depends on origin:

  - **From perform or any unsafe hook surface** that propagates to `perform_and_resolve`'s rescue: `handle_perform_exception` runs as in C10–C14. After autofail runs (the original error is not yet Shutdown: regular StandardError path; an autofail whose own failure matches escalates first, at C12), `Shutdown.triggered_by?(exception, self)` matches (C14's MATCHING), and `raise Shutdown.new(worker_class: self), cause: exception` fires. From here, **the trace continues as E1** from "MIDDLEWARE: `around_job_execution` finish".
  - **From a safe hook** (`on_job_activated`, `on_job_executed`, `around_job_execution`): `Hooks.run`'s rescue checks `Shutdown.triggered_by?` inline (C14's MATCHING) and raises `Shutdown.new(worker_class: <the target's worker_class>)` directly, so the message names the worker that declared the error fatal. Hook iteration short-circuits. From here, **cross-link to E4**; propagation depends on hook site.

Important asymmetry: in the perform-side path, **autofail runs before the Shutdown wrap**, so the engine sees the underlying error via `fail_job`. In the safe-hook path, autofail does not run (it's only reachable from `perform_and_resolve`'s rescue and, for an `after_perform` error, `perform_job`'s outer one).

**E4. Raised from a safe hook (`on_job_activated`, `on_job_executed`, `around_job_execution`), or from `after_perform`.**

`Hooks.run(safe: true)` and `Chain.build_safe` both route a hook's error through `classify_hook_error`, which re-raises a Shutdown before anything else, so it bypasses the swallow at every layer. Surface point depends on origin site:

  - `on_job_activated`: raised inside `Runner#activate_job`, whose rescue stops the worker `:unhealthy`, hands the job back through `handle_shutdown_job`, and re-raises. The job is unworked: no `executed_at`, no `on_job_executed`, and it closes at `on_job_not_executed` still `:ready`, with the stop reason already on its worker carrier. From there the Shutdown propagates past whichever receive path activated this job (`Polling`, `Streaming` inline or pump, `Hybrid`) into the Runner's run loop, as from any other site. That holds only when its claim wins the stop reason, on any receive path; one meeting a stop already under way is a post-stop error, never raised, and reaches only T3's `status.error`.
  - `after_perform`: raised inside `run_perform_envelope`'s ensure. The run is propagating, so the classification happens in `protect_allowing_shutdowns` exactly as above and the Shutdown emerges into `perform_job`'s outer rescue, which passes Shutdowns through untouched (an ordinary error from the same hook would instead be routed back through `handle_perform_exception` there). **The trace continues as E1** from "MIDDLEWARE: `around_job_execution` finish".
  - `on_job_executed`: raised inside `Runner#execute_job`'s ensure, after the runner-level safe around chain already completed. `executed_at` and the counter/status updates both happened before this point. Shutdown propagates past the receive path into the Runner's run loop.
  - `around_job_execution`, before the chain's core reached `perform_job` (a pre-yield raise, a `shutdown_on` match classified there, or a call hook's `Shutdown` from that middleware): `Chain.build_safe` re-raises it, and the ensure skips `close_execution`, so no `executed_at`, no counter, no `on_job_executed`. Outside the host-app boundary, `execute_job`'s rescue then does what `activate_job`'s does for a still-`:ready` job: stops the worker `:unhealthy`, hands the job back through `handle_shutdown_job` (no `take_job`: a popped buffered job may still be the pump's `@pump_job`, already taken), and re-raises. The job closes at `on_job_not_executed`, retries intact (floored at 1, as every handback is).
  - `around_job_execution`, once the core reached `perform_job` (post-yield), or on a job a hook already resolved: `Chain.build_safe` re-raises the Shutdown. Same downstream as E1's tail (Shutdown exits `Runner#execute_job` after the ensure runs); a job `perform_job` left `:ready` is not handed back, and waits out its activation timeout.

**E5 (callout on C12).** What `Shutdown.unwrap` hands the engine.

  When `attempt_auto_fail` (or `handle_perform_exception`'s early-capture step) is called with a Shutdown wrapping a cause, `Shutdown.unwrap(shutdown)` returns `shutdown.cause` (or the Shutdown itself if no cause is set). This is what `fail_job` sends to the engine and what `set_error` captures on Resolution. The Shutdown wrapper is the framework's internal signal for "tear down the worker"; the engine and Resolution see the underlying cause. (See E3 for the inverse direction: the wrap site that creates the Shutdown in the first place.)

### F. Short-Circuit: A Hook Resolves the Job

A job hook may call `complete!` / `fail!` / `throw_bpmn_error!`. That is the supported way for a hook to short-circuit a job: an idempotency guard that finds the work already done, a circuit breaker that declines to try, a tenant paused for maintenance. The job resolves for real, on the wire, and everything downstream of the resolving hook that is *perform-like* stands down.

**The rule in one line: the chain always descends, and `ready?` decides whether work happens.** The middleware chain is never skipped and never canceled: a hook that returns without calling `perform.call` gets a forced continuation and a warning, in both `Chain.build_safe` and `Chain.build_propagating`. What a short-circuit changes is not the shape of the traversal but whether each gated step finds anything left to do.

**Which moments are gated, and why those.** `validate_inputs!`, each `before_perform` hook, the `around_perform` chain, and `timed_perform` each ask `job.ready?` at the moment they arrive; `after_perform` asks only `perform_started_at`. Together these give one invariant: **no perform-like hook fires on a job settled before perform was attempted.** Input validation is a precondition of the work, not a member of the perform triple, so an invalid job doesn't get the triple either (see the note at the end of this section). The system-lifecycle hooks (`on_job_activated`, `around_job_execution`, `on_job_executed`) are ungated and fire for every job that was activated, whatever became of it. They are where a short-circuited job is observed.

**Reporting.** `Worker.log_short_circuit` emits one `:info` line when the job settled without perform being attempted:

```
[busybee] Skipping perform for <type> job #<key>, already resolved by a hook
[busybee] Skipping perform and one or more perform hooks for <type> job #<key>, already resolved by a hook
```

The second form appears when a matching perform-family hook didn't fire: a later `before_perform` that `Hooks.run` skipped, an `around_perform` in a chain that was never entered, or any `after_perform`, which never fires here. Hooks that never got the chance are matched by `Hooks.would_fire?`, which reads `status:` and `error:` filters on `before_perform` and `around_perform` as met, since those can only ever see a ready job; `after_perform` filters are matched against the job as it settled.

It fires from `run_hooked_perform`'s non-raising path, which is what separates a deliberate short-circuit from an invalid job; the latter leaves by way of `MissingInput` and is reported as a failure instead. There is no single gate every short-circuit passes through (skipping the `around_perform` chain means perform's own gate is never evaluated), which is why the line lives at the end of the method rather than at a gate.

**F1. From `before_perform`.**

**At a glance:**

```
HOOK: before_perform (unsafe), calls job.complete!(vars)
GRPC: job completed (engine sees it as completed)
TIMESTAMP: resolved_at
STATUS CHANGE: -> complete
-- later before_perform hooks skipped --
-- around_perform chain not entered --
-- perform not attempted; no perform_started_at --
-- after_perform does not fire --
LOG: info, perform skipped (and perform hooks, if any matched)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
-- Runner continues to the next job --
```

**Walkthrough:**

  - Common 6's first gate passes (`ready?`), so `validate_inputs!` runs normally.
  - HOOKS: `before_perform`. The hook calls `job.complete!(vars)`; `ensure_resolvable!` finds the job `:ready` and permits it.
    - `resolution.set_result(vars)`: the result axis is unclaimed, so the hook's variables are what the engine receives.
    - GRPC CALL: `client.complete_job(key, vars:)`. TIMESTAMP: `resolved_at`. STATUS CHANGE: `-> complete`.
  - GATE (in `Hooks.run`): `job.ready?` is false before the next `before_perform` hook, so it and every hook registered after it are skipped; `run` returns how many. A second gate that would have called `fail!` never runs, so no `JobAlreadyHandled`.
  - GATE: `job.ready?` is still false, so the `around_perform` chain **is not entered at all**: no pre-yield middleware, no core, no post-yield middleware.
  - `log_short_circuit` fires: resolved, and `perform_started_at` is nil. It names skipped perform hooks if `run` skipped any, or a matching `around_perform` or `after_perform` is registered.
  - `complete_automatically` returns immediately (`job.ready?` is false), so there is no second completion.
  - `run_perform_envelope`'s ensure: `after_perform` does **not** fire: `perform_started_at` is nil, so perform was never attempted and no perform-like hook belongs here.
  - MIDDLEWARE: `around_job_execution` finish (safe), unaffected; it brackets every activated job.
  - `execute_job`'s ensure: TIMESTAMP `executed_at`, counters, HOOK `on_job_executed` (safe).
  - Runner continues to the next job. No retry was consumed and no error was recorded: this was a completion, not a failure.

**F2. From `around_perform` pre-yield.**

The chain **was** entered (the gate before it saw a ready job), so the resolving middleware's own pre-yield code ran. Everything after it stands down: inner middleware links still run (the chain descends), but the core's own gate finds the job resolved and skips `timed_perform`, so `perform_started_at` is never stamped. Post-yield halves of every link run as normal: they are ordinary Ruby returning through the stack.

From here, **the trace continues as F1** from "`log_short_circuit` fires", where only a matching `after_perform` can name skipped hooks: every `before_perform` and `around_perform` hook ran.

Distinguishing detail: if the resolving hook returns *without* calling `perform.call`, the forced continuation runs the rest of the chain anyway and logs the "returned without yielding" warning. The warning fires for a short-circuit too: resolving is the idiom, skipping the yield is not, and the two are independent choices.

**F3. From `around_perform` post-yield.**

Perform ran and returned, so this is not a short-circuit at all: the work happened. Two things follow:

  - `perform_started_at` **is** stamped, so `after_perform` fires normally and no `:info` line is emitted.
  - With `complete_job_on_success` on, the chain's core already captured perform's return value onto the result axis, and that axis is **set-once**. A `complete!(vars)` here therefore transmits *perform's* result, not `vars`. The work's own answer wins over a wrapper's, and so the variables aren't dropped silently, `Job#warn_discarded_result` logs:

    ```
    [busybee] Discarding variables passed to complete! on <type> job #<key>, result
    already captured from perform's return value
    ```

    The gem's own auto-complete is exempt: it hands back the very object it captured, so there is nothing to discard.
    With it off, the core captured nothing (A8), so a `complete!(vars)` here sends `vars`, checked on their own, with no warning.

**F4. From `on_job_activated`, or `around_job_execution` pre-yield.**

The job is resolved before `Worker.perform_job` is ever called. `execute_job` still descends (the `around_job_execution` chain runs, `perform_job` runs), and every gate inside `run_hooked_perform` finds the job resolved, so **`validate_inputs!` does not run either**. That last part matters: without the gate, an invalid job that a hook had legitimately short-circuited would raise `MissingInput`, and `handle_perform_exception` sets the error axis unconditionally, so observers would see a failure that never happened.

From here, **the trace continues as F1** from "`log_short_circuit` fires", where any matching hook of the perform triple names skipped hooks: none of them ran.

Thread note for `on_job_activated`: under buffered streaming this hook fires on the **pump thread**, so a resolution from it is a wire call from that thread. The job then sits in the buffer before the run's thread takes it, so the resolution lands first. Nothing guards a hook that resolves *asynchronously*.

**F5. Not a short-circuit: the invalid job.**

An invalid job (a required input absent) is not resolved by anyone: it raises `MissingInput` out of `validate_inputs!`, and the trace is **Variant C**, autofail. It appears here only because it shares the perform-like hooks' silence: `before_perform`, `around_perform` and `after_perform` all sit behind gates that a failed validation never reaches, so none of the three fires: perform is not attempted, so nothing perform-like runs. The observation belongs to `around_job_execution` and `on_job_executed`, which fire as they do for every job, and to the engine, which learns of the failure through `fail_job`.

### G. GRPC Call Failures

Each resolution lifecycle method makes exactly one GRPC call: `complete!` → `client.complete_job`, `fail!` → `client.fail_job`, `throw_bpmn_error!` → `client.throw_bpmn_error`. All three go through the client's call seam:

- `Client::Call#attempt` wraps `::GRPC::BadStatus` in `Busybee::GRPC::Error` (a `Busybee::Error` < `StandardError`; the BadStatus is chained as `cause`);
- `with_retry` (`client/error_handling.rb`) optionally retries once around it (`Busybee.grpc_retry_enabled`, off by default).

A failed resolution call therefore surfaces to job-lifecycle code as an ordinary StandardError.

Two kinds of GRPC failure are outside these traces. Activation-side ones (the polling/streaming receive calls) happen before a Job exists and are runner-level concerns. Those from `update_retries`, `update_timeout` and `update_priority` raise the same `Busybee::GRPC::Error` but touch no Resolution state; inside perform they behave like any other perform-raised StandardError (Variant C).

**Worker-side state vs. engine-side state.** `result` and `error` are worker-side records of what came out of executing the job; `status` is the engine's ledger *as reflected on this worker*, and it advances only after the relevant GRPC call succeeds. The worker never observes engine state directly, so the two can diverge: `:failed` on the worker can pair with an incident on the engine, and `:ready` on the worker can pair with the engine still seeing the job as ACTIVATED (the engine-side name, visible in Operate and the Zeebe API, for what Busybee calls `:ready`). This split is the source of every G surprise.

Three design invariants govern every trace below:

1. **Outcome data is captured before the GRPC.** All three lifecycle methods call `resolution.set_result`/`set_error` *before* their GRPC call, so the Job carries the intended outcome even when the engine never learns of it.
2. **Framework-issued calls swallow; user-initiated calls propagate.**
   - The framework's own resolution calls (auto-complete in `complete_automatically`, autofail in `attempt_auto_fail`) rescue GRPC failures internally, log a warning, and continue (G1, G3). G1's rescue records the GRPC error on the job, since perform succeeded and left no error of its own. G3's does NOT: the original perform error was already captured at C10.
   - User-initiated lifecycle calls inside perform have no such rescue; the failure raises out of the perform call site and lands at C10 like any perform-raised error (G2, G4, G5).
3. **G1 and G3 involve exactly one GRPC call.** G1 swallows the auto-complete failure entirely (no autofail attempted; `complete_automatically` runs outside perform's rescue, so nothing routes it to `attempt_auto_fail`). G3 *is* the autofail's `fail_job`, and its failure is caught by `attempt_auto_fail`'s internal rescue. G2/G4/G5 involve a primary call plus an autofail attempt, so they fork along the two failure modes below.

**What `shutdown_on` does with a failed call.** An ancestor of `Busybee::GRPC::Error` in `shutdown_on` (`Busybee::Error`, `StandardError`; the class itself is refused at configuration) matches one. A listed raw gRPC status (`GRPC::Unavailable`) never does: C14's MATCHING stops at the `Busybee::GRPC::Error`, before its raw `cause`. On a match:

- **G2, G4 and G5** reach C14's check after the autofail attempt, and become E3, with the primary call's error as the `Shutdown`'s `cause`. When the autofail's own call fails with a match too, C12's check comes first and escalates with the autofail's error as the `cause`; C14 never runs.
- **G1 and G3** check the same lists in their own rescues (`escalate_unhealthy`) and stop the worker without failing the job: G1's completion never landed, and G3's failure couldn't be sent.

**Two failure modes shape G2, G4, and G5.** The primary call fails; whether the autofail's `fail_job` *also* fails depends on what kind of outage we're seeing.

- **Correlated outage** (the realistic same-network failure mode: network down, broker unreachable, GRPC channel broken): the autofail's `fail_job` also fails. `attempt_auto_fail` swallows it; the job stays `:ready` worker-side, the engine still holds the activation, the activation times out, and the engine re-yields the job with its retries count fully intact (the engine never received any of the failed calls). `after_perform` fires on the `:ready` job with the error on its axis, so a hook can report it or resolve the job; `on_job_executed` is the per-attempt signal either way.
- **Isolated transient** (less common: a single call gets a `GRPC::Unavailable` or `GRPC::DeadlineExceeded` while the connection otherwise works): the autofail's `fail_job` succeeds. Worker-side, `:failed` is recorded. Engine-side, the failure lands normally: one retry drained, re-yield after the backoff, an incident only once the budget exhausts.

**Retries accounting on `fail_job`.** `Job#fail!` always sends a concrete count: an explicit `retries:` argument passes through verbatim (including `0`, which the engine treats as exhausted → immediate incident), and a bare `fail!` sends **one less than the current count**, where "current" honors an `update_retries` override when one was set (`Job#next_retries`). After the RPC, the sent value becomes the job's own `retries` reader, so worker-side state tracks the engine's ledger. Every *delivered* failure therefore drains exactly one engine-side retry until the budget hits zero and the engine raises an incident.

Where each sub-variant lands:

| | Failing call | Handling | Worker-side state after | Engine's next move |
|---|---|---|---|---|
| G1 | `complete_job` (auto-complete, A) | logged + swallowed in `complete_automatically`, unless it matches `shutdown_on` (C14; worker stops) | `:ready`; result set, error set (for telemetry) | activation times out → re-yield with retries intact |
| G2 | `complete_job` (manual `complete!`, B) | propagates to C10; autofail attempted | isolated transient: `:failed` with both axes set; correlated outage: `:ready` with both axes set | isolated transient: one retry drained, re-yield after backoff; correlated outage: re-yield with retries intact |
| G3 | `fail_job` (autofail, C) | logged + swallowed in `attempt_auto_fail`, unless it matches `shutdown_on` (C14; worker stops) | `:ready`; error set (original perform error) | activation times out → re-yield with retries intact |
| G4 | `fail_job` (manual `fail!`, D) | propagates to C10; autofail retries the fail | same as G2 | same as G2 |
| G5 | `throw_bpmn_error` (manual, D) | propagates to C10; autofail attempts a *fail* | `:failed` (isolated transient), **never `:error`**, or `:ready` (correlated outage); BPMN error data on error axis | same as G2 (engine never sees the BPMN error code; the error boundary is never reached) |

What these two modes mean for retry budgets in production is in [Operating Busybee: Retries, Incidents and Poison Pills](../operating.md#retries-incidents-and-poison-pills).

**G1. `complete_job` fails during auto-complete (Variant A).**

**At a glance:**

```
-- instance.perform returns --
TIMESTAMP: perform_finished_at
-- result captured to Job --
VALIDATION: required outputs (unsafe)
VALIDATION: undeclared outputs (unsafe)
MIDDLEWARE: around_perform finish (unsafe)
-- automatic completion, outside perform's rescue --
GRPC: complete_job FAILS (engine still sees the job as activated)
-- error captured to Job (in complete_automatically rescue) --
-- failure logged and swallowed in complete_automatically --
HOOK: after_perform (unsafe; fires on :ready, with both axes set; the job is still resolvable here)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe; observes :ready + both axes set)
-- the job's host-app boundary closes --
-- activation times out; engine re-yields the job --
```

**Walkthrough:**

Follows Variant A unchanged through A10. G1 deviates at A11, inside the `job.complete!` that `complete_automatically` calls:

  - `job.complete!(result)`:
    - `resolution.set_result(vars)`: silent no-op (set-once; already set in A8). **The result axis is set even though completion is about to fail.**
    - GRPC CALL: `client.complete_job(key, vars: ...)` raises `Busybee::GRPC::Error`. **Workflow engine never hears about the completion; it still sees the job as activated.**
    - `resolve!(:complete)` does NOT run (`.tap`'s block is never reached). No `resolved_at` timestamp, no status change; the job remains `:ready`.
  - The error unwinds out of `job.complete!` into `complete_automatically`'s rescue (A10), never perform's:
    - ERROR CAPTURE: `job._record_error(Shutdown.unwrap(e))` records the rescued `Busybee::GRPC::Error` on the error axis. Symmetry with G2's early capture in `handle_perform_exception`: both telemetry surfaces (`after_perform`, `on_job_executed`) see *why* the completion failed.
    - ESCALATION CHECK: `escalate_unhealthy(e)` returns when nothing matches, as by default. A match in the worker's `shutdown_on` or `Busybee.shutdown_on_errors` (an ancestor of `Busybee::GRPC::Error`; C14's MATCHING never reaches the raw status under it), or a `Shutdown` from a `complete_job` call hook, re-raises here instead, stopping the worker with the job still `:ready`.
    - Logged: `"Failed to complete #{job.type} job ##{job.key}, #{Whereabouts.of(job, e)}"`, with the job as the line's carrier and the error appended, and swallowed. `Whereabouts.of` says where the job goes (table below).
  - `run_perform_envelope`'s ensure block:
    - HOOK: `after_perform` **fires**, with the job `:ready` and **both** axes set: the canonical "result set does not imply success, and error set does not imply failure on the engine side" case under Resolution's orthogonal model. The engine never heard, and the hook is handed a job it can still resolve.
  - MIDDLEWARE: `around_job_execution` finish (safe) runs normally; nothing is propagating.
  - `execute_job`'s ensure block:
    - TIMESTAMP: `executed_at`.
    - Job counters increment; fresh `Worker::Status` re-stamp.
    - HOOK: `on_job_executed` via `Hooks.run(:on_job_executed, job, safe: true)` (safe), the per-attempt signal; observes `:ready` with the result axis set.
  - Runner continues to the next job. The activation times out engine-side and the job is re-yielded, here and in G2 and G3: to the next poll for its type, and on Camunda 8.8.15 and later never to a stream. After a `NOT_FOUND`, there is no job left to re-yield; after another activation resolved it, that resolution decides: a retry once its backoff lapses, or an incident. A completion refused for its business ID leaves the job open, to time out and come back as any other.

**Where the log line says the job goes,** here and in G3 (`Worker::Whereabouts`):

| The failed call's error | The line says |
|-------------------------|---------------|
| `NOT_FOUND`: a canceled instance, or another activation that completed the job or threw a BPMN error a boundary caught | `which the engine no longer has` |
| `FAILED_PRECONDITION`, the job "is in state" `FAILED` or `ERROR_THROWN`: another activation failed it or threw a BPMN error nothing caught | `which another activation already resolved` |
| `FAILED_PRECONDITION`, over the business ID: the instance already has one, or is a call activity's child | `which can't be completed with that business ID` |
| Anything else, for a job from a polling or hybrid worker | `left to time out and be polled again` |
| Anything else, for a job from a streaming worker | `left to time out, must be polled for` |
| Anything else, for a job no runner took in, as from a test's `perform_job` | `left to time out` |

The `FAILED_PRECONDITION` rows match on the engine's details, first match in `REFUSALS`; details that match none are "anything else". The mode is the `worker_mode` on the job's `worker_status`.

**G2. `complete_job` fails during manual `complete!` (Variant B).**

**At a glance:**

```
-- instance.perform calls complete!(result) --
VALIDATION: required outputs (unsafe)
VALIDATION: undeclared outputs (unsafe)
-- result captured to Job --
GRPC: complete_job FAILS (engine still sees the job as activated)
-- GRPC::Error raises out of complete!, aborting the rest of instance.perform --
TIMESTAMP: perform_finished_at
-- around_perform middleware post-yield NOT run --
-- error captured to Job (early in handle_perform_exception) --
-- autofail attempted (if ready?) --
GRPC: autofail fail_job (engine sees it as failed, one retry drained)
TIMESTAMP: resolved_at
STATUS CHANGE: -> failed (worker-side; engine schedules the retry)
HOOK: after_perform (unsafe)
MIDDLEWARE: around_job_execution finish (safe)
TIMESTAMP: executed_at
HOOK: on_job_executed (safe)
-- the job's host-app boundary closes --
```

The at-a-glance above traces the **isolated transient** branch (autofail's `fail_job` succeeds); the **correlated outage** branch swallows at C12 and ends `:ready` → activation timeout → re-yield. See the prose below.

**Walkthrough:**

Begins as B8–B9 and ends as C10–C16; what's distinctive is the state carried into C10.

  - B9, inside `job.complete!`: output validations pass.
    - `resolution.set_result(vars)`: **result axis set before the GRPC.**
    - GRPC CALL: `client.complete_job(key, vars: ...)` raises `Busybee::GRPC::Error`. Engine still sees the job as activated; `resolve!(:complete)` never runs; the job remains `:ready`.
  - The GRPC::Error raises out of `complete!` at its perform call site, aborting the remainder of `instance.perform`. From here **the trace continues as Variant C from C8** ("instance.perform raises StandardError", here the GRPC::Error): `perform_finished_at` stamps, `around_perform` post-yield middleware does NOT run, and the error lands at C10.
  - Distinctive state at C10 (vs. plain Variant C):
    - EARLY ERROR CAPTURE: `job._record_error(grpc_error)` captures the *GRPC error* (`Shutdown.unwrap` passes non-Shutdown errors through). **Both axes are now set: the result perform intended to deliver, and the error that blocked delivery.** `after_perform` hooks can read both.
    - C11: the job is still `ready?` (the manual complete never resolved), so `attempt_auto_fail` runs `job.fail!(grpc_error)`:
      - Inside `fail!`: `resolution.set_error(...)` is a silent no-op (set-once on the error axis).
      - GRPC CALL: `client.fail_job(key, "[Busybee::GRPC::Error] ...", retries: <count - 1>, backoff: <the worker's fail_job_backoff>)`.
      - **Isolated transient** (this `fail_job` succeeds): the engine records the failure (one retry drained) and re-yields the job after the backoff. The engine never learns the result hash, so the completed work is retried wholesale (an idempotency point for perform authors); the worker-side Job carries both result and error. `resolved_at` stamps; STATUS CHANGE: → `:failed` (worker-side); `after_perform` fires at C15. An incident arises only once the retry budget exhausts.
      - **Correlated outage** (this `fail_job` also fails, the realistic same-network case): `attempt_auto_fail` logs and swallows per C12, unless the failure matches `shutdown_on` (C14, below); the job stays `:ready` worker-side; `after_perform` fires on it; the activation times out and the engine re-yields the job with retries fully intact (none of the failed calls reached engine state).
    - C14: `Shutdown.triggered_by?(grpc_error, self)`: if an ancestor of `Busybee::GRPC::Error` is configured in `shutdown_on` (the class itself is refused; a raw gRPC status, under the GRPC error, is never reached), the wrap fires and **the trace continues as E3** (perform-side path). Not matched by default. In a correlated outage, C12's check meets the autofail's own error first, and the trace continues as E1 from `after_perform`, with that error as the `cause`.
  - The tail is C15–C16 unchanged.

**G3. `fail_job` fails during autofail (Variant C).**

No new trace shape: C12's rescue already covers the mechanics; this names the resulting state. Variant C runs unchanged into C13, whose `fail_job` raises `Busybee::GRPC::Error`; `attempt_auto_fail`'s rescue (C12) catches it, logs `"Failed to fail #{job.type} job ##{job.key}, #{Whereabouts.of(job, e)}"` (G1's wording) with the error appended, and swallows it. From there **the trace continues as C14** with the *original perform error*: the GRPC failure meets only C12's own `shutdown_on` check, never C14's (the intro's swallow-vs-propagate asymmetry). C12's check walks the GRPC failure's own `cause` chain, which never reaches the perform error: autofail runs after perform's rescue has closed (C10).

Resulting state: error axis set with the original perform error (C10's early capture, not the GRPC error); result axis unset; status `:ready`. `after_perform` fires at C15 on the `:ready` job; `on_job_executed` fires at C16 as the per-attempt signal. The activation times out and the job is re-yielded; autofail's intended `backoff` never applied, and the engine's retry count is untouched.

**G4. `fail_job` fails during manual `fail!` (Variant D).**

Same shape as G2 with fail-side specifics. Begins at D8: `resolution.set_error(error_data)` (**error axis set with the user's intended error data before the GRPC**), then `client.fail_job` raises `Busybee::GRPC::Error`; `resolve!(:failed)` never runs; the job remains `:ready`. The GRPC::Error raises out of `fail!` at its perform call site, aborting the remainder of `instance.perform`; **the trace continues as Variant C from C8** and lands at C10.

Distinctive state at C10 (contrast G2):

  - EARLY ERROR CAPTURE: `job._record_error(grpc_error)`: **silent no-op.** The error axis already carries the user's intended error data from D8 (set-once). The Job permanently records what the worker meant to signal, not the transport failure that blocked it.
  - `attempt_auto_fail` retries the fail with the *GRPC error*: `job.fail!(grpc_error)`; its internal `set_error` no-ops again.
  - **Isolated transient** (this `fail_job` succeeds): the engine records the failure (one retry drained) and re-yields after the backoff. The engine's failure message is the GRPC error's (`"[Busybee::GRPC::Error] ..."`), a transport failure external monitoring can alert on, while the Job's error axis carries the user's original `fail!` data. The user's original `retries:`/`backoff:` arguments are silently dropped on autofail recovery (they live nowhere on the Job; autofail sends the worker's resolved `fail_job_backoff`, handed over at step 2, and the standard decrement).
  - **Correlated outage** (this `fail_job` also fails): same tail as G3: `:ready`, `after_perform` fires, activation timeout, engine re-yields with retries intact.
  - Result axis: unset. Perform aborted at the `fail!` call site, so, unlike a successful Variant D, there is no D10 partial-payload capture (`job._record_result` is bypassed by the propagating error).
  - C14 `shutdown_on` interaction: same as G2.

**G5. `throw_bpmn_error` fails during manual `throw_bpmn_error!` (Variant D).**

Same shape as G4; the deltas:

  - The pre-GRPC capture is `resolution.set_error(bpmn_error_data(...))`: the error axis carries `error_code` and `error_message` (plus `error` when an Exception was passed) before the GRPC.
  - The recovery path is autofail, not a BPMN-error retry: the framework only knows how to auto-recover *failures*, not BPMN errors. The job resolves `:failed` worker-side, **never `:error`**, and the engine never sees the BPMN error code at all.
  - **Isolated transient** (autofail's `fail_job` succeeds): the engine records a plain failure (one retry drained, re-yield after backoff), so the BPMN error never reaches an error boundary in the process definition; the re-yielded attempt gets another shot at delivering it. The intended-but-undelivered BPMN routing is visible worker-side as the error axis's `error_code` alongside status `:failed`.
  - **Correlated outage** (autofail's `fail_job` also fails): `:ready` worker-side with `error_code` set on the error axis; engine re-yields the job for another attempt at perform, with retries intact. Hook surfaces can observe the undelivered BPMN intent on the unresolved job.

### H. Non-`StandardError` Serious Exceptions

"Safe" in this gem means **rescues `StandardError`**. It does NOT mean "rescues anything." An exception that descends from `Exception` without going through `StandardError` gets past every rescue in the lifecycle, including the ones labeled safe. Most never match it. The `rescue Exception` clauses on its way (in the perform envelope, the hook chains and `execute_job`) only note it before raising it again; the one exception is a hook's own, raised over another already on its way, which the chain logs (C8).

Such exceptions come in three kinds:

| Kind | Classes | What marks it |
|------|---------|---------------|
| Deterministic developer errors | `ScriptError` descendants: `SyntaxError`, `LoadError`, `NotImplementedError` | The same input raises the same error on every attempt |
| Situational unrecoverable errors | `NoMemoryError`, `SystemStackError` | Process-level conditions where even autofail's `fail_job` would likely fail: the message allocation alone could exhaust memory, or the stack growth overflow it |
| Signal control flow | `SignalException` (with descendant `Interrupt`), `SystemExit` | Not a perform error at all |

**The first two follow the same path below.** For the deterministic kind that path is a poison pill: the job crash-loops and no incident is ever raised. [Operating Busybee: Retries, Incidents and Poison Pills](../operating.md#retries-incidents-and-poison-pills) describes what an operator sees and the stopgap. The operationally correct behaviors differ (autofail and an incident for the deterministic kind, a restart by the supervisor for the situational one), and widening the rescue to the deterministic kind is tracked as future work. For the traces below, treat `SyntaxError` / `LoadError` / `NoMemoryError` as the representative shapes.

**Signal control flow rarely gets here.** The CLI traps `INT`, `QUIT` and `TERM` (`CLI::STOP_SIGNALS`), and the first such signal becomes a graceful `runner.stop!`, which lets the job in progress finish. A raw signal-class exception reaches the perform path only:

- from user code raising one directly;
- from a signal the CLI doesn't trap and Ruby raises as a `SignalException` on the main thread;
- from a runner embedded without equivalent traps.

Two consequences shape every trace below:

1. **`perform_and_resolve`'s `rescue StandardError, Shutdown` does NOT catch.** `handle_perform_exception` does not run; no early error capture, no autofail, no `Shutdown.triggered_by?` check (and therefore no `Shutdown` wrap; Category E's perform-side path is unreachable from H). The error simply propagates out.
2. **Every `ensure` block still runs, and the last one raises the fire alarm.** `timed_perform`'s ensure stamps `perform_finished_at`, `run_perform_envelope`'s ensure fires `after_perform` (perform was attempted, so it runs here too), and `execute_job`'s ensure, the first runner code the error passes, raises the alarm, stamps `executed_at` and updates the counters, then skips `on_job_executed` because the alarm is up.

Once a non-`StandardError` exits `Runner#execute_job`, it propagates past the runner's run-loop `rescue Busybee::Worker::Shutdown` (which matches Shutdown only) and into whatever process supervises the runner. That's outside per-job-lifecycle scope; H traces end at the `Runner#execute_job` exit.

**H1. Raised directly from `instance.perform`.**

**At a glance:**

```
-- instance.perform raises SyntaxError / LoadError / NoMemoryError / etc. --
TIMESTAMP: perform_finished_at
-- around_perform middleware post-yield NOT run, unless it rescues; the error leaves the chain either way --
-- error NOT captured to Job (perform_and_resolve's rescue StandardError, Shutdown does NOT match) --
-- autofail NOT attempted (handle_perform_exception did not run) --
HOOK: after_perform (contained: its StandardError or Shutdown is logged behind the in-flight error; the ensure runs for a non-StandardError too; job is :ready with no error captured)
-- around_job_execution post-yield NOT run, unless it rescues; the error leaves the chain either way --
-- fire alarm raised (exit immediately) --
TIMESTAMP: executed_at
-- on_job_executed NOT fired (the alarm is up) --
-- the job's host-app boundary closes with the error in flight: the host runs its completion and may report it (Rails.error, on 7.2 and later) --
-- non-StandardError exits Runner#execute_job; bubbles past the runner loop's Shutdown-scoped rescue (no match), into the supervising process --
-- engine still sees the job as ACTIVATED; activation times out; re-yield as a fresh Job --
```

**Walkthrough:**

  - Continuing `timed_perform(instance)`:
    - TIMESTAMP: `perform_finished_at` (stamped in `timed_perform`'s ensure as perform exits, same as A8/B11/C8/D10; every variant stamps this).
  - MIDDLEWARE: `around_perform` finish does NOT run. A non-`StandardError` propagates through `Chain.build_propagating` (used for `:around_perform`) and after-yield code is skipped; a middleware that rescues it still sees it leave its link (C8), and one raising over it has its own error logged.
  - The error reaches `perform_and_resolve`'s `rescue StandardError, Shutdown` and **does NOT match**. EARLY ERROR CAPTURE does not run; `attempt_auto_fail` does not run; the `Shutdown.triggered_by?` check at C14 is unreachable. The Job's error axis stays unset; the result axis stays unset (perform raised before `job._record_result` ran).
  - `run_perform_envelope`'s ensure block:
    - HOOK: `after_perform` **fires**. A Ruby `ensure` runs for a non-`StandardError` too, and `perform_started_at` is set. The Job it receives is `:ready` with neither axis set, since the capture at C10 was never reached. It runs contained behind the in-flight error (`fire_after_perform` with `unwinding:` set): a `StandardError` or `Shutdown` it raises is logged, and the poison pill carries on, never turned into an ordinary reported failure. A non-`StandardError` of its own takes the first one's place (see [Cross-Category Interactions](#cross-category-interactions)).
  - MIDDLEWARE: `around_job_execution` finish (safe) does NOT run. `Chain.build_safe`'s `rescue StandardError` does NOT match; non-`StandardError` propagates through. A middleware that rescues it still sees it leave its link once it returns, as a `Shutdown` from below does, and whatever one raises over it, a `Shutdown` included, is logged.
  - `execute_job`'s ensure block (always runs):
    - The in-flight error pulls the fire alarm, so it is raised here, the first runner code it passes.
    - TIMESTAMP: `executed_at`.
    - Job counters increment.
    - HOOK: `on_job_executed`, **skipped**: the alarm is up.
  - The error leaves the job's host-app boundary through the host's wrapper, which runs its completion with the error in flight; under Rails, `executor.wrap` reports it to `Rails.error` as unhandled on 7.2 and later (earlier versions report only `StandardError`s). The alarm was raised first, so later boundaries yield bare ([internal.md](../internal.md#host-app-boundary)).
  - The non-`StandardError` exits `Runner#execute_job` and propagates past the runner's run-loop `rescue Busybee::Worker::Shutdown`, which matches Shutdown only, not arbitrary `Exception` descendants. The supervising process (typically the `busybee` command, or whatever embeds the runner) is the next catch site.
  - Engine-side, the activation lock was never released; the job remains ACTIVATED until the activation times out, then is re-yielded as a fresh Job. Retries count is intact (no `fail_job` call landed). If the supervising process restarts the runner cleanly, the next attempt at this same job picks up from the engine's untouched count.

**H2. Raised from an unsafe hook (`before_perform`, `around_perform` pre-yield, `around_perform` post-yield).**

The three origin sites converge on H1's "reaches `perform_and_resolve`'s `rescue StandardError, Shutdown` and does NOT match"; from there, **the trace continues as H1**. The pre-rescue prefix differs per site:

  - From `before_perform` (Common 6): `Hooks.run(:before_perform, ..., safe: false)`'s `rescue StandardError` does NOT match; non-`StandardError` propagates straight out. The around chain never starts; `perform_started_at` and `perform_finished_at` are NOT stamped, so `after_perform` does NOT fire.
  - From `around_perform` pre-yield (Common 6): `Chain.build_propagating` lets a hook's own error through as raised when nothing came up from below, so a non-`StandardError` propagates straight out. The around chain's core block was never entered: `perform_started_at` and `perform_finished_at` are NOT stamped, so `after_perform` does NOT fire.
  - From `around_perform` post-yield: `perform_started_at` and `perform_finished_at` ARE stamped, so `after_perform` fires. After a good `perform`, the result axis may carry whatever `perform` returned: `job._record_result` ran in the core block before the offending middleware's post-yield code. Raised over perform's error, it unwinds as itself through every outer link (C8), and `run_around_perform` first records perform's error on the job (C9), so `after_perform` sees it there.

Identical site list and rationale as E2; the divergence is at the catch sites further down: the shared policy re-raises Shutdown at safe layers (Category E), while non-`StandardError` bypasses them implicitly.

**H3. Raised from a safe hook (`on_job_activated`, `on_job_executed`, `around_job_execution`), or from `after_perform`.**

The "safe" label is misleading for non-`StandardError`: `Hooks.run(safe: true)` and `Chain.build_safe` both rescue `StandardError` only. Non-`StandardError` propagates through every safe layer. Surface point depends on origin site:

  - `on_job_activated`: raised inside `Runner#activate_job`. Propagates past the activate step, past whichever receive path activated this job (`Polling`, `Streaming`, `Hybrid`), into the supervising process; from the streaming pump, only when its stop wins the reason, and otherwise as a post-stop error on T3's `status.error`. Neither closer fires for this job: `execute_job` was never reached, and unlike E4 there is no handback, which would be a wire call made under the very condition that makes wire calls unsafe.
  - `after_perform`: raised inside `run_perform_envelope`'s ensure during `Hooks.run(:after_perform, job)`. A non-`StandardError` is outside the run's own rescue either way, so it emerges from `perform_job` past the outer rescue as well; **the trace continues as H1** from "MIDDLEWARE: `around_job_execution` finish".
  - `on_job_executed`: raised inside `Runner#execute_job`'s ensure, after `executed_at` and the counter/status updates already ran. Non-`StandardError` exits `Runner#execute_job` directly and propagates as in H1's tail.
  - `around_job_execution`: raised inside the runner-level safe around chain. `Chain.build_safe`'s `StandardError`-only rescue doesn't catch. Same downstream as H1's tail.

**H4. `shutdown_on` with a non-`StandardError` class is rejected at configure-time (sanity check, non-trace).**

`Busybee.shutdown_on_errors` and the per-worker `shutdown_on` DSL both feed `Shutdown.triggered_by?(exception, self)` at C14 in `handle_perform_exception`. C14 is reachable only from `perform_and_resolve`'s `rescue StandardError, Shutdown` and `perform_job`'s outer `rescue StandardError`, which match no non-`StandardError` except `Shutdown`, so a non-`StandardError` registered in `shutdown_on` would never reach the check at runtime when raised on its own; it could match only down a `StandardError`'s `cause` chain (C14's MATCHING). To prevent this near-silent no-op, both setters validate at configure-time: `Busybee.shutdown_on_errors = [Interrupt]` raises `ArgumentError`, and `shutdown_on Interrupt` inside a worker class body raises `InvalidWorkerDefinition`. The configuration knob is `StandardError`-bound by construction. Documented as a non-trace because there's no lifecycle path to draw: the invalid configuration never makes it past assignment.

### Cross-Category Interactions

Interactions across E/F/G/H that belong to no one category and need no trace of their own.

**Engine-doesn't-know paths unify behind activation timeout.** Several lifecycle-edge paths share the property that the engine never receives a resolution signal:

- an escalation from a safe hook or `after_perform` (E4) over a job `perform_job` left `:ready` (before `perform_job`, E4 hands the job back instead);
- G1, G3, and the correlated-outage variants of G2, G4 and G5;
- every H path (H1, H2, H3) on a job not already resolved when the error struck.

In all of them, `status` stays `:ready` on the worker, whatever the result and error axes hold, and the engine sees the job as ACTIVATED until the activation timeout fires. That timeout is the one recovery mechanism: it re-yields the job as a fresh Job with retries intact, since no `fail_job` reached the engine (a *delivered* autofail drains a retry). This is the worker-side/engine-side divergence of G's intro, across the categories. The exception is an escape from an `after_call` hook on a resolving call that succeeded: `status` stays `:ready` there too, but the engine has heard.

**H-style escapes can originate from any GRPC call site, not just `perform`.** Category H's at-a-glance shows the non-`StandardError` originating from `instance.perform`, but the escape pattern is identical regardless of where it's raised, as long as it propagates out of `perform_job`. A `SystemExit` raised mid-`complete_job` (e.g., a callback in user code called `Kernel#exit`) acts like H1: `complete_automatically`'s rescue doesn't match either, so the SystemExit propagates through unchanged. Same for any non-`StandardError` from `fail_job` (in autofail or in user code) or `throw_bpmn_error`. Practical implication: H's "every ensure block fires" consequence applies uniformly; the originating site only changes which timestamps have already stamped and which intermediate state was captured before the escape began.

**`Busybee::Worker::Shutdown` in `shutdown_on` is refused, as H4.** It is outside `StandardError`, so both setters reject it at configure time. A Shutdown needs no entry: it stops the worker wherever it is raised.

**On the H1 tail, only one of busybee's hooks can replace the error in flight: `after_perform`, with a non-`StandardError`.** In Ruby, an exception raised in an `ensure` *replaces* the one already unwinding, which survives only down the new one's `cause` chain.

- `on_job_executed` can't raise one there: it no longer fires, the fire alarm being up by then.
- `after_perform` runs contained behind whatever is unwinding, an error that pulls the fire alarm or a `Shutdown` (E1): its own `StandardError` or `Shutdown` is logged. Its own non-`StandardError` isn't contained, and leaves in the first one's place.
- The host app's own code can too: a callback raising as the job's host-app boundary closes, whatever it raises.

The Job's error axis was never populated on the H1 path (no early capture without C10), so after such a replacement the `cause` chain is the original's only record. Look there when a backtrace ends somewhere you didn't expect.
