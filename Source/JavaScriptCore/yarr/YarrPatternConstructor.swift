// Copyright (C) 2009-2023 Apple Inc. All rights reserved.
// Copyright (C) 2010 Peter Varga (pvarga@inf.u-szeged.hu), University of Szeged
// Copyright (C) 2025 Tetsuharu Ohzeki <tetsuharu.ohzeki@gmail.com>.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
// OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

internal import CxxStdlib
internal import JSCSwiftBoundary
import Synchronization

// The constructor's parse scratch between compiles, as YarrByteCompiler.swift keeps its term storage: at most
// 16 KB of terms, 4 KB of alternatives and 4 KB of the base class constructor's lists are kept.
private struct ConstructorScratch: ~Copyable {
    static let termCapacity = 16 * 1024 / MemoryLayout<PatternTerm>.stride
    static let alternativeCapacity = 4 * 1024 / MemoryLayout<PatternAlternative>.stride
    static let characterClassListBytes = 4 * 1024

    var terms = UniqueArray<PatternTerm>()
    var alternatives = UniqueArray<PatternAlternative>()
    var characterClassLists = CharacterClassConstructorLists()

    // The capacity of the terms, alternatives and class lists, in bytes.
    var capacityBytes: Int {
        terms.capacity * MemoryLayout<PatternTerm>.stride
            + alternatives.capacity * MemoryLayout<PatternAlternative>.stride
            + (characterClassLists.matches8.capacity + characterClassLists.matches32.capacity)
            * MemoryLayout<UInt32>.stride
            + (characterClassLists.ranges8.capacity + characterClassLists.ranges32.capacity)
            * MemoryLayout<CharacterRange>.stride
    }
}

// The constructor's scratch and the model's spare column sets share one lock, so that a parse takes both in one
// critical section; neither is waited for when another thread holds it.
private struct YarrPatternSpareStorage: ~Copyable {
    var constructorScratch = ConstructorScratch()
    var columnSets = UniqueArray<YarrPatternColumnsSpareBuffers>()
}

private let yarrPatternSpareStorage = Mutex(YarrPatternSpareStorage())

// The model's columns between JIT compiles, as YarrJITContext.swift keeps the context's buffers: at most `count` sets,
// each kept at count 0 and only while its columns' capacity is at most `bytes`, and its class pool only while that is
// at most `classPoolBytes`. Taken by a parse whose cap it fits and given back by finish() for a model nothing else
// uses; a model the bytecode compiler consumes keeps its columns.
private struct YarrPatternColumnsSpareBuffers: ~Copyable {
    static let count = 2
    static let bytes = 64 * 1024
    static let classPoolBytes = 8 * 1024

    var disjunctions = UniqueArray<PatternDisjunction>()
    var alternativeColumn = UniqueArray<PatternAlternative>()
    var termColumn = UniqueArray<PatternTerm>()
    var characterClasses = UniqueArray<CharacterClass>()
    var characterClassPool = CharacterClassPool()

    // The capacity of the four columns, in bytes.
    var columnsCapacityBytes: Int {
        disjunctions.capacity * MemoryLayout<PatternDisjunction>.stride
            + alternativeColumn.capacity * MemoryLayout<PatternAlternative>.stride
            + termColumn.capacity * MemoryLayout<PatternTerm>.stride
            + characterClasses.capacity * MemoryLayout<CharacterClass>.stride
    }

    // The capacity of the columns and the class pool, in bytes.
    var capacityBytes: Int {
        columnsCapacityBytes + characterClassPool.capacityBytes
    }

    consuming func give() {
        disjunctions.removeAll()
        alternativeColumn.removeAll()
        termColumn.removeAll()
        characterClasses.removeAll()
        if columnsCapacityBytes > Self.bytes {
            return
        }
        characterClassPool.removeAll()
        if characterClassPool.capacityBytes > Self.classPoolBytes {
            characterClassPool = CharacterClassPool()
        }
        var disjunctions: UniqueArray<PatternDisjunction>? = Optional(disjunctions)
        var alternativeColumn: UniqueArray<PatternAlternative>? = Optional(alternativeColumn)
        var termColumn: UniqueArray<PatternTerm>? = Optional(termColumn)
        var characterClasses: UniqueArray<CharacterClass>? = Optional(characterClasses)
        var characterClassPool: CharacterClassPool? = Optional(characterClassPool)
        _ = yarrPatternSpareStorage.withLockIfAvailable { storage in
            if storage.columnSets.count < Self.count,
                let disjunctions = disjunctions.take(),
                let alternativeColumn = alternativeColumn.take(),
                let termColumn = termColumn.take(),
                let characterClasses = characterClasses.take(),
                let characterClassPool = characterClassPool.take()
            {
                storage.columnSets.append(
                    YarrPatternColumnsSpareBuffers(
                        disjunctions: disjunctions,
                        alternativeColumn: alternativeColumn,
                        termColumn: termColumn,
                        characterClasses: characterClasses,
                        characterClassPool: characterClassPool
                    )
                )
            }
        }
    }
}

@available(*, unavailable)
extension YarrPatternColumnsSpareBuffers: Sendable {}

// Frees the constructor's spare scratch and the model's spare column sets, under one lock (yarrReleaseSpareStorage in
// YarrByteCompiler.swift).
func releaseSparePatternStorage() {
    yarrPatternSpareStorage.withLock { $0 = YarrPatternSpareStorage() }
}

// The bytes of the constructor's scratch kept between parses, its terms, alternatives and class lists by capacity.
private func yarrSpareConstructorScratchBytesForTesting() -> Int {
    yarrPatternSpareStorage.withLock { storage in
        storage.constructorScratch.capacityBytes
    }
}

// yarrConstructorScratchStepsForTesting (YarrJITTestEntries.cpp): a parse with the constructor's scratch store held, as
// another thread's parse would hold it, leaves the store unchanged, and yarrReleaseSpareStorage empties it. Then, with
// the spare column sets [small, large], a parse capped at the small set's capacity takes the small set from under the
// large one. Last, a parse that ends in an error gives its set back at finish(), for the next parse to take.
@_expose(Cxx)
func yarrConstructorScratchStepsForTesting() {
    yarrParseForConstructorScratchStepsForTesting()
    let before = yarrSpareConstructorScratchBytesForTesting()
    precondition(before != 0, "a parse kept no scratch")
    yarrPatternSpareStorage.withLock { _ in
        yarrParseForConstructorScratchStepsForTesting()
    }
    precondition(yarrSpareConstructorScratchBytesForTesting() == before, "a store in use was changed")
    yarrReleaseSpareStorage()
    precondition(yarrSpareConstructorScratchBytesForTesting() == 0, "the release left the constructor's scratch")

    let short = Array("a(b|c)".utf8)
    let long = Array(String(repeating: "ab(c|d)[x-z]", count: 20).utf8)
    let small = yarrParseForSpareColumnsStepsForTesting(short, spareColumnsMaximumBytes: nil)
    let large = yarrParseForSpareColumnsStepsForTesting(long, spareColumnsMaximumBytes: nil)
    small.finish()
    large.finish()
    let capacities = yarrSpareColumnsCapacityBytesForTesting()
    precondition(capacities.count == 2 && capacities[0] < capacities[1], "the store is not [small, large]")
    let reparsed = yarrParseForSpareColumnsStepsForTesting(short, spareColumnsMaximumBytes: capacities[0])
    precondition(yarrSpareColumnsCapacityBytesForTesting() == [capacities[1]], "the set under a larger one was not taken")
    reparsed.finish()
    yarrReleaseSpareStorage()

    let unclosed = Array("a(".utf8) + long
    var error = YarrErrorCode.noError
    let failed = yarrCompilePattern(
        unclosed.span,
        flags: 0,
        executionMode: .includeSubpatterns,
        allowRegExpBufferBoundaries: false,
        error: &error
    )
    precondition(error != YarrErrorCode.noError, "the pattern parsed")
    failed.finish()
    precondition(yarrSpareColumnsCapacityBytesForTesting().count == 1, "a parse error gave no set back")
    yarrReleaseSpareStorage()
}

// The spare column sets' capacities, bottom to top.
private func yarrSpareColumnsCapacityBytesForTesting() -> [Int] {
    yarrPatternSpareStorage.withLock { storage in
        storage.columnSets.indices.map { storage.columnSets[$0].capacityBytes }
    }
}

// A parse of `characters` without an error, with the spare column cap of a creation.
private func yarrParseForSpareColumnsStepsForTesting(
    _ characters: [UInt8],
    spareColumnsMaximumBytes: Int?
) -> YarrPatternModel {
    var error = YarrErrorCode.noError
    let pattern = yarrCompilePattern(
        characters.span,
        flags: 0,
        executionMode: .includeSubpatterns,
        allowRegExpBufferBoundaries: false,
        spareColumnsMaximumBytes: spareColumnsMaximumBytes,
        error: &error
    )
    precondition(error == YarrErrorCode.noError, "the pattern did not parse")
    return pattern
}

// A parse of a pattern with terms, alternatives and a class.
private func yarrParseForConstructorScratchStepsForTesting() {
    let characters = Array("a(b|c)[x-z]+d".utf8)
    var error = YarrErrorCode.noError
    _ = yarrCompilePattern(
        characters.span,
        flags: 0,
        executionMode: .includeSubpatterns,
        allowRegExpBufferBoundaries: false,
        error: &error
    )
    precondition(error == YarrErrorCode.noError, "the pattern did not parse")
}

// Test-only (yarrJITFrameStepsForTesting's spare cases in YarrJITContext.swift): how many spare column sets are kept.
func yarrSparePatternColumnsCountForTesting() -> Int {
    yarrPatternSpareStorage.withLock { $0.columnSets.count }
}

extension YarrPatternModel {
    /// Ends a model nothing else will use: its columns are kept for the next parse.
    consuming func finish() {
        YarrPatternColumnsSpareBuffers(
            disjunctions: disjunctions,
            alternativeColumn: alternativeColumn,
            termColumn: termColumn,
            characterClasses: characterClasses,
            characterClassPool: characterClassPool
        )
        .give()
    }
}

// WTF's CheckedUint32 with RecordOverflow: the sum is kept in 64 bits, and the passes check hasOverflowed after each
// add, which is of less than 2^34.
private struct CheckedUint32 {
    private var storage: UInt64

    init(_ value: UInt32) {
        storage = UInt64(value)
    }

    var hasOverflowed: Bool { storage > UInt64(UInt32.max) }

    var value: UInt32 {
        precondition(!hasOverflowed)
        return UInt32(truncatingIfNeeded: storage)
    }

    static func += (lhs: inout CheckedUint32, rhs: UInt32) {
        lhs.storage += UInt64(rhs)
    }

    static func += (lhs: inout CheckedUint32, rhs: CheckedUint32) {
        lhs.storage += rhs.storage
    }

    static func *= (lhs: inout CheckedUint32, rhs: UInt32) {
        lhs.storage *= UInt64(rhs)
    }
}

private enum TriState {
    case `false`
    case `true`
    case indeterminate
}

// Where a disjunction's alternatives or an alternative's terms start. While the parse builds a range it is open, in
// the constructor's scratch, and firstAlternative or firstTerm holds its scratch start complemented (so negative);
// once committed it holds the range's start in the model's column.
private enum PatternRangeStart {
    case scratch(Int)
    case column(Int)

    init(encoded: Int) {
        self = encoded < 0 ? .scratch(~encoded) : .column(encoded)
    }

    var encoded: Int {
        switch self {
        case .scratch(let start): ~start
        case .column(let start): start
        }
    }
}

extension PatternDisjunction {
    fileprivate var alternativesStart: PatternRangeStart {
        get { PatternRangeStart(encoded: firstAlternative) }
        set { firstAlternative = newValue.encoded }
    }

    // The scratch start of alternatives that are open; callers assert they are.
    fileprivate var openAlternativesStart: Int { ~firstAlternative }
}

extension PatternAlternative {
    fileprivate var termsStart: PatternRangeStart {
        get { PatternRangeStart(encoded: firstTerm) }
        set { firstTerm = newValue.encoded }
    }

    // The scratch start of terms that are open; callers assert they are.
    fileprivate var openTermsStart: Int { ~firstTerm }
}

// MARK: - The constructor

// The parser's delegate that builds a YarrPatternModel, and the passes over it.
struct YarrPatternConstructor: YarrParserDelegate, ~Copyable {
    private struct UnresolvedForwardReference {
        var alternative: PatternAlternativeIndex
        var termIndex: Int
        var namedGroup: YarrGroupName?
    }

    private struct ParenthesisContext: ~Copyable {
        // The enclosing groups' contexts, the innermost on top, each packed in one word: flags in the high half,
        // matchDirection in bits 8-15, invert in bit 1 and isModifier in bit 0 (a UniqueArray<UInt64>, a type the
        // generator already uses, so the first nested group of a process instantiates no type).
        private var backingStack = UniqueArray<UInt64>()
        private var stackDepth: UInt32 = 0
        var isModifier = false
        var invert = false
        var matchDirection = YarrMatchDirection.forward
        var flags: UInt32 = 0

        mutating func push() {
            assert(stackDepth < .max)
            if stackDepth > 0 {
                backingStack.append(
                    UInt64(flags) << 32 | UInt64(matchDirection.rawValue) << 8 | (invert ? 2 : 0) | (isModifier ? 1 : 0)
                )
            }
            stackDepth += 1

            // isModifier should only apply to one frame at a time
            isModifier = false
        }

