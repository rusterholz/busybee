# frozen_string_literal: true

module Busybee
  class Workflow
    # Diagram layout by structural recursion over the block tree. There is no
    # graph-layout algorithm here: a sequence runs left to right along a main
    # line, and anything that leaves that line (later branches, handlers, event
    # subprocesses) is stacked beneath it. Each fragment reports how wide it is
    # and how far it reaches above and below its line; its parent places it.
    # The result is deterministic, so a one-step change to the workflow is a
    # small, readable change to the generated file.
    class Layout
      Shape = Struct.new(:x, :y, :w, :h, :dock_y, :label) do
        def left = x
        def right = x + w
        def top = y
        def bottom = y + h
        def cx = x + (w / 2.0)
      end

      SIZE = { task: [100, 80], gateway: [50, 50], event: [36, 36] }.freeze
      HGAP = 50          # between neighbours on a line
      VGAP = 30          # between stacked rows
      PAD_X = 30         # inside a subprocess box
      PAD_TOP = 40
      PAD_BOTTOM = 30
      LANE = 16          # one horizontal channel for a go_to
      LOOP_LANE = 28     # headroom above a loop for its back edge
      LINE = 14          # label line height
      CHAR = 6.2         # rough label character width
      ORIGIN = [160, 80].freeze

      def initialize(process, tree)
        @process = process
        @tree = tree
        @loop_channel = {}
        @lanes = Hash.new { |h, k| h[k] = [] }
      end

      def run
        measure(@tree)
        place(@tree, ORIGIN[0], ORIGIN[1] + @tree.up)
        @process.root.each_scope { |scope| route(scope) }
      end

      private

      # ---- Pass 1, bottom up: how big is each fragment? ---------------------

      def measure(fragment)
        fragment.hang = nil
        case fragment
        when Tree::Sequence then measure_sequence(fragment)
        when Tree::Scope then measure_host(fragment, *box(fragment))
        when Tree::Step then measure_host(fragment, *extent(fragment.node))
        when Tree::Split then measure_split(fragment)
        when Tree::Loop then measure_loop(fragment)
        else size(fragment, 0, 0, 0)
        end
        fragment
      end

      def size(fragment, width, up, down)
        fragment.w = width
        fragment.up = up
        fragment.down = down
      end

      # Width, and reach above and below the line, of one node with its label.
      def extent(node)
        lines = node.name.to_s.lines.size
        if node.gateway?
          [50, 25 + (lines.zero? || node.props[:label] == :corner ? 0 : 6 + (LINE * lines)), 25]
        elsif node.event?
          [36, 18, 18 + (lines.zero? ? 0 : 4 + (LINE * lines))]
        else
          [100, 40, 40]
        end
      end

      def box(scope)
        inner = measure(scope.inner)
        lanes = scope.model.channels * LANE
        [inner.span + (2 * PAD_X), PAD_TOP + inner.up + lanes, inner.depth + PAD_BOTTOM + lanes]
      end

      # Items left to right. An item that fits above an earlier item's hanging
      # rows goes there; one that doesn't waits until they're past.
      def measure_sequence(sequence)
        inline, floating = sequence.visible.partition { |item| !floating?(item) }
        x = 0
        hangs = []
        xs = inline.map do |item|
          measure(item)
          blocked = hangs.select { |reach, top, _| reach + HGAP > x && item.depth + VGAP > top }
          x = [x, blocked.map(&:first).max + HGAP].max if blocked.any?
          hangs << [x + item.hang[0], item.hang[1], item.hang[2]] if item.hang
          x.tap { x += item.w + HGAP }
        end
        width = [x - HGAP, 0].max
        down = inline.map(&:down).max || 0
        reach = hangs.map(&:first).max.to_i
        if reach > width && floating.empty?
          sequence.hang = [reach, hangs.map { |h| h[1] }.min, hangs.map(&:last).max]
        else
          width = [width, reach].max
          down = [down, *hangs.map(&:last)].max
        end
        below = floating.map do |item|
          measure(item)
          width = [width, item.span].max
          (down + VGAP + item.up).tap { |y| down = y + item.depth }
        end
        sequence.rows = { xs: xs, floating: below }
        size(sequence, width, inline.map(&:up).max || 0, down)
      end

      # A node and the handler paths beneath it: the ones that rejoin the line
      # first, then the dead ends, which hang.
      def measure_host(step, host_w, host_up, host_down)
        ordered = step.handlers.partition(&:live).flatten
        ordered.each_with_index do |handler, i|
          measure(handler.body)
          handler.at = [host_w - 30 - (i * 44), 18].max
          handler.offset = nil
        end
        rows = ordered.reject { |h| h.body.visible.empty? }
        live, dead = rows.partition(&:live)
        width = host_w
        down = stack(live, host_down) { |h| width = [width, h.at + 48 + h.body.span].max }
        down = [down, host_down + 24].max if ordered.any?
        if dead.any?
          top = [down, host_down + VGAP].max
          reach = 0
          bottom = stack(dead, top) { |h| reach = [reach, h.at + 48 + h.body.span].max }
          reach > width ? step.hang = [reach, top + VGAP, bottom] : down = bottom
        end
        up = host_up
        closer_x = nil
        if step.closer
          closer_w, closer_up, = extent(step.closer)
          closer_x = width + HGAP
          width = closer_x + closer_w
          up = [up, closer_up].max
        end
        step.rows = { host: [host_w, host_up, host_down], closer_x: closer_x }
        size(step, width, up, down)
      end

      # A gateway and its branches: the first that flows on takes the line,
      # the rest that flow on stack beneath it, and the dead ends hang last.
      def measure_split(split)
        gateway_w, up, down = extent(split.gateway)
        split.branches.each do |branch|
          measure(branch.body)
          branch.offset = nil
        end
        live, dead = split.branches.partition(&:live)
        live, dead = split.branches, [] if live.empty?
        main, *lower = live
        main.offset = 0
        up = [up, main.body.up].max
        down = stack(drawn(lower), [down, main.body.depth].max)
        widest = live.map { |b| b.body.span }.max
        x0 = gateway_w + HGAP
        width = widest.zero? ? gateway_w : x0 + widest
        closer_x = nil
        if split.closer
          closer_w, closer_up, closer_down = extent(split.closer)
          closer_x = widest.zero? ? x0 : x0 + widest + HGAP
          width = closer_x + closer_w
          up = [up, closer_up].max
          down = [down, closer_down].max
        end
        if drawn(dead).any?
          top = [down, 40].max
          bottom = stack(drawn(dead), top)
          reach = x0 + dead.map { |b| b.body.span }.max
          reach > width ? split.hang = [reach, top + VGAP, bottom] : down = bottom
        end
        split.rows = { x0: x0, closer_x: closer_x }
        size(split, width, up, down)
      end

      def drawn(branches) = branches.reject { |b| b.body.jump_only? }

      # Stack rows beneath `down`, recording each one's offset from the line,
      # and return the new bottom.
      def stack(rows, down)
        rows.each do |row|
          row.offset = down + VGAP + row.body.up
          down = row.offset + row.body.depth
          yield row if block_given?
        end
        down
      end

      def measure_loop(loop)
        body = measure(loop.body)
        gateway_w, gateway_up, gateway_down = extent(loop.gateway)
        lead = loop.entry_gateway ? 50 + HGAP : 0
        loop.rows = { lead: lead }
        size(loop, lead + body.span + HGAP + gateway_w, [body.up, gateway_up].max + LOOP_LANE,
             [body.depth, gateway_down].max)
      end

      def floating?(item) = item.is_a?(Tree::Scope) && item.node.props[:triggered_by]

      # ---- Pass 2, top down: where does each fragment go? -------------------

      def place(fragment, x, anchor)
        case fragment
        when Tree::Sequence then place_sequence(fragment, x, anchor)
        when Tree::Step then place_host(fragment, x, anchor)
        when Tree::Split then place_split(fragment, x, anchor)
        when Tree::Loop then place_loop(fragment, x, anchor)
        end
      end

      def place_sequence(sequence, x, anchor)
        inline, floating = sequence.visible.partition { |item| !floating?(item) }
        inline.each_with_index { |item, i| place(item, x + sequence.rows[:xs][i], anchor) }
        floating.each_with_index { |item, i| place(item, x, anchor + sequence.rows[:floating][i]) }
      end

      def place_host(step, x, anchor)
        host_w, host_up, host_down = step.rows[:host]
        if step.is_a?(Tree::Scope)
          step.node.shape = Shape.new(x, anchor - host_up, host_w, host_up + host_down, anchor)
          place(step.inner, x + PAD_X, anchor)
        else
          put(step.node, x, anchor)
        end
        edge = anchor + host_down
        step.handlers.each do |handler|
          handler.node.shape = Shape.new(x + handler.at - 18, edge - 18, 36, 36, edge)
          place(handler.body, x + handler.at + 48, anchor + handler.offset) if handler.offset
        end
        put(step.closer, x + step.rows[:closer_x], anchor) if step.closer
      end

      def place_split(split, x, anchor)
        put(split.gateway, x, anchor)
        split.branches.each do |branch|
          next unless branch.offset

          branch.row_y = anchor + branch.offset
          place(branch.body, x + split.rows[:x0], branch.row_y)
        end
        put(split.closer, x + split.rows[:closer_x], anchor) if split.closer
      end

      def place_loop(loop, x, anchor)
        lead = loop.rows[:lead]
        put(loop.entry_gateway, x, anchor) if loop.entry_gateway
        place(loop.body, x + lead, anchor)
        put(loop.gateway, x + lead + loop.body.span + HGAP, anchor)
        @loop_channel[loop] = anchor - loop.up + 10
      end

      def put(node, x, anchor)
        kind = node.gateway? ? :gateway : (node.event? ? :event : :task)
        w, h = SIZE[kind]
        node.shape = Shape.new(x, anchor - (h / 2), w, h, anchor)
        node.shape.label = label(node, node.shape) if node.name && kind != :task
      end

      def label(node, shape)
        lines = node.name.lines.map(&:chomp)
        w = (lines.map(&:size).max * CHAR) + 8
        h = LINE * lines.size
        return [shape.left - w + 6, shape.top - h + 6, w, h] if node.props[:label] == :corner

        [shape.cx - (w / 2), node.gateway? ? shape.top - 6 - h : shape.bottom + 4, w, h]
      end

      # ---- Pass 3: draw the flows -------------------------------------------
      #
      # Three rules cover every flow the blocks can produce. Leaving the line
      # for a lower row: drop first, then run right. Returning from a lower
      # row: run right first, then rise. Same row: straight across. A go_to
      # has no place in the structure, so it gets a lane clear of whatever lies
      # between its ends: over the top when it goes back, as a loop does, and
      # underneath when it skips ahead.

      def route(scope)
        scope.flows.each do |flow|
          source = @process.nodes_by_id[flow.source]
          target = @process.nodes_by_id[flow.target]
          flow.waypoints =
            case flow.route
            when Tree::Loop then over(source.shape, target.shape, @loop_channel[flow.route])
            when :jump then jump(scope, source.shape, target.shape)
            else structured(flow, source, target)
            end
          flow.label_at = flow_label(flow) if flow.name
        end
        scope.associations.each do |link|
          from = @process.nodes_by_id[link.source].shape
          to = @process.nodes_by_id[link.target].shape
          link.waypoints = [[from.cx, from.bottom], [from.cx, to.dock_y], [to.left, to.dock_y]]
        end
      end

      def structured(flow, source, target)
        from = source.shape
        to = target.shape
        row = flow.via&.row_y
        drop = [[from.cx, from.bottom], [from.cx, to.dock_y], [to.left, to.dock_y]]
        if source.type == :boundary_event
          return drop if to.dock_y > from.bottom

          [[from.cx, from.bottom], [from.cx, from.bottom + 14], *rise(target, from.bottom + 14)]
        elsif row && row > from.dock_y + 1
          (to.dock_y - row).abs < 1 ? drop : [[from.cx, from.bottom], [from.cx, row], *rise(target, row)]
        elsif (from.dock_y - to.dock_y).abs < 1
          [[from.right, from.dock_y], [to.left, to.dock_y]]
        elsif to.dock_y < from.dock_y
          [[from.right, from.dock_y], *rise(target, from.dock_y)]
        else
          drop
        end
      end

      # Arriving from a lower row at height y: into the underside of a
      # gateway, or up a shared trunk just left of anything else.
      def rise(target, y)
        to = target.shape
        return [[to.cx, y], [to.cx, to.bottom]] if target.gateway?

        trunk = to.left - (HGAP / 2)
        [[trunk, y], [trunk, to.dock_y], [to.left, to.dock_y]]
      end

      def over(from, to, y) = [[from.cx, from.top], [from.cx, y], [to.cx, y], [to.cx, to.top]]

      def jump(scope, from, to)
        if (from.dock_y - to.dock_y).abs < 1 && to.left > from.right && clear?(scope, from, to)
          return [[from.right, from.dock_y], [to.left, to.dock_y]]
        end

        left, right = [from.cx, to.cx].minmax
        between = scope.nodes.map(&:shape).select { |shape| shape.right > left && shape.left < right }
        back = to.cx <= from.cx
        y = back ? between.map(&:top).min - LANE : between.map(&:bottom).max + LANE
        y = lane(scope, left, right, y, back ? -LANE : LANE)
        leave(scope, from, y, back) + [[to.cx, y], [to.cx, back ? to.top : to.bottom]]
      end

      # Out of a shape and up (or down) to a lane: straight from its middle if
      # nothing is in the way, otherwise out of its side and round.
      def leave(scope, from, y, back)
        edge = back ? from.top : from.bottom
        blocked = lambda do |x|
          low, high = [edge, y].minmax
          scope.nodes.map(&:shape).any? { |s| s != from && s.left < x && s.right > x && s.top < high && s.bottom > low }
        end
        return [[from.cx, edge], [from.cx, y]] unless blocked.(from.cx)

        x = [from.right + 14, from.left - 14].find { |candidate| !blocked.(candidate) } || from.cx
        side = x > from.cx ? from.right : from.left
        [[side, from.dock_y], [x, from.dock_y], [x, y]]
      end

      # The first free height for a horizontal run, stepping away from the
      # diagram until it doesn't share a stretch with an earlier go_to.
      def lane(scope, left, right, y, step)
        y += step while @lanes[scope].any? { |l, r, at| at == y && l < right && r > left }
        @lanes[scope] << [left, right, y]
        y
      end

      def clear?(scope, from, to)
        scope.nodes.none? do |node|
          shape = node.shape
          shape.left < to.left && shape.right > from.right && shape.top < from.dock_y && shape.bottom > from.dock_y &&
            shape != from && shape != to
        end
      end

      def flow_label(flow)
        (x, y), (x2, y2) = flow.waypoints
        w = (flow.name.size * CHAR) + 6
        return [x + 6, y - 18, w, LINE] unless x2 == x

        y2 > y ? [x + 6, y + 4, w, LINE] : [x - w - 4, y - 20, w, LINE]
      end
    end
  end
end
