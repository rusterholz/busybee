# Gem Configuration

Busybee provides a flexible configuration system that adapts to different environments, from local development with Docker to production deployments with Camunda Cloud. Configuration can be set through Ruby code, environment variables, or Rails configuration, with sensible defaults that work out of the box.

This document covers gem-level settings: connection, credentials, logging, and operation defaults. For worker runtime configuration (CLI flags, YAML files, worker modes, and the config precedence chain), see [Workers: Running Workers](workers.md#running-workers).

## Quick Start

Most Busybee configuration is optional. The simplest setup requires no configuration at all for local development:

```ruby
# Connects to localhost:26500 with insecure credentials
client = Busybee::Client.new
```

For Camunda Cloud, set environment variables and Busybee auto-detects the credential type:

```bash
export CAMUNDA_CLIENT_ID="your-client-id"
export CAMUNDA_CLIENT_SECRET="your-client-secret"
export CAMUNDA_CLUSTER_ID="your-cluster-id"
export CAMUNDA_CLUSTER_REGION="bru-2"
```

```ruby
# Automatically uses Camunda Cloud credentials
client = Busybee::Client.new
```

For more control, use the configure block:

```ruby
Busybee.configure do |config|
  config.cluster_address = "zeebe.example.com:443"
  config.credential_type = :oauth
  config.logger = Logger.new($stdout)
  config.grpc_retry_enabled = true
end
```

## Configuration Methods

There are three ways to configure Busybee, which can be mixed as needed.

### Configure Block

The `Busybee.configure` block is the recommended approach for application setup:

```ruby
# config/initializers/busybee.rb
Busybee.configure do |config|
  config.cluster_address = ENV.fetch("ZEEBE_ADDRESS")
  config.credential_type = :oauth
  config.logger = Rails.logger
  config.log_format = :json
  config.grpc_retry_enabled = true
end
```

The same block is where you register [lifecycle hooks](hooks.md): `config.around_perform { ... }`, `config.after_call { ... }`, and friends live alongside the settings above.

### Direct Assignment

Configuration attributes can also be set directly:

```ruby
Busybee.cluster_address = "zeebe:26500"
Busybee.logger = Logger.new($stdout)
```

### Environment Variables

Several configuration options fall back to environment variables when not explicitly set:

| Attribute | Environment Variable | Notes |
|-----------|---------------------|-------|
| `cluster_address` | `CLUSTER_ADDRESS` | Falls back to `localhost:26500` |
| `credential_type` | `BUSYBEE_CREDENTIAL_TYPE` | One of: insecure, tls, oauth, camunda_cloud |
| `worker_name` | `BUSYBEE_WORKER_NAME` | Falls back to hostname |

An empty environment variable counts as unset, here and everywhere Busybee reads one.

Credential-specific environment variables are documented in [Client: Environment Variables](client.md#environment-variables).

## Configuration Reference

### Connection Settings

#### `cluster_address`

The Zeebe gateway address in `host:port` format.

| | |
|--|--|
| **Type** | String |
| **Default** | `"localhost:26500"` |
| **Env var** | `CLUSTER_ADDRESS` |

```ruby
Busybee.cluster_address = "zeebe.example.com:443"
```

#### `credential_type`

Explicitly selects the credential type. When set, Busybee uses this type to build Credentials rather than auto-detecting from the provided parameters.

| | |
|--|--|
| **Type** | Symbol |
| **Default** | `nil` (auto-detect) |
| **Env var** | `BUSYBEE_CREDENTIAL_TYPE` |
| **Valid values** | `:insecure`, `:tls`, `:oauth`, `:camunda_cloud`; any other raises `ArgumentError`. A bad `BUSYBEE_CREDENTIAL_TYPE` raises when busybee builds its first `Busybee::Client`: as the `busybee` command starts its workers, or in a Rails app, at the app's first client (at boot, if `config.x.busybee` sets credential parameters) |

```ruby
Busybee.credential_type = :oauth
```

See [Client: Providing Credentials](client.md#providing-credentials) for detailed credential configuration.

#### `credentials`

An explicit `Busybee::Credentials` object. When set, this is used directly rather than building credentials from parameters.

| | |
|--|--|
| **Type** | `Busybee::Credentials` |
| **Default** | `nil` |

```ruby
Busybee.credentials = Busybee::Credentials::TLS.new(
  cluster_address: "zeebe.example.com:443",
  certificate_file: "/path/to/ca.crt"
)
```

### Logging

#### `logger`

The logger instance for Busybee messages. Set it to `nil` to turn logging off: a logger you set yourself, `nil` included, is never replaced by a default.

| | |
|--|--|
| **Type** | Logger-compatible object |
| **Default** | `nil`; in a Rails app, `Rails.logger`; under the `busybee` command outside Rails, stdout at `info` |

The `busybee` command logs to stdout from its first line, at `info`, until your app supplies a logger: in a Rails app, `Rails.logger` takes over as Rails boots, and what Busybee logs before then reaches stdout. Under `log_format :json`, each of its lines is one bare JSON object; under `:text`, Ruby's standard logger line.

```ruby
Busybee.logger = Logger.new($stdout)
```

#### `log_format`

Controls log message formatting. Every line Busybee writes honors it, and every one starts with `[busybee]`.

| | |
|--|--|
| **Type** | Symbol |
| **Default** | `:text` |
| **Valid values** | `:text`, `:json`; any other raises `ArgumentError` |

**Text format** (default): the message names what it's about, and ends with the error when there is one, so each line reads on its own:
```
[busybee] Failed to complete ship_order job #2251799813685292, left to time out and be polled again (Busybee::GRPC::Error: GRPC call failed (connection lost))
```

**JSON format**: the same message, plus the `logging_context` of the job, worker or call the line concerns (see [Hooks: Metrics and Logs](hooks.md#metrics-and-logs-the-two-projections)), and the error as fields of its own:
```json
{"retries":3,"deadline":"2026-10-20T04:42:58.829Z","priority":0,"worker_name":"orders-worker-7d9f8","job_type":"ship_order","bpmn_process_id":"order_fulfillment","element_id":"ship","job_key":2251799813685292,"process_instance_key":2251799813685281,"source":"stream","worker_class":"ShipOrderWorker","buffered":true,"status":"ready","error_class":"Busybee::GRPC::Error","error_message":"GRPC call failed (connection lost)","activated_at":"2026-10-20T04:37:58.829Z","execution_started_at":"2026-10-20T04:37:58.836Z","perform_started_at":"2026-10-20T04:37:58.836Z","perform_finished_at":"2026-10-20T04:37:58.836Z","error_location":".../busybee/grpc/error.rb:27:in `wrap'","message":"[busybee] Failed to complete ship_order job #2251799813685292, left to time out and be polled again (Busybee::GRPC::Error: GRPC call failed (connection lost))","level":"warn","time":"2026-10-20T04:37:58.836Z"}
```

Besides warnings and errors, Busybee logs ordinary conditions at `info` (each worker's start and stop, and each job's completion, failure, BPMN error and handback) and each job's activation at `debug`. Set your logger's level to `warn` to quiet them.

Logging doesn't interrupt your workers: if your logger fails to write a line, Busybee carries on and prints `[busybee] Failed to log (<error>): <message>` to stderr instead, unless the failure is one the process can't recover from, such as running out of memory, which shuts the process down like any such failure would.

```ruby
Busybee.log_format = :json
```

### GRPC Retry

Busybee can automatically retry failed GRPC calls for transient errors. Retry is disabled by default.

#### `grpc_retry_enabled`

Whether to retry failed GRPC calls.

| | |
|--|--|
| **Type** | Boolean |
| **Default** | `false` |

```ruby
Busybee.grpc_retry_enabled = true
```

#### `grpc_retry_delay`

How long to wait before retrying a failed GRPC call.

| | |
|--|--|
| **Type** | A [duration](#how-busybee-reads-durations), `0` to retry at once; a negative raises `ArgumentError` |
| **Default** | `500` (half a second) |

```ruby
Busybee.grpc_retry_delay = 1000
Busybee.grpc_retry_delay = 1.second  # same
```

#### `grpc_retry_errors`

GRPC error classes that trigger a retry.

| | |
|--|--|
| **Type** | Array of GRPC error classes |
| **Default** | `[GRPC::Unavailable, GRPC::DeadlineExceeded, GRPC::ResourceExhausted]` |

```ruby
# Only retry on Unavailable
Busybee.grpc_retry_errors = [GRPC::Unavailable]
```

#### `backpressure_statuses`

The gRPC status codes that mean the Zeebe gateway is applying backpressure. When a job-activation call resolves to one of these, polling and hybrid workers back off (sleeping [`backpressure_delay`](workers.md#backpressure)) and retry the fetch.

Matching is by status *symbol* against the resolved call's gRPC status, so it is independent of which gRPC exception class the gateway raised.

| | |
|--|--|
| **Type** | Array of gRPC status symbols |
| **Default** | `[:resource_exhausted]` |

```ruby
# Back off on RESOURCE_EXHAUSTED and UNAVAILABLE
Busybee.backpressure_statuses = %i[resource_exhausted unavailable]
```

### GRPC Keepalive

HTTP/2 keepalive pings on the gRPC channel. Their purpose is the streaming worker's job-activation stream: it has no request deadline, so a transport that dies silently (a suspended host, a connection reset a proxy swallowed) would otherwise leave the worker blocked on the stream forever, healthy to a liveness probe but activating nothing. Keepalive pings detect the dead transport and surface it as a gateway error, and the worker stops with `gateway_error`: your orchestrator's restart is the reconnect (see [When the Gateway Goes Away](operating.md#when-the-gateway-goes-away)). Busybee's other calls, such as completing or failing a job, carry no deadline either, so keepalive is what ends a wait on a dead transport for them too. Either way, the wait ends within about one interval plus one timeout of the transport going silent: 65 seconds at the defaults. Enabled by default.

Both knobs take a [duration](#how-busybee-reads-durations); `nil` restores the default. Setting **both** to `false` disables keepalive; setting only one is an error.

#### `grpc_keepalive_interval`

The period between keepalive pings. Keep it above your gateway's minimum accepted ping interval (Zeebe's default is 30 seconds); pinging more often than the gateway permits makes it close the connection.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations), or `false` to disable; zero or less raises `ArgumentError` |
| **Default** | `45_000` (45 seconds) |

```ruby
Busybee.grpc_keepalive_interval = 60.seconds
```

#### `grpc_keepalive_timeout`

How long a ping waits for its acknowledgment before the transport is declared dead.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations), or `false` to disable; zero or less raises `ArgumentError` |
| **Default** | `20_000` (20 seconds) |

```ruby
# Disable keepalive entirely (both knobs must be false)
Busybee.grpc_keepalive_interval = false
Busybee.grpc_keepalive_timeout  = false
```

### Operation Defaults

#### How Busybee Reads Durations

Every setting that takes a length of time (here, in the [worker DSL](workers.md#mode-configuration-in-the-dsl), in YAML, and as an argument to a client call) reads its value the same way:

| You write | Busybee reads |
|--|--|
| `2_000` | 2,000 milliseconds |
| `2.seconds` | an `ActiveSupport::Duration`, in whatever unit you spell it |
| `"2000"` | 2,000 milliseconds, handy for values arriving from `ENV` |
| `0.5` | half a millisecond; fractions are kept, and truncated to whole milliseconds only when the value reaches the wire |

Spellings like `2.seconds` and `5.minutes` come from ActiveSupport's numeric core extension. Rails loads it for you; outside Rails, add `require "active_support/core_ext/numeric/time"` after `require "busybee"`.

**A bare number always means milliseconds.** That is the one thing to remember, and it is also the one thing that is easy to get wrong: `default_message_ttl = 30` is a message that expires in thirty *milliseconds*. Busybee watches for that mistake and says so:

```
[busybee] default_message_ttl: 30ms seems unusually small for this setting. Durations here are
milliseconds; if you meant 30 seconds, use 30000 or 30.seconds
```

For a value in a [YAML config file](workers.md#yaml-configuration), where `30.seconds` isn't available, it ends `if you meant 30 seconds, write 30000`.

The value is still applied (the warning advises, it doesn't override you), and it only appears for settings where a sub-second value is almost certainly a slip. Deliberately tiny values are left alone: a `0` a setting accepts (each setting's **Type** row says what it takes), `-1` for Zeebe's "answer immediately" in [`request_timeout`](workers.md#polling), and [`buffer_throttle`](workers.md#buffer-throttle), which takes sub-millisecond values, never warn.

**Each setting has a floor.** A negative duration raises `ArgumentError` everywhere except `request_timeout`, and so does `0` for a setting where it would mean a lease, a pause or a grace period of nothing: `job_timeout`, `backpressure_delay`, `max_poll_backoff`, both keepalive settings and `shutdown_wait_timeout`. A numeric String reads the same as the number, `"-1"` included.

Per-call arguments never warn: `publish_message(name, correlation_key: key, ttl: 50)` sets a 50ms TTL without comment.

#### `default_message_ttl`

Default time-to-live for published messages, in milliseconds. Individual `publish_message` calls can override this.

| | |
|--|--|
| **Type** | A [duration](#how-busybee-reads-durations), `0` for a message only an instance already waiting can receive; a negative raises `ArgumentError` |
| **Default** | `10_000` (10 seconds) |

```ruby
Busybee.default_message_ttl = 60_000  # 1 minute
```

#### `default_fail_job_backoff`

Default backoff time when failing a job, in milliseconds. Individual `fail_job` calls can override this.

| | |
|--|--|
| **Type** | A [duration](#how-busybee-reads-durations), `0` to make the job available again at once; a negative raises `ArgumentError` |
| **Default** | `5_000` (5 seconds) |

```ruby
Busybee.default_fail_job_backoff = 10_000  # 10 seconds
```

#### `default_polling_request_timeout`

Default timeout for job activation requests, in milliseconds. This controls how long the Zeebe gateway waits for jobs to become available before returning an empty response. Individual `with_each_job` calls can override this.

| | |
|--|--|
| **Type** | A [duration](#how-busybee-reads-durations); `0` asks for the gateway's own default, and a negative answers at once, without long-polling |
| **Default** | `60_000` (60 seconds) |

```ruby
Busybee.default_polling_request_timeout = 30_000   # 30 seconds
Busybee.default_polling_request_timeout = 30.seconds
```

#### `default_job_timeout`

Default lock timeout for activated jobs, in milliseconds. This controls how long a worker has to process a job before the lock expires and the job becomes available to other workers. Individual `with_each_job` and `open_job_stream` calls can override this.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations); zero or less raises `ArgumentError` |
| **Default** | `60_000` (60 seconds) |

```ruby
Busybee.default_job_timeout = 120_000   # 2 minutes
Busybee.default_job_timeout = 2.minutes
```

#### `worker_name`

Identifier for this worker instance, used in job activation. Useful for debugging which worker processed a job.

| | |
|--|--|
| **Type** | String |
| **Default** | Hostname (via `Socket.gethostname`) |
| **Env var** | `BUSYBEE_WORKER_NAME` |

```ruby
Busybee.worker_name = "worker-#{Process.pid}"
```

#### `shutdown_wait_timeout`

How long a worker's stop may take once the `perform` in progress has finished: your teardown hooks (`on_worker_stop_requested`, `on_worker_stopping`, `on_worker_shutdown`) and, on a streaming or hybrid worker, the thread reading the job stream, all within this one deadline. Busybee's own work handing back the jobs a worker never started doesn't count toward it; your hooks' time there does. A worker waiting on another thread's part of the stop carries on without it at the deadline, and the `busybee` command ends a stop still running then (see [Operating Busybee: What a Stop Waits For](operating.md#what-a-stop-waits-for)). One value serves every worker in the process: size it against your own code, your longest `perform` plus the slowest worker's teardown hooks, so a stop never has to cut a `perform` short (see [Sizing the Grace Period](operating.md#sizing-the-grace-period)). A top-level `shutdown_wait_timeout` in [YAML](workers.md#yaml-configuration) sets it too.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations); zero or less raises `ArgumentError` |
| **Default** | `20_000` (20 seconds) |

```ruby
Busybee.shutdown_wait_timeout = 10_000
```

See [Workers: Signal Handling](workers.md#signal-handling) for how a worker shuts down, and [Operating Busybee: Sizing the Grace Period](operating.md#sizing-the-grace-period) for how long it can take.

## Rails Integration

In a Rails app, Busybee loads a Railtie, whether busybee or Rails is required first. The Railtie:

1. Sets `Busybee.logger` to `Rails.logger`, unless you configured a logger before boot (`nil` included, which keeps logging off) or set `config.x.busybee.logger` (see "Logger behavior", below)
2. Applies each `config.x.busybee.*` setting you make, and leaves every other setting as it was; a blank value counts as unset (see [Available Railtie Settings](#available-railtie-settings) for the keys it reads)
3. Runs each job inside your app's executor, so it starts with fresh `Current` attributes and the query cache on (see [Workers: Each Job in Its Own Unit of Work](workers.md#each-job-in-its-own-unit-of-work))

### Basic Rails Setup

```ruby
# config/application.rb
module MyApp
  class Application < Rails::Application
    config.x.busybee.cluster_address = "zeebe.example.com:443"
    config.x.busybee.credential_type = :oauth
  end
end
```

### Environment-Specific Configuration

```ruby
# config/environments/development.rb
Rails.application.configure do
  config.x.busybee.cluster_address = "localhost:26500"
  # credential_type not set - defaults to :insecure for local development
end

# config/environments/production.rb
Rails.application.configure do
  config.x.busybee.cluster_address = ENV.fetch("ZEEBE_CLUSTER_ADDRESS")
  config.x.busybee.credential_type = :oauth
  config.x.busybee.grpc_retry_enabled = true
end
```

### Separate Initializer

The Railtie reads `config.x.busybee` while Rails boots, before your app's own initializers run, so set it in `config/application.rb` or `config/environments/*.rb`. In an initializer, configure Busybee directly:

```ruby
# config/initializers/busybee.rb
Busybee.configure do |config|
  config.cluster_address = ENV.fetch("ZEEBE_CLUSTER_ADDRESS", "localhost:26500")
  config.credential_type = Rails.env.production? ? :camunda_cloud : :insecure
  config.grpc_retry_enabled = Rails.env.production?
  config.default_message_ttl = 30_000
end
```

### Available Railtie Settings

All module-level configuration attributes can be set via `config.x.busybee.*`:

| Rails Config | Maps To |
|--------------|---------|
| `config.x.busybee.logger` | `Busybee.logger` |
| `config.x.busybee.log_format` | `Busybee.log_format` |
| `config.x.busybee.cluster_address` | `Busybee.cluster_address` |
| `config.x.busybee.credential_type` | `Busybee.credential_type` |
| `config.x.busybee.credentials` | `Busybee.credentials` |
| `config.x.busybee.worker_name` | `Busybee.worker_name` |
| `config.x.busybee.grpc_retry_enabled` | `Busybee.grpc_retry_enabled` |
| `config.x.busybee.grpc_retry_delay` | `Busybee.grpc_retry_delay` |
| `config.x.busybee.grpc_retry_errors` | `Busybee.grpc_retry_errors` |
| `config.x.busybee.grpc_keepalive_interval` | `Busybee.grpc_keepalive_interval` |
| `config.x.busybee.grpc_keepalive_timeout` | `Busybee.grpc_keepalive_timeout` |
| `config.x.busybee.default_message_ttl` | `Busybee.default_message_ttl` |
| `config.x.busybee.default_fail_job_backoff` | `Busybee.default_fail_job_backoff` |
| `config.x.busybee.default_polling_request_timeout` | `Busybee.default_polling_request_timeout` |
| `config.x.busybee.default_job_timeout` | `Busybee.default_job_timeout` |
| `config.x.busybee.default_worker_mode` | `Busybee.default_worker_mode` |
| `config.x.busybee.default_max_jobs` | `Busybee.default_max_jobs` |
| `config.x.busybee.default_max_poll_backoff` | `Busybee.default_max_poll_backoff` |
| `config.x.busybee.default_buffer` | `Busybee.default_buffer` |
| `config.x.busybee.default_buffer_throttle` | `Busybee.default_buffer_throttle` |
| `config.x.busybee.default_backpressure_delay` | `Busybee.default_backpressure_delay` |
| `config.x.busybee.shutdown_wait_timeout` | `Busybee.shutdown_wait_timeout` |
| `config.x.busybee.backpressure_statuses` | `Busybee.backpressure_statuses` |
| `config.x.busybee.default_input_required` | `Busybee.default_input_required` |
| `config.x.busybee.default_output_required` | `Busybee.default_output_required` |
| `config.x.busybee.default_strict_outputs` | `Busybee.default_strict_outputs` |
| `config.x.busybee.shutdown_on_errors` | `Busybee.shutdown_on_errors` |

The on/off settings (`grpc_retry_enabled`, `default_buffer`, `default_input_required`, `default_output_required`, `default_strict_outputs`) are off for `false` or `"false"` and on for any other value, so a `"false"` read from `ENV` turns one off.

**Credential configuration:**

In addition to `credential_type` and `credentials`, you can configure credential parameters directly. The Railtie builds a credentials object automatically when parameters are provided:

| Rails Config | Used By | Description |
|--------------|---------|-------------|
| `config.x.busybee.client_id` | OAuth, Camunda Cloud | OAuth client ID |
| `config.x.busybee.client_secret` | OAuth, Camunda Cloud | OAuth client secret |
| `config.x.busybee.cluster_id` | Camunda Cloud | Camunda Cloud cluster UUID |
| `config.x.busybee.region` | Camunda Cloud | Camunda Cloud region (e.g., `"bru-2"`) |
| `config.x.busybee.token_url` | OAuth | OAuth token endpoint URL |
| `config.x.busybee.audience` | OAuth | OAuth audience |
| `config.x.busybee.scope` | OAuth, Camunda Cloud | OAuth scope (optional) |
| `config.x.busybee.certificate_file` | TLS, OAuth | Path to CA certificate file |

Three approaches to credential configuration:

```ruby
# config/environments/production.rb
Rails.application.configure do
  # Option 1: Minimal - set credential_type, use ENV vars for secrets
  # (CAMUNDA_CLIENT_ID, CAMUNDA_CLIENT_SECRET, etc.)
  config.x.busybee.credential_type = :camunda_cloud

  # Option 2: Full config - use Rails encrypted credentials
  config.x.busybee.credential_type = :camunda_cloud
  config.x.busybee.client_id = Rails.application.credentials.zeebe[:client_id]
  config.x.busybee.client_secret = Rails.application.credentials.zeebe[:client_secret]
  config.x.busybee.cluster_id = Rails.application.credentials.zeebe[:cluster_id]
  config.x.busybee.region = "bru-2"

  # Option 3: Explicit credentials object
  config.x.busybee.credentials = Busybee::Credentials::OAuth.new(
    cluster_address: "zeebe.example.com:443",
    token_url: "https://auth.example.com/oauth/token",
    client_id: Rails.application.credentials.zeebe[:client_id],
    client_secret: Rails.application.credentials.zeebe[:client_secret],
    audience: "zeebe-api"
  )
end
```

When both `credential_type` and credential parameters are provided, Busybee builds the appropriate credentials object at Rails boot time. If only `credential_type` is set, credential parameters fall back to environment variables (see [Client: Environment Variables](client.md#environment-variables)).

**Logger behavior:**

- If not set, defaults to `Rails.logger`, unless a logger was configured before Rails booted, `nil` included
- Set to a custom logger to override
- Set to `true` to use `Rails.logger` in any case
- Set to `false` to disable logging entirely

**Unknown and renamed keys:**

The Railtie reads the keys in the settings table and the credential-parameter table above. Any other key stops the boot with an `ArgumentError` naming it, so a typo can't leave a setting on its default unnoticed:

```
Unrecognized key: config.x.busybee.cluster_adress
```

The three keys renamed in v0.4 log a warning naming the new key, and their value is not applied, so the setting stays on its default until you rename it:

```
[busybee] Ignoring config.x.busybee.default_job_lock_timeout (5 minutes): renamed to config.x.busybee.default_job_timeout
```

| Renamed key | Set instead |
|-------------|-------------|
| `config.x.busybee.default_job_lock_timeout` | `config.x.busybee.default_job_timeout` |
| `config.x.busybee.default_job_request_timeout` | `config.x.busybee.default_polling_request_timeout` |
| `config.x.busybee.grpc_retry_delay_ms` | `config.x.busybee.grpc_retry_delay` |

## Configuration Precedence

When resolving configuration values, Busybee follows this precedence (highest to lowest):

1. **Explicit parameter** - Values passed directly to methods (e.g., `Client.new(cluster_address: "...")`)
2. **Module or Rails configuration, whichever is written last** - Values set via `Busybee.configure` or direct assignment, and values from `config.x.busybee.*` (when Rails is present). The Railtie applies the keys you set while Rails boots, before `config/initializers/*` run, so `Busybee.configure` in an initializer overrides Rails configuration. A value set before boot (in `spec_helper.rb`, say) holds unless `config.x.busybee` sets the same key
3. **`busybee` command flags** - `--cluster-address`, `--worker-name` and `--log-format`, and the top-level `shutdown_wait_timeout` in its YAML. A flag counts only where your app sets nothing: a value your app configured before the command ran stands, and in a Rails app, which the command loads after applying its flags, Rails configuration or an initializer replaces the flag's. busybee logs when a flag gives way to a value set before it or in `config.x.busybee`. A `Busybee.credentials` object your app assigns keeps its own address over `--cluster-address`, and busybee logs that too
4. **Environment variables** - Fallback for supported options
5. **Defaults** - Built-in default values

One exception: when `config.x.busybee` sets any credential key, Busybee builds its credentials while Rails boots, and an initializer that changes the cluster address or credential settings afterward doesn't reach them. Assign `Busybee.credentials` instead.

For credential parameters specifically, see [Client: Cluster Address Resolution](client.md#cluster-address-resolution).

## Resetting Configuration

Configuration can be reset by setting attributes to `nil`:

```ruby
Busybee.cluster_address = nil  # Reverts to ENV or default
Busybee.credential_type = nil  # Reverts to auto-detection
Busybee.logger = nil           # Disables logging
```

This is primarily useful in tests to ensure clean state between examples.

## Worker Defaults

These settings control the default behavior of [workers](workers.md) and how they get jobs from the workflow engine. Each can be overridden per-worker via the [Worker DSL](workers.md#dsl-quick-reference) or at deploy time via [CLI/YAML configuration](workers.md#configuration-precedence).

#### `default_worker_mode`

Default worker mode for workers.

| | |
|--|--|
| **Type** | Symbol |
| **Default** | `:hybrid` |
| **Valid values** | `:polling`, `:streaming`, `:hybrid` |

```ruby
Busybee.default_worker_mode = :polling
```

See [Workers: Worker Modes](workers.md#worker-modes) for details on each mode.

#### `default_max_jobs`

Default maximum number of jobs to fetch per polling request.

| | |
|--|--|
| **Type** | Integer |
| **Default** | `25` |

```ruby
Busybee.default_max_jobs = 50
```

#### `default_max_poll_backoff`

The longest a [hybrid worker](workers.md#hybrid) waits between polls that find no jobs. After an empty poll it waits 1 second, then 2, 4, 8 and so on, up to this; a poll that finds jobs starts over. A larger value sends the gateway fewer requests from idle workers, and takes longer to pick up a job whose `job_timeout` lapsed.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations); zero or less raises `ArgumentError` |
| **Default** | `60_000` (60 seconds) |

```ruby
Busybee.default_max_poll_backoff = 30_000
Busybee.default_max_poll_backoff = 30.seconds
```

#### `default_buffer`

Whether streaming mode buffers jobs in memory by default.

| | |
|--|--|
| **Type** | Boolean |
| **Default** | `true` |

```ruby
Busybee.default_buffer = false
```

#### `default_buffer_throttle`

Default throttle delay for the job buffer in streaming or hybrid modes.

| | |
|--|--|
| **Type** | A [duration](#how-busybee-reads-durations), or a Boolean (see below); a negative raises `ArgumentError` |
| **Default** | `false` (no throttling) |

`false` disables throttling. `true` coerces to `0` (minimal throttle). A positive number sets the delay in milliseconds (sub-millisecond Floats accepted).

```ruby
Busybee.default_buffer_throttle = 5  # 5ms throttle delay
```

See [Workers: Buffer Throttle](workers.md#buffer-throttle) for guidance on choosing a value.

#### `default_backpressure_delay`

How long to wait after a backpressure error (any status in [`backpressure_statuses`](#backpressure_statuses)) before retrying. A stop ends the wait early.

| | |
|--|--|
| **Type** | A positive [duration](#how-busybee-reads-durations); zero or less raises `ArgumentError` |
| **Default** | `2_000` (2 seconds) |

```ruby
Busybee.default_backpressure_delay = 10_000
```

#### `default_input_required`

Whether worker inputs are required by default.

| | |
|--|--|
| **Type** | Boolean |
| **Default** | `true` |

```ruby
Busybee.default_input_required = false  # inputs are optional unless explicitly required
```

#### `default_output_required`

Whether worker outputs are required by default.

| | |
|--|--|
| **Type** | Boolean |
| **Default** | `true` |

```ruby
Busybee.default_output_required = false
```

#### `default_strict_outputs`

Whether workers reject return keys they never declared as outputs. When enabled, a `perform` returning an undeclared key raises `Busybee::UndeclaredOutput` instead of writing an unexpected variable into the running process. Individual workers override with `strict_outputs true|false`; a worker that sets neither uses this value.

| | |
|--|--|
| **Type** | Boolean |
| **Default** | `true` |

```ruby
Busybee.default_strict_outputs = false  # undeclared return keys pass through to the engine
```

See [Strict Output Validation](workers.md#strict-output-validation) for what the check does and when it runs.

#### `shutdown_on_errors`

Exception classes that trigger a graceful worker shutdown when raised during `perform`. Applies to all workers in addition to any per-worker `shutdown_on` declarations.

| | |
|--|--|
| **Type** | Array of `StandardError` subclasses (or a single class, which is coerced to an Array) |
| **Default** | `[]` |

```ruby
Busybee.shutdown_on_errors = [PG::ConnectionBad, Redis::ConnectionError]
```

An error matches when it, or any error down its `cause` chain, is a listed class, so `PG::ConnectionBad` matches inside ActiveRecord's `ConnectionNotEstablished` and `ConnectionFailed`. See [Shutdown Handling](workers.md#shutdown-handling).

Entries must be `StandardError` subclasses, since the per-job rescue that checks this list catches only `StandardError`. Anything else (e.g., `Interrupt`, `NoMemoryError`, `LoadError`) raises `ArgumentError` at assignment. Signals need no entry: the CLI traps `INT`, `QUIT` and `TERM` and stops workers gracefully. `Busybee::GRPC::Error` and its subclasses raise `ArgumentError` too: busybee already stops a worker whose job fetching fails, with reason `:gateway_error`, and its own calls raise `Busybee::GRPC::Error` in routine cases, such as completing a job whose process instance was canceled (`NOT_FOUND`). A gRPC status class you list, such as `GRPC::Unavailable`, matches errors from your own gRPC calls, never busybee's own gateway errors; see [When the Gateway Goes Away](operating.md#when-the-gateway-goes-away) for what a worker does when it loses the gateway.