        mutating func pop() {
            assert(stackDepth > 0)
            stackDepth -= 1
            if stackDepth > 0 {
                let context = backingStack.removeLast()
                isModifier = context & 1 != 0
                invert = context & 2 != 0
                matchDirection = (context >> 8) & 1 == 0 ? .forward : .backward
                flags = UInt32(truncatingIfNeeded: context >> 32)
            } else {
                isModifier = false
                invert = false
                matchDirection = .forward
                flags = 0
            }
        }

        mutating func reset() {
            backingStack.removeAll()
            stackDepth = 0
            isModifier = false
            invert = false
            matchDirection = .forward
            flags = 0
        }
    }

    var pattern: YarrPatternModel
    private var alternative: PatternAlternativeIndex
    // The parse builds into two scratch stacks: the open alternatives' terms, the innermost on top, and the
    // open disjunctions' alternatives likewise; a range is committed to the model's column, contiguous, when it
    // closes (PatternRangeStart). A copy of a group (copyDisjunction) commits straight to the columns. The scratch is
    // kept between compiles in `yarrPatternSpareStorage` (reused up to a cap; yarrReleaseSpareStorage frees it).
    private var termScratch = UniqueArray<PatternTerm>()
    private var alternativeScratch = UniqueArray<PatternAlternative>()
    private var baseCharacterClassConstructor: CharacterClassConstructor
    // The nested classes' constructors, the innermost on top. A popped one is reset and kept in
    // `spareCharacterClassConstructors` for the next nested class of this parse, up to a cap.
    private var characterClassStack = UniqueArray<CharacterClassConstructor>()
    private var spareCharacterClassConstructors = UniqueArray<CharacterClassConstructor>()
    private var forwardReferencesInLookbehind: [UnresolvedForwardReference] = []
    private let stackLimit: UInt
    private(set) var error = YarrErrorCode.noError
    private var invertCharacterClass = false
    private var parenthesisContext = ParenthesisContext()
    private let initialFlags: UInt32
    private var flags: UInt32

    // At most 4 spare nested constructors of at most 4 KB of lists each are kept during a parse.
    private static let spareCharacterClassConstructorCount = 4
    private static let spareCharacterClassConstructorListBytes = 4 * 1024

    // The last spare column set whose capacity is at most `spareColumnsMaximumBytes` (any set, when it is nil) is
    // taken; a larger one is left for a later parse.
    init(flags: UInt32, executionMode: ExecutionMode, spareColumnsMaximumBytes: Int? = nil) {
        // The scratch and the columns are taken into locals, so that the lock is entered once and the constructor is
        // initialized in place. A parse on another thread holding the store leaves this one with empty scratch and
        // columns.
        var scratch = ConstructorScratch()
        var disjunctions = UniqueArray<PatternDisjunction>()
        var alternativeColumn = UniqueArray<PatternAlternative>()
        var termColumn = UniqueArray<PatternTerm>()
        var characterClasses = UniqueArray<CharacterClass>()
        var characterClassPool = CharacterClassPool()
        _ = yarrPatternSpareStorage.withLockIfAvailable { storage in
            swap(&storage.constructorScratch, &scratch)
            guard
                let index = storage.columnSets.indices.last(where: { index in
                    spareColumnsMaximumBytes.map { storage.columnSets[index].capacityBytes <= $0 } ?? true
                })
            else {
                return
            }
            swap(&storage.columnSets[index].disjunctions, &disjunctions)
            swap(&storage.columnSets[index].alternativeColumn, &alternativeColumn)
            swap(&storage.columnSets[index].termColumn, &termColumn)
            swap(&storage.columnSets[index].characterClasses, &characterClasses)
            swap(&storage.columnSets[index].characterClassPool, &characterClassPool)
            _ = storage.columnSets.remove(at: index)
        }
        Self.addBody(to: &disjunctions, alternativeScratch: &scratch.alternatives)

        pattern = YarrPatternModel(flags: flags, executionMode: executionMode)
        pattern.disjunctions = disjunctions
        pattern.alternativeColumn = alternativeColumn
        pattern.termColumn = termColumn
        pattern.characterClasses = characterClasses
        pattern.characterClassPool = characterClassPool
        termScratch = scratch.terms
        alternativeScratch = scratch.alternatives
        baseCharacterClassConstructor = CharacterClassConstructor(
            isCaseInsensitive: pattern.ignoreCase,
            compileMode: pattern.compileMode,
            lists: scratch.characterClassLists
        )
        stackLimit = JSC.Yarr.yarrStackLimit()
        initialFlags = flags
        self.flags = flags
        alternative = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        parenthesisContext.flags = initialFlags
    }

    // Gives the parse's scratch back for the next compile, emptied, unless it grew past the cap.
    private mutating func returnScratch() {
        termScratch.removeAll()
        alternativeScratch.removeAll()
        baseCharacterClassConstructor.reset()
        let keepsTerms =
            termScratch.capacity <= ConstructorScratch.termCapacity
            && alternativeScratch.capacity <= ConstructorScratch.alternativeCapacity
        let keepsCharacterClassLists =
            baseCharacterClassConstructor.listsCapacityBytes <= ConstructorScratch.characterClassListBytes
        if !keepsTerms && !keepsCharacterClassLists {
            return
        }
        // Dropped when another thread holds the store.
        _ = yarrPatternSpareStorage.withLockIfAvailable { storage in
            if keepsTerms {
                swap(&storage.constructorScratch.terms, &termScratch)
                swap(&storage.constructorScratch.alternatives, &alternativeScratch)
            }
            if keepsCharacterClassLists {
                baseCharacterClassConstructor.swapLists(with: &storage.constructorScratch.characterClassLists)
            }
        }
    }

    // The body and its first alternative, open, in empty columns and scratch; the alternative is the current one.
    private static func addBody(
        to disjunctions: inout UniqueArray<PatternDisjunction>,
        alternativeScratch: inout UniqueArray<PatternAlternative>
    ) {
        assert(disjunctions.isEmpty && alternativeScratch.isEmpty)
        var body = PatternDisjunction()
        body.alternativesStart = .scratch(0)
        body.alternativeCount = 1
        disjunctions.append(body)
        var firstAlternative = PatternAlternative(parent: YarrPatternModel.body, firstSubpatternId: 1)
        firstAlternative.termsStart = .scratch(0)
        alternativeScratch.append(firstAlternative)
    }

    // A new disjunction, open, at the end of the disjunction column.
    private mutating func openDisjunction(parent: PatternAlternativeIndex?) -> Int {
        var disjunction = PatternDisjunction()
        disjunction.parent = parent
        disjunction.alternativesStart = .scratch(alternativeScratch.count)
        disjunction.alternativeCount = 0
        pattern.disjunctions.append(disjunction)
        return pattern.disjunctions.count - 1
    }

    // A new alternative, open, of the innermost open disjunction; it becomes the current alternative.
    private mutating func openAlternative(_ newAlternative: PatternAlternative, in disjunction: Int) {
        let start = pattern.disjunctions[disjunction].openAlternativesStart
        assert(start >= 0 && start + pattern.disjunctions[disjunction].alternativeCount == alternativeScratch.count)
        var newAlternative = newAlternative
        newAlternative.termsStart = .scratch(termScratch.count)
        newAlternative.termCount = 0
        alternativeScratch.append(newAlternative)
        pattern.disjunctions[disjunction].alternativeCount += 1
        alternative = PatternAlternativeIndex(disjunction: disjunction, alternative: pattern.disjunctions[disjunction].alternativeCount - 1)
    }

    // The current alternative's terms go to the term column.
    private mutating func commitCurrentAlternative() {
        let start = currentAlternative.openTermsStart
        assert(start >= 0 && start + currentAlternative.termCount == termScratch.count)
        let first = pattern.termColumn.count
        pattern.appendTerms(termScratch, from: start)
        termScratch.removeLast(currentAlternative.termCount)
        currentAlternative.termsStart = .column(first)
    }

    // The innermost open disjunction's alternatives, whose terms are committed, go to the alternative column.
    private mutating func commitDisjunction(_ disjunction: Int) {
        let start = pattern.disjunctions[disjunction].openAlternativesStart
        assert(start >= 0 && start + pattern.disjunctions[disjunction].alternativeCount == alternativeScratch.count)
        pattern.commitAlternatives(alternativeScratch, from: start, to: disjunction)
        alternativeScratch.removeLast(alternativeScratch.count - start)
    }

    // The body's last alternative and the body, once the parse has ended without an error.
    mutating func commitBody() {
        commitCurrentAlternative()
        commitDisjunction(YarrPatternModel.body)
        assert(termScratch.isEmpty && alternativeScratch.isEmpty)
    }

    // An alternative, open or committed: the parse's reads go through these, which find an open range in the scratch.
    private subscript(alternativeAt index: PatternAlternativeIndex) -> PatternAlternative {
        get {
            let disjunction = pattern.disjunctions[index.disjunction]
            precondition(index.alternative >= 0 && index.alternative < disjunction.alternativeCount)
            switch disjunction.alternativesStart {
            case .scratch(let start):
                return alternativeScratch[start + index.alternative]
            case .column(let start):
                return pattern.alternativeColumn[start + index.alternative]
            }
        }
        set {
            let disjunction = pattern.disjunctions[index.disjunction]
            precondition(index.alternative >= 0 && index.alternative < disjunction.alternativeCount)
            switch disjunction.alternativesStart {
            case .scratch(let start):
                alternativeScratch[start + index.alternative] = newValue
            case .column(let start):
                pattern.alternativeColumn[start + index.alternative] = newValue
            }
        }
    }

    private subscript(termAt index: PatternAlternativeIndex, i: Int) -> PatternTerm {
        get {
            let owner = self[alternativeAt: index]
            precondition(i >= 0 && i < owner.termCount)
            switch owner.termsStart {
            case .scratch(let start):
                return termScratch[start + i]
            case .column(let start):
                return pattern.termColumn[start + i]
            }
        }
        set {
            let owner = self[alternativeAt: index]
            precondition(i >= 0 && i < owner.termCount)
            switch owner.termsStart {
            case .scratch(let start):
                termScratch[start + i] = newValue
            case .column(let start):
                pattern.termColumn[start + i] = newValue
            }
        }
    }

    // The current alternative's terms, which are open and on top of the term scratch.
    private var currentTermCount: Int { currentAlternative.termCount }

    private subscript(currentTerm i: Int) -> PatternTerm {
        get { self[termAt: alternative, i] }
        set { self[termAt: alternative, i] = newValue }
    }

    private mutating func removeLastCurrentTerm() {
        assert(currentAlternative.openTermsStart + currentAlternative.termCount == termScratch.count)
        _ = termScratch.removeLast()
        currentAlternative.termCount -= 1
    }

    mutating func resetForReparsing() {
        pattern.resetForReparsing()
        termScratch.removeAll()
        alternativeScratch.removeAll()
        baseCharacterClassConstructor.reset()
        characterClassStack.removeAll()
        spareCharacterClassConstructors.removeAll()
        error = YarrErrorCode.noError
        parenthesisContext.reset()
        parenthesisContext.flags = flags
        forwardReferencesInLookbehind.removeAll()

        Self.addBody(to: &pattern.disjunctions, alternativeScratch: &alternativeScratch)
        alternative = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)

