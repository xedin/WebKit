// Copyright (C) 2009-2026 Apple Inc. All rights reserved.
// Copyright (C) 2010 Peter Varga (pvarga@inf.u-szeged.hu), University of Szeged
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

// The regular expression bytecode compiler: it reads the pattern constructor's YarrPatternModel, compiles it to byte
// terms, and writes them as the bytecode that the interpreter in YarrInterpreterMatcher.swift runs.

// MARK: - The classes, in the bytecode's order

// The classes the bytecode holds, in the order it lays them out: the newline, word character and Unicode ignore-case
// word character classes, then each class a term names, taking the disjunctions breadth first from the body in the
// order they are first named and each one's terms in order. A class named more than once is laid out once.
private struct ByteCompiledClasses {
    private(set) var references: [CharacterClassReference] = []
    private var indices: [CharacterClassReference: UInt32] = [:]
    private(set) var newline: UInt32 = 0
    private(set) var wordchar: UInt32 = 0
    private(set) var wordUnicodeIgnoreCase: UInt32 = 0

    // Out of line, so that the frame the compile's recursion runs under does not hold the walk's locals.
    @inline(never)
    init(
        _ pattern: borrowing YarrPatternModel,
        newline: CharacterClassReference,
        wordchar: CharacterClassReference,
        wordUnicodeIgnoreCase: CharacterClassReference
    ) {
        self.newline = add(newline)
        self.wordchar = add(wordchar)
        self.wordUnicodeIgnoreCase = add(wordUnicodeIgnoreCase)
        var disjunctions = [YarrPatternModel.body]
        var named: Set<Int> = [YarrPatternModel.body]
        var next = 0
        while next < disjunctions.count {
            for a in 0..<pattern.alternativeCount(of: disjunctions[next]) {
                let alternative = PatternAlternativeIndex(disjunction: disjunctions[next], alternative: a)
                for t in 0..<pattern.termCount(of: alternative) {
                    let term = pattern[term: alternative, t]
                    if term.type == .characterClass {
                        add(term.characterClass)
                    } else if term.type.isParentheses && named.insert(term.parentheses.disjunction).inserted {
                        disjunctions.append(term.parentheses.disjunction)
                    }
                }
            }
            next += 1
        }
    }

    @discardableResult
    private mutating func add(_ reference: CharacterClassReference) -> UInt32 {
        if let index = indices[reference] {
            return index
        }
        let index = UInt32(references.count)
        references.append(reference)
        indices[reference] = index
        return index
    }

    // Every class a term names was laid out by init().
    subscript(_ reference: CharacterClassReference) -> UInt32 {
        guard let index = indices[reference] else {
            preconditionFailure()
        }
        return index
    }
}

// Whether the term keeps backtracking state in the frame; the bytecode gives a term that does not frame location 0.
private func hasFrameLocation(_ term: PatternTerm, eitherUnicode: Bool) -> Bool {
    switch term.type {
    case .patternCharacter:
        term.quantityType != .fixedCount
    case .characterClass:
        term.quantityType != .fixedCount || eitherUnicode
    case .numberedBackReference, .namedBackReference, .parenthesesSubpattern, .parentheticalAssertion:
        true
    case .assertionBOL, .assertionEOL, .assertionBOI, .assertionEOI, .assertionWordBoundary, .numberedForwardReference,
        .namedForwardReference, .dotStarEnclosure:
        false
    }
}

// MARK: - Byte terms

enum ByteTermType: UInt8 {
    case bodyAlternativeBegin = 0
    case bodyAlternativeDisjunction
    case bodyAlternativeEnd
    case alternativeBegin
    case alternativeDisjunction
    case alternativeEnd
    case subpatternBegin
    case subpatternEnd
    case assertionBOL
    case assertionEOL
    case assertionBOI // beginning of input (\A)
    case assertionEOI // end of input (\z, \Z)
    case assertionWordBoundary
    case patternCharacterOnce
    case patternCharacterFixed
    case patternCharacterGreedy
    case patternCharacterNonGreedy
    case patternCharacterOnceBackward
    case patternCharacterFixedBackward
    case patternCharacterGreedyBackward
    case patternCharacterNonGreedyBackward
    case patternCasedCharacterOnce
    case patternCasedCharacterFixed
    case patternCasedCharacterGreedy
    case patternCasedCharacterNonGreedy
    case patternCasedCharacterOnceBackward
    case patternCasedCharacterFixedBackward
    case patternCasedCharacterGreedyBackward
    case patternCasedCharacterNonGreedyBackward
    case characterClass
    case characterClassBackward
    case backReference
    case backReferenceBackward
    case parenthesesSubpattern
    case parenthesesSubpatternOnceBegin
    case parenthesesSubpatternOnceEnd
    case parenthesesSubpatternTerminalBegin
    case parenthesesSubpatternTerminalEnd
    case parentheticalAssertionBegin
    case parentheticalAssertionEnd
    case checkInput
    case dotStarEnclosure

    fileprivate static func directed(_ forward: ByteTermType, _ backward: ByteTermType, _ direction: YarrMatchDirection) -> ByteTermType {
        direction == .forward ? forward : backward
    }
}

// A byte term. `a`, `b` and `c` are the words of the term's operands, which overlap by kind of term as follows:
// - `a`: the pattern character or the cased character's lower form; the class; the subpattern id or an assertion's
//   first subpattern id; an alternative's offset to the next alternative; the input count to check; the anchors;
// - `b`: the cased character's upper form; the duplicate named group id or an assertion's last subpattern id; an
//   alternative's offset to the end;
// - `c`: the parentheses' disjunction or their width in terms; whether a body alternative is matched once through.
struct ByteTerm {
    var type: ByteTermType
    var flags: UInt32
    var capture = false
    var invert = false
    var withOptionalLineTerminator = false
    var matchDirection: YarrMatchDirection = .forward
    var parentMatchDirection: YarrMatchDirection = .forward
    var inputPosition: UInt32 = 0
    var frameLocation: UInt32 = 0
    var quantityType: QuantifierType = .fixedCount
    var quantityMinCount: UInt32 = 1
    var quantityMaxCount: UInt32 = 1
    var a: UInt32 = 0
    var b: UInt32 = 0
    var c: UInt32 = 0

    init(type: ByteTermType, flags: UInt32, invert: Bool = false, matchDirection: YarrMatchDirection = .forward) {
        self.type = type
        self.flags = flags
        self.invert = invert
        self.matchDirection = matchDirection
    }

    static func character(
        _ ch: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityCount: UInt32,
        _ quantityType: QuantifierType,
        _ flags: UInt32
    ) -> ByteTerm {
        var term = ByteTerm(type: .patternCharacterOnce, flags: flags, matchDirection: matchDirection)
        term.frameLocation = frameLocation
        term.inputPosition = inputPosition
        term.a = ch
        term.quantityType = quantityType
        term.quantityMinCount = quantityCount
        term.quantityMaxCount = quantityCount
        switch quantityType {
        case .fixedCount:
            term.type =
                quantityCount == 1
                ? .directed(.patternCharacterOnce, .patternCharacterOnceBackward, matchDirection)
                : .directed(.patternCharacterFixed, .patternCharacterFixedBackward, matchDirection)
        case .greedy:
            term.quantityMinCount = 0
            term.type = .directed(.patternCharacterGreedy, .patternCharacterGreedyBackward, matchDirection)
        case .nonGreedy:
            term.quantityMinCount = 0
            term.type = .directed(.patternCharacterNonGreedy, .patternCharacterNonGreedyBackward, matchDirection)
        }
        return term
    }

    static func casedCharacter(
        _ lo: UInt32,
        _ hi: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityCount: UInt32,
        _ quantityType: QuantifierType,
        _ flags: UInt32
    ) -> ByteTerm {
        var term = ByteTerm(type: .patternCasedCharacterOnce, flags: flags, matchDirection: matchDirection)
        term.frameLocation = frameLocation
        term.inputPosition = inputPosition
        switch quantityType {
        case .fixedCount:
            term.type =
                quantityCount == 1
                ? .directed(.patternCasedCharacterOnce, .patternCasedCharacterOnceBackward, matchDirection)
                : .directed(.patternCasedCharacterFixed, .patternCasedCharacterFixedBackward, matchDirection)
            term.quantityMinCount = quantityCount
        case .greedy:
            term.type = .directed(.patternCasedCharacterGreedy, .patternCasedCharacterGreedyBackward, matchDirection)
            term.quantityMinCount = 0
        case .nonGreedy:
            term.type = .directed(.patternCasedCharacterNonGreedy, .patternCasedCharacterNonGreedyBackward, matchDirection)
            term.quantityMinCount = 0
        }
        term.a = lo
        term.b = hi
        term.quantityType = quantityType
        term.quantityMaxCount = quantityCount
        return term
    }

