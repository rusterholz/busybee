# Demo App Internals

Maintainer reference for the simulation engine, speed scaling, and fleet dynamics. For an overview of what the app does and how to run it, see the [README](../README.md).

## Simulation Architecture

The demo simulates an e-commerce fulfillment pipeline. Real-world delays (warehouse picking, driving) are replaced by time-scaled sleeps in the Sim workers.

**Order generation** is handled by Clockwork (`clock.rb`), which runs inside the `clockwork` Docker container (active only with the `auto` profile). It creates orders at a configurable rate using Faker-generated customer data and random items from the 15-item catalog.

**Tick/accumulator math**: Clockwork's minimum granularity is 1 second. At high speeds the scaled interval (`base_interval / speed`) drops below 1s, so the clock ticks every second and batch-creates orders. A fractional accumulator prevents drift:

```
tick = max(base_interval / speed, 1)
orders_per_tick = speed * tick / base_interval
```

Each tick, `accumulator += orders_per_tick`, then `batch = accumulator.floor` orders are created and the fractional remainder carries over.

**Catalog sampling**: Each order gets 3–10 random items from the 15-item catalog. The inventory is arranged so that every pair of warehouses misses exactly 2 items and every triple covers all 15, which makes 3-shipment orders possible but 4-shipment orders impossible.

**Restocking**: `Sim::GuaranteedRestock` runs before each order enters the BPMN pipeline. It ensures enough inventory exists to fulfill the order, creating a sawtooth restocking pattern (generous restock when any warehouse runs low, partial restock otherwise).

**Worker rollovers**: the business workers recycle themselves like a rolling deploy, so the Monitoring dashboard shows a realistic incarnation history and busybee's graceful-shutdown path is exercised continuously. A non-Sim `around_perform` hook (in the busybee initializer) samples a time-rate hazard at each job boundary; when it fires it raises `Sim::Rollover`, a declared shutdown error that busybee turns into a graceful `:unhealthy` shutdown, and `restart: unless-stopped` brings the container back as a fresh incarnation with a new `worker_name`. Rolling *before* `perform` also fails the triggering job, so one hook simulates two production events at once: a rollout and an ordinary transient failure that the engine's retry then recovers. The hazard rises with the worker's `uptime_s` and is computed entirely in sim-seconds, so jobs-per-rollover stays constant across `DEMO_SPEED` (mean time-to-roll is a few minutes per container at speed 1). Sim's own workers are exempt: recycling them mid-flight would stall the pipeline. Set `DEMO_ROLLOVERS=false` to disable rollovers for a stable watch session.

## Speed Scaling

`DEMO_SPEED` (set via `bin/demo start --speed N`, default 1) affects every time-dependent parameter:

| Parameter | Formula | Effect |
|-----------|---------|--------|
| Order creation rate | `base_interval / speed` (clamped to 1s ticks with batching) | Higher speed → more orders per second |
| Pick-and-pack delay | `item_count * 1.4s * jitter / speed` | Faster warehouse processing |
| Delivery delay | `distance * 1.5s * jitter / speed` | Faster deliveries |
| Fleet size | `round((4 * speed + 83) / 29)` drivers | Linear scaling: more drivers at higher throughput |

Jitter is uniform in `[0.8, 1.2)` for both Sim workers.

### Example Values

| Parameter | Speed 1 | Speed 10 | Speed 30 | Speed 50 |
|-----------|---------|----------|----------|----------|
| Order interval | 12s | 1.2s | 1s (2.5/tick) | 1s (4.2/tick) |
| Pick-and-pack (5 items) | ~7s | ~0.7s | ~0.23s | ~0.14s |
| Delivery (8 units) | ~12s | ~1.2s | ~0.4s | ~0.24s |
| Fleet size | 3 | 4 | 7 | 10 |

## Fleet Dynamics

