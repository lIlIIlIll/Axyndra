package oros_json_algorithms

private const Alphabet: Int64 = 128
private const MaxSubsets: Int64 = 16
private const MaxStates: Int64 = 32
private const MaxRanges: Int64 = 8

// Rows are numbered from one. Zero is the empty subset, a permanent rejection
// because no new search can start after the initial Begin assertion.
class SchemaRegexTable {
    private let transitions: Array<UInt8>
    private let accepting: Array<Bool>

    private init(transitions: Array<UInt8>, accepting: Array<Bool>) {
        this.transitions = transitions
        this.accepting = accepting
    }

    static func compile(states: Array<LinearRegexState>, start: Int64, allowance: Int64): Option<SchemaRegexTable> {
        let count = states.size
        if (count < 3 || count > MaxStates) { return None }
        // Reserve the whole attempt, including one bounded scan per transition.
        if (allowance < count * count + Alphabet * (count + MaxSubsets)) { return None }
        if (!isAnchoredAscii(states, start)) { return None }
        let transitions = Array<UInt8>(MaxSubsets * Alphabet, repeat: 0)
        let accepting = Array<Bool>(MaxSubsets, repeat: false)
        if (!SchemaSubsetBuilder(states).fill(states[start].out1, transitions, accepting)) { return None }
        Some(SchemaRegexTable(transitions, accepting))
    }

    func matches(text: String, budget: LinearRegexBudget): Bool {
        budget.step()
        var row: Int64 = 1
        for (offset in 0..text.size) {
            budget.step()
            let symbol = Int64(text[offset])
            // Every consuming atom is ASCII-only, so the first non-ASCII byte is decisive.
            if (symbol >= Alphabet) { return false }
            row = Int64(transitions[(row - 1) * Alphabet + symbol])
            if (row == 0) { return false }
        }
        accepting[row - 1]
    }
}

// Prove anchoring from edges, not spelling: alternatives can bypass a textual ^ or $.
private func isAnchoredAscii(states: Array<LinearRegexState>, start: Int64): Bool {
    let endIndex = states.size - 2
    let accept = states.size - 1
    if (!isBegin(states[start]) || !isEnd(states[endIndex]) || states[endIndex].out1 != accept) { return false }
    for (index in 0..accept) {
        let state = states[index]
        if (state.out1 == start || state.out2 == start) { return false }
        if (index == endIndex) { continue }
        if (state.out1 == accept || state.out2 == accept) { return false }
        if (index != start && let Some(atom) <- state.atom && !asciiConsumer(atom)) { return false }
    }
    true
}

private func isBegin(state: LinearRegexState): Bool {
    if (let Some(atom) <- state.atom) {
        match (atom.kind) { case LinearRegexAtomKind.Begin => return true; case _ => () }
    }
    false
}

private func isEnd(state: LinearRegexState): Bool {
    if (let Some(atom) <- state.atom) {
        match (atom.kind) { case LinearRegexAtomKind.End => return true; case _ => () }
    }
    false
}

private func asciiConsumer(atom: LinearRegexAtom): Bool {
    match (atom.kind) {
        case LinearRegexAtomKind.Literal => atom.literal <= r'\u{7f}'
        case LinearRegexAtomKind.CharacterClass =>
            let group = atom.characterClass.getOrThrow()
            if (group.negated || group.terms.size > MaxRanges) { return false }
            for (term in group.terms) {
                match (term.kind) {
                    case LinearRegexClassTermKind.Range =>
                        if (term.negated || term.upper > r'\u{7f}') { return false }
                    case _ => return false
                }
            }
            true
        case _ => false
    }
}

private class SchemaSubsetBuilder {
    private let states: Array<LinearRegexState>
    private let successors: Array<Int64>
    private let consumers = Array<Int64>(Alphabet, repeat: 0)
    private let subsets = Array<Int64>(MaxSubsets, repeat: 0)
    private var count: Int64 = 1
    private var visited: Int64 = 0

    init(states: Array<LinearRegexState>) {
        this.states = states
        successors = Array<Int64>(states.size, repeat: 0)
    }

    // Mark before descending: even nullable cycles have at most MaxStates frames plus one revisit.
    private func closure(index: Int64): Int64 {
        let bit: Int64 = 1 << index
        if ((visited & bit) != 0) { return 0 }
        visited |= bit
        let state = states[index]
        match (state.kind) {
            case LinearRegexStateKind.Split => closure(state.out1) | closure(state.out2)
            case LinearRegexStateKind.Epsilon => closure(state.out1)
            case _ => bit
        }
    }

    private func prepare(): Unit {
        for (index in 0..states.size - 2) {
            if (let Some(atom) <- states[index].atom) {
                if (isBegin(states[index])) { continue }
                visited = 0
                successors[index] = closure(states[index].out1)
                markConsumers(atom, 1 << index)
            }
        }
    }

    // isAnchoredAscii admits only ASCII literals and positive, inclusive ASCII ranges.
    private func markConsumers(atom: LinearRegexAtom, bit: Int64): Unit {
        if (let Some(group) <- atom.characterClass) {
            for (term in group.terms) {
                for (symbol in Int64(UInt32(term.lower))..=Int64(UInt32(term.upper))) {
                    consumers[symbol] |= bit
                }
            }
        } else {
            consumers[Int64(UInt32(atom.literal))] |= bit
        }
    }

    private func destination(active: Int64): Int64 {
        var target: Int64 = 0
        for (index in 0..states.size) {
            if ((active & (1 << index)) != 0) { target |= successors[index] }
        }
        for (index in 0..count) {
            if (subsets[index] == target) { return index + 1 }
        }
        if (count == MaxSubsets) { return 0 }
        subsets[count] = target
        count++
        count
    }

    private func fillRow(row: Int64, transitions: Array<UInt8>): Bool {
        var previous: Int64 = 0
        var next: Int64 = 0
        for (symbol in 0..Alphabet) {
            let active = subsets[row] & consumers[symbol]
            if (active == 0) { continue }
            // Equal sets of consuming states have the same successor closure.
            if (active != previous) {
                next = destination(active)
                if (next == 0) { return false }
                previous = active
            }
            transitions[row * Alphabet + symbol] = UInt8(next)
        }
        true
    }

    func fill(first: Int64, transitions: Array<UInt8>, accepting: Array<Bool>): Bool {
        prepare()
        visited = 0
        subsets[0] = closure(first)
        var row: Int64 = 0
        while (row < count) {
            // End is a terminal marker, not an epsilon edge before EOF.
            accepting[row] = (subsets[row] & (1 << (states.size - 2))) != 0
            if (!fillRow(row, transitions)) { return false }
            row++
        }
        true
    }
}
