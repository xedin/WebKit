// Copyright (C) 2009-2020 Apple Inc. All rights reserved.
// Copyright (C) 2020 Alexey Shvayka <shvaikalesh@gmail.com>.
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
// THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
// AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
// THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
// BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
// CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
// SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
// INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
// CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
// ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
// THE POSSIBILITY OF SUCH DAMAGE.

internal import JSCSwiftBoundary

// MARK: - Types the parser shares with its delegates

enum CreateDisjunctionPurpose: UInt8 {
    case notForNextAlternative
    case forNextAlternative
}

enum CharacterClassSetOp: UInt8 {
    case `default`
    case union
    case intersection
    case subtraction
}

// The built-in classes, then one ID for each Unicode property from baseUnicodeProperty on (Yarr.h).
struct BuiltInCharacterClassID: Hashable {
    let rawValue: UInt32

    static let digit = BuiltInCharacterClassID(rawValue: 0)
    static let space = BuiltInCharacterClassID(rawValue: 1)
    static let word = BuiltInCharacterClassID(rawValue: 2)
    static let dot = BuiltInCharacterClassID(rawValue: 3)
    static let baseUnicodeProperty = BuiltInCharacterClassID(rawValue: 4)
}

// A group name's UTF-16 code units, which compare code unit by code unit as WTF::String does.
typealias YarrGroupName = [UInt16]

protocol YarrParserDelegate: ~Copyable {
    mutating func assertionBOL()
    mutating func assertionEOL()
    mutating func assertionBOI()
    mutating func assertionEOI(withOptionalLineTerminator: Bool)
    mutating func assertionWordBoundary(invert: Bool)
    mutating func atomPatternCharacter(_ character: UInt32, hyphenIsRange: Bool)
    mutating func atomBuiltInCharacterClass(_ classID: BuiltInCharacterClassID, invert: Bool)
    mutating func atomCharacterClassBegin(invert: Bool)
    mutating func atomCharacterClassAtom(_ character: UInt32)
    mutating func atomCharacterClassRange(_ begin: UInt32, _ end: UInt32)
    mutating func atomCharacterClassBuiltIn(_ classID: BuiltInCharacterClassID, invert: Bool)
    mutating func atomClassStringDisjunction(_ disjunctionStrings: [[UInt32]])
    mutating func atomCharacterClassSetOp(_ setOp: CharacterClassSetOp)
    mutating func atomCharacterClassPushNested(invert: Bool)
    mutating func atomCharacterClassPopNested(invert: Bool)
    mutating func atomCharacterClassEnd()
    mutating func atomParenthesesSubpatternBegin(capture: Bool, groupName: YarrGroupName?)
    mutating func atomParentheticalAssertionBegin(invert: Bool, matchDirection: YarrMatchDirection)
    mutating func atomParentheticalModifierBegin(set: UInt32, unset: UInt32)
    mutating func atomParenthesesEnd()
    mutating func atomBackReference(_ subpatternId: UInt32)
    mutating func atomNamedBackReference(_ subpatternName: YarrGroupName)
    mutating func atomNamedForwardReference(_ subpatternName: YarrGroupName)
    mutating func quantifyAtom(min: UInt32, max: UInt32, greedy: Bool)
    mutating func disjunction(_ purpose: CreateDisjunctionPurpose)
    var abortedDueToError: Bool { get }
    var abortErrorCode: UInt32 { get }
    mutating func resetForReparsing()
}

// yarrParse():
//
// The parse method is passed a pattern to be parsed and a delegate upon which
// callbacks will be made to record the parsed tokens forming the regex.
// yarrParse() returns the YarrErrorCode, YarrErrorCode.noError on success.
//
// The delegate is a YarrParserDelegate.
//
// The regular expression is described by a sequence of assertion*() and atom*()
// callbacks to the delegate, describing the terms in the regular expression.
// Following an atom a quantifyAtom() call may occur to indicate that the previous
// atom should be quantified.  In the case of atoms described across multiple
// calls (parentheses and character classes) the call to quantifyAtom() will come
// after the call to the atom*End() method, never after atom*Begin().
//
// Character classes may either be described by a single call to
// atomBuiltInCharacterClass(), or by a sequence of atomCharacterClass*() calls.
// In the latter case, ...Begin() will be called, followed by a sequence of
// calls to ...Atom(), ...Range(), and ...BuiltIn(), followed by a call to ...End().
//
// Sequences of atoms and assertions are broken into alternatives via calls to
// disjunction().  Assertions, atoms, and disjunctions emitted between calls to
// atomParenthesesBegin() and atomParenthesesEnd() form the body of a subpattern.
// atomParenthesesBegin() is passed a subpatternId.  In the case of a regular
// capturing subpattern, this will be the subpatternId associated with these
// parentheses, and will also by definition be the lowest subpatternId of these
// parentheses and of any nested paretheses.  The atomParenthesesEnd() method
// is passed the subpatternId of the last capturing subexpression nested within
// these paretheses.  In the case of a capturing subpattern with no nested
// capturing subpatterns, the same subpatternId will be passed to the begin and
// end functions.  In the case of non-capturing subpatterns the subpatternId
// passed to the begin method is also the first possible subpatternId that might
// be nested within these paretheses.  If a set of non-capturing parentheses does
// not contain any capturing subpatterns, then the subpatternId passed to begin
// will be greater than the subpatternId passed to end.
func yarrParse<Delegate: YarrParserDelegate & ~Copyable, CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ delegate: inout Delegate,
    _ pattern: Span<CodeUnit>,
    compileMode: CompileMode,
    backReferenceLimit: UInt32 = yarrQuantifyInfinite,
    isNamedForwardReferenceAllowed: Bool = true,
    allowRegExpBufferBoundaries: Bool = false
) -> UInt32 {
    var parser = YarrParser<Delegate, CodeUnit>(
        pattern,
        compileMode: compileMode,
        backReferenceLimit: backReferenceLimit,
        isNamedForwardReferenceAllowed: isNamedForwardReferenceAllowed,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
    )
    return parser.parse(&delegate)
}

// MARK: - Characters

private let errorCodePoint: UInt32 = 0xFFFF_FFFF
// UCHAR_MAX_VALUE (ICU).
private let maxCodePoint: UInt32 = 0x10_FFFF

@inline(always)
private func ascii(_ c: Unicode.Scalar) -> UInt32 { c.value }
@inline(always)
private func isASCIIDigit(_ c: UInt32) -> Bool { c >= ascii("0") && c <= ascii("9") }
@inline(always)
private func isASCIIOctalDigit(_ c: UInt32) -> Bool { c >= ascii("0") && c <= ascii("7") }
@inline(always)
private func isASCIIHexDigit(_ c: UInt32) -> Bool {
    isASCIIDigit(c) || ((c | 0x20) >= ascii("a") && (c | 0x20) <= ascii("f"))
}
@inline(always)
private func isASCIIAlphanumeric(_ c: UInt32) -> Bool { isASCIIAlpha(c) || isASCIIDigit(c) }
// Cannot wrap: every caller has checked isASCIIHexDigit.
@inline(always)
private func toASCIIHexValue(_ c: UInt32) -> UInt32 {
    c < ascii("A") ? c &- ascii("0") : (c &- ascii("A") &+ 10) & 0xF
}

private func appendUTF16(_ c: UInt32, to name: inout YarrGroupName) {
    if isBMP(c) {
        name.append(UInt16(truncatingIfNeeded: c))
        return
    }
    name.append(leadSurrogate(c))
    name.append(trailSurrogate(c))
}

// U_GET_GC_MASK and the U_GC_*_MASK values (ICU's uchar.h): one bit for each general category.
private enum GeneralCategoryMask {
    static let letter: UInt32 = 0x3E
    static let nonSpacingMark: UInt32 = 1 << 6
    static let spacingMark: UInt32 = 1 << 8
    static let decimalNumber: UInt32 = 1 << 9
    static let connectorPunctuation: UInt32 = 1 << 22
}

private func generalCategoryMask(_ c: UInt32) -> UInt32 {
    1 << UInt32(truncatingIfNeeded: JSC.Yarr.yarrCharType(Int32(bitPattern: c)))
}

private func isIdentifierStart(_ ch: UInt32) -> Bool {
    (isASCII(ch) && (isASCIIAlpha(ch) || ch == ascii("_") || ch == ascii("$")))
        || (generalCategoryMask(ch) & GeneralCategoryMask.letter) != 0
}

private func isIdentifierPart(_ ch: UInt32) -> Bool {
    let mask =
        GeneralCategoryMask.letter | GeneralCategoryMask.nonSpacingMark | GeneralCategoryMask.spacingMark
        | GeneralCategoryMask.decimalNumber | GeneralCategoryMask.connectorPunctuation
    return (isASCII(ch) && (isASCIIAlpha(ch) || ch == ascii("_") || ch == ascii("$")))
        || (generalCategoryMask(ch) & mask) != 0
        || ch == 0x200C || ch == 0x200D
}

private func isUnicodePropertyValueExpressionChar(_ ch: UInt32) -> Bool {
    isASCIIAlphanumeric(ch) || ch == ascii("_") || ch == ascii("=")
}

private func unicodeMatchPropertyValue(_ name: [UInt8], _ value: [UInt8]) -> BuiltInCharacterClassID? {
    let match = JSC.Yarr.yarrUnicodeMatchPropertyValue(name.span, value.span)
    return match.found ? BuiltInCharacterClassID(rawValue: match.classID) : nil
}

private func unicodeMatchProperty(_ value: [UInt8], _ compileMode: CompileMode) -> BuiltInCharacterClassID? {
    let match = JSC.Yarr.yarrUnicodeMatchProperty(value.span, compileMode == .unicodeSets)
    return match.found ? BuiltInCharacterClassID(rawValue: match.classID) : nil
}

