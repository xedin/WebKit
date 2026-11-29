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

// MARK: - Flags, error codes and shared constants

// The values of the C++ enums and constants (YarrFlags.h, YarrErrorCode.h, YarrPattern.h, Yarr.h) that the parser, the
// pattern constructor, the bytecode compiler, the interpreter and the JIT read. static_asserts in YarrInterpreter.cpp
// and YarrSyntaxChecker.cpp pin them.

let yarrOffsetNoMatch: UInt32 = .max
let yarrQuantifyInfinite: UInt32 = .max

enum YarrFlag {
    fileprivate static let hasIndices: UInt32 = 1 << 0
    static let global: UInt32 = 1 << 1
    static let ignoreCase: UInt32 = 1 << 2
    static let multiline: UInt32 = 1 << 3
    static let dotAll: UInt32 = 1 << 4
    static let unicode: UInt32 = 1 << 5
    static let unicodeSets: UInt32 = 1 << 6
    static let sticky: UInt32 = 1 << 7
}

enum YarrErrorCode {
    static let noError: UInt32 = 0
    static let patternTooLarge: UInt32 = 1
    static let quantifierOutOfOrder: UInt32 = 2
    static let quantifierWithoutAtom: UInt32 = 3
    static let quantifierTooLarge: UInt32 = 4
    static let quantifierIncomplete: UInt32 = 5
    static let cantQuantifyAtom: UInt32 = 6
    static let missingParentheses: UInt32 = 7
    static let bracketUnmatched: UInt32 = 8
    static let parenthesesUnmatched: UInt32 = 9
    static let parenthesesTypeInvalid: UInt32 = 10
    static let invalidGroupName: UInt32 = 11
    static let duplicateGroupName: UInt32 = 12
    static let characterClassUnmatched: UInt32 = 13
    static let characterClassRangeOutOfOrder: UInt32 = 14
    static let characterClassRangeInvalid: UInt32 = 15
    static let classStringDisjunctionUnmatched: UInt32 = 16
    static let escapeUnterminated: UInt32 = 17
    static let invalidUnicodeEscape: UInt32 = 18
    static let invalidUnicodeCodePointEscape: UInt32 = 19
    static let invalidBackreference: UInt32 = 20
    static let invalidNamedBackReference: UInt32 = 21
    static let invalidIdentityEscape: UInt32 = 22
    static let invalidOctalEscape: UInt32 = 23
    static let invalidControlLetterEscape: UInt32 = 24
    static let invalidUnicodePropertyExpression: UInt32 = 25
    static let offsetTooLarge: UInt32 = 26
    private static let invalidRegularExpressionFlags: UInt32 = 27
    static let invalidClassSetOperation: UInt32 = 28
    static let negatedClassSetMayContainStrings: UInt32 = 29
    static let invalidClassSetCharacter: UInt32 = 30
    static let invalidRegularExpressionModifier: UInt32 = 31
    static let tooManyCaptures: UInt32 = 32
    static let frameTooLarge: UInt32 = 33
    static let tooManyDisjunctions: UInt32 = 34
}

enum QuantifierType: UInt8 {
    case fixedCount = 0
    case greedy = 1
    case nonGreedy = 2
}

// MatchDirection (Yarr.h's Forward and Backward): the raw values are the bytecode's and the interpreter indexes capture
// pairs by them. Pinned to the C++ constants in YarrSyntaxChecker.cpp.
enum YarrMatchDirection: UInt8 {
    case forward = 0
    case backward = 1
}

enum CompileMode: UInt8 {
    case legacy = 0
    case unicode = 1
    case unicodeSets = 2

    init(flags: UInt32) {
        if flags & YarrFlag.unicode != 0 {
            self = .unicode
        } else if flags & YarrFlag.unicodeSets != 0 {
            self = .unicodeSets
        } else {
            self = .legacy
        }
    }

    var eitherUnicode: Bool { self != .legacy }
}

// The frame slots of each term's backtracking state (Yarr.h).
enum YarrStackSpaceForBackTrackInfo {
    static let patternCharacter: UInt32 = 2
    static let characterClass: UInt32 = 2
    static let backReference: UInt32 = 3
    static let alternative: UInt32 = 1
    static let parentheticalAssertion: UInt32 = 1
    static let parenthesesOnce: UInt32 = 2
    static let parenthesesTerminal: UInt32 = 2
    static let parentheses: UInt32 = 4
    static let dotStarEnclosure: UInt32 = 1
}

