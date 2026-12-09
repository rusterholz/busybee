# Declaring BPMN in Ruby: a design exploration

**Verdict: it's plausible, and less horrendous than feared.** A nested-block Ruby DSL can express BPMN without a cursor, without hand-managed cross-references, and with a readable diagram generated in pure Ruby. I built a working prototype to check, and it holds up against a real engine.

What the prototype shows:

- **The demo app's three hand-drawn processes, rewritten in Ruby, compile to the same BPMN.** A semantic differ finds the generated files identical to the Modeler-drawn ones, and the demo's own 17 BPMN examples pass unmodified against the generated files on Zeebe 8.10.9.
- **Workflows that exist only as Ruby run correctly on the engine**: 18 examples covering early exits, rescue-style handlers, loops, event races, an any-time cancellation, a saga with compensation, retry with backoff, an unstructured graph, and inline Ruby steps.
- **The same block structure that solves the cross-reference problem also solves layout.** There is no graph-layout algorithm in the prototype; shapes are placed by recursion over the blocks.

The whole prototype is about 1,750 lines of Ruby with no dependencies beyond the standard library. It lives in [`prototype/`](prototype/), and one script reruns every check cited here ([Evidence](#evidence)).

The main things I'd want your call on are in [Decisions for you](#decisions-for-you). The main thing that didn't come out well is [how noisy the diagram half of the generated file is in a diff](#what-didnt-come-out-well).

---

## Contents

1. [What it looks like](#1-what-it-looks-like)
2. [The idea that makes it work: dangling flows](#2-the-idea-that-makes-it-work-dangling-flows)
3. [Layer 1: the vocabulary](#3-layer-1-the-vocabulary)
4. [Leaving the line: guards, handlers, loops, jumps](#4-leaving-the-line-guards-handlers-loops-jumps)
5. [Layout](#5-layout)
6. [Layer 2: more per line](#6-layer-2-more-per-line)
7. [What busybee gets that a generic generator can't](#7-what-busybee-gets-that-a-generic-generator-cant)
8. [How it's built](#8-how-its-built)
9. [Evidence](#evidence)
10. [What didn't come out well, and what I didn't do](#what-didnt-come-out-well)
11. [Decisions for you](#decisions-for-you)
12. [Prior art](#prior-art)

Appendix: [Testing, and the helpers to ship with the compiler](APPENDIX_TESTING.md)

---

## 1. What it looks like

This is the demo app's `ship_order` process. The hand-drawn file is 146 lines of XML (80 of them semantic, the rest diagram coordinates). In Ruby it is 17 lines of code:

```ruby
class ShipOrder < Busybee::Workflow
  flow do
    start "Start:\nOrder Ready"

    task :load_order_shipments,
         input: { order_id: "order.id" },
         output: { "order.shipments" => "shipments" }

    each :pack_shipments, "Pick and Pack Shipments", in: "order.shipments", as: :shipment do
      task :simulate_pick_and_pack, "Pick and Pack",
           input: { shipment_id: "shipment.id", item_count: "shipment.item_count" }
      task :mark_shipment_packed, type: "update_shipment_status", headers: { status: "packed" },
                                  input: { shipment_id: "shipment.id" }
    end

    task :mark_order_packed, type: "update_order_status", headers: { status: "packed" },
                             input: { order_id: "order.id" }

    finish "End:\nOrder Packed"
  end
end

ShipOrder.to_bpmn   # => the XML, diagram included
```

![ship_order, generated](images/ship_order_ruby.png)

And this is `deliver_shipment`, the most involved of the three: two parallel sections, three decisions, a wait for a correlated message, and two places where BPMN semantics require a merge gateway. The hand-drawn file is 435 lines of XML; the Ruby is 63 lines of code.

```ruby
class DeliverShipment < Busybee::Workflow
  flow do
    start "Start:\nShipment Packed"

    parallel :prepare_delivery, join: :ready_to_deliver do
      branch do
        task :assign_driver,
             input: { shipment_id: "shipment.id" },
             output: { "driver.id" => "driver_id", "driver.name" => "driver_name",
                       "driver_request.id" => "request_id" }

        decide :driver_assigned?, merge: :driver_merge do
          branch "Yes", if: "driver.id != null"
          otherwise "No" do
            wait_for :wait_for_driver, "Wait for\nDriver", message("driver_available", key: "driver_request.id"),
                     output: { "driver.id" => "driver_id", "driver.name" => "driver_name" }
          end
        end
      end

      branch do
        task :load_order_address,
             input: { order_id: "shipment.order_id" },
             output: { "destination.lat" => "lat", "destination.lon" => "lon" }

        task :calculate_distance, "Calculate Delivery Distance", headers: { algorithm: "pythagorean" },
             input: { from_lat: "shipment.warehouse.address.lat", from_lon: "shipment.warehouse.address.lon",
                      to_lat: "destination.lat", to_lon: "destination.lon" },
             output: { "shipment.distance" => "distance" }
      end
    end

    mark_shipment :in_transit, "Mark In Transit", output: { "shipment.was_first_in_transit" => "first_in_transit" }

    decide :first_shipment_in_transit?, "First In Transit?" do
      branch "Yes", if: "shipment.was_first_in_transit = true" do
        mark_order :shipping
      end
      otherwise "No"
    end

    task :simulate_delivery_run, "Deliver Shipment",
         input: { shipment_id: "shipment.id", distance: "shipment.distance" }

    parallel :after_delivery, join: :para_merge do
      branch do
        task :complete_driver_delivery,
             input: { driver_id: "driver.id", shipment_id: "shipment.id", distance: "shipment.distance" }
      end

      branch do
        mark_shipment :delivered, output: { "shipment.was_final_delivery" => "all_delivered" }

        decide :all_shipments_delivered?, merge: :order_merge do
          branch "Yes", if: "shipment.was_final_delivery = true" do
            mark_order :fulfilled
          end
          otherwise "No"
        end
      end
    end

    finish "End:\nShipment Delivered"
  end

  # One worker handles every status change, told which by a header. In the
  # Modeler that is the same task configured by hand four times; here it is a
  # method.

  def mark_shipment(status, name = nil, output: {})
    task :"mark_shipment_#{status}", *name, type: "update_shipment_status", headers: { status: status.to_s },
                                            input: { shipment_id: "shipment.id", order_id: "shipment.order_id" },
                                            output: output
  end

  def mark_order(status)
    task :"mark_order_#{status}", type: "update_order_status", headers: { status: status.to_s },
                                  input: { order_id: "shipment.order_id" }
  end
end
```

Generated, with layout computed in Ruby:

![deliver_shipment, generated](images/deliver_shipment_ruby.png)

Hand-drawn in Camunda Modeler, for comparison:

![deliver_shipment, hand-drawn](images/deliver_shipment_hand.png)

Three things in that example are worth pointing at, because they are where the rest of this report goes:

- **Nothing in the Ruby names a sequence flow, an `incoming` or `outgoing`, a `default`, or a `messageRef`.** All 25 flows and every cross-reference are derived.
- **`mark_shipment` and `mark_order` are ordinary methods.** Abstraction comes free, because the flow block runs with `self` set to an instance of the workflow class. This is something the Modeler cannot offer at all.
- **The two merge gateways are named but not placed.** `merge: :driver_merge` only chooses an id. Whether a merge gateway is needed, and where the flows into it come from, is worked out by the compiler.

---

## 2. The idea that makes it work: dangling flows

The impedance mismatch you named is real: Ruby gives you nesting and order, BPMN wants a graph with edges that cross-reference node ids. The usual answer is the one in Camunda's Java fluent builder: a single implicit cursor, moved around with `moveToLastGateway()`, `moveToNode(id)` and `connectTo(id)`. It works, and it is the thing people complain about. You have to keep the cursor's position in your head, and joins are stitched together by id.

The prototype has no cursor. It uses one idea instead:

> Every statement is handed the set of sequence flows that are currently **dangling** (they have a source but no target yet). It connects them to whatever it begins with, and hands back the set left dangling when it's done.

That's all a block-structured program is, seen as a graph. What each construct leaves behind:

| Statement | Connects the incoming dangling flows to | Leaves dangling |
|---|---|---|
| `task`, `wait_for`, `call`, `script` | itself | one flow, from itself |
| `finish` | itself | nothing |
| `go_to :x` | the step named `x` | nothing |
| `decide` | its gateway | whatever each branch left. An empty branch leaves a conditional flow straight from the gateway. |
| `parallel`, `any_of` | its gateway | one flow, from the join. Branches that ended never reach the join. |
| `first_of` | its gateway | whatever each arm left |
| `repeat ... until:` | the first step of its body | one conditional flow from its test gateway (the other goes back) |
| `scope`, `each` | the subprocess | one flow from the subprocess. Its body is compiled the same way, inside its own scope. |
| `on <event>` in an activity's block | (nothing: it starts from a boundary event) | adds what the handler left to its activity's dangling set |

Everything you'd otherwise wire by hand falls out of this:

- **Joins.** After a `decide`, two flows are dangling. The next step takes both.
- **Early exits.** A branch that ends in `finish` leaves nothing, so nothing rejoins. No special case.
- **Empty branches.** `otherwise "No"` with no block leaves a flow from the gateway itself, which lands on whatever comes next. This is how `Flow_NotFirstInTransit` in the demo goes straight from the gateway to `simulate_delivery_run`.
- **Rescue-style handlers.** A boundary handler that runs off its end adds its flow to the pile, so it rejoins after the activity.

### Merge gateways only where they're needed

When several dangling flows meet at a task, BPMN treats that as an implicit exclusive merge, which is what you want after a `decide`. When they meet at a parallel or inclusive gateway, it is wrong: the join would wait for all of them and deadlock. So the compiler inserts an exclusive merge gateway in exactly that case, and nowhere else unless you ask for one by naming it.

That turns out to be the convention the hand-drawn demo files already follow: `driver_merge` and `order_merge` exist because a parallel join follows them, and `simulate_delivery_run` takes two incoming flows directly because nothing requires otherwise. The compiler reproduced all three choices without being told.

The implementation of this section is [`compiler.rb`](prototype/lib/busybee/workflow/compiler.rb), 226 lines.

---

## 3. Layer 1: the vocabulary

You said a Ruby-native vocabulary that maps one-to-one onto BPMN is table stakes, so that is Layer 1. Each word produces exactly one BPMN construct, so the diagram in Operate is never a surprise, but you don't need the BPMN jargon to write it.

| You write | BPMN you get |
|---|---|
| `start`, `start on: message(...)` / `timer(...)` / `signal(...)` | start event (optional: a plain one is added if you don't write it) |
| `finish`, `finish error: "CODE"`, `finish terminate: true` | end event (none, error, terminate) |
| `task` | service task |
| `user_task` | user task |
| `script :x, set: :var, to: "feel"` | script task (FEEL, run by the engine) |
| `call :x, process: Other` | call activity |
| `scope :x do ... end` | embedded subprocess |
| `each :x, in: "items", as: :item do ... end` | multi-instance embedded subprocess |
| `task :x, each: { in:, as: }` | multi-instance task |
| `decide` / `branch if:` / `otherwise` | exclusive gateway (and a merge when required or named) |
| `parallel` / `branch` | parallel gateway, fork and join |
| `any_of` / `branch if:` | inclusive gateway, fork and join |
| `first_of` / `on <event>` | event-based gateway and its catch events |
| `wait_for <event>` | intermediate catch event |
| `on <event> do ... end` inside an activity's block | boundary event (`interrupting: false` for non-interrupting) |
| `whenever <event> do ... end` | event subprocess |
| `undo_with :x` / `task ..., undo: :x`, and `compensate` | compensation boundary event with its handler, and a compensation throw event |
| `repeat :x, until: "feel" do ... end` | exclusive gateway with a flow back |
| `go_to :x` | a sequence flow to step `x` |
| `gateway :x, :parallel` | a bare gateway, for graphs blocks can't express |

Every row has been compiled and deployed to Zeebe 8.10.9, and all but five have been executed there. The five that were only accepted at deploy are timer, message and signal *starts*, user tasks, escalation boundary events, and `call` (see [Evidence](#evidence)).

### Conventions

**Ids and names.** A step takes an optional Symbol id and an optional String name, in that order. With no name, the id is humanized: `:load_order_address` becomes "Load Order Address". A trailing `?` is dropped from the id and kept in the name, so `decide :driver_assigned?` has id `driver_assigned` and reads "Driver Assigned?" on the diagram. Ids you don't write are derived from ids you did (`ready_to_deliver_join`, `pack_shipments_start`, `Flow_assign_driver_driver_assigned`), never from a counter, so adding a step elsewhere doesn't rename anything. That matters for process instance migration, which maps element ids between versions.

**Expressions.** A String in an expression position is always FEEL, so the leading `=` Zeebe requires is optional and added for you. Headers are always static strings, as in Zeebe.

**Mappings read as assignments.** Both `input:` and `output:` are `{ target => source }`. `input: { order_id: "shipment.order_id" }` reads "order_id = shipment.order_id". `output: { "destination.lat" => "lat" }` reads "destination.lat = lat".

**Events are values.** `message("driver_available", key: "driver_request.id")`, `timer("PT48H")`, `timer(cycle: "R/PT1H")`, `error("CARD_DECLINED")`, `signal("x")`, `escalation("LATE")`. The `<bpmn:message>` or `<bpmn:error>` element they need at the top of the file is created and referenced for you, and shared when two events use the same one.

**`on` means "if this happens here".** Inside a task's or scope's block it is a boundary event on that activity. Inside `first_of` it is one of the events being raced.

---

## 4. Leaving the line: guards, handlers, loops, jumps

This workflow exists to exercise what the demo's three don't. It is 44 lines of code and compiles to 29 BPMN elements (436 lines of XML).

```ruby
class FulfilOrder < Busybee::Workflow
  flow do
    start "Order placed"

    task :check_stock, input: { items: "order.items" }, output: { in_stock: "in_stock" }

    # A guard clause. The branch ends, so nothing rejoins and the main line
    # carries straight on.
    decide :in_stock? do
      branch "No", if: "in_stock = false" do
        task :notify_out_of_stock
        finish :order_rejected
      end
      otherwise "Yes"
    end

    # Several steps under one deadline. `on` in a scope's block is a boundary
    # event on the whole scope.
    scope :take_payment do
      repeat :payment_settled?, until: 'payment.status = "settled"', again: "No", done: "Yes" do
        task :charge_card, input: { amount: "order.total" }, output: { payment: "payment" } do
          # Like `rescue`: handle it, then carry on from after the task.
          on error("CARD_DECLINED") do
            task :request_new_card, input: { customer_id: "order.customer_id" }
          end
        end
      end

      on timer("P2D") do
        task :cancel_order
        finish :payment_timed_out
      end
    end

    task :pack_order do
      # Non-interrupting: packing continues, and a reminder goes out every hour.
      on timer(cycle: "R/PT1H"), interrupting: false do
        task :nudge_warehouse
      end
    end

    # Whichever happens first.
    first_of :await_courier do
      on message("courier_collected", key: "order.id")
      on timer("PT48H") do
        task :rebook_courier
        go_to :await_courier
      end
    end

    call :deliver, "Deliver Shipment", process: "deliver_shipment", input: { shipment: "order.shipment" }

    finish "Order fulfilled"

    # At any point while the order is open.
    whenever message("order_cancelled", key: "order.id"), :cancellation do
      task :refund_payment
      finish :order_cancelled, terminate: true
    end
  end
end
```

![fulfil_order, generated](images/fulfil_order_ruby.png)

**The guard clause.** You pointed out that a short side branch with its own end is BPMN's guard clause. It needs no special construct: a branch that ends in `finish` leaves nothing dangling. The layout then treats it the way you described. The main line goes to the first branch that *continues*, whatever order they were written in, and dead-end branches hang beneath it. Whatever comes next on the main line may sit above a hanging branch if it fits (see `Manager Sign Off` above `Notify Requester` in the [saga diagram](#6-layer-2-more-per-line)).

**Handlers behave like `rescue`.** `on error("CARD_DECLINED") do ... end` handles the error and then carries on from after the task, because the handler's flow joins the task's. End the handler with `finish` and it's an exit instead. A non-interrupting handler is a second token, so it gets its own end event rather than doubling up the main path.

**Loops.** Zeebe doesn't support BPMN's loop marker, so `repeat ... until:` compiles to an exclusive gateway with a default flow back to the start of the body, which is what you'd draw by hand.

**`go_to` is the escape hatch, and it is honest.** BPMN is a goto language. Structured blocks cover most real processes; the rest need an arbitrary edge. `go_to :await_courier` draws one sequence flow from here to that step, forwards or backwards. It is checked at build time: the target must exist and be in the same scope, since BPMN sequence flows can't cross a subprocess boundary.

With `go_to` and bare `gateway`s, any graph Zeebe accepts can be written. This is the textbook process that no nesting of blocks can express: C must wait for both A and B, but D only for B.

```ruby
class Unstructured < Busybee::Workflow
  flow do
    parallel :begin do
      branch do
        task :a
        go_to :a_and_b
      end
      branch do
        task :b
        parallel :after_b do
          branch { go_to :a_and_b }
          branch do
            task :d
            go_to :finally
          end
        end
      end
    end

    gateway :a_and_b, :parallel
    task :c
    gateway :finally, :parallel
    finish
  end
end
```

![unstructured, generated](images/unstructured_ruby.png)

It reads worse than the structured examples, as it should: it is as awkward as it is unusual. On the engine it does the right thing (D starts after B alone; C is held until A finishes too). It is also the one example where the generated diagram is visibly worse than a general-purpose layouter's, which section 5 comes back to.

---

## 5. Layout

You said rubyists don't want to care about this, and that pure Ruby with a readable result would be the best outcome. That's what the prototype does, and the block structure is what makes it cheap.

### How it works

There is no graph-layout algorithm. General BPMN layout is hard because a graph has no inherent shape. A block tree does: it says what is in sequence, what is an alternative, and what is nested. So layout is three passes of plain recursion over the same tree the compiler walks ([`layout.rb`](prototype/lib/busybee/workflow/layout.rb), 390 lines):

1. **Measure, bottom up.** Each fragment reports its width, and how far it reaches above and below its main line.
2. **Place, top down.** A sequence runs left to right along a line. Anything that leaves the line is stacked beneath it: later branches, handler paths, event subprocesses. This is your "top-to-bottom as the secondary axis".
3. **Route.** Three rules cover every flow the blocks can produce:
   - leaving the line for a lower row: drop first, then run right;
   - returning from a lower row: run right first, then rise (into the underside of a gateway, or up a shared trunk just before anything else);
   - same row: straight across.

Two refinements carry most of the visual quality:

- **Dead ends hang.** A branch or handler that ends (in `finish`, or because it's non-interrupting) doesn't hold up the main line. It hangs beneath, and following steps tuck in above it when they fit.
- **Jumps take a lane.** A `go_to` has no place in the structure, so it gets a horizontal lane clear of whatever lies between its ends: over the top when it goes backwards, matching how `repeat` draws its back edge, and underneath when it skips ahead.

The result is deterministic: two builds are byte-identical.

### Compared with the alternatives

`prepare_order`, three ways. Hand-drawn in Camunda Modeler:

![prepare_order, hand-drawn](images/prepare_order_hand.png)

Pure Ruby, from the block tree:

![prepare_order, generated](images/prepare_order_ruby.png)

[`bpmn-auto-layout`](https://github.com/bpmn-io/bpmn-auto-layout) 2.0.0-alpha.2 (Node), given the same file with its diagram stripped:

![prepare_order, bpmn-auto-layout](images/prepare_order_auto.png)

And `deliver_shipment` under `bpmn-auto-layout`, to set beside the two versions in [section 1](#1-what-it-looks-like):

![deliver_shipment, bpmn-auto-layout](images/deliver_shipment_auto.png)

| | Hand-drawn | Pure Ruby | bpmn-auto-layout 2.0-alpha |
|---|---|---|---|
| `deliver_shipment` width | 1547 px | 2122 px | 2979 px |
| `prepare_order` width | 1281 px | 1638 px | 1543 px, subprocesses collapsed |
| `ship_order` width | 948 px | 1037 px | 862 px, subprocess collapsed |
| Expanded subprocesses | yes | yes | **no** |
| Node overlaps (six examples) | none | none | none |
| Extra toolchain | a person and the Modeler | none | Node 22 |

What I found:

- **`bpmn-auto-layout` does not draw subprocesses expanded.** Both 2.0.0-alpha.2 and 1.3.0 collapse every subprocess to a task-sized box and put its contents on a separate drill-down plane. For workflows built around multi-instance subprocesses, which all three demo processes are, that loses the picture. I didn't find an option to change it, but I didn't read its source. It also emitted no diagram for the compensation associations in the saga example.
- **On flat processes it is clean, but sparse**: no overlaps, sensible branching, about 40% wider than the Ruby layout and nearly twice the hand-drawn width. Version 1.3.0 overlapped a gateway label with its gateway on `prepare_order`.
- **Hand-drawn is still the most compact.** The Ruby layout is 9%, 28% and 37% wider on the three demo processes, mainly because a person uses the space above the main line as well as below. The Ruby layout only goes down, by design.
- **On the unstructured example, `bpmn-auto-layout` does better than the Ruby layout.** Its picture of that graph ([`images/unstructured_auto.png`](images/unstructured_auto.png)) has no flow running underneath a task; mine does. That is what you'd expect: a general graph layouter earns its keep exactly where there is no block structure to lean on.
- **The Ruby layout handles everything it was given**: boundary events, non-interrupting handlers, event subprocesses, compensation handlers, loops, and jumps. All six example diagrams are in [`images/`](images/).

The engine doesn't need a diagram at all. I confirmed Zeebe 8.10.9 deploys a file with the diagram section removed. Layout is for people: Modeler and Operate can't draw a process without it.

**Recommendation: pure Ruby.** It is the only option of the three that draws these workflows as they'd be drawn by hand, and it adds no toolchain. Shelling out to `bpmn-auto-layout` is a reasonable optional fallback for the two cases where there is little or no block tree to recurse over: heavily `go_to`-based workflows, and diagrams imported from elsewhere.

### Where the layout is weak

- **`go_to` edges are routed by a simple rule, not by search.** They avoid nodes on their horizontal run and step sideways out of a blocked exit, but they can cross other flows, and in a dense unstructured graph they will. Structured flows never cross a node.
- **Labels are placed by estimate.** Text width is guessed at 6.2 px per character. A long gateway label can overlap a neighbour's.
- **It only stacks downward**, so a wide workflow with many alternatives gets tall.
- **Width.** Nothing wraps. A 40-step linear process is one very long line, as it would be from any left-to-right auto-layouter.

---

## 6. Layer 2: more per line

You said a higher-level, Temporal-like layer would be a very-nice-to-have if busybee were ever compared with Temporal. I explored it, and the conclusion I'd stand behind is this:

> **Layer 2 doesn't need a macro system. It is ordinary Ruby methods that call Layer 1.**

Because the flow block runs with `self` as a workflow instance, a "macro" is a method. busybee can ship some; an application can add its own in exactly the same way, as the `mark_order` helper in section 1 already does. Each one below is 10 to 20 lines in [`sugar.rb`](prototype/lib/busybee/workflow/sugar.rb).

```ruby
class BookTrip < Busybee::Workflow
  flow do
    start "Trip requested"

    guard :within_budget?, "trip.cost <= budget", otherwise: :over_budget do
      task :notify_requester
    end

    approval :manager_sign_off, by: "managers", form: "trip-sign-off" do
      finish :trip_declined
    end

    saga :bookings, on_failure: -> { apologise_and_stop } do
      task :book_flight, undo: :cancel_flight
      task :book_hotel, undo: :cancel_hotel

      retrying :payment, on: error("CARD_BUSY"), attempts: 3, wait: "PT1M",
                         give_up: -> { finish :payment_abandoned, error: "PAYMENT_FAILED" } do
        task :charge_card
      end
    end

    task :send_itinerary
    finish "Trip booked"
  end

  def apologise_and_stop
    task :apologise
    finish :trip_not_booked
  end
end
```

Those 25 lines of code compile to 35 BPMN elements and 26 flows (488 lines of XML):

![book_trip, generated](images/book_trip_ruby.png)

| Macro | Expands to |
|---|---|
| `guard` | an exclusive gateway and a default branch that ends |
| `approval` | a user task and an exclusive gateway |
| `retrying` | a subprocess, an error boundary event, a script task that counts attempts, a gateway, a timer, and a `go_to` back to the start |
| `saga` | a subprocess; a compensation boundary event and handler per undoable step; an interrupting error event subprocess containing a compensation throw and a script task; an exclusive gateway after the subprocess |
| `run` | a service task and a generated `Busybee::Worker` class |

The trade against Layer 1 is the one you'd expect: more power per line, and a diagram you didn't draw element by element. I'd keep the layers visibly separate in the docs for that reason.

### Why the engine-tested part matters: a finding

My first `saga` was wrong in a way nothing but execution revealed. It rolled back inside an error event subprocess and then rethrew, to be caught by a boundary event on the saga's subprocess. The XSD allows that, and Zeebe accepted it at deploy. At run time the undo tasks ran, and then the instance stopped with an incident:

```
UNHANDLED_ERROR_EVENT: Expected to throw an error event with the code 'TRIP_NOT_BOOKED',
but it was not caught. No error events are available in the scope.
```

On Zeebe 8.10.9, an error thrown from an interrupting event subprocess is not caught by a boundary event on the subprocess it interrupted. Wrapping it in a further subprocess didn't help either. I did not check Camunda's documentation or issue tracker for whether this is intended. A second probe confirmed the other constraint: once a scope has been interrupted from outside, its completed steps can no longer be compensated, so the rollback has to live inside it.

The expansion that works records the rollback in a variable and decides after the subprocess. It passes four engine examples, including a `retrying` that gives up inside a `saga` and triggers the rollback.

This is the best argument I found for Layer 2 existing at all. Compensation in BPMN is subtle enough that a correct saga is worth writing once, testing against the engine, and shipping.

### Inline Ruby steps

The most Temporal-like idea is the one that puts a workflow and its activities in one file:

```ruby
class Checkout < Busybee::Workflow
  flow do
    run :price_order do |items:, coupon: nil|
      subtotal = items.sum { |item| item["price"] * item["qty"] }
      { total: coupon == "HALF" ? subtotal / 2.0 : subtotal }
    end

    decide :needs_review? do
      branch "Yes", if: "total > 1000" do
        run(:flag_for_review) { |total:| { review_note: "high value (#{total})" } }
      end
      otherwise "No"
    end

    run :confirm do |total:, review_note: "none"|
      { confirmation: format("charged %.2f, review: %s", total, review_note) }
    end
  end
end
```

Each `run` block becomes a generated `Busybee::Worker` subclass with job type `checkout.price_order`, and so on, collected in `Checkout.workers`. The block is the body of `perform`. Its keyword parameters are its input contract: required ones are required of the job, and Ruby defaults apply when a variable is absent. The Hash it returns becomes process variables.

This runs on the real engine in the prototype: the blocks execute through `Worker.perform_job`, and Zeebe routes between them through the gateway. (The version in [`spec/engine_spec.rb`](prototype/spec/engine_spec.rb) has one more step at the end, a plain `task :report`, which the test uses to read the final variables.)

The distinction from Temporal is worth keeping clear, because it is busybee's actual position. In Temporal the control flow is code too, which is why it needs determinism rules and replay. Here **the control flow stays declarative and compiles to an artifact** that Operate can draw and an operator can inspect; only the leaves are Ruby. That's the gap you described closing, from the other side.

A caveat that needs a decision before this ships: editing a `run` block changes what a worker does for instances already in flight, with no new process version. That is already true of every busybee worker today, but putting the code inside the workflow makes it easier to forget.

### Sketched, not built

- **Ruby to FEEL.** Conditions are FEEL strings. A small expression builder could write them from Ruby (`vars.driver.id != nil` giving `= driver.id != null`), since `==`, `!=`, comparison and `&`/`|` are all overridable. Real `if` and `&&` are not, so it would always be a builder, never plain Ruby. Useful for catching typos; I'd treat it as optional.
- **Timeouts on waits.** `wait_for message(...), timeout: "P3D" do ... end` expanding to an event-based gateway with a timer arm.
- **Variable tracking.** The compiler knows every output mapping and every worker's declared outputs, so it could warn when a FEEL expression reads a variable nothing upstream sets. This needs a FEEL parser, at least for identifiers.

---

## 7. What busybee gets that a generic generator can't

This is where declaring workflows next to workers pays off, and it's the part I think is most distinctive.

**Tasks checked against the worker's own declarations.** Name the worker class instead of a job type, and the compiler reads what `Busybee::Worker` already knows:

```ruby
task :mark_order_shipping, worker: Oms::UpdateOrderStatusWorker, input: { ordr_id: "shipment.order_id" }
```

```
example is not a valid workflow:
  - task :mark_order_shipping passes `ordr_id`, which Oms::UpdateOrderStatusWorker doesn't declare
  - task :mark_order_shipping must set header `status`, which Oms::UpdateOrderStatusWorker requires
```

Those are real messages from the prototype, checked against the demo app's real worker classes. Today the same two mistakes surface as a failed job at run time, in production. Neither the Modeler nor any generic BPMN generator can catch them, because neither knows what the worker expects. Output mappings are checked the same way ("maps output `latitude`, which Oms::LoadOrderAddressWorker doesn't return").

**Errors in your terms, before deploy.** Every problem is reported by step id and DSL word, all at once, at build time:

```
- go_to :ship from :charge_card crosses a subprocess boundary, which BPMN sequence flows can't do;
  end the scope and decide after it, or throw an error out of it
- go_to :shipp from :charge_card points at a step that doesn't exist
- gateway :in_stock has a branch to :pack with no `if:` condition
- step :celebrate can never be reached: nothing flows into it
```

The alternative is Zeebe's deploy-time message, which is accurate but speaks XML (`Element: task - ERROR: Must have exactly one 'zeebe:taskDefinition' extension element`).

**A constant to point at.** `call :deliver, process: DeliverShipment` instead of a string. The same constant could serve `client.start_instance(DeliverShipment, vars:)`, `deploy_process(DeliverShipment, uniquify: true)` in specs, and the deployment tools planned for v0.5, which would then know the dependency order between workflows.

**The testing story already fits.** The engine specs in the prototype are busybee's existing helpers pointed at compiled classes. Nothing new was needed.

---

## 8. How it's built

```
  flow do ... end
        |
        |  DSL (dsl.rb, sugar.rb): each method records one fragment
        v
   Block tree  ----------------------------------------------+
   Sequence, Step, Scope, Split, Loop, Jump (tree.rb)        |
        |                                                    |
        |  Compiler (compiler.rb): walk the tree             |  Layout (layout.rb): walk
        |  carrying the dangling flows                       |  the same tree; measure,
        v                                                    |  place, route
   Graph (model.rb)  <--------- shapes and waypoints --------+
   nodes, flows, scopes
        |
        |  Validator (validator.rb): graph rules, worker contracts
        v
   Xml (xml.rb)  -->  .bpmn
```

The pieces, and why they're separate:

- **The DSL only records.** `task`, `decide` and the rest build a tree of plain objects and do nothing else. No graph exists while the block runs. This is what lets a step refer to one declared later, and what makes Layer 2 trivial: a macro is a method that records more fragments.
- **The tree is kept, not thrown away.** It is used twice: the compiler turns it into a graph, and the layout reads it for shape. Compiling straight to a graph while the block runs would be simpler and would lose the layout.
- **The graph knows nothing about the DSL.** It is nodes, flows and scopes. The validator and the XML writer read only that. A BPMN importer, if you ever want one, would produce the same graph.
- **Only `xml.rb` knows element names.** `incoming`, `outgoing`, `default`, `attachedToRef`, `messageRef` and the definitions-level `<bpmn:message>` elements are all derived there. Its output follows the shape Camunda Modeler writes.
- **Workflows are classes, and the flow block is lazy.** `flow do ... end` stores the block; nothing is built until the workflow is compiled. Workflows and workers can refer to each other freely, and a worker process pays nothing for workflow definitions at boot. The block runs under `instance_exec` on an instance of the class, which is why helper methods work.

### Generalizing it

Adding a BPMN construct touches a predictable set of places. A new kind of task is one DSL method and one `when` in the XML writer. A new block structure is a fragment class, an `emit_` method saying what it leaves dangling, and a `measure_`/`place_` pair. Compensation, the last construct I added, took about 50 lines across six files.

What a production version needs beyond the prototype:

- **The rest of Zeebe's element set.** Business rule, send, receive and manual tasks; link events; execution and task listeners; ad-hoc subprocesses; conditional events. All are leaf constructs of the kind above.
- **A fuller validator.** Zeebe's own deploy-time rules, ported so they report in DSL terms. The engine caught one rule mine missed during this work (a step id equal to the process id), which I then added.
- **A decision about pools, lanes and message flows.** Zeebe doesn't execute them; they're documentation. I left them out.
- **Lint.** The prototype isn't written to the gem's lint rules (155 offenses under them, mostly method-size metrics), and has its own scoped `.rubocop.yml` so the repo's lint run stays clean.

---

## Evidence

Everything here is rerun by [`prototype/tools/verify.sh`](prototype/tools/verify.sh). The engine is a real Zeebe **8.10.9** broker (the version pinned in `.env`) running as a plain Java process, since Docker wasn't available in this environment. 166 examples of the repo's own integration suite pass against it, so I trust it as a stand-in.

| Check | Result |
|---|---|
| Generated `ship_order`, `prepare_order`, `deliver_shipment` are semantically identical to the hand-drawn files | 3 of 3 equivalent (17, 36 and 47 compared facts) |
| The differ detects seeded changes (flipped condition, changed header, dropped default flow, rewired merge, changed correlation key, changed loop variable) | 6 of 6 detected |
| Zeebe accepts every generated file | 6 of 6 accepted |
| The demo app's own BPMN specs, unmodified, against the hand-drawn files (baseline) | 17 examples, 0 failures |
| The same specs against the generated files | 17 examples, 0 failures |
| Ruby-only workflows executed on the engine | 18 examples, 0 failures |
| Build-time validation, including worker contracts | 9 of 9 mistakes reported; the correct version passes |
| Two builds produce byte-identical output | yes |

The semantic differ ([`tools/bpmn_equiv.rb`](prototype/tools/bpmn_equiv.rb)) compares each element's type, name, scope, Zeebe extensions, event definition and multi-instance settings, and each flow's endpoints, condition, label and default-ness. It ignores what a generator is free to choose: flow ids, element order, the diagram, and the ids of unnamed start and end events inside subprocesses.

What the 18 engine examples cover: the guard exit; a rescue-style handler rejoining into a loop that runs until its condition holds; cancellation by correlated message at two different points; a saga that completes, one that rolls back everything, one that rolls back only what had run, and one rolled back by a retry giving up; retry with backoff succeeding and giving up; inline Ruby steps on both branches of a decision; an event race won by the message, and one won by the timer followed by a backwards `go_to`; inclusive branches taken and skipped; a multi-instance task; a timer; a script task; a non-interrupting timer event subprocess; and the unstructured join.

Not executed, only accepted at deploy: timer, message and signal start events; user tasks; escalation boundary events; and call activities. The first three can't be driven over gRPC alone. A call activity could be, but busybee's test helpers isolate each example to its own process instance and I didn't work around that to drive the child.

---

## What didn't come out well

**The diagram half of the generated file is noisy in a diff.** I inserted one task into `deliver_shipment` and compared the output. The semantic half changed by 17 lines: the new element and its two neighbours' references, which is as tight as it could be. The diagram half changed by 161 lines, because everything to the right of the new step moved 150 px. If generated BPMN is committed, reviewers will need to be told to read the top half and ignore the bottom, or the diagram section needs marking as generated in `.gitattributes`. This is inherent to any deterministic left-to-right layout, and it bears on the first decision below.

**The Ruby layout is up to 37% wider than hand-drawn.** Readable, not compact.

**`go_to` routing is the weakest part of the layout**, as described in section 5.

## What I didn't do

- **No BPMN-to-Ruby importer.** You confirmed Ruby as the single source of truth with an importer as a nice-to-have. The three demo conversions were done by hand. They took a few minutes each, which suggests an importer for structured diagrams is feasible; for unstructured ones it would have to fall back to `go_to`.
- **No integration into the gem.** Nothing under `lib/` is touched. There is no rake task, no deployment hook, no Rails autoloading.
- **No unit specs for the prototype's own classes.** It is tested end to end only: equivalence, engine behaviour, and validation messages. What a real test suite and shipped test helpers should look like is the subject of [the testing appendix](APPENDIX_TESTING.md).
- **No Operate.** The no-Docker engine runs without Elasticsearch, so I never saw a generated diagram in Operate itself. All renders are from bpmn-js, which is the library Operate and the Modeler draw with.
- **No verification of the academic citations** in the prior-art section beyond what's noted there.

---

## Decisions for you

These are the choices I made provisionally that are really yours.

1. **Is generated BPMN committed, or built at deploy?** Committing gives a reviewable artifact and a CI check that it's current, like `schema.rb`, at the cost of the noisy diagram diff. Building at deploy keeps the repo clean but removes the artifact from review. I'd commit it and mark the file generated. The deterministic output makes either workable.

2. **The vocabulary.** The words are a first draft and easy to change. The ones I'm least sure of:
   - `flow do` for the block (alternatives: `steps`, `process`).
   - `decide` / `branch if:` / `otherwise`. Ruby's `when` and `else` are taken. `branch if:` reads well and matches Rails' `if:` options, but `branch if x` without the colon is a confusing syntax error waiting to happen.
   - `scope` for an embedded subprocess, and `whenever` for an event subprocess.
   - `go_to`. I think the bluntness is right.
   - `run` for an inline Ruby step.

3. **Implicit merges by default.** The compiler adds a merge gateway only where semantics require one or you name one. That matches the demo files, but `bpmnlint`'s recommended rules flag it (`fake-join`), and some style guides want every merge explicit. It could be a setting.

4. **Should ids be required on gateways?** They're optional now, falling back to `parallel_1`. A positional id changes when you add a gateway earlier in the file, which matters for instance migration because tokens wait at joins. I'd lean towards requiring them, or a lint rule.

5. **Does `run` belong in busybee?** It is the most Temporal-like feature and the easiest to demo, but it blurs the line between deploying a process and deploying workers, and it carries the in-flight caveat from section 6.

6. **How much of Layer 2 ships in the gem** versus being documented as a pattern. `saga` earns its place by being hard to get right. `guard` and `approval` are conveniences an application could write in five lines.

---

## Prior art

Gathered by a research pass at the start. Items I did not verify myself are marked.

- **Camunda's Java fluent builder** (`Bpmn.createExecutableProcess()`, in both `camunda-bpmn-model` and `zeebe-bpmn-model`) is the nearest existing thing. It is a cursor API: branches and joins are made with `moveToLastGateway()`, `moveToNode(id)` and `connectTo(id)`. Its documentation says of its generated diagram, "Auto layout is not provided, therefore the elements of different branches may overlap." [Docs](https://docs.camunda.org/manual/latest/user-guide/model-api/bpmn-model-api/fluent-builder-api/).
- **Zeebe once had a YAML workflow format.** It was deprecated in 0.26 for having "gained little traction" and removed in 1.0. As far as I can tell it had no way to express boundary events, subprocesses or event-based gateways (that part is from memory, not from the archived docs). The lesson I took: a second authoring surface survives only if it compiles to full BPMN and has an escape hatch. [Archived docs](https://unsupported.docs.camunda.io/0.25/docs/components/zeebe/yaml-workflows).
- **No Ruby gem generates BPMN.** The `bpmn` gem (Connected Bits) executes BPMN; `beez` and `cloudmunda` were Zeebe worker gems, apparently unmaintained. The research found none that builds XML. This looks like an open gap.
- **Structured-first with an escape hatch is the common shape elsewhere.** AWS Step Functions' CDK has `Choice().when().otherwise().afterwards()` and `Parallel().branch()`, with loops made by pointing a `Choice` back at an earlier state. Airflow's `a >> [b, c] >> d` mixes both styles. (From memory, not checked against current docs.)
- **Text-to-BPMN notations** such as ProcessPiper's PiperFlow and `bpmn-as-code` are graph-style: declare nodes, then wire arrows. A join is a second arrow into the same node.
- **The theory behind "blocks plus goto".** The Refined Process Structure Tree (Vanhatalo, Völzer and Koehler, 2008) decomposes any process graph into sequences, bonds (a split with its matching join) and "rigids", which are everything else. Sequences and bonds are what blocks express; rigids are what `go_to` is for. Kiepuszewski, ter Hofstede and Bussler (2000) showed that some models with concurrency have no structured equivalent, which is why the escape hatch can't be designed away; the `Unstructured` example above is of that kind. Polyvyanyy, García-Bañuelos and Dumas ([2010, 2012](https://arxiv.org/abs/1108.2384)) characterize which acyclic models can be restructured. (Citations from the research pass; I did not read the papers.)
- **`bpmn-auto-layout`** ([bpmn-io](https://github.com/bpmn-io/bpmn-auto-layout)) is the realistic external layout option; my findings on it are in section 5.
