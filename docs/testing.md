# Testing BPMN Workflows

Busybee provides RSpec helpers and matchers for testing BPMN workflows against a running Zeebe instance. This testing module lets you deploy processes, create instances, activate jobs, and verify that your workflow definitions route work correctly.

This document covers **workflow-level testing**: verifying that your BPMN process definitions behave as expected. If you're looking to **unit test your worker classes** (the Ruby code that handles individual jobs), see [Workers: Testing Workers](workers.md#testing-workers). The two complement each other: workflow tests verify the orchestration, worker tests verify the business logic.

## Installation

Add busybee to your `Gemfile` test group:

```ruby
group :test do
  gem "busybee", "~> 0.4.0"
end
```

Then run:

```bash
bundle install
```

## Setup

In your `spec/spec_helper.rb` or `rails_helper.rb`, require the testing module after RSpec:

```ruby
require "rspec"
require "busybee/testing"
```

In a Rails app, the order doesn't matter: your `config.x.busybee` settings apply once Rails boots, whether `busybee/testing` or Rails is required first.

### Opting In

Busybee's helpers and matchers go only where you ask for them, so names like `execute_worker`, `build_test_job` or `complete_job` never meet a helper of your own with the same name. Tag a group, or a single example, with `:busybee`:

```ruby
RSpec.describe "Order Fulfillment", :busybee do
  # deploy_process, activate_job, execute_worker, ... are all available here
end
```

To opt in a whole directory, derive the tag from the file path in your spec helper:

```ruby
RSpec.configure do |config|
  config.define_derived_metadata(file_path: %r{/spec/workflows/}) do |metadata|
    metadata[:busybee] = true
  end
end
```

Or, if nothing in your suite shares their names, include them everywhere in one line:

```ruby
RSpec.configure { |config| config.include Busybee::Testing::Helpers }
```

`Busybee::Testing::Helpers` carries the matchers too, so the same line works inside a single group as `include Busybee::Testing::Helpers`.

## Configuration

Configure the Zeebe connection. Busybee reads from environment variables by default, or you can configure explicitly:

```ruby
# Use environment variables (recommended)
# CLUSTER_ADDRESS=localhost:26500

# Or configure explicitly
Busybee.configure do |config|
  config.cluster_address = "localhost:26500"
end
```

Job activation waits default to `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS` (5 seconds), the harness's own value, not your application's. Override it per call when an example wants something different:

```ruby
job = activate_job("my-task", timeout: 2000)
jobs = activate_jobs("my-task", max_jobs: 5, timeout: 2.seconds)
```