        flags = initialFlags
    }

    var abortedDueToError: Bool { error != YarrErrorCode.noError }
    var abortErrorCode: UInt32 { error }

    private var ignoreCase: Bool { flags & YarrFlag.ignoreCase != 0 }
    private var multiline: Bool { flags & YarrFlag.multiline != 0 }
    private var dotAll: Bool { flags & YarrFlag.dotAll != 0 }
    private var parenthesisMatchDirection: YarrMatchDirection { parenthesisContext.matchDirection }
    private var isSafeToRecurse: Bool { JSC.Yarr.yarrIsSafeToRecurse(stackLimit) }

    private var currentAlternative: PatternAlternative {
        get { self[alternativeAt: alternative] }
        set { self[alternativeAt: alternative] = newValue }
    }

    // Out of line, so that the callers that do not build their term in place share one copy of appendTermInPlace.
    @inline(never)
    private mutating func appendTerm(_ term: PatternTerm) {
        appendTermInPlace(term)
    }

    // appendTerm, inlined into a hot caller so that the term is built in its scratch slot rather than in a temporary
    // that is then copied there.
    @inline(always)
    private mutating func appendTermInPlace(_ term: PatternTerm) {
        assert(currentAlternative.openTermsStart + currentAlternative.termCount == termScratch.count)
        termScratch.append(term)
        countAppendedTerm()
    }

    // Increments the current alternative's term count in place, looking the alternative up once.
    private mutating func countAppendedTerm() {
        let disjunction = pattern.disjunctions[alternative.disjunction]
        precondition(alternative.alternative >= 0 && alternative.alternative < disjunction.alternativeCount)
        switch disjunction.alternativesStart {
        case .scratch(let start):
            alternativeScratch[start + alternative.alternative].termCount += 1
        case .column(let start):
            pattern.alternativeColumn[start + alternative.alternative].termCount += 1
        }
    }

    private mutating func withCurrentCharacterClassConstructor<Result>(
        _ body: (inout CharacterClassConstructor) -> Result
    ) -> Result {
        if characterClassStack.isEmpty {
            return body(&baseCharacterClassConstructor)
        }
        return body(&characterClassStack[characterClassStack.count - 1])
    }

    private mutating func takeCurrentCharacterClass() -> CharacterClass {
        if characterClassStack.isEmpty {
            return baseCharacterClassConstructor.takeCharacterClass(into: &pattern.characterClassPool)
        }
        return characterClassStack[characterClassStack.count - 1].takeCharacterClass(into: &pattern.characterClassPool)
    }

    private mutating func appendToCurrentCharacterClass(_ characterClass: CharacterClass, invert: Bool) {
        func append(_ other: borrowing CharacterClassView, to constructor: inout CharacterClassConstructor) {
            if !invert {
                constructor.append(other)
            } else {
                constructor.appendInverted(other)
            }
        }

        if characterClassStack.isEmpty {
            append(pattern.inlinedClassView(characterClass), to: &baseCharacterClassConstructor)
        } else {
            append(pattern.inlinedClassView(characterClass), to: &characterClassStack[characterClassStack.count - 1])
        }
    }

    private mutating func addUserCharacterClass(_ characterClass: CharacterClass) -> CharacterClassReference {
        pattern.characterClasses.append(characterClass)
        return .user(pattern.characterClasses.count - 1)
    }

    // The alternative holding the parentheses term whose disjunction holds `index`, or nil for the body's.
    private func enclosingAlternative(of index: PatternAlternativeIndex) -> PatternAlternativeIndex? {
        pattern.disjunctions[self[alternativeAt: index].parent].parent
    }

    private mutating func addCaptureGroupForName(_ groupName: YarrGroupName, _ subpatternId: UInt32) {
        assert(subpatternId != 0)

        pattern.hasNamedCaptureGroups = true

        let rareData = pattern.ensureRareData()
        // One lookup: the default inserts the group's entry when the name is new.
        let indexCount = Self.appendParenIndex(
            subpatternId,
            duplicateNamedGroupId: pattern.numDuplicateNamedCaptureGroups + 1,
            to: &rareData.namedGroupToParenIndices[groupName, default: []]
        )
        if indexCount == 2 {
            while rareData.captureGroupNames.count < subpatternId {
                rareData.captureGroupNames.append(nil)
            }
            rareData.captureGroupNames.append(groupName)
        } else if indexCount == 3 {
            // This named group is now a duplicate.
            pattern.numDuplicateNamedCaptureGroups += 1
        }
    }

    // Adds `subpatternId` to a named group's indices, empty for a new name, and returns their count: a new name's are
    // [subpatternId, subpatternId]; the second group of a name turns indices[0] into its duplicateNamedGroupId.
    private static func appendParenIndex(
        _ subpatternId: UInt32,
        duplicateNamedGroupId: UInt32,
        to indices: inout [UInt32]
    ) -> Int {
        if indices.isEmpty {
            indices = [subpatternId, subpatternId]
            return 2
        }
        if indices.count == 2 {
            indices[0] = duplicateNamedGroupId
        }
        indices.append(subpatternId)
        return indices.count
    }

    private mutating func tryConvertingForwardReferencesToBackreferences() {
        //  There are forward references that could actually be lookbehind back references.
        for reference in forwardReferencesInLookbehind {
            if let namedGroup = reference.namedGroup {
                guard let indices = pattern.rareData?.namedGroupToParenIndices[namedGroup] else {
                    continue
                }
                self[termAt: reference.alternative, reference.termIndex].backReferenceSubpatternId = indices[indices.count - 1]
                assert(self[termAt: reference.alternative, reference.termIndex].type == .namedForwardReference)
                self[termAt: reference.alternative, reference.termIndex].type = .namedBackReference
                pattern.containsBackreferences = true
            } else {
                let subpatternId = self[termAt: reference.alternative, reference.termIndex].backReferenceSubpatternId
                if subpatternId != 0 && subpatternId <= pattern.numSubpatterns {
                    assert(self[termAt: reference.alternative, reference.termIndex].type == .numberedForwardReference)
                    self[termAt: reference.alternative, reference.termIndex].type = .numberedBackReference
                    pattern.containsBackreferences = true
                }
            }
        }

        forwardReferencesInLookbehind.removeAll()
    }

    // MARK: Assertions

    private mutating func markStartsWithBOLIfLeading() {
        if currentTermCount == 0 && !parenthesisContext.invert && parenthesisMatchDirection == .forward {
            currentAlternative.startsWithBOL = true
            currentAlternative.containsBOL = true
            pattern.containsBOL = true
        }
    }

    mutating func assertionBOL() {
        markStartsWithBOLIfLeading()
        appendTerm(PatternTerm(type: .assertionBOL, flags: flags, matchDirection: parenthesisMatchDirection))
    }

    mutating func assertionEOL() {
        appendTerm(PatternTerm(type: .assertionEOL, flags: flags))
    }

    mutating func assertionBOI() {
        markStartsWithBOLIfLeading()
        appendTerm(PatternTerm(type: .assertionBOI, flags: flags, matchDirection: parenthesisMatchDirection))
    }

    mutating func assertionEOI(withOptionalLineTerminator: Bool) {
        appendTerm(PatternTerm.eoi(withOptionalLineTerminator: withOptionalLineTerminator, flags: flags))
    }

    mutating func assertionWordBoundary(invert: Bool) {
        appendTerm(PatternTerm(type: .assertionWordBoundary, flags: flags, invert: invert))
    }

    // MARK: Characters and classes

    mutating func atomPatternCharacter(_ ch: UInt32, hyphenIsRange: Bool) {
        // We handle case-insensitive checking of unicode characters which do have both
        // cases by handling them as if they were defined using a CharacterClass.
        if !ignoreCase || (isASCII(ch) && !pattern.eitherUnicode) {
            appendTermInPlace(PatternTerm(character: ch, flags: flags, matchDirection: parenthesisMatchDirection))
            return
        }

        let info = CanonicalizationRange(for: ch, unicode: pattern.eitherUnicode)
        if info.type == .unique {
            appendTermInPlace(PatternTerm(character: ch, flags: flags, matchDirection: parenthesisMatchDirection))
            return
        }

        withCurrentCharacterClassConstructor { $0.putUnicodeIgnoreCase(ch, info) }
        let newCharacterClass = takeCurrentCharacterClass()
        let reference = addUserCharacterClass(newCharacterClass)
        appendTerm(PatternTerm(characterClass: reference, invert: false, flags: flags, matchDirection: parenthesisMatchDirection))
    }

    private mutating func unicodeCharacterClass(
        for unicodeClassID: BuiltInCharacterClassID,
        ignoreCase: Bool,
        invert: Bool
    ) -> CharacterClassReference {
        assert(unicodeClassID.rawValue >= BuiltInCharacterClassID.baseUnicodeProperty.rawValue)

        let ignoreCase = ignoreCase && pattern.eitherUnicode
        let invert = invert && ignoreCase && !pattern.unicodeSets
        // Property IDs are far below 2^30.
        let key = unicodeClassID.rawValue &<< 2 | (ignoreCase ? 2 : 0) | (invert ? 1 : 0)
        if let index = pattern.rareData?.unicodePropertiesCached[key] {
            return .user(index)
        }
        var characterClass = pattern.characterClassPool.appendUnicodePropertyCharacterClass(unicodeClassID)
        if ignoreCase {
            if invert {
                var inverted = invertedCharacterClass(pattern.inlinedClassView(characterClass), compileMode: pattern.compileMode)
                characterClass = inverted.takeCharacterClass(into: &pattern.characterClassPool)
            }
            var constructor = CharacterClassConstructor(isCaseInsensitive: true, compileMode: pattern.compileMode)
            constructor.putUnicodeIgnoreCase(pattern.inlinedClassView(characterClass))
            characterClass = constructor.takeCharacterClass(into: &pattern.characterClassPool)
            if invert {
                var inverted = invertedCharacterClass(pattern.inlinedClassView(characterClass), compileMode: pattern.compileMode)
                characterClass = inverted.takeCharacterClass(into: &pattern.characterClassPool)
            }
        }
        let reference = addUserCharacterClass(characterClass)
        pattern.ensureRareData().unicodePropertiesCached[key] = pattern.characterClasses.count - 1
        return reference
    }

    // The terms of a class with strings: a non-capturing group with an alternative per string, then one for the
    // class's single characters, if it has any.
    private mutating func addStringAlternatives(
        _ characterClass: CharacterClass,
        singleCharacters: (_ flags: UInt32, _ matchDirection: YarrMatchDirection) -> PatternTerm
    ) {
        atomParenthesesSubpatternBegin(capture: false, groupName: nil)
        var alternativeCount = 0
        for stringIndex in 0..<characterClass.strings.count {
            if alternativeCount != 0 {
                disjunction(.forNextAlternative)
            }
            let length = pattern.inlinedClassView(characterClass).string(stringIndex).count
            for characterIndex in 0..<length {
                atomPatternCharacter(pattern.inlinedClassView(characterClass).string(stringIndex)[characterIndex], hyphenIsRange: false)
            }
            alternativeCount += 1
        }

        if characterClass.hasSingleCharacters {
            if alternativeCount != 0 {
                disjunction(.forNextAlternative)
            }
            appendTerm(singleCharacters(flags, parenthesisMatchDirection))
        }

        atomParenthesesEnd()
    }

    mutating func atomBuiltInCharacterClass(_ classID: BuiltInCharacterClassID, invert: Bool) {
        let direction = parenthesisMatchDirection
        switch classID {
        case .digit:
            appendTerm(PatternTerm(characterClass: .shared(.digits), invert: invert, flags: flags, matchDirection: direction))
        case .space:
            appendTerm(PatternTerm(characterClass: .shared(.spaces), invert: invert, flags: flags, matchDirection: direction))
        case .word:
            let shared: SharedCharacterClass = pattern.eitherUnicode && ignoreCase ? .wordUnicodeIgnoreCaseChar : .wordchar
            appendTerm(PatternTerm(characterClass: .shared(shared), invert: invert, flags: flags, matchDirection: direction))
        case .dot:
            assert(!invert)
            if dotAll {
                appendTerm(PatternTerm(characterClass: .shared(.anyCharacter), invert: false, flags: flags, matchDirection: direction))
            } else {
                appendTerm(PatternTerm(characterClass: .shared(.newline), invert: true, flags: flags, matchDirection: direction))
            }
        default:
            let reference = unicodeCharacterClass(for: classID, ignoreCase: ignoreCase, invert: invert)
            let characterClass = pattern[characterClass: reference]
            if characterClass.hasStrings {
                addStringAlternatives(characterClass) { flags, matchDirection in
                    PatternTerm(characterClass: reference, invert: invert, flags: flags, matchDirection: matchDirection)
                }
                return
            }
            appendTerm(PatternTerm(characterClass: reference, invert: invert, flags: flags, matchDirection: direction))
        }
    }

    mutating func atomCharacterClassBegin(invert: Bool) {
        invertCharacterClass = invert

        // We may have modifiers, so set case sensitivity on the fly
        let ignoreCase = ignoreCase
        withCurrentCharacterClassConstructor { $0.setIsCaseInsensitive(ignoreCase) }
    }

    mutating func atomCharacterClassAtom(_ ch: UInt32) {
        withCurrentCharacterClassConstructor { $0.putChar(ch) }
    }

    mutating func atomCharacterClassRange(_ begin: UInt32, _ end: UInt32) {
        withCurrentCharacterClassConstructor { $0.putRange(begin, end) }
    }

    mutating func atomCharacterClassBuiltIn(_ classID: BuiltInCharacterClassID, invert: Bool) {
        assert(classID != .dot)

        let shared: SharedCharacterClass
        switch classID {
        case .digit:
            shared = invert ? .nondigits : .digits
        case .space:
            shared = invert ? .nonspaces : .spaces
        case .word:
            if pattern.eitherUnicode && ignoreCase {
                shared = invert ? .nonwordUnicodeIgnoreCaseChar : .wordUnicodeIgnoreCaseChar
            } else {
                shared = invert ? .nonwordchar : .wordchar
            }
        default:
            // The lookup adds the class to the pattern, so it must run before the pattern is read.
            let reference = unicodeCharacterClass(for: classID, ignoreCase: ignoreCase, invert: invert)
            appendToCurrentCharacterClass(pattern[characterClass: reference], invert: invert)
            return
        }
        appendToCurrentCharacterClass(shared.characterClass, invert: false)
    }

    mutating func atomClassStringDisjunction(_ disjunctionStrings: [[UInt32]]) {
        withCurrentCharacterClassConstructor { $0.atomClassStringDisjunction(disjunctionStrings) }
    }

    mutating func atomCharacterClassSetOp(_ setOp: CharacterClassSetOp) {
        withCurrentCharacterClassConstructor { $0.combiningSetOp(setOp) }
    }

    mutating func atomCharacterClassPushNested(invert: Bool) {
        var nested =
            spareCharacterClassConstructors.popLast()
            ?? CharacterClassConstructor(isCaseInsensitive: ignoreCase, compileMode: pattern.compileMode)
        nested.setIsCaseInsensitive(ignoreCase)
        characterClassStack.append(nested)
        invertCharacterClass = invert
    }

    mutating func atomCharacterClassPopNested(invert: Bool) {
        if characterClassStack.isEmpty {
            return
        }

        if invertCharacterClass {
            characterClassStack[characterClassStack.count - 1].invertMatches()
        }

        var nested = characterClassStack.removeLast()
        withCurrentCharacterClassConstructor { $0.performSetOp(with: nested) }
        invertCharacterClass = invert

        nested.reset()
        if spareCharacterClassConstructors.count < Self.spareCharacterClassConstructorCount
            && nested.listsCapacityBytes <= Self.spareCharacterClassConstructorListBytes
        {
            spareCharacterClassConstructors.append(nested)
        }
    }

    mutating func atomCharacterClassEnd() {
        if withCurrentCharacterClassConstructor({ $0.hasInvertedStrings }) {
            error = YarrErrorCode.negatedClassSetMayContainStrings
            return
        }

        let newCharacterClass = takeCurrentCharacterClass()
        withCurrentCharacterClassConstructor { $0.reset() }
        let index = pattern.characterClasses.count
        let reference = CharacterClassReference.user(index)
        let invert = invertCharacterClass

        func characterClassTerm(flags: UInt32) -> PatternTerm {
            if !invert && newCharacterClass.anyCharacter {
                return PatternTerm(characterClass: .shared(.anyCharacter), invert: false, flags: flags)
            }
            return PatternTerm(characterClass: reference, invert: invert, flags: flags)
        }

        guard !newCharacterClass.hasStrings else {
            if invert {
                error = YarrErrorCode.negatedClassSetMayContainStrings
                return
            }
            // The class goes in the pattern's list after its strings' classes, as its term already names it.
            pattern.characterClasses.append(CharacterClass())
            addStringAlternatives(newCharacterClass) { flags, _ in characterClassTerm(flags: flags) }
            pattern.characterClasses[index] = newCharacterClass
            return
        }
        appendTerm(characterClassTerm(flags: flags))

        pattern.characterClasses.append(newCharacterClass)
    }

    // MARK: Parentheses

    private mutating func beginParentheses(
        _ type: PatternTerm.Kind,
        subpatternId: UInt32,
        capture: Bool,
        invert: Bool,
        matchDirection: YarrMatchDirection
    ) {
        let disjunctionIndex = pattern.disjunctions.count
        appendTerm(
            PatternTerm(
                parentheses: type,
                subpatternId: subpatternId,
                disjunction: disjunctionIndex,
                flags: flags,
                capture: capture,
                invert: invert,
                matchDirection: matchDirection
            )
        )
        let opened = openDisjunction(parent: alternative)
        assert(opened == disjunctionIndex)
        openAlternative(
            PatternAlternative(parent: disjunctionIndex, firstSubpatternId: pattern.numSubpatterns, direction: matchDirection),
            in: disjunctionIndex
        )
        parenthesisContext.push()
    }

    mutating func atomParenthesesSubpatternBegin(capture: Bool, groupName: YarrGroupName?) {
        let subpatternId = pattern.numSubpatterns + 1
        if capture {
            pattern.numSubpatterns += 1
            if let groupName {
                addCaptureGroupForName(groupName, subpatternId)
            }
        } else {
            assert(groupName == nil)
        }

        beginParentheses(
            .parenthesesSubpattern,
            subpatternId: subpatternId,
            capture: capture,
            invert: false,
            matchDirection: parenthesisMatchDirection
        )
    }

    mutating func atomParentheticalAssertionBegin(invert: Bool, matchDirection: YarrMatchDirection) {
        beginParentheses(
            .parentheticalAssertion,
            subpatternId: pattern.numSubpatterns + 1,
            capture: false,
            invert: invert,
            matchDirection: matchDirection
        )
        parenthesisContext.invert = invert
        parenthesisContext.matchDirection = matchDirection
        if matchDirection == .backward {
            pattern.containsLookbehinds = true
        }
    }

    mutating func atomParentheticalModifierBegin(set: UInt32, unset: UInt32) {
        beginParentheses(
            .parenthesesSubpattern,
            subpatternId: pattern.numSubpatterns + 1,
            capture: false,
            invert: false,
            matchDirection: parenthesisMatchDirection
        )

        // Mark this context as a modifier, so we restore the flags afterwards
        parenthesisContext.isModifier = true
        // Keep the old flags here, so when we come back up we can get it
        parenthesisContext.flags = flags
        flags |= set
        flags &= ~unset
        pattern.containsModifiers = true
    }

    mutating func atomParenthesesEnd() {
        let parenthesesDisjunction = currentAlternative.parent
        commitCurrentAlternative()
        commitDisjunction(parenthesesDisjunction)
        guard let enclosing = pattern.disjunctions[parenthesesDisjunction].parent else {
            preconditionFailure()
        }
        alternative = enclosing

        let lastTermIndex = currentTermCount - 1

        var numBOLAnchoredAlts = 0
        let numParenAlternatives = pattern.alternativeCount(of: parenthesesDisjunction)
        assert(numParenAlternatives != 0)

        // Bubble up BOL flags
        for i in 0..<numParenAlternatives
        where pattern[alternative: PatternAlternativeIndex(disjunction: parenthesesDisjunction, alternative: i)].startsWithBOL {
            numBOLAnchoredAlts += 1
        }

        pattern[alternative: PatternAlternativeIndex(disjunction: parenthesesDisjunction, alternative: numParenAlternatives - 1)]
            .isLastAlternative = true

        if numBOLAnchoredAlts != 0 {
            currentAlternative.containsBOL = true
            // If all the alternatives in parens start with BOL, then so does this one. Optimistic:
            // recomputeStartsWithBOL() redoes this once the terms are final.
            if numBOLAnchoredAlts == numParenAlternatives {
                currentAlternative.startsWithBOL = true
            }
        }

        self[currentTerm: lastTermIndex].parentheses.lastSubpatternId = pattern.numSubpatterns
        let lastTerm = self[currentTerm: lastTermIndex]

        let shouldTryConvertingForwardReferencesToBackreferences =
            lastTerm.type == .parentheticalAssertion && !forwardReferencesInLookbehind.isEmpty
            && parenthesisMatchDirection == .backward

        if parenthesisContext.isModifier {
            flags = parenthesisContext.flags
        }

        parenthesisContext.pop()

        if shouldTryConvertingForwardReferencesToBackreferences && parenthesisMatchDirection == .forward {
            tryConvertingForwardReferencesToBackreferences()
        }

        if lastTerm.matchDirection == .backward && parenthesisMatchDirection == .forward {
            putTermsInMatchOrder(lastTerm.parentheses.disjunction)
        }
    }

    private mutating func putTermsInMatchOrder(_ disjunction: Int) {
        guard isSafeToRecurse else {
            error = YarrErrorCode.tooManyDisjunctions
            return
        }

        for alternativeIndex in 0..<pattern.alternativeCount(of: disjunction) {
            let index = PatternAlternativeIndex(disjunction: disjunction, alternative: alternativeIndex)
            assert(pattern[alternative: index].direction == .backward)
            pattern.reverseTerms(of: index)
            for i in 0..<pattern.termCount(of: index) {
                let term = pattern[term: index, i]
                if term.type.isParentheses && term.matchDirection == .backward {
                    putTermsInMatchOrder(term.parentheses.disjunction)
                }
            }
        }
    }

    // MARK: Back references

    // Whether a capturing group enclosing the current alternative is `subpatternId`.
    private func isInsideCapture(_ subpatternId: UInt32) -> Bool {
        var current = alternative
        while let enclosing = enclosingAlternative(of: current) {
            current = enclosing
            let term = self[termAt: current, self[alternativeAt: current].termCount - 1]
            assert(term.type.isParentheses)
            if term.type == .parenthesesSubpattern && term.capture && subpatternId == term.parentheses.subpatternId {
                return true
            }
        }
        return false
    }

    private mutating func appendForwardReference(_ type: PatternTerm.Kind) {
        var term = PatternTerm(type: type, flags: flags)
        term.backReferenceSubpatternId = 0
        appendTerm(term)
    }

    private mutating func recordForwardReferenceInLookbehind(_ namedGroup: YarrGroupName?) {
        forwardReferencesInLookbehind.append(
            UnresolvedForwardReference(alternative: alternative, termIndex: currentTermCount - 1, namedGroup: namedGroup)
        )
    }

    mutating func atomBackReference(_ subpatternId: UInt32) {
        assert(subpatternId != 0)
        if subpatternId > pattern.numSubpatterns {
            appendForwardReference(.numberedForwardReference)
            if parenthesisMatchDirection == .backward {
                // When matching backwards, this forward reference could actually be
                // a backreference for a captured paren in the lookbehind yet to be parsed.
                let last = currentTermCount - 1
                self[currentTerm: last].backReferenceSubpatternId = subpatternId
                self[currentTerm: last].matchDirection = parenthesisMatchDirection
                recordForwardReferenceInLookbehind(nil)
            }
            return
        }

        // Note to self: if we waited until the AST was baked, we could also remove forwards refs
        if isInsideCapture(subpatternId) {
            appendForwardReference(.numberedForwardReference)
            return
        }

        appendTerm(PatternTerm(backReference: subpatternId, flags: flags))
        pattern.containsBackreferences = true
    }

    mutating func atomNamedBackReference(_ subpatternName: YarrGroupName) {
        let parenIndices = pattern.rareData?.namedGroupToParenIndices[subpatternName] ?? []
        assert(!parenIndices.isEmpty)

        // If this isn't a duplicate group, we need to go through the same analysis as a non-named backreferece to
        // determine if this backreference appears in the capture itself. A duplicate could be satisfied by a prior
        // capture and therefore doesn't need this analysis.
        if parenIndices.count == 2 && isInsideCapture(parenIndices[parenIndices.count - 1]) {
            appendForwardReference(.namedForwardReference)
            return
        }

        if parenthesisMatchDirection == .forward {
            var term = PatternTerm.namedBackReference(parenIndices[parenIndices.count - 1], flags: flags)
            term.matchDirection = parenthesisMatchDirection
            appendTerm(term)
            pattern.containsBackreferences = true
            return
        }

        // When part of a lookbehind, it could be the case that a prior alternative has a duplicate
        // named capture. Therefore we create a ForwardReference that will be converted to a
        // Backreference when the lookbehind or alternative is closed.
        appendForwardReference(.namedForwardReference)
        self[currentTerm: currentTermCount - 1].matchDirection = parenthesisMatchDirection
        recordForwardReferenceInLookbehind(subpatternName)
    }

    mutating func atomNamedForwardReference(_ subpatternName: YarrGroupName) {
        appendForwardReference(.namedForwardReference)

        if parenthesisMatchDirection == .backward {
            self[currentTerm: currentTermCount - 1].matchDirection = parenthesisMatchDirection
            recordForwardReferenceInLookbehind(subpatternName)
        }
    }

    // MARK: Copying

    // deep copy the argument disjunction.  If filterStartsWithBOL is true,
    // skip alternatives with startsWithBOL set true, and those left impossible by that filtering.
    private mutating func copyDisjunction(_ disjunction: Int, filterStartsWithBOL: Bool) -> Int? {
        guard isSafeToRecurse else {
            error = YarrErrorCode.patternTooLarge
            return nil
        }

        // A copy commits its nested copies to the columns as it makes them, then its own alternatives and their terms,
        // each range in one run.
        var newAlternatives = UniqueArray<PatternAlternative>()
        for alternativeIndex in 0..<pattern.alternativeCount(of: disjunction) {
            let source = PatternAlternativeIndex(disjunction: disjunction, alternative: alternativeIndex)
            let alternative = pattern[alternative: source]
            if filterStartsWithBOL && alternative.startsWithBOL {
                assert(alternative.direction == .forward)
                continue
            }

            guard let copiedTerms = copyTerms(source, filterStartsWithBOL: filterStartsWithBOL) else {
                continue
            }

            var newAlternative = PatternAlternative(
                parent: 0,
                firstSubpatternId: alternative.firstSubpatternId,
                direction: alternative.direction
            )
            newAlternative.lastSubpatternId = alternative.lastSubpatternId
            newAlternative.firstTerm = pattern.termColumn.count
            newAlternative.termCount = copiedTerms.count
            pattern.reserveTermColumn(adding: copiedTerms.count)
            for i in 0..<copiedTerms.count {
                pattern.termColumn.append(copiedTerms[i])
            }
            newAlternatives.append(newAlternative)
        }

        if error != YarrErrorCode.noError {
            return nil
        }

        if newAlternatives.isEmpty {
            return nil
        }
        var copiedDisjunction = PatternDisjunction()
        copiedDisjunction.parent = pattern.disjunctions[disjunction].parent

        let index = pattern.disjunctions.count
        copiedDisjunction.firstAlternative = pattern.alternativeColumn.count
        copiedDisjunction.alternativeCount = newAlternatives.count
        pattern.reserveAlternativeColumn(adding: newAlternatives.count)
        for i in 0..<newAlternatives.count {
            var newAlternative = newAlternatives[i]
            newAlternative.parent = index
            pattern.alternativeColumn.append(newAlternative)
        }
        pattern.disjunctions.append(copiedDisjunction)
        return index
    }

    // True when this parenthesis has to participate in every match of its alternative. An optional
    // one can be skipped, and a negative assertion succeeds when its content cannot match.
    private static func parenthesesMustMatch(_ term: PatternTerm) -> Bool {
        assert(term.type.isParentheses)
        return term.quantityMinCount != 0 && !term.invert
    }

    // Copy the terms of `alternative`, dropping the parentheses copyTerm() filtered out. Returns
    // nil when one of those has to be matched, i.e. this alternative cannot match at all.
    private mutating func copyTerms(
        _ alternative: PatternAlternativeIndex,
        filterStartsWithBOL: Bool
    ) -> UniqueArray<PatternTerm>? {
        var copiedTerms = UniqueArray<PatternTerm>()
        let termCount = pattern.termCount(of: alternative)
        copiedTerms.reserveCapacity(termCount)
        for i in 0..<termCount {
            let term = pattern[term: alternative, i]
            if let copied = copyTerm(term, filterStartsWithBOL: filterStartsWithBOL) {
                copiedTerms.append(copied)
                continue
            }
            // Every alternative inside this parenthesis was filtered out, so it can only match at
            // the start of the input.
            if Self.parenthesesMustMatch(term) {
                return nil
            }
        }
        return copiedTerms
    }

    private mutating func copyTerm(_ term: PatternTerm, filterStartsWithBOL: Bool) -> PatternTerm? {
        guard isSafeToRecurse else {
            error = YarrErrorCode.patternTooLarge
            return term
        }

        if !term.type.isParentheses {
            return term
        }

        let filter = filterStartsWithBOL && !term.invert && term.matchDirection == .forward
        guard let newDisjunction = copyDisjunction(term.parentheses.disjunction, filterStartsWithBOL: filter) else {
            return nil
        }
        var termCopy = term
        termCopy.parentheses.disjunction = newDisjunction
        pattern.hasCopiedParenSubexpressions = true
        return termCopy
    }

    // MARK: Quantifiers and alternatives

    mutating func quantifyAtom(min: UInt32, max: UInt32, greedy: Bool) {
        assert(min <= max)
        assert(currentTermCount != 0)
        let lastIndex = currentTermCount - 1

        if max == 0 {
            // In a case of backwards parentheses matching, we may have a forward reference that has
            // been quantified with {0}, meaning that we can elide it. We should check if we added an
            // UnresolvedForwardReference object for this term, and if so, pop it.
            if parenthesisMatchDirection == .backward, let mostRecentForwardReference = forwardReferencesInLookbehind.last,
                mostRecentForwardReference.alternative == alternative && mostRecentForwardReference.termIndex == lastIndex
            {
                forwardReferencesInLookbehind.removeLast()
            }
            removeLastCurrentTerm()
            return
        }

        let term = self[currentTerm: lastIndex]
        assert(term.type.rawValue > PatternTerm.Kind.assertionWordBoundary.rawValue)
        assert(term.quantityMinCount == 1 && term.quantityMaxCount == 1 && term.quantityType == .fixedCount)

        if term.type == .parentheticalAssertion {
            // If an assertion is quantified with a minimum count of zero, it can simply be removed.
            // This arises from the RepeatMatcher behaviour in the spec. Matching an assertion never
            // results in any input being consumed, however the continuation passed to the assertion
            // (called in steps, 8c and 9 of the RepeatMatcher definition, ES5.1 15.10.2.5) will
            // reject all zero length matches (see step 2.1). A match from the continuation of the
            // expression will still be accepted regardless (via steps 8a and 11) - the upshot of all
            // this is that matches from the assertion are not required, and won't be accepted anyway,
            // so no need to ever run it.
            if min == 0 {
                removeLastCurrentTerm()
            }
            // We never need to run an assertion more than once. Subsequent interations will be run
            // with the same start index (since assertions are non-capturing) and the same captures
            // (per step 4 of RepeatMatcher in ES5.1 15.10.2.5), and as such will always produce the
            // same result and captures. If the first match succeeds then the subsequent (min - 1)
            // matches will too. Any additional optional matches will fail (on the same basis as the
            // minimum zero quantified assertions, above), but this will still result in a match.
            return
        }

        let quantifierType: QuantifierType = greedy ? .greedy : .nonGreedy
        // max - min does not wrap: min <= max.
        let remaining = max == yarrQuantifyInfinite ? max : max &- min
        if min == max {
            self[currentTerm: lastIndex].quantify(min, max, .fixedCount)
        } else if min == 0
            || (term.type == .parenthesesSubpattern && (pattern.hasCopiedParenSubexpressions || term.matchDirection == .forward))
        {
            // Forward-direction parenthesized subpatterns with non-zero minimum are kept
            // as a single PatternTerm with quantityMinCount > 0; YarrJIT compiles these
            // natively (see opCompileParenthesesSubpattern) without splitting into
            // FixedCount{min} + Greedy/NonGreedy{0,max-min}. The split would deep-copy
            // the disjunction subtree, which can hit OffsetTooLarge / pattern-size limits
            // for very large bounds (e.g. (?:x){2147483648,...}). Backward parens
            // (lookbehinds) still use the expansion path.
            self[currentTerm: lastIndex].quantify(min, max, quantifierType)
        } else if term.matchDirection == .forward {
            self[currentTerm: lastIndex].quantify(min, min, .fixedCount)
            let quantified = self[currentTerm: lastIndex]
            guard var copied = copyTerm(quantified, filterStartsWithBOL: false) else {
                return
            }
            // NOTE: this term is interesting from an analysis perspective, in that it can be ignored.....
            copied.quantify(remaining, quantifierType)
            if copied.type == .parenthesesSubpattern {
                copied.parentheses.isCopy = true
            }
            appendTerm(copied)
        } else {
            self[currentTerm: lastIndex].quantify(remaining, quantifierType)
            if term.type == .parenthesesSubpattern {
                self[currentTerm: lastIndex].parentheses.isCopy = true
            }
            let quantified = self[currentTerm: lastIndex]
            guard var copied = copyTerm(quantified, filterStartsWithBOL: false) else {
                return
            }
            copied.quantify(min, min, .fixedCount)
            if copied.type == .parenthesesSubpattern {
                copied.parentheses.isCopy = false
            }
            appendTerm(copied)
        }
    }

    mutating func disjunction(_ purpose: CreateDisjunctionPurpose) {
        if purpose == .forNextAlternative && enclosingAlternative(of: alternative) == nil {
            // Top level alternative, record captured ranges to clear out from prior alternatives.
            currentAlternative.lastSubpatternId = pattern.numSubpatterns
        }

        let parent = currentAlternative.parent
        commitCurrentAlternative()
        openAlternative(
            PatternAlternative(parent: parent, firstSubpatternId: pattern.numSubpatterns, direction: parenthesisMatchDirection),
            in: parent
        )
    }
}