// MARK: - Terms, alternatives and disjunctions

enum SpecificPattern: UInt8 {
    case none
    case atom
    case leadingSpacesStar
    case leadingSpacesPlus
    case trailingSpacesStar
    case trailingSpacesPlus
    case newlines
    case optionalCRThenLF
}

extension SpecificPattern {
    /// The enumerator's name as WTF's `printInternal` writes it, which the pattern dump uses.
    var dumpName: String {
        switch self {
        case .none: "None"
        case .atom: "Atom"
        case .leadingSpacesStar: "LeadingSpacesStar"
        case .leadingSpacesPlus: "LeadingSpacesPlus"
        case .trailingSpacesStar: "TrailingSpacesStar"
        case .trailingSpacesPlus: "TrailingSpacesPlus"
        case .newlines: "Newlines"
        case .optionalCRThenLF: "OptionalCRThenLF"
        }
    }
}

enum ExecutionMode: UInt8 {
    case matchOnly
    case includeSubpatterns
    case inlineTest
}

// Where an alternative is: its disjunction's index in the pattern, and its index in that disjunction.
struct PatternAlternativeIndex: Equatable {
    var disjunction: Int
    var alternative: Int
}

struct PatternTerm {
    enum Kind: UInt8 {
        case assertionBOL
        case assertionEOL
        case assertionBOI
        case assertionEOI
        case assertionWordBoundary
        case patternCharacter
        case characterClass
        case numberedBackReference
        case namedBackReference
        case numberedForwardReference
        case namedForwardReference
        case parenthesesSubpattern
        case parentheticalAssertion
        case dotStarEnclosure

        var isParentheses: Bool { self == .parenthesesSubpattern || self == .parentheticalAssertion }
    }

    struct Parentheses {
        // The index of the parentheses' disjunction in the pattern.
        var disjunction = 0
        var subpatternId: UInt32 = 0
        var lastSubpatternId: UInt32 = 0
        var isCopy = false
        var isTerminal = false
        var isStringList = false
        var isEOLStringList = false
    }

    var type: Kind
    var currentFlags: UInt32
    var capture = false
    var invert = false
    var withOptionalLineTerminator = false
    var matchDirection = YarrMatchDirection.forward
    var quantityType = QuantifierType.fixedCount
    var quantityMinCount: UInt32 = 1
    var quantityMaxCount: UInt32 = 1
    var patternCharacter: UInt32 = 0
    var characterClass = CharacterClassReference.shared(.anyCharacter)
    var backReferenceSubpatternId: UInt32 = 0
    var parentheses = Parentheses()
    var bolAnchor = false
    var eolAnchor = false
    var inputPosition: UInt32 = 0
    var frameLocation: UInt32 = 0
    // Set by YarrPattern's auto-possessification pass for a Greedy single-character
    // (PatternCharacter / CharacterClass) term whose following mandatory term can never
    // match a character this term matches. Backtracking into such a term is always futile,
    // so the JIT generates a possessive (no-give-back) backtrack instead of the retry loop.
    var possessive = false

    init(type: Kind, flags: UInt32, invert: Bool = false, matchDirection: YarrMatchDirection = .forward) {
        self.type = type
        self.currentFlags = flags
        self.invert = invert
        self.matchDirection = matchDirection
    }

    init(character: UInt32, flags: UInt32, matchDirection: YarrMatchDirection = .forward) {
        self.init(type: .patternCharacter, flags: flags, matchDirection: matchDirection)
        patternCharacter = character
    }

    init(characterClass: CharacterClassReference, invert: Bool, flags: UInt32, matchDirection: YarrMatchDirection = .forward) {
        self.init(type: .characterClass, flags: flags, invert: invert, matchDirection: matchDirection)
        self.characterClass = characterClass
    }

    init(
        parentheses type: Kind,
        subpatternId: UInt32,
        disjunction: Int,
        flags: UInt32,
        capture: Bool = false,
        invert: Bool = false,
        matchDirection: YarrMatchDirection = .forward
    ) {
        self.init(type: type, flags: flags, invert: invert, matchDirection: matchDirection)
        self.capture = capture
        parentheses.disjunction = disjunction
        parentheses.subpatternId = subpatternId
    }