private func characterClassMayContainStrings(_ classID: BuiltInCharacterClassID) -> Bool {
    JSC.Yarr.yarrCharacterClassMayContainStrings(classID.rawValue)
}

// MARK: - The parser's own types

private enum UnicodeParseContext {
    case patternCodePoint
    case groupName
}

private enum ParseEscapeMode {
    case normal
    case characterClass
    case classSet
    case classStringDisjunction
}

private enum TokenType {
    case notAtom
    case atom
    case lookbehind
    case setDisjunction
    case setDisjunctionMayContainStrings
}

private enum ParenthesesType: UInt8 {
    case subpattern
    case assertion
    case lookbehindAssertion
}

// The types of the open parentheses, innermost last, two bits each; nesting less than 33 deep allocates nothing.
private struct ParenthesesStack {
    private var top: UInt64 = 0
    private var outer: [UInt64] = []
    private var count = 0

    var isEmpty: Bool { count == 0 }

    mutating func append(_ type: ParenthesesType) {
        let slot = count % 32
        if slot == 0 && count > 0 {
            pushOuterWord()
        }
        top |= UInt64(type.rawValue) << UInt64(2 * slot)
        // Cannot overflow: there is at most one parenthesis for each character of the pattern, at most maxPatternSize.
        count &+= 1
    }

    mutating func popLast() -> ParenthesesType? {
        if count == 0 {
            return nil
        }
        count &-= 1
        let slot = count % 32
        let shift = UInt64(2 * slot)
        let bits = (top >> shift) & 3
        top &= ~(3 << shift)
        if slot == 0 && count > 0 {
            popOuterWord()
        }
        switch bits {
        case 0: return .subpattern
        case 1: return .assertion
        default: return .lookbehindAssertion
        }
    }

    mutating func removeAll() {
        top = 0
        outer.removeAll()
        count = 0
    }

    @inline(never)
    private mutating func pushOuterWord() {
        outer.append(top)
        top = 0
    }

    @inline(never)
    private mutating func popOuterWord() {
        top = outer.removeLast()
    }
}

// What parseEscape() read, for the caller to pass to the delegate of its context. A pattern character from an escape
// is never the start of a range.
private enum Escape {
    case patternCharacter(UInt32)
    case builtInCharacterClass(BuiltInCharacterClassID, invert: Bool)
    case assertionBOI
    case assertionEOI(withOptionalLineTerminator: Bool)
    case assertionWordBoundary(invert: Bool)
    case backReference(UInt32)
    case namedBackReference(YarrGroupName)
    case namedForwardReference(YarrGroupName)
}

// The group names seen so far, and those each open alternative defines, as stacks of name ids: a name is defined in
// the current alternative when its id is on visible (visibleCount[id] > 0). Nothing is allocated before the first
// name or forward reference.
private struct NamedCaptureGroups {
    private struct Storage {
        // Every name seen in the whole expression up to this point, and its id.
        var ids: [YarrGroupName: Int32] = [:]
        // The ids the current alternative sees, as a stack; visibleStart[k] is where nesting level k + 1's own begin.
        var visible: [Int32] = []
        var visibleStart: [Int32]
        // How many times each id is on `visible`.
        var visibleCount: [Int32] = []
        // The ids of the prior alternatives of each open level, as a stack; priorStart[k] is where level k + 1's begin.
        var prior: [Int32] = []
        var priorStart: [Int32]
        // Names referenced before their group was seen.
        var forwardReferenceNames: [YarrGroupName] = []

        // Every level open so far has seen no name yet.
        init(depth: Int) {
            visibleStart = Array(repeating: 0, count: depth)
            priorStart = Array(repeating: 0, count: depth)
        }

        mutating func pushParenthesis() {
            // Cannot overflow: the stacks hold at most one id per name, and a pattern is at most maxPatternSize long.
            visibleStart.append(Int32(truncatingIfNeeded: visible.count))
            priorStart.append(Int32(truncatingIfNeeded: prior.count))
        }

        mutating func popParenthesis() {
            let priorBegin = Int(priorStart.removeLast())
            visibleStart.removeLast()
            // The current alternative's own ids stay on `visible`: they now belong to the containing alternative, as do
            // those of this level's prior alternatives.
            for id in prior[priorBegin...] {
                visible.append(id)
                visibleCount[Int(id)] += 1
            }
            prior.removeSubrange(priorBegin...)
        }

        mutating func nextAlternative() {
            let begin = visibleStart.last.map { Int($0) } ?? 0
            for id in visible[begin...] {
                visibleCount[Int(id)] -= 1
            }
            // The top level's prior alternatives are never read: no parenthesis closes over them.
            if !visibleStart.isEmpty {
                prior.append(contentsOf: visible[begin...])
            }
            visible.removeSubrange(begin...)
        }

        mutating func add(_ name: YarrGroupName) -> Bool {
            // One lookup: the default inserts the next id when the name is new.
            let nextId = Int32(truncatingIfNeeded: visibleCount.count)
            let id = Self.insertingRead(&ids[name, default: nextId])
            if id == nextId {
                visibleCount.append(0)
            }
            if visibleCount[Int(id)] != 0 {
                return false
            }
            visible.append(id)
            visibleCount[Int(id)] = 1
            return true
        }

        // Reads through inout, so that ids[name, default:] inserts the default when the name is new.
        private static func insertingRead(_ id: inout Int32) -> Int32 {
            id
        }
    }

    private var depth = 0
    private var storage: Storage?

    func contains(_ name: YarrGroupName) -> Bool {
        storage?.ids[name] != nil
    }

    var isEmpty: Bool { storage?.ids.isEmpty ?? true }

    mutating func reset() {
        depth = 0
        storage = nil
    }

    mutating func nextAlternative() {
        storage?.nextAlternative()
    }

    mutating func pushParenthesis() {
        // Cannot overflow: there is at most one parenthesis for each character of the pattern, at most maxPatternSize.
        depth &+= 1
        storage?.pushParenthesis()
    }

    mutating func popParenthesis() {
        assert(depth > 0)
        depth &-= 1
        storage?.popParenthesis()
    }

    // Returns whether the name is new in the current alternative.
    mutating func add(_ name: YarrGroupName) -> Bool {
        materializeIfNeeded()
        return storage?.add(name) ?? false
    }

    mutating func addForwardReference(_ name: YarrGroupName) {
        materializeIfNeeded()
        storage?.forwardReferenceNames.append(name)
    }

    // Whether a name referenced before its group names no group of the whole expression.
    var containsIllegalForwardReference: Bool {
        guard let storage else {
            return false
        }
        return storage.forwardReferenceNames.contains { storage.ids[$0] == nil }
    }

    private mutating func materializeIfNeeded() {
        if storage == nil {
            storage = Storage(depth: depth)
        }
    }
}

// MARK: - CharacterClassParserDelegate

// CharacterClassParserDelegate:
//
// The class CharacterClassParserDelegate is used in the parsing of character
// classes.  This class handles detection of character ranges.
// parseEscape() returns what it read, and add(_:) passes it on, so parseEscape()
// is reused for escapes in character classes.
private struct CharacterClassParserDelegate {
    private enum CharacterClassConstructionState {
        case empty
        case cachedCharacter
        case cachedCharacterHyphen
        case afterCharacterClass
        case afterCharacterClassHyphen
    }

    private let isUnicode: Bool
    private var state = CharacterClassConstructionState.empty
    private var character: UInt32 = 0

    init(compileMode: CompileMode) {
        isUnicode = compileMode == .unicode
    }

    // begin():
    //
    // Called at beginning of construction.
    func begin<Delegate: YarrParserDelegate & ~Copyable>(invert: Bool, _ delegate: inout Delegate) {
        delegate.atomCharacterClassBegin(invert: invert)
    }

    // atomPatternCharacter():
    //
    // This method is called either from parseCharacterClass() (for an unescaped
    // character in a character class), or from parseEscape(). In the former case
    // the value true will be passed for the argument 'hyphenIsRange', and in this
    // mode we will allow a hypen to be treated as indicating a range (i.e. /[a-z]/
    // is different to /[a\-z]/).
    mutating func atomPatternCharacter<Delegate: YarrParserDelegate & ~Copyable>(
        _ ch: UInt32,
        hyphenIsRange: Bool,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        switch state {
        case .afterCharacterClass:
            // Following a built-in character class we need look out for a hyphen.
            // We're looking for invalid ranges, such as /[\d-x]/ or /[\d-\d]/.
            // If we see a hyphen following a character class then unlike usual
            // we'll report it to the delegate immediately, and put ourself into
            // a poisoned state. In a unicode pattern, any following calls to add
            // another character or character class will result in syntax error.
            // A hypen following a character class is itself valid, but only at
            // the end of a regex.
            if hyphenIsRange && ch == ascii("-") {
                delegate.atomCharacterClassAtom(ascii("-"))
                state = .afterCharacterClassHyphen
                return
            }
            // Otherwise just fall through - cached character so treat this as .empty.
            fallthrough

        case .empty:
            character = ch
            state = .cachedCharacter

        case .cachedCharacter:
            if hyphenIsRange && ch == ascii("-") {
                state = .cachedCharacterHyphen
            } else {
                delegate.atomCharacterClassAtom(character)
                character = ch
            }

        case .cachedCharacterHyphen:
            if ch < character {
                errorCode = YarrErrorCode.characterClassRangeOutOfOrder
                return
            }
            delegate.atomCharacterClassRange(character, ch)
            state = .empty

        // If we hit this case, we have an invalid range like /[\d-a]/.
        // See coment in atomBuiltInCharacterClass() below.
        case .afterCharacterClassHyphen:
            if isUnicode {
                errorCode = YarrErrorCode.characterClassRangeInvalid
                return
            }
            delegate.atomCharacterClassAtom(ch)
            state = .empty
        }
    }