// MARK: - Offsets

// The running frame size and input position of an alternative's terms.
private struct TermOffsets {
    var callFrameSize: CheckedUint32
    var inputPosition: CheckedUint32
}

extension YarrPatternConstructor {
    private mutating func setupAlternativeOffsets(
        _ index: PatternAlternativeIndex,
        _ initialCallFrameSize: CheckedUint32,
        _ initialInputPosition: UInt32,
        _ newCallFrameSize: inout CheckedUint32
    ) -> UInt32 {
        guard isSafeToRecurse else {
            return YarrErrorCode.tooManyDisjunctions
        }

        var offsets = TermOffsets(callFrameSize: initialCallFrameSize, inputPosition: CheckedUint32(initialInputPosition))
        var error = YarrErrorCode.noError
        pattern[alternative: index].hasFixedSize = true

        // Only the groups recurse, so this loop keeps nothing but the offsets in its frame: each run of other terms,
        // and a group's work before and after its disjunction, are done out of line.
        let termCount = pattern.termCount(of: index)
        var i = 0
        while i < termCount {
            let type = pattern[term: index, i].type
            if type == .parenthesesSubpattern || type == .parentheticalAssertion {
                let disjunction = pattern[term: index, i].parentheses.disjunction
                var disjunctionInitialInputPosition: UInt32 = 0
                error = beginGroupOffsets(index, i, &offsets, &disjunctionInitialInputPosition)
                if error != YarrErrorCode.noError {
                    return error
                }
                error = setupDisjunctionOffsets(disjunction, offsets.callFrameSize, disjunctionInitialInputPosition, &offsets.callFrameSize)
                if error != YarrErrorCode.noError {
                    return error
                }
                if type == .parenthesesSubpattern {
                    endParenthesesOffsets(index, i, &offsets)
                }
                if offsets.inputPosition.hasOverflowed {
                    return YarrErrorCode.offsetTooLarge
                }
                i += 1
            } else {
                error = setupTermRunOffsets(index, &i, termCount, initialInputPosition, &offsets)
                if error != YarrErrorCode.noError {
                    return error
                }
            }
        }

        // The position only grows from the initial one.
        pattern[alternative: index].minimumSize = offsets.inputPosition.value &- initialInputPosition
        newCallFrameSize = CheckedUint32(offsets.callFrameSize.value)
        return error
    }

