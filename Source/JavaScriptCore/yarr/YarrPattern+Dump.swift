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

// MARK: - Dumping

extension String {
    // The pattern string dump(patternString:) takes, from a pattern's Latin-1 or UTF-16 characters.
    init<CodeUnit: FixedWidthInteger & UnsignedInteger>(patternCharacters characters: Span<CodeUnit>) {
        var units: [UInt16] = []
        units.reserveCapacity(characters.count)
        for i in characters.indices {
            units.append(UInt16(characters[i]))
        }
        self.init(decoding: units, as: UTF16.self)
    }
}

extension YarrPatternModel {
    // The pattern dump for the pattern compiled from `patternString`, as UTF-8.
    func dump(patternString: String) -> [UInt8] {
        var out = PatternDumpOutput()
        out += "RegExp pattern for "
        dumpPatternString(patternString, into: &out)
        if flags != 0 {
            let names: [(Bool, String)] = [
                (global, "global"), (ignoreCase, "ignore case"), (multiline, "multiline"), (unicode, "unicode"),
                (unicodeSets, "unicodeSets"), (sticky, "sticky"),
            ]
            out += " (" + names.filter(\.0).map(\.1).joined(separator: "|") + ")"
        }
        out += ":\n"
        if specificPattern != .none {
            out += "    specific pattern: \(specificPattern.dumpName)\n"
        }
        if hasEndAnchoredFixedSize {
            out += "    end anchored fixed size: \(endAnchoredFixedSize)\n"
        }
        if self[disjunction: Self.body].callFrameSize != 0 {
            out += "    callframe size: \(self[disjunction: Self.body].callFrameSize)\n"
        }
        dumpDisjunction(Self.body, nestingDepth: 0, into: &out)
        return out.bytes
    }

    func dumpPatternString(_ patternString: String, into out: inout PatternDumpOutput) {
        // WTF's PrintStream prints a StringView through its UTF-8 C string, which ends at the first NUL.
        let printed = patternString.unicodeScalars.prefix { $0 != "\u{0}" }
        out += "/\(String(String.UnicodeScalarView(printed)))/"
        let letters: [(Bool, String)] = [
            (global, "g"), (ignoreCase, "i"), (multiline, "m"), (unicode, "u"), (unicodeSets, "v"), (sticky, "y"),
        ]
        for (isSet, letter) in letters where isSet {
            out += letter
        }
    }

    // Only the groups recurse, so this keeps nothing but indices in its frame: an alternative's line, a term, and a
    // group's lines before its disjunction are dumped out of line.
    private func dumpDisjunction(_ index: Int, nestingDepth: UInt32, into out: inout PatternDumpOutput) {
        let count = alternativeCount(of: index)
        let termDepth = nestingDepth + (count > 1 ? 1 : 0)
        for i in 0..<count {
            let alternative = PatternAlternativeIndex(disjunction: index, alternative: i)
            dumpAlternative(alternative, nestingDepth: nestingDepth, into: &out)
            for t in 0..<termCount(of: alternative) {
                if let group = dumpTerm(alternative, t, nestingDepth: termDepth, into: &out) {
                    dumpDisjunction(group, nestingDepth: termDepth + 1, into: &out)
                }
            }
        }
    }

    @inline(never)
    private func dumpAlternative(_ index: PatternAlternativeIndex, nestingDepth: UInt32, into out: inout PatternDumpOutput) {
        indentForNestingLevel(nestingDepth, into: &out)
        if alternativeCount(of: index.disjunction) > 1 {
            out += "alternative #\(index.alternative): "
        }
        let alternative = self[alternative: index]
        out += "minimum size: \(alternative.minimumSize)"
        if alternative.hasFixedSize {
            out += ",fixed size"
        }
        if alternative.onceThrough {
            out += ",once through"
        }
        if alternative.startsWithBOL {
            out += ",starts with ^"
        }
        if alternative.containsBOL {
            out += ",contains ^"
        }
        if alternative.isLastAlternative {
            out += ", last alternative"
        }
        out += "\n"
    }