    init(backReference subpatternId: UInt32, flags: UInt32) {
        self.init(type: .numberedBackReference, flags: flags)
        backReferenceSubpatternId = subpatternId
    }

    init(dotStarEnclosureWithBOL bolAnchor: Bool, eol eolAnchor: Bool, flags: UInt32) {
        self.init(type: .dotStarEnclosure, flags: flags)
        self.bolAnchor = bolAnchor
        self.eolAnchor = eolAnchor
    }

    static func namedBackReference(_ subpatternId: UInt32, flags: UInt32) -> PatternTerm {
        var term = PatternTerm(backReference: subpatternId, flags: flags)
        term.type = .namedBackReference
        return term
    }

    static func eoi(withOptionalLineTerminator: Bool, flags: UInt32) -> PatternTerm {
        var term = PatternTerm(type: .assertionEOI, flags: flags)
        term.withOptionalLineTerminator = withOptionalLineTerminator
        return term
    }

    var ignoreCase: Bool { currentFlags & YarrFlag.ignoreCase != 0 }
    var multiline: Bool { currentFlags & YarrFlag.multiline != 0 }
    var dotAll: Bool { currentFlags & YarrFlag.dotAll != 0 }

    var containsAnyCaptures: Bool {
        parentheses.lastSubpatternId != 0 && parentheses.lastSubpatternId >= parentheses.subpatternId
    }

    mutating func quantify(_ count: UInt32, _ type: QuantifierType) {
        quantityMinCount = 0
        quantityMaxCount = count
        quantityType = type
    }

    mutating func quantify(_ minCount: UInt32, _ maxCount: UInt32, _ type: QuantifierType) {
        // Currently only Parentheses can specify a non-zero min with a different max.
        assert(self.type == .parenthesesSubpattern || minCount == 0 || minCount == maxCount)
        assert(minCount <= maxCount)
        quantityMinCount = minCount
        quantityMaxCount = maxCount
        quantityType = type
    }
}

struct PatternAlternative {
    // Its terms: the pattern's term column from firstTerm, termCount of them.
    var firstTerm = 0
    var termCount = 0
    // The disjunction the parser added this alternative to.
    var parent: Int
    var minimumSize: UInt32 = 0
    var firstSubpatternId: UInt32
    var lastSubpatternId: UInt32 = 0
    var direction: YarrMatchDirection
    var onceThrough = false
    var hasFixedSize = false
    var startsWithBOL = false
    var containsBOL = false
    var isLastAlternative = false

    init(parent: Int, firstSubpatternId: UInt32, direction: YarrMatchDirection = .forward) {
        self.parent = parent
        self.firstSubpatternId = firstSubpatternId
        self.direction = direction
    }

    var needToCleanupCaptures: Bool { lastSubpatternId != 0 }

    var firstCleanupSubpatternId: UInt32 {
        // We want to clear subpatterns, which start at 1.
        let firstSubpatternIdToClear = max(firstSubpatternId, 1)
        assert(firstSubpatternIdToClear <= lastSubpatternId)
        return firstSubpatternIdToClear
    }
}

struct PatternDisjunction {
    // Its alternatives: the pattern's alternative column from firstAlternative, alternativeCount of them.
    var firstAlternative = 0
    var alternativeCount = 0
    // The alternative whose parentheses term holds this disjunction; nil for the body.
    var parent: PatternAlternativeIndex?
    var minimumSize: UInt32 = 0
    var callFrameSize: UInt32 = 0
    var hasFixedSize = false
}

// MARK: - The pattern

// What only some patterns fill (YarrPatternModel.rareData). Its one owner is the model, which is not copyable.
final class YarrPatternRareData {
    // A group's name, by subpattern ID; empty where the group has none.
    var captureGroupNames: [YarrGroupName?] = []
    // The contents of the RHS Vector of m_namedGroupToParenIndices depends on whether the String is a
    // duplicate named group or not.
    // For a named group that is only used once in the pattern, the vector size is one and the only entry
    // is the subpatterenId for a non-duplicate named group.
    // For a duplicate named group, the size will be greater than 2. The first vector entry it is the
    // duplicateNamedGroupId. Subsequent vector entries are the subpatternId's for that duplicateNamedGroupId.
    var namedGroupToParenIndices: [YarrGroupName: [UInt32]] = [:]
    // Unicode property classes made for this pattern, by property ID, case and inversion.
    var unicodePropertiesCached: [UInt32: Int] = [:]
    // A subpattern's duplicate named group ID, by subpattern ID; empty unless the pattern has duplicate named groups.
    var duplicateNamedGroupForSubpatternId: [UInt32] = []
}

