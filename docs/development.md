# Development Guide

This guide covers setting up a development environment for working on busybee, running tests, and releasing new versions.

## Setup

After checking out the repo, run `bin/setup` to install dependencies. Then, run `rake spec` to run the tests. You can also run `bin/console` for an interactive prompt that will allow you to experiment.

To install this gem onto your local machine, run `bundle exec rake install`.

The development Ruby is pinned in `.ruby-version` (4.0.9). The `Gemfile` asks for Bundler 2.7, while Ruby 4.0 ships Bundler 4 as its default: Bundler switches to the version recorded in `Gemfile.lock` on its own, but a command run directly against a gemfile with no lockfile yet (such as a fresh `gemfiles/*.gemfile`) needs it named: `bundle _2.7.2_ install`.

## Running Tests

Busybee has two types of tests:

**Unit Tests** - Fast tests that don't require external dependencies:

```bash
# Run all unit tests (default)
bundle exec rspec

# Run specific test file
bundle exec rspec spec/busybee_spec.rb
```

**Integration Tests** - Tests that connect to a real Zeebe instance via gRPC:

```bash
# Start Zeebe and wait for it to be healthy
rake zeebe:start
rake zeebe:health

# Run all integration tests
RUN_INTEGRATION_TESTS=1 bundle exec rspec --tag integration

# Run all tests (unit + integration)
RUN_INTEGRATION_TESTS=1 bundle exec rspec

# Run a specific integration test
RUN_INTEGRATION_TESTS=1 bundle exec rspec spec/integration/grpc/topology_spec.rb

# Stop Zeebe when done
rake zeebe:stop
```

Integration tests will automatically skip if Zeebe is not running, so you can safely run the full test suite without having Zeebe started. The tests use the generated GRPC classes directly to verify that the protocol buffer bindings work correctly against a real Zeebe cluster.

### Gates vs. Filters

Two different mechanisms decide what runs, and conflating them is how a checkpoint ends up quietly under-run while reporting green.

**Environment variables gate eligibility.** `RUN_INTEGRATION_TESTS` and `RUN_CAMUNDA_CLOUD_TESTS` each un-gate a group that is otherwise excluded before RSpec ever considers it; each lives on its own line in `spec/spec_helper.rb`. `TEST_RAILS_INTEGRATION` works differently: it boots the demo app (in `spec/spec_helper.rb`), and the Rails integration specs skip themselves without it, so they report as pending rather than vanishing. The gates are per-group and don't imply one another: setting one does nothing for the others.

`MULTITENANCY_ENABLED` is the odd one out. It doesn't un-gate anything: it *swaps* which of `:single_tenant_only` / `:multi_tenant_only` is excluded (`spec/support/integration_helper.rb`). Both modes always run; the variable chooses which half.

**Tags select among what's already eligible.** `--tag integration` doesn't enable integration specs, it narrows the run to only them. `RUN_INTEGRATION_TESTS=1 bundle exec rspec` gives you unit *plus* integration; adding `--tag integration` gives you integration alone. Reach for a tag when you want a group's own count, not when you want a full checkpoint, where narrowing is the last thing you want.

**An explicit `--tag` overrides an exclusion filter.** That's RSpec's precedence, not ours, and it means a tag can walk a group straight past its own gate: `--tag camunda_cloud` selects those specs whether or not `RUN_CAMUNDA_CLOUD_TESTS` is set. Under `--dry-run` that's harmless and yields an accurate count. Run for real, it isn't: the Camunda Cloud specs enable live network access and would then have no credentials to use it. The `rails:` tag has a `before` hook that converts the override into an explicit skip; no other group has that backstop. **Set a group's gate when you mean "is this green?" Use `--tag` to narrow, never to enable.**

### The Testing Helpers in Our Own Specs

An adopter opts in to `Busybee::Testing::Helpers` per spec, with the `:busybee` tag. Our own suite includes them everywhere instead, in one line of `spec/spec_helper.rb`, so a new spec needs no tag. That line also means nothing in our suite is un-opted, so the opt-in itself is tested from outside it: `spec/busybee/testing_spec.rb` runs the adopter suites in `spec/busybee/testing/adopter_suites/` in their own processes. The demo opts in as an adopter would, by directory and by tag.