    static func characterClass(
        _ characterClass: UInt32,
        _ invert: Bool,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ flags: UInt32
    ) -> ByteTerm {
        var term = ByteTerm(
            type: .directed(.characterClass, .characterClassBackward, matchDirection),
            flags: flags,
            invert: invert,
            matchDirection: matchDirection
        )
        term.inputPosition = inputPosition
        term.a = characterClass
        return term
    }

    // A group's term: its subpattern id, and for ParenthesesSubpattern its disjunction.
    static func group(
        _ type: ByteTermType,
        _ subpatternId: UInt32,
        capture: Bool,
        invert: Bool = false,
        matchDirection: YarrMatchDirection = .forward,
        disjunction: UInt32 = 0,
        _ inputPosition: UInt32,
        _ flags: UInt32
    ) -> ByteTerm {
        var term = ByteTerm(type: type, flags: flags, invert: invert, matchDirection: matchDirection)
        term.capture = capture
        term.inputPosition = inputPosition
        term.a = subpatternId
        term.b = 0
        term.c = disjunction
        return term
    }

    static func assertion(
        _ type: ByteTermType,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ flags: UInt32,
        invert: Bool = false
    ) -> ByteTerm {
        var term = ByteTerm(type: type, flags: flags, invert: invert, matchDirection: matchDirection)
        term.inputPosition = inputPosition
        return term
    }

    static func checkInput(_ matchDirection: YarrMatchDirection, _ count: UInt32) -> ByteTerm {
        var term = ByteTerm(type: .checkInput, flags: 0, matchDirection: matchDirection)
        term.a = count
        return term
    }

    static func alternative(_ type: ByteTermType, onceThrough: Bool = false, _ flags: UInt32) -> ByteTerm {
        var term = ByteTerm(type: type, flags: flags)
        term.a = 0
        term.b = 0
        term.c = onceThrough ? 1 : 0
        return term
    }

    // Accessors, by kind of term.
    var patternCharacter: UInt32 { a }
    var subpatternId: UInt32 { a }
    var alternativeNext: Int32 {
        get { Int32(bitPattern: a) }
        set { a = UInt32(bitPattern: newValue) }
    }
    mutating func setAlternativeEnd(_ offset: Int32) { b = UInt32(bitPattern: offset) }
    var onceThrough: Bool { c != 0 }
    mutating func setParenthesesWidth(_ width: UInt32) { c = width }
    var checkInputCount: UInt32 { a }
}

struct ByteDisjunction {
    var numSubpatterns: UInt32
    var frameSize: UInt32
    var terms: [ByteTerm] = []
}

// MARK: - The compiler

// WTF's Checked<uint32_t, RecordOverflow>: an overflow is recorded, and reading the value after one traps.
private struct CheckedCount {
    private var storage: UInt32
    private(set) var hasOverflowed = false

    init(_ value: UInt32) {
        storage = value
    }

    var value: UInt32 {
        precondition(!hasOverflowed)
        return storage
    }

    static func + (lhs: CheckedCount, rhs: UInt32) -> CheckedCount {
        var result = lhs
        let (sum, overflow) = lhs.storage.addingReportingOverflow(rhs)
        result.storage = sum
        result.hasOverflowed = lhs.hasOverflowed || overflow
        return result
    }

    static func - (lhs: CheckedCount, rhs: UInt32) -> CheckedCount {
        var result = lhs
        let (difference, overflow) = lhs.storage.subtractingReportingOverflow(rhs)
        result.storage = difference
        result.hasOverflowed = lhs.hasOverflowed || overflow
        return result
    }
}

// The storage of the body's term list, kept between compiles, so that a compile does not allocate and free its
// largest transient array each time: at most `spareTermStorageCapacity` terms (16 KB) are kept.
private let spareTermStorage = Mutex<[ByteTerm]>([])
private let spareTermStorageCapacity = 16 * 1024 / MemoryLayout<ByteTerm>.stride

private struct ByteCompiler: ~Copyable {
    private struct ParenthesesStackEntry {
        var beginTerm: Int
        var savedAlternativeIndex: Int
    }

    let pattern: YarrPatternModel
    let classes: ByteCompiledClasses
    let eitherUnicode: Bool
    let stackLimit = JSC.Yarr.yarrStackLimit()
    var body = ByteDisjunction(numSubpatterns: 0, frameSize: 0)
    var currentAlternativeIndex = 0
    private var parenthesesStack: [ParenthesesStackEntry] = []
    var allParenthesesInfo: [ByteDisjunction] = []
    let currentFlags: UInt32

    init(_ pattern: consuming YarrPatternModel, _ classes: ByteCompiledClasses) {
        self.pattern = pattern
        self.classes = classes
        eitherUnicode = self.pattern.eitherUnicode
        currentFlags = self.pattern.flags
        spareTermStorage.withLock { swap(&$0, &body.terms) }
    }

    // Gives the body's term storage back for the next compile, once nothing reads the terms.
    mutating func returnTermStorage() {
        var terms: [ByteTerm] = []
        swap(&terms, &body.terms)
        if terms.capacity > spareTermStorageCapacity {
            return
        }
        terms.removeAll(keepingCapacity: true)
        spareTermStorage.withLock {
            if $0.capacity < terms.capacity {
                swap(&$0, &terms)
            }
        }
    }

    private func isSafeToRecurse() -> Bool {
        JSC.Yarr.yarrIsSafeToRecurse(stackLimit)
    }