private enum YarrPatternRareDataSlot {
    case none
    case some(YarrPatternRareData)
}

// The pattern the constructor builds from a regular expression, which the JIT and the bytecode compiler read. Its
// disjunctions are in one column, the body first, and a parentheses term names its disjunction by index; the
// alternatives and the terms are in two more columns, each disjunction's and each alternative's a contiguous range.
struct YarrPatternModel: ~Copyable {
    static let endAnchoredFixedSizeNotSet: UInt32 = .max

    var executionMode = ExecutionMode.includeSubpatterns
    var flags: UInt32
    var containsBackreferences = false
    var containsBOL = false
    var containsLookbehinds = false
    var containsUnsignedLengthPattern = false
    var containsModifiers = false
    var hasCopiedParenSubexpressions = false
    var hasNamedCaptureGroups = false
    var saveInitialStartValue = false
    // Whether a MatchOnly compile builds this same model from an IncludeSubpatterns one:
    // yarrCompilePattern sets it, and only a kept creation model reads it (YarrKeptPattern.swift).
    var modeInvariant = false
    var specificPattern = SpecificPattern.none
    var endAnchoredFixedSize = endAnchoredFixedSizeNotSet
    var numSubpatterns: UInt32 = 0
    var initialStartValueFrameLocation: UInt32 = 0
    var numDuplicateNamedCaptureGroups: UInt32 = 0
    // Maximum interior frame size (m_callFrameSize - (base+4)) of any repeating
    // ParenthesesSubpattern term.
    var maxParenContextFrameSize: UInt32 = 0
    var disjunctions = UniqueArray<PatternDisjunction>()
    var alternativeColumn = UniqueArray<PatternAlternative>()
    var termColumn = UniqueArray<PatternTerm>()
    var characterClasses = UniqueArray<CharacterClass>()
    var characterClassPool = CharacterClassPool()
    // The named groups' tables and the Unicode property classes' cache, made at the pattern's first named group or
    // property class; most patterns have neither. They are held by an enum of the model's own rather than an Optional,
    // and the atom is a UniqueArray: destroying an Optional, Dictionary or Array, even an empty one, looks up generic
    // metadata (swift_getGenericMetadata, about 0.12 us per compile in profiles), which this avoids.
    private var rareDataSlot = YarrPatternRareDataSlot.none
    var atom = UniqueArray<UInt16>()

    static let body = 0

    init(flags: UInt32, executionMode: ExecutionMode) {
        self.flags = flags
        self.executionMode = executionMode
    }

    mutating func resetForReparsing() {
        numSubpatterns = 0
        initialStartValueFrameLocation = 0
        numDuplicateNamedCaptureGroups = 0
        maxParenContextFrameSize = 0
        containsBackreferences = false
        containsBOL = false
        containsLookbehinds = false
        containsUnsignedLengthPattern = false
        hasCopiedParenSubexpressions = false
        hasNamedCaptureGroups = false
        saveInitialStartValue = false
        rareDataSlot = .none
        removeAllColumns()
        characterClasses.removeAll()
        characterClassPool.removeAll()
    }

    // The pattern's rare data, made on first use.
    mutating func ensureRareData() -> YarrPatternRareData {
        if case .some(let rareData) = rareDataSlot {
            return rareData
        }
        let newRareData = YarrPatternRareData()
        rareDataSlot = .some(newRareData)
        return newRareData
    }

    var rareData: YarrPatternRareData? {
        if case .some(let rareData) = rareDataSlot {
            return rareData
        }
        return nil
    }

    var captureGroupNames: [YarrGroupName?] { rareData?.captureGroupNames ?? [] }
    var namedGroupToParenIndices: [YarrGroupName: [UInt32]] { rareData?.namedGroupToParenIndices ?? [:] }
    var duplicateNamedGroupForSubpatternId: [UInt32] { rareData?.duplicateNamedGroupForSubpatternId ?? [] }