### Testing Error Paths with the Fault-Injection Gateway

Some of busybee's most consequential behavior only appears when the broker misbehaves: a `RESOURCE_EXHAUSTED` during job activation, a stream that dies mid-delivery, a status that arrives while a response enumerator is being read. Those paths are easy to get wrong in a test by stubbing the client, because a stub encodes what you *believe* the gateway does. When the belief is wrong, the test passes and the system is broken.

`spec/support/fault_injection_gateway.rb` removes the belief. It runs a real gRPC server implementing the Zeebe Gateway service, in-process on an ephemeral loopback port, and lets a spec program what each RPC does. Everything else (credentials, channel, stub, client, runner) is the real thing.

Tag an example group `:gateway` and it gets a fresh, started gateway, torn down afterwards:

```ruby
RSpec.describe "a worker meeting backpressure", :gateway do
  it "keeps running" do
    gateway.on(:activate_jobs) { raise GRPC::ResourceExhausted, "broker under pressure" }

    runner = Busybee::Runner::Polling.new(worker_class, runtime_config: config, client: gateway.client)
    runner.run!
  end
end
```

**The block is the gRPC handler**, so it keeps grpc-ruby's own contract: return a response message for `OK`, raise a `GRPC::BadStatus` subclass for that status, raise anything else for `UNKNOWN`. There is no separate vocabulary to learn, and no success-side helper: returning a message *is* success.

**Streaming responses stay lazy.** A server-streaming handler returns an Enumerable that is never materialized, so partial delivery followed by a failure is expressible directly, and errors surface during enumeration exactly as they do in production:

```ruby
gateway.on(:activate_jobs) do
  Enumerator.new do |yielder|
    yielder << Busybee::GRPC::ActivateJobsResponse.new(jobs: [job])
    raise GRPC::Unavailable, "broker went away mid-stream"
  end
end
```

The same property covers a stream that simply ends (let the enumerator finish) and one that hangs past a deadline (`sleep` in the block).

**Every request is recorded**, for every RPC, whether or not a behavior was programmed, so "did what I built actually reach the wire?" is answerable without programming a response first:

```ruby
expect(gateway.received(:publish_message).map(&:name)).to eq(["order-shipped"])
```

**Job payloads need real protos.** `FaultInjectionGateway.activated_job(type:, variables:, ...)` builds a genuine `Busybee::GRPC::ActivatedJob`; so does the Testing module's `build_test_raw_job`, if you would rather use the shipped builder. What a stub cannot take is a wrapped `Busybee::Job`; `build_test_job` returns one of those, for the worker side of a spec rather than the wire side.

**Transport.** The gateway binds `127.0.0.1:0` and reports what it bound as `gateway.address`. Binding loopback rather than `0.0.0.0` avoids the macOS firewall prompt. Where loopback is unavailable, pass `bind:`; a bind failure raises an error that names that option.

Don't tag gateway specs `:integration`: that tag skips when local Zeebe is down, and the gateway needs no Zeebe. Each example gets a fresh gateway, which boots and tears down in a couple of milliseconds.

**A frozen peer.** `spec/support/frozen_peer_proxy.rb` sits between a client and the gateway and, on `freeze!`, stops forwarding in both directions while every connection stays open: a suspended host, as keepalive sees it. Point a client at `FrozenPeerProxy.new(gateway.address).start.address`; `spec/busybee/credentials/keepalive_spec.rb` shows the pattern.

**Scope.** This is maintainer-facing test infrastructure. It lives in `spec/support/` and is not part of the public `Busybee::Testing` module documented in [testing.md](testing.md); adopters testing their own workers use the helpers described there.

### CLI Integration Tests

The CLI integration tests (`spec/integration/cli/cli_spec.rb`) verify the full CLI stack by spawning `busybee` as a subprocess against a live Zeebe instance. They test end-to-end job processing, YAML configuration loading, graceful shutdown via signals, and error scenarios.

**Architecture:**
- `spec/integration/cli/test_harness.rb`: Subprocess entry point that loads busybee, test workers, sets insecure credentials, and delegates to `CLI.main`
- `spec/integration/cli/test_workers.rb`: Named worker classes (`CLITestWorker`, `CLITestWorkerA`, `CLITestWorkerB`) that write processed job keys to a signal file for test verification
- `spec/integration/cli/cli_spec.rb`: Tests that spawn the harness via `Process.spawn`, create Zeebe jobs, wait for the signal file to confirm processing, and send signals for shutdown