    // Returns the ErrorCode, or noError when `body` and `allParenthesesInfo` hold the bytecode.
    mutating func compile() -> UInt32 {
        if !isSafeToRecurse() {
            return YarrErrorCode.tooManyDisjunctions
        }
        let bodyCallFrameSize = pattern[disjunction: YarrPatternModel.body].callFrameSize
        let bodyOnceThrough = pattern[alternative: PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: 0)].onceThrough
        regexBegin(pattern.numSubpatterns, bodyCallFrameSize, bodyOnceThrough)
        if let error = emitDisjunction(YarrPatternModel.body, CheckedCount(0), 0) {
            return error
        }
        regexEnd()
        return YarrErrorCode.noError
    }

    private mutating func append(_ term: ByteTerm) {
        body.terms.append(term)
    }

    private mutating func atomPatternCharacter(
        _ ch: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType,
        _ flags: UInt32
    ) {
        // For case-insesitive compares, non-ascii characters that have different
        // upper & lower case representations are converted to a character class.
        if flags & YarrFlag.ignoreCase != 0 && isASCIIAlpha(ch) {
            let lo = ch | 0x20
            let hi = ch & ~0x20
            if lo != hi {
                append(.casedCharacter(lo, hi, matchDirection, inputPosition, frameLocation, quantityMaxCount, quantityType, flags))
                return
            }
        }
        append(.character(ch, matchDirection, inputPosition, frameLocation, quantityMaxCount, quantityType, flags))
    }

    private mutating func atomCharacterClass(
        _ characterClass: UInt32,
        _ invert: Bool,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType,
        _ flags: UInt32
    ) {
        var term = ByteTerm.characterClass(characterClass, invert, matchDirection, inputPosition, flags)
        if quantityType != .fixedCount {
            term.quantityMinCount = 0
        }
        term.quantityMaxCount = quantityMaxCount
        term.quantityType = quantityType
        term.frameLocation = frameLocation
        append(term)
    }

    private mutating func atomBackReference(
        _ isNamed: Bool,
        _ subpatternId: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType,
        _ flags: UInt32
    ) {
        var term = ByteTerm.group(
            .directed(.backReference, .backReferenceBackward, matchDirection),
            subpatternId,
            capture: false,
            matchDirection: matchDirection,
            inputPosition,
            flags
        )
        if isNamed && pattern.hasDuplicateNamedCaptureGroups {
            let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)]
            if duplicateNamedGroupId != 0 {
                term.b = duplicateNamedGroupId
            }
        }
        term.quantityMaxCount = quantityMaxCount
        term.quantityType = quantityType
        term.frameLocation = frameLocation
        append(term)
    }

    // ParenthesesSubpattern starts as a ParenthesesSubpatternOnceBegin, and atomParenthesesSubpatternEnd moves its
    // terms to a disjunction of their own.
    private mutating func atomParenthesesBegin(
        _ type: ByteTermType,
        _ subpatternId: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ capture: Bool,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ alternativeFrameLocation: UInt32
    ) {
        let beginTerm = body.terms.count
        var term = ByteTerm.group(type, subpatternId, capture: capture, matchDirection: matchDirection, inputPosition, currentFlags)
        term.frameLocation = frameLocation
        append(term)
        var alternative = ByteTerm.alternative(.alternativeBegin, currentFlags)
        alternative.frameLocation = alternativeFrameLocation
        append(alternative)
        parenthesesStack.append(ParenthesesStackEntry(beginTerm: beginTerm, savedAlternativeIndex: currentAlternativeIndex))
        currentAlternativeIndex = beginTerm + 1
    }

    private mutating func atomParentheticalAssertionBegin(
        _ subpatternId: UInt32,
        _ invert: Bool,
        _ matchDirection: YarrMatchDirection,
        _ parentMatchDirection: YarrMatchDirection,
        _ uncheckAmount: UInt32,
        _ frameLocation: UInt32,
        _ alternativeFrameLocation: UInt32
    ) {
        let beginTerm = body.terms.count
        var term = ByteTerm(type: .parentheticalAssertionBegin, flags: currentFlags, invert: invert, matchDirection: matchDirection)
        term.a = subpatternId
        term.parentMatchDirection = parentMatchDirection
        term.inputPosition = uncheckAmount
        term.frameLocation = frameLocation
        append(term)
        var alternative = ByteTerm.alternative(.alternativeBegin, currentFlags)
        alternative.frameLocation = alternativeFrameLocation
        append(alternative)
        parenthesesStack.append(ParenthesesStackEntry(beginTerm: beginTerm, savedAlternativeIndex: currentAlternativeIndex))
        currentAlternativeIndex = beginTerm + 1
    }

    private mutating func atomParentheticalAssertionEnd(
        _ lastSubpatternId: UInt32,
        _ frameLocation: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType
    ) {
        let beginTerm = popParenthesesStack()
        closeAlternative(beginTerm + 1)
        let endTerm = body.terms.count

        let invert = body.terms[beginTerm].invert
        let matchDirection = body.terms[beginTerm].matchDirection
        let subpatternId = body.terms[beginTerm].subpatternId

        var end = ByteTerm(type: .parentheticalAssertionEnd, flags: currentFlags, invert: invert, matchDirection: matchDirection)
        end.a = subpatternId
        end.b = lastSubpatternId
        append(end)
        body.terms[beginTerm].setParenthesesWidth(UInt32(endTerm - beginTerm))
        body.terms[endTerm].setParenthesesWidth(UInt32(endTerm - beginTerm))
        body.terms[endTerm].frameLocation = frameLocation

        body.terms[beginTerm].quantityMaxCount = quantityMaxCount
        body.terms[beginTerm].quantityType = quantityType
        body.terms[endTerm].quantityMaxCount = quantityMaxCount
        body.terms[endTerm].quantityType = quantityType
    }

    private mutating func popParenthesesStack() -> Int {
        let entry = parenthesesStack.removeLast()
        currentAlternativeIndex = entry.savedAlternativeIndex
        return entry.beginTerm
    }

    private mutating func closeAlternative(_ beginTermIn: Int) {
        var beginTerm = beginTermIn
        let origBeginTerm = beginTerm
        let endIndex = body.terms.count
        let frameLocation = body.terms[beginTerm].frameLocation

        if body.terms[beginTerm].alternativeNext == 0 {
            body.terms.remove(at: beginTerm)
        } else {
            while body.terms[beginTerm].alternativeNext != 0 {
                beginTerm += Int(body.terms[beginTerm].alternativeNext)
                body.terms[beginTerm].setAlternativeEnd(Int32(truncatingIfNeeded: endIndex - beginTerm))
                body.terms[beginTerm].frameLocation = frameLocation
            }
            body.terms[beginTerm].alternativeNext = Int32(truncatingIfNeeded: origBeginTerm - beginTerm)
            append(.alternative(.alternativeEnd, currentFlags))
            body.terms[endIndex].frameLocation = frameLocation
        }
    }

    private mutating func closeBodyAlternative() {
        var beginTerm = 0
        let origBeginTerm = 0
        let endIndex = body.terms.count
        let frameLocation = body.terms[beginTerm].frameLocation

        while body.terms[beginTerm].alternativeNext != 0 {
            beginTerm += Int(body.terms[beginTerm].alternativeNext)
            body.terms[beginTerm].setAlternativeEnd(Int32(truncatingIfNeeded: endIndex - beginTerm))
            body.terms[beginTerm].frameLocation = frameLocation
        }
        body.terms[beginTerm].alternativeNext = Int32(truncatingIfNeeded: origBeginTerm - beginTerm)
        append(.alternative(.bodyAlternativeEnd, currentFlags))
        body.terms[endIndex].frameLocation = frameLocation
    }

    private mutating func atomParenthesesSubpatternEnd(
        _ lastSubpatternId: UInt32,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityMinCount: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType,
        _ callFrameSize: UInt32
    ) {
        let beginTerm = popParenthesesStack()
        closeAlternative(beginTerm + 1)
        let endTerm = body.terms.count

        let parenthesesMatchDirection = body.terms[beginTerm].matchDirection
        let capture = body.terms[beginTerm].capture
        let subpatternId = body.terms[beginTerm].subpatternId

        let numSubpatterns = lastSubpatternId &- subpatternId &+ 1
        var parenthesesDisjunction = ByteDisjunction(numSubpatterns: numSubpatterns, frameSize: callFrameSize)
        let firstTermInParentheses = beginTerm + 1
        parenthesesDisjunction.terms.reserveCapacity(endTerm - firstTermInParentheses + 2)
        parenthesesDisjunction.terms.append(ByteTerm(type: .subpatternBegin, flags: currentFlags))
        parenthesesDisjunction.terms.append(contentsOf: body.terms[firstTermInParentheses..<endTerm])
        parenthesesDisjunction.terms.append(ByteTerm(type: .subpatternEnd, flags: currentFlags))

        body.terms.removeSubrange(beginTerm...)

        var term = ByteTerm.group(
            .parenthesesSubpattern,
            subpatternId,
            capture: capture,
            disjunction: UInt32(allParenthesesInfo.count),
            inputPosition,
            currentFlags
        )
        term.matchDirection = parenthesesMatchDirection
        append(term)
        allParenthesesInfo.append(parenthesesDisjunction)

        if pattern.hasDuplicateNamedCaptureGroups && capture {
            let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)]
            if duplicateNamedGroupId != 0 {
                body.terms[beginTerm].b = duplicateNamedGroupId
            }
        }

        body.terms[beginTerm].quantityMinCount = quantityMinCount
        body.terms[beginTerm].quantityMaxCount = quantityMaxCount
        body.terms[beginTerm].quantityType = quantityType
        body.terms[beginTerm].frameLocation = frameLocation
    }

    // ParenthesesSubpatternOnceEnd or ParenthesesSubpatternTerminalEnd.
    private mutating func atomParenthesesEnd(
        _ type: ByteTermType,
        _ inputPosition: UInt32,
        _ frameLocation: UInt32,
        _ quantityMinCount: UInt32,
        _ quantityMaxCount: UInt32,
        _ quantityType: QuantifierType
    ) {
        let beginTerm = popParenthesesStack()
        closeAlternative(beginTerm + 1)
        let endTerm = body.terms.count

        let capture = body.terms[beginTerm].capture
        let subpatternId = body.terms[beginTerm].subpatternId

        append(.group(type, subpatternId, capture: capture, inputPosition, currentFlags))

        if pattern.hasDuplicateNamedCaptureGroups && body.terms[beginTerm].capture {
            let duplicateNamedGroupId = pattern.duplicateNamedGroupForSubpatternId[Int(subpatternId)]
            if duplicateNamedGroupId != 0 {
                body.terms[endTerm].b = duplicateNamedGroupId
                body.terms[beginTerm].b = duplicateNamedGroupId
            }
        }

        body.terms[beginTerm].setParenthesesWidth(UInt32(endTerm - beginTerm))
        body.terms[endTerm].setParenthesesWidth(UInt32(endTerm - beginTerm))
        body.terms[endTerm].frameLocation = frameLocation
        if type == .parenthesesSubpatternOnceEnd {
            body.terms[endTerm].matchDirection = body.terms[beginTerm].matchDirection
        }

        body.terms[beginTerm].quantityMinCount = quantityMinCount
        body.terms[beginTerm].quantityMaxCount = quantityMaxCount
        body.terms[beginTerm].quantityType = quantityType
        body.terms[endTerm].quantityMinCount = quantityMinCount
        body.terms[endTerm].quantityMaxCount = quantityMaxCount
        body.terms[endTerm].quantityType = quantityType
    }

    private mutating func regexBegin(_ numSubpatterns: UInt32, _ callFrameSize: UInt32, _ onceThrough: Bool) {
        // The terms keep the storage init() took.
        body.numSubpatterns = numSubpatterns
        body.frameSize = callFrameSize
        append(.alternative(.bodyAlternativeBegin, onceThrough: onceThrough, currentFlags))
        body.terms[0].frameLocation = 0
        currentAlternativeIndex = 0
    }

    private mutating func regexEnd() {
        closeBodyAlternative()
    }

    private mutating func alternativeDisjunction(_ type: ByteTermType, onceThrough: Bool = false) {
        let newAlternativeIndex = body.terms.count
        body.terms[currentAlternativeIndex].alternativeNext = Int32(truncatingIfNeeded: newAlternativeIndex - currentAlternativeIndex)
        append(.alternative(type, onceThrough: onceThrough, currentFlags))
        currentAlternativeIndex = newAlternativeIndex
    }

    // Only the parentheses terms recurse, so this keeps nothing but indices and counts in its frame: an alternative's
    // start, a term, and a parentheses term's end are emitted out of line.
    private mutating func emitDisjunction(
        _ disjunctionIndex: Int,
        _ inputCountAlreadyChecked: CheckedCount,
        _ parenthesesInputCountAlreadyChecked: UInt32,
        _ matchDirection: YarrMatchDirection = .forward
    ) -> UInt32? {
        if !isSafeToRecurse() {
            return YarrErrorCode.tooManyDisjunctions
        }

        for alt in 0..<pattern.alternativeCount(of: disjunctionIndex) {
            let alternativeIndex = PatternAlternativeIndex(disjunction: disjunctionIndex, alternative: alt)
            var currentCountAlreadyChecked = inputCountAlreadyChecked
            if let error = emitAlternativeBegin(
                alternativeIndex,
                parenthesesInputCountAlreadyChecked,
                matchDirection,
                &currentCountAlreadyChecked
            ) {
                return error
            }

            for termIndex in 0..<pattern.termCount(of: alternativeIndex) {
                switch emitTerm(alternativeIndex, termIndex, currentCountAlreadyChecked, matchDirection) {
                case .emitted:
                    break
                case .failed(let error):
                    return error
                case .nested(let nested):
                    if let error = emitDisjunction(
                        nested.disjunction,
                        nested.inputCountAlreadyChecked,
                        nested.parenthesesInputCountAlreadyChecked,
                        nested.matchDirection
                    ) {
                        return error
                    }
                    emitTermEnd(alternativeIndex, termIndex, currentCountAlreadyChecked)
                }
            }
        }
        return nil
    }

    // The alternative's start: its disjunction term unless it is the first, then its input check. Adds the count it
    // checks to `currentCountAlreadyChecked`.
    @inline(never)
    private mutating func emitAlternativeBegin(
        _ alternativeIndex: PatternAlternativeIndex,
        _ parenthesesInputCountAlreadyChecked: UInt32,
        _ matchDirection: YarrMatchDirection,
        _ currentCountAlreadyChecked: inout CheckedCount
    ) -> UInt32? {
        let alternative = pattern[alternative: alternativeIndex]
        if alternativeIndex.alternative != 0 {
            if alternativeIndex.disjunction == YarrPatternModel.body {
                alternativeDisjunction(.bodyAlternativeDisjunction, onceThrough: alternative.onceThrough)
            } else {
                alternativeDisjunction(.alternativeDisjunction)
            }
        }

        let countToCheck = alternative.minimumSize &- parenthesesInputCountAlreadyChecked
        if countToCheck != 0 {
            append(.checkInput(matchDirection, countToCheck))
            currentCountAlreadyChecked = currentCountAlreadyChecked + countToCheck
            if currentCountAlreadyChecked.hasOverflowed {
                return YarrErrorCode.offsetTooLarge
            }
        }
        return nil
    }

    // The disjunction a parentheses term's begin leaves emitDisjunction to emit, and the counts it starts from.
    private struct NestedDisjunction {
        var disjunction: Int
        var inputCountAlreadyChecked: CheckedCount
        var parenthesesInputCountAlreadyChecked: UInt32
        var matchDirection: YarrMatchDirection
    }

    private enum TermEmission {
        case emitted
        case failed(UInt32)
        // The term's begin is emitted; emitTermEnd closes it once the disjunction is.
        case nested(NestedDisjunction)
    }

    // Emits the term, or a parentheses term's begin.
    @inline(never)
    private mutating func emitTerm(
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int,
        _ currentCountAlreadyChecked: CheckedCount,
        _ matchDirection: YarrMatchDirection
    ) -> TermEmission {
        let term = pattern[term: alternativeIndex, termIndex]
        let frameLocation = hasFrameLocation(term, eitherUnicode: eitherUnicode) ? term.frameLocation : 0
        switch term.type {
        case .assertionBOL, .assertionEOL, .assertionBOI, .assertionEOI, .assertionWordBoundary:
            let currentInputPosition = currentCountAlreadyChecked - term.inputPosition
            if currentInputPosition.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }
            switch term.type {
            case .assertionBOL:
                append(.assertion(.assertionBOL, matchDirection, currentInputPosition.value, term.currentFlags))
            case .assertionEOL:
                append(.assertion(.assertionEOL, matchDirection, currentInputPosition.value, term.currentFlags))
            case .assertionBOI:
                append(.assertion(.assertionBOI, matchDirection, currentInputPosition.value, term.currentFlags))
            case .assertionEOI:
                var eoi = ByteTerm.assertion(.assertionEOI, matchDirection, currentInputPosition.value, term.currentFlags)
                eoi.withOptionalLineTerminator = term.withOptionalLineTerminator
                append(eoi)
            default:
                append(
                    .assertion(
                        .assertionWordBoundary,
                        matchDirection,
                        currentInputPosition.value,
                        term.currentFlags,
                        invert: term.invert
                    )
                )
            }

        case .patternCharacter:
            let currentInputPosition = currentCountAlreadyChecked - term.inputPosition
            if currentInputPosition.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }
            atomPatternCharacter(
                term.patternCharacter,
                matchDirection,
                currentInputPosition.value,
                frameLocation,
                term.quantityMaxCount,
                term.quantityType,
                term.currentFlags
            )

        case .characterClass:
            let currentInputPosition = currentCountAlreadyChecked - term.inputPosition
            if currentInputPosition.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }
            atomCharacterClass(
                classes[term.characterClass],
                term.invert,
                matchDirection,
                currentInputPosition.value,
                frameLocation,
                term.quantityMaxCount,
                term.quantityType,
                term.currentFlags
            )

        case .numberedBackReference, .namedBackReference:
            let currentInputPosition = currentCountAlreadyChecked - term.inputPosition
            if currentInputPosition.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }
            atomBackReference(
                term.type == .namedBackReference,
                term.backReferenceSubpatternId,
                matchDirection,
                currentInputPosition.value,
                frameLocation,
                term.quantityMaxCount,
                term.quantityType,
                term.currentFlags
            )

        case .numberedForwardReference, .namedForwardReference:
            break

        case .parenthesesSubpattern:
            let delegateEndInputOffset = currentCountAlreadyChecked - term.inputPosition
            if delegateEndInputOffset.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }
            var disjunctionAlreadyCheckedCount: UInt32 = 0
            if term.quantityMaxCount == 1 && !term.parentheses.isCopy {
                var alternativeFrameLocation = frameLocation
                // For QuantifierType::FixedCount we pre-check the minimum size; for greedy/non-greedy we reserve a slot in the frame.
                if term.quantityType == .fixedCount {
                    disjunctionAlreadyCheckedCount = pattern[disjunction: term.parentheses.disjunction].minimumSize
                } else {
                    alternativeFrameLocation &+= YarrStackSpaceForBackTrackInfo.parenthesesOnce
                }
                atomParenthesesBegin(
                    .parenthesesSubpatternOnceBegin,
                    term.parentheses.subpatternId,
                    matchDirection,
                    term.capture,
                    disjunctionAlreadyCheckedCount + delegateEndInputOffset.value,
                    frameLocation,
                    alternativeFrameLocation
                )
            } else if term.parentheses.isTerminal {
                atomParenthesesBegin(
                    .parenthesesSubpatternTerminalBegin,
                    term.parentheses.subpatternId,
                    matchDirection,
                    term.capture,
                    delegateEndInputOffset.value,
                    frameLocation,
                    frameLocation &+ YarrStackSpaceForBackTrackInfo.parenthesesTerminal
                )
            } else {
                atomParenthesesBegin(
                    .parenthesesSubpatternOnceBegin,
                    term.parentheses.subpatternId,
                    matchDirection,
                    term.capture,
                    delegateEndInputOffset.value,
                    frameLocation,
                    0
                )
            }
            return .nested(
                NestedDisjunction(
                    disjunction: term.parentheses.disjunction,
                    inputCountAlreadyChecked: currentCountAlreadyChecked,
                    parenthesesInputCountAlreadyChecked: disjunctionAlreadyCheckedCount,
                    matchDirection: matchDirection
                )
            )

        case .parentheticalAssertion:
            let alternativeFrameLocation = frameLocation &+ YarrStackSpaceForBackTrackInfo.parentheticalAssertion
            let positiveInputOffset = currentCountAlreadyChecked - term.inputPosition
            if positiveInputOffset.hasOverflowed {
                return .failed(YarrErrorCode.offsetTooLarge)
            }

            let sameDirection = term.matchDirection == matchDirection
            let nested = pattern[disjunction: term.parentheses.disjunction]
            let origin: UInt32 = (term.matchDirection == .forward && matchDirection == .forward) ? term.inputPosition : 0

            let alreadyChecked = min(sameDirection ? positiveInputOffset.value : term.inputPosition, nested.minimumSize)
            let uncheckAmount =
                sameDirection ? positiveInputOffset.value &- alreadyChecked : positiveInputOffset.value &+ alreadyChecked
            atomParentheticalAssertionBegin(
                term.parentheses.subpatternId,
                term.invert,
                term.matchDirection,
                matchDirection,
                uncheckAmount,
                frameLocation,
                alternativeFrameLocation
            )
            return .nested(
                NestedDisjunction(
                    disjunction: term.parentheses.disjunction,
                    inputCountAlreadyChecked: CheckedCount(origin &+ alreadyChecked),
                    parenthesesInputCountAlreadyChecked: alreadyChecked,
                    matchDirection: term.matchDirection
                )
            )

        case .dotStarEnclosure:
            var enclosure = ByteTerm(type: .dotStarEnclosure, flags: currentFlags)
            enclosure.a = (term.bolAnchor ? 1 : 0) | (term.eolAnchor ? 2 : 0)
            append(enclosure)
        }
        return .emitted
    }

    // Closes the parentheses term whose begin emitTerm emitted, once its disjunction is emitted. Parentheses terms
    // always keep their frame location (hasFrameLocation), so term.frameLocation is the one emitTerm passed.
    @inline(never)
    private mutating func emitTermEnd(
        _ alternativeIndex: PatternAlternativeIndex,
        _ termIndex: Int,
        _ currentCountAlreadyChecked: CheckedCount
    ) {
        let term = pattern[term: alternativeIndex, termIndex]
        if term.type == .parentheticalAssertion {
            atomParentheticalAssertionEnd(term.parentheses.lastSubpatternId, term.frameLocation, term.quantityMaxCount, term.quantityType)
            return
        }
        // emitTerm checked that this does not overflow.
        let delegateEndInputOffset = (currentCountAlreadyChecked - term.inputPosition).value
        if term.quantityMaxCount == 1 && !term.parentheses.isCopy {
            atomParenthesesEnd(
                .parenthesesSubpatternOnceEnd,
                delegateEndInputOffset,
                term.frameLocation,
                term.quantityMinCount,
                term.quantityMaxCount,
                term.quantityType
            )
        } else if term.parentheses.isTerminal {
            atomParenthesesEnd(
                .parenthesesSubpatternTerminalEnd,
                delegateEndInputOffset,
                term.frameLocation,
                term.quantityMinCount,
                term.quantityMaxCount,
                term.quantityType
            )
        } else {
            atomParenthesesSubpatternEnd(
                term.parentheses.lastSubpatternId,
                delegateEndInputOffset,
                term.frameLocation,
                term.quantityMinCount,
                term.quantityMaxCount,
                term.quantityType,
                pattern[disjunction: term.parentheses.disjunction].callFrameSize
            )
        }
    }
}