    var global: Bool { flags & YarrFlag.global != 0 }
    var ignoreCase: Bool { flags & YarrFlag.ignoreCase != 0 }
    var multiline: Bool { flags & YarrFlag.multiline != 0 }
    private var hasIndices: Bool { flags & YarrFlag.hasIndices != 0 }
    var sticky: Bool { flags & YarrFlag.sticky != 0 }
    var unicode: Bool { flags & YarrFlag.unicode != 0 }
    var unicodeSets: Bool { flags & YarrFlag.unicodeSets != 0 }
    var eitherUnicode: Bool { unicode || unicodeSets }
    var dotAll: Bool { flags & YarrFlag.dotAll != 0 }
    var compileMode: CompileMode { CompileMode(flags: flags) }
    var hasDuplicateNamedCaptureGroups: Bool { numDuplicateNamedCaptureGroups != 0 }
    var hasEndAnchoredFixedSize: Bool { endAnchoredFixedSize != Self.endAnchoredFixedSizeNotSet }
    var offsetVectorBaseForNamedCaptures: UInt32 { (numSubpatterns + 1) * 2 }
    var offsetsSize: UInt32 { offsetVectorBaseForNamedCaptures + numDuplicateNamedCaptureGroups }

    func offsetForDuplicateNamedGroupId(_ duplicateNamedGroupId: UInt32) -> UInt32 {
        assert(duplicateNamedGroupId != 0)
        return offsetVectorBaseForNamedCaptures + duplicateNamedGroupId - 1
    }

    subscript(characterClass reference: CharacterClassReference) -> CharacterClass {
        // `@inline(__always)`, for speed in optimized builds: with `@inline(always)` the optimizer does not inline the
        // shared classes' characterClass into the JIT's class lookups, and with no attribute it does not inline this
        // getter; regular expression compilation is slower either way.
        @inline(__always)
        get {
            switch reference {
            case .shared(let shared): shared.characterClass
            case .user(let index): characterClasses[index]
            }
        }
    }

    // The class's lists, from the shared classes' pool or the pattern's.
    // A getter, not a `_read`: a `_read` that is not inlined is a coroutine whose frame is allocated on each call.
    // Not forced inline, for the JIT and the byte compiler, which read a view of many classes.
    subscript(classView characterClass: CharacterClass) -> CharacterClassView {
        @_lifetime(borrow self)
        get { inlinedClassView(characterClass) }
    }

    // The same view, inlined, so that the optimizer drops the lists a caller does not read: the pattern constructor's
    // class building reads one or two of them.
    @_lifetime(borrow self)
    @inline(always)
    func inlinedClassView(_ characterClass: CharacterClass) -> CharacterClassView {
        if let sharedClass = characterClass.sharedClass {
            return sharedClass.view
        }
        return CharacterClassView(characterClass, in: characterClassPool)
    }

    subscript(classView reference: CharacterClassReference) -> CharacterClassView {
        @_lifetime(borrow self)
        get { self[classView: self[characterClass: reference]] }
    }

    // The model's reads by index. A disjunction's alternatives, and an alternative's terms, are contiguous
    // ranges of the alternative and term columns; readers address them by (disjunction, alternative) and term index.
    // The descriptors and terms are small trivial structs, so these copy in and out (get/set) rather than yield.
    subscript(alternative index: PatternAlternativeIndex) -> PatternAlternative {
        get { alternativeColumn[alternativeColumnIndex(index)] }
        // `@inline(__always)`, which the optimizer inlines and -Onone does not (rdar://164677765): the pattern
        // constructor's recursive setupAlternativeOffsets sets it, and its Debug frame would grow with each inlined copy.
        @inline(__always)
        set { alternativeColumn[alternativeColumnIndex(index)] = newValue }
    }

    subscript(disjunction index: Int) -> PatternDisjunction {
        get { disjunctions[index] }
        set { disjunctions[index] = newValue }
    }

    subscript(term index: PatternAlternativeIndex, i: Int) -> PatternTerm {
        get { termColumn[termColumnIndex(index, i)] }
        set { termColumn[termColumnIndex(index, i)] = newValue }
    }

    var disjunctionCount: Int { disjunctions.count }

    func alternativeCount(of disjunction: Int) -> Int {
        disjunctions[disjunction].alternativeCount
    }