    // Dumps the term, or a group's lines before its disjunction, and returns the group's disjunction.
    @inline(never)
    private func dumpTerm(_ index: PatternAlternativeIndex, _ i: Int, nestingDepth: UInt32, into out: inout PatternDumpOutput) -> Int? {
        let term = self[term: index, i]
        indentForNestingLevel(nestingDepth, into: &out)
        out += "<"
        out += term.ignoreCase ? "i" : " "
        out += term.multiline ? "m" : " "
        out += term.dotAll ? "s" : " "
        out += "> "
        if !term.type.isParentheses && term.invert {
            out += "not "
        }

        switch term.type {
        case .assertionBOL:
            out += "BOL\n"
        case .assertionEOL:
            out += "EOL\n"
        case .assertionBOI:
            out += "BOI\n"
        case .assertionEOI:
            out += term.withOptionalLineTerminator ? "EOI (\\Z)\n" : "EOI (\\z)\n"
        case .assertionWordBoundary:
            out += "word boundary\n"
        case .patternCharacter:
            out += "character inputPosition \(term.inputPosition) "
            if ignoreCase && isASCIIAlpha(term.patternCharacter) {
                dumpChar32(toASCIIUpper(term.patternCharacter), into: &out)
                out += "/"
                dumpChar32(toASCIILower(term.patternCharacter), into: &out)
            } else {
                dumpChar32(term.patternCharacter, into: &out)
            }
            dumpQuantifier(term, into: &out)
            if term.quantityType != .fixedCount {
                out += ",frame location \(term.frameLocation)"
            }
            out += "\n"
        case .characterClass:
            out += "character class inputPosition \(term.inputPosition) "
            dumpCharacterClass(term.characterClass, into: &out)
            dumpQuantifier(term, into: &out)
            if term.quantityType != .fixedCount || eitherUnicode {
                out += ",frame location \(term.frameLocation)"
            }
            out += "\n"
        case .numberedBackReference, .namedBackReference:
            out += term.type == .numberedBackReference ? "numbered " : "named "
            out += "back reference of subpattern #\(term.backReferenceSubpatternId) inputPosition \(term.inputPosition)\n"
        case .numberedForwardReference:
            out += "numbered forward reference\n"
        case .namedForwardReference:
            out += "named forward reference\n"
        case .parenthesesSubpattern, .parentheticalAssertion:
            dumpParentheses(term, nestingDepth: nestingDepth, into: &out)
            return term.parentheses.disjunction
        case .dotStarEnclosure:
            out += ".* enclosure,frame location \(initialStartValueFrameLocation)\n"
        }
        return nil
    }

    // A group's lines before its disjunction.
    private func dumpParentheses(_ term: PatternTerm, nestingDepth: UInt32, into out: inout PatternDumpOutput) {
        let isSubpattern = term.type == .parenthesesSubpattern
        if isSubpattern {
            out += term.capture ? "captured " : "non-captured "
        }
        if term.matchDirection != .forward {
            out += isSubpattern ? "backwards " : "lookbehind "
        }
        out += "inputPosition \(term.inputPosition) "
        if term.invert {
            out += "inverted "
        }
        out += isSubpattern ? "subpattern" : "assertion"
        if term.capture {
            out += " #\(term.parentheses.subpatternId)"
        }
        dumpQuantifier(term, into: &out)
        if term.parentheses.isCopy {
            out += ",copy"
        }
        if term.parentheses.isTerminal {
            out += ",terminal"
        }
        if term.parentheses.isStringList {
            out += ",string-list"
        }
        out += ",frame location \(term.frameLocation)\n"

        if alternativeCount(of: term.parentheses.disjunction) > 1 {
            indentForNestingLevel(nestingDepth + 1, into: &out)
            var alternativeFrameLocation = term.frameLocation
            // Frame locations are bounded by setupOffsets(), which fails with FrameTooLarge past UInt32.max.
            if term.quantityMaxCount == 1 && !term.parentheses.isCopy {
                alternativeFrameLocation &+= YarrStackSpaceForBackTrackInfo.parenthesesOnce
            } else if term.parentheses.isTerminal {
                alternativeFrameLocation &+= YarrStackSpaceForBackTrackInfo.parenthesesTerminal
            } else {
                alternativeFrameLocation &+= YarrStackSpaceForBackTrackInfo.parentheses
            }
            out += "alternative list,frame location \(alternativeFrameLocation)\n"
        }
    }