    // atomBuiltInCharacterClass():
    //
    // Adds a built-in character class, called by parseEscape().
    mutating func atomBuiltInCharacterClass<Delegate: YarrParserDelegate & ~Copyable>(
        _ classID: BuiltInCharacterClassID,
        invert: Bool,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        switch state {
        case .cachedCharacter:
            // Flush the currently cached character, then fall through.
            delegate.atomCharacterClassAtom(character)
            fallthrough
        case .empty, .afterCharacterClass:
            delegate.atomCharacterClassBuiltIn(classID, invert: invert)
            state = .afterCharacterClass

        // If we hit either of these cases, we have an invalid range that
        // looks something like /[a-\d]/ or /[\d-\d]/.
        // Since ES2015, this should be syntax error in a unicode pattern,
        // yet gracefully handled in a regular regex to avoid breaking the web.
        // Effectively we handle the hyphen as if it was (implicitly) escaped,
        // e.g. /[\d-a-z]/ is treated as /[\d\-a\-z]/.
        // See usages of CharacterRangeOrUnion abstract op in
        // https://tc39.es/ecma262/#sec-regular-expression-patterns-semantics
        case .cachedCharacterHyphen:
            delegate.atomCharacterClassAtom(character)
            delegate.atomCharacterClassAtom(ascii("-"))
            fallthrough
        case .afterCharacterClassHyphen:
            if isUnicode {
                errorCode = YarrErrorCode.characterClassRangeInvalid
                return
            }
            delegate.atomCharacterClassBuiltIn(classID, invert: invert)
            state = .empty
        }
    }

    // end():
    //
    // Called at end of construction.
    func end<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate) {
        if state == .cachedCharacter {
            delegate.atomCharacterClassAtom(character)
        } else if state == .cachedCharacterHyphen {
            delegate.atomCharacterClassAtom(character)
            delegate.atomCharacterClassAtom(ascii("-"))
        }
        delegate.atomCharacterClassEnd()
    }

    mutating func add<Delegate: YarrParserDelegate & ~Copyable>(
        _ escape: Escape,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        switch escape {
        case .patternCharacter(let ch):
            atomPatternCharacter(ch, hyphenIsRange: false, &delegate, &errorCode)
        case .builtInCharacterClass(let classID, let invert):
            atomBuiltInCharacterClass(classID, invert: invert, &delegate, &errorCode)
        // parseEscape() should never call these delegate methods when
        // invoked with inCharacterClass set.
        case .assertionBOI, .assertionEOI, .assertionWordBoundary, .backReference, .namedBackReference, .namedForwardReference:
            preconditionFailure()
        }
    }
}

// MARK: - ClassSetParserDelegate

// ClassSetParserDelegate:
//
// The class ClassSetParserDelegate is used in the parsing of class sets
// This class handles detection of class set ops and character ranges.
// parseEscape() returns what it read, and add(_:) passes it on, so parseEscape()
// is reused for escapes in character classes.
private struct ClassSetParserDelegate {
    private struct NestingState {
        let setOp: CharacterClassSetOp
        let mayContainStrings: Bool
        let inverted: Bool
    }

    private enum ClassSetConstructionState {
        case empty
        case cachedCharacter
        case cachedCharacterHyphen
        case afterCharacterClass
        case afterCharacterClassHyphen
        case afterSetRange
        case afterSetOperand
        case afterSetOperator
    }

    private var state = ClassSetConstructionState.empty
    private var setOp = CharacterClassSetOp.default
    private var mayContainStrings = false
    private var inverted = false
    private var processingEscape = false
    private var character: UInt32 = 0
    private var nestedParseState: [NestingState] = []

    private var unionOpActive: Bool { setOp == .default || setOp == .union }

    // begin():
    //
    // Called at beginning of construction.
    mutating func begin<Delegate: YarrParserDelegate & ~Copyable>(invert: Bool, _ delegate: inout Delegate) {
        inverted = invert
        delegate.atomCharacterClassBegin(invert: invert)
    }

    mutating func nestedClassBegin<Delegate: YarrParserDelegate & ~Copyable>(
        invert: Bool,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        flushCachedCharacterIfNeeded(&delegate, &errorCode)

        delegate.atomCharacterClassPushNested(invert: invert)
        nestedParseState.append(NestingState(setOp: setOp, mayContainStrings: mayContainStrings, inverted: inverted))
        setOp = .default
        mayContainStrings = false
        inverted = invert
    }

    // Returns whether the outermost class ended.
    mutating func nestedClassEnd<Delegate: YarrParserDelegate & ~Copyable>(
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) -> Bool {
        flushCachedCharacterIfNeeded(&delegate, &errorCode)
        processingEscape = false

        if inverted && mayContainStrings {
            errorCode = YarrErrorCode.negatedClassSetMayContainStrings
        }

        guard let lastState = nestedParseState.popLast() else {
            end(&delegate, &errorCode)
            return true
        }

        let rhsMayContainStrings = mayContainStrings

        setOp = lastState.setOp
        inverted = lastState.inverted
        mayContainStrings = lastState.mayContainStrings

        delegate.atomCharacterClassPopNested(invert: inverted)
        state = .afterSetOperand
        computeMayContainStrings(rhsMayContainStrings)
        return false
    }