The signal file pattern allows the test process to detect when the subprocess has processed jobs without shared memory. Each test gets a fresh temp file.

```bash
# Run CLI integration tests
RUN_INTEGRATION_TESTS=1 bundle exec rspec spec/integration/cli/cli_spec.rb
```

### CLI Process Specs

The specs in `spec/busybee/cli/` run the CLI as a real process with no Zeebe: the `:gateway` gateway above stands in for the broker. Tag a group `:busybee_command` (with `:gateway`) and `run_busybee` / `run_command_to_completion` (`spec/support/busybee_command.rb`) run `exe/busybee` in a directory you choose, with `spec/fixtures/cli_logging_worker.rb` required ahead of it, and hand back its stdout, stderr and exit status. `run_command_to_completion` streams the worker one job and closes the stream once the job's `Completed` line is on stdout, so the worker's stop always follows it; a run that logs nothing passes `logged: false`, and the stream closes when the completion reaches the gateway.

`spec/busybee/cli/logger_spec.rb` covers the CLI's own logger outside Rails; its rails-free case runs the command under the repository's own `Gemfile`, which has no rails, so it means the same in every appraisal row. `spec/busybee/cli/broken_rails_spec.rb` runs under that `Gemfile` too, with a stand-in `rails.rb` on `RUBYLIB` that fails to load. `spec/busybee/cli/rails_boot_spec.rb` is tagged `:rails` and boots a bare app written into a temp directory, so it runs only under a Rails appraisal.

### Multi-Tenancy Testing

Busybee supports testing in both single-tenant and multi-tenant modes. Integration tests are automatically filtered based on the `MULTITENANCY_ENABLED` environment variable:

**Single-Tenant Mode (default):**

```bash
# Start Zeebe in single-tenant mode
rake zeebe:start
rake zeebe:health

# Run integration tests (multi-tenant-only tests will be skipped)
RUN_INTEGRATION_TESTS=1 bundle exec rspec --tag integration
```

**Multi-Tenant Mode:**

```bash
# Start Zeebe with the multi-tenancy flag set (see the note below)
MULTITENANCY_ENABLED=true rake zeebe:start
MULTITENANCY_ENABLED=true rake zeebe:health

# Run integration tests (single-tenant-only tests will be skipped)
MULTITENANCY_ENABLED=true RUN_INTEGRATION_TESTS=1 bundle exec rspec --tag integration
```

**Note:** The multi-tenant mode switches which specs run; it does not give you a cluster with tenancy. On Camunda 8.8, 8.9 and 8.10 alike, the compose file's `CAMUNDA_MULTITENANCY_ENABLED` is inert: a cluster started with it still rejects a `tenant_id` with "multi-tenancy is disabled". Enforcing tenancy needs a protected API (Identity/OIDC or basic auth), which the local compose environment doesn't run, so the one `:multi_tenant_only` spec is pending ("Requires Camunda Identity service").

**Test Tagging:**
- `:single_tenant_only` - Only runs when multi-tenancy is disabled
- `:multi_tenant_only` - Only runs when multi-tenancy is enabled
- No tag - Runs in both modes

**CI Behavior:**

CI runs the integration tests in parallel for both modes on each Camunda version, using a matrix strategy. Each multi-tenant row runs against the same tenancy-free cluster, so it skips the `:single_tenant_only` specs and reports its one `:multi_tenant_only` spec as pending (see the note above).

### Camunda Cloud Integration Tests

Busybee includes integration tests for **live Camunda Cloud** clusters (tagged `:camunda_cloud`). These tests verify OAuth authentication, cluster connectivity, and API operations against a real Camunda Cloud environment.

**Setup Requirements:**

