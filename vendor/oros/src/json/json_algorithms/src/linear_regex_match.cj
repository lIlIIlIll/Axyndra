/* Adapted for Oros from yjson 419990fa8978f45ae2537c06b598bccb61e960e0.
 * Apache-2.0: see third_party/yjson/LICENSE in the source distribution. */
package oros_json_algorithms

// A match owns both frontiers. Only consuming atoms enter them, once per position.
class LinearRegexMatch {
    private let states: Array<LinearRegexState>
    private let budget: LinearRegexBudget
    private let seen: Array<Int64>
    private let pending: Array<Int64>
    private var active: Array<Int64>
    private var spare: Array<Int64>
    private var size: Int64 = 0
    private var accepted = false
    private var position: Int64 = 0
    private var previous = r'\u{0}'
    private var current = None<Rune>

    init(states: Array<LinearRegexState>, budget: LinearRegexBudget) {
        this.states = states
        this.budget = budget
        seen = Array<Int64>(states.size, repeat: -1)
        pending = Array<Int64>(states.size, repeat: 0)
        active = Array<Int64>(states.size, repeat: 0)
        spare = Array<Int64>(states.size, repeat: 0)
    }

    func run(input: String, start: Int64, full: Bool, iRegexp: Bool): Bool {
        let scalars = input.runes()
        current = scalars.next()
        addClosure(start)
        while (let Some(value) <- current) {
            if (!full && accepted) { return true }
            if (full && size == 0) { return false }
            previous = value
            current = scalars.next()
            // Generation starts at zero and never exceeds input.size, even at EOF.
            position++
            let count = size
            size = 0
            accepted = false
            let old = active
            active = spare
            spare = old
            for (index in 0..count) {
                let state = states[old[index]]
                budget.step()
                if (state.atom.getOrThrow().matches(value, iRegexp)) { addClosure(state.out1) }
            }
            if (!full) { addClosure(start) }
        }
        accepted
    }

    private func addClosure(initial: Int64): Unit {
        var index = initial
        var depth = 0
        while (true) {
            if (index >= 0 && seen[index] != position) {
                seen[index] = position
                budget.step()
                let state = states[index]
                match (state.kind) {
                    case LinearRegexStateKind.Split =>
                        // Only a first visit can defer out2: at most one entry per split.
                        pending[depth] = state.out2
                        depth++
                        index = state.out1
                        continue
                    case LinearRegexStateKind.Epsilon =>
                        index = state.out1
                        continue
                    case LinearRegexStateKind.Accept => accepted = true
                    case LinearRegexStateKind.Atom =>
                        if (advance(state.atom.getOrThrow().kind, index)) {
                            index = state.out1
                            continue
                        }
                }
            }
            if (depth == 0) { return }
            depth--
            index = pending[depth]
        }
    }

    private func advance(kind: LinearRegexAtomKind, index: Int64): Bool {
        match (kind) {
            case LinearRegexAtomKind.Begin => position == 0
            case LinearRegexAtomKind.End => current.isNone()
            case LinearRegexAtomKind.WordBoundary | LinearRegexAtomKind.NonWordBoundary =>
                let before = position > 0 && linearRegexIsWord(previous)
                let after = if (let Some(value) <- current) { linearRegexIsWord(value) } else { false }
                match (kind) {
                    case LinearRegexAtomKind.WordBoundary => before != after
                    case _ => before == after
                }
            case _ =>
                active[size] = index
                size++
                false
        }
    }
}

