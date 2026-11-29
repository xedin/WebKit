// Copyright (C) 2011, 2016 Apple Inc. All rights reserved.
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

internal import JSCSwiftBoundary

private struct SyntaxChecker: YarrParserDelegate {
    func assertionBOL() {}
    func assertionEOL() {}
    func assertionBOI() {}
    func assertionEOI(withOptionalLineTerminator: Bool) {}
    func assertionWordBoundary(invert: Bool) {}
    func atomPatternCharacter(_ character: UInt32, hyphenIsRange: Bool) {}
    func atomBuiltInCharacterClass(_ classID: BuiltInCharacterClassID, invert: Bool) {}
    func atomCharacterClassBegin(invert: Bool) {}
    func atomCharacterClassAtom(_ character: UInt32) {}
    func atomCharacterClassRange(_ begin: UInt32, _ end: UInt32) {}
    func atomCharacterClassBuiltIn(_ classID: BuiltInCharacterClassID, invert: Bool) {}
    func atomClassStringDisjunction(_ disjunctionStrings: [[UInt32]]) {}
    func atomCharacterClassSetOp(_ setOp: CharacterClassSetOp) {}
    func atomCharacterClassPushNested(invert: Bool) {}
    func atomCharacterClassPopNested(invert: Bool) {}
    func atomCharacterClassEnd() {}
    func atomParenthesesSubpatternBegin(capture: Bool, groupName: YarrGroupName?) {}
    func atomParentheticalAssertionBegin(invert: Bool, matchDirection: YarrMatchDirection) {}
    func atomParentheticalModifierBegin(set: UInt32, unset: UInt32) {}
    func atomParenthesesEnd() {}
    func atomBackReference(_ subpatternId: UInt32) {}
    func atomNamedBackReference(_ subpatternName: YarrGroupName) {}
    func atomNamedForwardReference(_ subpatternName: YarrGroupName) {}
    func quantifyAtom(min: UInt32, max: UInt32, greedy: Bool) {}
    func disjunction(_ purpose: CreateDisjunctionPurpose) {}
    func resetForReparsing() {}

    var abortedDueToError: Bool { false }
    var abortErrorCode: UInt32 { YarrErrorCode.noError }
}

// The ErrorCode of checkSyntax(pattern, flags), for flags that parseFlags() accepted.
private func yarrCheckSyntax<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ pattern: Span<CodeUnit>,
    flags: UInt32,
    allowRegExpBufferBoundaries: Bool
) -> UInt32 {
    var syntaxChecker = SyntaxChecker()

    return yarrParse(
        &syntaxChecker,
        pattern,
        compileMode: CompileMode(flags: flags),
        backReferenceLimit: yarrQuantifyInfinite,
        isNamedForwardReferenceAllowed: true,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
    )
}

// The two entries of checkSyntax(): the pattern's characters as a StringView's span8() or span16(), and the flags
// parseFlags() accepted. The characters are the caller's StringView's, kept alive and unchanged for the call by its
// string; Swift keeps no reference to them.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrCheckSyntax8(_ pattern: JSC.Yarr.YarrSubject8, _ flags: UInt32, _ allowRegExpBufferBoundaries: Bool) -> UInt32 {
    let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern)
    return yarrCheckSyntax(characters, flags: flags, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
}

@_expose(Cxx)
func yarrCheckSyntax16(_ pattern: JSC.Yarr.YarrSubject16, _ flags: UInt32, _ allowRegExpBufferBoundaries: Bool) -> UInt32 {
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern)
    return yarrCheckSyntax(characters, flags: flags, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
}

// MARK: - The parser's events, for YarrParser.h's parse() (WebCore's URL filter delegate)

// The words of one parse's delegate calls, which parse() in YarrParser.h replays onto its C++ delegate: each call's
// JSC.Yarr.YarrParseEvent word and its other arguments (YarrInterpreterSwiftTypes.h); a group name or a string is its
// length and then one word per code unit.
private struct YarrParseEventRecorder: YarrParserDelegate {
    var words = JSC.Yarr.YarrCompiledWords()

    private mutating func record(_ event: JSC.Yarr.YarrParseEvent, _ argument: UInt32 = 0) {
        words.push_back(UInt32(event.rawValue) | argument << JSC.Yarr.yarrParseEventArgumentShift)
    }

    mutating func assertionBOL() { record(.AssertionBOL) }
    mutating func assertionEOL() { record(.AssertionEOL) }
    mutating func assertionBOI() { record(.AssertionBOI) }
    mutating func assertionEOI(withOptionalLineTerminator: Bool) { record(.AssertionEOI, withOptionalLineTerminator ? 1 : 0) }
    mutating func assertionWordBoundary(invert: Bool) { record(.AssertionWordBoundary, invert ? 1 : 0) }

    mutating func atomPatternCharacter(_ character: UInt32, hyphenIsRange: Bool) {
        record(.AtomPatternCharacter, hyphenIsRange ? 1 : 0)
        words.push_back(character)
    }

    mutating func atomBuiltInCharacterClass(_ classID: BuiltInCharacterClassID, invert: Bool) {
        record(.AtomBuiltInCharacterClass, invert ? 1 : 0)
        words.push_back(classID.rawValue)
    }

    mutating func atomCharacterClassBegin(invert: Bool) { record(.AtomCharacterClassBegin, invert ? 1 : 0) }

    mutating func atomCharacterClassAtom(_ character: UInt32) {
        record(.AtomCharacterClassAtom)
        words.push_back(character)
    }

