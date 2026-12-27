# Workers

In a distributed system, each application might need to participate in dozens of business processes that span the whole organization. Orchestration lets you meet that need by allowing each app to expose just a handful of domain-specific actions, and then reusing and composing those actions into different workflows which describe those business processes. Busybee's **Worker** abstraction lets you define those actions as simple Ruby classes, and handles everything else for you: connecting your class to the workflow engine, requesting work, reporting results, and managing the process lifecycle.

If you've used Sidekiq (or similar frameworks) to build background jobs, this pattern should feel very familiar. You define a class, implement a `perform` method, and let the framework handle the infrastructure. The key conceptual differences are:
- Background jobs in Sidekiq are always running in the same application that invokes them and defines them, while [Workers](https://docs.camunda.io/docs/components/concepts/job-workers/) in an orchestrated system are still running in the application that defines them, but they are always being invoked externally, by an instance of one of those business processes that is running in the central workflow engine.
- Background jobs work by side effects only (that is, the return value of `perform` in a Sidekiq job does not matter), but in a Worker both side effects and return values matter. The return values become part of the context of the running business process instance. This allows other downstream workers to consume those values, and also allows the workflow to make flow control decisions based on them.

A few habits from writing Sidekiq jobs lead you astray here:
- **Settings aren't inherited.** A worker subclass doesn't inherit its parent's DSL settings; share them through a module ([DSL Quick Reference](#dsl-quick-reference)).
- **An error outside `StandardError` stops the worker.** When `perform` raises an error other than a `StandardError` or a `Busybee::Worker::Shutdown`, such as a `NotImplementedError` or a `LoadError`, the worker process stops, and the job comes back once its `job_timeout` lapses, without spending a retry ([Retries, Incidents and Poison Pills](operating.md#retries-incidents-and-poison-pills)).
- **Not yielding doesn't skip a job.** A busybee job belongs to a process instance that's waiting for it to resolve, so there's no doing nothing: an around-hook that returns without calling `perform.call` gets a warning, and the job runs anyway. To skip the work, resolve the job instead, with the outputs the worker requires: return early from `perform`, or `complete!` it from a `before_perform` hook ([Short-Circuiting a Job](hooks.md#short-circuiting-a-job)).

Busybee is built around a workflow engine named [Zeebe](https://docs.camunda.io/docs/components/zeebe/zeebe-overview/), which is available in either self-hosted form or as a hosted/SaaS product from [Camunda](https://camunda.com/). The workflow definition format used by Zeebe and Camunda, and therefore what Busybee supports, is called [BPMN](https://docs.camunda.io/docs/components/modeler/bpmn/bpmn-primer/).

> For a working example of workers in a multi-domain system, see the [Dropship Co. demo app](../spec/demo/README.md), which uses busybee workers to orchestrate order fulfillment across isolated warehousing, logistics, and delivery domains.

## Table of Contents

- [Defining Workers](#defining-workers)
  - [Your First Worker](#your-first-worker)
  - [The Job Lifecycle](#the-job-lifecycle)
  - [Declaring Inputs](#declaring-inputs)
  - [Declaring Outputs](#declaring-outputs)
  - [Input/Output Types](#inputoutput-types)
  - [Advanced DSL Options](#advanced-dsl-options)
- [Running Workers](#running-workers)
  - [CLI Quick Start](#cli-quick-start)
  - [CLI Reference](#cli-reference)
  - [Rails Integration](#rails-integration)
  - [Running Without Rails](#running-without-rails)
  - [Signal Handling](#signal-handling)
  - [Worker Modes](#worker-modes)
  - [Multiple Workers in One Process](#multiple-workers-in-one-process)
  - [Multi-Tenant Clusters](#multi-tenant-clusters)
  - [YAML Configuration](#yaml-configuration)
  - [Configuration Precedence](#configuration-precedence)
- [Message Correlation](#message-correlation)
  - [The BPMN Side](#the-bpmn-side)
  - [Publishing From a Worker](#publishing-from-a-worker)
  - [When the Message Arrives First](#when-the-message-arrives-first)
  - [Retries and Duplicates](#retries-and-duplicates)
  - [Testing It](#testing-it)
- [Testing Workers](#testing-workers)
  - [Setup](#setup)
  - [Basic Worker Testing](#basic-worker-testing)
  - [Passing Your Own Jobs](#passing-your-own-jobs)
  - [Which Hooks Fire](#which-hooks-fire)
  - [Holding the Worker Open](#holding-the-worker-open)
  - [Worker Testing Matchers](#worker-testing-matchers)
  - [Testing Best Practices](#testing-best-practices)

---

## Defining Workers

### Your First Worker

A worker is a Ruby class that subclasses `Busybee::Worker` and implements `perform`. Each time the workflow engine has a job ready, Busybee creates a new instance of your worker class for that job and calls `perform`:

```ruby
class ProcessOrderWorker < Busybee::Worker
  job_type "process_order"

  variable :order_id, type: :uuid

  output :confirmation_number, type: :string

  def perform
    order = Order.find(order_id)
    confirmation = order.process!

    { confirmation_number: confirmation }
  end
end
```

A few things are happening here:

- **`job_type`** identifies which jobs this worker handles. When the workflow engine reaches a [service task](https://docs.camunda.io/docs/components/modeler/bpmn/service-tasks/) with this type, it creates a job and sends it to an available worker. If you omit `job_type`, it's derived from the class name: `ProcessOrderWorker` becomes `"process_order"`.
- **[`variable`](#declaring-inputs)** declares an input your worker expects. Busybee defines an accessor method so you can call `order_id` directly in `perform`.
- **[`output`](#declaring-outputs)** declares what your worker returns. When `perform` returns a Hash, those values flow back into the workflow as [process variables](https://docs.camunda.io/docs/components/concepts/variables/) so that downstream workers may have access to them among their inputs.
- **[`perform`](#the-job-lifecycle)** contains your business logic. A new worker instance is created for each job, so you can safely use instance variables and private helper methods. (Note that perform takes no arguments.)

### The Job Lifecycle

While a Worker object knows how to perform units of work, a Job object represents one individual unit of that work to be performed. When a running [process instance](https://docs.camunda.io/docs/components/concepts/processes/#process-instance-creation) (a single execution of a workflow) arrives at the point where work needs to be done (a "[service task](https://docs.camunda.io/docs/components/modeler/bpmn/service-tasks/)" in BPMN terms), a job is created in the workflow engine with all of the context needed to perform that work. The job is called "created" or "available" when the workflow engine prepares it, and called "activated" or "ready" when it has been picked up by a running worker. At that point, the workflow engine waits for the worker to call back and report one of three possible outcomes:
- **Completed** - This is the happy path. If the work was performed successfully, the job is marked complete and optional additional data variables are sent back to the process instance, which continues to the next step in the workflow.
- **Failed** - If the work could not be performed (if a ruby exception was raised), the job is marked as failed, and after a short backoff delay it will be retried (made available again for another worker to pick it up).
  - The [process definition](https://docs.camunda.io/docs/components/modeler/bpmn/service-tasks/#task-definition) (the BPMN document that describes the workflow) sets how many attempts a job gets, as its `retries`. Once they are all spent, the process instance stops at that task and an ["Incident"](https://docs.camunda.io/docs/components/concepts/incidents/) is raised in the workflow engine for an operator to review, while any parallel branches of the instance carry on. The number left on the current job can be read and updated as desired.
- **Errored** - If the work encountered an abnormal **business** condition (for example, insufficient funds) the job may do what is called _throwing a BPMN error._ This is different than a _Ruby error,_ which causes job failure and retry; BPMN errors should be used for flow control, when there's an anticipated business outcome that the workflow needs to handle by taking a different branch.

If none of those three things happen within a configurable window of time (the job timeout), the workflow engine assumes that the worker process must have crashed, and it will make the job available again for other workers to pick up. The deadline for the current job can also be read and updated as desired.

When a running busybee process receives a job, it uses your worker class to execute this lifecycle, with some additional checks and conveniences:

1. **Instantiation** - a new instance of your worker is created for that job.
2. **Input Validation** - all `required: true` inputs are checked. If any are missing, `MissingInput` is raised.
3. **Perform** - your `perform` method runs.
4. **On Success** - if `perform` returned successfully and `complete_job_on_success` is `true` (the default), then:
   - **Output Validation** - The Hash returned from `perform` is checked against your declared outputs as `perform` returns, inside any [`around_perform`](hooks.md) middleware. A missing `required: true` output raises `MissingOutput`, and an undeclared one raises `UndeclaredOutput`; either fails the job, as an error from `perform` would.
   - **Return Variables** - Busybee reports to the workflow engine that the job is complete, sending back any output values returned from `perform`.
5. **On Failure** - if `perform` raises a `StandardError`, then:
   - **Error Reporting** - Busybee reports to the workflow engine that the job failed, sending back the error class and message and the configured backoff delay.

This means that for most workers, you can just implement `perform`, return a Hash, and let Busybee handle the rest.

(For throwing a BPMN error, see the [Manual Lifecycle Control](#manual-lifecycle-control) section below.)

#### Automatic Completion

By default, Busybee completes the job when `perform` returns successfully. If `perform` returns a Hash, those key-value pairs become output variables:

```ruby
def perform
  order = Order.find(order_id)

  { status: order.status, processed_at: Time.now.iso8601 }
  # Job is completed automatically with these variables
end
```

If `perform` returns an empty Hash or anything other than a Hash (including nil), the job is completed with no output variables.

**Output Validation:** If one or more output variables were declared with `required: true` (the default) but those keys are not present in the returned Hash, a `MissingOutput` error will be raised.

#### Automatic Failure (Error Handling)

If `perform` raises a `StandardError`, Busybee reports the job as failed to the workflow engine, along with the error message. The job will then be retried after a configurable backoff delay, until it has used the attempts that `retries` allows it in the [BPMN process definition](https://docs.camunda.io/docs/components/modeler/bpmn/service-tasks/#task-definition) (not shown here):

```ruby
class ProcessPaymentWorker < Busybee::Worker
  variable :order_id, type: :uuid

  output :charged, type: :boolean

  fail_job_backoff 30_000  # wait 30 seconds before the workflow engine makes this job available again

  def perform
    order = Order.find(order_id)   # may raise ActiveRecord::RecordNotFound
    PaymentGateway.charge(order)   # may raise PaymentGateway::Timeout

    { charged: true }
  end
  # If either line raises, the job is failed and retried after 30s
end
```

**A task's `retries` counts attempts.** Each failure spends one, so `retries: 3` gives a job three attempts before the engine raises an incident, which is how clients across the BPMN ecosystem count, Camunda's Java and Node clients included. A job handed back unworked keeps its count. So `retries: 0` has no meaning of its own: busybee treats it as `retries: 1`, one attempt, and hands such a job back with one.

**Important:** Because failed jobs are retried by default, you should try to make your `perform` method [idempotent](https://en.wikipedia.org/wiki/Idempotence) whenever possible. If a particular worker cannot safely be retried, set retries to `1` in the BPMN definition. Even then, **Zeebe does not guarantee exactly-once execution.** If you need that guarantee, your worker must implement it.

#### Reporting Failures Your Own Way

Automatic failure is not something you switch off. Every `StandardError` that escapes `perform` is reported to the workflow engine.

What you can change is *what gets reported*. Rescue inside `perform` and resolve the job the way you want it resolved:

```ruby
class ProcessPaymentWorker < Busybee::Worker
  variable :order_id, type: :uuid

  output :charged, type: :boolean

  def perform
    order = Order.find(order_id)
    PaymentGateway.charge(order)

    { charged: true }
  rescue PaymentGateway::Timeout => e
    # An outage isn't this order's fault: come back without spending a retry
    fail!(e, retries: job.retries, backoff: 60_000)
  rescue PaymentGateway::CardDeclined => e
    # A business outcome the process model has a path for
    throw_bpmn_error!("CARD_DECLINED", e.message)
  end
end
```

Any other `StandardError` is still reported for you.

Three neighboring tools cover the cases a rescue in `perform` doesn't:

- **To take the whole worker process down on a class of errors** rather than failing job after job, use [`shutdown_on`](#shutdown-handling).
- **To adjust what reaches the engine across every worker**, redacting sensitive text out of error messages, say, reach for a [call hook](hooks.md#call-hooks) rather than repeating the same rescue in each worker.
- **To resolve a class of errors the same way across workers**, rescue them in `around_perform` middleware and resolve the job there ([Resolving After perform Raises](hooks.md#resolving-after-perform-raises)).

**An error outside `StandardError`, such as a `NotImplementedError`, stops the worker process.** Only a `rescue` in `perform` itself contains one: middleware can fail the job, but the error keeps propagating, and the process still exits ([Operating Busybee: Retries, Incidents and Poison Pills](operating.md#retries-incidents-and-poison-pills)).

#### Manual Lifecycle Control

For cases where automatic handling isn't sufficient, you can control the job lifecycle directly. The `complete!`, `fail!`, and `throw_bpmn_error!` methods are delegated from the worker to the job:

```ruby
class ProcessOrderWorker < Busybee::Worker
  variable :order_id

  output :confirmation

  def perform
    order = Order.find(order_id)

    case order.validate
    when :ok
      order.process!
      complete!(confirmation: order.confirmation_number)
    when :fraud_detected
      # this is a business-level error case -- the workflow will have a branch to handle this:
      throw_bpmn_error!(:fraud_detected, "Fraud detected for order #{order_id}")
    when :invalid_items
      # this is a technical failure -- if it cannot succeed on retry, the workflow needs to stop and alert the operator:
      fail!("Order contains invalid or unavailable items")
    end
  end
end
```

**`complete!(vars = {})`** completes the job with optional output variables. With `complete_job_on_success false`, these are what the engine receives and what the [output checks](#when-outputs-are-checked) run on: the value `perform` returns isn't the job's result.

**`fail!(error, retries: nil, backoff: nil)`** fails the job. Accepts a String or Exception. Optionally override the retry count or backoff delay.

**`throw_bpmn_error!(code, message = "")`** throws a [BPMN error](https://docs.camunda.io/docs/components/modeler/bpmn/error-events/) that can be caught by an [error boundary event](https://docs.camunda.io/docs/components/modeler/bpmn/error-events/#error-boundary-events) in the process definition. The error code can be a String, Symbol (converted to UPPERCASE), or Exception class (it will be converted from `MyApp::OrderNotFound` to the code string `MY_APP_ORDER_NOT_FOUND`). Use BPMN errors when the failure is an anticipated business outcome that the workflow should handle, rather than a technical failure that should be retried.

**`update_retries(count)`** and **`update_timeout(duration)`** modify the job's retry count or lock timeout without completing or failing it. `update_timeout` takes a duration as `job_timeout` does, and raises `ArgumentError` for `nil`, zero or a negative ([Client: update_job_timeout](client.md#update_job_timeout)). A long-running job can extend its deadline with `update_timeout`:

```ruby
def perform
  update_timeout(5.minutes)  # extend deadline before starting long operation
  # ... long operation ...
end
```

**`update_priority(priority)`** changes the job's priority (Camunda 8.10+), and `job.priority` reads it back. Priority orders what a poll fetches, highest first, in polling and hybrid workers alike, so a job that's failed and is polled again after an update competes with its new priority. A job stream delivers each job as it's created, whatever its priority. On a gateway older than 8.10 it raises `Busybee::GRPC::Error`, and `job.priority` reads `0`.

**`job.process_instance_business_id`** reads the process instance's [business ID](client.md#business-ids), and assigning to it stages one that rides along with the job's completion, manual or automatic (Camunda 8.10+). Stage it as `job.process_instance_business_id ||= …`: the `||=` stages only on a job that arrived without one. **Before you do, make sure you understand [the rules and the cases Camunda rejects](client.md#completing-with-a-business-id).** A completion Camunda rejects for its business ID leaves the job open, and it comes back to be rejected again:

```ruby
def perform
  order = Order.create!(sku: variables[:sku])
  job.process_instance_business_id ||= order.number
  { order_id: order.id }
end
```

Note that you can safely mix-and-match manual and automatic control, because both automatic completion and automatic failure check whether the job is still `ready?` before they attempt to complete or fail it. Therefore, this is a perfectly valid alternate approach to the above:

```ruby
class ProcessOrderWorker < Busybee::Worker
  variable :order_id

  output :confirmation

  def perform
    order = Order.find(order_id)

    case order.validate
    when :ok
      order.process!
      return { confirmation: order.confirmation_number } # will trigger auto-complete
    when :fraud_detected
      throw_bpmn_error!(:fraud_detected, "Fraud detected for order #{order_id}") # marks the job non-ready, so auto-complete is skipped
    when :invalid_items
      raise "Order contains invalid or unavailable items" # will trigger auto-fail
    end
  end
end
```

#### Shutdown Handling

Some exceptions represent conditions that a worker container can't recover from: a lost database connection, a broken Redis pool, a revoked API credential. When one of these occurs, it's better to shut down the worker process so that your container manager (e.g. kubernetes) can replace it with a fresh one.

Use `shutdown_on` to declare which exception classes should trigger a graceful shutdown:

```ruby
class ProcessOrderWorker < Busybee::Worker
  shutdown_on PG::ConnectionBad
  shutdown_on Redis::ConnectionError

  def perform
    # If this raises PG::ConnectionBad, the worker shuts down gracefully
    Order.find(order_id).process!
  end
end
```

An error matches when it, or any error down its `cause` chain, is one you listed. Libraries often raise their own error with the original as its `cause`, and the match still finds it: `shutdown_on PG::ConnectionBad` stops the worker whether ActiveRecord raises `ActiveRecord::ConnectionNotEstablished` while connecting or `ActiveRecord::ConnectionFailed` mid-query.

**When an error matches**, the worker process stops:

1. The job whose `perform` raised the error is reported as failed, spending a retry like any other failure.
2. The worker stops requesting new jobs.
3. It hands back the jobs it received but hadn't started, with their retry counts untouched (a job with none left gets one), so another worker picks them up.
4. The process exits.

[Worker lifecycle hooks](hooks.md#worker-hooks) observe the whole sequence, with the closing snapshot reporting [`reason: :unhealthy`](hooks.md#stop-reasons).

You can also configure shutdown errors globally for all workers in your application via [`Busybee.shutdown_on_errors`](configuration.md#shutdown_on_errors).

**Two kinds of class are refused.** `shutdown_on` raises `Busybee::InvalidWorkerDefinition` as your worker class loads, and `Busybee.shutdown_on_errors` raises `ArgumentError`, for:

- **A class outside `StandardError`**, such as `Interrupt`, `NoMemoryError` or `LoadError`: the per-job rescue that consults these lists catches only `StandardError`. Signals need no entry, since the CLI traps `INT`, `QUIT` and `TERM` and stops workers gracefully.
- **`Busybee::GRPC::Error` or a subclass of it**: busybee already stops a worker whose job fetching fails, with reason `:gateway_error`, and its own calls raise `Busybee::GRPC::Error` in routine cases, such as completing a job whose process instance was canceled (`NOT_FOUND`).

A gRPC status class you list, such as `GRPC::Unavailable`, matches errors from your own gRPC calls, never busybee's own gateway errors; [When the Gateway Goes Away](operating.md#when-the-gateway-goes-away) covers what a worker does when it loses the gateway.

The exception that carries the stop is `Busybee::Worker::Shutdown`, which busybee raises for a `shutdown_on` match and which you can raise yourself to declare the worker unhealthy. An ordinary `rescue` in your `perform`, around a client call say, doesn't stop it.

#### Direct Job Access

Several of the methods you've already seen (`complete!`, `fail!`, `throw_bpmn_error!`, `update_retries`, `update_timeout`, `update_priority`, `variables`, and `headers`) are actually delegated from the worker to an underlying `Busybee::Job` object. You can access this object directly via `self.job` in `perform`. The job carries metadata, raw data, and status information that isn't available at the worker level:

```ruby
def perform
  # Metadata (job-only)
  job.key                     # unique job identifier (Integer)
  job.type                    # job type from BPMN (String)
  job.process_instance_key    # workflow instance this job belongs to (Integer)
  job.bpmn_process_id         # BPMN process ID (String)
  job.retries                 # remaining retry attempts (Integer)
  job.priority                # job priority, highest polled first (Integer; Camunda 8.10+)
  job.deadline                # lock expiration time (frozen Time, UTC)

  # Business ID (job-only; Camunda 8.10+)
  job.process_instance_business_id         # the instance's business ID, or one staged (String or nil)
  job.process_instance_business_id ||= id  # stage one to send with the completion

  # Data (delegated, but declared inputs are preferred; see Declaring Inputs)
  job.variables               # all process variables, as a frozen hash with indifferent access
  job.headers                 # custom headers from BPMN definition, same format

  # Lifecycle (delegated; see Manual Lifecycle Control)
  job.complete!(vars = {})    # mark job complete, checking declared outputs as the worker's does
  job.fail!(error, retries: nil, backoff: nil)  # mark job failed
  job.throw_bpmn_error!(code, message = "")     # throw a BPMN error
  job.update_retries(count)   # change remaining retry count
  job.update_timeout(duration)  # extend or shorten the job lock deadline
  job.update_priority(priority) # change the job's priority (Camunda 8.10+)

  # Status predicates (job-only)
  job.ready?                  # true if not yet completed/failed/errored
  job.complete?               # true if completed
  job.failed?                 # true if failed
  job.error?                  # true if BPMN error was thrown
end
```

**`status` answers a different question than `result` and `error`:**

- **`result` and `error`** are worker-side records of what came out of executing the job, kept whether or not the engine has heard.
- **`status`** is the engine's ledger as reflected on this worker, and advances only after the relevant GRPC call (`complete_job`, `fail_job`, or `throw_bpmn_error`) succeeds.

In normal operation the two views agree, but a transient GRPC failure can make them diverge. Say the engine's response to an automatic completion is lost: `status` stays `:ready`, `result` holds the variables, and `error` is a `Busybee::GRPC::Error`, while the engine may well have completed the job. The worker doesn't observe engine state directly: a job that failed with no retries left reads `:failed` here, whether or not the engine raised an incident.

When cross-referencing Zeebe docs or Operate, read Busybee's `:ready` as the worker-side name for what Zeebe calls the **ACTIVATED** state.

Variables and headers support both hash-style and method-style access, including nested values:

```ruby
job.variables[:order_id]          # hash access with symbol key
job.variables["order_id"]         # hash access with string key
job.variables.order_id            # method access
job.variables.address.zip_code    # nested method access
```

Reaching past the worker doesn't change what `complete!` checks. The worker's `complete!` and `job.complete!` both check your declared outputs (required ones present, undeclared ones absent) whenever a worker is attached to the job: in `perform` and in the perform hooks around it. A job resolved before then, by an `on_job_activated` hook say, or a `Busybee::Job` used on its own, has no worker attached and so no outputs to check against. See [Strict Output Validation](#strict-output-validation).

Most of the time, you won't need to reach for `job` directly: input accessors give you named, validated methods for reading data, and the lifecycle delegations (`complete!`, `fail!`, etc.) read more naturally without the `job.` prefix. But the job object is there when you need metadata, status checks, or raw data access.

### Declaring Inputs

Inputs declare the data your worker needs from the running workflow instance. Each input becomes an accessor method on your worker, so you can use it directly in `perform` instead of digging through raw hashes.

Inputs come from two sources: **variables** and **headers**. [Variables](https://docs.camunda.io/docs/components/concepts/variables/) are data specific to a running workflow instance: an order ID, a customer email, a calculated total. [Headers](https://docs.camunda.io/docs/components/modeler/bpmn/service-tasks/#task-headers) are set in the BPMN process definition and are the same for every instance, so they are useful for configuration like which email template to send.

#### From Variables

```ruby
class ShipOrderWorker < Busybee::Worker
  variable :order_id, type: :uuid, description: "Order to ship"
  variable :shipping_method, default: "standard"

  output :tracking_number, type: :string

  def perform
    order = Order.find(order_id)
    order.ship!(method: shipping_method)  # "standard" if not in variables

    { tracking_number: order.tracking_number }
  end
end
```

#### From Headers

```ruby
class CalculateDistanceWorker < Busybee::Worker
  variable :from_lat, type: :decimal
  variable :from_lon, type: :decimal
  variable :to_lat,   type: :decimal
  variable :to_lon,   type: :decimal

  header :algorithm, type: :string, description: "Distance formula to use"

  output :distance, type: :decimal

  def perform
    dist = compute_distance(algorithm)

    { distance: dist.round(3) }
  end
end
```

Because the algorithm is a header, different BPMN tasks can reuse the same worker with different algorithms: one task might set the header to `"haversine"`, another to `"pythagorean"`.

#### From Either Source

Sometimes a value should come from a variable when available, but fall back to a header as a default (or vice versa). Pass an array of sources -- the first non-nil value wins:

```ruby
input :priority, source: [:variable, :header], type: :string
```

This is the general form. The `variable` and `header` DSL methods are shorthands:

```ruby
variable :template                             # same as `input :template, source: :variable`
header :template                               # same as `input :template, source: :header`
input :template, source: [:variable, :header]  # check variable first, then header
```

#### Input Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `source:` | Symbol or Array | (required for `input`) | `:variable`, `:header`, or `[:variable, :header]` |
| `required:` | Boolean | `true`\* | Raise `MissingInput` if absent. Cannot combine with `default:` |
| `type:` | Symbol | `nil` | Documentation hint. See [Input/Output Types](#inputoutput-types) |
| `description:` | String | `nil` | Human-readable description |
| `default:` | any | (none) | Default value when input is missing. Makes the input not required |
| `accessor_name:` | Symbol | (same as name) | Custom method name for the accessor |
| `define_accessor:` | Boolean | `true` | Set to `false` to skip accessor definition |

When an input is `required: true` (the default) and the value is missing from the job, Busybee raises `Busybee::MissingInput` before your `perform` method runs. This can alert you to a workflow which is trying to use this worker in an invalid or incorrect way before that might cause harder-to-catch bugs further downstream.

> \* The default value of `required` can be switched for your entire app if desired, allowing you to disable the raise-on-missing behavior. See the [configuration](./configuration.md) document.

An input reads the variable or header with exactly its name: `variable :order_id` doesn't find an `orderId` variable, and raises `MissingInput` on a job that carries only that, though method-style `variables.order_id` tries both spellings. For a camelCase variable, declare it under its own name and pick the accessor: `variable :orderId, accessor_name: :order_id`.

### Declaring Outputs

Outputs declare the variables your worker returns to the workflow engine. When your `perform` method returns a Hash, Busybee sends those key-value pairs back as new or updated [process variables](https://docs.camunda.io/docs/components/concepts/variables/):

```ruby
class CreateShipmentWorker < Busybee::Worker
  variable :order_id, type: :uuid
  variable :warehouse_id, type: :uuid

  output :shipment_id, type: :uuid, description: "Created shipment's ID"
  output :item_count, type: :integer, description: "Total item count"

  def perform
    shipment = Shipment.create!(order_id: order_id, warehouse_id: warehouse_id)

    { shipment_id: shipment.id, item_count: shipment.items.count }
  end
end
```

If a required output is missing from the returned Hash, Busybee raises `Busybee::MissingOutput`. This can alert you to a worker which isn't fulfilling its entire contract (isn't doing everything a workflow is relying on it to do).

Note that if `perform` returns nothing at all (or returns anything other than a Hash), no variables are sent back. This is equivalent to returning an empty Hash.

#### Output Options

| Option | Type | Default | Description |
|--------|------|---------|-------------|
| `required:` | Boolean | `true`\* | Raise `MissingOutput` if absent from return value |
| `type:` | Symbol | `nil` | Documentation hint |
| `description:` | String | `nil` | Human-readable description |

> \* The default value of `required` can be switched for your entire app if desired, allowing you to disable the raise-on-missing behavior. See the [configuration](./configuration.md) document.

#### Strict Output Validation

`MissingOutput` catches what your worker forgot to return. Strict output validation catches the opposite: keys it returned that nobody declared. It is **on by default**, so a `perform` that returns an undeclared key raises `Busybee::UndeclaredOutput` rather than quietly writing an unexpected variable into the running process:

```ruby
class CreateShipmentWorker < Busybee::Worker
  output :shipment_id, type: :uuid

  def perform
    shipment = Shipment.create!(order_id: order_id)

    { shipment_id: shipment.id, debug_info: shipment.inspect }
  end
end

# Busybee::UndeclaredOutput: Undeclared outputs for create_shipment worker:
# :debug_info. Declare with `output :name` or set `strict_outputs false`
```

The error message names your two options. Either the key belongs in the contract (declare it with `output` and the process can rely on it), or it doesn't, and it shouldn't be crossing the wire. The failure mode this prevents is a scratch value written into a process instance where a downstream FEEL expression or gateway condition can silently pick it up.

Workers that deliberately return open-ended data can opt out:

```ruby
class ReportWorker < Busybee::Worker
  strict_outputs false        # this worker returns whatever the report produced

  def perform
    { rows: 41, generated_at: Time.now.iso8601, elapsed_ms: 812 }
  end
end
```

To opt out everywhere, set [`Busybee.default_strict_outputs = false`](configuration.md#default_strict_outputs). A worker's own `strict_outputs` always wins over the gem-level default.

#### When Outputs Are Checked

When busybee completes the job for you, both checks run on the Hash `perform` returns, the moment it returns, while your [`around_perform`](hooks.md) middleware is still open. A violation is raised there as if `perform` had raised it on its last line: the middleware's code after `perform.call` doesn't run, a transaction middleware rolls back rather than committing, and the job fails, spending a retry like any other error. Middleware that rescues the error doesn't change the outcome: the job still fails, unless the middleware fails it or throws a BPMN error itself (see [Resolving After perform Raises](hooks.md#resolving-after-perform-raises)).

Validation runs on automatic completion and on `complete!`, whether you call the worker's or the job's; see [Direct Job Access](#direct-job-access) for the one case it can't, a job with no worker attached.

### Input/Output Types

The `type:` option is a documentation hint that describes what kind of value to expect. Types are not enforced at runtime (job variables arrive as JSON and are deserialized accordingly) but they serve as a contract between the BPMN process definition and your worker code. The available types are designed to align well with [JSON](https://www.json.org/) and Zeebe's [FEEL expression language](https://docs.camunda.io/docs/components/modeler/feel/what-is-feel/):

| Type | JSON Representation | Example |
|------|--------------------| --------|
| `string` | String | `"hello"` |
| `integer` | Number (integer) | `42` |
| `decimal` | Number (float) | `99.95` |
| `boolean` | Boolean | `true` |
| `datetime` | String ([ISO 8601](https://en.wikipedia.org/wiki/ISO_8601)) | `"2026-03-06T14:30:00Z"` |
| `duration` | String ([ISO 8601 duration](https://en.wikipedia.org/wiki/ISO_8601#Durations)) | `"PT6H"` |
| `uuid` | String | `"550e8400-e29b-41d4-a716-446655440000"` |
| `null` | null | `null` |

Note that, while JSON and FEEL support array and object types, this version of busybee does not yet provide that support. If you have array- or object-shaped inputs or outputs, either omit the `type:` option, or set it to `null` (which will not be enforced anywhere).

> Worker lifecycle hooks receive these declarations at runtime: each `on_worker_*` hook's `Busybee::Worker::Status` exposes `inputs`, `outputs`, and `description`, so you can register worker metadata in your own tracking / auditing systems. See [Hooks](hooks.md#worker-hooks).

### Advanced DSL Options

#### `complete_job_on_success`

Controls whether Busybee automatically completes the job when `perform` returns without raising. Default: `true`.

Set it to `false` for a job something else resolves: another process, say, or a webhook that later calls [`Client#complete_job`](client.md#complete_job) with the job's key.

Note that this switches off automatic *completion* only. If `perform` raises, the job is still failed and reported. Whatever `perform` returns, a Hash included, isn't the job's result: `job.result` stays nil until your `complete!`, which sends its own variables.

A job you never resolve is not failed for you. When its lease expires the engine hands it out again, without spending a retry or raising an incident, so a job that is never resolved can loop unseen. Make sure every path through your code resolves it.

A stop neither waits for nor hands back a job whose `perform` has returned, so a job your worker's own process was still going to resolve, from another thread say, comes back after its `job_timeout` when that worker stops. Fuller support for resolving jobs outside `perform` comes in a later version.

#### `description`

A human-readable description of what the worker does. Used for documentation, and exposed to [worker lifecycle hooks](hooks.md#worker-hooks) via `Worker::Status#description`:

```ruby
description "Calculates distance between two geographic points using a configurable algorithm"
```

Not to be confused with the `description:` option on input and output declarations, which is similarly used for documentation.

#### `job_timeout`

How long this worker is allowed to hold a job before the workflow engine assumes that the worker has crashed and will make the job available to another worker. Accepts an Integer (milliseconds) or `ActiveSupport::Duration` (outside Rails, `2.minutes` needs [one require](configuration.md#how-busybee-reads-durations)):

```ruby
job_timeout 120_000    # 2 minutes
job_timeout 2.minutes  # same, with ActiveSupport
```

Default: `60_000` ms (1 minute), configurable via [`Busybee.default_job_timeout`](configuration.md).

The clock starts when the engine hands the job out, not when `perform` begins, so `job_timeout` also has to cover the time a job waits behind the others in hand. The last job of a full polled batch starts after the rest have run: at the defaults, for all 25 to start within their 60 seconds, each `perform` should average under about 2.4 seconds (60 s ÷ 25). A job that waits past its `job_timeout`, behind its batch or in the [buffer](#buffer-throttle), still runs, and busybee logs a warning as it starts, so you see when a worker falls behind (see [Operating Busybee: When a Worker Goes Quiet](operating.md#when-a-worker-goes-quiet)).

#### `fail_job_backoff`

How long the workflow engine should wait before making a failed job available for retry. Accepts an Integer (milliseconds) or `ActiveSupport::Duration`:

```ruby
fail_job_backoff 30_000     # 30 seconds
fail_job_backoff 30.seconds # same, with ActiveSupport
```

Default: `5_000` ms (5 seconds), configurable via [`Busybee.default_fail_job_backoff`](configuration.md). [YAML](#yaml-configuration) can override it, at the top level or per worker (see [Configuration Precedence](#configuration-precedence)).

Every failure of the worker's jobs uses it: an automatic failure when `perform` raises, a `fail!` from `perform` or from any job hook, and the handback of a job not yet started when the worker stops. A `fail!` that passes its own `backoff:` sends that instead.

#### Mode Configuration in the DSL

Workers can declare their preferred worker mode and any mode-specific options. These serve as defaults that can be overridden at deploy time via CLI flags or YAML configuration (see [Configuration Precedence](#configuration-precedence)):

```ruby
class HighThroughputWorker < Busybee::Worker
  worker_mode :streaming
  streaming buffer: true, buffer_throttle: 5  # 5ms delay between accepting jobs

  def perform
    # ...
  end
end

class BatchWorker < Busybee::Worker
  worker_mode :polling
  polling max_jobs: 50, request_timeout: 30_000

  def perform
    # ...
  end
end
```

See [Worker Modes](#worker-modes) for what these options mean and when to use each mode.

#### DSL Quick Reference

| DSL Method | Arguments | Default | Description |
|------------|-----------|---------|-------------|
| `job_type` | String | Derived from class name | Job type identifier |
| `description` | String | `nil` | Human-readable description |
| `variable` | name, opts | | Declare a variable input |
| `header` | name, opts | | Declare a header input |
| `input` | name, `source:`, opts | | Declare an input from any source |
| `output` | name, opts | | Declare an output |
| `worker_mode` | Symbol | `:hybrid` | `:polling`, `:streaming`, or `:hybrid` |
| `polling` | `max_jobs:`, `request_timeout:`, `max_poll_backoff:` | `25`, `60_000`, `60_000` | Polling options (see [Polling](#polling) and [Hybrid](#hybrid)) |
| `streaming` | `buffer:`, `buffer_throttle:` | `true`, `false` | Streaming mode options |
| `job_timeout` | A positive [duration](configuration.md#how-busybee-reads-durations) | `60_000` | Job lock timeout (ms) |
| `fail_job_backoff` | A [duration](configuration.md#how-busybee-reads-durations) | `5_000` | Retry backoff delay (ms) |
| `backpressure_delay` | A positive [duration](configuration.md#how-busybee-reads-durations) | `2_000` | Delay after backpressure error (ms) |
| `complete_job_on_success` | Boolean | `true` | Auto-complete on success |
| `strict_outputs` | Boolean | `Busybee.default_strict_outputs` (`true`) | Raise [`UndeclaredOutput`](#strict-output-validation) on undeclared return keys |
| `shutdown_on` | Exception class(es) | `[]` | Exceptions that trigger shutdown |

**DSL settings belong to the class that declares them; a subclass doesn't inherit them.** To share settings across workers, declare them in a module's `included` block and include it in each worker:

```ruby
module DatabaseBacked
  extend ActiveSupport::Concern

  included do
    shutdown_on PG::ConnectionBad
    fail_job_backoff 30.seconds
  end
end

class ChargeCardWorker < Busybee::Worker
  include DatabaseBacked
  job_type "charge-card"

  def perform = { charged: true }
end
```

---

## Running Workers

### CLI Quick Start

Run a worker with `bundle exec busybee`:

```bash
# Run a single worker
bundle exec busybee ProcessOrderWorker

# Run multiple workers in one process
bundle exec busybee ProcessOrderWorker ShipOrderWorker NotifyCustomerWorker

# Run workers defined in a YAML config file
bundle exec busybee --config config/busybee.yml
```

The CLI loads your Rails environment automatically (if present; see [Running Without Rails](#running-without-rails) otherwise), instantiates the named worker classes, and starts processing jobs. It logs to stdout from its first line, until your Rails app's logger takes over (see [Configuration: `logger`](configuration.md#logger)). Press Ctrl-C for a graceful shutdown, or Ctrl-C again to force-quit.

If you've used [Racecar](https://github.com/zendesk/racecar) to run Kafka consumers, this pattern should be familiar: one executable, one or more handler classes, and a long-running process that connects to the messaging infrastructure and dispatches work.

Running workers in production, under Kubernetes or another orchestrator? [Operating Busybee](operating.md) covers exit statuses, shutdown and grace periods, health checks, and what to check when a worker goes quiet.

### CLI Reference

```
Usage: busybee [options] WorkerClass [WorkerClass ...]
```

| Flag | Short | Type | Description |
|------|-------|------|-------------|
| `--config FILE` | `-c` | String | Path to a [YAML configuration file](#yaml-configuration) |
| `--worker-mode MODE` | `-m` | String | Worker mode: `polling`, `streaming`, or `hybrid` |
| `--log-format FORMAT` | `-l` | String | Log format: `text` or `json` |
| `--worker-name NAME` | `-n` | String | Worker process identifier (default: hostname) |
| `--cluster-address ADDR` | `-a` | String | Zeebe gateway address as `host:port` |
| `--version` | `-v` | | Print version and exit |
| `--help` | `-h` | | Print help and exit |

**Mutual Exclusions:**

- `--config` and `--worker-mode` cannot be used together. Set `worker_mode` in YAML instead.
- `--config` and positional worker arguments cannot be used together. List workers in YAML instead.

### Rails Integration

The CLI automatically loads your Rails environment by requiring `./config/environment`. This means your workers have access to your models, application config, and everything else in your Rails app. Most gem configuration settings (credentials, logging, etc.) can be set through Rails app configuration values. See [Configuration: Rails Integration](configuration.md#rails-integration).

If your bundle doesn't include Rails, the CLI skips loading it, silently. If it does, but the directory you run the CLI in has no `config/environment.rb`, the CLI says so and carries on without Rails:

```
I, [2026-10-21T12:00:00.000000 #4242]  INFO -- : [busybee] Continuing without Rails, no config/environment.rb in /srv/app
```

If your app fails to boot, the CLI stops: it logs why (through your app's logger once Rails has set it up), Ruby prints the error with its backtrace on stderr, and the process exits with status 1.

```
E, [2026-10-21T12:00:00.000000 #4242] ERROR -- : [busybee] Failed to load Rails environment in /srv/app; set BUSYBEE_SKIP_RAILS=1 if this is not a Rails app (KeyError: key not found: "DATABASE_URL")
```

If this is not a Rails app, though your bundle includes Rails, see [Running Without Rails](#running-without-rails).

#### Each Job in Its Own Unit of Work

In a Rails app, each job runs inside your app's executor, the way Rails runs each request: it starts with fresh `Current` attributes and the query cache on, and gives its database connection back when it ends. The job's unit of work holds everything busybee runs for it on the worker's thread: your `around_job_execution` hooks, input validation, the perform hooks and `perform`, automatic completion or failure, and `on_job_executed`. Each firing of `on_job_activated` and `on_job_not_executed`, and each worker hook, from `on_worker_started` to `on_worker_shutdown`, runs in a short unit of work of its own. Call hooks run in the unit of work of whatever makes the call: the job's, from inside a worker; your request's, from a controller.

- **Set per-job state where the job runs.** `Current` set in `on_job_activated` never reaches `perform`: activation is a unit of work of its own, and for a buffered job it runs on another thread. Set `Current` in `around_job_execution` or `before_perform`, and carry anything from activation onward on [`job.context`](hooks.md#reading-the-job).
- **`on_job_executed` runs in the job's unit of work.** It sees the job's `Current` and still holds the database connection `perform` used, so keep it fast, and send metrics through a buffered client.
- **Busybee wraps jobs in the executor, not the reloader.** A worker keeps the worker classes it started with; restart it to pick up code you change in development.
- **A worker started inside a running executor** (inside `Rails.application.executor.wrap`, say) runs the jobs on that thread inside the executor already running, so they get no per-job reset. The `busybee` command starts outside one.

Rails reports what escapes its executor to `Rails.error`. busybee handles a failed job itself, so job failures don't reach your error reporter on their own ([Hooks at a Glance](hooks.md#hooks-at-a-glance) reports them from `on_job_executed`), and neither does a worker's stop through a `Busybee::Worker::Shutdown`. What can: an error busybee can't recover from, such as a `NoMemoryError` (on Rails 7.2 and later; earlier versions report only a `StandardError`), or an error in busybee itself. To see unhealthy stops in your error tracker, report them from `on_worker_shutdown`:

```ruby
config.on_worker_shutdown(reason: :unhealthy) do |worker|
  Rails.error.report(worker.error, handled: true, context: worker.logging_context)
end
```

### Running Without Rails

Outside Rails, the CLI finds your worker classes by name but doesn't load the files that define them. Load them with Ruby's `-r` flag, from a file that requires busybee and then your workers:

```ruby
# workers.rb
require "busybee"
require_relative "workers/process_order_worker"
require_relative "workers/ship_order_worker"
```

```bash
bundle exec ruby -r ./workers.rb -S busybee ProcessOrderWorker ShipOrderWorker
```

`-S busybee` runs the `busybee` command your bundle installed, so every flag in the [CLI Reference](#cli-reference) works as usual, `--config` included.

If your bundle includes Rails, the CLI loads it and then looks for `./config/environment.rb`, carrying on without Rails when there isn't one. To skip Rails altogether, as when the directory has a `config/environment.rb` that isn't a Rails app's, set an env var:

```bash
BUSYBEE_SKIP_RAILS=1 bundle exec ruby -r ./workers.rb -S busybee ProcessOrderWorker ShipOrderWorker
```

(`BUSYBEE_SKIP_RAILS` can't be set through Rails configuration, since the CLI decides whether to load Rails before that configuration exists.)

> A `--require` flag, for loading your workers file from the `busybee` command itself, is planned for a future version.

### Signal Handling

The worker process responds to standard Unix signals:

| Signal | First time | Second time |
|--------|-----------|------------|
| `INT` (Ctrl-C) | Graceful shutdown: stop accepting new jobs, finish in-flight work | Force shutdown: exit immediately |
| `TERM` | Same as INT | Same as INT |
| `QUIT` | Same as INT | Same as INT |

A graceful shutdown:

- **Finishes the job in progress**, however long its `perform` takes. In a multi-worker process, another worker whose stop overruns its deadline can [cut it short](operating.md#with-several-workers-in-one-process).
- **Hands back the jobs not yet started.** Any others the worker had received go back to the workflow engine unworked, with their retry count preserved (a job with none left gets one), so they'll be picked up by another worker.
- **Gives the rest of the stop `shutdown_wait_timeout`**, 20 seconds by default: your [teardown hooks](hooks.md#keep-hook-bodies-fast), and a streaming or hybrid worker's wait for the thread reading its job stream. Busybee's own work handing jobs back takes time on top of `shutdown_wait_timeout`, while your hooks' time there counts toward it. Keep teardown hooks light to leave your grace period room for the handbacks.

For everything a stop waits for, a polling worker's open request included, and how to size your orchestrator's grace period around it, see [Operating Busybee: Shutting Down](operating.md#shutting-down).

Jobs not yet started aren't handed back, and return to the engine only when their activation times out, after:

- **A forced shutdown**, on a second signal.
- **An error other than a `StandardError` or a `Shutdown`**, such as a `NoMemoryError`, even one that arrives while a graceful shutdown is under way. In a [multi-worker process](#when-one-worker-fails), every worker leaves its jobs to time out, not only the one the error struck.
- **A shutdown that outlives `shutdown_wait_timeout`**, which the `busybee` command ends before it reaches them.

Most errors that arrive once a graceful shutdown is under way, such as the gateway failing a fetch, don't turn it into a crash: see [When an Error Arrives During a Stop](hooks.md#when-an-error-arrives-during-a-stop).

### Worker Modes

Zeebe supports two different ways of fetching jobs for your worker: long-polling or streaming. Both of them have advantages and disadvantages. Busybee supports both modes, as well as a third hybrid mode which eliminates the downsides of using either polling or streaming alone.

**If you don't know (or don't want to think about) which mode to use, use hybrid mode.** It's the default, it's been specifically designed to give you the best of both worlds, and it will allow you to mostly ignore this section. However, if you want to understand the tradeoffs between the different modes, read on.

#### Polling

```ruby
worker_mode :polling
```

In polling mode, the busybee process for your worker repeatedly [long-polls](https://docs.camunda.io/docs/apis-tools/zeebe-api/gateway-service/#activatejobs-rpc) the Zeebe gateway: "give me up to N jobs of this type." If no jobs are available, the call blocks until at least one job is available. Your worker receives the available jobs, processes them sequentially, then polls again.

This is the simplest mode, built on the oldest API. It has two principal downsides compared to streaming mode: one, it requires considerably more network traffic, and two, it results in additional latency for each job (both within the workflow engine, while buffering waiting for a polling request, and in the worker process while the batch is being sequentially processed). However, it avoids the main downside of [streaming mode](#streaming) by guaranteeing that it will eventually retrieve all jobs created prior to the polling request.

**Options:**

| Option | DSL | YAML/CLI | Default | Description |
|--------|-----|----------|---------|-------------|
| Max jobs per request | `polling max_jobs: N` | `max_jobs` | `25` | Limit on how many jobs to fetch per poll |
| Request timeout | `polling request_timeout: N` | `request_timeout` | `60_000` ms | Limit on how long to wait for jobs before the gateway returns an empty response |

**When to Use:** Polling is good for local prototyping, to ensure that backlogs of unprocessed "invisible" jobs cannot form due to race conditions. For deployed or production-like environments, polling should not normally be used, but could be useful during incident response to help clean up a large backlog of available jobs.

#### Streaming

```ruby
worker_mode :streaming
```

In streaming mode, the busybee process for your worker opens a persistent [gRPC stream](https://docs.camunda.io/docs/apis-tools/zeebe-api/gateway-service/#streamactivatedjobs-rpc) connection to the workflow engine. The engine pushes jobs to your worker as soon as they're created.

This is the more modern mode, giving you the lowest possible latency for new jobs, and the lowest amount of network overhead to get them. But it has a major downside: streams only ever deliver jobs *created after the stream opens.* If there were jobs of that type already backlogged in the workflow engine, a worker in streaming mode won't ever see them. For that, you need polling or [hybrid mode](#hybrid).

Streams also miss jobs that come back to the engine. On Camunda 8.8.15 and later (also 8.7.24 and 8.6.37 onward, and every release of 8.9 and 8.10), a job whose `job_timeout` lapsed, or one the engine couldn't deliver to a busy stream, goes only to a worker that polls for it. So a job type served only by streaming workers leaves those jobs waiting: give it at least one polling or hybrid worker as well.

With default settings, a streaming worker accepts jobs from the workflow engine immediately, buffering them in memory in ruby prior to actual execution by your worker code. This helps ensure the stream stays responsive and enables [buffer throttling](#buffer-throttle) for controllable backpressure if the size of the in-memory buffer becomes too large. Jobs are still processed sequentially.

**Options:**

| Option | DSL | YAML/CLI | Default | Description |
|--------|-----|----------|---------|-------------|
| Buffer mode | `streaming buffer: true/false` | `buffer` | `true` | Use the buffer. Set to `false` for inline (unbuffered) processing. |
| Buffer throttle | `streaming buffer_throttle: N` | `buffer_throttle` | `false` | Delay between accepting jobs, in ms. See [Buffer Throttle](#buffer-throttle). |

**When to Use:** Whenever you can guarantee that there will be no pre-existing backlog of available jobs, and another worker polls for the job type. In practice, the first guarantee can be difficult to meet, because it depends on human processes to ensure that workflows are never deployed or started before all of the workers they rely on are already running.

#### Hybrid

```ruby
worker_mode :hybrid
```

In hybrid mode, busybee combines both approaches to avoid the downsides of either. It opens a stream to capture new jobs immediately, buffering them in memory, and polls for every job the stream won't bring: the backlog waiting when it starts, and jobs that come back to the engine later.

This is the default mode, and it should be set-and-forget in most cases.

Hybrid mode works in three phases:

1. **Open Stream** - starts receiving new jobs immediately, into the buffer.
2. **Drain Backlog** - polls for pre-existing jobs while also processing any stream jobs that arrive. Stream jobs always take priority (the backlog is only drained if the worker is keeping ahead of the new jobs in the stream).
3. **Stream and Check** - once a poll comes back empty, it works jobs from the stream as they arrive, and polls again whenever a check is due and its buffer is empty. Checks fall due 1 second after an empty poll, then 2, 4, 8 and so on, up to `max_poll_backoff`; a poll that finds jobs makes the next one due at once.

The checks are how a hybrid worker gets jobs whose `job_timeout` lapsed, or that the engine couldn't deliver to a busy stream: on Camunda 8.8.15 and later (also 8.7.24 and 8.6.37 onward, and every release of 8.9 and 8.10) those go only to a worker that polls. Each check is one request the gateway answers at once, so an idle worker makes about one a minute at the default `max_poll_backoff`, and your [call hooks](hooks.md#call-hooks) see each as an `ActivateJobs` call. A worker kept busy by its stream checks only when its buffer empties. When checks keep finding jobs its stream didn't bring, it logs a warning (see [Operating Busybee: When a Worker Goes Quiet](operating.md#when-a-worker-goes-quiet)).

All calls to your `perform` method happen on the worker's own thread, maintaining the same sequential guarantee as the other modes.

**Options:**

| Option | DSL | YAML/CLI | Default | Description |
|--------|-----|----------|---------|-------------|
| Max jobs per request | `polling max_jobs: N` | `max_jobs` | `25` | Limit on how many jobs to fetch per poll |
| Max poll backoff | `polling max_poll_backoff: N` | `max_poll_backoff` | `60_000` ms | Longest pause between checks that find nothing; hybrid mode only |

A hybrid worker's polls always ask the gateway to answer at once, so it doesn't use `request_timeout`.

**When to use:** Nearly always. This is the default and the right choice for most workloads. You get low latency for new jobs, low network load, *and* reliable backlog processing after deploys or restarts.

#### Buffer Throttle

When using hybrid mode, or streaming mode with the default `buffer: true`, jobs are consumed from the gRPC stream as soon as they are available, and are buffered in memory while they wait for your worker to process them. This keeps a slow `perform` from applying [backpressure](https://docs.camunda.io/docs/components/concepts/job-workers/#backpressure) to the gRPC gateway, which would mark the stream `not-ready` so that it misses future jobs (see that link for details). Even so, a stream can miss jobs: at the onset of a burst the engine can still yield some new jobs instead of pushing them, and those reach only a worker that polls, as a hybrid worker's [checks](#hybrid) do.

For most workloads, this arrangement should work smoothly. But if your worker processes jobs slowly while the workflow engine is pushing lots of jobs fast, then the buffer (and ruby heap size) can start to grow without bound.

A healthy system runs at zero backpressure, with its buffers close to empty: the buffer absorbs a burst, it isn't somewhere for jobs to live. A job's [`job_timeout`](#job_timeout) keeps running while it waits there, and once that lapses the engine may hand the job to another worker as well. Busybee still runs it, and logs `Starting <type> job #<key> <N> ms past its <M> ms job_timeout` as it starts (see [Operating Busybee: When a Worker Goes Quiet](operating.md#when-a-worker-goes-quiet)).

The `buffer_throttle` option lets you address this situation by adding a sleep between accepting each job. This limits the rate at which busybee accepts jobs from the gRPC gateway, which limits how fast the buffer can grow.

For most users, the default (false, no throttle) should be correct most of the time. Only tune this if you observe concerning memory growth or OOM errors from your workers due to unbounded buffer depth.

```ruby
streaming buffer: true, buffer_throttle: 5.0  # 5ms delay between accepting each job -- max 200 jobs/s
```

| `buffer_throttle` value | Behavior | Rate Cap (Appx.) |
|-------------------------|----------|------------------|
| `false` (default) | No throttling (buffer can grow without bound) | Not capped |
| `0` | Minimal possible throttling (see Sleep Granularity, below) | ~200k - ~1M jobs/sec |
| `0.1` - `10` (ms) | Practical range for stable throttling | Up to 10,000 jobs/sec |

**Throttling alone doesn't fix a worker that can't keep up.** If your system is generating jobs at a faster rate than your worker can process them, `buffer_throttle` by itself will only make the problem worse. If the stream for your worker is [marked `not-ready` by the gRPC gateway due to being too slow](https://docs.camunda.io/docs/components/concepts/job-workers/#backpressure), some future jobs will not be routed to it and will end up "hidden" in the workflow engine's buffer, where they will never be sent to a stream (and must be polled for).

**The real solution to having too many jobs is more capacity.** Scale your worker horizontally, by adding more replicas; `buffer_throttle` then lets you ensure that any one replica never gets overloaded and runs out of memory. Scaling vertically adds less: more memory gives the buffer room to grow but works no job sooner, and a faster CPU speeds up only a CPU-bound `perform`, not one that waits on I/O.

> Worker-lifecycle hooks (`on_worker_*`) surface live buffer depth for exactly this: each receives a `Busybee::Worker::Status` carrying `current_buffer_size` and `peak_buffer_size`, so you can monitor buffer growth and detect when a worker needs additional capacity. The same `Worker::Status` is also stamped onto each job (`job.worker_status`) when it's activated, when it starts executing and when it's done (or when it's handed back), so job hooks can sample buffer depth as each job passes through, rather than only at the four worker-lifecycle moments. It doesn't change during `perform`. See [Hooks](hooks.md#worker-hooks).

**Sleep Granularity:** Ruby's `Kernel#sleep` delegates to `nanosleep(2)` on POSIX systems. Values down to 0.1ms (100 microseconds) work reliably on modern Linux and macOS. Below that, OS scheduler and GVL overhead dominate, so sub-0.1ms values are unlikely to behave meaningfully. Therefore, the maximum *stable and reliable* rate cap you can get is close to 10k jobs/sec, which you get from `buffer_throttle: 0.1`.

However, there is an option that gives you a rate cap higher than this value without being totally unthrottled. If you set `buffer_throttle` to 0, the thread does not actually sleep, but it does cause a context swap, which slows it down more than simply doing nothing (on the order of 1-5µs). Setting `buffer_throttle: 0` should give you a rate cap somewhere between roughly 200k - 1M jobs/sec, but the exact value will depend on your infrastructure.

#### Backpressure

When the Zeebe cluster is under heavy load, it may respond to requests with a `ResourceExhausted` GRPC error. Both the polling and hybrid modes handle this automatically by waiting `backpressure_delay` milliseconds (default: 2,000) before retrying. A hybrid worker keeps working jobs from its stream while it waits, since the engine still takes their completions. A worker told to stop doesn't wait out the delay: it stops once its `on_worker_stop_requested` hooks have returned.

```ruby
backpressure_delay 10_000  # wait 10 seconds on backpressure
```

> Backpressure handling is slated to be overhauled in a later release, and this section will be rewritten then.

### Multiple Workers in One Process

When you pass multiple worker classes (via CLI args or YAML), Busybee runs them in a single process. Each worker runs in a dedicated thread, sharing a single gRPC connection to Zeebe:

```bash
bundle exec busybee ProcessOrderWorker ShipOrderWorker NotifyCustomerWorker
```

Each worker's configuration gets resolved independently through the [precedence chain](#configuration-precedence), so one worker can poll while another worker streams.

#### Thread Safety

Jobs of the *same* type are always processed sequentially. That is, only one instance of a given worker class will ever be executing `perform` at a given moment. But jobs of *different* types in the same container will run in parallel across threads. If your workers perform operations on shared resources (global state, shared caches, non-thread-safe libraries), you'll need to handle synchronization yourself. Most common Rails operations (ActiveRecord queries, cache reads/writes) are already thread-safe.

> An opt-in feature to run workers concurrently (multi-threaded) will be included in a future version of Busybee, and this section will be updated.

#### When One Worker Fails

**One worker's unhandled error stops all of them.** The failing worker is logged by name and class, its siblings are shut down, and the error is re-raised out of the process so your orchestrator sees a failed container and replaces it. A worker that stops on its own, say because the engine closed its job stream, takes the rest with it too, gracefully and under its own reason, so the process exits and is replaced rather than leaving that job type unworked.

The other workers follow it down:

1. As soon as that worker's stop begins, they stop taking jobs, though its `on_worker_stop_requested` may begin a moment before all of them have.
2. Once that worker's stop is over, they begin their own, each letting a `perform` still in progress finish.

Every worker that had started fires its `on_worker_shutdown` with that same reason, so a container of five running workers produces five shutdown events. When an error began it, one of the five carries the error. A worker stopped before it started fires none, and logs `Stopped <Worker> before it started (<reason>)` instead.

How hard the shutdown is depends on what went wrong:

- **After an ordinary error**, a `StandardError` or a `Shutdown`, the process is healthy enough to be polite, so each worker drains: jobs in hand go back to the engine promptly and are picked up by whoever replaces you.
- **After any other error**, such as a `NoMemoryError` or a `NotImplementedError`, every worker skips the drain, so busybee makes no more calls from a process in that state. It may skip hooks too, `on_worker_shutdown` included. The jobs in hand come back to the engine the slower way, when their activation times out.

An error of the second kind stops the other workers even when the worker it struck absorbed it on its way down, as a streaming worker's thread reading the job stream does during a shutdown already under way. The process then exits with status 1 without re-raising it.

Worth knowing when planning capacity: with one poison worker class deployed across a hundred containers, that's a hundred containers churning, not one.

#### Database Connections

When running multiple workers, ensure your database connection pool is large enough to support one connection for each worker. Busybee logs an error at startup if the ActiveRecord pool size is smaller than the number of workers.

### Multi-Tenant Clusters

Workers fetch jobs without naming a tenant, which is what a cluster without multi-tenancy expects. On a cluster with multi-tenancy enabled, the gateway refuses those requests, and the worker stops at its first fetch with reason [`gateway_error`](hooks.md#stop-reasons). `Client#with_each_job` and `open_job_stream` fetch the same way. The `tenant_id:` that `deploy_process`, `start_instance`, `publish_message` and `broadcast_signal` accept doesn't change this.

> Worker support for multi-tenant clusters is planned for a future version.

### YAML Configuration

For repeatable deployments, define your worker configuration in a YAML file:

```yaml
# config/busybee.yml
worker_mode: hybrid
job_timeout: 120000
fail_job_backoff: 10000

workers:
  - ProcessOrderWorker
  - ShipOrderWorker
  - NotifyCustomerWorker
```

Run it with:

```bash
bundle exec busybee --config config/busybee.yml
```

#### Per-Worker Overrides

Different workers often have different performance characteristics, so YAML supports per-worker overrides for any per-worker setting:

```yaml
worker_mode: hybrid
workers:
  - ProcessOrderWorker:
      worker_mode: polling
      max_jobs: 50
      request_timeout: 10000
  - ShipOrderWorker:
      worker_mode: streaming
      buffer_throttle: 5
  - NotifyCustomerWorker  # uses top-level defaults
```

#### Values From the Environment

Busybee renders the file through ERB before reading it, as Rails does for its own YAML, so a deployment can tune workers from `ENV` without a file per environment:

```yaml
max_jobs: <%= ENV.fetch("BUSYBEE_MAX_JOBS", 25) %>
job_timeout: <%= ENV.fetch("BUSYBEE_JOB_TIMEOUT_MS", 120_000) %>

workers:
  - ProcessOrderWorker
  <%- if ENV["SHIPPING_ENABLED"] == "true" -%>
  - ShipOrderWorker
  <%- end -%>
```

Durations here are milliseconds, as everywhere in this file: Ruby's `30.seconds` isn't available. Give `ENV.fetch` a default, too, since a variable that's missing without one stops the command the same way a bad value does.

#### YAML Reference

**Top-level keys** (apply to all workers unless overridden):

| Key | Type | Description |
|-----|------|-------------|
| `worker_mode` | String | `polling`, `streaming`, or `hybrid` |
| `max_jobs` | Positive Integer | Max jobs per polling request |
| `request_timeout` | A [duration](configuration.md#how-busybee-reads-durations) | Long-poll timeout (ms) |
| `max_poll_backoff` | A positive [duration](configuration.md#how-busybee-reads-durations) | Longest pause between a hybrid worker's polls that find nothing (ms) |
| `job_timeout` | A positive [duration](configuration.md#how-busybee-reads-durations) | Job lock timeout (ms) |
| `fail_job_backoff` | A [duration](configuration.md#how-busybee-reads-durations) | Retry backoff (ms) |
| `backpressure_delay` | A positive [duration](configuration.md#how-busybee-reads-durations) | Delay after backpressure error (ms) |
| `shutdown_wait_timeout` | A positive [duration](configuration.md#how-busybee-reads-durations) | How long a worker's stop may take once `perform` has finished, busybee's own handback work aside (ms); for the whole process, so top level only |
| `buffer` | Boolean | Enable job buffering in streaming mode; off for `false` or `"false"`, on for any other value |
| `buffer_throttle` | A [duration](configuration.md#how-busybee-reads-durations), or Boolean | Job buffer delay (ms). `false` to disable; refused beside `buffer: false`, as in the [DSL](#buffer-throttle), including a worker's own `buffer_throttle` under a top-level `buffer: false` it doesn't override. A top-level `buffer_throttle` still applies to the workers that buffer when one sets `buffer: false` |
| `workers` | Array | Worker class names, with optional per-worker overrides |

`max_jobs`, `buffer_throttle` and the durations are read as their `Busybee.*` settings read them, so `"32"` is 32 and `"2000"` is 2,000 milliseconds, while `max_jobs: lots` or `job_timeout: 30 seconds` stops the command with exit status 1 before any worker starts, logging the setting's own error (and the worker's name, in a `workers:` entry); an unknown key, or a file that's missing or doesn't parse, stops it the same way:

```
E, [2026-12-15T03:56:37.677118 #55298] ERROR -- : [busybee] Failed to load config file config/busybee.yml (ArgumentError: TunedWorker: job_timeout accepts a number, ActiveSupport::Duration, or numeric String, got non-numeric String "30 seconds")
```

**Process-wide settings** (`log_format`, `worker_name`, `cluster_address`) are CLI-only and cannot be set in YAML. Use the corresponding CLI flags alongside `--config`:

```bash
bundle exec busybee --config config/busybee.yml --log-format json --worker-name "prod-worker-1"
```

`shutdown_wait_timeout` is process-wide too, but has no flag: set it at the top level of the YAML, or in [gem configuration](configuration.md#shutdown_wait_timeout).

> For a realistic example, see the [Dropship Co. demo app's busybee config files](../spec/demo/config/busybee/).

### Configuration Precedence

**Worker runtime settings** resolve through a 4-level precedence chain. Each level overrides the one below it:

```
Per-Worker Override in YAML    (highest priority)   `workers: - MyWorker: { max_jobs: 50 }`
     |                                 v
Top-Level YAML / CLI Flag              v            `max_jobs: 50` (at YAML top level)
     |                                 v
Worker DSL Declaration                 v            `polling max_jobs: 32` (in the Worker class)
     |                                 v
Gem Configuration & Defaults   (lowest priority)    `Busybee.default_max_jobs` (25 by default, but can be set in config)
```

The first non-nil value wins. This means `0` and `false` are valid explicit values -- for example, `buffer_throttle: false` explicitly disables throttling even if a lower level sets it.

The [per-worker settings](#yaml-reference) this applies to are: `worker_mode`, `max_jobs`, `request_timeout`, `max_poll_backoff`, `job_timeout`, `fail_job_backoff`, `backpressure_delay`, `buffer`, and `buffer_throttle`.

**Process-wide settings** (like `--log-format`, `--worker-name` and `--cluster-address`) follow a simpler chain: your app's configuration, then the CLI flag, then any environment variable and the default. `shutdown_wait_timeout` follows the same chain with top-level YAML in the flag's place. These settings don't participate in per-worker overrides because they always apply to the entire process.

Your app's configuration wins whenever it is set:

- **Before the CLI ran:** the value stands over the flag.
- **As your Rails app loads,** which the CLI does after applying its flags: a value from `config.x.busybee`, or from `Busybee.configure` in an initializer, replaces the flag's.

busybee logs a line when a flag gives way to a value set before it, or to `config.x.busybee`:

```
[busybee] Overriding --cluster-address "zeebe-a:26500" with Busybee.cluster_address "zeebe-b:26500"
[busybee] Overriding --cluster-address "zeebe-a:26500" with config.x.busybee.cluster_address "zeebe-b:26500"
```

Credentials carry a cluster address of their own, which matters in two cases:

- **Your app assigns a `Busybee.credentials` object:** it keeps its own address over `--cluster-address`, and busybee logs that too, naming `Busybee.credentials.cluster_address`.
- **`config.x.busybee` sets any credential key, `cluster_address` included:** Busybee builds its credentials while Rails boots, and an initializer that changes the cluster address afterward doesn't reach them. Assign `Busybee.credentials` instead.

For gem-level defaults (the bottom of the chain), see [Configuration](configuration.md).

---

## Message Correlation

Some steps in a business process have to wait for something that happens somewhere else. In BPMN, a process instance waits at a **message intermediate catch event** (or a **receive task**), and a message published to the engine with a matching name and correlation key wakes it. Workers are a natural place to publish those messages, because the work that makes the awaited thing true is often a job in some *other* process instance.

The [demo app](../spec/demo/README.md) does exactly this. When a shipment is packed but no driver is free, its `deliver_shipment` instance records a driver request and waits. When another delivery finishes, `Delivery::CompleteDriverDeliveryWorker`, working a job in *that* delivery's instance, frees the driver, claims the oldest open request, and publishes a `driver_available` message that wakes the instance that was waiting.

### The BPMN Side

The waiting process declares a message, with the name a publisher will use and a **correlation key** expression, and a catch event that references it. From the demo's `deliver_shipment.bpmn` (sequence flows omitted):

```xml
<bpmn:message id="Message_driver_available" name="driver_available">
  <bpmn:extensionElements>
    <zeebe:subscription correlationKey="= driver_request.id" />
  </bpmn:extensionElements>
</bpmn:message>

<bpmn:intermediateCatchEvent id="wait_for_driver" name="Wait for Driver">
  <bpmn:extensionElements>
    <zeebe:ioMapping>
      <zeebe:output source="= driver_id" target="driver.id" />
      <zeebe:output source="= driver_name" target="driver.name" />
    </zeebe:ioMapping>
  </bpmn:extensionElements>
  <bpmn:messageEventDefinition messageRef="Message_driver_available" />
</bpmn:intermediateCatchEvent>
```

When an instance enters the catch event, Zeebe evaluates the correlation key expression against that instance's variables and opens a **subscription** for the message name and the resulting key. The key is fixed from then on: changing `driver_request.id` while the instance waits doesn't move the subscription, so the variable has to hold its final value by the time the instance arrives. In the demo, the `assign_driver` task sets it through an output mapping just before. The catch event's own output mappings then take what the message carried, here placing `driver_id` and `driver_name` under `driver`.

### Publishing From a Worker

Inside `perform`, `client` is the `Busybee::Client` that delivered the job (the same object as `job.client`), so a publish travels over the connection the job's own calls use. The demo worker's publish:

```ruby
def publish_driver_available!(request, driver)
  client.publish_message(
    "driver_available",
    correlation_key: request.id,
    vars: { driver_id: driver.id, driver_name: driver.name },
    ttl: 30.seconds
  )
end
```

The full signature is `publish_message(name, correlation_key:, vars: {}, ttl: nil, tenant_id: nil, business_id: nil)`:

- `name` matches the message's `name` in the BPMN, not its `id`.
- `correlation_key:` is the value the waiting instance's expression produced. Busybee sends it as a String, so `request.id` works whatever its type.
- `vars:` is a Hash of variables delivered with the message.
- `ttl:` is how long the engine holds the message for a subscription that hasn't opened yet (below). Like every duration in busybee it takes milliseconds or an `ActiveSupport::Duration`; `30.seconds` needs `require "active_support/core_ext/numeric/time"` outside Rails (see [How Busybee Reads Durations](configuration.md#how-busybee-reads-durations)).
- `tenant_id:` names the tenant on a multi-tenant cluster.
- `business_id:` delivers the message only to an instance with that [business ID](client.md#business-ids), on top of the correlation key. That takes Camunda 8.10+: 8.8 and 8.9 drop it silently, so the message correlates by its key alone.

It returns the message's key, an Integer. A message that matches no subscription isn't an error: the engine accepts it and returns a key all the same. If the publish itself fails, it raises `Busybee::GRPC::Error`, which fails the job like any other error escaping `perform`, so the job comes back for a retry (see [Retries and Duplicates](#retries-and-duplicates)). Because it's a client call, your [call hooks](hooks.md) see it too, as `rpc: :publish_message`. The complete reference is in [Client: publish_message](client.md#publish_message).

### When the Message Arrives First

A publisher and a waiter race more often than you might expect. In the demo, a delivery can finish and claim a request in the moment between `assign_driver` recording that request and its instance reaching `wait_for_driver`, so the message can reach the engine before anyone is waiting for it.

The message's **time-to-live** covers that gap. The engine holds a published message for its TTL, and an instance that opens a matching subscription within that window receives it, even though it started waiting after the publish. Once the TTL runs out, an unclaimed message is discarded. When you leave `ttl:` out, busybee uses [`Busybee.default_message_ttl`](configuration.md#default_message_ttl), 10 seconds by default; `ttl: 0` isn't held at all, and reaches only a subscription that is already open. Size the TTL to the longest gap you expect between the publish and the wait: the demo's 30 seconds is generous for a gap of a few task hops.

```mermaid
sequenceDiagram
    participant W as Publishing worker
    participant E as Engine
    participant I as Waiting instance

    alt the instance is already waiting
        I->>E: enters the catch event: subscription opens for name and key
        W->>E: publish_message(name, correlation_key:)
        E->>I: delivers the message, and the instance moves on
    else the message arrives first
        rect rgba(127, 127, 127, 0.12)
            W->>E: publish_message(name, correlation_key:, ttl:)
            Note over E: holds the message for its TTL
            I->>E: enters the catch event within the TTL
            E->>I: delivers the held message, and the instance moves on
        end
    end
    Note over W,I: past its TTL, an unclaimed message is discarded, and ttl: 0 is never held
```

### Retries and Duplicates

Within its TTL, one message wakes at most one instance of a given process: once it has been received, the next instance of that process to wait on the same key doesn't get it. A second publish, though, is a second message. If a job publishes and then fails before it completes, its retry publishes again; the first message wakes the waiting instance, and the duplicate stays held for its TTL, ready to wake the next instance that waits on that key.

Two habits keep that harmless:

- **Use a correlation key that is unique to one wait.** The demo keys on the driver request's id, and each request is waited on once, so a duplicate has no second waiter to find.
- **Make the publishing step safe to repeat.** On a retry, the demo's worker finds the request it already claimed and publishes for that one again, rather than claiming another request and waking a second shipment.

Zeebe can also de-duplicate by a message ID, but `publish_message` doesn't set one.

### Testing It

In a unit spec, a [test client](#programming-failures) records every request that reaches it, so you can assert on the message your worker sent without a running engine. Trimmed from the demo's own spec for this worker:

```ruby
RSpec.describe Delivery::CompleteDriverDeliveryWorker, :busybee do
  let(:client) { build_test_client }

  it "publishes driver_available for the request it claims" do
    driver = Delivery::Driver.create!(name: "Alice", total_mileage: 50.0, current_shipment_id: "ship-1")
    request = Delivery::DriverRequest.create!(shipment_id: "ship-waiting-1", requested_at: 2.minutes.ago)

    execute_worker(described_class,
                   job: build_test_job(type: described_class.job_type, client: client,
                                       variables: { driver_id: driver.id, shipment_id: "ship-1", distance: 5.0 }))

    expect(client.received(:publish_message).sole).to have_attributes(
      name: "driver_available",
      correlationKey: request.id,
      timeToLive: 30_000,
      variables: JSON.generate("driver_id" => driver.id, "driver_name" => driver.name)
    )
  end
end
```

The assertion reads the request as it reached the wire, so it checks the variables' serialization and the TTL's conversion to milliseconds along the way.

To test the waiting side, publish from a workflow test with the [`publish_message`](testing.md#publish_messagename-correlation_key-vars--ttl-nil) helper and check that the instance moves on. From the demo's spec for `deliver_shipment`, where `test_variables` holds the shipment the process starts with:

```ruby
with_process_instance("deliver_shipment", test_variables) do
  activate_job("load_order_address").and_complete(lat: 5.3, lon: -2.1)
  activate_job("assign_driver").and_complete(driver_id: nil, driver_name: nil, request_id: "req-1")
  activate_job("calculate_distance").and_complete(distance: 12.45)

  # No driver yet, so the instance waits at wait_for_driver
  expect { activate_job("update_shipment_status") }.not_to have_available_jobs

  publish_message("driver_available",
                  correlation_key: "req-1",
                  vars: { driver_id: "drv-late", driver_name: "Late Driver" })

  activate_job("update_shipment_status") # the message woke it
end
```

---

## Testing Workers

Busybee includes helpers that let you unit test your workers without a running Zeebe instance, by constructing a simulated job and then running the real worker lifecycle with it.

This is a complement to the [workflow tests](testing.md) that you write. Those verify your process definitions, ensuring that the correct jobs will be available with the correct variables at the right times in the business process. These, by contrast, verify that your workers perform those jobs correctly under different conditions and with different inputs.

See that link for information about testing the workflow definitions. Read on for more about testing your workers.

### Setup

If you've already set up `busybee/testing` for BPMN workflow tests, there's nothing more to require. If not:

```ruby
# spec/spec_helper.rb or spec/rails_helper.rb
require "rspec"
require "busybee/testing"
```

Then opt in the specs that use them. Tag a worker spec `:busybee`, and `execute_worker`, the `build_test_*` builders, `without_busybee_hooks` and the worker matchers are available in it:

```ruby
RSpec.describe ProcessOrderWorker, :busybee do
  # ...
end
```

Or opt in a whole directory from your spec helper. If your app has other kinds of workers, give busybee's specs a directory of their own:

```ruby
RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/zeebe_workers/}) do |metadata|
    metadata[:busybee] = true
  end
end
```

See [Opting In](testing.md#opting-in) for the one line that includes them everywhere instead.

### Basic Worker Testing

The simplest way to test a worker is `execute_worker`. It runs your worker the way a running worker process does: the worker starts, the job is activated and executed (input validation, `perform`, output validation, auto-complete), and the worker shuts down. It hands you back the job, carrying everything that happened to it:

```ruby
RSpec.describe ProcessOrderWorker, :busybee do
  let(:order) { create(:order) }

  it "processes the order and returns a confirmation number" do
    job = execute_worker(described_class, variables: { order_id: order.id })

    expect(job).to be_complete
    expect(job.result[:confirmation_number]).to be_present
  end

  it "marks the order as processed" do
    job = execute_worker(described_class, variables: { order_id: order.id })

    expect(job).to be_complete
    expect(order.reload).to be_processed
  end

  it "fails the job when the order is missing" do
    job = execute_worker(described_class, variables: { order_id: "nonexistent" })

    expect(job).to be_failed
    expect(job.error).to be_a(ActiveRecord::RecordNotFound)
  end
end
```

**Building the job.** Keyword arguments go to `build_test_job`, which builds one job of your worker's type from them: `variables:`, `headers:`, `bpmn_process_id:`, `retries:`, `priority:`, `process_instance_business_id:` (the business ID the job arrives with), and the rest.

**Reading the job you get back:**

- `job.result` is what your worker completed the job with, which is what the engine receives. For a [`complete_job_on_success false`](#complete_job_on_success) worker, it's nil until the worker calls `complete!`.
- `job.error` is the error of a job that failed. It isn't re-raised into your example, so assert `be_complete` or `be_failed` alongside any side effect you check.
- `job.process_instance_business_id` is the process instance's business ID, whether the job arrived with it or your worker staged it.

**An error that stops the worker still raises:** a `Busybee::Worker::Shutdown`, a `shutdown_on` match, or one outside `StandardError`, such as a `NotImplementedError`. A `shutdown_on` match raises as a `Busybee::Worker::Shutdown` whose `cause` is your error, so expect the `Shutdown` and check its `cause`: an expectation that `PG::ConnectionBad` is raised won't match.

In a Rails app, `execute_worker` runs each job inside your app's executor, as a running worker does ([Each Job in Its Own Unit of Work](#each-job-in-its-own-unit-of-work)), so a `Current` attribute your example sets before the call doesn't reach `perform`, and may be cleared once it returns. Pass per-job data in the job's variables or headers, or on `job.context`. Transactional fixtures are unaffected: the job uses your example's connection and sees its rows.

### Passing Your Own Jobs

When you need so many variables or headers that passing them inline becomes unreadable, or you want to run several jobs through one worker, build them first and pass them in. `execute_worker` hands back what you gave it:

```ruby
job = build_test_job(variables: { order_id: create(:order).id })
execute_worker(ProcessOrderWorker, job: job)   # => job
expect(job).to be_complete

client = build_test_client
jobs = Array.new(3) { build_test_job(client: client, variables: { order_id: create(:order).id }) }
execute_worker(ProcessOrderWorker, jobs: jobs) # => jobs, run in order
```

Jobs run by one worker go through one client, so build a batch on a shared `build_test_client`. Pass exactly one of `job:`, `jobs:`, or `build_test_job` keywords.

### Which Hooks Fire

Every [hook](hooks.md) you register fires under `execute_worker`, at every level: the worker's own lifecycle, each job's lifecycle, the `perform` hooks, and the call hooks for every call the job makes. That is what lets you test them. When a spec is about your worker's logic and your monitoring hooks would only get in the way, subtract them with `without_busybee_hooks`, naming the word in the hooks' names:

```ruby
without_busybee_hooks(:worker, :call) do
  execute_worker(ProcessOrderWorker, variables: { order_id: order.id })
end
```

The words are `:perform`, `:job`, `:worker` and `:call`, plus `:all`. Blocks nest, and whatever you name stays silenced until the block ends.

To subtract for a whole file or group, use metadata instead. The innermost setting wins, so an example can restore everything with an empty list:

```ruby
RSpec.describe ProcessOrderWorker, :busybee, without_busybee_hooks: %i[job worker call] do
  it "fires only the perform hooks" do
    # ...
  end

  it "fires everything", without_busybee_hooks: [] do
    # ...
  end
end

# Or for every worker spec, in rails_helper.rb:
RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/workers/}) do |metadata|
    metadata[:without_busybee_hooks] ||= %i[job worker call]
  end
end
```

`without_busybee_hooks(:job, :worker, :call)` keeps your `before_perform` / `around_perform` / `after_perform` hooks in the run, so middleware such as a transaction around `perform` still applies.

To put a hook under test on its own, without running a worker, fire its moment with `fire_busybee_hooks`; see [Testing Your Hooks](hooks.md#testing-your-hooks).

### Holding the Worker Open

To test the worker lifecycle itself, build the worker yourself. `build_test_worker` fires nothing; `start` fires `on_worker_started`; `stop!` fires the three closing moments. A test worker stopped before it starts fires none of them and logs `Stopped <Worker> before it started (<reason>)` instead. In between, `execute_worker` runs jobs through it without touching the worker's own hooks:

```ruby
worker = start_test_worker(ProcessOrderWorker)   # build_test_worker(...).start
execute_worker(worker, variables: { order_id: order.id })
expect(MyMonitor.status_of(ProcessOrderWorker)).to eq(:running)

worker.stop!
expect(MyMonitor.status_of(ProcessOrderWorker)).to eq(:shutdown)
```

Jobs you build for a held worker must use its client: `build_test_job(client: worker.client)`. The test worker has no transport behind it, so it reports no `worker_mode`, its jobs no `source`, and a hook filtered on either doesn't fire.

`build_test_job` returns a real `Busybee::Job` (a genuine `ActivatedJob` protobuf, so it validates its own field types), backed by a real client whose transport is in-process. Lifecycle operations (`complete!`, `fail!`, `throw_bpmn_error!`) run the full client path and touch no network.

Because the client is real rather than a double, your **call hooks fire** whenever the job makes a call, even outside `execute_worker`:

```ruby
it "records the completion" do
  client = build_test_client
  job = build_test_job(key: 4242, client: client)

  job.complete!(status: "shipped")

  expect(client.received(:complete_job).map(&:jobKey)).to eq([4242])
end
```

#### Building the Other Carriers

Hooks receive a `Worker::Status` or a `Client::Call` rather than a `Job`, and those have builders too. Each builds what production builds, so the projections a hook reads (`context_tags`, `logging_context`) are *computed*; a hand-written double would freeze your belief about them into the assertion and stay green when the contract moved.

```ruby
status = build_test_worker_status(worker_class: ShipOrderWorker, total_job_count: 7)
call   = build_test_call(:complete_job, job: build_test_job(key: 42))
```

`build_test_job` also composes with them, and can hand back a job that already resolved. Given a `worker_class:`, the job takes that worker's type unless you pass `type:`, so a hook filtered on `job_type:` sees it as it would in production:

```ruby
job = build_test_job(worker_class: ShipOrderWorker, worker_status: status,
                     source: :stream, buffered: true, status: :complete)
```

A job built with `status: :failed` carries an exception, as one whose `perform` raised does: a `RuntimeError` reading "test failure" unless you pass your own with `error:`. `error:` also works with `status: :error`, where the BPMN error code is derived from the exception's class:

```ruby
job = build_test_job(worker_class: ShipOrderWorker, status: :failed,
                     error: Net::ReadTimeout.new("carrier API"))
job.error_class # => Net::ReadTimeout
```

Fixture construction never fires your hooks, so building one of these cannot pollute what the example is about to observe.

#### Programming Failures

`build_test_client` takes a handler per RPC. The block **is** the handler, so return a response message for success and raise a `GRPC::BadStatus` subclass for a failure:

```ruby
it "copes when the broker rejects the completion" do
  client = build_test_client
  client.on(:complete_job) { raise GRPC::Internal, "storage unavailable" }

  job = build_test_job(client: client)
  # ...
end
```

Every call busybee makes, except opening a job stream, succeeds until you program it, with an empty response: `start_instance` returns `0`, `deploy_process` returns `{}`.

### Worker Testing Matchers

For more expressive assertions, Busybee provides three RSpec matchers that combine execution and verification in a single expectation.

Each expectation in the examples below is an alternative to the others. A matcher runs the worker on the job you pass, and a job resolves only once, so a second expectation on the same job raises `ArgumentError` (`job … already resolved`): build a fresh job for each, as [Testing Best Practices](#testing-best-practices) does with `let`.

#### `complete_job`

Asserts that a worker completes the job successfully:

```ruby
job = build_test_job(variables: { order_id: order.id })

# Just assert completion
expect(ProcessOrderWorker).to complete_job(job)

# Assert completion with specific output variables
expect(ProcessOrderWorker).to complete_job(job)
  .with_vars(confirmation_number: "ORD-123")

# Assert completion with no output variables
expect(NotifyCustomerWorker).to complete_job(job).with_no_vars

# Works with RSpec composable matchers
expect(ProcessOrderWorker).to complete_job(job)
  .with_vars(hash_including(confirmation_number: a_string_starting_with("ORD-")))
```

#### `fail_job`

Asserts that a worker fails the job. Optionally match the error class and/or message, using the same argument forms as RSpec's `raise_error`:

```ruby
job = build_test_job(variables: { order_id: "nonexistent" })

# Just assert failure
expect(ProcessOrderWorker).to fail_job(job)

# Match error class
expect(ProcessOrderWorker).to fail_job(job)
  .with_error(ActiveRecord::RecordNotFound)

# Match error class and message pattern
expect(ProcessOrderWorker).to fail_job(job)
  .with_error(ActiveRecord::RecordNotFound, /Couldn't find Order/)

# Match message only
expect(ProcessOrderWorker).to fail_job(job)
  .with_error(/not found/)
```

#### `throw_bpmn_error_on`

Asserts that a worker throws a [BPMN error](https://docs.camunda.io/docs/components/modeler/bpmn/error-events/). Remember, BPMN errors are a workflow control-flow concept, distinct from a Ruby exception. When your worker throws a BPMN error, it signals to the process instance that a known business condition occurred, and the workflow definition decides what happens next.

```ruby
job = build_test_job(variables: { order_id: expired_order.id })

# Just assert a BPMN error was thrown
expect(ProcessOrderWorker).to throw_bpmn_error_on(job)

# Match error code (symbol form - converted to uppercase)
expect(ProcessOrderWorker).to throw_bpmn_error_on(job)
  .with_code(:order_expired)  # matches code "ORDER_EXPIRED"

# Match error code and message
expect(ProcessOrderWorker).to throw_bpmn_error_on(job)
  .with_code(:order_expired, message: /has expired/)

# Match code from exception class (MyApp::OrderExpired -> "MY_APP_ORDER_EXPIRED")
expect(ProcessOrderWorker).to throw_bpmn_error_on(job)
  .with_code(MyApp::OrderExpired)
```

### Testing Best Practices

One recommended pattern is to compose `build_test_job` using RSpec's `let` blocks, then reuse the job in different contexts while adjusting / overriding the individual parameters. Provided that the `let` blocks themselves do not become unwieldy, this can be a powerful and elegant pattern:

```ruby
RSpec.describe ProcessOrderWorker, :busybee do
  # There could potentially be many more variables, and/or some headers, but we show just one for clarity:
  let(:job) { build_test_job(variables: variables) }
  let(:variables) { { order_id: order_id } }

  let(:order) { create :order } # e.g. FactoryBot or similar fixture setup
  let(:order_id) { order.id }

  context "with a valid order" do
    it "processes the order normally" do
      expect(described_class).to complete_job(job).with_vars(confirmation_number: /[A-Z]{6}/)
    end
  end

  # Now we can override just the fixture object while reusing the rest of the job setup:
  context "with an order without sufficient funds" do
    let(:order) { create :order, :insufficient_funds } # e.g. a FactoryBot trait or similar

    it "throws a BPMN error so the workflow can branch" do
      expect(described_class).to throw_bpmn_error_on(job).with_code("INSUFFICIENT_FUNDS")
    end
  end

  # Or we can override just the variable's value itself, and bypass the fixture entirely:
  context "when the order is not found" do
    let(:order_id) { SecureRandom.uuid }

    it "fails and reports the error" do
      expect(described_class).to fail_job(job).with_error(ActiveRecord::RecordNotFound)
    end
  end

  # Or even override the entire set of variables:
  context "when a workflow does not pass the expected set of variables" do
    let(:variables) { {} }

    it "fails input validation, alerting us to the problem" do
      expect(described_class).to fail_job(job).with_error(Busybee::MissingInput)
    end
  end
end
```

For more realistic examples, see the [demo app's worker specs](../spec/demo/spec/workers/).