    // The terms from `i` up to the next group or the alternative's end, `i` left at that group or end: one call per
    // run, as the model's columns are loaded once a call.
    @inline(never)
    private mutating func setupTermRunOffsets(
        _ index: PatternAlternativeIndex,
        _ i: inout Int,
        _ termCount: Int,
        _ initialInputPosition: UInt32,
        _ offsets: inout TermOffsets
    ) -> UInt32 {
        while i < termCount {
            let type = pattern[term: index, i].type
            if type == .parenthesesSubpattern || type == .parentheticalAssertion {
                return YarrErrorCode.noError
            }
            let error = setupTermOffsets(index, i, initialInputPosition, &offsets)
            if error != YarrErrorCode.noError {
                return error
            }
            if offsets.inputPosition.hasOverflowed {
                return YarrErrorCode.offsetTooLarge
            }
            i += 1
        }
        return YarrErrorCode.noError
    }

    // A term other than a group. Inlined into setupTermRunOffsets's loop even at -O's size limits, so that the columns
    // are loaded once a run rather than once a term.
    @inline(always)
    private mutating func setupTermOffsets(
        _ index: PatternAlternativeIndex,
        _ i: Int,
        _ initialInputPosition: UInt32,
        _ offsets: inout TermOffsets
    ) -> UInt32 {
        // The term is looked up once and written in place in the column; its reads are of fields the writes here do
        // not change.
        let slot = pattern.termSlot(index, i)
        let type = pattern.termColumn[slot].type
        let quantityType = pattern.termColumn[slot].quantityType
        let quantityMaxCount = pattern.termColumn[slot].quantityMaxCount

        switch type {
        case .assertionBOL, .assertionEOL, .assertionBOI, .assertionEOI, .assertionWordBoundary:
            pattern.termColumn[slot].inputPosition = offsets.inputPosition.value

        case .numberedBackReference, .namedBackReference:
            pattern.termColumn[slot].inputPosition = offsets.inputPosition.value
            pattern.termColumn[slot].frameLocation = offsets.callFrameSize.value
            offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.backReference
            if offsets.callFrameSize.hasOverflowed {
                return YarrErrorCode.frameTooLarge
            }
            pattern[alternative: index].hasFixedSize = false

        case .numberedForwardReference, .namedForwardReference:
            break

        case .patternCharacter:
            pattern.termColumn[slot].inputPosition = offsets.inputPosition.value
            if quantityType != .fixedCount {
                pattern.termColumn[slot].frameLocation = offsets.callFrameSize.value
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.patternCharacter
                if offsets.callFrameSize.hasOverflowed {
                    return YarrErrorCode.frameTooLarge
                }
                pattern[alternative: index].hasFixedSize = false
            } else if pattern.eitherUnicode {
                var tempCount = CheckedUint32(quantityMaxCount)
                tempCount *= utf16Length(pattern.termColumn[slot].patternCharacter)
                if tempCount.hasOverflowed {
                    return YarrErrorCode.offsetTooLarge
                }
                offsets.inputPosition += tempCount
            } else {
                offsets.inputPosition += quantityMaxCount
            }

        case .characterClass:
            pattern.termColumn[slot].inputPosition = offsets.inputPosition.value
            if quantityType != .fixedCount {
                pattern.termColumn[slot].frameLocation = offsets.callFrameSize.value
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.characterClass
                if offsets.callFrameSize.hasOverflowed {
                    return YarrErrorCode.frameTooLarge
                }
                pattern[alternative: index].hasFixedSize = false
            } else if pattern.eitherUnicode {
                pattern.termColumn[slot].frameLocation = offsets.callFrameSize.value
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.characterClass
                if offsets.callFrameSize.hasOverflowed {
                    return YarrErrorCode.frameTooLarge
                }
                let characterClass = pattern[characterClass: pattern.termColumn[slot].characterClass]
                if characterClass.hasOneCharacterSize && !pattern.termColumn[slot].invert {
                    var tempCount = CheckedUint32(quantityMaxCount)
                    tempCount *= characterClass.hasNonBMPCharacters ? 2 : 1
                    if tempCount.hasOverflowed {
                        return YarrErrorCode.offsetTooLarge
                    }
                    offsets.inputPosition += tempCount
                } else {
                    offsets.inputPosition += quantityMaxCount
                    pattern[alternative: index].hasFixedSize = false
                }
            } else {
                offsets.inputPosition += quantityMaxCount
            }

        case .dotStarEnclosure:
            assert(!pattern.saveInitialStartValue)
            pattern[alternative: index].hasFixedSize = false
            pattern.termColumn[slot].inputPosition = initialInputPosition
            pattern.initialStartValueFrameLocation = offsets.callFrameSize.value
            offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.dotStarEnclosure
            if offsets.callFrameSize.hasOverflowed {
                return YarrErrorCode.frameTooLarge
            }
            pattern.saveInitialStartValue = true
        case .parenthesesSubpattern, .parentheticalAssertion:
            preconditionFailure("groups are set up by setupAlternativeOffsets")
        }
        return YarrErrorCode.noError
    }