    private mutating func switchFromDefaultOpToUnionOpIfNeeded<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate) {
        if setOp == .default {
            setOp = .union
            delegate.atomCharacterClassSetOp(setOp)
        }
    }

    mutating func setSubtractOp<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate, _ errorCode: inout UInt32) {
        setOperator(.subtraction, &delegate, &errorCode)
    }

    mutating func setIntersectionOp<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate, _ errorCode: inout UInt32) {
        setOperator(.intersection, &delegate, &errorCode)
    }

    private mutating func setOperator<Delegate: YarrParserDelegate & ~Copyable>(
        _ op: CharacterClassSetOp,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        if state == .empty || (setOp != .default && setOp != op) {
            errorCode = YarrErrorCode.invalidClassSetOperation
            return
        }

        flushCachedCharacterIfNeeded(&delegate, &errorCode)
        setOp = op
        delegate.atomCharacterClassSetOp(setOp)
        state = .afterSetOperator
    }

    mutating func computeMayContainStrings(_ rhsMayContainStrings: Bool) {
        switch setOp {
        case .default, .union:
            mayContainStrings = mayContainStrings || rhsMayContainStrings

        case .intersection:
            mayContainStrings = mayContainStrings && rhsMayContainStrings

        case .subtraction:
            // Result is the value of the LHS
            break
        }
    }

    private mutating func flushCachedCharacterIfNeeded<Delegate: YarrParserDelegate & ~Copyable>(
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        if state == .cachedCharacter {
            delegate.atomCharacterClassAtom(character)
            state = .empty
        } else if state == .cachedCharacterHyphen || state == .afterCharacterClassHyphen {
            errorCode = YarrErrorCode.invalidClassSetCharacter
        }
    }

    mutating func afterSetOperand<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate, _ errorCode: inout UInt32) {
        flushCachedCharacterIfNeeded(&delegate, &errorCode)
        processingEscape = false
        state = .afterSetOperand
    }

    mutating func canTakeSetOperand<Delegate: YarrParserDelegate & ~Copyable>(
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) -> Bool {
        switch state {
        case .empty, .afterSetOperator:
            return true

        case .cachedCharacter:
            if !unionOpActive {
                return false
            }

            flushCachedCharacterIfNeeded(&delegate, &errorCode)
            return true

        case .cachedCharacterHyphen, .afterCharacterClassHyphen, .afterCharacterClass, .afterSetRange, .afterSetOperand:
            return unionOpActive
        }
    }

    mutating func setProcessingEscape() {
        processingEscape = true
    }

    private mutating func cacheCharacter(_ ch: UInt32) {
        character = ch
        state = .cachedCharacter
    }

    // atomPatternCharacter():
    //
    // This method is called either from parseCharacterClass() (for an unescaped
    // character in a character class), or from parseEscape(). In the former case
    // the value true will be passed for the argument 'hyphenIsRange', and in this
    // mode we will allow a hypen to be treated as indicating a range (i.e. /[a-z]/
    // is different to /[a\-z]/).
    mutating func atomPatternCharacter<Delegate: YarrParserDelegate & ~Copyable>(
        _ ch: UInt32,
        hyphenIsRange: Bool,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        let unionOpActive = self.unionOpActive
        let processingEscape = exchange(&self.processingEscape, with: false)

        switch state {
        case .afterCharacterClass:
            // Following a built-in character class we need look out for a hyphen.
            // We're looking for invalid ranges, such as /[\d-x]/ or /[\d-\d]/.
            // If we see a hyphen following a character class then unlike usual
            // we'll report it to the delegate immediately, and put ourself into
            // a poisoned state. In a unicode pattern, any following calls to add
            // another character or character class will result in syntax error.
            // A hypen following a character class is itself valid, but only at
            // the end of a regex.
            if hyphenIsRange && unionOpActive && ch == ascii("-") {
                delegate.atomCharacterClassAtom(ascii("-"))
                state = .afterCharacterClassHyphen
                return
            }
            // Otherwise just fall through - cached character so treat this as .empty.
            fallthrough

        case .afterSetRange:
            switchFromDefaultOpToUnionOpIfNeeded(&delegate)

            // Continue processing the current character.
            fallthrough

        case .empty, .afterSetOperator:
            if !processingEscape && ch == ascii("-") {
                errorCode = YarrErrorCode.invalidClassSetCharacter
                return
            }

            cacheCharacter(ch)

        case .cachedCharacter:
            if !unionOpActive {
                errorCode = YarrErrorCode.invalidClassSetOperation
                return
            }

            if ch == ascii("-") {
                state = .cachedCharacterHyphen
            } else {
                delegate.atomCharacterClassAtom(character)
                switchFromDefaultOpToUnionOpIfNeeded(&delegate)
                cacheCharacter(ch)
            }

        case .cachedCharacterHyphen:
            if ch < character {
                errorCode = YarrErrorCode.characterClassRangeOutOfOrder
                return
            }

            delegate.atomCharacterClassRange(character, ch)
            switchFromDefaultOpToUnionOpIfNeeded(&delegate)
            state = .afterSetRange

        // If we hit this case, we have an invalid range like /[\d-a]/.
        // See coment in atomBuiltInCharacterClass() below.
        case .afterCharacterClassHyphen:
            errorCode = YarrErrorCode.characterClassRangeInvalid

        case .afterSetOperand:
            if !unionOpActive {
                errorCode = YarrErrorCode.invalidClassSetOperation
            }

            if !processingEscape && ch == ascii("-") {
                errorCode = YarrErrorCode.invalidClassSetOperation
            } else {
                switchFromDefaultOpToUnionOpIfNeeded(&delegate)
                cacheCharacter(ch)
            }
        }
    }

    // atomBuiltInCharacterClass():
    //
    // Adds a built-in character class, called by parseEscape().
    mutating func atomBuiltInCharacterClass<Delegate: YarrParserDelegate & ~Copyable>(
        _ classID: BuiltInCharacterClassID,
        invert: Bool,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        let unionOpActive = self.unionOpActive

        switch state {
        case .cachedCharacter:
            if !unionOpActive {
                errorCode = YarrErrorCode.invalidClassSetOperation
                return
            }

            // Flush the currently cached character, then fall through.
            delegate.atomCharacterClassAtom(character)

            // Yes, we really want to fall through to the AfterSetRange case to switch from Default to Union op
            // and then handle the built in class by falling through again.
            fallthrough

        case .afterSetRange:
            switchFromDefaultOpToUnionOpIfNeeded(&delegate)

            // Continue processing the current character.
            fallthrough

        case .empty, .afterCharacterClass, .afterSetOperator:
            addBuiltInCharacterClass(classID, invert: invert, &delegate)

        // If we hit either of these cases, we have an invalid range that
        // looks something like /[a-\d]/ or /[\d-\d]/.
        // Since ES2015, this should be syntax error in a unicode pattern,
        // yet gracefully handled in a regular regex to avoid breaking the web.
        // Effectively we handle the hyphen as if it was (implicitly) escaped,
        // e.g. /[\d-a-z]/ is treated as /[\d\-a\-z]/.
        // See usages of CharacterRangeOrUnion abstract op in
        // https://tc39.es/ecma262/#sec-regular-expression-patterns-semantics
        case .cachedCharacterHyphen:
            delegate.atomCharacterClassAtom(character)
            delegate.atomCharacterClassAtom(ascii("-"))
            fallthrough
        case .afterCharacterClassHyphen:
            errorCode = YarrErrorCode.characterClassRangeInvalid

        case .afterSetOperand:
            if !unionOpActive {
                errorCode = YarrErrorCode.invalidClassSetOperation
            }

            addBuiltInCharacterClass(classID, invert: invert, &delegate)
        }
    }

    private mutating func addBuiltInCharacterClass<Delegate: YarrParserDelegate & ~Copyable>(
        _ classID: BuiltInCharacterClassID,
        invert: Bool,
        _ delegate: inout Delegate
    ) {
        computeMayContainStrings(characterClassMayContainStrings(classID))

        delegate.atomCharacterClassBuiltIn(classID, invert: invert)
        state = .afterCharacterClass
    }

    // end():
    //
    // Called at end of construction.
    func end<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate, _ errorCode: inout UInt32) {
        if state == .cachedCharacter {
            delegate.atomCharacterClassAtom(character)
        } else if state == .cachedCharacterHyphen || state == .afterCharacterClassHyphen || state == .afterSetOperator {
            errorCode = YarrErrorCode.invalidClassSetCharacter
        }

        if inverted && mayContainStrings {
            errorCode = YarrErrorCode.negatedClassSetMayContainStrings
        }

        delegate.atomCharacterClassEnd()
    }

    mutating func add<Delegate: YarrParserDelegate & ~Copyable>(
        _ escape: Escape,
        _ delegate: inout Delegate,
        _ errorCode: inout UInt32
    ) {
        switch escape {
        case .patternCharacter(let ch):
            atomPatternCharacter(ch, hyphenIsRange: false, &delegate, &errorCode)
        case .builtInCharacterClass(let classID, let invert):
            atomBuiltInCharacterClass(classID, invert: invert, &delegate, &errorCode)
        // parseEscape() should never call these delegate methods when
        // invoked with inCharacterClass set.
        case .assertionBOI, .assertionEOI, .assertionWordBoundary, .backReference, .namedBackReference, .namedForwardReference:
            preconditionFailure()
        }
    }
}

// MARK: - ClassStringDisjunctionParserDelegate

// ClassStringDisjunctionParserDelegate:
//
// The class ClassStringDisjunctionParserDelegate is used in the parsing of class string disjunctions,
// e.g \q{...}.  This class builds strings from the alternatives and passes them on to
// character class delegate.
private struct ClassStringDisjunctionParserDelegate {
    private(set) var mayContainStrings = false
    private var stringInProgress: [UInt32] = []
    private var strings: [[UInt32]] = []

    mutating func atomPatternCharacter(_ ch: UInt32) {
        stringInProgress.append(ch)
        if stringInProgress.count > 1 {
            mayContainStrings = true
        }
    }

    mutating func newAlternative() {
        strings.append(stringInProgress)
        stringInProgress.removeAll()
    }

    // end():
    //
    // Called at end of construction.
    mutating func end<Delegate: YarrParserDelegate & ~Copyable>(_ delegate: inout Delegate) {
        newAlternative()
        delegate.atomClassStringDisjunction(strings)
    }

    mutating func add(_ escape: Escape) {
        switch escape {
        case .patternCharacter(let ch):
            atomPatternCharacter(ch)
        // parseEscape() should never call these delegate methods when parsing a class string disjunction.
        case .builtInCharacterClass, .assertionBOI, .assertionEOI, .assertionWordBoundary, .backReference, .namedBackReference,
            .namedForwardReference:
            preconditionFailure()
        }
    }
}

// MARK: - The parser

// Derived by empirical testing of compile time in PCRE and WREC.
private let maxPatternSize = 1024 * 1024
// Derived from V8's configuration.
private let maxCapturesCount: UInt32 = (1 << 16) / 2

// The Parser class should not be used directly - only via the yarrParse() method.
private struct YarrParser<Delegate: YarrParserDelegate & ~Copyable, CodeUnit: FixedWidthInteger & UnsignedInteger>: ~Copyable, ~Escapable {
    private let pattern: Span<CodeUnit>
    private var errorCode = YarrErrorCode.noError
    private var index = 0
    private let compileMode: CompileMode
    private var backReferenceLimit: UInt32
    private var numSubpatterns: UInt32 = 0
    private var maxSeenBackReference: UInt32 = 0
    private var numCaptures: UInt32 = 0
    private var isNamedForwardReferenceAllowed: Bool
    private let allowRegExpBufferBoundaries: Bool
    private var kIdentityEscapeSeen = false
    private var parenthesesStack = ParenthesesStack()
    private var namedCaptureGroups = NamedCaptureGroups()

    @_lifetime(copy pattern)
    init(
        _ pattern: Span<CodeUnit>,
        compileMode: CompileMode,
        backReferenceLimit: UInt32,
        isNamedForwardReferenceAllowed: Bool,
        allowRegExpBufferBoundaries: Bool
    ) {
        self.pattern = pattern
        self.compileMode = compileMode
        self.backReferenceLimit = backReferenceLimit
        self.isNamedForwardReferenceAllowed = isNamedForwardReferenceAllowed
        self.allowRegExpBufferBoundaries = allowRegExpBufferBoundaries
    }

    // parse():
    //
    // This method calls parseTokens() to parse over the input and returns error code for a result.
    mutating func parse(_ delegate: inout Delegate) -> UInt32 {
        if pattern.count > maxPatternSize {
            return YarrErrorCode.patternTooLarge
        }

        parseTokens(&delegate)

        if !hasError {
            assert(atEndOfPattern)
            handleIllegalReferences(&delegate)
            assert(atEndOfPattern)
        }

        return errorCode
    }

    private var hasError: Bool { errorCode != YarrErrorCode.noError }

    private var isLegacyCompilation: Bool { compileMode == .legacy }
    private var isUnicodeSetsCompilation: Bool { compileMode == .unicodeSets }
    private var isEitherUnicodeCompilation: Bool { compileMode.eitherUnicode }
}

// MARK: - Escapes

extension YarrParser where Delegate: ~Copyable {
    // The handling of IdentityEscapes is different depending on which unicode flag if any is active. For both Unicode
    // and UnicodeSet patterns, IdentityEscapes only include SyntaxCharacters or '/'. For UnicodeSet patterns when
    // parsing ClassSet expressions and ClassStringDisjunctions, escapes include SyntaxCharacters, '/' and
    // ClassSetReservedPunctionation, which is any of &-!#%,:;<=>@`~ For non-unicode patterns, most any character can be
    // escaped.
    private func isIdentityEscapeCharacter(_ mode: ParseEscapeMode, _ ch: UInt32) -> Bool {
        switch ch {
        case ascii("^"), ascii("$"), ascii("\\"), ascii("."), ascii("*"), ascii("+"), ascii("?"), ascii("("), ascii(")"),
            ascii("["), ascii("]"), ascii("{"), ascii("}"), ascii("|"), ascii("/"):
            return true
        case ascii("&"), ascii("-"), ascii("!"), ascii("#"), ascii("%"), ascii(","), ascii(":"), ascii(";"), ascii("<"),
            ascii("="), ascii(">"), ascii("@"), ascii("`"), ascii("~"):
            return mode == .classSet || mode == .classStringDisjunction
        default:
            return false
        }
    }