    mutating func atomCharacterClassRange(_ begin: UInt32, _ end: UInt32) {
        record(.AtomCharacterClassRange)
        words.push_back(begin)
        words.push_back(end)
    }

    mutating func atomCharacterClassBuiltIn(_ classID: BuiltInCharacterClassID, invert: Bool) {
        record(.AtomCharacterClassBuiltIn, invert ? 1 : 0)
        words.push_back(classID.rawValue)
    }

    mutating func atomClassStringDisjunction(_ disjunctionStrings: [[UInt32]]) {
        record(.AtomClassStringDisjunction)
        words.push_back(UInt32(disjunctionStrings.count))
        for string in disjunctionStrings {
            words.push_back(UInt32(string.count))
            for character in string {
                words.push_back(character)
            }
        }
    }

    mutating func atomCharacterClassSetOp(_ setOp: CharacterClassSetOp) { record(.AtomCharacterClassSetOp, UInt32(setOp.rawValue)) }
    mutating func atomCharacterClassPushNested(invert: Bool) { record(.AtomCharacterClassPushNested, invert ? 1 : 0) }
    mutating func atomCharacterClassPopNested(invert: Bool) { record(.AtomCharacterClassPopNested, invert ? 1 : 0) }
    mutating func atomCharacterClassEnd() { record(.AtomCharacterClassEnd) }

    // Bit 0 is capture and bit 1 whether a group name follows.
    mutating func atomParenthesesSubpatternBegin(capture: Bool, groupName: YarrGroupName?) {
        record(.AtomParenthesesSubpatternBegin, (capture ? 1 : 0) | (groupName != nil ? 2 : 0))
        if let groupName {
            words.append(countedUnits: groupName.span)
        }
    }

    // Bit 0 is invert and bit 1 the match direction.
    mutating func atomParentheticalAssertionBegin(invert: Bool, matchDirection: YarrMatchDirection) {
        record(.AtomParentheticalAssertionBegin, (invert ? 1 : 0) | UInt32(matchDirection.rawValue) << 1)
    }

    mutating func atomParentheticalModifierBegin(set: UInt32, unset: UInt32) {
        record(.AtomParentheticalModifierBegin)
        words.push_back(set)
        words.push_back(unset)
    }

    mutating func atomParenthesesEnd() { record(.AtomParenthesesEnd) }

    mutating func atomBackReference(_ subpatternId: UInt32) {
        record(.AtomBackReference)
        words.push_back(subpatternId)
    }

    mutating func atomNamedBackReference(_ subpatternName: YarrGroupName) {
        record(.AtomNamedBackReference)
        words.append(countedUnits: subpatternName.span)
    }

    mutating func atomNamedForwardReference(_ subpatternName: YarrGroupName) {
        record(.AtomNamedForwardReference)
        words.append(countedUnits: subpatternName.span)
    }

    mutating func quantifyAtom(min: UInt32, max: UInt32, greedy: Bool) {
        record(.QuantifyAtom, greedy ? 1 : 0)
        words.push_back(min)
        words.push_back(max)
    }

    mutating func disjunction(_ purpose: CreateDisjunctionPurpose) { record(.Disjunction, UInt32(purpose.rawValue)) }
    mutating func resetForReparsing() { record(.ResetForReparsing) }

    // The replay's delegate never aborts (parse() in YarrParser.h static_asserts it).
    var abortedDueToError: Bool { false }
    var abortErrorCode: UInt32 { YarrErrorCode.noError }
}

// The parse's events, then its ErrorCode. compileMode is CompileMode's raw value.
private func yarrParseEvents<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ pattern: Span<CodeUnit>,
    compileMode: UInt8,
    backReferenceLimit: UInt32,
    isNamedForwardReferenceAllowed: Bool,
    allowRegExpBufferBoundaries: Bool
) -> JSC.Yarr.YarrCompiledWords {
    var recorder = YarrParseEventRecorder()
    guard let mode = CompileMode(rawValue: compileMode) else {
        preconditionFailure()
    }
    let error = yarrParse(
        &recorder,
        pattern,
        compileMode: mode,
        backReferenceLimit: backReferenceLimit,
        isNamedForwardReferenceAllowed: isNamedForwardReferenceAllowed,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
    )
    recorder.words.push_back(error)
    return recorder.words
}

// The two entries of parse()'s events (recordParseEvents in YarrSyntaxChecker.cpp), as checkSyntax's: the characters
// are the caller's StringView's, kept alive and unchanged for the call by its string; Swift keeps no reference to them.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrParseEvents8(
    _ pattern: JSC.Yarr.YarrSubject8,
    _ compileMode: UInt8,
    _ backReferenceLimit: UInt32,
    _ isNamedForwardReferenceAllowed: Bool,
    _ allowRegExpBufferBoundaries: Bool
) -> JSC.Yarr.YarrCompiledWords {
    let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern)
    return yarrParseEvents(
        characters,
        compileMode: compileMode,
        backReferenceLimit: backReferenceLimit,
        isNamedForwardReferenceAllowed: isNamedForwardReferenceAllowed,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
    )
}

@_expose(Cxx)
func yarrParseEvents16(
    _ pattern: JSC.Yarr.YarrSubject16,
    _ compileMode: UInt8,
    _ backReferenceLimit: UInt32,
    _ isNamedForwardReferenceAllowed: Bool,
    _ allowRegExpBufferBoundaries: Bool
) -> JSC.Yarr.YarrCompiledWords {
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern)
    return yarrParseEvents(
        characters,
        compileMode: compileMode,
        backReferenceLimit: backReferenceLimit,
        isNamedForwardReferenceAllowed: isNamedForwardReferenceAllowed,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
    )
}