    // A group's frame slot and position, before its disjunction is set up from the returned input position.
    @inline(never)
    private mutating func beginGroupOffsets(
        _ index: PatternAlternativeIndex,
        _ i: Int,
        _ offsets: inout TermOffsets,
        _ disjunctionInitialInputPosition: inout UInt32
    ) -> UInt32 {
        if pattern[term: index, i].type == .parentheticalAssertion {
            let alternativeDirection = pattern[alternative: index].direction
            let matchDirection = pattern[term: index, i].matchDirection
            disjunctionInitialInputPosition =
                matchDirection == .forward && alternativeDirection == .forward ? offsets.inputPosition.value : 0
            pattern[term: index, i].inputPosition = offsets.inputPosition.value
            pattern[term: index, i].frameLocation = offsets.callFrameSize.value
            offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.parentheticalAssertion
        } else {
            // Note: for fixed once parentheses we will ensure at least the minimum is available; others are on their
            // own.
            pattern[term: index, i].frameLocation = offsets.callFrameSize.value
            if pattern[term: index, i].quantityMaxCount == 1 && !pattern[term: index, i].parentheses.isCopy {
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.parenthesesOnce
            } else if pattern[term: index, i].parentheses.isTerminal {
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.parenthesesTerminal
            } else {
                pattern[term: index, i].inputPosition = offsets.inputPosition.value
                offsets.callFrameSize += YarrStackSpaceForBackTrackInfo.parentheses
            }
            disjunctionInitialInputPosition = offsets.inputPosition.value
        }
        if offsets.callFrameSize.hasOverflowed {
            return YarrErrorCode.frameTooLarge
        }
        return YarrErrorCode.noError
    }

    // A parenthesized subpattern's position and frame use, once its disjunction is set up.
    @inline(never)
    private mutating func endParenthesesOffsets(_ index: PatternAlternativeIndex, _ i: Int, _ offsets: inout TermOffsets) {
        let disjunction = pattern[term: index, i].parentheses.disjunction
        if pattern[term: index, i].quantityMaxCount == 1 && !pattern[term: index, i].parentheses.isCopy {
            // If quantity is fixed, then pre-check its minimum size.
            if pattern[term: index, i].quantityType == .fixedCount {
                offsets.inputPosition += pattern.disjunctions[disjunction].minimumSize
            }
            pattern[term: index, i].inputPosition = offsets.inputPosition.value
        } else if pattern[term: index, i].parentheses.isTerminal {
            pattern[term: index, i].inputPosition = offsets.inputPosition.value
        } else {
            // The JIT saves this group's interior frame slots [base+4, callFrameSize) into a
            // ParenContext using indices relative to base+4, so the saved-frame area only needs to
            // hold the max size across all repeating groups.
            // The sum is the frame size checked for overflow above.
            let innerFrameBase = pattern[term: index, i].frameLocation &+ YarrStackSpaceForBackTrackInfo.parentheses
            let callFrameSize = pattern.disjunctions[disjunction].callFrameSize
            assert(callFrameSize >= innerFrameBase)
            pattern.maxParenContextFrameSize = Swift.max(pattern.maxParenContextFrameSize, callFrameSize &- innerFrameBase)
        }
        // Fixed count of 1 could be accepted, if they have a fixed size *AND* if all alternatives are of the same
        // length.
        pattern[alternative: index].hasFixedSize = false
    }

    private mutating func setupDisjunctionOffsets(
        _ disjunction: Int,
        _ initialCallFrameSize: CheckedUint32,
        _ initialInputPosition: UInt32,
        _ callFrameSize: inout CheckedUint32
    ) -> UInt32 {
        guard isSafeToRecurse else {
            return YarrErrorCode.tooManyDisjunctions
        }

        var initialCallFrameSize = initialCallFrameSize
        if disjunction != YarrPatternModel.body && pattern.alternativeCount(of: disjunction) > 1 {
            initialCallFrameSize += YarrStackSpaceForBackTrackInfo.alternative
            if initialCallFrameSize.hasOverflowed {
                return YarrErrorCode.frameTooLarge
            }
        }

        let shareOffsets = disjunction == YarrPatternModel.body

        var minimumInputSize = UInt32.max
        var maximumCallFrameSize: UInt32 = 0
        var hasFixedSize = true
        var error = YarrErrorCode.noError

        var perAlternativeInitial = initialCallFrameSize
        for alternativeIndex in 0..<pattern.alternativeCount(of: disjunction) {
            let index = PatternAlternativeIndex(disjunction: disjunction, alternative: alternativeIndex)
            var currentAlternativeCallFrameSize = CheckedUint32(0)
            error = setupAlternativeOffsets(index, perAlternativeInitial, initialInputPosition, &currentAlternativeCallFrameSize)
            if error != YarrErrorCode.noError {
                return error
            }
            let alternative = pattern[alternative: index]
            minimumInputSize = Swift.min(minimumInputSize, alternative.minimumSize)
            maximumCallFrameSize = Swift.max(maximumCallFrameSize, currentAlternativeCallFrameSize.value)
            hasFixedSize = hasFixedSize && alternative.hasFixedSize
            if alternative.minimumSize > UInt32(Int32.max) {
                pattern.containsUnsignedLengthPattern = true
            }
            if !shareOffsets {
                perAlternativeInitial = currentAlternativeCallFrameSize
            }
        }

        assert(maximumCallFrameSize >= initialCallFrameSize.value)

        pattern.disjunctions[disjunction].hasFixedSize = hasFixedSize
        pattern.disjunctions[disjunction].minimumSize = minimumInputSize
        pattern.disjunctions[disjunction].callFrameSize = maximumCallFrameSize
        callFrameSize = CheckedUint32(maximumCallFrameSize)
        return error
    }

    mutating func setupOffsets() -> UInt32 {
        // FIXME: Yarr should not use the stack to handle subpatterns (rdar://problem/26436314).
        var ignoredCallFrameSize = CheckedUint32(0)
        return setupDisjunctionOffsets(YarrPatternModel.body, CheckedUint32(0), 0, &ignoredCallFrameSize)
    }
}

// MARK: - Passes

extension YarrPatternConstructor {
    private static func isPureCharacterSequence(_ pattern: borrowing YarrPatternModel, _ index: PatternAlternativeIndex) -> Bool {
        for i in 0..<pattern.termCount(of: index) {
            let term = pattern[term: index, i]
            if !(term.type == .patternCharacter && term.quantityType == .fixedCount && term.quantityMaxCount == 1) {
                return false
            }
        }
        return true
    }

    // When ignoring captures, an alternative that is exactly one once-quantified group
    // wrapping a pure fixed string (e.g. "(t0)") is equivalent to that string for
    // matching purposes. Returns the wrapped disjunction so the caller can flatten the
    // alternative to the group's character terms; nil if the shape does not match.
    private func unwrapSingleGroup(_ index: PatternAlternativeIndex) -> Int? {
        guard pattern.termCount(of: index) == 1 else {
            return nil
        }
        let only = pattern[term: index, 0]
        if only.type != .parenthesesSubpattern || only.quantityType != .fixedCount || only.quantityMinCount != 1
            || only.quantityMaxCount != 1 || only.parentheses.isCopy
        {
            return nil
        }
        let inner = only.parentheses.disjunction
        if pattern.alternativeCount(of: inner) != 1 {
            return nil
        }
        let innerAlternative = PatternAlternativeIndex(disjunction: inner, alternative: 0)
        // Leave an empty capture group (e.g. "()") to the generic path: flattening it to
        // an empty sequence would hide it from the empty-alternative bookkeeping below,
        // which scans the pre-flattened terms.
        if pattern.termCount(of: innerAlternative) == 0 {
            return nil
        }
        if !Self.isPureCharacterSequence(pattern, innerAlternative) {
            return nil
        }
        return inner
    }