    func termCount(of index: PatternAlternativeIndex) -> Int {
        alternativeColumn[alternativeColumnIndex(index)].termCount
    }

    private func alternativeColumnIndex(_ index: PatternAlternativeIndex) -> Int {
        let disjunction = disjunctions[index.disjunction]
        precondition(index.alternative >= 0 && index.alternative < disjunction.alternativeCount)
        return disjunction.firstAlternative + index.alternative
    }

    @inline(always)
    private func termColumnIndex(_ index: PatternAlternativeIndex, _ i: Int) -> Int {
        let alternative = alternativeColumn[alternativeColumnIndex(index)]
        precondition(i >= 0 && i < alternative.termCount)
        return alternative.firstTerm + i
    }

    // The column slot of term `i` of `index`, for a pass that reads and writes several of one term's fields: it looks
    // the term up once (setupTermOffsets) rather than once per field.
    func termSlot(_ index: PatternAlternativeIndex, _ i: Int) -> Int {
        termColumnIndex(index, i)
    }

    // Room for `count` more terms or alternatives. A column grows by doubling: an exact reserve before each commit
    // would copy the whole column every time.
    mutating func reserveTermColumn(adding count: Int) {
        let needed = termColumn.count + count
        if needed > termColumn.capacity {
            termColumn.reserveCapacity(max(needed, 2 * termColumn.capacity))
        }
    }

    mutating func reserveAlternativeColumn(adding count: Int) {
        let needed = alternativeColumn.count + count
        if needed > alternativeColumn.capacity {
            alternativeColumn.reserveCapacity(max(needed, 2 * alternativeColumn.capacity))
        }
    }

    mutating func appendTerm(_ term: PatternTerm, to index: PatternAlternativeIndex) {
        moveTermsToEnd(of: index)
        termColumn.append(term)
        self[alternative: index].termCount += 1
    }

    // The constructor's commit of a range built elsewhere: `terms` from `start` are appended to the term column, and
    // `alternatives` become the disjunction's alternatives. A range is a few elements, so each is copied in place
    // rather than through a bulk copy.
    mutating func appendTerms(_ terms: borrowing UniqueArray<PatternTerm>, from start: Int) {
        reserveTermColumn(adding: terms.count - start)
        termColumn.append(addingCount: terms.count - start) { column in
            for index in start..<terms.count {
                column.append(terms[index])
            }
        }
    }

    mutating func commitAlternatives(_ alternatives: borrowing UniqueArray<PatternAlternative>, from start: Int, to disjunction: Int) {
        let first = alternativeColumn.count
        reserveAlternativeColumn(adding: alternatives.count - start)
        alternativeColumn.append(addingCount: alternatives.count - start) { column in
            for index in start..<alternatives.count {
                column.append(alternatives[index])
            }
        }
        disjunctions[disjunction].firstAlternative = first
        disjunctions[disjunction].alternativeCount = alternatives.count - start
    }

    // Reserves the columns from the pattern's length: each term consumes at least one pattern character.
    mutating func reserveColumns(patternLength: Int) {
        termColumn.reserveCapacity(patternLength + 1)
        alternativeColumn.reserveCapacity(patternLength / 2 + 2)
        disjunctions.reserveCapacity(patternLength / 2 + 1)
    }

    // The bytes reserveColumns(patternLength:) reserves.
    static func reservedColumnsBytes(patternLength: Int) -> Int {
        (patternLength + 1) * MemoryLayout<PatternTerm>.stride
            + (patternLength / 2 + 2) * MemoryLayout<PatternAlternative>.stride
            + (patternLength / 2 + 1) * MemoryLayout<PatternDisjunction>.stride
    }

    private mutating func removeAllColumns() {
        termColumn.removeAll()
        alternativeColumn.removeAll()
        disjunctions.removeAll()
    }

    // A range grows only at its column's end: an append to a range that is not there moves the range first (its old
    // slots are left dead).
    private mutating func moveTermsToEnd(of index: PatternAlternativeIndex) {
        let alternative = self[alternative: index]
        if alternative.firstTerm + alternative.termCount == termColumn.count {
            return
        }
        let first = termColumn.count
        reserveTermColumn(adding: alternative.termCount + 1)
        for i in alternative.firstTerm..<(alternative.firstTerm + alternative.termCount) {
            termColumn.append(termColumn[i])
        }
        self[alternative: index].firstTerm = first
    }