    private func dumpQuantifier(_ term: PatternTerm, into out: inout PatternDumpOutput) {
        if term.quantityType == .fixedCount && term.quantityMinCount == 1 && term.quantityMaxCount == 1 {
            return
        }
        out += " {\(term.quantityMinCount)"
        if term.quantityMinCount != term.quantityMaxCount {
            out += term.quantityMaxCount == .max ? ",..." : ",\(term.quantityMaxCount)"
        }
        out += "}"
        if term.quantityType == .greedy {
            out += " greedy"
        } else if term.quantityType == .nonGreedy {
            out += " non-greedy"
        }
        if term.possessive {
            out += " possessive"
        }
    }

    // What dumpCharacterClass() prints for the class, as UTF-8.
    func dumpText(characterClass reference: CharacterClassReference) -> [UInt8] {
        var out = PatternDumpOutput()
        dumpCharacterClass(reference, into: &out)
        return out.bytes
    }

    private func dumpCharacterClass(_ reference: CharacterClassReference, into out: inout PatternDumpOutput) {
        if case .shared(let shared) = reference {
            out += shared.dumpName
            return
        }
        out += "["
        Self.dumpLists(self[classView: reference], into: &out)
        out += "]"
    }

    private static func dumpLists(_ characterClass: borrowing CharacterClassView, into out: inout PatternDumpOutput) {
        var needsSeparator = false
        dumpList("Latin1", characterClass.matches8, needsSeparator: &needsSeparator, into: &out, dumpChar32)
        dumpList("Latin1 ranges", characterClass.ranges8, needsSeparator: &needsSeparator, into: &out, dumpRange)
        dumpList("NonLatin1", characterClass.matches32, needsSeparator: &needsSeparator, into: &out, dumpChar32)
        dumpList("NonLatin1 ranges", characterClass.ranges32, needsSeparator: &needsSeparator, into: &out, dumpRange)
    }

    // One non-empty list as `label:(item,item,...)`, after a comma when an earlier list was printed.
    private static func dumpList<Element>(
        _ label: String,
        _ items: Span<Element>,
        needsSeparator: inout Bool,
        into out: inout PatternDumpOutput,
        _ dumpItem: (Element, inout PatternDumpOutput) -> Void
    ) {
        guard !items.isEmpty else {
            return
        }
        if needsSeparator {
            out += ","
        }
        needsSeparator = true
        out += "\(label):("
        for i in items.indices {
            if i != 0 {
                out += ","
            }
            dumpItem(items[i], &out)
        }
        out += ")"
    }

    private static func dumpRange(_ range: CharacterRange, into out: inout PatternDumpOutput) {
        out += "("
        dumpChar32(range.begin, into: &out)
        out += ".."
        dumpChar32(range.end, into: &out)
        out += ")"
    }
}

// MARK: - The disassembly's op lines

extension YarrPatternModel {
    // The disassembly's line for op `opIndex` of a JIT compile's op list, as UTF-8, and the change in the dump's indent
    // level after it (YarrJITInfo::dumpFor's result).
    func disassemblyLine(_ op: borrowing YarrOp, opIndex: Int) -> (bytes: [UInt8], indentDelta: Int8) {
        var out = PatternDumpOutput()
        let index = String(opIndex)
        out += String(repeating: " ", count: max(0, 4 - index.count)) + index + ":"
        let name = op.op.disassemblyName
        let checkedOffset = "checked-offset:(\(op.checkedOffset))"
        let term = op.term.map { self[term: $0.alternative, $0.index] }
        switch op.op {
        case .term:
            guard let term else {
                preconditionFailure("a term op without its term")
            }
            out += "Term "
            dumpTermOp(term, checkedOffset, into: &out)
            out += op.isDeadCode ? " already handled\n" : "\n"
        case .bodyAlternativeBegin, .bodyAlternativeNext, .simpleNestedAlternativeNext, .stringListAlternativeNext,
            .nestedAlternativeNext:
            out += "\(name) minimum-size:(\(self[alternative: op.requiredAlternative].minimumSize)),\(checkedOffset)\n"
        case .simpleNestedAlternativeBegin, .stringListAlternativeBegin, .nestedAlternativeBegin:
            out += "\(name) minimum-size:(\(self[alternative: op.requiredAlternative].minimumSize)),\(checkedOffset)\n"
            return (out.bytes, 1)
        case .bodyAlternativeEnd, .matchFailed:
            out += "\(name) \(checkedOffset)\n"
        case .simpleNestedAlternativeEnd, .stringListAlternativeEnd, .nestedAlternativeEnd:
            out += "\(name) \(checkedOffset) "
            dumpQuantifier(requiredTerm(term), into: &out)
            out += "\n"
            return (out.bytes, -1)
        case .parenthesesSubpatternOnceBegin, .parenthesesSubpatternOnceEnd:
            let term = requiredTerm(term)
            out += "\(name) \(checkedOffset) "
            out += term.capture ? "capturing pattern #\(term.parentheses.subpatternId) " : "non-capturing "
            dumpQuantifier(term, into: &out)
            out += "\n"
        case .parenthesesSubpatternTerminalBegin, .parenthesesSubpatternTerminalEnd:
            let term = requiredTerm(term)
            out += "\(name) \(checkedOffset) "
            out += term.capture ? "capturing pattern #\(term.parentheses.subpatternId)\n" : "non-capturing\n"
        case .parenthesesSubpatternFixedCountBegin, .parenthesesSubpatternFixedCountEnd, .parenthesesSubpatternBegin,
            .parenthesesSubpatternEnd:
            let term = requiredTerm(term)
            out += "\(name) \(checkedOffset) "
            out += term.capture ? "capturing pattern #\(term.parentheses.subpatternId)" : "non-capturing"
            dumpQuantifier(term, into: &out)
            out += "\n"
        case .parentheticalAssertionBegin, .parentheticalAssertionEnd:
            out += "\(name)\(requiredTerm(term).invert ? " inverted" : "") \(checkedOffset)\n"
        }
        return (out.bytes, 0)
    }