See [The Harness Picks Its Own Timings](#the-harness-picks-its-own-timings) for every default.

For authenticated cluster connections (TLS, OAuth, Camunda Cloud), configure credentials via `Busybee.configure` in your Rails `config/environments/test.rb` or equivalent. See [Providing Credentials](client.md#providing-credentials) for details.

### A Note on Units

One parameter name in Busybee means seconds: **`wait:`**. It appears only on the helpers that pause your test process: [`assert_process_completed!`](#assert_process_completedwait-025) and [`zeebe_available?`](#zeebe_availablewait-5).

Everything else, here and throughout the gem, is a [duration](configuration.md#how-busybee-reads-durations): a bare number means milliseconds, and an `ActiveSupport::Duration` works anywhere. That includes the helpers sitting right next to those two: `activate_job(timeout:)` and `publish_message(ttl:)` both set real Zeebe duration fields, so they read like every other duration in the gem.

### The Harness Picks Its Own Timings

Those durations have defaults, and the defaults belong to the harness rather than to your application's configuration:

| Helper | Default | Constant |
|--------|---------|----------|
| `activate_job` / `activate_jobs`, `timeout:` | 5 s | `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS` |
| the lock an activated job holds | 30 s | `Busybee::Testing::ACTIVATE_JOB_LOCK_MS` |
| `publish_message`, `ttl:` | 5 s | `Busybee::Testing::PUBLISH_MESSAGE_TTL_MS` |
| how long a [foreign job](#jobs-from-other-process-instances) sits out after being handed back | 250 ms per job refused so far in that activation | `Busybee::Testing::FOREIGN_JOB_BACKOFF_MS` |
| ... at most | 2 s | `Busybee::Testing::FOREIGN_JOB_MAX_BACKOFF_MS` |

These helpers don't read `Busybee.default_polling_request_timeout`, `Busybee.default_job_timeout`, or `Busybee.default_message_ttl`, so the values you size for production never slow your suite, and your test environment needs no overrides.

The defaults assume a job the engine produces in well under a second. Pass `timeout:` or `ttl:` explicitly when a particular example needs something different.

`activate_job` and `activate_jobs` do their waiting through the gateway's long polling, which is on by default: with it turned off, an empty poll comes back at once, so they stop waiting within milliseconds whatever `timeout:` says, and `not_to have_available_jobs` passes without having waited.

## Helper Methods

### Process Deployment

#### `deploy_process(path, uniquify: nil)`

Deploys a BPMN file to Zeebe.

**Parameters:**
- `path` (String) - Path to BPMN file, named `.bpmn` or `.xml`; any other path raises `ArgumentError` before anything is deployed
- `uniquify` (nil, true, String) - Uniquification strategy:
  - `nil` (default) - Deploy with original process ID from BPMN
  - `true` - Auto-generate unique process ID like `test-process-abc123`
  - String - Use custom process ID

**Returns:** Hash with `:process` (GRPC metadata) and `:process_id` (String)

**Examples:**

```ruby
# Deploy with original process ID (most common)
result = deploy_process("spec/fixtures/order_process.bpmn")
result[:process_id] #=> "order-fulfillment" (from BPMN file)

# Deploy with auto-generated unique ID (for test isolation)
result = deploy_process("spec/fixtures/order_process.bpmn", uniquify: true)
result[:process_id] #=> "test-process-a1b2c3d4"

# Deploy with custom ID
result = deploy_process("spec/fixtures/order_process.bpmn", uniquify: "my-test-order-process")
result[:process_id] #=> "my-test-order-process"
```

### Process Instance Management

#### `with_process_instance(process_id, variables = {})`

Creates a process instance, yields its key, and automatically cancels it when the block exits. This ensures cleanup even if tests fail. Blocks nest: each cancels its own instance, and once an inner block ends, the enclosing block's instance is the current one again. Inside the block, the activation helpers work only this instance's jobs; see [Workflow Test Isolation](#workflow-test-isolation).

**Parameters:**
- `process_id` (String) - BPMN process ID
- `variables` (Hash) - Initial process variables (optional)

**Yields:** Integer process instance key

**Examples:**

```ruby
with_process_instance("order-fulfillment") do |key|
  # Test process behavior
  # Instance is automatically canceled after block
end

# With initial variables
with_process_instance("order-fulfillment", order_id: "12345", items: 3) do |key|
  job = activate_job("prepare-shipment")
  expect(job.variables["order_id"]).to eq("12345")
end
```

#### `process_instance_key`

Returns the current process instance key: the innermost `with_process_instance` block's. Outside every block, `nil`.

**Returns:** Integer or nil

```ruby
with_process_instance("my-process") do
  puts process_instance_key #=> 2251799813685255
end
```

#### `last_process_instance_key`

Returns the process instance key from the most recently completed `with_process_instance` call. Useful for debugging test failures by correlating with ElasticSearch/Operate data.

**Returns:** Integer or nil

```ruby
it "processes order" do
  with_process_instance("order-fulfillment") { ... }
end

after do
  puts "Failed process instance: #{last_process_instance_key}" if last_process_instance_key
end
```

#### `with_activated_job_instance(job_type)`

Activates a job, yields it, and automatically completes it when the block exits. Must be called within a `with_process_instance` block. This ensures cleanup even if tests fail.

**Parameters:**
- `job_type` (String) - Job type to activate

**Yields:** `ActivatedJob` instance

**Note:** If the job is already completed or failed within the block, the cleanup completion is silently ignored.

**Examples:**

```ruby
with_process_instance("order-fulfillment") do
  with_activated_job_instance("process-order") do |job|
    # Test job without worrying about cleanup
    expect(job.variables["order_id"]).to eq("123")
    job.update_retries(5)
    # Job is automatically completed after block
  end
end

# Test that completes the job explicitly
with_process_instance("order-fulfillment") do
  with_activated_job_instance("process-order") do |job|
    job.mark_completed(result: "success")
    # Cleanup completion is safely ignored since job already completed
  end
end
```

### Job Activation

#### `activate_job(type, timeout: nil)`

Activates a single job of the specified type. Raises `Busybee::Testing::NoJobsAvailable` if no job is available; its former name, `NoJobAvailable`, still works. Inside `with_process_instance`, a job of any other process instance is handed back and the wait goes on; see [Jobs From Other Process Instances](#jobs-from-other-process-instances).

**Parameters:**
- `type` (String) - Job type to activate
- `timeout` (Integer, ActiveSupport::Duration, optional) - How long to wait for a job. Defaults to `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS` (5,000ms); see [The Harness Picks Its Own Timings](#the-harness-picks-its-own-timings)

**Returns:** `ActivatedJob` instance

**Raises:** `NoJobsAvailable` if no matching job found

**Example:**

```ruby
job = activate_job("process-payment")
expect(job.variables["amount"]).to eq(99.99)
job.mark_completed(payment_status: "success")

# With custom timeout for faster cleanup loops
job = activate_job("process-order", timeout: 100)
```

#### `activate_jobs(type, expected: nil, max_jobs: nil, timeout: nil)`

Activates several jobs of one type, once, when you call it, and returns them as an Array. Inside `with_process_instance`, it hands back other process instances' jobs and counts only its own, as `activate_job` does. Pass exactly one of `expected:` or `max_jobs:`. The two are mirror images:

- **`expected: N` fails when there aren't at least N available.** It waits until N jobs are in hand, and raises `NoJobsAvailable`, saying how many arrived, if the wait runs out first. Use it when the step you're testing should have created N jobs, such as one for each element of a parallel multi-instance collection.
- **`max_jobs: N` succeeds even when there are fewer than N available.** It returns as soon as any jobs are waiting, up to N, and returns fewer, or none, without complaint.

`expected:` asks the engine only for the jobs it still needs, so it returns exactly N, and any more stay in the engine, unactivated. See [Checking That No More Are Waiting](#checking-that-no-more-are-waiting).

Every job `activate_jobs` returns is activated and locked, even if you use only the first. Reading the result again never activates more. When `expected:` raises, the jobs it had activated stay locked until `with_process_instance` cancels their instance or, outside a block, until their lock lapses.

**Parameters:**
- `type` (String) - Job type to activate
- `expected` (Integer) - How many jobs to wait for. Must be positive
- `max_jobs` (Integer) - The most jobs to activate. Must be positive
- `timeout` (Integer, ActiveSupport::Duration, optional) - How long to wait for jobs. Defaults to `Busybee::Testing::ACTIVATE_JOB_TIMEOUT_MS` (5,000ms); see [The Harness Picks Its Own Timings](#the-harness-picks-its-own-timings)

**Returns:** Array of `ActivatedJob` instances

**Raises:** `NoJobsAvailable` if fewer than `expected` jobs are in hand when the wait runs out. `ArgumentError` unless you pass exactly one of `expected:` or `max_jobs:`, as a positive Integer

**Example:**

```ruby
activate_job("load-order-shipments").and_complete(shipments: shipments)

jobs = activate_jobs("pick-and-pack", expected: 2)
expect(jobs.map { |job| job.variables["shipment_id"] }).to contain_exactly("ship-1", "ship-2")
jobs.each(&:mark_completed)

# Whatever is waiting, up to five
activate_jobs("send-notification", max_jobs: 5).each do |job|
  job.mark_completed(sent_at: Time.now.iso8601)
end
```

##### Checking That No More Are Waiting

`expected:` can't tell you that more jobs are waiting than you expected, since it never asks for them. To check, follow it with [`have_available_jobs`](#have_available_jobs):

```ruby
jobs = activate_jobs("pick-and-pack", expected: 2)
expect { activate_job("pick-and-pack") }.not_to have_available_jobs
```

A check that nothing is there has to wait out its whole timeout, 5 seconds by default. That's the typical form, and it gives a late job the longest chance to show up.

Pass a shorter `timeout:` when no further job can still be on the way. The jobs of a parallel multi-instance, for example, come from one quick burst, so any more than you expected follow within moments of the ones you hold:

```ruby
expect { activate_job("pick-and-pack", timeout: 1_000) }.not_to have_available_jobs
```

A short check passes falsely if a job arrives after it ends, so keep the default when a job could still come from somewhere slower, such as a branch that's still running, a message or a timer.

`timeout: 0` isn't the shortest wait: it asks the engine for its own default, about 10 seconds with nothing waiting, and `expected:` polls only once under it, so a job arriving after the first response counts as missing. For one poll with no wait at all, pass `timeout: -1`.

### Message Publishing

#### `publish_message(name, correlation_key:, vars: {}, ttl: nil)`

Publishes a message to Zeebe to trigger message intermediate catch events or message start events.

**Parameters:**
- `name` (String) - Message name matching BPMN definition
- `correlation_key` (String) - Key to correlate message with process instance
- `vars` (Hash) - Message payload variables (optional, default: `{}`)
- `ttl` (Integer, ActiveSupport::Duration, optional) - Message time-to-live. Omitted or `nil`, defaults to `Busybee::Testing::PUBLISH_MESSAGE_TTL_MS` (5,000ms); see [The Harness Picks Its Own Timings](#the-harness-picks-its-own-timings)

**Example:**

```ruby
# Process waiting for message with correlation
with_process_instance("approval-workflow", request_id: "req-123") do
  publish_message(
    "approval-granted",
    correlation_key: "req-123",
    vars: { approved_by: "manager", approved_at: Time.now.iso8601 }
  )

  assert_process_completed!
end
```

### Variable Management

#### `set_variables(scope_key, variables, local: false)`

Sets variables on a process scope (process instance or element instance).

**Parameters:**
- `scope_key` (Integer) - Element instance key
- `variables` (Hash) - Variables to set
- `local` (Boolean) - Whether variables are local to scope (default: `false`, as on `Busybee::Client#set_variables`)

**Example:**

```ruby
with_process_instance("data-processing") do |key|
  set_variables(key, { processed_count: 100, status: "in_progress" })

  job = activate_job("validate-data")
  expect(job.variables["processed_count"]).to eq(100)
end
```

### Process Completion

#### `assert_process_completed!(wait: 0.25)`

Asserts that the current process instance is no longer running. Useful for verifying end-to-end workflow execution.

It checks by canceling: after `wait`, it asks the engine to cancel the instance, and passes when the engine has no running instance to cancel. So a check that fails has canceled the instance, and a second check on it passes. An instance that ended some other way, canceled by the code under test, say, passes as well.

**Parameters:**
- `wait` (Numeric) - Seconds to wait before checking (default: `0.25`). See [A Note on Units](#a-note-on-units)

**Raises:** `ProcessStillRunning` if the process instance is still running. `NoCurrentProcessInstance` if called outside `with_process_instance`, where there is no instance to check

**Example:**

```ruby
with_process_instance("simple-workflow") do
  job = activate_job("single-task")
  job.mark_completed

  assert_process_completed! # passes once the instance has ended
end
```

### Zeebe Availability

#### `zeebe_available?(wait: 5)`

Checks if Zeebe is available and responsive.

**Parameters:**
- `wait` (Numeric) - Seconds to allow for the check (default: `5`). See [A Note on Units](#a-note-on-units)

**Returns:** Boolean

**Example:**

```ruby
before(:all) do
  skip "Zeebe not running" unless zeebe_available?
end
```

## ActivatedJob API

The `ActivatedJob` class wraps Zeebe's GRPC job response with a fluent API for testing.

### Accessors

```ruby
job = activate_job("my-task")

job.key                    #=> 2251799813685263 (job key)
job.process_instance_key   #=> 2251799813685255 (process instance key)
job.variables              #=> {"order_id" => "123", "total" => 99.99}
job.headers                #=> {"priority" => "high"}
job.retries                #=> 3
job.process_instance_business_id #=> "ORD-123", or nil without one (Camunda 8.10+)
```

#### Variables and Headers

The `variables` and `headers` accessors return frozen `HashWithIndifferentAccess` objects with method-style access:

```ruby
job = activate_job("my-task")

# Indifferent access - use symbol or string keys interchangeably
job.variables[:order_id]     #=> "123"
job.variables["order_id"]    #=> "123"

# Method-style access - access keys as methods
job.variables.order_id       #=> "123"
job.variables.total          #=> 99.99

# Works with camelCase keys from Zeebe (snake_case methods)
# If Zeebe sends {"customerId": "abc"}, access via:
job.variables.customer_id    #=> "abc"

# Nested hashes also support method access
job.variables.order.line_items.first.product_name

# Variables are frozen (immutable) to prevent accidental modification
job.variables[:foo] = "bar"  #=> raises FrozenError
```

This matches the behavior of `Busybee::Job` used in production code, making it easy to write tests that mirror real job handling.

### Expectation Methods

These methods verify job state and return `self` for chaining:

#### `expect_variables(expected)`

Asserts that job variables include the expected key-value pairs. A value may be a Regexp or any RSpec matcher, for a variable whose exact value the test can't know.

**Parameters:**
- `expected` (Hash) - Expected variable subset (symbol or string keys)

**Returns:** self

**Raises:** `RSpec::Expectations::ExpectationNotMetError` if not matched

```ruby
job.expect_variables(order_id: "123", total: 99.99)
  .and_complete

job.expect_variables(payment_id: /\Apay-/, charged_at: a_kind_of(String))
```

#### `expect_headers(expected)`

Asserts that job headers include the expected key-value pairs. Values may be matchers here too.

**Parameters:**
- `expected` (Hash) - Expected header subset (symbol or string keys)

**Returns:** self

**Raises:** `RSpec::Expectations::ExpectationNotMetError` if not matched

```ruby
job.expect_headers(priority: "high", batch_id: "batch-42")
  .and_complete
```

### Terminal Methods

These methods complete the job lifecycle. All return `self` for chaining.

#### `mark_completed(variables = {})`

Completes the job successfully with optional output variables.

**Alias:** `and_complete`

**Parameters:**
- `variables` (Hash) - Output variables to merge into process state

**Example:**

```ruby
job.mark_completed(payment_id: "pay-789", charged_amount: 99.99)

# Fluent chaining style
activate_job("process-payment")
  .expect_variables(amount: 99.99)
  .and_complete(payment_id: "pay-789")
```

#### `mark_failed(message = nil, retries: nil)`

Fails the job with an error message. While retries remain, the engine offers the job again at once.

**Alias:** `and_fail`

**Parameters:**
- `message` (String, nil) - Error message
- `retries` (Integer, nil) - Number of retries remaining. Defaults to one fewer than the job has, as `job.fail!` sends from a worker; pass `0` to raise an incident

**Example:**

```ruby
job.mark_failed("Payment gateway timeout", retries: 2)

# Fluent style
activate_job("external-api-call")
  .and_fail("Service unavailable", retries: 3)
```

#### `throw_error_event(code, message = nil)`

Throws a BPMN error event that can be caught by error boundary events.

**Alias:** `and_throw_error_event`

**Parameters:**
- `code` (String) - BPMN error code
- `message` (String, nil) - Error message

**Example:**

```ruby
job.throw_error_event("VALIDATION_FAILED", "Invalid order data")

# Fluent style
activate_job("validate-order")
  .and_throw_error_event("INVALID_ITEMS", "Item count mismatch")
```

#### `update_retries(count)`

Updates the job's retry count without completing or failing it.

**Parameters:**
- `count` (Integer) - New retry count

**Example:**

```ruby
job.update_retries(5)
```

#### `update_timeout(timeout)`

Changes how long the job stays locked, counted from now, without completing or failing it, and returns the job. It takes a [duration](configuration.md#how-busybee-reads-durations) and checks it as [`Client#update_job_timeout`](client.md#update_job_timeout) does: `nil`, zero, a negative or a non-numeric String raises `ArgumentError` before anything is sent.

**Parameters:**
- `timeout` (Integer, ActiveSupport::Duration, String) - New lock timeout; a bare number is milliseconds

**Example:**

```ruby
job.update_timeout(5.minutes)
```

#### `update_priority(priority)`

Changes the job's priority without completing or failing it, and returns the job. `job.priority` reads the priority the job was activated with. Both need Camunda 8.10+; on an older gateway the update raises `GRPC::Unimplemented` and `priority` reads `0`.

**Parameters:**
- `priority` (Integer) - New priority; a poll fetches higher-priority jobs first

**Example:**

```ruby
job = activate_job("ship-order")
expect(job.priority).to eq(50) # from the task's zeebe:jobPriorityDefinition
job.update_priority(100)
```

## RSpec Matchers

### `have_received_variables`

Matches activated jobs with expected variable values. As with `expect_variables`, a value may be a Regexp or any RSpec matcher.

**Example:**

```ruby
job = activate_job("my-task")
expect(job).to have_received_variables(order_id: "123")
expect(job).to have_received_variables("order_id" => "123", "total" => 99.99)
expect(job).to have_received_variables(payment_id: /\Apay-/, total: a_value > 0)
```

### `have_received_headers`

Matches activated jobs with expected header values, which may be matchers too.

**Example:**

```ruby
job = activate_job("my-task")
expect(job).to have_received_headers(priority: "high")
expect(job).to have_received_headers("workflow_version" => "2")
```

### `have_available_jobs`

Matcher to check if jobs are available for activation. Primarily used in negated form to verify that no jobs exist. A block that raises `NoJobsAvailable` or returns an empty Array counts as finding none. Under `activate_jobs(expected:)`, that raise can also mean too few arrived, with some of them activated, so use `activate_job` to check that nothing is waiting. Anything else the block raises, such as an unreachable gateway's error or a failed expectation, raises through the matcher in either form, so it fails the example.

**Aliases:** `have_an_available_job`

**Example:**

```ruby
# Verify jobs are available
expect { activate_job("process-order") }.to have_available_jobs

# More commonly: verify NO jobs are available (most common usage)
expect { activate_job("process-order") }.not_to have_available_jobs

# Use case: verify signal didn't create instances
Busybee::Client.new.broadcast_signal("non-existent-signal")
expect { activate_job("process-order") }.not_to have_an_available_job
```

See [Checking That No More Are Waiting](#checking-that-no-more-are-waiting) for its use after `activate_jobs(expected:)`, and for when a shorter `timeout:` is the better choice.

## Testing Errors

The testing helpers' own errors all inherit from `Busybee::Testing::Error`, a `StandardError` that isn't a `Busybee::Error`. It's never raised directly; it exists for `rescue Busybee::Testing::Error`.

| Error Class | Raised By |
|-------------|-----------|
| `Busybee::Testing::NoJobsAvailable` | `activate_job`, `with_activated_job_instance` and `activate_jobs(expected:)`, when the jobs asked for don't arrive. Its former name, `NoJobAvailable`, still works |
| `Busybee::Testing::ProcessStillRunning` | `assert_process_completed!`, when the process instance is still running |
| `Busybee::Testing::NoCurrentProcessInstance` | `assert_process_completed!`, outside `with_process_instance` |

Beyond these, a wrong call to a helper raises `ArgumentError`, and a gateway failure raises as its own `GRPC` error, unless the helper handles it, as `zeebe_available?` does by returning false.

## Complete Workflow Example

Here's a complete example testing an order fulfillment workflow:

```ruby
# spec/workflows/order_fulfillment_spec.rb
require "spec_helper"

RSpec.describe "Order Fulfillment Workflow", :busybee do
  let(:bpmn_path) { File.expand_path("../fixtures/order_fulfillment.bpmn", __dir__) }
  let(:process_id) { deploy_process(bpmn_path, uniquify: true)[:process_id] }
  let(:order_id) { SecureRandom.uuid }

  context "when order is approved" do
    it "processes payment and ships order" do
      with_process_instance(process_id, order_id: order_id, items_count: 3) do
        # Verify payment processing job
        activate_job("process-payment")
          .expect_variables(order_id: order_id, items_count: 3)
          .and_complete(payment_id: "pay-#{SecureRandom.hex(4)}", amount_charged: 149.99)

        # Verify shipment preparation
        activate_job("prepare-shipment")
          .expect_variables(order_id: order_id, payment_id: /^pay-/)
          .and_complete(tracking_number: "TRACK123", carrier: "FedEx")

        # Verify notification sent
        notification_job = activate_job("send-confirmation-email")
        expect(notification_job).to have_received_variables(
          order_id: order_id,
          tracking_number: "TRACK123"
        )
        notification_job.mark_completed(email_sent: true)

        # Assert workflow completed
        assert_process_completed!
      end
    end
  end

  context "when payment fails" do
    it "handles payment error and notifies customer" do
      with_process_instance(process_id, order_id: order_id, items_count: 2) do
        # Payment fails with error event
        activate_job("process-payment")
          .expect_variables(order_id: order_id)
          .and_throw_error_event("PAYMENT_DECLINED", "Insufficient funds")

        # Error boundary catches and triggers notification
        activate_job("send-payment-failed-email")
          .expect_variables(order_id: order_id)
          .and_complete

        assert_process_completed!
      end
    end
  end

  context "when shipment needs approval" do
    it "waits for approval message" do
      correlation_key = "approval-#{order_id}"

      with_process_instance(process_id, order_id: order_id, correlation_id: correlation_key) do
        # Complete initial jobs
        activate_job("process-payment").and_complete(payment_id: "pay-123")
        activate_job("check-shipment-requirements")
          .and_complete(requires_approval: true)

        # Process waits at message intermediate catch event
        # Publish approval message
        publish_message(
          "shipment-approved",
          correlation_key: correlation_key,
          vars: { approved_by: "manager@example.com", approved_at: Time.now.iso8601 }
        )

        # Verify shipment proceeds
        activate_job("prepare-shipment")
          .expect_variables(approved_by: "manager@example.com", requires_approval: true)
          .and_complete(tracking_number: "TRACK456")

        activate_job("send-confirmation-email").and_complete

        assert_process_completed!
      end
    end
  end
end
```

## Composing Shared Workflow Contexts

For complex workflows with many test scenarios, extract common setup into shared contexts:

```ruby
# spec/support/workflow_contexts.rb
RSpec.shared_context "deployed order workflow" do
  let(:bpmn_path) { File.expand_path("../../integration/fixtures/order_fulfillment.bpmn", __dir__) }
  let(:process_id) { deploy_process(bpmn_path, uniquify: true)[:process_id] }
  let(:order_id) { SecureRandom.uuid }
  let(:base_variables) { { order_id: order_id, customer_id: "cust-123" } }

  def complete_payment_step(payment_status: "success")
    activate_job("process-payment")
      .expect_variables(order_id: order_id)
      .and_complete(
        payment_id: "pay-#{SecureRandom.hex(4)}",
        payment_status: payment_status
      )
  end

  def complete_shipment_step
    activate_job("prepare-shipment")
      .and_complete(tracking_number: "TRACK#{rand(1000..9999)}")
  end
end

# Use in specs
RSpec.describe "Order edge cases", :busybee do
  include_context "deployed order workflow"

  it "handles partial shipments" do
    with_process_instance(process_id, base_variables.merge(partial_shipment: true)) do
      complete_payment_step
      complete_shipment_step
      # Additional steps...
      assert_process_completed!
    end
  end
end
```

## Workflow Test Isolation

A workflow test runs against a real engine, which every example shares and which outlives your test run. The helpers keep each example to its own process instance: they cancel what they start, and they work only the jobs of the instance they're in.

### What the Helpers Clean Up

- **Every instance `with_process_instance` starts** is canceled when its block ends, however it ends: passing, failing, raising, or as an inner block of a nested pair. Canceling an instance also cancels the child instances its call activities started, and none of their jobs can be activated afterwards.
- **A cancel that fails** (the broker is under pressure or unreachable, say) fails an example that otherwise passed, with the cancel's error. An example that had already failed keeps its own failure as the one reported, and busybee warns on stderr which instance was left running:

  ```
  [busybee] Failed to cancel process instance 2251799813685300 after the example failed; it is still running (GRPC::Unavailable: ...)
  ```

### Jobs From Other Process Instances

Job types are shared by every instance of every process deployed to the engine, and the engine hands out the oldest job of a type first. So inside `with_process_instance`, `activate_job`, `activate_jobs` and `with_activated_job_instance` work only the jobs of the block's own instance.

Any other job they're offered, such as one from an instance an interrupted run left behind, or from another test process on the same engine, is handed back to the engine unworked:

- **Its retries are untouched**, or one, if it had none left.
- **It sits out for a while**, so the engine offers the next job of the type: 250 ms for the first job an activation refuses (`FOREIGN_JOB_BACKOFF_MS`), 500 ms for the second, and so on up to 2 s (`FOREIGN_JOB_MAX_BACKOFF_MS`).

Meanwhile the helper keeps waiting for its own. If none arrives, `NoJobsAvailable` says what was handed back:

```
No job of type 'charge-card' available for process instance 2251799813685300. Handed back unworked: 1 job of another process instance (2251799813685291). To accept jobs of instances the example didn't start itself, such as a call activity's, tag it busybee_foreign_jobs: :accept
```

`activate_jobs` with `expected:` says the same when too few of its own arrive, starting `Expected 2 jobs of type 'charge-card' for process instance 2251799813685300, got 1`. With `max_jobs:`, it returns what it has, which may be nothing, and raises nothing.

Outside `with_process_instance`, nothing is handed back: there's no instance for a job to belong to.

#### Accepting Jobs of Instances Your Example Didn't Start

A call activity starts a child instance, and its jobs belong to the child, so they're handed back too. So are the jobs of an instance your example starts by publishing a message to a message start event. To work them, tag the group or example `busybee_foreign_jobs: :accept`:

```ruby
it "charges the card in the payment subprocess", busybee_foreign_jobs: :accept do
  with_process_instance(process_id, order_id: order_id) do
    activate_job("charge-card").expect_variables(order_id: order_id).and_complete
  end
end
```

Or accept them for a few steps only, with the block form:

```ruby
with_process_instance(process_id, order_id: order_id) do
  Busybee::Testing.accepting_foreign_jobs do
    activate_job("charge-card").and_complete
  end
end
```

`busybee_foreign_jobs: :refuse` puts an example inside an accepting group back to the default; the innermost tag wins.

busybee can't yet tell a child instance of your block's from any other instance, so under `:accept` the jobs of every instance are accepted, including one left behind by an interrupted run. Only the jobs of enclosing `with_process_instance` blocks are still handed back (see below).

#### Nested Blocks Sharing a Job Type

When an inner `with_process_instance` block activates a job type the enclosing block's instance also has a job waiting for, the enclosing instance's job is offered first, since it's older. The inner block hands it back, under either setting, and takes its own. The enclosing block's job is back within 2 s at most, usually a fraction of a second, and the enclosing block's next activation waits for it:

```ruby
with_process_instance(process_id) do |outer|
  with_process_instance(process_id) do |inner|
    activate_job("charge-card").and_complete # inner's job; outer's was handed back
  end
  activate_job("charge-card").and_complete   # outer's job
end
```

### What the Helpers Can't Clean Up

- **A run killed hard.** SIGKILL, or a second Ctrl-C (RSpec's forced quit), ends the process without running a single block's cleanup, so every instance it had started stays running in the engine, for good. A single Ctrl-C (RSpec finishes the current example first) or SIGTERM still cleans up. Later runs hand those leftovers' jobs back, but the instances stay, so after a killed run, restart the engine with its data cleared. Past a couple of hundred leftovers of one job type, an example's wait can run out before the engine has offered its own job.
- **A second test process on the same engine.** Its instances are live, not leftovers, and nothing in your process may cancel them. Handing back keeps each process from working the other's jobs, but not from taking them: a process waiting on a job type takes the other's job again each time its backoff lapses, which can delay the other's activations, or starve them until they end in `NoJobsAvailable`. Under `:accept`, they work each other's jobs outright. Run one test process per engine, or give each parallel process its own.
- **Instances you start yourself**, with `publish_message` to a message start event, `Busybee::Client#start_instance`, a timer start event, or code under test. busybee never learns their keys, so cancel them yourself.
- **What `uniquify: true` doesn't isolate.** It gives each deployment its own process id, and nothing else: job types, message names and signals stay shared. Every deployed copy also keeps its start event subscriptions, so with `deploy_process(bpmn_path, uniquify: true)` in a `let`, each example adds another copy, and one `publish_message` to a message start event starts an instance of every copy deployed so far, none of which any block cancels.

## Testing Best Practices

### 1. Use Unique Process IDs per Deployment

`uniquify: true` gives each deployment its own process id, so an example's `with_process_instance` starts exactly the definition it deployed, even when other specs deploy a different version of the same file:

```ruby
# Each example deploys, and starts, its own copy
let(:process_id) { deploy_process(bpmn_path, uniquify: true)[:process_id] }

# Shared: a spec deploying a changed copy of this file changes which version the others start
before(:all) { @process_id = deploy_process(bpmn_path)[:process_id] }
```

It leaves job types and message names shared; see [What the Helpers Can't Clean Up](#what-the-helpers-cant-clean-up).

### 2. Always Clean Up Process Instances

Use `with_process_instance` which automatically cancels instances:

```ruby
# Good: Automatic cleanup
with_process_instance(process_id) do |key|
  # test code
end

# Avoid: Manual instance management
client = Busybee::Client.new
key = client.start_instance(process_id)
# ... test code ...
client.cancel_instance(key) # Easy to forget in error paths
```

### 3. Verify Job Variables Before Completing

Assert expected inputs before completing jobs:

```ruby
# Good: fluent style, verify and complete in one chain
activate_job("send-email")
  .expect_variables(recipient: "user@example.com")
  .and_complete(sent_at: Time.now.iso8601)

# Also Good: separate verification and completion, useful when you need to
# activate multiple jobs of the same type and distinguish between them
jobs = activate_jobs("send-comms", expected: 2)
  .group_by { |j| j.headers["medium"] }
  .transform_values(&:first)

expect(jobs["sms"]).to have_received_variables(template: "order_sms")
expect(jobs["email"]).to have_received_variables(template: "order_confirmation")
jobs.each_value(&:mark_completed)
```

## Troubleshooting

If you are running the entire Camunda Platform, you can debug your workflow by checking the Operate UI to inspect process state. The `last_process_instance_key` helper can be used to help you find the process instance in question.

### "Zeebe is not running"

Ensure Zeebe is started **and healthy** before running your tests.

### "No job of type 'my-task' available"

Common causes:
- Process instance hasn't reached that task yet
- Job type name doesn't match BPMN definition
- Job already activated by another worker
- Process completed or failed before reaching task

### "Expected 2 jobs of type 'my-task' ..., got 1"

`activate_jobs(expected:)` ran out its wait with too few jobs in hand. Common causes:
- The step created fewer jobs than you expected, such as a multi-instance over a shorter collection
- Your example already activated some of them
- The rest are still on the way: pass a longer `timeout:`
- The step creates its jobs one at a time, as a sequential multi-instance does, where each job exists only after the previous one completes. A longer `timeout:` won't help: activate and complete them one by one with `activate_job`

### "Handed back unworked: ... of another process instance"

`NoJobsAvailable` names jobs it handed back when the job it was offered belonged to a process instance other than the `with_process_instance` block's (see [Jobs From Other Process Instances](#jobs-from-other-process-instances)). Common causes:
- The job is a call activity's, or belongs to an instance your example started by message: tag the example `busybee_foreign_jobs: :accept`
- An interrupted run left instances running: restart the engine with its data cleared. With a couple of hundred or more of one job type, the example's own job may not be reached at all within the wait
- Another test process is using the same engine: give it its own

### "Process instance still running"

When `assert_process_completed!` fails:
- Verify all jobs were activated and completed
- Check for message intermediate catch events waiting for messages
- Look for timer events that haven't fired
- Use `last_process_instance_key` to find instance in Operate, where it shows as canceled: the failed check canceled it

### Variables Not Available in Job

Ensure variables are:
- Set in start variables: `with_process_instance(id, my_var: "value")`
- Returned from previous job: `job.mark_completed(output_var: "value")`
- Correctly I/O-mapped on each service task