// MARK: - Code point predicates

// WTF's code point predicates (ASCIICType.h) and ICU's U_IS_BMP and U16_ macros.
func isASCIIAlpha(_ ch: UInt32) -> Bool {
    (ch | 0x20) >= UInt32(UInt8(ascii: "a")) && (ch | 0x20) <= UInt32(UInt8(ascii: "z"))
}
@inline(always)
func isASCII(_ c: UInt32) -> Bool { c < 0x80 }
@inline(always)
func isLatin1(_ c: UInt32) -> Bool { c <= 0xff }
// U_IS_BMP.
@inline(always)
func isBMP(_ c: UInt32) -> Bool { c <= 0xffff }
@inline(always)
func toASCIIUpper(_ c: UInt32) -> UInt32 { c >= 0x61 && c <= 0x7a ? c & ~0x20 : c }
@inline(always)
func toASCIILower(_ c: UInt32) -> UInt32 { c >= 0x41 && c <= 0x5a ? c | 0x20 : c }
// U16_IS_LEAD, U16_IS_TRAIL, U16_IS_SURROGATE, U16_LEAD, U16_TRAIL, U16_LENGTH and U16_GET_SUPPLEMENTARY.
@inline(always)
func isLeadSurrogate(_ c: UInt32) -> Bool { c & 0xFFFF_FC00 == 0xD800 }
@inline(always)
func isTrailSurrogate(_ c: UInt32) -> Bool { c & 0xFFFF_FC00 == 0xDC00 }
@inline(always)
func isSurrogate(_ c: UInt32) -> Bool { c & 0xFFFF_F800 == 0xD800 }
@inline(always)
func leadSurrogate(_ c: UInt32) -> UInt16 { UInt16(truncatingIfNeeded: (c >> 10) + 0xD7C0) }
@inline(always)
func trailSurrogate(_ c: UInt32) -> UInt16 { UInt16(truncatingIfNeeded: (c & 0x3FF) | 0xDC00) }
@inline(always)
func utf16Length(_ c: UInt32) -> UInt32 { isBMP(c) ? 1 : 2 }
@inline(always)
func supplementary(_ lead: UInt32, _ trail: UInt32) -> UInt32 {
    (lead << 10) &+ trail &- ((0xD800 << 10) &+ 0xDC00 &- 0x10000)
}

