# Operating Busybee

This page is for whoever runs the `busybee` command in production, under Kubernetes or any other orchestrator, and has to answer for it when something goes wrong. It covers what the process logs, what its exit status means, how long it takes to stop, what to probe, and where to look when a worker goes quiet. For how to define and configure workers, see [Workers](workers.md).

The log lines on this page come from real runs, with only file paths and host names changed.

## Table of Contents

- [What Busybee Logs](#what-busybee-logs)
- [Booting](#booting)
- [Exit Status](#exit-status)
- [Shutting Down](#shutting-down)
  - [Signals](#signals)
  - [Make Sure the Signal Reaches Busybee](#make-sure-the-signal-reaches-busybee)
  - [What a Stop Waits For](#what-a-stop-waits-for)
  - [Sizing the Grace Period](#sizing-the-grace-period)
  - [A Forced Stop](#a-forced-stop)
- [When the Gateway Goes Away](#when-the-gateway-goes-away)
- [Health Checks](#health-checks)
- [When a Worker Goes Quiet](#when-a-worker-goes-quiet)
- [One Worker Down, Whole Container Down](#one-worker-down-whole-container-down)
- [Retries, Incidents and Poison Pills](#retries-incidents-and-poison-pills)
- [Correlating Instances with Your Records](#correlating-instances-with-your-records)

## What Busybee Logs

The `busybee` command logs to stdout from its first line, at `info`, until your app's logger takes over (see [Configuration: `logger`](configuration.md#logger)). Every line starts with `[busybee]` and leads with what happened. Each worker logs its start and its stop, with the stop's [reason](hooks.md#stop-reasons), and each job logs how it ended: completed, failed, threw a BPMN error, or handed back unworked during a shutdown. A worker stopped by SIGTERM while it held jobs it hadn't started:

```
I, [2026-10-22T09:16:14.660520 #21385]  INFO -- : [busybee] Started SlowOrderWorker (hybrid, job type process-order)
I, [2026-10-22T09:16:17.703176 #21385]  INFO -- : [busybee] Completed process-order job #2251799813685340
I, [2026-10-22T09:16:19.133773 #21385]  INFO -- : [busybee] Stopping SlowOrderWorker (sigterm)
I, [2026-10-22T09:16:20.724763 #21385]  INFO -- : [busybee] Completed process-order job #2251799813685346
I, [2026-10-22T09:16:20.733606 #21385]  INFO -- : [busybee] Handed back process-order job #2251799813685352, SlowOrderWorker shutting down (sigterm)
I, [2026-10-22T09:16:20.740479 #21385]  INFO -- : [busybee] Handed back process-order job #2251799813685358, SlowOrderWorker shutting down (sigterm)
I, [2026-10-22T09:16:20.747377 #21385]  INFO -- : [busybee] Handed back process-order job #2251799813685364, SlowOrderWorker shutting down (sigterm)
I, [2026-10-22T09:16:20.747721 #21385]  INFO -- : [busybee] Stopped SlowOrderWorker (sigterm)
```

Each job's activation is logged too, at `debug`. The per-job lines share `info` with each worker's `Started`, `Stopping` and `Stopped` lines, so setting your logger's level to `warn` quiets both. To keep the worker lines and drop the per-job ones, log JSON and filter out `info` and `debug` lines carrying a `job_key`, which only lines about a job have.

With `--log-format json`, busybee renders each line as one JSON object carrying the fields of the job or worker it concerns, so you can filter on `job_key`, `job_type` or `worker_class` instead of parsing messages:

```json
{"retries":2,"deadline":"2026-10-22T15:16:55.450Z","job_type":"job-type-a","bpmn_process_id":"multi-job-process","element_id":"ServiceTask_A","job_key":2251799813685331,"process_instance_key":2251799813685321,"source":"poll","worker_class":"BoomWorker","buffered":false,"status":"failed","error_class":"ArgumentError","error_message":"bad order payload","activated_at":"2026-10-22T15:15:55.466Z","execution_started_at":"2026-10-22T15:15:55.466Z","perform_started_at":"2026-10-22T15:15:55.466Z","perform_finished_at":"2026-10-22T15:15:55.466Z","resolved_at":"2026-10-22T15:15:55.476Z","error_location":"/app/app/workers/boom_worker.rb:12:in `perform'","message":"[busybee] Failed job-type-a job #2251799813685331, 2 retries left (ArgumentError: bad order payload)","level":"info","time":"2026-10-22T15:15:55.477Z"}
```

Busybee hands that object to your logger as the message, so whether the line arrives as bare JSON depends on your logger's formatter. The `busybee` command's own stdout logger writes it bare, and so does an `ActiveSupport::Logger` left with its default formatter. A `::Logger::Formatter`, which Ruby's `Logger` uses by default and Rails 7's production template configures, puts its timestamp and severity in front:

```
I, [2026-12-18T15:10:11.268199 #56503]  INFO -- : {"message":"[busybee] Started ExampleWorker","level":"info","time":"2026-12-18T22:10:11.268Z"}
```

For bare lines in a Rails app whose logger formats this way, give busybee a logger of its own:

```ruby
# config/environments/production.rb
config.x.busybee.logger = ActiveSupport::Logger.new($stdout)
```

**When the process exits on an error, the error goes to stderr.** The log lines name the stop's reason, and Ruby prints the error with its backtrace on stderr. Collect both streams:

```
I, [2026-10-22T09:18:54.565562 #21845]  INFO -- : [busybee] Stopping OkWorker (gateway_error)
I, [2026-10-22T09:18:54.565677 #21845]  INFO -- : [busybee] Stopped OkWorker (gateway_error)
```

```
/usr/local/bundle/gems/busybee-0.4.0/lib/busybee/grpc/error.rb:27:in `wrap': GRPC call failed (failed to connect to all addresses; last error: UNKNOWN: ipv4:127.0.0.1:26599: Failed to connect to remote host: Connection refused) (Busybee::GRPC::Error)
```

## Booting

In a bundle that includes Rails, the command loads your app from `./config/environment.rb` before it starts any worker. Three outcomes:

- **No Rails in the bundle, or `BUSYBEE_SKIP_RAILS=1`:** Rails is skipped, silently.
- **Rails in the bundle, but no `config/environment.rb` where the command runs:** it says so and carries on without Rails. If you expected your app to load, check the working directory:

  ```
  I, [2026-10-23T09:09:29.264094 #92086]  INFO -- : [busybee] Continuing without Rails, no config/environment.rb in /app
  ```

- **Your app fails to boot:** the command logs why, Ruby prints the error and its backtrace on stderr, and the process exits with status 1, so a broken deploy shows up as a failed container:

  ```
  E, [2026-10-23T09:09:30.274450 #92096] ERROR -- : [busybee] Failed to load Rails environment in /app; set BUSYBEE_SKIP_RAILS=1 if this is not a Rails app (KeyError: key not found: "DATABASE_URL")
  ```

  Once Rails has set up your app's logger, this line goes there instead of stdout. The stderr report arrives either way.

The flags `--cluster-address`, `--worker-name` and `--log-format`, and the top-level `shutdown_wait_timeout` in a YAML config, count only where your app sets nothing. A value your app configures for the same setting wins. Busybee logs when a flag gives way to a value set before the command ran, to `config.x.busybee`, or to the address of a `Busybee.credentials` object your app assigns. Any other setting an initializer's `Busybee.configure` makes replaces the flag without a line:

```
I, [2026-10-24T11:09:47.096669 #85255]  INFO -- : [busybee] Overriding --worker-name "staging-worker" with config.x.busybee.worker_name "orders-worker"
I, [2026-10-24T11:09:47.097172 #85255]  INFO -- : [busybee] Overriding --cluster-address "zeebe-staging:26500" with config.x.busybee.cluster_address "zeebe-gateway:26500"
```

[Configuration Precedence](configuration.md#configuration-precedence) has the full order.

A worker that can't reach the gateway when it starts stops with reason `gateway_error`, and the process exits with status 1. Your restart policy retries it.

## Exit Status

| Status | When |
|--------|------|
| `0` | A graceful stop on `INT`, `TERM` or `QUIT`, or a worker whose job stream the engine closed cleanly (reason `gateway_closed`) |
| `1` | A worker stopped on an error: the gateway failed (`gateway_error`), the worker declared itself unhealthy (`unhealthy`), or anything else (`crash`). The error and its backtrace are on stderr |
| `1` | A graceful stop was under way when `perform` raised an error other than a `StandardError` or a `Shutdown`, such as a `NotImplementedError`. The reason stays the signal's, and the error and its backtrace are on stderr |
| The status `perform` gave `exit` | `perform` called `exit` (`exit` alone gives `0`). The reason is `crash`, nothing goes to stderr, and the job comes back once its `job_timeout` lapses |
| `1` | A second termination signal forced the exit (see [A Forced Stop](#a-forced-stop)) |
| `0` or `1` | A stop outlived [`shutdown_wait_timeout`](#what-a-stop-waits-for) and busybee ended it: the status its reason gives in the rows above, after an `Abandoning` line |
| `1` | A line beginning `Exiting process immediately` was logged: an error the process can't recover from, such as `NoMemoryError`, struck a thread that couldn't raise it |
| `1` | The command couldn't start: your app failed to boot, a worker class couldn't be found, or the flags or YAML were invalid |
| `137` | The orchestrator's SIGKILL ended the process (see [Sizing the Grace Period](#sizing-the-grace-period)) |

A clean stream close exits with status 0, so use a restart policy that restarts the process however it exits. Kubernetes' default, `Always`, does; a policy that restarts only on failure leaves that worker down.

Except after a signal busybee doesn't handle (see [Signals](#signals)), the reason in the `Stopping` and `Stopped` lines is the same one [`on_worker_shutdown`](hooks.md#stop-reasons) receives, so an alert built on either agrees with the other.

## Shutting Down

### Signals

`INT`, `TERM` and `QUIT` each begin a graceful stop: the worker stops taking jobs, lets the `perform` in progress finish, hands back every job it received but hadn't started, and exits. Any second one of them forces the exit. [Workers: Signal Handling](workers.md#signal-handling) describes both.

Busybee handles no other signal: one that ends the process skips the graceful stop, and the jobs it held come back to the engine once their [`job_timeout`](workers.md#job_timeout) lapses.

### Make Sure the Signal Reaches Busybee

Kubernetes and Docker send SIGTERM to the container's main process. Start busybee with the exec form of your command, so that process is busybee itself:

```dockerfile
CMD ["bundle", "exec", "busybee", "--config", "config/busybee.yml"]
```

`bundle exec` replaces itself with the command it runs, so busybee receives the signal directly. A wrapper script should `exec` busybee for the same reason. With the shell form (`CMD bundle exec busybee ...`), a shell may be the main process instead, and if it doesn't pass the signal on, the grace period ends in SIGKILL with no graceful stop at all.

### What a Stop Waits For

A graceful stop waits for:

- **The `perform` in progress**, however long it takes. In a multi-worker process, another worker whose stop overruns its deadline can [cut it short](#with-several-workers-in-one-process).
- **A polling worker's open request for jobs**, up to its `request_timeout` (60 seconds by default). A polling worker asks the gateway for jobs and waits for an answer, and a stop doesn't cut that wait short.
- **Your [teardown hooks](hooks.md#worker-hooks)** (`on_worker_stop_requested`, `on_worker_stopping`, `on_worker_shutdown`), and **a streaming or hybrid worker's job stream reader**, which it waits for before handing back the jobs in its buffer. See [Keep Hook Bodies Fast](hooks.md#keep-hook-bodies-fast).
- **Handing back each job not yet started**, one call to the engine per job. These calls have no deadline of their own, so a gateway slow to answer lengthens the stop. A handed-back job reaches the next worker once [`fail_job_backoff`](workers.md#fail_job_backoff) has passed (5 seconds by default).

#### What Counts Toward shutdown_wait_timeout

Once the `perform` in progress, or a polling worker's open request, has finished, the rest of the stop gets one [`shutdown_wait_timeout`](configuration.md#shutdown_wait_timeout) (20 seconds by default). These count toward it:

- Your teardown hooks
- The wait for the job stream reader
- Your hooks on a handback: `on_job_not_executed`, any call hooks on the handback's call, and `on_job_activated` for each remaining job of a batch fetched by polling

Busybee's own work handing jobs back, its calls to the engine included, doesn't.

At the deadline, a worker still waiting for its stream reader, or for an `on_worker_stop_requested` running on another thread, carries on with its stop without them.

#### When a Stop Runs Past the Deadline

The `busybee` command ends a stop still running once `shutdown_wait_timeout` has passed, because a hook never returns, say. It logs which worker it gave up on, and where:

```
W, [2026-12-02T09:20:51.104412 #22170]  WARN -- : [busybee] Abandoning ShipOrderWorker's stop (sigterm) after 20512 ms, still in on_worker_shutdown
```

It then exits with the status the stop's reason gives (see [Exit Status](#exit-status)), running your `at_exit` handlers. If one of your hooks catches that exit and is still running 5 seconds later, the process ends without them. A stop that busybee ends this way may skip the rest of your teardown hooks and its `Stopped` line.

#### With Several Workers in One Process

In a [multi-worker process](workers.md#multiple-workers-in-one-process):

- **Every worker stops taking jobs as soon as any worker's stop begins**, so each is left with only the `perform` it has in progress.
- **Each worker's `on_worker_stop_requested` runs in turn**, unless that worker is ready to stop first and fires its own, so a slow one delays no other worker's stop.
- **A worker whose own stop is still running past its deadline ends the process**, even while another worker is in the middle of a `perform`: that `perform` is cut short, and its job comes back once its `job_timeout` lapses. [Sizing](#sizing-the-grace-period) `shutdown_wait_timeout` to your code keeps that from happening.

### Sizing the Grace Period

Two settings work together:

- **Set `shutdown_wait_timeout`** to cover your longest `perform` plus your slowest worker's teardown hooks. Then a stop never has to cut a `perform` short, even in a multi-worker process where one worker's stop runs past its deadline while another is still working.
- **Set your orchestrator's grace period** (`terminationGracePeriodSeconds` in Kubernetes, 30 seconds unless you set it) to cover your longest `perform`, plus `shutdown_wait_timeout`, plus a few seconds for handbacks, more with a deep buffer.

**On a streaming or hybrid worker, keep the job buffer small** ([`buffer_throttle`](workers.md#buffer-throttle) limits how fast it grows): every buffered job is handed back one at a time, and your hooks' time on each counts toward `shutdown_wait_timeout`.

**On a polling worker, allow for the open request too.** At the default `request_timeout`, a polling worker can take up to 60 seconds to stop, and its open request comes before the teardown's `shutdown_wait_timeout`. Keep the two together inside your grace period, or use hybrid mode, the default, which doesn't wait on an open request when it stops:

```yaml
# config/busybee.yml
worker_mode: polling
request_timeout: 10000        # 10 seconds for the open request,
shutdown_wait_timeout: 10000  # 10 for teardown hooks, inside a 30-second grace period
workers:
  - ShipOrderWorker
```

**No job is lost** if the orchestrator's SIGKILL arrives first, or if a stop does cut a `perform` short. Every job the worker still held comes back to the engine once its `job_timeout` lapses, and a polling or hybrid worker picks it up. What you pay is latency, and the job runs again from the start, so keep `perform` [safe to repeat](workers.md#automatic-failure-error-handling).

**Two hangs have no deadline of busybee's own.** A call to the gateway that never returns while a worker is handing jobs back, and a [`logger`](configuration.md#logger) that blocks as busybee writes to it then, each hold the stop until the process is killed: after a signal, by your orchestrator.

### A Forced Stop

A second termination signal forces the exit: the process exits with status 1 within 5 seconds, hands nothing back, and may skip your teardown hooks. Every job it held comes back once its `job_timeout` lapses. A streaming or hybrid worker holding jobs in its buffer logs how many it discards:

```
I, [2026-10-22T09:20:49.959278 #22170]  INFO -- : [busybee] Stopping SlowOrderWorker (sigterm)
W, [2026-10-22T09:20:50.269982 #22170]  WARN -- : [busybee] Discarding 2 buffered job(s) on kill! of SlowOrderWorker
```

A worker forced to stop partway through jobs it fetched by polling logs that it discards the ones it hadn't started, without a count:

```
W, [2026-10-22T09:20:50.270114 #22170]  WARN -- : [busybee] Discarding any unstarted jobs from the last fetch on kill! of ShipOrderWorker
```

## When the Gateway Goes Away

At startup, a gateway busybee can't reach stops the worker with `gateway_error`, and the process exits with status 1.

While running, a worker that loses the gateway stops the same way, and your orchestrator's restart is the reconnect. **A gateway restart restarts your workers:**

```
I, [2026-10-23T09:12:35.364819 #92723]  INFO -- : [busybee] Started OkWorker (hybrid, job type process-order)
I, [2026-10-23T09:12:49.189621 #92723]  INFO -- : [busybee] Stopping OkWorker (gateway_error)
I, [2026-10-23T09:12:49.190382 #92723]  INFO -- : [busybee] Stopped OkWorker (gateway_error)
```

```
/usr/local/bundle/gems/busybee-0.4.0/lib/busybee/grpc/error.rb:27:in `wrap': Job stream failed (Stream removed (Socket closed (GOAWAY received; Error code: 0; Debug Text: app_requested))) (Busybee::GRPC::Error)
```

A gateway under load answers with `RESOURCE_EXHAUSTED` instead. A polling or hybrid worker backs off for [`backpressure_delay`](workers.md#backpressure) and asks again, without stopping; a hybrid worker works its stream's jobs meanwhile. The statuses that mean "back off" are [`backpressure_statuses`](configuration.md#backpressure_statuses), and only polls consult it: a poll failing with any other status stops the worker as `gateway_error`. A job stream doesn't consult it: a streaming or hybrid worker whose stream fails stops, whatever the status.

## Health Checks

**Liveness:** the process exits on anything fatal it detects, so your restart policy does the rest. Two failures it can't see: a process that hangs on its way out, which [Hooks and Threads](hooks.md#the-failure-mode) describes, and a `perform` that never returns (below).

**Don't probe the gateway for liveness.** A probe that fails whenever the gateway is unreachable restarts every worker at once on the first gateway hiccup, and a worker that loses the gateway already stops by itself.

**Not available yet:** busybee has no readiness signal, and nothing detects a `perform` that never returns. That job goes back to the engine once its `job_timeout` lapses, but the worker stays busy with it, since a worker runs its jobs one at a time. A streaming or hybrid worker meanwhile keeps taking jobs into its buffer, and each waits there until its own `job_timeout` lapses and the engine hands it out again, sometimes back to this same worker. With one replica, that job type stalls; with several, this one keeps taking a share of the jobs and finishing none of them.

## When a Worker Goes Quiet

| What you see | What to check |
|--------------|---------------|
| `Started`, then nothing, on a streaming worker | A job stream delivers only new jobs: never those already waiting when it opened, nor, on Camunda 8.8.15 and later, those whose `job_timeout` lapsed. Use hybrid mode, the default, which also polls for them. See [Workers: Streaming](workers.md#streaming) |
| `Started`, then nothing, on any worker | The `Started` line names the job type the worker asks for: compare it with the task type in your BPMN |
| A worker using a gateway address, worker name or log format other than its flags gave | Your app's configuration wins over the flags. Look for an `Overriding` line as the process boots, or, since an initializer's `Busybee.configure` replaces a flag without one unless it assigns `Busybee.credentials`, for that setting in your initializers (see [Booting](#booting)) |
| Nothing for about a minute after a crash or a forced stop | The jobs the old process held are still locked to it. They come back once their `job_timeout` lapses |
| Jobs whose last line is their `Activated` line | The oldest of them is the one whose `perform` hasn't returned. On a streaming or hybrid worker, the rest may be waiting in the buffer behind it. `Activated` lines are logged at `debug`, so lower your [logger's](configuration.md#logger) level to see them |
| `Starting <type> job #<key> <N> ms past its <M> ms job_timeout` | The job waited longer than its `job_timeout` before it started, behind the rest of its polled batch or in a streaming or hybrid worker's buffer, so the engine may already have handed it to another worker as well. It still runs. The worker is falling behind its jobs: add replicas, lower `max_jobs`, or make `perform` faster or `job_timeout` longer (see [Workers: `job_timeout`](workers.md#job_timeout)) |
| Jobs piling up in the engine while a streaming worker idles | A stream that can't take jobs as fast as they arrive misses new ones: a streaming worker's with `buffer: false` or a `buffer_throttle`, or any job stream at the onset of a burst. The engine keeps those jobs for a worker that polls, which a hybrid worker's checks do and a streaming worker never does. See [Workers: Buffer Throttle](workers.md#buffer-throttle) |
| `Found <n> <type> jobs over <k> polls with none from <Worker>'s job stream` | A hybrid worker's polls keep finding jobs its stream didn't bring. Its stream may be disconnected, or jobs are timing out or being yielded under load. In a fleet, the engine hands each new job to one worker's stream, so siblings taking every new job can look the same. The line repeats as the count doubles (2, 4, 8 polls); a job arriving on the stream starts the count over |
| Jobs waiting in the engine, and a polling or hybrid worker logging nothing | It may be backing off from `RESOURCE_EXHAUSTED`, which isn't logged. `backpressure_count`, on the worker status your [hooks](hooks.md#reading-workerstatus) receive, counts each backoff |

## One Worker Down, Whole Container Down

When several workers run in one process, the process has one health. If any worker stops, for any reason, the rest stop with it and the process exits, so your orchestrator replaces the container instead of leaving one job type unworked while the container looks healthy:

```
I, [2026-10-23T09:11:18.434365 #92579]  INFO -- : [busybee] Stopping UnhealthyWorker (unhealthy)
I, [2026-10-23T09:11:18.444358 #92579]  INFO -- : [busybee] Handed back job-type-a job #2251799813685323, UnhealthyWorker shutting down (unhealthy)
I, [2026-10-23T09:11:18.444740 #92579]  INFO -- : [busybee] Stopped UnhealthyWorker (unhealthy)
E, [2026-10-23T09:11:18.444831 #92579] ERROR -- : [busybee] Stopping all workers after UnhealthyWorker failed (Busybee::Worker::Shutdown: Shutting down worker orders-worker-7d9f8 due to ConnectionLost in UnhealthyWorker: "database went away")
I, [2026-10-23T09:11:18.444925 #92579]  INFO -- : [busybee] Stopping OkWorker (unhealthy)
I, [2026-10-23T09:11:18.445387 #92579]  INFO -- : [busybee] Stopped OkWorker (unhealthy)
```

A worker the stop reaches before it has started, as when another worker fails right at boot, logs one line instead of the usual pair, and fires none of its worker hooks:

```
I, [2026-10-23T09:11:18.445412 #92579]  INFO -- : [busybee] Stopped OkWorker before it started (unhealthy)
```

[Workers: When One Worker Fails](workers.md#when-one-worker-fails) covers how hard each kind of failure stops the others.

## Retries, Incidents and Poison Pills

**A job's retries are spent only by failures the engine hears about.** Each failure busybee reports, whether `perform` raised or your code called `fail!`, spends one retry, unless your `fail!` passes `retries:` itself, and the line says how many are left. When none are left, the engine raises an incident, which you see in Operate.

**A failure the engine never hears about spends nothing.** When the report itself can't reach the engine, or the process dies mid-job, the job comes back once its `job_timeout` lapses, with its retries untouched. So a network outage across many jobs leaves their retries intact, while isolated hiccups spend them one at a time.

**A job handed back during a graceful stop keeps its retries**: it was never attempted. One with none left goes back with one, so a handback never results in an incident. The job whose error matched [`shutdown_on`](workers.md#shutdown-handling) is the exception: it is reported as failed first, and spends a retry.

**A poison pill crash-loops without an incident.** An error other than a `StandardError` or a `Shutdown` raised by `perform`, such as a `NotImplementedError`, a `LoadError` or a `SystemStackError`, is never reported as the job's failure. The worker stops with reason `crash`, the process exits with status 1, and the job comes back once its `job_timeout` lapses, retries untouched:

```
I, [2026-10-23T09:15:55.064363 #93346]  INFO -- : [busybee] Started InvoiceWorker (hybrid, job type job-type-a)
I, [2026-10-23T09:15:55.115819 #93346]  INFO -- : [busybee] Stopping InvoiceWorker (crash)
I, [2026-10-23T09:15:55.116084 #93346]  INFO -- : [busybee] Stopped InvoiceWorker (crash)
```

```
/app/app/workers/invoice_worker.rb:42:in `generate_invoice': invoices for this region (NotImplementedError)
```

If the error happens every time, every worker that takes the job crashes the same way, and the engine never raises an incident. The signs are restarts at roughly `job_timeout` intervals with the same backtrace on stderr each time. Until you can deploy the fix, rescue the error in `perform` and report it, so the job spends its retries and ends in an incident like any other failure:

```ruby
def perform
  generate_invoice
rescue NotImplementedError => e
  fail!(e)
end
```

```
I, [2026-10-23T09:16:11.559061 #93441]  INFO -- : [busybee] Failed job-type-a job #2251799813685355, 2 retries left (NotImplementedError: invoices for this region)
```

Only a `rescue` in `perform` itself contains such an error. An `around_perform` middleware that rescues it and calls `fail!` does report the failure, but the error keeps propagating, and the process still exits.

## Correlating Instances with Your Records

When a support ticket names an order and you need the process instance that handled it, it helps if the instance carries an id you already know. Give it a [business ID](client.md#business-ids), such as the order number, as you start it (Camunda 8.9+):

```ruby
client.start_instance("order-fulfillment", vars: { order_id: order.id }, business_id: order.number)
```

[Business IDs](client.md#business-ids) covers the other ways to assign one, on Camunda 8.10 and later, and what older gateways do with them.

On an older cluster, or to stamp an id of your own on every instance your app starts without touching any call site, a call hook can add it to each start request as a variable: see [Hooks: Changing the Request Before It's Sent](hooks.md#changing-the-request-before-its-sent).