The driver fleet is a fixed size, seeded at startup via `db/seeds.rb`. Fleet size scales linearly with speed (see [Speed Scaling](#speed-scaling)), giving 3 drivers at speed 1 and 7 at speed 30.

The seed runs only when `db:prepare` creates the databases, so the fleet is sized by the speed of the first start after a `clean`. A `stop` and a `start --speed N` keep the old fleet: the delays rescale, the driver count doesn't. `bin/demo clean` before the start resizes it.

**Assignment** (`AssignDriverWorker`): When a shipment needs a driver, the worker creates a `DriverRequest` record and tries to assign the available driver with the lowest total mileage. If a driver is available, it's assigned immediately and the process continues. If all drivers are busy, the worker returns nil driver info along with the request ID, and the BPMN process waits at an intermediate message catch event.

**Request fulfillment** (`CompleteDriverDeliveryWorker`): After completing a delivery, the worker releases the driver (adds mileage, clears assignment) and checks for queued `DriverRequest` records. If an open request exists, it claims the oldest one, assigns the driver to the new shipment, and publishes a `driver_available` BPMN message. This unblocks the waiting process instance via Zeebe message correlation. The claim is one transaction, which Rails opens on SQLite as `BEGIN IMMEDIATE`: it holds the delivery database's only write lock from before it reads the request until it commits, so no two workers claim the same request. (The query's `lock` adds nothing here; ActiveRecord leaves it out of the SQL on SQLite.)

**Message correlation**: The BPMN `deliver_shipment` process uses an exclusive gateway after `assign_driver` to check if a driver was assigned (`driver.id != null`). If not, an intermediate message catch event waits for a `driver_available` message correlated on the `DriverRequest` ID. The message payload carries `driver_id` and `driver_name`, which are mapped into the process variable space via I/O mappings.

**Idempotent retry**: `CompleteDriverDeliveryWorker` handles three retry states: (A) not yet processed (`current_shipment_id == shipment_id`), (B) released but no request claimed (`current_shipment_id == nil`), and (C) released and already reassigned to a queued request (`current_shipment_id` is a different shipment). The mileage addition is skipped if the driver was already released, and the message is re-published if a request was already claimed.

## Pipeline Throughput

The primary bottleneck is `LoadItemAvailabilityWorker` in the `prepare_order` process. Each order fans out to 3–10 availability checks (one per line item), and these are multi-instance but still limited by the Zeebe job poll interval and single-threaded worker execution.

**Diagnosing bottlenecks**: At high speeds, grep the logs for submitted backlog counts:

```bash
docker compose logs clockwork | grep submitted_backlog
```

A growing backlog means orders are being created faster than the pipeline can process them. To find which worker type is the bottleneck:

```bash
docker compose logs workers_logistics | grep -c "Loaded availability"
docker compose logs workers_logistics | grep -c "Created Shipment"
```

Compare rates: if availability checks lag behind order creation, that's the bottleneck.

**Expected throughput**: At speed 1, the pipeline processes roughly 1 order every 12 seconds. At speed 50, throughput peaks around 3–4 orders/second before the fan-out bottleneck becomes significant.

## Tuning Parameters

All constants with their formulas and derivation:

| Constant | Location | Value | Rationale |
|----------|----------|-------|-----------|
| `BASE_DELAY` (pick-and-pack) | `PickAndPackWorker` | 1.4s/item | ~7s for a 5-item order at speed 1 |
| `BASE_DELAY` (delivery) | `DeliveryRunWorker` | 1.5s/distance unit | ~12s for avg 8-unit delivery |
| Picker concurrency | `PickAndPackWorker::PICKERS` | 3 | Simulates 3 warehouse pickers |
| Fleet size | `db/seeds.rb` | See [Speed Scaling](#speed-scaling) | More drivers at higher throughput |
| Message TTL | `CompleteDriverDeliveryWorker` | 30 seconds | Time window for message correlation before expiry |
| Order interval | `clock.rb` | `12/speed` seconds | Base order rate |
| Item count range | `clock.rb` | 3–10 items | Wide range for shipment count variety |
| `BASE_ROLL_SECONDS` | `Sim::RolloverPolicy` | 240s | Base mean time-to-roll, in sim-seconds |
| `UPTIME_SCALE` | `Sim::RolloverPolicy` | 180s | Uptime at which the roll hazard doubles |

## YAML Configuration

Worker containers use per-domain YAML config files (`config/busybee/<domain>.yml`) loaded via `busybee --config`.

`oms.yml`, `logistics.yml` and `delivery.yml` list their workers only. `sim.yml` adds a global `job_timeout` override for its long-running workers.

Note that some worker settings remain in the DSL (e.g., Sim workers' `complete_job_on_success false`). These are intrinsic to the worker's behavior and shouldn't be overridden at deploy time. YAML config is for operational tuning: settings that might vary by environment or deployment.

## Monitoring & Lifecycle Hooks

The Monitoring domain demonstrates how an app consumes busybee's lifecycle hooks. It owns no business logic (it's a passive recorder plus a read-only control center), and it records all three of busybee's lifecycle nouns (job, worker, call), each surfaced on the dashboard.

**Data model.** Three tables in the dedicated `monitoring` database, a TimescaleDB (Postgres) instance of its own; the business domains stay on SQLite. Migrations in `db/monitoring_migrate` are the schema's source, since a schema dump can't carry hypertables or retention policies.

- `Monitoring::JobRun`: one row per job activation, keyed by `(job_key, activated_at)`, since the engine re-offers a job under the same key, on a hypertable partitioned by activation time. Type, workflow coordinates (`bpmn_process_id`, `element_id`, `process_instance_key`), the recording process's `worker_name`, source, buffer depth, status (`ready`, `complete`, `failed`, `error`, `handed_back`), timings, error, and the job's `tags`.
- `Monitoring::WorkerProcess`: one row per worker *incarnation*, keyed by `(worker_name, job_type)`. The demo gives each container a per-boot-random `worker_name`, so every restart or `Sim` rollover is a new row: the dashboard's incarnation history. Holds the worker's phase, counters, buffer gauges, lifecycle timestamps, and the recorder's write-queue depth.
- `Monitoring::EngineCall`: one row per resolved gRPC call, fetch calls included, on a hypertable partitioned by resolution time. Insert-only.

`EngineCall`'s columns lay out busybee's **two-cardinality contract**. The call's `context_tags` (rpc, status, gRPC status, error class, worker class, job type, worker mode, workflow, element, source) are what a chart may group or series by: each has few distinct values. Its `logging_context` adds what you filter or drill down by: identifiers (`worker_name`, `job_key`, `process_instance_key`) and measures (attempts, network, backoff and total time, error message). A series per `job_key` would be a series per row, so the dashboard groups only by tags and aggregates the measures with exact percentiles over the raw rows.

**Hook registration.** All hooks live in one `Busybee.configure` block in `config/initializers/busybee.rb` (the brownfield-typical shape). The recording hooks (job, worker, `after_call`) fire with `safe: true`, so a recorder error can't disrupt job execution. The `around_perform` hooks are middleware, and their errors propagate, which the rollover hook relies on:

- **Job:** `on_job_activated` / `on_job_executed` / `on_job_not_executed` → `JobRun`.
- **Worker:** the four lifecycle hooks (`on_worker_started`, `_stop_requested`, `_stopping`, `_shutdown`) → `WorkerProcess`; `after_call` also refreshes the worker row, so a worker that only fetches still shows live counters.
- **Call:** `after_call` records every call as an `EngineCall` row, and folds a resolution call's outcome into its `JobRun` (see Resolution folding).
- **Per-job transactions:** one `around_perform` per domain wrapping `perform` in a transaction on *that domain's* connection (e.g. `Oms::Record.transaction`); a base-class `ActiveRecord::Base.transaction` would wrap nothing now that each domain has its own connection. `complete_driver_delivery` (publishes a Zeebe message mid-`perform`) and the async `Sim` jobs are excluded.

**Async recording & shutdown.** Hooks fire inline on the runner thread, so `Recorder` must not block it: each hook **snapshots** its subject synchronously (the `Job` mutates as it progresses) and queues the write for one writer thread per process (a `Concurrent::SingleThreadExecutor`). The writer lands writes in batches, one transaction per batch; if a batch fails, it replays that batch's writes one savepoint each, so only the bad write is dropped. Because a real sink is out-of-order and at-least-once, each write carries a `(lifecycle_rank, seen_at)` ordering key, and the ordering rule lives in the database statement: `Monitoring::GuardedUpsert` writes each observation as one `INSERT ... ON CONFLICT DO UPDATE`, atomic in Postgres. An observation ahead of the row's key takes over every column it carries; one behind it only fills the columns the row has no value for yet. Every write must carry the table's `NOT NULL` columns, even one that only ever updates an existing row, since Postgres checks them before resolving the conflict.

Writes travel in two lanes:

- **Worker lifecycle rows** (`record_worker`, from the four worker hooks) are never queued behind telemetry: each pass of the writer lands every queued lifecycle write before its next telemetry batch. `Recorder.flush_lifecycle` on `on_worker_shutdown` holds the graceful path until the closing row has landed, however much telemetry is queued.
- **Telemetry** (job runs, engine calls, and the per-call worker refresh, `refresh_worker`) is best-effort: a failed write is logged and dropped, and under a backlog the writes still queued at exit are dropped too.

The writer is **drained before the process exits**, as far as ten seconds allow. Ruby's shutdown runs `at_exit` handlers, *then* kills surviving threads. `Recorder.shutdown!`, registered `at_exit`, drains and stops the writer before that kill so queued rows land, and logs `write queue did not drain by process exit` when telemetry is left behind past the timeout.

**Resolution folding.** The async `Sim` workers call `complete!`/`fail!` from a background future, *after* `on_job_executed` has already recorded the run, and with no job hook firing at resolution time. So `after_call` folds the resolution RPC's outcome (`complete_job` → `complete`, `fail_job` → `failed`, `throw_error` → `error`) back onto the `JobRun` at execution rank. This works because a job's own engine calls self-correlate (the resolution call carries its `job_key` on whatever thread it runs), so the fold knows which run to update. A `fail_job` the Sim workers send to hand a job back at a stop marks the job `handed_back` first, and the fold records that instead of `failed`. The fold also times the run off the call: `resolved_at` is the resolution call's, and `total_duration_ms` runs from activation to it. (The job marks itself resolved only after its call hooks return, so the job's own stamps aren't there yet.) An async run's status and total time are therefore true; its perform and execution durations still measure the synchronous dispatch, since the hooks bracket the dispatch, not the deferred future.

**Retention.** TimescaleDB keeps six hours of history on its own job scheduler, with or without clockwork: retention policies drop `monitoring_job_runs` and `monitoring_engine_calls` chunks older than that, and a scheduled procedure (`monitoring_prune_worker_processes`, migration 017) deletes stopped worker incarnations untouched for six hours and any still marked running after a day. That second rule also catches a healthy worker idle on its stream for a day (it makes no calls, so its row isn't touched); the row comes back with the worker's next engine call.

**Liveness and replicas.** A worker's phase is its last lifecycle event, so a worker idling on its stream reads `running` however long it has been quiet; the dashboard shows the time since its last engine call ("idle 3m") as information, not as a verdict. `Monitoring::Replicas` counts, per job type at each instant, the incarnations started by then and not yet shut down. An incarnation killed before its shutdown hooks fire records no shutdown, so it keeps counting as running, and as a replica, until the worker sweep deletes it a day later.

**The control center.** `MonitoringController` renders a dark dashboard (`data-theme="dark"` on the `monitoring` layout, so only this area is dark), one page per operator audience, with charts from Chartkick on Chart.js (loaded from a CDN by the layout). Every page shares one filter row: a range (15 minutes, 1 hour or 6 hours), and a selection of job types and of workflows (timings pool over the selection; every option selected reads as none and redirects to the clean URL). The Infrastructure page ignores the workflow selection. The selection rides the query string, so it carries across the tabs and survives the refresh: every 5 seconds, paused while a filter dropdown is open, or a plain `<meta http-equiv="refresh">` without JavaScript. Every time on the pages shows in the browser's time zone, the one the charts draw in. Links built from the query string pass through `page_path`, which keeps only the monitoring keys.

- **Workers** (`/monitoring/workers`, where `/monitoring` lands): status tiles; jobs per minute by outcome, p50/p95 total time and failure rate over time; a per-job-type table; recent runs, with a failed-only toggle, each unfolding the gRPC calls it made and linking to the run's page. Failure rate is failed ÷ (complete + failed + error); BPMN errors are counted separately.
- **Workflows** (`/monitoring/workflows`): each job type's share of jobs by workflow, p95 per BPMN element, and the slowest process instances by their jobs' total time against their workflow's median instance. Time an instance spends waiting between jobs never reaches a job hook; the page points to Camunda Operate for it.
- **Infrastructure** (`/monitoring/infrastructure`): network p50/p95 per rpc (leaving out the long-poll fetches, `activate_jobs` and `stream_activated_jobs`), retries and backoff, replicas per job type over time, errored calls by class, rpc, job type and worker class, worker stops that carried an error, and the worker incarnations, each linking to its page (lifecycle moments with gap-diffs, gauges, full error, and its own call log).
- **A run's page** lists every activation of its job key (a job handed back or timed out is offered again under the same key), then the newest activation's timing tiles, verbatim tag table and ordered call sequence, cross-linked to the workers that made each call.

The header shows the running workers and the recorders' write-queue depth across the workers that reported in the last minute.

## Asynchronous Settlement

The Sim workers (`complete_job_on_success false`) dispatch each job to a `Concurrent::Promises` future in `perform` and settle it from there. busybee's model of such a worker:

- **Executed at dispatch.** busybee counts the job executed when `perform` returns. It doesn't track, wait for, or hand back a job the worker dispatched to its own future.
- **Locked until its deadline after a stop.** A stopping worker hands back the jobs it hasn't run; a dispatched job isn't one, so the engine keeps it locked until its `job_timeout` (five minutes for the Sim workers) unless the worker returns it.
- **Hook durations cover the dispatch.** Job hooks bracket `perform`, so the durations `on_job_executed` reports measure the dispatch, not the work. The demo's resolution fold recovers the total from the resolution call (see Resolution folding above).
- **Every path is the worker's.** Success, failure and anything the future raises each need a `complete!` or `fail!` the worker makes itself.

`Sim::AsyncSettlement` covers the stop. Each dispatched job sits in a per-class registry until settled, and an `on_worker_stopping` hook returns what is left with `fail!("Worker shutting down", retries: job.retries)`: no retry spent, and the engine offers the job again after the fail backoff (`default_fail_job_backoff`, 10 seconds here). The rules:

- **One owner per job.** Settling and the handback each claim the registry entry first, and only the claimant calls the engine. A future that gets its semaphore after the handback stops there, with no call; one already past that point when the handback comes may still send its `update_timeout`, but never a completion.
- **A failed completion leaves the job to its deadline.** The completion claims the job before calling `complete!`, so if that call fails, nothing fails the job: the engine re-offers it once its deadline passes, with no retry spent.
- **A kill hands nothing back.** The hook skips a stop whose `reason` is `:kill`, as busybee's own handback does. A kill that follows a graceful stop keeps the graceful [stop reason](../../../docs/hooks.md#stop-reasons), and nothing a hook receives says the stop became immediate, so in that case the handback still runs.

## Stop and Resume

Four named volumes hold the demo's state: `sqlite-data` (the domain databases), `postgres-data` (the monitoring database), `zeebe-data` (the broker's log, mounted at `/usr/local/camunda/data`) and `elasticsearch-data`. With the engine's state and the app's kept together, `bin/demo stop` then `start` resumes every process instance against app state that still matches it. Losing one without the other strands work: process instances that vanish while SQLite remembers them hold their drivers forever, and every later delivery queues behind them. The Sim workers hand back their in-flight jobs as they stop (see Asynchronous Settlement), so resumed work doesn't wait out a job timeout.

`stop` runs `docker compose stop`, then `rm -f -v`, then `down`. The camunda image declares `/tmp` and `/usr/local/camunda/logs` as anonymous volumes; `rm -v` removes those with their containers, where a bare `down` would leave them behind on every stop. Named volumes are untouched by `rm -v`.

Compose names the volumes after the project directory, `spec/demo`, so every checkout on a machine (the main one and each worktree) uses the same `demo_*` volumes. Fixed container names and ports already allow only one demo stack at a time; the shared volumes make it one demo *state* as well. A branch's `start` resumes whatever the last stack left, against that branch's workflows and schema, and `clean` or `test` from any checkout destroys it.

## Test Hardpoints

### Smoke Test: `bin/demo test`

Self-contained smoke test that destroys any existing demo data (the machine's one demo state, whichever checkout it came from), starts a fresh stack at speed 30, runs orders through the pipeline, and tears down:

```bash
bin/demo test           # 25 orders (default)
bin/demo test 20        # 20 orders
```

This is the primary verification command for gem maintainers; run it before every pull request.

### Integration Test: `demo:run_orders[count]`

The underlying rake task used by `bin/demo test`. Useful when the stack is already running:

```bash
bin/rails demo:run_orders[50]          # Create 50 orders, verify all complete
bin/rails demo:run_orders[10]          # Quick smoke test
```

**What it verifies**:
- All orders reach "fulfilled" status within the timeout
- All shipments reach "delivered" status
- All drivers are released (no dangling assignments)
- Inventory was decremented (stock items have been consumed)

**Expected timing**: At speed 1, each order takes roughly 30–60 seconds to complete. At speed 50, orders complete in ~1–2 seconds. The task uses a polling timeout of `count * 300 / speed` seconds (clamped to a minimum of 30s).

**How outer busybee specs connect**: The busybee gem's Rails integration specs already load the demo app's environment (`spec/demo/config/environment.rb`), under its `railtie_fixture` env: dummy `config.x.busybee` values for the Railtie specs to assert, and an in-memory SQLite database for specs that need ActiveRecord. The demo's own busybee settings live in `config/application.rb`, shared by the running stack and the test env. The rake task can be invoked from busybee's spec suite:

```ruby
system("cd spec/demo && bin/rails demo:run_orders[100]") or fail "Demo orders did not complete"
```

This tests busybee end-to-end: process deployment, worker execution, variable passing, multi-instance fan-out, and conditional routing, all exercised through a realistic application rather than synthetic fixtures.

### Worker Unit Tests

Worker specs live in `spec/workers/` and use the busybee gem's testing helpers (`require "busybee/testing"`). They opt in to those helpers as a directory, through derived `:busybee` metadata in `rails_helper.rb`; `spec_helper.rb` does the same for `spec/bpmn/`, and the few other specs that use the helpers (the hook specs in `spec/config/`, `engine_call_spec.rb`, `recorder_spec.rb`) carry the `:busybee` tag themselves. Two patterns:

**Matcher pattern** (preferred for most workers): Uses `fail_job`, `complete_job`, and `throw_bpmn_error_on` matchers with `let`-based job setup. See `calculate_distance_worker_spec.rb`, `update_order_status_worker_spec.rb`, and `update_shipment_status_worker_spec.rb`.

```ruby
let(:job) { build_test_job(variables: variables, headers: headers) }

it "completes the job" do
  expect(described_class).to complete_job(job).with_vars(hash_including(distance: 5.0))
end
```

**Direct pattern** (for client interaction testing): builds the job on a `build_test_client`, runs it with `execute_worker`, and reads what reached the wire back off the client (e.g., `client.received(:publish_message)`). See `complete_driver_delivery_worker_spec.rb` for an example.

Worker specs (`spec/workers/`) run with `without_busybee_hooks: %i[job worker call]` metadata, set in `rails_helper.rb`, so the demo's monitoring hooks stay out of them and only the `perform` hooks (the domain transactions) fire.

## Creating Orders Programmatically

The web UI at `/orders/new` is the simplest way to create orders. For scripting or testing without the UI, you can create orders via curl. The form uses Rails CSRF protection, so you need a cookie jar:

```bash
# Get a session cookie and CSRF token
COOKIE_JAR=$(mktemp)
TOKEN=$(curl -s -c "$COOKIE_JAR" http://localhost:3000/orders/new \
  | grep 'name="authenticity_token"' \
  | grep -o 'value="[^"]*"' | head -1 \
  | sed 's/value="//;s/"//')

# POST the order
curl -s -X POST http://localhost:3000/orders \
  -b "$COOKIE_JAR" \
  -d "authenticity_token=${TOKEN}" \
  -d "order[customer_name]=Test+Customer" \
  -d "order[address_line_1]=123+Main+St" \
  -d "order[city]=Portland" \
  -d "order[state]=OR" \
  -d "order[zip]=97201" \
  -d "order[lat]=2.5" \
  -d "order[lon]=-3.0" \
  -d "items[wireless-mouse][qty]=1" \
  -d "items[usb-c-hub][qty]=1" \
  -d "items[laptop-stand][qty]=1" \
  -L  # follow redirect to order show page

rm -f "$COOKIE_JAR"
```

Item types are from the 15-item catalog defined in `config/initializers/demo.rb`. Coordinates should be in the range `[-9.0, 9.0]` to land near the warehouses.

For bulk order creation in a running Docker stack, prefer the `demo:run_orders` rake task (see Test Hardpoints above); it bypasses the web layer and creates orders directly via ActiveRecord.

## Known Limitations

- **Single-threaded per worker type** (MRI Ruby). The Sim workers work around this with `Concurrent::Promises` futures, but other workers process one job at a time. This is fine for the demo's throughput but wouldn't scale for production.
- **SQLite as single-node store for the domains**. WAL allows concurrent reads but serializes writes *per file*. Splitting into one database per domain removes cross-domain contention, and the monitoring sink writes to its own Postgres database; within a single domain, writes still serialize, so that domain's own write rate is its ceiling at very high speeds.
- **Monitoring telemetry is best-effort**. Each worker process has one recorder writer; a burst faster than it can land queues up, and job and call rows still queued when the process exits are dropped. Worker lifecycle rows are not dropped because of a telemetry backlog; a lifecycle write that itself fails is still logged and dropped, and `flush_lifecycle` gives up after its timeout.
- **Fixed fleet size**. The driver fleet is seeded at startup and doesn't scale dynamically. The checkout/wait queue handles burst load gracefully, but under sustained overload, orders queue up rather than triggering new driver creation.
- **No BPMN call activities for process chaining**. The `prepare_order` → `ship_order` → `deliver_shipment` chain uses ActiveRecord callbacks instead. This is pragmatic (call activities require parent process awareness of child details) but means the chain isn't visible in a single BPMN diagram.
- **Inventory is guaranteed**. `GuaranteedRestock` ensures every order can be fulfilled. This makes the demo reliable but removes the "out of stock" scenario that a real system would need to handle.
- **Logistics runs more workers than its connection pool**. The logistics process runs 6 workers against a pool of 5 (`database.yml`), so busybee logs a pool-size warning at boot and, under load, a worker can briefly wait on a connection. Harmless at the demo's throughput; the fix is to size the pool to at least the worker count (e.g. via `RAILS_MAX_THREADS`).