// MARK: - The dump (Options::dumpCompiledRegExpPatterns)

private struct ByteTermDumper {
    let eitherUnicode: Bool
    // Each class's text, in the bytecode's order.
    let classDumpTexts: [[UInt8]]
    let allParenthesesInfo: [ByteDisjunction]
    var out: [UInt8] = []
    var nesting: UInt32 = 0
    var lineIndent: UInt32 = 0
    var recursiveDump = false

    mutating func print(_ text: String) {
        out.append(contentsOf: text.utf8)
    }

    mutating func printNumber(_ value: UInt32) {
        print(String(value))
    }

    mutating func outputTermIndexAndNest(_ index: Int, _ termNestingIn: UInt32) {
        var termNesting = termNestingIn
        if !recursiveDump {
            termNesting = 1
        }
        for _ in 0..<lineIndent {
            print(" ")
        }
        let digits = String(index)
        // printf("%4zu").
        for _ in digits.utf8.count..<max(4, digits.utf8.count) {
            print(" ")
        }
        print(digits)
        for _ in 0..<termNesting {
            print("  ")
        }
    }

    mutating func dumpQuantity(_ term: ByteTerm) {
        if term.quantityType == .fixedCount {
            if term.quantityMaxCount > 1 {
                print(" {")
                printNumber(term.quantityMaxCount)
                print("}")
            }
            return
        }
        print(" {")
        printNumber(term.quantityMinCount)
        if term.quantityMaxCount == UInt32.max {
            print(",inf")
        } else {
            print(",")
            printNumber(term.quantityMaxCount)
        }
        print("}")
        if term.quantityType == .greedy {
            print(" greedy")
        } else if term.quantityType == .nonGreedy {
            print(" non-greedy")
        }
    }

    mutating func dumpCaptured(_ term: ByteTerm) {
        if term.capture {
            print(" captured (#")
            printNumber(term.subpatternId)
            print(")")
        }
    }

    mutating func dumpInverted(_ term: ByteTerm) {
        if term.invert {
            print(" inverted")
        }
    }

    mutating func dumpMatchDirection(_ term: ByteTerm) {
        if term.matchDirection == .backward {
            if term.type == .parentheticalAssertionBegin || term.type == .parentheticalAssertionEnd {
                print(" lookbehind")
            } else {
                print(" backward")
            }
        }
    }

    mutating func dumpInputPosition(_ term: ByteTerm) {
        print(" inputPosition ")
        printNumber(term.inputPosition)
    }