    private mutating func isIdentityEscapeAnError(_ mode: ParseEscapeMode, _ ch: UInt32) -> Bool {
        if isEitherUnicodeCompilation
            && ((isASCII(ch) && !isIdentityEscapeCharacter(mode, ch)) || ch == 0)
        {
            errorCode = YarrErrorCode.invalidIdentityEscape
            return true
        }

        return false
    }

    // parseEscape():
    //
    // Helper for parseTokens(), parseAtomEscape(), parseCharacterClassEscape(),
    // parseClassSetEscape() and parseClassStringDisjunctionEscape().
    //
    // Unlike the other parser methods, this function does not report tokens
    // directly to the delegate that yarrParse() was given, instead tokens are
    // emitted to the delegate provided as an argument.  In the case of atom
    // escapes, parseTokens() will call parseEscape() passing that delegate as
    // an argument, and as such the escape will be reported to the delegate.
    //
    // It returns the escape for the caller to pass to its own delegate; only \q{...}
    // in a class set reports to the delegate directly.
    private mutating func parseEscape(_ mode: ParseEscapeMode, _ delegate: inout Delegate) -> (token: TokenType, escape: Escape?) {
        assert(!hasError)
        assert(peek() == ascii("\\"))
        consume()

        if atEndOfPattern {
            errorCode = YarrErrorCode.escapeUnterminated
            return (.notAtom, nil)
        }

        if allowRegExpBufferBoundaries && isEitherUnicodeCompilation, let bufferBoundary = parseBufferBoundaryEscape(mode) {
            return bufferBoundary
        }

        var escape: Escape?
        switch peek() {
        // Assertions
        case ascii("b"):
            consume()
            if mode == .normal {
                return (.notAtom, .assertionWordBoundary(invert: false))
            }
            escape = .patternCharacter(0x08)
        case ascii("B"):
            consume()
            if mode == .normal {
                return (.notAtom, .assertionWordBoundary(invert: true))
            }
            if !isIdentityEscapeAnError(mode, ascii("B")) {
                escape = .patternCharacter(ascii("B"))
            }

        // CharacterClassEscape
        case ascii("d"), ascii("s"), ascii("w"), ascii("D"), ascii("S"), ascii("W"):
            let escapeChar = consume()
            if mode == .classStringDisjunction {
                escape = .patternCharacter(escapeChar)
                break
            }
            let classID: BuiltInCharacterClassID =
                switch escapeChar | 0x20 {
                case ascii("d"): .digit
                case ascii("s"): .space
                default: .word
                }
            escape = .builtInCharacterClass(classID, invert: escapeChar & 0x20 == 0)

        case ascii("0"):
            consume()

            if !peekIsDigit {
                escape = .patternCharacter(0)
                break
            }

            if isEitherUnicodeCompilation {
                errorCode = YarrErrorCode.invalidOctalEscape
                break
            }

            escape = .patternCharacter(consumeOctal(2))

        // DecimalEscape
        case ascii("1")...ascii("9"):
            escape = parseDecimalEscape(mode)

        // ControlEscape
        case ascii("f"):
            consume()
            escape = .patternCharacter(0x0C)
        case ascii("n"):
            consume()
            escape = .patternCharacter(0x0A)
        case ascii("r"):
            consume()
            escape = .patternCharacter(0x0D)
        case ascii("t"):
            consume()
            escape = .patternCharacter(0x09)
        case ascii("v"):
            consume()
            escape = .patternCharacter(0x0B)

        // ControlLetter
        case ascii("c"):
            escape = parseControlLetterEscape(mode)

        // HexEscape
        case ascii("x"):
            consume()
            let x = tryConsumeHex(2)
            if x == errorCodePoint {
                if !isIdentityEscapeAnError(mode, ascii("x")) {
                    escape = .patternCharacter(ascii("x"))
                }
            } else {
                escape = .patternCharacter(x)
            }

        // Named backreference
        case ascii("k"):
            escape = parseNamedBackReferenceEscape(mode)

        // Unicode property escapes
        case ascii("p"), ascii("P"):
            escape = parsePropertyEscape(mode)

        // Class String Disjunction
        case ascii("q"):
            let escapeChar = consume()

            if mode == .classSet {
                if !atEndOfPattern && peek() == ascii("{") {
                    let disjunctionMayContainStrings = parseClassStringDisjunction(&delegate)

                    return (disjunctionMayContainStrings ? .setDisjunctionMayContainStrings : .setDisjunction, nil)
                }

                errorCode = YarrErrorCode.invalidUnicodePropertyExpression
            }

            if !isIdentityEscapeAnError(mode, escapeChar) {
                escape = .patternCharacter(escapeChar)
            }

        // UnicodeEscape
        case ascii("u"):
            let codePoint = tryConsumeUnicodeEscape(.patternCodePoint)
            if hasError {
                break
            }

            escape = .patternCharacter(codePoint == errorCodePoint ? ascii("u") : codePoint)

        // IdentityEscape
        default:
            let ch = peek()

            if ch == ascii("-") && isEitherUnicodeCompilation && mode != .normal {
                // \- is allowed for ClassEscape with unicode flag.
                escape = .patternCharacter(consume())
                break
            }

            if !isIdentityEscapeAnError(mode, ch) {
                escape = .patternCharacter(consume())
            }
        }

        return (.atom, escape)
    }

    private mutating func parseBufferBoundaryEscape(_ mode: ParseEscapeMode) -> (token: TokenType, escape: Escape?)? {
        switch peek() {
        case ascii("A"):
            consume()
            if mode != .normal {
                errorCode = YarrErrorCode.invalidIdentityEscape
                return (.atom, nil)
            }
            return (.notAtom, .assertionBOI)
        case ascii("z"), ascii("Z"):
            let escapeChar = consume()
            if mode != .normal {
                errorCode = YarrErrorCode.invalidIdentityEscape
                return (.atom, nil)
            }
            return (.notAtom, .assertionEOI(withOptionalLineTerminator: escapeChar == ascii("Z")))
        default:
            return nil
        }
    }

    private mutating func parseDecimalEscape(_ mode: ParseEscapeMode) -> Escape? {
        // For non-Unicode patterns, invalid backreferences are parsed as octal or decimal escapes.
        // First, try to parse this as backreference.
        if mode == .normal {
            let state = index

            let backReference = consumeNumber()
            if backReference <= backReferenceLimit {
                maxSeenBackReference = max(maxSeenBackReference, backReference)
                return .backReference(backReference)
            }

            index = state
            if isEitherUnicodeCompilation {
                errorCode = YarrErrorCode.invalidBackreference
                return nil
            }
        }

        if isEitherUnicodeCompilation {
            errorCode = YarrErrorCode.invalidOctalEscape
            return nil
        }

        return .patternCharacter(peek() < ascii("8") ? consumeOctal(3) : consume())
    }

    private mutating func parseControlLetterEscape(_ mode: ParseEscapeMode) -> Escape? {
        let state = index
        consume()
        if !atEndOfPattern {
            let control = consume()

            if isASCIIAlpha(control) {
                return .patternCharacter(control & 0x1f)
            }

            if isEitherUnicodeCompilation {
                errorCode = YarrErrorCode.invalidControlLetterEscape
                return nil
            }

            // https://tc39.es/ecma262/#prod-annexB-ClassControlLetter
            if mode != .normal && (isASCIIDigit(control) || control == ascii("_")) {
                return .patternCharacter(control & 0x1f)
            }
        }

        if isEitherUnicodeCompilation {
            errorCode = YarrErrorCode.invalidIdentityEscape
            return nil
        }

        index = state
        return .patternCharacter(ascii("\\"))
    }

    private mutating func parseNamedBackReferenceEscape(_ mode: ParseEscapeMode) -> Escape? {
        consume()
        let state = index
        if mode == .normal && tryConsume(ascii("<")) {
            let groupName = tryConsumeGroupName()
            if hasError {
                return nil
            }

            if let groupName {
                if namedCaptureGroups.contains(groupName) {
                    return .namedBackReference(groupName)
                }

                if isNamedForwardReferenceAllowed {
                    namedCaptureGroups.addForwardReference(groupName)
                    return .namedForwardReference(groupName)
                }
            }
        }

        index = state
        if !isIdentityEscapeAnError(mode, ascii("k")) {
            kIdentityEscapeSeen = true
            return .patternCharacter(ascii("k"))
        }
        return nil
    }

    private mutating func parsePropertyEscape(_ mode: ParseEscapeMode) -> Escape? {
        let escapeChar = consume()

        if isLegacyCompilation || mode == .classStringDisjunction {
            if isIdentityEscapeAnError(mode, escapeChar) {
                return nil
            }
            return .patternCharacter(escapeChar)
        }

        if atEndOfPattern || peek() != ascii("{") {
            errorCode = YarrErrorCode.invalidUnicodePropertyExpression
            return nil
        }

        consume()
        guard let classID = tryConsumeUnicodePropertyExpression() else {
            // tryConsumeUnicodePropertyExpression() will set errorCode for a malformed property expression
            return nil
        }

        if escapeChar == ascii("P") && characterClassMayContainStrings(classID) {
            errorCode = YarrErrorCode.negatedClassSetMayContainStrings
            return nil
        }

        return .builtInCharacterClass(classID, invert: escapeChar == ascii("P"))
    }