    private func requiredTerm(_ term: PatternTerm?) -> PatternTerm {
        guard let term else {
            preconditionFailure("a group op without its term")
        }
        return term
    }

    // A term op's line after "Term ", without the dead code note.
    private func dumpTermOp(_ term: PatternTerm, _ checkedOffset: String, into out: inout PatternDumpOutput) {
        switch term.type {
        case .assertionBOL:
            out += "Assert BOL \(checkedOffset)"
        case .assertionEOL:
            out += "Assert EOL \(checkedOffset)"
        case .assertionBOI, .assertionEOI:
            out += term.type == .assertionBOI ? "Assert BOI " : "Assert EOI "
            out += "\(checkedOffset),with-line-terminator:(\(term.withOptionalLineTerminator ? 1 : 0))"
        case .numberedBackReference, .namedBackReference:
            out += term.type == .numberedBackReference ? "Numbered" : "Named"
            out += "BackReference pattern #\(term.backReferenceSubpatternId) \(checkedOffset)"
            dumpQuantifier(term, into: &out)
        case .patternCharacter:
            out += "PatternCharacter \(checkedOffset) "
            dumpChar32(term.patternCharacter, into: &out)
            if term.ignoreCase {
                out += "ignore case "
            }
            dumpQuantifier(term, into: &out)
        case .characterClass:
            out += "PatternCharacterClass \(checkedOffset) "
            if term.invert {
                out += "not "
            }
            dumpCharacterClass(term.characterClass, into: &out)
            dumpQuantifier(term, into: &out)
        case .assertionWordBoundary:
            out += term.invert ? "non-word boundary \(checkedOffset)" : "word boundary \(checkedOffset)"
        case .dotStarEnclosure:
            out += ".* enclosure \(checkedOffset)"
        case .numberedForwardReference, .namedForwardReference:
            out += term.type == .numberedForwardReference ? "Numbered" : "Named"
            out += "ForwardReference \(checkedOffset)"
        case .parenthesesSubpattern, .parentheticalAssertion:
            preconditionFailure("a group is no term op")
        }
    }
}

private func indentForNestingLevel(_ nestingDepth: UInt32, into out: inout PatternDumpOutput) {
    out += "    "
    out += String(repeating: "  ", count: Int(nestingDepth))
}

// The dump's bytes: text as UTF-8, and a Latin-1 character as printf's %c prints it, as one byte.
struct PatternDumpOutput {
    var bytes: [UInt8] = []

    static func += (out: inout PatternDumpOutput, text: String) {
        out.bytes.append(contentsOf: text.utf8)
    }
}

private func dumpChar32(_ c: UInt32, into out: inout PatternDumpOutput) {
    if c >= 0x20 && c <= 0xff {
        out += "'"
        out.bytes.append(UInt8(c))
        out += "'"
    } else {
        let hex = String(c, radix: 16)
        out += "0x" + String(repeating: "0", count: max(0, 4 - hex.count)) + hex
    }
}