    // Whether IncludeSubpatterns and MatchOnly build the same model, once recomputeStartsWithBOL() has run: true when
    // ignoreCaptures cannot differ between them.
    func isModeInvariant() -> Bool {
        if pattern.containsBackreferences || pattern.hasNamedCaptureGroups || pattern.numDuplicateNamedCaptureGroups != 0
            || pattern.containsLookbehinds
        {
            return true
        }
        let body = YarrPatternModel.body
        let isStringListCandidate =
            pattern.alternativeCount(of: body) == 1
            && pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: 0)].startsWithBOL
        return pattern.numSubpatterns == 0 && !isStringListCandidate
    }

    // This optimization identifies sets of parentheses that we will never need to backtrack.
    // In these cases we do not need to store state from prior iterations.
    // We can presently avoid backtracking for:
    //   * where the parens are at the end of the regular expression (last term in any of the
    //     alternatives of the main body disjunction).
    //   * where the parens are non-capturing, and quantified unbounded greedy (*).
    //   * where the parens do not contain any capturing subpatterns.
    //   * Where the parens contains a BOL anchored non-captured subpattern with a single
    //     alternative of fixed strings, e.g. /^(?:foo|bar|baz).
    //     In such a case we can simplify matching a little more by stopping at the first
    //     matched string alternative, without jumping to backtracking doe to fixup offests.
    //     Instead we fixup the offsets, if needed, at the top of the next alternative's
    //     matching JIT code.
    private mutating func checkForTerminalParentheses() {
        // For match-only patterns capture results are never observed, so the string-list optimization
        // may run even when the pattern declares capturing subpatterns, and a capturing group wrapping
        // a fixed string (e.g. "(t0)") may be treated as that string. Backreferences and named groups
        // can still observe captures even in match-only mode, so keep the conservative bail for them.
        let ignoreCaptures =
            pattern.executionMode != .includeSubpatterns && !pattern.containsBackreferences
            && !pattern.hasNamedCaptureGroups && pattern.numDuplicateNamedCaptureGroups == 0 && !pattern.containsLookbehinds

        let body = YarrPatternModel.body
        let hasObservableCaptures = pattern.numSubpatterns != 0 && !ignoreCaptures
        if !hasObservableCaptures {
            let bodyAlternativeCount = pattern.alternativeCount(of: body)
            pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: bodyAlternativeCount - 1)].isLastAlternative = true

            if bodyAlternativeCount == 1 && pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: 0)].startsWithBOL {
                if checkForStringList(ignoreCaptures: ignoreCaptures) {
                    return
                }
            }
        }

        for alternativeIndex in 0..<pattern.alternativeCount(of: body) {
            let index = PatternAlternativeIndex(disjunction: body, alternative: alternativeIndex)
            let termCount = pattern.termCount(of: index)
            guard termCount != 0 else {
                continue
            }
            let last = termCount - 1
            // Greedy * or + non-capturing parens in the tail position does not need inter-iteration backtracking state.
            // 1. For * case (term.quantityMinCount == 0)
            //
            // Pattern like /(?:AA|A)*/ can never fail, because * succeeds even with zero iterations.
            // And because it is in the tail position, all backtracking are coming from the
            // greedy matching attempt of (?:AA|A). This means that we will never restore the
            // previous iteration's state to explore a different matching. When we failed in the current
            // iteration, we can just say "the matching is complete" because we are at the terminal position.
            //
            // 2. For + case (term.quantityMinCount == 1)
            //
            // Pattern like /(?:AA|A)+/ will need to match at least once. If we failed in this 1st iteration,
            // since this is the initial iteration, we have no context to restore, and we can simply fail.
            // If we matched once and in the second iteration, if we failed to match, then we also do not need
            // to restore to the 1st iteration since we already succeeded the 1st iteration (and + suffices),
            // and since it is a terminal position, we can just say "the matching is complete"
            //
            // As a result, term.quantityMinCount <= 1 cases never require per-iteration ParenContext when
            // we have these greedy patterns at the terminal position. Thus we mark them `isTerminal` to
            // skip ParenContext generation as an optimization.
            //
            // On the other hand, term.quantityMinCount >= 2 cannot work in this way. Let's have a RegExp matching
            // `/(?:AA|A){2,}/.exec("AA")`. The right answer is "AA" since "A" and "A" matches with 2 iterations. But
            // this is achieved by restoring the 1st iteration and taking a different alternative "A" instead of "AA".
            // Thus, inter-iteration backtracking state is necessary for this case.
            let term = pattern[term: index, last]
            if term.type == .parenthesesSubpattern && term.quantityType == .greedy && term.quantityMinCount <= 1
                && term.quantityMaxCount == yarrQuantifyInfinite && !term.capture && !term.containsAnyCaptures
            {
                pattern[term: index, last].parentheses.isTerminal = true
            }
        }
    }

    // The string-list part of checkForTerminalParentheses(), for a body of one alternative that starts with ^: whether
    // the body is a list of strings.
    private mutating func checkForStringList(ignoreCaptures: Bool) -> Bool {
        let bodyAlternative = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        let termCount = pattern.termCount(of: bodyAlternative)

        guard
            termCount >= 2 && pattern[term: bodyAlternative, 0].type == .assertionBOL
                && pattern[term: bodyAlternative, 1].type == .parenthesesSubpattern
                && pattern[term: bodyAlternative, 1].quantityType == .fixedCount
                && pattern[term: bodyAlternative, 1].quantityMaxCount == 1 && !pattern[term: bodyAlternative, 1].parentheses.isCopy
                && (termCount == 2
                    || (termCount == 3 && pattern[term: bodyAlternative, 2].type == .assertionEOL && !pattern.multiline))
        else {
            return false
        }

        // We start assuming this is a string list and then prove the negative.
        var isStringList = true

        let nestedDisjunction = pattern[term: bodyAlternative, 1].parentheses.disjunction
        var firstEmptyAlternative: Int?

        // Pass 1: confirm every alternative is a fixed string (possibly after seeing through a
        // single wrapping group). Do not mutate the tree yet, so a late non-string alternative
        // never leaves a half-rewritten tree.
        for alt in 0..<pattern.alternativeCount(of: nestedDisjunction) where isStringList {
            let nestedAlternative = PatternAlternativeIndex(disjunction: nestedDisjunction, alternative: alt)
            if pattern.termCount(of: nestedAlternative) == 0 && firstEmptyAlternative == nil {
                firstEmptyAlternative = alt
            }
            if Self.isPureCharacterSequence(pattern, nestedAlternative) {
                continue
            }
            if ignoreCaptures && unwrapSingleGroup(nestedAlternative) != nil {
                continue
            }
            isStringList = false
        }

        // Pass 2: now that the whole list is confirmed, flatten any wrapped-group alternatives
        // by replacing the group term with a copy of its character terms.
        if isStringList && ignoreCaptures {
            for alt in 0..<pattern.alternativeCount(of: nestedDisjunction) {
                let nestedAlternative = PatternAlternativeIndex(disjunction: nestedDisjunction, alternative: alt)
                if let inner = unwrapSingleGroup(nestedAlternative) {
                    pattern.copyTerms(of: PatternAlternativeIndex(disjunction: inner, alternative: 0), into: nestedAlternative)
                }
            }
        }

        let isEOLStringList = termCount == 3 && pattern[term: bodyAlternative, 2].type == .assertionEOL
        pattern[term: bodyAlternative, 1].parentheses.isStringList = isStringList
        pattern[term: bodyAlternative, 1].parentheses.isEOLStringList = isEOLStringList

        // In a non-EOL string list the first empty alternative always matches and ends the match, so later alternatives
        // are unreachable. Drop them so the empty alternative is last and the JIT can fall through to success.
        if isStringList && !isEOLStringList, let firstEmptyAlternative,
            firstEmptyAlternative + 1 < pattern.alternativeCount(of: nestedDisjunction)
        {
            pattern.removeAlternatives(of: nestedDisjunction, from: firstEmptyAlternative + 1)
            pattern[alternative: PatternAlternativeIndex(disjunction: nestedDisjunction, alternative: firstEmptyAlternative)]
                .isLastAlternative = true
        }

        return isStringList
    }

    // Auto-possessification optimization
    //
    // "Possessive Quantifier" is yet another quantifier type supported in non-JS RegExp engines (e.g. PCRE2).
    // https://www.pcre.org/current/doc/html/pcre2syntax.html It is like /a++/, /a*+/. This is different from Greedy
    // quantifier (/a+/, /a*/) in particular it never does backtracking. Once it greedily matches, even if the
    // subsequent pattern fails, we do not do backtracking. For example,
    //
    // /.*+b/ and "textb". In /.*b/ case, .* will do backtrack to spare "b" for the subsequent pattern. But possessive
    // quantifier drains all text input in this case and never doing backtracking, thus match fails.
    //
    // The benefit of possessive quantifier is it can eliminate the cost of backtracking, so failure becomes quick due
    // to removal of backtracking.
    //
    // While JS RegExp does not support possessive quantifiers, we can internally support and convert patterns to
    // possessive quantifier if we can find this term's backtracking never produces the potentially matching cases for
    // the subsequent patterns.
    //
    // Let's show an example. A greedy single-character term `T` immediately followed by a mandatory term `U` whose
    // first character can never be a character that `T` matches is effectively possessive. Once `T` has matched
    // greedily, giving characters back can never let `U` match (a given-back position still holds a `T` character,
    // which `U` rejects), so all of the backtracking the engine would do into `T` is futile. We mark such a `T` so the
    // JIT can skip generating (and running) that dead backtracking.
    private mutating func optimizePossessiveQuantifiers() {
        for disjunction in 0..<pattern.disjunctionCount {
            for alternative in 0..<pattern.alternativeCount(of: disjunction) {
                let index = PatternAlternativeIndex(disjunction: disjunction, alternative: alternative)
                if pattern[alternative: index].direction != .forward {
                    continue
                }

                // A term's possessive flag is read by no later iteration's test, so the terms are read in place.
                for i in 1..<Swift.max(pattern.termCount(of: index), 1) {
                    let current = pattern[term: index, i - 1]
                    if !Self.isPossessifiableGreedyTerm(current) {
                        continue
                    }
                    if !followerForcesPossessive(current, pattern[term: index, i]) {
                        continue
                    }
                    pattern[term: index, i - 1].possessive = true
                }
            }
        }
    }

    private static func isPossessifiableGreedyTerm(_ term: PatternTerm) -> Bool {
        term.quantityType == .greedy && (term.type == .patternCharacter || term.type == .characterClass)
    }

    private static func rawClassContains(_ characterClass: borrowing CharacterClassView, _ ch: UInt32) -> TriState {
        if characterClass.anyCharacter {
            return .true
        }

        if !characterClass.descriptor.hasSingleCharacters {
            return characterClass.table != nil ? .indeterminate : .false
        }

        let isLatin1Char = isLatin1(ch)
        let matches = isLatin1Char ? characterClass.matches8 : characterClass.matches32
        for index in matches.indices where matches[index] == ch {
            return .true
        }
        let ranges = isLatin1Char ? characterClass.ranges8 : characterClass.ranges32
        for index in ranges.indices where ch >= ranges[index].begin && ch <= ranges[index].end {
            return .true
        }
        return .false
    }

    private func termMatchesCharacter(_ term: PatternTerm, _ ch: UInt32) -> TriState {
        if term.type == .patternCharacter {
            let pc = term.patternCharacter
            if pc == ch {
                return .true
            }
            if term.ignoreCase {
                if !isASCII(pc) || !isASCII(ch) {
                    return .indeterminate
                }
                if toASCIIUpper(pc) == toASCIIUpper(ch) {
                    return .true
                }
            }
            return .false
        }

        assert(term.type == .characterClass)
        let raw = Self.rawClassContains(pattern[classView: term.characterClass], ch)
        if raw == .indeterminate {
            return .indeterminate
        }
        if term.invert {
            return raw == .true ? .false : .true
        }
        return raw
    }

    // Returns true if and only if `next` (the term right after the greedy term) is mandatory and its
    // first character is provably disjoint from `greedy`'s set.
    private func followerForcesPossessive(_ greedy: PatternTerm, _ next: PatternTerm) -> Bool {
        if next.type != .patternCharacter {
            return false
        }

        if next.quantityType != .fixedCount || next.quantityMinCount < 1 {
            return false
        }

        // Every character `next` would accept must be rejected by `greedy`.
        let fc = next.patternCharacter
        if termMatchesCharacter(greedy, fc) != .false {
            return false
        }

        if next.ignoreCase {
            if !isASCII(fc) {
                return false // Don't reason about non-ASCII case folds.
            }
            if termMatchesCharacter(greedy, toASCIIUpper(fc)) != .false {
                return false
            }
            if termMatchesCharacter(greedy, toASCIILower(fc)) != .false {
                return false
            }
        }
        return true
    }

    // startsWithBOL means "every match of this alternative begins at the start of the input", which
    // is what optimizeBOL() turns into onceThrough. This pass is the authoritative source of the flag,
    // so it runs before any consumer of it. Returns true when every alternative of `disjunction` must
    // begin at the start of the input.
    private mutating func recomputeStartsWithBOL(_ disjunction: Int) -> Bool {
        guard isSafeToRecurse else {
            error = YarrErrorCode.patternTooLarge
            return false
        }

        var allAlternativesStartWithBOL = true
        for alternative in 0..<pattern.alternativeCount(of: disjunction) {
            let index = PatternAlternativeIndex(disjunction: disjunction, alternative: alternative)
            var startsWithBOL = false
            for termIndex in 0..<pattern.termCount(of: index) {
                let term = pattern[term: index, termIndex]
                var termStartsWithBOL = false
                switch term.type {
                case .assertionBOL, .assertionBOI:
                    termStartsWithBOL = term.matchDirection == .forward
                case .parenthesesSubpattern, .parentheticalAssertion:
                    // Recurse even for a non-leading term, whose result goes unused: nested
                    // alternatives carry their own flag and copyTerms() filters on it at every
                    // nesting depth, so all of them have to be recomputed. Only bubble the flag out
                    // of a parenthesis that copyTerms() would let kill its alternative.
                    termStartsWithBOL =
                        recomputeStartsWithBOL(term.parentheses.disjunction) && term.matchDirection == .forward
                        && Self.parenthesesMustMatch(term)
                default:
                    break
                }
                // Only the leading term can anchor the alternative. Conservative for cases like
                // /\b^a/, matching what the parser already did.
                if termIndex == 0 {
                    startsWithBOL = termStartsWithBOL
                }
            }
            pattern[alternative: index].startsWithBOL = startsWithBOL
            if !startsWithBOL {
                allAlternativesStartWithBOL = false
            }
        }
        return allAlternativesStartWithBOL
    }

    mutating func recomputeStartsWithBOL() {
        // No leading `^` anywhere means the parser never set the flag.
        if pattern.containsBOL {
            _ = recomputeStartsWithBOL(YarrPatternModel.body)
        }
    }

    mutating func optimizeBOL() {
        // Look for expressions containing beginning of line (^) anchoring and unroll them.
        // e.g. /^a|^b|c/ becomes /^a|^b|c/ which is executed once followed by /c/ which loops
        // This code relies on recomputeStartsWithBOL() having tagged the alternatives with
        // startsWithBOL, and on containsBOL from the parsing code.
        // At this point, this is only valid for non-multiline expressions.
        let body = YarrPatternModel.body

        // We'll start by being safe, since `m` mode could change with modifiers
        // FIXME: A \A anchored alternative could be made once-through even in a multiline pattern,
        // but startsWithBOL does not distinguish \A from a multiline ^.
        if pattern.containsModifiers || !pattern.containsBOL || pattern.multiline {
            return
        }

        let loopDisjunction = copyDisjunction(body, filterStartsWithBOL: true)

        // Set alternatives in disjunction to "onceThrough"
        for alternative in 0..<pattern.alternativeCount(of: body) {
            pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: alternative)].onceThrough = true
        }

        if let loopDisjunction {
            // Move alternatives from loopDisjunction to disjunction
            pattern.moveAlternatives(of: loopDisjunction, appendingTo: body)
        }
    }

    private mutating func containsCapturingTerms(_ index: PatternAlternativeIndex, _ firstTermIndex: Int, _ endIndex: Int) -> Bool {
        guard isSafeToRecurse else {
            error = YarrErrorCode.patternTooLarge
            return true
        }

        assert(endIndex <= pattern.termCount(of: index))
        for termIndex in firstTermIndex..<endIndex {
            let term = pattern[term: index, termIndex]
            if term.capture {
                return true
            }

            if term.type == .parenthesesSubpattern {
                let nestedDisjunction = term.parentheses.disjunction
                for alternative in 0..<pattern.alternativeCount(of: nestedDisjunction) {
                    let nested = PatternAlternativeIndex(disjunction: nestedDisjunction, alternative: alternative)
                    if containsCapturingTerms(nested, 0, pattern.termCount(of: nested)) {
                        return true
                    }
                }
            }
        }

        return false
    }

    // This optimization identifies alternatives in the form of
    // [^].*[?]<expression>.*[$] for expressions that don't have any
    // capturing terms. The alternative is changed to <expression>
    // followed by processing of the dot stars to find and adjust the
    // beginning and the end of the match.
    mutating func optimizeDotStarWrappedExpressions() {
        let body = YarrPatternModel.body
        if pattern.alternativeCount(of: body) != 1 {
            return
        }

        // A sticky pattern must begin its match exactly at lastIndex, but the enclosure reports the
        // position of the wrapped expression rather than of the leading `.*` it absorbs, so
        // /^.*a.*$/y would fail on "xa" instead of matching the whole string at 0.
        if pattern.sticky {
            return
        }

        let dotCharacterClass = CharacterClassReference.shared(dotAll ? .anyCharacter : .newline)
        let index = PatternAlternativeIndex(disjunction: body, alternative: 0)
        let termCount = pattern.termCount(of: index)
        guard termCount >= 3 else {
            return
        }

        var startsWithBOL = false
        var endsWithEOL = false

        var termIndex = 0
        if pattern[term: index, termIndex].type == .assertionBOL {
            startsWithBOL = true
            termIndex += 1
        }

        // In dotAll mode, .* can match line terminators. In multiline mode, ^ matches the
        // beginning of every line (instead of in non-multiline mode, it only matches the start
        // of input). So a ^.* in the combined dotAll and multiline is not checkable by
        // adjusting the beginning and the end of the match, because the match might begin at a
        // line after the wrapped expression. In this case ^.* is not optimized.
        if startsWithBOL && dotAll && multiline {
            return
        }

        let firstNonAnchorTerm = pattern[term: index, termIndex]
        if firstNonAnchorTerm.type != .characterClass || firstNonAnchorTerm.characterClass != dotCharacterClass
            || firstNonAnchorTerm.quantityMinCount != 0 || firstNonAnchorTerm.quantityMaxCount != yarrQuantifyInfinite
        {
            return
        }

        let firstExpressionTerm = termIndex + 1

        termIndex = termCount - 1
        if pattern[term: index, termIndex].type == .assertionEOL {
            endsWithEOL = true
            termIndex -= 1
        }

        let lastNonAnchorTerm = pattern[term: index, termIndex]
        if lastNonAnchorTerm.type != .characterClass || lastNonAnchorTerm.characterClass != dotCharacterClass
            || lastNonAnchorTerm.quantityType != .greedy || lastNonAnchorTerm.quantityMinCount != 0
            || lastNonAnchorTerm.quantityMaxCount != yarrQuantifyInfinite
        {
            return
        }

        let endIndex = termIndex
        if firstExpressionTerm >= endIndex {
            return
        }

        if !containsCapturingTerms(index, firstExpressionTerm, endIndex) {
            pattern.replaceTerms(
                of: index,
                keeping: firstExpressionTerm..<endIndex,
                appending: PatternTerm(dotStarEnclosureWithBOL: startsWithBOL, eol: endsWithEOL, flags: flags)
            )

            // The enclosure now carries the anchoring, so the alternative no longer starts with ^.
            pattern[alternative: index].startsWithBOL = false
            pattern.containsBOL = false
        }
    }

    private mutating func setupNamedCaptures() {
        if !pattern.hasNamedCaptureGroups {
            return
        }

        let rareData = pattern.ensureRareData()
        // Finish padding out captureGroupNames vector.
        while rareData.captureGroupNames.count <= pattern.numSubpatterns {
            rareData.captureGroupNames.append(nil)
        }

        // In place, by index: assigning through the key while iterating would copy the dictionary and hash again.
        var index = rareData.namedGroupToParenIndices.startIndex
        while index != rareData.namedGroupToParenIndices.endIndex {
            if rareData.namedGroupToParenIndices.values[index].count == 2 {
                // Since this named group is only used in one place, i.e. not a duplicate name,
                // make that subpatternId as the only value in the vector.
                assert(rareData.namedGroupToParenIndices.values[index][0] == rareData.namedGroupToParenIndices.values[index][1])
                rareData.namedGroupToParenIndices.values[index].removeLast()
            }
            rareData.namedGroupToParenIndices.formIndex(after: &index)
        }

        if pattern.numDuplicateNamedCaptureGroups != 0 {
            rareData.duplicateNamedGroupForSubpatternId = Array(repeating: 0, count: Int(pattern.numSubpatterns) + 1)
            for indices in rareData.namedGroupToParenIndices.values where indices.count > 2 {
                let duplicateNamedGroupId = indices[0]
                for subpatternId in indices.dropFirst() {
                    assert(rareData.duplicateNamedGroupForSubpatternId[Int(subpatternId)] == 0)
                    rareData.duplicateNamedGroupForSubpatternId[Int(subpatternId)] = duplicateNamedGroupId
                }
            }
        }
    }

    private mutating func computeEndAnchoredFixedSize() {
        let body = pattern.disjunctions[YarrPatternModel.body]
        if pattern.sticky || pattern.containsModifiers || pattern.containsBOL || pattern.containsUnsignedLengthPattern
            || !body.hasFixedSize || pattern.saveInitialStartValue
        {
            return
        }

        var maximumSize: UInt32 = 0
        for alternativeIndex in 0..<body.alternativeCount {
            let index = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: alternativeIndex)
            let alternative = pattern[alternative: index]
            guard alternative.hasFixedSize, alternative.termCount != 0 else {
                return
            }
            let lastTerm = pattern[term: index, alternative.termCount - 1]
            // Non-multiline $ and \z anchor the alternative at the end of input; \Z does not, since it can match before
            // a trailing line terminator.
            if !(lastTerm.type == .assertionEOL && !lastTerm.multiline)
                && !(lastTerm.type == .assertionEOI && !lastTerm.withOptionalLineTerminator)
            {
                return
            }
            maximumSize = max(maximumSize, alternative.minimumSize)
        }
        pattern.endAnchoredFixedSize = maximumSize
    }
}