    private mutating func consumePossibleSurrogatePair(_ context: UnicodeParseContext) -> UInt32 {
        let unicodePatternOrGroupName = isEitherUnicodeCompilation || context == .groupName

        var ch = consume()
        if isLeadSurrogate(ch) && unicodePatternOrGroupName && !atEndOfPattern {
            let state = index

            let surrogate2 = consume()
            if isTrailSurrogate(surrogate2) {
                ch = supplementary(ch, surrogate2)
            } else {
                index = state
            }
        }

        return ch
    }

    private mutating func consumeAndCheckIfValidClassSetCharacter() -> UInt32 {
        let ch = consumePossibleSurrogatePair(.patternCodePoint)

        if ch == 0 {
            errorCode = YarrErrorCode.invalidClassSetCharacter
            return errorCodePoint
        }

        if isASCII(ch) {
            // Check if the character is part of ClassSetSyntaxCharacter.
            // We leave handling of - and \ to the caller.
            switch ch {
            case ascii("("), ascii(")"), ascii("["), ascii("]"), ascii("{"), ascii("}"), ascii("/"), ascii("|"):
                errorCode = YarrErrorCode.invalidClassSetCharacter
                return errorCodePoint
            default:
                break
            }

            // Check if the current character and the next are part of ClassSetReservedDoublePunctuator.
            if !atEndOfPattern && peek() == ch {
                switch ch {
                case ascii("&"), ascii("!"), ascii("#"), ascii("$"), ascii("%"), ascii("*"), ascii("+"), ascii(","), ascii("."),
                    ascii(":"), ascii(";"), ascii("<"), ascii("="), ascii(">"), ascii("?"), ascii("@"), ascii("^"), ascii("`"),
                    ascii("~"):
                    errorCode = YarrErrorCode.invalidClassSetOperation
                    return errorCodePoint
                default:
                    break
                }
            }
        }

        return ch
    }

    // parseAtomEscape(), parseCharacterClassEscape(), parseClassSetEscape() and parseClassStringDisjunctionEscape():
    //
    // These methods alias to parseEscape().
    private mutating func parseAtomEscape(_ delegate: inout Delegate) -> TokenType {
        let (token, escape) = parseEscape(.normal, &delegate)
        switch escape {
        case .patternCharacter(let ch):
            delegate.atomPatternCharacter(ch, hyphenIsRange: false)
        case .builtInCharacterClass(let classID, let invert):
            delegate.atomBuiltInCharacterClass(classID, invert: invert)
        case .assertionBOI:
            delegate.assertionBOI()
        case .assertionEOI(let withOptionalLineTerminator):
            delegate.assertionEOI(withOptionalLineTerminator: withOptionalLineTerminator)
        case .assertionWordBoundary(let invert):
            delegate.assertionWordBoundary(invert: invert)
        case .backReference(let subpatternId):
            delegate.atomBackReference(subpatternId)
        case .namedBackReference(let subpatternName):
            delegate.atomNamedBackReference(subpatternName)
        case .namedForwardReference(let subpatternName):
            delegate.atomNamedForwardReference(subpatternName)
        case nil:
            break
        }
        return token
    }
}

// MARK: - Character classes

extension YarrParser where Delegate: ~Copyable {
    // parseCharacterClass():
    //
    // Helper for parseTokens(); calls directly and indirectly (via parseCharacterClassEscape)
    // to an instance of CharacterClassParserDelegate, to describe the character class to the
    // delegate.
    private mutating func parseCharacterClass(_ delegate: inout Delegate) {
        assert(!hasError)
        assert(peek() == ascii("["))
        consume()

        var characterClassConstructor = CharacterClassParserDelegate(compileMode: compileMode)

        characterClassConstructor.begin(invert: tryConsume(ascii("^")), &delegate)

        while !atEndOfPattern {
            switch peek() {
            case ascii("]"):
                consume()
                characterClassConstructor.end(&delegate)
                return

            case ascii("\\"):
                if let escape = parseEscape(.characterClass, &delegate).escape {
                    characterClassConstructor.add(escape, &delegate, &errorCode)
                }

            default:
                let ch = consumePossibleSurrogatePair(.patternCodePoint)
                characterClassConstructor.atomPatternCharacter(ch, hyphenIsRange: true, &delegate, &errorCode)
            }

            if hasError {
                return
            }
        }

        errorCode = YarrErrorCode.characterClassUnmatched
    }

    // parseClassSet():
    //
    // Helper for parseTokens() calls directly and indirectly (via parseClassSetEscape)
    // to an instance of CharacterClassParserDelegate, to describe the character class to the
    // delegate.
    private mutating func parseClassSet(_ delegate: inout Delegate) {
        assert(!hasError)
        assert(peek() == ascii("["))
        consume()

        var classSetConstructor = ClassSetParserDelegate()

        classSetConstructor.begin(invert: tryConsume(ascii("^")), &delegate)

        while !atEndOfPattern {
            switch peek() {
            case ascii("]"):
                consume()
                if classSetConstructor.nestedClassEnd(&delegate, &errorCode) {
                    return
                }

            case ascii("["):
                consume()
                classSetConstructor.nestedClassBegin(invert: tryConsume(ascii("^")), &delegate, &errorCode)

            case ascii("\\"):
                if !classSetConstructor.canTakeSetOperand(&delegate, &errorCode) {
                    errorCode = YarrErrorCode.invalidClassSetOperation
                    return
                }

                classSetConstructor.setProcessingEscape()

                let (tokenType, escape) = parseEscape(.classSet, &delegate)
                if let escape {
                    classSetConstructor.add(escape, &delegate, &errorCode)
                }

                classSetConstructor.computeMayContainStrings(tokenType == .setDisjunctionMayContainStrings)

                if tokenType == .setDisjunction || tokenType == .setDisjunctionMayContainStrings {
                    classSetConstructor.afterSetOperand(&delegate, &errorCode)
                }

            case ascii("-"):
                if !parseClassSetOperator(ascii("-"), &classSetConstructor, &delegate) {
                    return
                }

            case ascii("&"):
                if !parseClassSetOperator(ascii("&"), &classSetConstructor, &delegate) {
                    return
                }

            default:
                parseClassSetCharacter(&classSetConstructor, &delegate)
            }

            if hasError {
                return
            }
        }

        errorCode = YarrErrorCode.characterClassUnmatched
    }

    // A doubled `-` or `&` is the subtraction or intersection operator; a single one is a character. Returns false
    // where the class set ends in an error.
    private mutating func parseClassSetOperator(
        _ op: UInt32,
        _ classSetConstructor: inout ClassSetParserDelegate,
        _ delegate: inout Delegate
    ) -> Bool {
        let state = index
        consume()
        if atEndOfPattern {
            errorCode = YarrErrorCode.characterClassUnmatched
            return false
        }
        if peek() == op {
            consume()
            if atEndOfPattern || peek() == op {
                errorCode = YarrErrorCode.invalidClassSetCharacter
                return false
            }
            if op == ascii("-") {
                classSetConstructor.setSubtractOp(&delegate, &errorCode)
            } else {
                classSetConstructor.setIntersectionOp(&delegate, &errorCode)
            }
            return true
        }
        index = state
        parseClassSetCharacter(&classSetConstructor, &delegate)
        return true
    }

    private mutating func parseClassSetCharacter(_ classSetConstructor: inout ClassSetParserDelegate, _ delegate: inout Delegate) {
        let ch = consumeAndCheckIfValidClassSetCharacter()
        if ch == errorCodePoint {
            return
        }

        classSetConstructor.atomPatternCharacter(ch, hyphenIsRange: true, &delegate, &errorCode)
    }

    // parseClassStringDisjunction():
    //
    // Helper for parseTokens() calls directly and indirectly (via parseClassStringDisjunctionEscape)
    // to an instance of ClassStringDisjunctionParserDelegate, to describe the Class String Disjunction to the
    // delegate.
    // Returns whether the disjunction may contain strings.
    private mutating func parseClassStringDisjunction(_ delegate: inout Delegate) -> Bool {
        assert(!hasError)
        assert(peek() == ascii("{"))
        consume()

        var stringDisjunctionDelegate = ClassStringDisjunctionParserDelegate()

        while !atEndOfPattern {
            switch peek() {
            case ascii("}"):
                consume()
                stringDisjunctionDelegate.end(&delegate)
                return stringDisjunctionDelegate.mayContainStrings

            case ascii("\\"):
                if let escape = parseEscape(.classStringDisjunction, &delegate).escape {
                    stringDisjunctionDelegate.add(escape)
                }

            case ascii("|"):
                consume()
                stringDisjunctionDelegate.newAlternative()

            case ascii("-"):
                consume()
                errorCode = YarrErrorCode.invalidClassSetCharacter
                return false

            default:
                let ch = consumeAndCheckIfValidClassSetCharacter()

                if ch == errorCodePoint {
                    return false
                }

                stringDisjunctionDelegate.atomPatternCharacter(ch)
            }

            if hasError {
                return false
            }
        }

        errorCode = YarrErrorCode.classStringDisjunctionUnmatched
        return false
    }
}

// MARK: - Parentheses and quantifiers