    private mutating func moveAlternativesToEnd(of disjunction: Int) {
        let descriptor = disjunctions[disjunction]
        if descriptor.firstAlternative + descriptor.alternativeCount == alternativeColumn.count {
            return
        }
        let first = alternativeColumn.count
        reserveAlternativeColumn(adding: descriptor.alternativeCount + 1)
        for i in descriptor.firstAlternative..<(descriptor.firstAlternative + descriptor.alternativeCount) {
            alternativeColumn.append(alternativeColumn[i])
        }
        disjunctions[disjunction].firstAlternative = first
    }

    // The passes' edits of a committed alternative or disjunction.
    mutating func reverseTerms(of index: PatternAlternativeIndex) {
        let alternative = self[alternative: index]
        var low = alternative.firstTerm
        var high = alternative.firstTerm + alternative.termCount - 1
        while low < high {
            termColumn.swapAt(low, high)
            low += 1
            high -= 1
        }
    }

    // The alternative keeps its terms in `kept` (in order), then `appended` if given.
    mutating func replaceTerms(of index: PatternAlternativeIndex, keeping kept: Range<Int>, appending appended: PatternTerm?) {
        let alternative = self[alternative: index]
        precondition(kept.lowerBound >= 0 && kept.upperBound <= alternative.termCount)
        let newCount = kept.count + (appended == nil ? 0 : 1)
        if newCount > alternative.termCount {
            moveTermsToEnd(of: index)
            termColumn.append(termColumn[termColumn.count - 1])
            self[alternative: index].termCount += 1
        }
        let first = self[alternative: index].firstTerm
        for i in 0..<kept.count {
            termColumn[first + i] = termColumn[first + kept.lowerBound + i]
        }
        if let appended {
            termColumn[first + kept.count] = appended
        }
        self[alternative: index].termCount = newCount
    }

    // The alternative's terms become a copy of `source`'s.
    mutating func copyTerms(of source: PatternAlternativeIndex, into index: PatternAlternativeIndex) {
        let from = self[alternative: source]
        let first = termColumn.count
        reserveTermColumn(adding: from.termCount)
        for i in from.firstTerm..<(from.firstTerm + from.termCount) {
            termColumn.append(termColumn[i])
        }
        self[alternative: index].firstTerm = first
        self[alternative: index].termCount = from.termCount
    }

    mutating func removeAlternatives(of disjunction: Int, from start: Int) {
        precondition(start >= 0 && start <= disjunctions[disjunction].alternativeCount)
        disjunctions[disjunction].alternativeCount = start
    }

    // `source`'s alternatives are appended to `disjunction`'s, and `source` is left with none.
    mutating func moveAlternatives(of source: Int, appendingTo disjunction: Int) {
        let from = disjunctions[source]
        moveAlternativesToEnd(of: disjunction)
        reserveAlternativeColumn(adding: from.alternativeCount)
        for i in from.firstAlternative..<(from.firstAlternative + from.alternativeCount) {
            alternativeColumn.append(alternativeColumn[i])
        }
        disjunctions[disjunction].alternativeCount += from.alternativeCount
        disjunctions[source].alternativeCount = 0
    }

    // The JIT's reorder of an EOL string list's alternatives, longest first, in place in the alternative column. The
    // sort is std::ranges::sort, which is not stable: the order it leaves alternatives of equal size in is part of the
    // generated code.
    mutating func sortAlternativesLongestFirst(of disjunction: Int) {
        let descriptor = disjunctions[disjunction]
        let range = descriptor.firstAlternative..<(descriptor.firstAlternative + descriptor.alternativeCount)
        var alternatives: [PatternAlternative] = []
        alternatives.reserveCapacity(range.count)
        for index in range {
            alternatives.append(alternativeColumn[index])
        }
        let minimumSizes = alternatives.map(\.minimumSize)
        var order = [UInt32](repeating: 0, count: range.count)
        var orderSpan = order.mutableSpan
        JSC.Yarr.yarrSortAlternativesLongestFirst(minimumSizes.span, &orderSpan)
        for (position, index) in order.enumerated() {
            alternativeColumn[range.lowerBound + position] = alternatives[Int(index)]
        }
    }
}