1. **Create Camunda Cloud Account**: Sign up at https://signup.camunda.com/ (free trial available)
2. **Create a Cluster**: Create a Development tier cluster in your desired region (e.g., `bru-2`, `dsm-1`)
3. **Create API Client**: In Console → Clusters → [Your Cluster] → API, create a client with "Zeebe" permissions
4. **Add credentials to ~/.bashrc** (or ~/.zshrc):

   ```bash
   # Camunda Cloud credentials for integration tests
   export CAMUNDA_CLIENT_ID="your-client-id"
   export CAMUNDA_CLIENT_SECRET="your-client-secret"
   export CAMUNDA_CLUSTER_ID="your-cluster-id"
   export CAMUNDA_CLUSTER_REGION="bru-2"  # or your cluster's region
   ```

5. **macOS users only** - Add this to avoid c-ares DNS resolution issues:

   ```bash
   # gRPC DNS resolver - use native resolver on macOS (c-ares has known issues)
   # See: https://github.com/grpc/grpc/issues/19954
   export GRPC_DNS_RESOLVER=native
   ```

   The gRPC gem's default DNS resolver (c-ares) has [well-documented issues](https://github.com/grpc/grpc/issues/19954) on macOS, including [c-ares 1.20+ compatibility problems](https://github.com/grpc/grpc/issues/34669) and [DNS timeout failures](https://github.com/grpc/grpc/issues/20216). Setting `GRPC_DNS_RESOLVER=native` uses the system's native getaddrinfo()-based resolver, which works reliably on macOS.

**Running the Tests:**

```bash
# Run Camunda Cloud integration tests
# Note: Source your shell rc file first to load credentials
source ~/.bashrc  # or ~/.zshrc
RUN_CAMUNDA_CLOUD_TESTS=1 bundle exec rspec --tag camunda_cloud
```

**What These Tests Verify:**

- OAuth token acquisition with correct audience (`zeebe.camunda.io`)
- Cluster address derivation from cluster_id and region
- Authentication with and without OAuth scope parameter
- Topology API calls to live cluster
- Process deployment to live cluster

**Note:** These tests are **disabled by default** - they require explicit opt-in via `RUN_CAMUNDA_CLOUD_TESTS=1` and valid credentials. They are not run in CI. Maintainers should run these tests when making changes to OAuth or CamundaCloud credentials handling.

## Linting

```bash
bundle exec rubocop            # the whole repo, which is what CI runs
bundle exec rubocop -a         # safe autocorrections
```

CI runs `bundle exec rubocop` as its own job, alongside the unit test matrix. The Zeebe and Rails integration jobs wait for both, so a lint failure stops those before they start.

### Custom cops

`rubocop/comment_density_cops.rb` holds three cops that measure how much of a method, or a file, is given over to comment:

| Cop | Measures | Max |
|---|---|--:|
| `House/HeaderCommentDensity` | comment lines above a `def`, against the method's length | 100% |
| `House/InternalCommentDensity` | comment lines inside a method body, against its length | 15% |
| `House/FileCommentDensity` | comment lines in a file, against its code lines | 40% |

All three measure *height*, so a trailing comment on a line of code costs nothing. Directives and magic comments count as neither comment nor code; YARD tags and `@example` bodies are exempt from the header cop. Each ratio divides by at least a floor (`MinDenominator`), which stops a two-line method from scoring 50% for one honest signpost.

The file is vendored from a shared original that lives outside this repo, with its specs. Keep this copy byte-identical; it passes RuboCop as written, including its own cops.

Thresholds are defaults carried by the cop file itself, so `.rubocop.yml` overrides only what it needs. Generated protobuf is excluded from all three.

### The comment-density todo

`.rubocop_todo.yml` carries the offenses that predate these cops, as per-file exclusions. **An excluded file is unwatched for that cop**: a new offense in one will not be reported.

So the todo is a ratchet: **when you change a file listed there, clear its recorded offenses and drop its entries in the same change.** Otherwise the list drains slowest for the files under most active development, which is exactly backwards. Regenerate rather than hand-editing:

```bash
bundle exec rubocop --auto-gen-config --auto-gen-only-exclude --exclude-limit 200 \
  --only House/FileCommentDensity,House/HeaderCommentDensity,House/InternalCommentDensity
```

`--only` keeps the regeneration from sweeping unrelated cops into the todo.

## Local Zeebe Development Environment