extension YarrParser where Delegate: ~Copyable {
    // parseParenthesesBegin():
    //
    // Helper for parseTokens(); checks for parentheses types other than regular capturing subpatterns.
    private mutating func parseParenthesesBegin(_ delegate: inout Delegate) {
        assert(!hasError)
        assert(peek() == ascii("("))
        consume()

        var type = ParenthesesType.subpattern
        var isNonCapturingGroup = false

        if tryConsume(ascii("?")) {
            if atEndOfPattern {
                errorCode = YarrErrorCode.parenthesesTypeInvalid
                return
            }

            switch peek() {
            case ascii(":"):
                consume()
                delegate.atomParenthesesSubpatternBegin(capture: false, groupName: nil)
                isNonCapturingGroup = true

            case ascii("="):
                consume()
                delegate.atomParentheticalAssertionBegin(invert: false, matchDirection: .forward)
                type = .assertion

            case ascii("!"):
                consume()
                delegate.atomParentheticalAssertionBegin(invert: true, matchDirection: .forward)
                type = .assertion

            case ascii("<"):
                consume()
                type = parseNamedGroupOrLookbehindBegin(&delegate)

            // Valid RegularExpressionFlags for regexp modifiers
            case ascii("-"), ascii("i"), ascii("m"), ascii("s"):
                isNonCapturingGroup = true
                parseModifiersBegin(&delegate)

            default:
                errorCode = YarrErrorCode.parenthesesTypeInvalid
            }
        } else {
            delegate.atomParenthesesSubpatternBegin(capture: true, groupName: nil)
            countCaptures()
        }

        if type == .subpattern && !isNonCapturingGroup {
            // Cannot overflow: there is at most one subpattern for each character of the pattern, at most
            // maxPatternSize.
            numSubpatterns &+= 1
        }

        parenthesesStack.append(type)
        namedCaptureGroups.pushParenthesis()
    }

    // Parses after `(?<`: a named group or a lookbehind assertion.
    private mutating func parseNamedGroupOrLookbehindBegin(_ delegate: inout Delegate) -> ParenthesesType {
        let groupName = tryConsumeGroupName()
        if hasError {
            return .subpattern
        }

        if let groupName {
            if kIdentityEscapeSeen {
                errorCode = YarrErrorCode.invalidNamedBackReference
                return .subpattern
            }

            if namedCaptureGroups.add(groupName) {
                delegate.atomParenthesesSubpatternBegin(capture: true, groupName: groupName)
                countCaptures()
            } else {
                errorCode = YarrErrorCode.duplicateGroupName
            }
            return .subpattern
        }

        if tryConsume(ascii("=")) {
            delegate.atomParentheticalAssertionBegin(invert: false, matchDirection: .backward)
            return .lookbehindAssertion
        }

        if tryConsume(ascii("!")) {
            delegate.atomParentheticalAssertionBegin(invert: true, matchDirection: .backward)
            return .lookbehindAssertion
        }
        errorCode = YarrErrorCode.invalidGroupName
        return .subpattern
    }

    private static func modifierFlag(_ key: UInt32) -> UInt32? {
        switch key {
        case ascii("i"): YarrFlag.ignoreCase
        case ascii("m"): YarrFlag.multiline
        case ascii("s"): YarrFlag.dotAll
        default: nil
        }
    }

    private mutating func parseModifiersBegin(_ delegate: inout Delegate) {
        // consume characters until :
        var set: UInt32 = 0
        var unset: UInt32 = 0
        var hasHitNegation = false
        while !atEndOfPattern {
            let c = consume()
            if c == ascii(":") {
                break
            }

            if c == ascii("-") {
                if hasHitNegation {
                    errorCode = YarrErrorCode.invalidRegularExpressionModifier
                }
                hasHitNegation = true
                continue
            }

            // It is a Syntax Error if the source text matched by RegularExpressionModifiers contains the same code
            // point more than once
            guard let flag = Self.modifierFlag(c) else {
                errorCode = YarrErrorCode.parenthesesTypeInvalid
                continue
            }
            if hasHitNegation {
                if unset & flag != 0 {
                    errorCode = YarrErrorCode.invalidRegularExpressionModifier
                }
                unset |= flag
            } else {
                if set & flag != 0 {
                    errorCode = YarrErrorCode.invalidRegularExpressionModifier
                }
                set |= flag
            }
        }

        if hasError {
            return
        }

        // we've consumed (?<flags>:

        // It is a Syntax Error if any code point in the source text matched by the first RegularExpressionModifiers is
        // also contained in the source text matched by the second RegularExpressionModifiers.
        if set & unset != 0 {
            errorCode = YarrErrorCode.invalidRegularExpressionModifier
        }
        // It is a Syntax Error if the source text matched by the first RegularExpressionModifiers and the source text
        // matched by the second RegularExpressionModifiers are both empty.
        if set == 0 && unset == 0 {
            errorCode = YarrErrorCode.invalidRegularExpressionModifier
        }
        delegate.atomParentheticalModifierBegin(set: set, unset: unset)
    }

    // parseParenthesesEnd():
    //
    // Helper for parseTokens(); checks for parse errors (due to unmatched parentheses).
    //
    // The boolean value returned by this method indicates whether the token parsed
    // was either an Atom or, for web compatibility reasons, QuantifiableAssertion
    // in non-Unicode pattern.
    private mutating func parseParenthesesEnd(_ delegate: inout Delegate) -> TokenType {
        assert(!hasError)
        assert(peek() == ascii(")"))
        consume()

        guard let type = parenthesesStack.popLast() else {
            errorCode = YarrErrorCode.parenthesesUnmatched
            return .notAtom
        }

        delegate.atomParenthesesEnd()

        namedCaptureGroups.popParenthesis()

        if type == .lookbehindAssertion {
            return .lookbehind
        }

        if type == .subpattern || isLegacyCompilation {
            return .atom
        }

        return .notAtom
    }

    // parseQuantifier():
    //
    // Helper for parseTokens(); checks for parse errors and non-greedy quantifiers.
    private mutating func parseQuantifier(_ lastTokenType: TokenType, min: UInt32, max: UInt32, _ delegate: inout Delegate) {
        assert(!hasError)
        assert(min <= max)

        switch lastTokenType {
        case .atom:
            delegate.quantifyAtom(min: min, max: max, greedy: !tryConsume(ascii("?")))
        case .lookbehind:
            errorCode = YarrErrorCode.cantQuantifyAtom
        case .notAtom, .setDisjunction, .setDisjunctionMayContainStrings:
            errorCode = YarrErrorCode.quantifierWithoutAtom
        }
    }

    // Parses a `{` quantifier, returning the token type that follows it, or nil where the `{` is a pattern character.
    private mutating func parseBraceQuantifier(_ lastTokenType: TokenType, _ delegate: inout Delegate) -> TokenType? {
        let state = index

        consume()
        if peekIsDigit {
            var min = consumeNumber64()
            var max = min

            if tryConsume(ascii(",")) {
                max = peekIsDigit ? consumeNumber64() : .max
            }

            if tryConsume(ascii("}")) {
                if min == .max {
                    errorCode = YarrErrorCode.quantifierTooLarge
                } else if min <= max {
                    min = Swift.min(min, UInt64(yarrQuantifyInfinite))
                    max = Swift.min(max, UInt64(yarrQuantifyInfinite))
                    parseQuantifier(lastTokenType, min: UInt32(truncatingIfNeeded: min), max: UInt32(truncatingIfNeeded: max), &delegate)
                } else {
                    errorCode = YarrErrorCode.quantifierOutOfOrder
                }
                return .notAtom
            }
        }

        if isEitherUnicodeCompilation {
            errorCode = YarrErrorCode.quantifierIncomplete
            return lastTokenType
        }

        index = state
        return nil
    }

    private mutating func countCaptures() {
        // Cannot overflow: there is at most one capture for each character of the pattern, at most maxPatternSize.
        numCaptures &+= 1
        if numCaptures > maxCapturesCount {
            errorCode = YarrErrorCode.tooManyCaptures
        }
    }
}

// MARK: - Tokens

extension YarrParser where Delegate: ~Copyable {
    // parseTokens():
    //
    // This method loops over the input pattern reporting tokens to the delegate.
    // The method returns when a parse error is detected, or the end of the pattern
    // is reached.  One piece of state is tracked around the loop, which is whether
    // the last token passed to the delegate was an atom (this is necessary to detect
    // a parse error when a quantifier provided without an atom to quantify).
    private mutating func parseTokens(_ delegate: inout Delegate) {
        var lastTokenType = TokenType.notAtom

        while !atEndOfPattern {
            switch peek() {
            case ascii("|"):
                consume()
                delegate.disjunction(.forNextAlternative)
                lastTokenType = .notAtom
                namedCaptureGroups.nextAlternative()

            case ascii("("):
                parseParenthesesBegin(&delegate)
                lastTokenType = .notAtom

            case ascii(")"):
                lastTokenType = parseParenthesesEnd(&delegate)

            case ascii("^"):
                consume()
                delegate.assertionBOL()
                lastTokenType = .notAtom

            case ascii("$"):
                consume()
                delegate.assertionEOL()
                lastTokenType = .notAtom

            case ascii("."):
                consume()
                delegate.atomBuiltInCharacterClass(.dot, invert: false)
                lastTokenType = .atom

            case ascii("["):
                if isUnicodeSetsCompilation {
                    parseClassSet(&delegate)
                } else {
                    parseCharacterClass(&delegate)
                }
                lastTokenType = .atom

            case ascii("]"), ascii("}"):
                if isEitherUnicodeCompilation {
                    errorCode = YarrErrorCode.bracketUnmatched
                    break
                }

                delegate.atomPatternCharacter(consume(), hyphenIsRange: false)
                lastTokenType = .atom

            case ascii("\\"):
                lastTokenType = parseAtomEscape(&delegate)

            case ascii("*"):
                consume()
                parseQuantifier(lastTokenType, min: 0, max: yarrQuantifyInfinite, &delegate)
                lastTokenType = .notAtom

            case ascii("+"):
                consume()
                parseQuantifier(lastTokenType, min: 1, max: yarrQuantifyInfinite, &delegate)
                lastTokenType = .notAtom

            case ascii("?"):
                consume()
                parseQuantifier(lastTokenType, min: 0, max: 1, &delegate)
                lastTokenType = .notAtom

            case ascii("{"):
                if let tokenType = parseBraceQuantifier(lastTokenType, &delegate) {
                    lastTokenType = tokenType
                    break
                }
                // if we did not find a complete quantifer, fall through to the default case.
                fallthrough

            default:
                delegate.atomPatternCharacter(consumePossibleSurrogatePair(.patternCodePoint), hyphenIsRange: false)
                lastTokenType = .atom
            }

            if hasError {
                return
            }

            if delegate.abortedDueToError {
                errorCode = delegate.abortErrorCode
                return
            }
        }

        if !parenthesesStack.isEmpty {
            errorCode = YarrErrorCode.missingParentheses
        }
    }