    mutating func dumpFrameLocation(_ term: ByteTerm) {
        print(" frameLocation ")
        printNumber(term.frameLocation)
    }

    // dumpChar32() in YarrPattern.cpp: the character itself from ' ' to 0xff, else "0x%04x".
    mutating func dumpCharacter(_ term: ByteTerm) {
        print(" ")
        let c = term.patternCharacter
        if c >= 0x20 && c <= 0xff {
            out.append(UInt8(ascii: "'"))
            out.append(UInt8(c))
            out.append(UInt8(ascii: "'"))
        } else {
            let digits = String(c, radix: 16)
            print("0x")
            for _ in digits.utf8.count..<max(4, digits.utf8.count) {
                print("0")
            }
            print(digits)
        }
    }

    mutating func dumpCharClass(_ term: ByteTerm) {
        print(" ")
        out.append(contentsOf: classDumpTexts[Int(term.a)])
    }

    mutating func dumpTerm(_ idx: Int, _ term: ByteTerm) {
        switch term.type {
        case .bodyAlternativeBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("BodyAlternativeBegin")
            if term.onceThrough {
                print(" onceThrough")
            }
        case .bodyAlternativeDisjunction:
            outputTermIndexAndNest(idx, nesting &- 1)
            print("BodyAlternativeDisjunction")
        case .bodyAlternativeEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("BodyAlternativeEnd")
        case .alternativeBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("AlternativeBegin")
            dumpFrameLocation(term)
        case .alternativeDisjunction:
            outputTermIndexAndNest(idx, nesting &- 1)
            print("AlternativeDisjunction")
            dumpFrameLocation(term)
        case .alternativeEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("AlternativeEnd")
            dumpFrameLocation(term)
        case .subpatternBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("SubpatternBegin")
            dumpMatchDirection(term)
        case .subpatternEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("SubpatternEnd")
            dumpMatchDirection(term)
        case .assertionBOL:
            outputTermIndexAndNest(idx, nesting)
            print("AssertionBOL")
            dumpMatchDirection(term)
            dumpInputPosition(term)
        case .assertionEOL:
            outputTermIndexAndNest(idx, nesting)
            print("AssertionEOL")
            dumpMatchDirection(term)
            dumpInputPosition(term)
        case .assertionBOI:
            outputTermIndexAndNest(idx, nesting)
            print("AssertionBOI")
            dumpMatchDirection(term)
            dumpInputPosition(term)
        case .assertionEOI:
            outputTermIndexAndNest(idx, nesting)
            print("AssertionEOI ")
            print(term.withOptionalLineTerminator ? "(\\Z)" : "(\\z)")
            dumpMatchDirection(term)
            dumpInputPosition(term)
        case .assertionWordBoundary:
            outputTermIndexAndNest(idx, nesting)
            print("AssertionWordBoundary")
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
        case .patternCharacterOnce, .patternCharacterOnceBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCharacterOnce")
            dumpInverted(term)
            dumpInputPosition(term)
            dumpCharacter(term)
            dumpQuantity(term)
            dumpMatchDirection(term)
        case .patternCharacterFixed, .patternCharacterFixedBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCharacterFixed")
            dumpInverted(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
            dumpCharacter(term)
            print(" {")
            printNumber(term.quantityMinCount)
            print("}")
            dumpMatchDirection(term)
        case .patternCharacterGreedy, .patternCharacterGreedyBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCharacterGreedy")
            dumpInverted(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
            dumpCharacter(term)
            dumpQuantity(term)
            dumpMatchDirection(term)
        case .patternCharacterNonGreedy, .patternCharacterNonGreedyBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCharacterNonGreedy")
            dumpInverted(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
            dumpCharacter(term)
            dumpQuantity(term)
            dumpMatchDirection(term)
        case .patternCasedCharacterOnce, .patternCasedCharacterOnceBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCasedCharacterOnce")
            dumpMatchDirection(term)
        case .patternCasedCharacterFixed, .patternCasedCharacterFixedBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCasedCharacterFixed")
            dumpMatchDirection(term)
        case .patternCasedCharacterGreedy, .patternCasedCharacterGreedyBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCasedCharacterGreedy")
            dumpMatchDirection(term)
        case .patternCasedCharacterNonGreedy, .patternCasedCharacterNonGreedyBackward:
            outputTermIndexAndNest(idx, nesting)
            print("PatternCasedCharacterNonGreedy")
            dumpMatchDirection(term)
        case .characterClass, .characterClassBackward:
            outputTermIndexAndNest(idx, nesting)
            print("CharacterClass")
            dumpInverted(term)
            dumpInputPosition(term)
            if term.quantityType != .fixedCount || eitherUnicode {
                dumpFrameLocation(term)
            }
            dumpCharClass(term)
            dumpQuantity(term)
            dumpMatchDirection(term)
        case .backReference, .backReferenceBackward:
            outputTermIndexAndNest(idx, nesting)
            print("BackReference #")
            printNumber(term.subpatternId)
            dumpInputPosition(term)
            dumpQuantity(term)
        case .parenthesesSubpattern:
            outputTermIndexAndNest(idx, nesting)
            print("ParenthesesSubpattern")
            dumpCaptured(term)
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
            dumpQuantity(term)
            if recursiveDump {
                print("\n")
                dumpDisjunction(allParenthesesInfo[Int(term.c)], nesting)
            }
        case .parenthesesSubpatternOnceBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("ParenthesesSubpatternOnceBegin")
            dumpCaptured(term)
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
        case .parenthesesSubpatternOnceEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("ParenthesesSubpatternOnceEnd")
            dumpCaptured(term)
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
        case .parenthesesSubpatternTerminalBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("ParenthesesSubpatternTerminalBegin")
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
        case .parenthesesSubpatternTerminalEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("ParenthesesSubpatternTerminalEnd")
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
        case .parentheticalAssertionBegin:
            outputTermIndexAndNest(idx, nesting)
            nesting += 1
            print("ParentheticalAssertionBegin")
            dumpInverted(term)
            dumpMatchDirection(term)
            print(" uncheck ")
            printNumber(term.inputPosition)
            print(term.parentMatchDirection == .backward ? " backward" : "")
            dumpFrameLocation(term)
        case .parentheticalAssertionEnd:
            nesting &-= 1
            outputTermIndexAndNest(idx, nesting)
            print("ParentheticalAssertionEnd")
            dumpInverted(term)
            dumpMatchDirection(term)
            dumpInputPosition(term)
            dumpFrameLocation(term)
        case .checkInput:
            outputTermIndexAndNest(idx, nesting)
            print("CheckInput ")
            printNumber(term.checkInputCount)
            dumpMatchDirection(term)
        case .dotStarEnclosure:
            outputTermIndexAndNest(idx, nesting)
            print("DotStarEnclosure")
        }
    }

    mutating func dumpDisjunction(_ disjunction: ByteDisjunction, _ nestingIn: UInt32 = 0) {
        let savedLineIndent = lineIndent
        if nestingIn == 0 {
            // A disjunction has no address of its own here: the dump prints 0x0 where a pointer would be.
            print("ByteDisjunction(0x0):\n")
            recursiveDump = true
            nesting = 1
        } else {
            lineIndent = nestingIn - 1
        }
        for (idx, term) in disjunction.terms.enumerated() {
            dumpTerm(idx, term)
            if term.type != .parenthesesSubpattern {
                print("\n")
            }
        }
        lineIndent = savedLineIndent
    }
}

// MARK: - The bytecode

// Layout of the words interpret() reads (YarrInterpreterMatcher.swift):
// - header: flags, numSubpatterns, offsetVectorBaseForNamedCaptures, offsetsSize, numDuplicateNamedCaptureGroups,
//   endAnchoredFixedSize, the newline, wordchar and word-boundary classes' offsets, the body's offset, the offset
//   of duplicateNamedGroupForSubpatternId (its count, then its entries), and the body's prefilter;
// - each disjunction: numSubpatterns, frameSize, its term count, then its terms, `ByteCode.termStride` words each;
// - each class: anyCharacter, widths and whether it has a BMP table, the four counts, a bitmap of the Latin-1
//   characters' answers, then matches8, ranges8, matches32, ranges32.
enum ByteCode {
    static let flags = 0
    static let numSubpatterns = 1
    static let offsetVectorBaseForNamedCaptures = 2
    static let offsetsSize = 3
    static let numDuplicateNamedCaptureGroups = 4
    static let endAnchoredFixedSize = 5
    static let newlineClass = 6
    static let wordcharClass = 7
    static let ignoreCaseWordcharClass = 8
    static let body = 9
    static let duplicateNamedGroupForSubpatternId = 10
    // The body's prefilter term's offset plus one, or zero, and its distance from the start of a match (Matcher).
    static let prefilterTerm = 11
    static let prefilterDistance = 12
    static let headerSize = 13

    static let disjunctionNumSubpatterns = 0
    static let disjunctionFrameSize = 1
    static let disjunctionTermCount = 2
    static let disjunctionHeaderSize = 3

    // A term: its info word (type, flags, capture, invert, withOptionalLineTerminator, matchDirection,
    // parentMatchDirection, quantityType), then inputPosition, frameLocation, quantityMinCount, quantityMaxCount, a,
    // b and c. For a class term `a` is the class's offset, for ParenthesesSubpattern `c` is its disjunction's.
    static let termStride = 8
    static let termInfo = 0
    static let termInputPosition = 1
    static let termFrameLocation = 2
    static let termQuantityMinCount = 3
    static let termQuantityMaxCount = 4
    static let termA = 5
    static let termB = 6
    static let termC = 7

    static let infoFlagsShift: UInt32 = 8
    static let infoCapture: UInt32 = 1 << 16
    static let infoInvert: UInt32 = 1 << 17
    static let infoWithOptionalLineTerminator: UInt32 = 1 << 18
    static let infoMatchDirectionShift: UInt32 = 19
    static let infoParentMatchDirectionShift: UInt32 = 20
    static let infoQuantityTypeShift: UInt32 = 21

    // The class header word's bits: anyCharacter, the widths from classWidthsShift, and whether it has a table.
    static let classAnyCharacter: UInt32 = 1
    static let classWidthsShift: UInt32 = 1
    static let classHasTable: UInt32 = 1 << 3

    static let classHeader = 0
    static let classMatches8Count = 1
    static let classRanges8Count = 2
    static let classMatches32Count = 3
    static let classRanges32Count = 4
    static let classLatin1Bitmap = 5
    static let classData = 13
}

// The answers the class gives for the Latin-1 characters, found as a match finds them: from a table when it has one
// (each table holds the class's matches and ranges), else by searching its matches and ranges, linearly up to six
// entries and by binary search beyond.
private func latin1Bitmap(_ characterClass: borrowing CharacterClassView) -> InlineArray<8, UInt32> {
    var bitmap = InlineArray<8, UInt32>(repeating: 0)
    let matches = characterClass.matches8
    let ranges = characterClass.ranges8
    if characterClass.anyCharacter {
        for i in bitmap.indices {
            bitmap[i] = ~0
        }
        return bitmap
    }
    // The searches below answer exactly whether a character is in the lists when the lists are sorted, as the
    // pattern's are: then the bits are set from the lists themselves. Otherwise each character is searched as the
    // matcher would.
    if characterClass.table != nil || characterClass.hasLatin1Table || isSorted(matches, ranges) {
        for i in matches.indices where matches[i] <= 0xFF {
            bitmap[Int(matches[i] >> 5)] |= 1 << (matches[i] & 31)
        }
        for i in ranges.indices {
            let range = ranges[i]
            if range.begin <= 0xFF && range.begin <= range.end {
                for ch in range.begin...min(range.end, 0xFF) {
                    bitmap[Int(ch >> 5)] |= 1 << (ch & 31)
                }
            }
        }
        return bitmap
    }
    for ch in UInt32(0)...0xFF where searchCharacterClass(matches, ranges, ch) {
        bitmap[Int(ch >> 5)] |= 1 << (ch & 31)
    }
    return bitmap
}

// Whether the matches ascend and the ranges are ordered, each ending below the next one's start.
private func isSorted(_ matches: Span<UInt32>, _ ranges: Span<CharacterRange>) -> Bool {
    var i = 1
    while i < matches.count {
        if matches[i - 1] > matches[i] {
            return false
        }
        i += 1
    }
    for i in ranges.indices where ranges[i].begin > ranges[i].end || (i + 1 < ranges.count && ranges[i].end >= ranges[i + 1].begin) {
        return false
    }
    return true
}

func characterClassRangesContain(_ ranges: Span<CharacterRange>, _ ch: UInt32) -> Bool {
    for i in ranges.indices where ch >= ranges[i].begin && ch <= ranges[i].end {
        return true
    }
    return false
}

// testCharacterClass's search of a class's matches and ranges.
func searchCharacterClass(_ matches: Span<UInt32>, _ ranges: Span<CharacterRange>, _ ch: UInt32) -> Bool {
    let thresholdForBinarySearch = 6
    if !matches.isEmpty {
        if matches.count > thresholdForBinarySearch {
            var low = 0
            var high = matches.count - 1
            while low <= high {
                let mid = low + (high - low) / 2
                let diff = Int32(bitPattern: ch &- matches[mid])
                if diff == 0 {
                    return true
                }
                if diff < 0 {
                    if mid == low {
                        break
                    }
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
        } else {
            for i in matches.indices where matches[i] == ch {
                return true
            }
        }
    }
    let rangeCount = ranges.count
    if rangeCount != 0 {
        if rangeCount > thresholdForBinarySearch {
            var low = 0
            var high = rangeCount - 1
            while low <= high {
                let mid = low + (high - low) / 2
                let rangeBeginDiff = Int32(bitPattern: ch &- ranges[mid].begin)
                if rangeBeginDiff >= 0 && ch <= ranges[mid].end {
                    return true
                }
                if rangeBeginDiff < 0 {
                    if mid == low {
                        return false
                    }
                    high = mid - 1
                } else {
                    low = mid + 1
                }
            }
        } else if characterClassRangesContain(ranges, ch) {
            return true
        }
    }
    return false
}

// When the body is one alternative that begins by checking its input and then reads one character or class, matched
// once and forward: that term's index and where it reads from the start of a match. A start where the term does not
// match fails there, before anything else runs, so the matcher skips to the next start where it does.
private func bodyPrefilter(_ pattern: borrowing YarrPatternModel, _ body: ByteDisjunction) -> (term: Int, distance: UInt32)? {
    if body.terms.count < 3 || pattern.flags & YarrFlag.sticky != 0 {
        return nil
    }
    let begin = body.terms[0]
    let check = body.terms[1]
    // One alternative, not matched once through, then CheckInput, then the term, forward.
    if begin.type != .bodyAlternativeBegin || begin.alternativeNext != 0 || begin.onceThrough || check.type != .checkInput
        || check.checkInputCount == 0 || check.matchDirection != .forward
    {
        return nil
    }
    // Word boundaries and lookbehinds before the term change neither the position nor anything a later start reads:
    // a start the term rejects fails whatever they answer. A lookbehind qualifies when its terms capture nothing, call
    // no nested disjunction and take no frame capacity.
    var index = 2
    while index < body.terms.count {
        let term = body.terms[index]
        if term.type == .assertionWordBoundary {
            index += 1
            continue
        }
        if term.type == .parentheticalAssertionBegin && term.matchDirection == .backward {
            let end = index + Int(term.c)
            if end < body.terms.count && body.terms[(index + 1)..<end].allSatisfy({ isSimpleLookbehindTerm($0.type) }) {
                index = end + 1
                continue
            }
        }
        break
    }
    if index >= body.terms.count {
        return nil
    }
    let first = body.terms[index]
    if first.matchDirection != .forward || first.inputPosition > check.checkInputCount {
        return nil
    }
    let eitherUnicode = pattern.eitherUnicode
    switch first.type {
    case .patternCharacterOnce:
        let ch = first.patternCharacter
        if eitherUnicode && (ch > 0xFFFF || (ch >= 0xD800 && ch <= 0xDFFF)) {
            return nil
        }
    case .patternCasedCharacterOnce:
        if eitherUnicode {
            return nil
        }
    case .characterClass:
        if eitherUnicode || first.quantityType != .fixedCount || first.quantityMaxCount != 1 {
            return nil
        }
    default:
        return nil
    }
    return (index, check.checkInputCount - first.inputPosition)
}

private func isSimpleLookbehindTerm(_ type: ByteTermType) -> Bool {
    switch type {
    case .checkInput, .alternativeBegin, .alternativeDisjunction, .alternativeEnd, .assertionBOL, .assertionEOL,
        .assertionBOI, .assertionEOI, .assertionWordBoundary, .patternCharacterOnceBackward, .patternCharacterFixedBackward,
        .patternCharacterGreedyBackward, .patternCharacterNonGreedyBackward, .patternCasedCharacterOnceBackward,
        .patternCasedCharacterFixedBackward, .patternCasedCharacterGreedyBackward, .patternCasedCharacterNonGreedyBackward,
        .characterClassBackward:
        return true
    default:
        return false
    }
}

private func writeBytecode(
    _ pattern: borrowing YarrPatternModel,
    _ classes: ByteCompiledClasses,
    _ body: ByteDisjunction,
    _ allParenthesesInfo: [ByteDisjunction],
    into words: inout JSC.Yarr.YarrCompiledWords
) {
    let base = words.size()
    func put(_ word: UInt32) { words.push_back(word) }

    // Offsets are relative to the bytecode's start: lay the disjunctions and classes out first.
    var disjunctionOffsets: [UInt32] = []
    var offset = ByteCode.headerSize + 1 + pattern.duplicateNamedGroupForSubpatternId.count
    let bodyOffset = offset
    offset += ByteCode.disjunctionHeaderSize + body.terms.count * ByteCode.termStride
    for disjunction in allParenthesesInfo {
        disjunctionOffsets.append(UInt32(offset))
        offset += ByteCode.disjunctionHeaderSize + disjunction.terms.count * ByteCode.termStride
    }
    var classOffsets: [UInt32] = []
    for reference in classes.references {
        let characterClass = pattern[characterClass: reference]
        classOffsets.append(UInt32(offset))
        offset +=
            ByteCode.classData + characterClass.matches8.count + 2 * characterClass.ranges8.count + characterClass.matches32.count
            + 2 * characterClass.ranges32.count
    }

    let ignoreCaseWordcharClass = pattern.eitherUnicode ? classes.wordUnicodeIgnoreCase : classes.wordchar
    words.reserve(.init(Int(base) + offset))
    put(pattern.flags)
    put(body.numSubpatterns)
    put(pattern.offsetVectorBaseForNamedCaptures)
    put(pattern.offsetsSize)
    put(pattern.numDuplicateNamedCaptureGroups)
    put(pattern.endAnchoredFixedSize)
    put(classOffsets[Int(classes.newline)])
    put(classOffsets[Int(classes.wordchar)])
    put(classOffsets[Int(ignoreCaseWordcharClass)])
    put(UInt32(bodyOffset))
    put(UInt32(ByteCode.headerSize))
    let prefilter = bodyPrefilter(pattern, body)
    put(prefilter.map { UInt32(bodyOffset + ByteCode.disjunctionHeaderSize + $0.term * ByteCode.termStride) + 1 } ?? 0)
    put(prefilter?.distance ?? 0)
    put(UInt32(pattern.duplicateNamedGroupForSubpatternId.count))
    for entry in pattern.duplicateNamedGroupForSubpatternId {
        put(entry)
    }

    func putDisjunction(_ disjunction: ByteDisjunction) {
        put(disjunction.numSubpatterns)
        put(disjunction.frameSize)
        put(UInt32(disjunction.terms.count))
        for term in disjunction.terms {
            var info = UInt32(term.type.rawValue) | (term.flags << ByteCode.infoFlagsShift)
            if term.capture {
                info |= ByteCode.infoCapture
            }
            if term.invert {
                info |= ByteCode.infoInvert
            }
            if term.withOptionalLineTerminator {
                info |= ByteCode.infoWithOptionalLineTerminator
            }
            info |= UInt32(term.matchDirection.rawValue) << ByteCode.infoMatchDirectionShift
            info |= UInt32(term.parentMatchDirection.rawValue) << ByteCode.infoParentMatchDirectionShift
            info |= UInt32(term.quantityType.rawValue) << ByteCode.infoQuantityTypeShift
            put(info)
            put(term.inputPosition)
            put(term.frameLocation)
            put(term.quantityMinCount)
            put(term.quantityMaxCount)
            switch term.type {
            case .characterClass, .characterClassBackward:
                put(classOffsets[Int(term.a)])
            default:
                put(term.a)
            }
            put(term.b)
            put(term.type == .parenthesesSubpattern ? disjunctionOffsets[Int(term.c)] : term.c)
        }
    }

    func putLists(_ characterClass: borrowing CharacterClassView) {
        for i in characterClass.matches8.indices {
            put(characterClass.matches8[i])
        }
        for i in characterClass.ranges8.indices {
            put(characterClass.ranges8[i].begin)
            put(characterClass.ranges8[i].end)
        }
        for i in characterClass.matches32.indices {
            put(characterClass.matches32[i])
        }
        for i in characterClass.ranges32.indices {
            put(characterClass.ranges32[i].begin)
            put(characterClass.ranges32[i].end)
        }
    }

    putDisjunction(body)
    for disjunction in allParenthesesInfo {
        putDisjunction(disjunction)
    }
    for reference in classes.references {
        let characterClass = pattern[characterClass: reference]
        put(
            (characterClass.anyCharacter ? ByteCode.classAnyCharacter : 0)
                | (UInt32(characterClass.characterWidths.rawValue) << ByteCode.classWidthsShift)
                | (characterClass.table != nil ? ByteCode.classHasTable : 0)
        )
        put(UInt32(characterClass.matches8.count))
        put(UInt32(characterClass.ranges8.count))
        put(UInt32(characterClass.matches32.count))
        put(UInt32(characterClass.ranges32.count))
        let bitmap = latin1Bitmap(pattern[classView: characterClass])
        for i in bitmap.indices {
            put(bitmap[i])
        }
        putLists(pattern[classView: characterClass])
    }
    precondition(words.size() - base == offset)
}

/// Frees the storage the bytecode compiler, the interpreter, the JIT compile and the pattern constructor keep between
/// calls.
///
/// That is the term list, the interpreter's frame storage, the JIT context's and generator's storage, and the pattern
/// constructor's columns; the next compile or match that needs storage allocates it again.
@_expose(Cxx)
func yarrReleaseSpareStorage() {
    spareTermStorage.withLock { $0 = [] }
    releaseSpareFrameStorage()
    releaseSpareContextStorage()
    releaseSpareGeneratorStorage()
    releaseSparePatternStorage()
}

// Compiles the model with its classes; returns what yarrByteCompileModel returns.
private func byteCompile(
    _ pattern: consuming YarrPatternModel,
    _ classes: ByteCompiledClasses,
    classDumpTexts: [[UInt8]]?
) -> JSC.Yarr.YarrCompiledWords {
    var compiler = ByteCompiler(pattern, classes)
    let error = compiler.compile()
    return byteCompiledWords(&compiler, error, classDumpTexts: classDumpTexts)
}

// byteCompile's result, out of line so that the frame the compile's recursion runs under does not hold the dumper's
// and the writer's locals.
@inline(never)
private func byteCompiledWords(
    _ compiler: inout ByteCompiler,
    _ error: UInt32,
    classDumpTexts: [[UInt8]]?
) -> JSC.Yarr.YarrCompiledWords {
    var result = JSC.Yarr.YarrCompiledWords()
    result.push_back(error)
    if error != YarrErrorCode.noError {
        result.push_back(0)
        return result
    }

    if let classDumpTexts {
        var dumper = ByteTermDumper(
            eitherUnicode: compiler.pattern.eitherUnicode,
            classDumpTexts: classDumpTexts,
            allParenthesesInfo: compiler.allParenthesesInfo
        )
        dumper.dumpDisjunction(compiler.body)
        result.append(countedBytes: dumper.out)
    } else {
        result.push_back(0)
    }

    writeBytecode(compiler.pattern, compiler.classes, compiler.body, compiler.allParenthesesInfo, into: &result)
    compiler.returnTermStorage()
    return result
}

/// Compiles a pattern model to bytecode.
///
/// `pattern` is a model the pattern constructor built (a YarrPattern's, YarrKeptPattern.swift). Returns an
/// ErrorCode, the dump's byte count and bytes (four to a word; none unless `dump`), then the bytecode.
func yarrByteCompileModel(_ pattern: consuming YarrPatternModel, dump: Bool) -> JSC.Yarr.YarrCompiledWords {
    let classes = ByteCompiledClasses(
        pattern,
        newline: .shared(.newline),
        wordchar: .shared(.wordchar),
        wordUnicodeIgnoreCase: .shared(.wordUnicodeIgnoreCaseChar)
    )
    let classDumpTexts = dump ? byteCompiledClassDumpTexts(pattern, classes) : nil
    return byteCompile(pattern, classes, classDumpTexts: classDumpTexts)
}

// The dump texts of the bytecode's classes, in its order, out of line so that the frame the compile's recursion runs
// under does not hold the dump's locals.
@inline(never)
private func byteCompiledClassDumpTexts(_ pattern: borrowing YarrPatternModel, _ classes: ByteCompiledClasses) -> [[UInt8]] {
    classes.references.map { pattern.dumpText(characterClass: $0) }
}