Busybee provides a Docker Compose setup for running [Zeebe](https://docs.camunda.io/docs/components/zeebe/zeebe-overview/), [ElasticSearch](https://www.elastic.co/elasticsearch), and [Operate](https://docs.camunda.io/docs/components/operate/operate-introduction/) locally. Zeebe and Operate ship in the `camunda/camunda` Docker image; ElasticSearch runs from its own. Versions are pinned in the `.env` file at the project root.

### Version Management

All version configuration is centralized in the `.env` file at the project root, which is committed to git. It holds three settings:

- `ZEEBE_VERSION`: the `camunda/camunda` image the local stack runs.
- `ELASTICSEARCH_VERSION`: the Elasticsearch image beside it.
- `GRPC_PROTO_VERSION`: the Camunda release whose `gateway.proto` generates `lib/busybee/grpc/` (see [Regenerating GRPC Classes](#regenerating-grpc-classes)).

The two image versions and the proto version move independently: the stack can run a newer Camunda than the generated classes describe.

CI runs the integration tests against the latest patch of every maintained Camunda minor (8.8, 8.9 and 8.10), setting `ZEEBE_VERSION` per job; Docker Compose lets an environment variable override `.env`. To run the stack on another version locally, do the same, starting from empty data volumes, since a cluster's data can't move to an older Camunda or skip a minor:

```bash
rake zeebe:clean
ZEEBE_VERSION=8.8.46 rake zeebe:start
```

**Upgrading the local stack:** edit `ZEEBE_VERSION` (and `ELASTICSEARCH_VERSION`, if that Camunda release needs a newer one) in `.env`, run `rake zeebe:clean` and `rake zeebe:start`, then run the integration tests.

### Starting the Environment

```bash
# Start Zeebe and ElasticSearch containers in the background
rake zeebe:start

# Wait for services to be fully healthy and ready
rake zeebe:health

# Check container status
rake zeebe:status

# View live logs from all services
rake zeebe:logs
```

After running `rake zeebe:start`, the following services will be available:

- **Zeebe gRPC Gateway**: `localhost:26500` - Use this endpoint for busybee client connections
- **Operate UI**: http://localhost:8088 - Web interface for monitoring workflows (login: demo/demo)
- **ElasticSearch**: http://localhost:9200 - Direct access to the search engine

### Managing the Environment

```bash
# Stop containers (keeps data volumes intact)
rake zeebe:stop

# Restart containers
rake zeebe:restart

# Remove containers AND delete all data (requires confirmation)
rake zeebe:clean
```

### Available Rake Tasks

- `rake zeebe:start` - Start Zeebe and ElasticSearch containers
- `rake zeebe:stop` - Stop containers (preserves data volumes)
- `rake zeebe:status` - Display container status
- `rake zeebe:logs` - Show live logs from all containers
- `rake zeebe:health` - Wait for services to be healthy (useful in CI)
- `rake zeebe:restart` - Stop and start containers
- `rake zeebe:clean` - Remove containers and delete all data volumes

### Service Roles

- **Zeebe:** gRPC API on port 26500. This is what busybee connects to.
- **ElasticSearch:** Stores exported workflow data. Required by Operate.
- **Operate:** Web UI at http://localhost:8088 (demo/demo). Useful for inspecting workflow instances and variables during development.

### Troubleshooting

If services fail to start or become unresponsive:

1. Check logs: `rake zeebe:logs`
2. Verify containers are running: `rake zeebe:status`
3. Ensure ports 26500, 8088, 9200, and 9300 are not in use by other applications
4. Try restarting: `rake zeebe:restart`
5. If data is corrupted, clean and restart: `rake zeebe:clean` then `rake zeebe:start`

The health check task (`rake zeebe:health`) will wait up to 120 seconds for each service to become healthy. If services don't become healthy in that time, check the logs for errors.

## Demo Application

Busybee includes a full-featured demo app at `spec/demo/`, a simulated dropship fulfillment system ("Dropship Co.") that serves as both a showcase of busybee's orchestration capabilities and an integration testbed for gem development.

### Purpose

The demo app exercises busybee features in a realistic Rails application with 13 workers across 4 business domains, 3 BPMN processes with parallel gateways, multi-instance subprocesses, and process chaining. It runs as a Docker Compose stack with its own Zeebe instance, web dashboard, and simulation engine.

See `spec/demo/README.md` for full architecture details and `spec/demo/docs/internal.md` for maintainer notes on simulation tuning and internals.

### Running the Demo

```bash
# Start the full stack (web + workers + Zeebe + simulation)
spec/demo/bin/demo start

# Start at higher simulation speed
spec/demo/bin/demo start --speed 10

# Start without auto-ordering (manual mode)
spec/demo/bin/demo start --manual

# Check status
spec/demo/bin/demo status

# Stop; the next start resumes in-flight work
spec/demo/bin/demo stop

# Stop and destroy all data
spec/demo/bin/demo clean
```

The dashboard is at http://localhost:3000 when running. The demo's data volumes are shared by every checkout on the machine, worktrees included, so there is one demo state: `clean` and `test` destroy it from wherever they run. See `spec/demo/README.md` for what carries across a stop.

### Smoke Testing Against the Demo App

After making changes to busybee, verify they don't break the demo app. The `test` command handles the full lifecycle: it destroys any existing demo data, starts a fresh stack at high speed, runs orders through the pipeline, and tears down:

```bash
# Run 25 orders (default) through the full pipeline
spec/demo/bin/demo test

# Run more orders for heavier verification
spec/demo/bin/demo test 50
```

This should be run:
- **Before every pull request**: catches regressions early
- **Before cutting a release**: final verification gate

The test starts the Docker stack at speed 30 for fast feedback, creates orders, polls until all reach "fulfilled" status, verifies final state (all shipments delivered, all drivers released), and cleans up. Exits non-zero on failure.

**Note:** The demo stack uses ports 26500 and 9200, which conflict with the gem's own Zeebe dev environment. Stop `rake zeebe:stop` first if it's running.

### The Demo App's Own Spec Suite

Separate from the smoke test, the demo has a spec suite of its own. It covers what matters from the *app's* perspective rather than the gem's: that the simulation's speed scaling behaves, that each BPMN process routes through its gateways and reaches its end event, that the workers map their inputs and outputs as the models expect:

```bash
cd spec/demo
bin/demo db          # the monitoring database (TimescaleDB on localhost:55432), alone
bundle exec rspec
```

The suite needs that Postgres: the demo's monitoring domain lives there while the business domains stay on SQLite, and the suite stops at boot with a message naming `bin/demo db` when it can't connect. `bin/demo db` starts only the database container, leaving ports 26500 and 9200 free for `rake zeebe:start`.

Run it whenever you refactor the demo or change how it exercises the gem. The smoke test and this suite check different things and neither substitutes for the other: the smoke test drives the real stack and asserts on **application** state (orders reach `fulfilled`, shipments delivered, drivers released), while the BPMN specs are the only thing that asserts a **process instance actually completes**. A process that deadlocks after its last service task will pass the smoke test and fail here.

**Mind the skip.** The BPMN specs are tagged `:zeebe` and skip silently when Zeebe isn't reachable, so a green line can mean "everything passed" or "17 examples never ran." Start Zeebe first (`rake zeebe:start`) and check the example count: with Zeebe up the suite is substantially larger than without.

**Mind the demo's own workers, too.** Those same 17 specs activate jobs by type and assert on what comes back, so they need Zeebe **up** and the demo's worker containers **down**. Run them while the demo stack is running and its workers consume the jobs first, out of the same broker, and every one of the 17 fails with `Busybee::Testing::NoJobsAvailable`, a failure that looks like a regression in whatever you just changed and is nothing of the kind. `spec/demo/bin/demo stop` before the run, or stop the `busybee-demo-workers-*` and `busybee-demo-clockwork` containers and leave Zeebe up. The two hazards are mirror images: with the stack down *and* Zeebe down these specs vanish silently, and with the full stack up they fail loudly for no reason. Check the count, and check what else is holding the broker.

### Neither Runs in CI

CI runs the gem's unit and integration suites, not the demo's: the demo needs its own container stack (built images, a persistent database, web and worker services, health checks, startup ordering). **The local runs above are the only place this code is exercised**, so run the smoke test for every pull request.

### Maintaining the Demo App

The demo app should be kept current as busybee evolves. When adding new features to the gem:

- **Update the demo app** to use and showcase new features where appropriate
- **Run the smoke test** to verify existing functionality isn't broken
- **Run the demo's spec suite** when you have refactored it or changed how it exercises the gem
- **Update demo docs** (`spec/demo/README.md` and `spec/demo/docs/internal.md`) if behavior changes

## Regenerating GRPC Classes

The protocol buffer classes in `lib/busybee/grpc/` are generated from the Zeebe gateway proto file of the Camunda release named by `GRPC_PROTO_VERSION` in `.env`. To regenerate them from a newer release:

1. Update the proto version in `.env`:
   ```
   GRPC_PROTO_VERSION=8.10.9
   ```

2. Run the generator:
   ```bash
   rake grpc:generate
   ```

3. Run the integration tests against every Camunda version CI covers (see [Version Management](#version-management)), oldest first, since the oldest server is the one most likely to lack something the new classes describe:
   ```bash
   RUN_INTEGRATION_TESTS=1 bundle exec rspec --tag integration
   ```

The `grpc:generate` task fetches the proto file from the Camunda GitHub repository at that tag, runs `grpc_tools_ruby_protoc` to generate the Ruby classes, and formats them with RuboCop. With `GRPC_PROTO_VERSION` unchanged, it reproduces the committed files exactly.

## Running the Appraisal Matrix

Busybee tests against multiple dependency versions using Appraisal. The matrix covers two axes: **Rails version** and **concurrent-ruby version**.

| Axis | Versions | Notes |
|------|----------|-------|
| Rails | 7.0, 7.1, 7.2, 8.0, 8.1 | Plus "base" (no Rails) |
| concurrent-ruby | ~> 1.1.7 (floor), ~> 1.3.6 (latest) | Rails 7.2+ requires >= 1.3.1 |

This produces appraisals like `base-concurrent-1.1`, `rails-7.1-concurrent-1.3`, etc. See `Appraisals` for the full matrix.

```bash
# Generate gemfiles for each appraisal
bundle exec appraisal install

# Run tests across all appraisals
bundle exec appraisal rspec

# Run tests for a specific appraisal
bundle exec appraisal rails-7.1-concurrent-1.3 rspec
```

### Running Railtie Specs

Railtie specs (tagged `:rails`) require a Rails appraisal gemfile. Without Rails they are filtered out, or reported as pending under `--tag rails`. `spec/busybee/railtie_load_order_spec.rb` boots a bare Rails app in a subprocess for each require order, busybee first and Rails first, since an in-process suite has already loaded busybee:

```bash
# Run railtie specs with a Rails appraisal
BUNDLE_GEMFILE=gemfiles/rails_7.1_concurrent_1.3.gemfile bundle exec rspec spec/busybee/railtie_spec.rb

# Or run the full suite under a Rails appraisal
BUNDLE_GEMFILE=gemfiles/rails_7.1_concurrent_1.3.gemfile bundle exec rspec
```

### Running Rails Integration Tests (dummy app)

The `TEST_RAILS_INTEGRATION=1` env var boots the demo app under its `railtie_fixture` environment (`spec/demo/config/environments/railtie_fixture.rb`), after busybee, in the order an adopter's `spec_helper` loads them. That environment's `config.x.busybee` values each differ from busybee's defaults (cluster address, timeouts, credential type, etc.), and the Railtie writes them into the Busybee singleton, where they contaminate unit specs that assume gem defaults. **Run Rails integration tests separately**, not combined with the unit suite:

```bash
# Rails integration tests only (separate run)
TEST_RAILS_INTEGRATION=1 bundle exec appraisal rails-8.1-concurrent-1.3 rspec spec/integration/rails/

# Unit + Zeebe integration tests (separate run, no TEST_RAILS_INTEGRATION)
RUN_INTEGRATION_TESTS=1 bundle exec rspec
```

Combining `TEST_RAILS_INTEGRATION=1` with the full suite will cause spurious failures in timeout, credentials, and default-value specs.

## Updating Platform Lockfiles

Two lockfiles are committed, the gem's own `Gemfile.lock` and the demo's, and both have to resolve on every platform CI runs on. Bundler operations tend to quietly drop platforms from a lockfile, so after touching `Gemfile`, `Appraisals`, the gemspec, or the demo's `Gemfile`:

```bash
bundle exec rake gemfile:platforms
```

That re-adds `ruby`, `x86_64-darwin`, `arm64-darwin`, and `x86_64-linux` to both, idempotently.

**The Appraisal lockfiles are not committed.** `gemfiles/*.gemfile.lock` is gitignored: Appraisal resolves those per machine, and CI runs `bundle exec appraisal install` before every matrix run, so a checked-in resolution would be stale the moment anyone else's platform or Ruby differed. Run `bundle exec appraisal install` yourself after changing `Appraisals` or the gemspec; see [Running the Appraisal Matrix](#running-the-appraisal-matrix).

## Gem File Contents

The gemspec uses explicit globs to control what ships in the gem.

### Verifying New Files Before PR

Before preparing a branch for PR, verify that new files are correctly included or excluded:

```bash
# Check which files from your branch would be included in the gem
ruby -e "
spec = Gem::Specification.load('busybee.gemspec')
new_files = \`git diff --name-only main...HEAD\`.split(\"\n\")
included = new_files.select { |f| spec.files.include?(f) }
excluded = new_files - included

puts 'New files that would be in gem:'
if included.empty?
  puts '  (none)'
else
  included.each { |f| puts \"  ✓ #{f}\" }
end

puts ''
puts 'New files excluded from gem:'
excluded.each { |f| puts \"  - #{f}\" }
"
```

**Review each included file** to ensure it should be user-facing. Test infrastructure, development tooling, and docs should be excluded.

### Full Gem Audit (Before Release)

Before each release, audit the complete file list:

```bash
bundle exec ruby -e 'puts Gem::Specification.load("busybee.gemspec").files.select { File.file?(_1) }'
```

**Files that SHOULD be in the gem:**
- `exe/**/*`: the `busybee` executable
- `lib/**/*`: all library code
- `LICENSE.txt`, `README.md`, `CHANGELOG.md`: standard files

**Files that should NOT be in the gem:**
- `docs/`: all documentation, user-facing and maintainer alike. Readers find it on GitHub, at the release's tag, through the gemspec's `documentation_uri`
- `.github/`, `.env`, `docker-compose.yml`: CI/dev infrastructure
- `spec/`, `Gemfile`, `Rakefile`, `Appraisals`: development files
- `proto/`, `gen-grpc.sh`: GRPC generation tooling

## Releasing a New Version

Releases are published via GitHub Actions with manual trigger (`workflow_dispatch`).

> **IMPORTANT:** Release tags must ALWAYS be created on `main`, never on feature branches. Complete all work, merge to `main`, then checkout `main` before tagging.

1. Audit gemspec files (see "Gem File Contents" above)
2. Update version in `lib/busybee/version.rb`
3. Update CHANGELOG.md with release date
4. Run full test suite: `RUN_INTEGRATION_TESTS=1 bundle exec rspec`
5. Run demo app smoke test: `spec/demo/bin/demo test`
6. Commit, PR, and merge to `main`
7. From clean `main`: trigger the release workflow, or manually:
   - `bundle exec rake build` (outputs to `pkg/`, which is gitignored; do not use raw `gem build`)
   - Verify contents: `gem unpack pkg/busybee-X.Y.Z.gem` and inspect
   - Push to RubyGems: `gem push pkg/busybee-X.Y.Z.gem`
   - Tag: `git tag vX.Y.Z && git push --tags`

## Implementation Patterns

### Enumerable Wrapper Classes

When wrapping a raw enumerable source (like a gRPC stream) with a class that transforms elements, implement `#each` yourself rather than delegating directly. This ensures all Enumerable methods work correctly with your transformed elements.

**Pattern:**

```ruby
class JobStream
  include Enumerable

  def initialize(raw_stream, client:)
    @raw_stream = raw_stream
    @client = client
  end

  def each
    return enum_for(:each) unless block_given?

    @raw_stream.each do |raw_job|
      yield Busybee::Job.new(raw_job, client: @client)
    end
  end
end
```

The important thing is that [`#each`](https://ruby-doc.org/3.4.1/Enumerable.html) yields *transformed* elements (wrapped jobs, not raw protos) and returns [`enum_for(:each)`](https://ruby-doc.org/3.4.1/Object.html#method-i-enum_for) when no block is given. See `JobStream` for the canonical implementation.
