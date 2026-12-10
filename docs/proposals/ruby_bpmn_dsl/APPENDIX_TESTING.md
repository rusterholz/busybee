# Appendix: testing, and the helpers to ship with the compiler

This appendix to [the report](REPORT.md) covers what testing a Ruby-declared workflow should look like, and what helpers busybee would ship for it. **Nothing proposed here is built.** Code marked *proposed* does not exist; code marked *from the prototype* ran. The measurements in [Basis](#basis) are real.

## The position, in brief

- **Keep the engine suite and teach it the DSL's words.** At Layer 1 that means *addressing*: tests name steps and workflow classes instead of job types and file paths. At Layer 2 it means *scenario drivers*: one per macro, which play out the behaviour that macro promises.
- **Add a pure-Ruby suite that reads the block tree and compiled model.** It answers in a millisecond or two, hundreds of times faster than an engine example. It can say what a workflow *declares*. It cannot say what a workflow *does*, and it should not pretend to.
- **Coordinate the two with one rule and one object.** The rule: assert each fact at the cheapest level that can truthfully establish it. The object: a record each Layer 2 macro leaves behind, which the compiler, the pure-Ruby matchers and the engine drivers all read.
- **The pure-Ruby suite is only trustworthy for constructs busybee has certified on a real engine.** That certification is a conformance suite busybee runs in its own CI, per supported Camunda version. It is the thing that makes a fast test mean anything.

The main design finding: **the prototype's block tree forgets that a macro was used.** `saga` is a method that records a subprocess, an event subprocess and a gateway; nothing says "this was a saga". Both suites you describe need that fact, so the compiler has to keep it. See [Construct records](#construct-records).

## Contents

1. [Where things stand](#1-where-things-stand)
2. [Four places a fact can be checked](#2-four-places-a-fact-can-be-checked)
3. [The engine suite, in the DSL's vocabulary](#3-the-engine-suite-in-the-dsls-vocabulary)
4. [The pure-Ruby suite](#4-the-pure-ruby-suite)
5. [How the two suites relate](#5-how-the-two-suites-relate)
6. [Testing the compiler itself](#6-testing-the-compiler-itself)
7. [Packaging](#7-packaging)
8. [Decisions for you](#8-decisions-for-you)
9. [Addendum: an RSpec-shaped engine API](#9-addendum-an-rspec-shaped-engine-api) (revises the grammar rule in sections 3 and 5)

---

## 1. Where things stand

**Workflow tests today are engine-only.** As you note, `Busybee::Testing` descends from `zeebe_bpmn_rspec`: deploy a file, start an instance, activate jobs by type, complete or fail them, publish messages, assert completion. Every assertion is an observation of a running engine.

**Worker tests already have both layers.** `execute_worker` and the `complete_job` / `fail_job` / `throw_bpmn_error_on` matchers test a worker with no engine at all. So "a fast pure-Ruby layer beside a slow real one" is an existing busybee pattern, and the workflow side is the half that's missing.

**The prototype was tested end to end only**, with the existing helpers, used unchanged. That worked, and it also showed where they chafe. Three things I wrote by hand in [`spec/engine_spec.rb`](prototype/spec/engine_spec.rb) are helpers waiting to exist:

- `running(workflow, vars)`: compile a class, write a temp file, deploy it uniquified, start an instance.
- `work_off(workflow)`: run a workflow's generated worker classes over whatever jobs are waiting.
- `nothing_waiting_for(type)`: the negative assertion, with a shorter timeout than the default.

### Basis

What I measured for this appendix, on the same Zeebe 8.10.9 broker as the report:

| Measurement | Result |
|---|---|
| Compile a workflow: tree, graph, layout and XML | 0.7 to 2.8 ms (median of 20 runs; 9 to 35 elements) |
| An engine example that never waits (8 of the prototype's 18) | 0.04 to 0.5 s; 2.5 s for all eight |
| An engine example that waits (the other 10) | 1.1 to 2.3 s; 19 s for all ten |
| What those ten waited for | a one-second timer (5), a job that should *not* arrive (4), an idle poll (1) |
| Engine start, no Docker, no Elasticsearch | 10 to 35 s |
| Pin the engine clock three days ahead over REST | a `P2D` boundary timer fired 336 ms later |
| Layout invariants over the six examples | no overlapping shapes, no flow through a shape, no diagonal segment |
| A 58-line spike of the step-relation query in section 4 | gave the answers shown there, in under 2 ms each |

The spike and the probes were scratch work and are not in the repository.

Two facts from the code that the proposals lean on:

- **Jobs carry the id of the element that created them.** `Busybee::Job#element_id` exposes it; the testing `ActivatedJob` doesn't yet.
- **`uniquify: true` isolates the process id and nothing else.** Job types, message names and signals stay shared, as `docs/testing.md` says.

---

## 2. Four places a fact can be checked

A Ruby-declared workflow exists in four forms, and each can be tested.

| Level | What it is | Cost | Can establish | Cannot establish |
|---|---|---|---|---|
| **Validator** | rules run on every build | free | the workflow is well-formed; task wiring matches the worker's declarations | anything specific to this workflow's intent |
| **Tree and model** | what was written, and the graph it compiled to | ~1 ms | which constructs are declared, how steps are wired, how steps relate in order | what happens at run time |
| **XML** | the generated file | ~1 ms | the artifact equals a reference; ids are stable across versions | behaviour |
| **Engine** | a deployed, running instance | 0.04 s to seconds | what actually happens | nothing is hidden, but it is slow and its failures are opaque |

The first consideration is that **the validator is already a test suite**, and the cheapest one. Anything that is wrong for *every* workflow belongs there, where no one has to remember to write it. The pure-Ruby suite is for what is wrong for *this* workflow.

### What only the engine can tell you

This list is the reason the engine layer must stay, and each item is something no amount of reading the tree will reveal:

- **FEEL.** Whether an expression parses, what it evaluates to, and how it treats null. The loop in the report's `FulfilOrder` exits on `payment.status = "settled"`; that it is safely false when `payment` doesn't exist yet is an engine fact.
- **Variables.** Scoping, propagation out of subprocesses, what io mappings actually produce, how multi-instance collections assemble.
- **Events.** Message correlation and time-to-live, timers, and which catch event receives a thrown error or escalation.
- **Compensation.** What is still compensable, and when.
- **Deploy-time validation**, and anything that differs between Camunda versions.

The last two are not hypothetical. The report's first `saga` deployed cleanly and passed every static check, and was wrong: on Zeebe 8.10.9 the rethrown error was not caught. Any testing design has to take that as its central fact.

---

## 3. The engine suite, in the DSL's vocabulary

You suggested the engine helpers gain macros so that integration tests read in Layer 1 or Layer 2 terms. I think that's right, and that the two layers want different things.

### Layer 1 wants addressing, not assertions

It is tempting to give every Layer 1 word its own assertion: `expect_parallel`, `expect_decision`, `expect_loop`. I'd resist that. Layer 1 maps one-to-one onto BPMN, and nobody needs to test that Zeebe's exclusive gateway is exclusive. What a user needs to test at Layer 1 is *their* conditions, mappings and wiring, and that is a scenario, not a construct check.

What Layer 1 should change is how a test *names things*. From the prototype, as written today:

```ruby
# from the prototype
running(described_class, order) do
  activate_job("check_stock").and_complete(in_stock: true)
  activate_job("charge_card").and_throw_error_event("CARD_DECLINED")
  activate_job("request_new_card").and_complete
  activate_job("charge_card").and_complete(payment: { status: "settled" })
  activate_job("pack_order").expect_variables(payment: { "status" => "settled" })
end
```

With the workflow class in hand, the same test could address steps:

```ruby
# proposed
with_workflow(FulfilOrder, order: order) do
  complete    :check_stock, in_stock: true
  throw_error :charge_card, "CARD_DECLINED"
  complete    :request_new_card
  complete    :charge_card, payment: { status: "settled" }
  job(:pack_order).expect_variables(payment: { "status" => "settled" })
end
```

That looks like a small change. What it buys:

- **Step ids instead of job types.** These differ whenever one worker serves several tasks. In `deliver_shipment`, four tasks share two job types, told apart by a header. Today a test can't say which one it got. A step-addressed helper looks up the job type from the model and checks the job's element id, so "the right type, the wrong task" fails.
- **A misspelled step is a Ruby error, immediately.** `complete :charge_crad` can fail with "no step :charge_crad in FulfilOrder" before any engine call. Today the same typo is a timeout and a "no job available" message.
- **Events by declaration.** The model knows a wait's message name, so `deliver :courier_collected, key: order_id` needs only the key's value. The key *expression* is FEEL, so the test still supplies the value.
- **No file paths.** `with_workflow` compiles, deploys, starts and cleans up.

The existing `activate_job` layer stays underneath, public and unchanged. It is still the right tool for hand-drawn BPMN, and the new verbs are built on it.

### Layer 2 wants scenario drivers

A Layer 2 macro makes a behavioural promise with parameters: "undo what was done", "three attempts, a minute apart". A user does want to check *their configuration* of that promise, and the check is the same shape every time. That is what a driver is for.

The saga rollback, as I wrote it by hand:

```ruby
# from the prototype
activate_job("book_flight").and_complete
activate_job("book_hotel").and_complete
activate_job("charge_card").and_throw_error_event("CARD_DECLINED")
activate_job("cancel_flight").and_complete
activate_job("cancel_hotel").and_complete
activate_job("apologise").and_complete
nothing_waiting_for("send_itinerary")
assert_process_completed!
```

As a driver:

```ruby
# proposed
with_workflow(TripSaga) do
  saga(:bookings).fail_at(:charge_card).expect_undone(:book_flight, :book_hotel)
  complete :apologise
  expect_finished at: :trip_not_booked
end
```

`expect_undone` means "exactly these steps' undo tasks run, and no others". The "no others" half is the one that is easy to leave out by hand, and the one that costs a wait.

Candidate drivers, one per macro in the report:

| Macro | Driver | Plays out |
|---|---|---|
| `saga` | `saga(:id).fail_at(step)`, `.expect_undone(*steps)` | complete up to a step, fail it, work the expected undo tasks, assert no others |
| `retrying` | `retrying(:id).exhaust`, `.fail(times: n)` | throw the caught error n times, moving the clock past each wait |
| `approval` | `approve(:id)`, `decline(:id)` | complete the user task either way (needs REST; see below) |
| `run` | `work_off` / `run_workers` | execute the generated workers for real |
| `guard` | none | it is a decision; a scenario covers it |

Considerations that should shape them:

- **A driver can only auto-play a straight line.** `fail_at(:charge_card)` has to complete everything before that step. That is mechanical when a saga's body is a sequence, and impossible in general when it contains decisions or waits. So each driver needs a form where the test drives and the driver only asserts: `expect_undone` on its own, after the test has done whatever led to the failure. The auto-play form is sugar over that.
- **Drivers compose awkwardly, and that should be admitted.** The prototype nests a `retrying` inside a `saga`. "Fail at `charge_card`" then means either exhausting the retry or throwing an error it doesn't catch. The API has to make the test say which.
- **Exhaustive forms are affordable but not free.** A shared example group could generate one example per step: fail there, expect exactly the earlier steps undone. That is the most thorough check available and costs N instances plus N negative waits. It should be opt-in.
- **Drivers should take explicit parameters, with the workflow class as a convenience.** A driver ultimately speaks job types. Given `{ "book_flight" => "cancel_flight" }` it can check a saga in a hand-drawn BPMN too. Given a workflow class it fills that in from the construct record. This keeps the engine suite useful to people who never adopt the DSL.

### On the name `assert_has_saga`

Your example name joins two claims that I'd keep apart, because they belong to different suites:

- **"This workflow declares a saga that undoes these steps."** Static. True or false on reading the tree. Belongs in pure Ruby, and reads naturally as `have_saga`.
- **"This saga, on this engine, rolls back."** Dynamic. Only an instance can show it. Belongs on the engine.

If one name covers both, a reader can't tell whether a passing test touched an engine. I'd let grammar carry the distinction everywhere: **`have_` and `be_` matchers describe what is declared; verbs and `expect_` helpers describe what happens.** Section 5 comes back to this.

> **Revised in [section 9](#9-addendum-an-rspec-shaped-engine-api).** The two claims still belong to different suites, but the rule in bold is replaced: the *subject* of `expect` marks the suite, and matchers are used for both.

### Construct records

Every proposal above needs to know that `:bookings` is a saga, which steps it covers, and which task undoes which. In the prototype that knowledge exists only while the `saga` method runs. Afterwards there is a subprocess called `bookings`, an event subprocess called `bookings_rollback`, a script task, and a gateway called `bookings_rolled_back`, and the only link between them is a naming convention.

A test helper could re-derive those names. That would be a second copy of the macro's internals, and it would drift the first time the expansion changed, which the saga's already did once.

So the compiler should keep a record per macro use:

```ruby
# proposed
process.constructs
# => [#<Construct kind=:saga id=:bookings
#       parts={ scope: :bookings, rollback: :bookings_rollback, decision: :bookings_rolled_back }
#       params={ undo: { book_flight: :cancel_flight, book_hotel: :cancel_hotel } }>]
```

One record, several readers:

- the pure-Ruby matcher (`have_saga`) reads it instead of pattern-matching the tree;
- the engine driver reads it to know which jobs to expect;
- the validator can report "in saga :bookings" instead of naming a generated gateway;
- coverage (section 5) can say "the rollback of saga :bookings was never exercised".

This is the one change the testing story asks of the compiler itself, and it's small: a macro wraps its body in a call that records what it made.

### Engine considerations the DSL changes

**Timers.** A workflow declared with `timer("P2D")` cannot be tested by waiting. I sidestepped this in the prototype by declaring test workflows with one-second timers, which tests a different artifact. The real answer is clock control, and it works: `PUT /v2/clock` pinned the engine's clock three days ahead and the report's two-day payment deadline fired 336 ms later; `POST /v2/clock/reset` restored it. Two caveats. It is REST, which busybee plans for v0.5. And a pinned clock is engine-wide and stopped, so it affects every instance on that engine, which matters for the next point.

**Isolation.** `uniquify: true` renames the process id only. A compiler can do better: it could emit a test variant with job types and message names namespaced per deployment, which would make examples safe to run in parallel on one engine. The cost is the same as shrinking timers: the test no longer deploys exactly what production does. I'd offer it as an explicit option and keep the default faithful.

**Called processes.** `call :deliver, process: DeliverShipment` gives the helpers something a file path never did: they know the callee. `with_workflow` can deploy it too, and can accept the child instance's jobs without the blanket `busybee_foreign_jobs: :accept`, which today admits every instance on the engine.

**Played workers or real ones.** Today a test plays every worker by hand. Since a workflow knows its worker classes (named with `worker:`, or generated by `run`), a test could instead run them for real, or run some and play others. These are three different tests: the orchestration alone, the full stack, and a mix. The helpers should make the choice explicit per example rather than pick one.

**Waiting dominates cost.** In the prototype's suite, the eight examples that never wait took 2.5 s between them, and the ten that wait took 19 s. Half of that waiting was for one-second timers, which clock control would remove. Most of the rest was negative assertions: "no job arrives" has to sit out its timeout (1.5 s as I set it, 5 s by default), and nothing makes that faster. So drivers should batch what they can (one wait covering several absent job types) and never add a negative wait the test didn't ask for.

**Failures are opaque, and this is the worst part of the current experience.** When a job doesn't arrive, the usual cause is an incident: a FEEL error, an unhandled error event. Over gRPC it is invisible. Finding the saga bug meant restarting the broker with a debug exporter and reading its record stream. Two things would help. With the model, "no job of type X" can become "expected step :apologise; it follows :bookings, whose last job you completed 1.2 s ago". And with REST and secondary storage, the helper can look up the instance's incidents and print them. The second is the one that turns a half-hour investigation into a line of output.

**User tasks.** As far as I can tell, a Zeebe-native user task creates no job, so it can't be completed over gRPC, and finding its key needs the search API. That is why the prototype's user tasks were only ever deployed, never driven. `approve` and `decline` depend on REST.

---

## 4. The pure-Ruby suite

You proposed a unit suite that verifies the tree rather than the compiled BPMN, for speed. I agree with the layer and want to be careful about what it is for, because it is easy to build something fast that tests nothing.

### The trap: restating the declaration

The DSL is already a declaration. A test that mirrors it line for line verifies only that Ruby works:

```ruby
# proposed API, but a bad test
it "charges the card" do
  expect(FulfilOrder).to have_task(:charge_card).with_input(amount: "order.total")
end
```

That fails only when someone edits the line it copies, and then they edit the test too. It is a change detector. A unit suite full of these doubles the cost of every change and catches nothing.

The useful tests assert something the declaration doesn't say in one place:

- **Relationships.** "Nothing is booked before sign-off." "The refund and the shipment can never both happen."
- **Completeness.** "Every step in the saga that books something has an undo."
- **House policy, across every workflow.** "Every wait for a message has a deadline." "Every task that calls a payment worker sits inside a `retrying`." These are lint rules written as tests, and they may be the best use of the layer: one example protects every workflow, including ones not written yet.
- **Pins of outside requirements.** "Payment is retried at least three times." Restating a literal is justified when the number comes from a policy outside the code and the test is the record of it. That is a judgement call and the docs should say so.

### Three kinds of question, and which form answers each

**What is declared?** Read the construct records and the tree.

```ruby
# proposed
expect(BookTrip).to have_saga(:bookings).undoing(book_flight: :cancel_flight, book_hotel: :cancel_hotel)
```

**How is it wired?** Read the model: job types, workers, headers, mappings, events. Much of this the validator already checks against worker declarations, so the test-level need is small.

**How do two steps relate?** This is the interesting one, and the tree answers it better than the graph does. I'd make it the core primitive:

```ruby
# proposed; these answers are from a spike over the prototype's tree
BookTrip.relation(:manager_sign_off, :book_flight)                      # => :before
BookTrip.relation(:notify_requester, :send_itinerary)                   # => :exclusive
DeliverShipment.relation(:assign_driver, :load_order_address)           # => :concurrent
DeliverShipment.relation(:calculate_distance, :mark_shipment_in_transit) # => :before
```

The answer comes from the nearest block the two steps share. A sequence gives *before* or *after*. Two branches of a `decide` give *exclusive*, and so does a branch that ends, against everything after its block: `notify_requester` sits in a guard's dead-end branch, so it can never run in the same instance as `send_itinerary`. Two branches of a `parallel` give *concurrent*. Matchers like `run(:a).before(:b)` are thin skins over this.

Why the tree and not the graph: on the graph, "is A always before B?" is a path question, and a naive path search gets parallel joins wrong. In `deliver_shipment` there is a path from the start to `mark_shipment_in_transit` that never touches `calculate_distance`, yet the join guarantees it has run. The tree knows that without any analysis, which is the last answer above.

The caveats are real and should be part of the API, not footnotes:

- **`go_to` breaks it.** Once a jump crosses the blocks, the tree's guarantees don't hold within that scope. The honest answer is `:unknown`, and matchers should fail on `:unknown` with a message that says why, not guess. The spike returns `:unknown` for `FulfilOrder.relation(:notify_out_of_stock, :pack_order)`, because that workflow's scope contains a `go_to`, even though the jump is nowhere near either step.
- **Macros that jump make it worse than it needs to be.** `retrying` is built on a `go_to` back to its own start. So the spike also answers `:unknown` for `BookTrip.relation(:book_flight, :charge_card)`, two steps whose order inside the saga is plain to a reader. A construct record that says "this jump is a contained loop" would let the analysis stay precise. That is a second job for the records in section 3.
- **"Before" is conditional.** It means "if both run, A runs first". An early exit means B may never run.
- **Loops make order circular.** Inside a `repeat`, a later step also precedes an earlier one on the next pass.
- **Handlers and event subprocesses need their own answers.** A step in a boundary handler neither simply follows nor simply excludes the steps in the activity it interrupts. The spike doesn't model this properly.

### What else belongs here, beyond the tree

Three checks that are pure Ruby, cheap, and I think more valuable than most tree assertions:

- **Id stability.** Compare a workflow's element ids against the last deployed BPMN and fail on any that were renamed or removed. Process instance migration maps elements by id, so this catches a class of production problem that nothing else does before deploy.
- **Semantic equivalence.** The differ from the report ([`tools/bpmn_equiv.rb`](prototype/tools/bpmn_equiv.rb)) as a matcher: `be_equivalent_to_bpmn("legacy/order.bpmn")`. This is the migration tool for moving a hand-drawn process to Ruby, which is exactly how I used it.
- **Freshness.** If generated BPMN is committed, one example asserting that the committed file matches a fresh build.

### Should the pure-Ruby layer simulate execution?

The appealing version of this suite goes further: an in-memory interpreter that plays tokens through the model, so the *same scenario* could run in a millisecond in Ruby and for real on the engine. I'd recommend against building it, at least at first.

- **It would be a second implementation of Zeebe**, and it would be wrong in exactly the places that matter. The saga bug was a question of which catch event receives an error thrown from an interrupted scope. A simulator written from the BPMN specification would have got that wrong in the same way my first macro did, and then reported green.
- **It can't evaluate FEEL** without a FEEL interpreter in Ruby, which doesn't exist. The alternative is for the test to dictate each branch, and then the conditions, the thing most worth testing, aren't tested.
- **A fast wrong answer is worse than no answer**, because it is the one people will run.

For what it's worth, my recollection is that Camunda's own Java test libraries reached the same conclusion: they get speed from an embedded or containerized *real* engine, not from a simulator. I haven't re-verified that.

The cheaper route to the same goal is making the real engine fast. A broker without Docker or Elasticsearch starts in tens of seconds and runs an example that doesn't wait in well under half a second. Clock control removes timer waits, and namespaced deployments would allow parallel runs.

---

## 5. How the two suites relate

You said the relationship between the suites, functional and semantic, needs coordination and intent. This is the section I'd most want to get right before writing any helper.

### Semantically: one vocabulary, and grammar that says which suite you're in

- **The same nouns everywhere.** A step is `:charge_card` in the DSL, in a pure-Ruby matcher, in an engine verb, in a validator error and in a failure message. A construct is `saga(:bookings)` in all of them. No suite gets its own names.
- **Grammar marks the level.** Declared state uses `have_` and `be_` matchers on the workflow class. Run-time behaviour uses verbs and `expect_` helpers inside an instance. A reader should know from the sentence whether an engine was involved. *(Revised in [section 9](#9-addendum-an-rspec-shaped-engine-api), which also replaces the table below.)*

| | Pure Ruby: what is declared | Engine: what happens |
|---|---|---|
| Subject | the workflow class | a running instance |
| Saga | `expect(BookTrip).to have_saga(:bookings)` | `saga(:bookings).fail_at(...).expect_undone(...)` |
| Order | `expect(BookTrip).to run(:a).before(:b)` | `complete :a` then `complete :b` |
| A step | `have_task(:charge_card)` | `complete :charge_card` |

### Functionally: a shared substrate, a rule, and a chain of trust

**Both suites read the same thing.** The compiled model and its construct records. Neither parses XML, and neither re-derives what the compiler knew. The engine suite deploys the XML but addresses it through the model.

**The rule: assert each fact at the cheapest level that can truthfully establish it.**

| Question | Where it belongs |
|---|---|
| Is the workflow well-formed? Does the wiring match the worker? | the validator, always on |
| Is there a saga here, undoing these steps? Does A precede B? Did an id change? | pure Ruby |
| Does the generated BPMN equal the one in the repo, or the hand-drawn original? | pure Ruby |
| Is my FEEL right for real data? Do my mappings, correlation keys and timers behave? | the engine |
| Does `saga` roll back at all? Does `retrying` count correctly? | busybee's conformance suite, not the user's |

Two consequences. The suites should not overlap: a fact pinned in pure Ruby needn't be re-asserted on the engine, and a behaviour shown on the engine needn't be mirrored statically. And a user's engine suite gets *smaller*, a handful of scenarios aimed at what only the engine knows, because structure has moved somewhere cheaper.

**The chain of trust.** `have_saga(:bookings)` passing means the workflow *uses* the saga macro. It says the workflow rolls back correctly only if the macro does. That has to be established somewhere, once, on a real engine, for every Camunda version busybee supports. So:

- **busybee ships a conformance suite** and runs it in CI across the version matrix it already tests (8.8, 8.9, 8.10). It covers every Layer 1 word and every Layer 2 macro. The prototype's engine spec is the seed of it.
- **Users don't run it.** They rely on it, the way they rely on a compiler's own tests.
- **A macro that can't pass on some version** is a validator error naming the version, not a surprise.

This makes "done" for a Layer 2 macro a five-part definition, and I'd hold busybee's own macros to it:

1. the expansion;
2. its construct record;
3. a static matcher, which mostly comes free from the record;
4. a scenario driver;
5. conformance examples on each supported engine version.

**User-defined macros** get parts 2 and 3 automatically if they use the recording call, and can write their own drivers from the Layer 1 verbs. Part 5 is theirs. The docs should say plainly that an untested macro is an unverified claim about engine behaviour, with the saga as the example.

### One scenario, two drivers?

There is a well-known shape for this: the same test script run against a fast fake or a slow real backend, chosen by configuration. It is attractive here and I'd decline it, for the reasons in the simulator discussion. The two suites answer different questions, so they should be different tests. Sharing vocabulary gives most of the readability benefit without the false equivalence.

### Coverage is the natural bridge

The one place the two suites should genuinely meet:

- **Pure Ruby can enumerate** what there is to exercise: each branch of each decision, each handler, each construct's failure path.
- **The engine suite can record** what its scenarios actually reached, from the element id on each job it works.
- **The difference is a report**: "no scenario reached the `otherwise` branch of :driver_assigned", "the rollback of saga :bookings was never exercised".

Over gRPC only job-bearing steps are observable, so this is step coverage, with gateways and events inferred from which steps follow. With REST search it could be exact. Either way it gives a user the thing a structural unit test can't: a list of behaviours with no engine test.

---

## 6. Testing the compiler itself

Separate from what ships to users: how busybee would test the thing. The prototype has no unit specs of its own, which the report flags.

- **Each stage alone.** The compiler's dangling-flow walk, the validator's rules, the XML writer and the layout are pure functions of their input and unit-test cheaply.
- **An equivalence corpus.** Pairs of hand-drawn BPMN and its Ruby rewrite, compared with the semantic differ. The demo's three are the start. This is the strongest regression test the compiler can have, because the references were made by a person in the Modeler.
- **Golden files on the semantic half only.** Output is deterministic, so snapshots work. But the report found a one-step change rewrites 161 lines of diagram coordinates, so snapshotting whole files would make every layout tweak a wall of diff. Snapshot the semantic facts; test layout by invariant.
- **Layout by invariant.** No two shapes in a scope overlap; no flow passes through a shape; every segment is orthogonal. An ad hoc check found all three hold on the six examples. I found the layout's early bugs by eye, which doesn't scale; these would have caught them.
- **The differ needs its own tests.** A differ that says "equivalent" too easily makes every corpus test worthless. In the report I seeded six changes and checked each was caught; that should be permanent.
- **The conformance suite**, per engine version, as above.
- **Mutation, later.** Because a workflow is data, busybee could compile deliberately broken variants (a flipped default branch, a dropped handler, `attempts: 2` for `3`) and run a user's engine suite against each. A variant that passes is a behaviour nobody tests. It is expensive and I'd treat it as a far-horizon idea, but nothing else in this space can offer it.

---

## 7. Packaging

- **The pure-Ruby helpers must not load gRPC or need a cluster address.** Someone running only the fast suite shouldn't need an engine configured.
- **Follow the existing opt-in.** Helpers and matchers arrive with the `:busybee` tag today, so names never collide with an application's own. The new ones should too.
- **Give the engine examples their own tag.** The demo app already tags its BPMN specs `:zeebe` and skips them when no engine is up. Making that the convention gives the fast loop for free: run everything except `:zeebe`.
- **Predicates in plain Ruby, matchers as skins.** `relation`, `constructs`, the differ and the id check should be ordinary objects, so they work under Minitest and from a rake task. The RSpec matchers wrap them.

---

## 8. Decisions for you

1. **Is the grammar split right?** `have_`/`be_` for what is declared, verbs and `expect_` for what happens. It rules out a single `assert_has_saga` that runs an engine scenario. *(Answered by your follow-up: see [section 9](#9-addendum-an-rspec-shaped-engine-api), which adopts a different split and raises three smaller decisions of its own.)*
2. **Should the pure-Ruby layer simulate execution?** I recommend no. It is the most consequential call here, because saying yes commits busybee to tracking Zeebe's semantics by hand.
3. **How much Layer 1 engine vocabulary?** I propose addressing only (steps, workflows, events), with no per-construct assertions. The alternative is a larger, more guided vocabulary.
4. **Faithful or convenient test deployments?** Namespaced job types and shrunken timers make tests faster and parallel, and mean the test deploys something other than production's artifact. Clock control removes the need for the second. I'd keep the default faithful.
5. **Is the conformance suite a public promise?** If busybee documents "every macro is verified on these Camunda versions", that is a strong claim and a standing CI cost.
6. **Does engine-side tooling wait for REST?** Clock control, incident reporting, user tasks and exact coverage all need the REST API planned for v0.5. The step-addressed verbs, saga and retry drivers, and the whole pure-Ruby suite do not.

---

## 9. Addendum: an RSpec-shaped engine API

After reading section 3, you proposed a different shape for the saga driver:

```ruby
# your proposal
with_workflow(TripSaga) do |flow|
  flow.saga(:bookings).fail_at(:charge_card)
  expect(flow).to have_undone(:book_flight, :book_hotel)
  flow.complete :apologise
  expect(flow).to be_finished at: :trip_not_booked
end
```

**I think this is the better shape and would adopt it.** It fixes two weaknesses in mine and forces one of my rules to be replaced with a better one. It also needs one thing to work well, a journal, which turns out to tie together three proposals I had made separately. This section adds to the appendix; where it overrides something earlier, it says so.

As before, nothing here is built. I ran three probes for it:

| Probe | Result |
|---|---|
| Your syntax against two plain predicates, `has_undone?(*steps)` and `finished?(at:)`, with RSpec's built-in predicate matchers | works exactly as written, including `be_finished at: :x` and `not_to` |
| An empty `SetVariables` call on a process instance, on Zeebe 8.10.9 | succeeds while the instance runs and leaves it working; `NOT_FOUND` once it has finished |
| A saga's undo tasks activated but left uncompleted, on Zeebe 8.10.9 | the step after the saga did not start for 2 s with both outstanding, nor with one outstanding; it arrived 20 ms after the last was completed |

### What it gets right

**Acting and asserting become separate sentences.** My `expect_undone` did both: it worked the undo tasks *and* asserted which ones there were. Yours puts the act on one line (`fail_at`) and the claim on the next (`expect ... to have_undone`). That is how RSpec users read a test, and it means a failed claim is reported through RSpec's own machinery.

**An explicit receiver solves a problem I had glossed over.** I put `complete`, `throw_error`, `job` and `saga` straight into the example as bare methods. `docs/testing.md` is careful that busybee's helpers "never meet a helper of your own with the same name", and those four would be the most collision-prone names busybee had ever added. On a yielded object they are namespaced for free. It also makes two instances in one example unambiguous, which today takes a section of documentation ("Nested Blocks Sharing a Job Type") to explain.

**It is just predicates.** Your syntax needs no matcher definitions at all. `have_undone(...)` calls `has_undone?(...)` and `be_finished at: ...` calls `finished?(at: ...)`, through matchers RSpec already has. That is the packaging principle from section 7 arriving unprompted: the logic lives in plain Ruby on the instance object, and Minitest users get `assert flow.finished?` with no extra work.

The built-in matchers are not enough on their own, though. This is their failure message, from the probe:

```
expected `#<FakeRun:0x00007f994a69e0c0 @undone=[:book_flight, :book_hotel], ...>.has_undone?(:book_flight)`
to be truthy, got false
```

So busybee should define real matchers over the same predicates, for the sake of the message. See below for what that message can say.

### What it changes: the grammar rule

Section 3 proposed that `have_` and `be_` matchers describe what is declared, and that verbs and `expect_` helpers describe what happens. Your `have_undone` and `be_finished` are matchers about what happened, and they read correctly. So that rule can't stand, and I think the replacement is stronger:

> **The subject of `expect` says which suite you are in. Tense says it again.**

| | What is declared | What happened |
|---|---|---|
| Subject of `expect` | the workflow class | the running instance the block yields |
| Tense | present: `have_saga`, `have_task`, `run(:a).before(:b)` | past: `have_undone`, `have_completed`, `be_finished` |
| Example | `expect(TripSaga).to have_saga(:bookings)` | `expect(flow).to have_undone(:book_flight)` |
| Needs an engine | no | yes |

The reason I wanted a rule at all still holds: a reader should be able to tell whether a passing test touched an engine. This rule can be *enforced*, which the old one couldn't. Each matcher checks what it was handed. `have_saga` given a running instance fails with "have_saga describes a declaration; pass the workflow class". `have_undone` given a class fails the other way. A naming convention relies on people following it; a type check doesn't.

This replaces the bolded rule under "On the name `assert_has_saga`" in section 3, the "Grammar marks the level" bullet and its table in section 5, and decision 1 in section 8. The underlying point there is unchanged: "declares a saga" and "rolls back on this engine" are different claims for different suites.

### What it needs: matchers that only look

Here is the one thing in your shape I'd be careful about. On an engine with played workers, nothing is "undone" until something completes the undo jobs. So what does `have_undone` do?

If it activates and completes those jobs itself, it is a matcher with side effects, and that goes wrong in several ways:

- `expect(flow).not_to have_undone(:book_hotel)` would do work in order to deny that work happened.
- A failing expectation would leave the instance in a different state from a passing one.
- Evaluating it twice would give two different answers.

`be_finished` has the same hazard, already present today. `assert_process_completed!` checks by trying to cancel the instance. That is harmless as the last line of a test. As a matcher under `not_to`, it would cancel a running instance to confirm that it was running.

The fix is for the yielded object to keep a **journal**: every job it activated, for which step, how it was resolved, every message it published, every time it moved the clock. Then the division is clean:

- **Verbs write the journal.** `fail_at(:charge_card)` completes the steps before it, throws, and works whatever undo jobs then arrive.
- **Matchers read it.** `have_undone(:book_flight, :book_hotel)` compares a set against the journal. It costs nothing, changes nothing, and gives the same answer every time.

It also gives the matcher something worth printing when it fails:

```
# proposed
expected TripSaga instance 2251799813685300 to have undone :book_flight and :book_hotel
     but it undid :book_flight only

  what this instance did:
    completed  :book_flight
    completed  :book_hotel
    threw      :charge_card   CARD_DECLINED
    completed  :cancel_flight (undoing :book_flight)
    waited 1.5 s; nothing else arrived
```

The journal is not a new idea so much as the same object I had asked for three times without noticing:

- **the failure context** from section 3 ("expected step :apologise; it follows :bookings, whose last job you completed 1.2 s ago");
- **the coverage record** from section 5 (what the engine suite's scenarios actually reached);
- and now **what the matchers query**.

One object serves all three. When a test runs real workers instead of playing them, the same journal can be fed by busybee's existing job hooks (`on_job_activated`, `on_job_executed`) instead of by the test's own verbs, and the matchers don't change.

### Two engine facts that make it work

**"Finished" can be checked without ending anything.** An empty `SetVariables` call against the instance key succeeds while the instance is running and returns `NOT_FOUND` once it has finished. In the probe the instance carried on normally after being probed three times. So `be_finished` can be a well-behaved matcher over gRPC today, with no cancel. One limit: this can't tell an instance that completed from one that was cancelled or terminated.

**A rollback has a positive end, so "nothing else was undone" often needs no timeout.** The engine does not start the step after the saga until every undo task has completed. In the probe, `apologise` stayed away for two seconds while either undo job was outstanding and arrived 20 ms after the last one finished.

That lets the driver do something better than I described. `fail_at` can work undo jobs *until the instance moves on*, which it recognizes because the model says what comes after the saga. The arrival of that next job closes the set: whatever was undone by then is everything that will be. No negative wait is needed.

This corrects section 3, where I said of negative assertions that "nothing makes that faster". For this case they can be avoided. Two of the four absence-waits in the prototype's suite were of this kind.

It has a cost in mechanism: the driver ends up holding a job it activated but hasn't resolved (`apologise`), which the next `flow.complete :apologise` must then resolve instead of activating a second time. So the instance object holds jobs as well as journaling them. When nothing job-bearing follows the saga, the positive signal is the instance finishing. Only when there is neither does the driver fall back to waiting out a timeout.

### What it can't do yet: `at:`

`be_finished at: :trip_not_booked` asks which end event the instance reached. **That is not observable over gRPC.** An end event creates no job, so nothing reports it. My own `expect_finished at:` in section 3 made the same promise, and I should have flagged it there.

What is possible:

- **Infer it, when the model allows.** The journal says the last step worked was `:apologise`, and the model says the only thing after `:apologise` is `:trip_not_booked`. That inference is sound, and it covers this example.
- **Refuse, when it doesn't.** If a decision sits between the last worked step and two different end events, the matcher cannot know which was taken. It should say so and fail as inconclusive. It must not pass, and it should not claim the instance ended somewhere else.
- **Know exactly, with REST.** The search API can report the element an instance ended at. That needs secondary storage, like the other REST-dependent items in decision 6.

### Smaller points

- **Exact by default.** I'd make `have_undone(:a, :b)` mean "these and no others", since "and nothing else" is the claim that matters for a rollback. RSpec users may expect the looser `include` reading, so there should be an explicit looser form, and the docs should state the default plainly.
- **A saga as the subject.** `expect(flow.saga(:bookings)).to have_undone(...)` scopes "no others" to one saga. That matters once a workflow has two. With the instance as subject, the claim covers the whole instance.
- **What to call the block argument.** `flow` is also the DSL's word for the declaration (`flow do ... end`). Since this whole section is about keeping "declared" and "happened" apart, the docs might prefer `instance`, which matches `with_process_instance`, or the domain's own noun (`trip`). It is the test author's variable, so there is nothing to enforce.
- **What the block yields.** `with_process_instance` yields the integer instance key. `with_workflow` would yield the instance object, which should expose that key for anyone dropping down to the existing helpers.
- **Whether to keep a fluent form too.** busybee's job API already offers both styles: `.expect_variables(...).and_complete` and `expect(job).to have_received_variables(...)`. A fluent `expect_undone` could sit beside the matcher in the same way. I'd ship the matcher form alone and add the fluent one only if it's missed, because two ways to say one thing doubles the documentation.

### Decisions this adds

1. **Is "subject and tense" the rule?** It replaces decision 1 in section 8.
2. **Should matchers be exact by default?** I recommend yes for `have_undone`.
3. **What should `be_finished at:` do when it can't tell?** I recommend failing as inconclusive, with a message that says REST would settle it.
4. **Is the journal public?** If tests can read it directly, it becomes API that busybee has to keep stable. If it is private, matchers and failure messages are its only readers. I'd start private.