// MARK: - Specific patterns

extension YarrPatternConstructor {
    private func isSpacesTerm(_ term: PatternTerm) -> Bool {
        !term.invert && term.type == .characterClass && term.characterClass == .shared(.spaces)
    }

    // A \s term at `inputPosition` quantified greedy {0,}.
    private func isSpacesStar(_ term: PatternTerm, inputPosition: UInt32) -> Bool {
        isSpacesTerm(term) && term.inputPosition == inputPosition && term.quantityType == .greedy && term.quantityMinCount == 0
            && term.quantityMaxCount == yarrQuantifyInfinite
    }

    // A \s term at 0 quantified fixed {1}.
    private func isSpacesOnce(_ term: PatternTerm) -> Bool {
        isSpacesTerm(term) && term.inputPosition == 0 && term.quantityType == .fixedCount && term.quantityMinCount == 1
            && term.quantityMaxCount == 1
    }

    private mutating func tryExtractAtom() -> Bool {
        if pattern.containsBOL {
            return false
        }
        let disjunction = pattern.disjunctions[YarrPatternModel.body]
        if disjunction.minimumSize == 0 {
            return false
        }
        if disjunction.alternativeCount != 1 {
            return false
        }
        let bodyAlternative = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        let termCount = pattern.termCount(of: bodyAlternative)
        if termCount == 0 {
            return false
        }
        for index in 0..<termCount {
            let term = pattern[term: bodyAlternative, index]
            if term.type != .patternCharacter || term.quantityType != .fixedCount || term.quantityMaxCount != 1
                || term.inputPosition != index || utf16Length(term.patternCharacter) != 1
            {
                return false
            }
            if pattern.eitherUnicode && isSurrogate(term.patternCharacter) {
                return false
            }
            if term.matchDirection != .forward {
                return false
            }
        }
        // Built at its final size, once every term is known to be a character.
        var atom = UniqueArray<UInt16>()
        atom.reserveCapacity(termCount)
        for index in 0..<termCount {
            atom.append(UInt16(truncatingIfNeeded: pattern[term: bodyAlternative, index].patternCharacter))
        }
        pattern.atom = atom
        pattern.specificPattern = .atom
        return true
    }

    private mutating func tryExtractSpaces() -> Bool {
        if pattern.alternativeCount(of: YarrPatternModel.body) != 1 {
            return false
        }
        let index = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        let termCount = pattern.termCount(of: index)
        if termCount == 0 {
            return false
        }

        if pattern.containsBOL {
            if pattern[term: index, 0].invert || pattern[term: index, 0].type != .assertionBOL {
                return false
            }
            if termCount == 2 {
                // ^\s*
                if !isSpacesStar(pattern[term: index, 1], inputPosition: 0) {
                    return false
                }
                pattern.specificPattern = .leadingSpacesStar
                return true
            }
            if termCount == 3 {
                // ^\s+
                if !isSpacesOnce(pattern[term: index, 1]) || !isSpacesStar(pattern[term: index, 2], inputPosition: 1) {
                    return false
                }
                pattern.specificPattern = .leadingSpacesPlus
                return true
            }
            return false
        }

        if pattern[term: index, termCount - 1].invert || pattern[term: index, termCount - 1].type != .assertionEOL {
            return false
        }
        if termCount == 2 {
            // \s*$
            if !isSpacesStar(pattern[term: index, 0], inputPosition: 0) {
                return false
            }
            pattern.specificPattern = .trailingSpacesStar
            return true
        }
        if termCount == 3 {
            // \s+$
            if !isSpacesOnce(pattern[term: index, 0]) || !isSpacesStar(pattern[term: index, 1], inputPosition: 1) {
                return false
            }
            pattern.specificPattern = .trailingSpacesPlus
            return true
        }
        return false
    }

    // A pattern character `ch` quantified `type` {min,max}.
    private static func isCharacter(_ term: PatternTerm, _ ch: UInt32, _ type: QuantifierType, _ min: UInt32, _ max: UInt32) -> Bool {
        term.type == .patternCharacter && term.patternCharacter == ch && term.quantityType == type && term.quantityMinCount == min
            && term.quantityMaxCount == max
    }

    private static func isCROptionalLF(_ pattern: borrowing YarrPatternModel, _ alternative: PatternAlternativeIndex) -> Bool {
        pattern.termCount(of: alternative) == 2 && isCharacter(pattern[term: alternative, 0], 0x0d, .fixedCount, 1, 1)
            && isCharacter(pattern[term: alternative, 1], 0x0a, .greedy, 0, 1)
    }

    private static func isLF(_ pattern: borrowing YarrPatternModel, _ alternative: PatternAlternativeIndex) -> Bool {
        pattern.termCount(of: alternative) == 1 && isCharacter(pattern[term: alternative, 0], 0x0a, .fixedCount, 1, 1)
    }

    private mutating func tryExtractNewlines() -> Bool {
        // \r\n?|\n or \n|\r\n?
        if pattern.alternativeCount(of: YarrPatternModel.body) != 2 {
            return false
        }
        let first = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        let second = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 1)
        if (Self.isCROptionalLF(pattern, first) && Self.isLF(pattern, second))
            || (Self.isLF(pattern, first) && Self.isCROptionalLF(pattern, second))
        {
            pattern.specificPattern = .newlines
            return true
        }
        return false
    }

    private mutating func tryExtractOptionalCRThenLF() -> Bool {
        // \r?\n
        if pattern.alternativeCount(of: YarrPatternModel.body) != 1 {
            return false
        }
        let index = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)
        let termCount = pattern.termCount(of: index)
        if termCount != 2 || !Self.isCharacter(pattern[term: index, 0], 0x0d, .greedy, 0, 1)
            || !Self.isCharacter(pattern[term: index, 1], 0x0a, .fixedCount, 1, 1)
        {
            return false
        }
        pattern.specificPattern = .optionalCRThenLF
        return true
    }

    private mutating func extractSpecificPattern() {
        if pattern.containsBackreferences || pattern.containsLookbehinds || pattern.containsUnsignedLengthPattern
            || pattern.containsModifiers || pattern.hasCopiedParenSubexpressions || pattern.hasNamedCaptureGroups
            || pattern.saveInitialStartValue || pattern.numSubpatterns != 0 || pattern.multiline || pattern.sticky
            || pattern.ignoreCase
        {
            return
        }

        if tryExtractAtom() {
            return
        }
        if pattern.eitherUnicode {
            return
        }
        if tryExtractSpaces() {
            return
        }
        if tryExtractNewlines() {
            return
        }
        _ = tryExtractOptionalCRThenLF()
    }
}

// MARK: - Compiling a pattern

// YarrPattern::compile(): the pattern of `patternString` with `flags`; `error` is set to the ErrorCode that stopped it,
// and the pattern is then not to be read.
func yarrCompilePattern<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ patternString: Span<CodeUnit>,
    flags: UInt32,
    executionMode: ExecutionMode,
    allowRegExpBufferBoundaries: Bool,
    spareColumnsMaximumBytes: Int? = nil,
    error: inout UInt32
) -> YarrPatternModel {
    var constructor = YarrPatternConstructor(
        flags: flags,
        executionMode: executionMode,
        spareColumnsMaximumBytes: spareColumnsMaximumBytes
    )
    error = constructor.compile(patternString, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
    return constructor.pattern
}

extension YarrPatternConstructor {
    // Builds the pattern and gives the scratch back; returns the ErrorCode that stopped it, or NoError.
    fileprivate mutating func compile<CodeUnit: FixedWidthInteger & UnsignedInteger>(
        _ patternString: Span<CodeUnit>,
        allowRegExpBufferBoundaries: Bool
    ) -> UInt32 {
        defer { returnScratch() }
        pattern.reserveColumns(patternLength: patternString.count)

        let parseError = yarrParse(
            &self,
            patternString,
            compileMode: pattern.compileMode,
            backReferenceLimit: yarrQuantifyInfinite,
            isNamedForwardReferenceAllowed: true,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
        )
        if error != YarrErrorCode.noError {
            return error
        }
        if parseError != YarrErrorCode.noError {
            return parseError
        }
        commitBody()

        recomputeStartsWithBOL()
        pattern.modeInvariant = isModeInvariant()
        checkForTerminalParentheses()
        optimizeDotStarWrappedExpressions()
        optimizeBOL()
        optimizePossessiveQuantifiers()

        if error != YarrErrorCode.noError {
            return error
        }

        let offsetsError = setupOffsets()
        if offsetsError != YarrErrorCode.noError {
            return offsetsError
        }

        computeEndAnchoredFixedSize()
        setupNamedCaptures()

        extractSpecificPattern()

        return YarrErrorCode.noError
    }
}

// MARK: - Testing

extension YarrPatternConstructor {
    enum SpareCap {
        case count
        case bytes
    }

    // Parses a pattern on each side of the spare constructor count and list size caps and checks how many popped nested
    // constructors were kept.
    static func spareCharacterClassConstructorStepsForTesting(_ cap: SpareCap) {
        let sides: [(pattern: String, spares: Int)]
        switch cap {
        case .count:
            sides = [("[[[[[a]]]]]", 4), ("[[[[[[a]]]]]]", spareCharacterClassConstructorCount)]
        case .bytes:
            sides = [("[[a-z]]", 1), ("[[\\p{L}]]", 0)]
        }
        for side in sides {
            let characters = Array(side.pattern.utf8)
            var constructor = YarrPatternConstructor(flags: YarrFlag.unicodeSets, executionMode: .includeSubpatterns)
            let parseError = yarrParse(&constructor, characters.span, compileMode: constructor.pattern.compileMode)
            precondition(parseError == YarrErrorCode.noError && !constructor.abortedDueToError, "the pattern did not parse")
            precondition(
                constructor.spareCharacterClassConstructors.count == side.spares,
                "the parse kept the wrong number of spare class constructors"
            )
            constructor.returnScratch()
        }
    }
}