    private mutating func handleIllegalReferences(_ delegate: inout Delegate) {
        var shouldReparse = false

        if maxSeenBackReference > numSubpatterns {
            // Contains illegal numeric backreference. See https://tc39.es/ecma262/#prod-annexB-AtomEscape
            if isEitherUnicodeCompilation {
                errorCode = YarrErrorCode.invalidBackreference
                return
            }

            backReferenceLimit = numSubpatterns
            shouldReparse = true
        }

        if kIdentityEscapeSeen && !namedCaptureGroups.isEmpty {
            errorCode = YarrErrorCode.invalidNamedBackReference
            return
        }

        if containsIllegalNamedForwardReference {
            // \k<a> is parsed as named reference in Unicode patterns because of strict IdentityEscape grammar.
            // See https://tc39.es/ecma262/#sec-patterns-static-semantics-early-errors
            if isEitherUnicodeCompilation || !namedCaptureGroups.isEmpty {
                errorCode = YarrErrorCode.invalidNamedBackReference
                return
            }

            isNamedForwardReferenceAllowed = false
            shouldReparse = true
        }

        if shouldReparse {
            resetForReparsing(&delegate)
            parseTokens(&delegate)
        }
    }

    private var containsIllegalNamedForwardReference: Bool {
        namedCaptureGroups.containsIllegalForwardReference
    }

    private mutating func resetForReparsing(_ delegate: inout Delegate) {
        assert(!hasError)

        delegate.resetForReparsing()
        index = 0
        numSubpatterns = 0
        maxSeenBackReference = 0
        kIdentityEscapeSeen = false
        parenthesesStack.removeAll()
        namedCaptureGroups.reset()
    }
}

// MARK: - Reading the pattern

extension YarrParser where Delegate: ~Copyable {
    // Misc helper functions:

    private var atEndOfPattern: Bool {
        assert(index <= pattern.count)
        return index == pattern.count
    }

    private var patternRemaining: Int {
        assert(index <= pattern.count)
        // Cannot overflow: index <= pattern.count.
        return pattern.count &- index
    }

    private func peek() -> UInt32 {
        UInt32(truncatingIfNeeded: pattern[index])
    }

    private var peekIsDigit: Bool {
        !atEndOfPattern && isASCIIDigit(peek())
    }

    private mutating func tryConsumeUnicodeEscape(_ context: UnicodeParseContext) -> UInt32 {
        assert(!hasError)

        let unicodePatternOrGroupName = isEitherUnicodeCompilation || context == .groupName

        if !tryConsume(ascii("u")) || atEndOfPattern {
            if unicodePatternOrGroupName {
                errorCode = YarrErrorCode.invalidUnicodeEscape
            }
            return errorCodePoint
        }

        if unicodePatternOrGroupName && tryConsume(ascii("{")) {
            var codePoint: UInt32 = 0
            repeat {
                if atEndOfPattern || !isASCIIHexDigit(peek()) {
                    errorCode = YarrErrorCode.invalidUnicodeCodePointEscape
                    return errorCodePoint
                }

                codePoint = (codePoint << 4) | toASCIIHexValue(consume())

                if codePoint > maxCodePoint {
                    errorCode = YarrErrorCode.invalidUnicodeCodePointEscape
                    return errorCodePoint
                }
            } while !atEndOfPattern && peek() != ascii("}")

            if !tryConsume(ascii("}")) {
                errorCode = YarrErrorCode.invalidUnicodeCodePointEscape
                return errorCodePoint
            }

            return codePoint
        }

        let codeUnit = tryConsumeHex(4)
        if codeUnit == errorCodePoint {
            if unicodePatternOrGroupName {
                errorCode = YarrErrorCode.invalidUnicodeEscape
            }
            return errorCodePoint
        }

        // If we have the first of a surrogate pair, look for the second.
        if isLeadSurrogate(codeUnit) && unicodePatternOrGroupName && patternRemaining >= 6 && peek() == ascii("\\") {
            let state = index
            consume()

            if tryConsume(ascii("u")) {
                let surrogate2 = tryConsumeHex(4)
                if isTrailSurrogate(surrogate2) {
                    return supplementary(codeUnit, surrogate2)
                }
            }

            index = state
        }

        return codeUnit
    }

    private mutating func tryConsumeIdentifierCharacter() -> UInt32 {
        if tryConsume(ascii("\\")) {
            return tryConsumeUnicodeEscape(.groupName)
        }

        return consumePossibleSurrogatePair(.groupName)
    }

    @discardableResult
    private mutating func consume() -> UInt32 {
        let ch = UInt32(truncatingIfNeeded: pattern[index])
        // Cannot overflow: the subscript checked that index < pattern.count.
        index &+= 1
        return ch
    }

    // Cannot wrap: callers check peekIsDigit.
    private mutating func consumeDigit() -> UInt32 {
        assert(peekIsDigit)
        return consume() &- ascii("0")
    }

    // Returns yarrQuantifyInfinite where the number does not fit.
    private mutating func consumeNumber() -> UInt32 {
        var n = consumeDigit()
        var hasOverflowed = false
        while peekIsDigit {
            let (product, productOverflowed) = n.multipliedReportingOverflow(by: 10)
            let (sum, sumOverflowed) = product.addingReportingOverflow(consumeDigit())
            n = sum
            hasOverflowed = hasOverflowed || productOverflowed || sumOverflowed
        }
        return hasOverflowed ? yarrQuantifyInfinite : n
    }

    // Returns UInt64.max where the number does not fit.
    private mutating func consumeNumber64() -> UInt64 {
        var n = UInt64(consumeDigit())
        var hasOverflowed = false
        while peekIsDigit {
            let (product, productOverflowed) = n.multipliedReportingOverflow(by: 10)
            let (sum, sumOverflowed) = product.addingReportingOverflow(UInt64(consumeDigit()))
            n = sum
            hasOverflowed = hasOverflowed || productOverflowed || sumOverflowed
        }
        return hasOverflowed ? .max : n
    }

    // https://tc39.es/ecma262/#prod-annexB-LegacyOctalEscapeSequence
    private mutating func consumeOctal(_ count: Int) -> UInt32 {
        var octal: UInt32 = 0
        var remaining = count
        while remaining > 0 && octal < 32 && !atEndOfPattern && isASCIIOctalDigit(peek()) {
            remaining -= 1
            // Cannot overflow: octal < 32, so this is at most 255.
            octal = octal &* 8 &+ consumeDigit()
        }
        return octal
    }

    private mutating func tryConsume(_ ch: UInt32) -> Bool {
        if atEndOfPattern || peek() != ch {
            return false
        }
        // Cannot overflow: index < pattern.count.
        index &+= 1
        return true
    }

    // Returns errorCodePoint, with nothing consumed, unless `count` hex digits follow.
    private mutating func tryConsumeHex(_ count: Int) -> UInt32 {
        let state = index

        var n: UInt32 = 0
        for _ in 0..<count {
            if atEndOfPattern || !isASCIIHexDigit(peek()) {
                index = state
                return errorCodePoint
            }
            n = (n << 4) | toASCIIHexValue(consume())
        }
        return n
    }

    private mutating func tryConsumeGroupName() -> YarrGroupName? {
        if atEndOfPattern {
            return nil
        }

        let state = index

        var ch = tryConsumeIdentifierCharacter()

        if isIdentifierStart(ch) {
            var identifier = YarrGroupName()
            appendUTF16(ch, to: &identifier)

            while !atEndOfPattern {
                ch = tryConsumeIdentifierCharacter()
                if ch == ascii(">") {
                    return identifier
                }

                if !isIdentifierPart(ch) {
                    break
                }

                appendUTF16(ch, to: &identifier)
            }
        }

        index = state

        return nil
    }

    private mutating func tryConsumeUnicodePropertyExpression() -> BuiltInCharacterClassID? {
        if atEndOfPattern || !isUnicodePropertyValueExpressionChar(peek()) {
            errorCode = YarrErrorCode.invalidUnicodePropertyExpression
            return nil
        }

        // Every character appended is ASCII: isUnicodePropertyValueExpressionChar() accepts only ASCII.
        var expression: [UInt8] = []
        var unicodePropertyName: [UInt8] = []
        var foundEquals = false
        var hasInvalidCharacter = false

        expression.append(UInt8(truncatingIfNeeded: consume()))

        while !atEndOfPattern {
            let ch = peek()
            if ch == ascii("}") {
                consume()
                if hasInvalidCharacter {
                    errorCode = YarrErrorCode.invalidUnicodePropertyExpression
                    return nil
                }

                let result =
                    foundEquals ? unicodeMatchPropertyValue(unicodePropertyName, expression) : unicodeMatchProperty(expression, compileMode)
                if result == nil {
                    errorCode = YarrErrorCode.invalidUnicodePropertyExpression
                }
                return result
            }

            consume()
            if ch == ascii("=") {
                if !foundEquals {
                    foundEquals = true
                    unicodePropertyName = exchange(&expression, with: [])
                } else {
                    hasInvalidCharacter = true
                }
            } else if !isUnicodePropertyValueExpressionChar(ch) {
                hasInvalidCharacter = true
            } else {
                expression.append(UInt8(truncatingIfNeeded: ch))
            }
        }

        errorCode = YarrErrorCode.invalidUnicodePropertyExpression
        return nil
    }
}
