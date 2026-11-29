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

// MARK: - The first-character bitmap

private struct FirstCharacterBitmapBuilder: ~Copyable {
    let pattern: YarrPatternModel
    var bitmap = CharacterBitSet(bitCount: 256)
    var gaveUp = false

    init(_ pattern: consuming YarrPatternModel) {
        self.pattern = pattern
    }

    mutating func build() -> Bool {
        addDisjunction(YarrPatternModel.body, depth: 0)
        return !gaveUp
    }

    private mutating func setBit(_ c: UInt32) {
        if c <= 0xff {
            bitmap.set(c)
        }
    }

    // Collects X's Latin-1 members into `target`, each entry clamped to 0..0xff. Returns false, collecting nothing,
    // for the any-character class or a class with strings, which give up the build.
    private static func collectLatin1Members(_ characterClass: borrowing CharacterClassView, into target: inout CharacterBitSet) -> Bool {
        if characterClass.anyCharacter || characterClass.hasStrings {
            return false
        }
        for index in characterClass.matches8.indices {
            let c = characterClass.matches8[index]
            assert(c <= 0xff)
            if c <= 0xff {
                target.set(c)
            }
        }
        for index in characterClass.ranges8.indices {
            let range = characterClass.ranges8[index]
            assert(range.begin <= 0xff)
            let end = min(range.end, 0xff)
            if range.begin <= end {
                for c in range.begin...end {
                    target.set(c)
                }
            }
        }
        return true
    }

    private mutating func addCharacterClass(_ characterClass: CharacterClass) {
        var members = CharacterBitSet(bitCount: 256)
        guard Self.collectLatin1Members(pattern[classView: characterClass], into: &members) else {
            gaveUp = true
            return
        }
        bitmap.merge(members)
    }

    private mutating func addInvertedCharacterClass(_ characterClass: CharacterClass) {
        // For an 8-bit subject, [^X] matches byte c iff c is not in X. matches8/ranges8 fully
        // describe X's Latin-1 membership even when the class also has a `table`, so the complement
        // over 0..0xff is a sound filter.
        var positive = CharacterBitSet(bitCount: 256)
        guard Self.collectLatin1Members(pattern[classView: characterClass], into: &positive) else {
            gaveUp = true
            return
        }
        positive.invert()
        bitmap.merge(positive)
    }

    // Returns true when the term definitely consumes >= 1 character, so it fully determines the
    // first character and scanning can stop.
    private mutating func addTerm(_ term: PatternTerm, depth: UInt32) -> Bool {
        if gaveUp {
            return false
        }
        if term.matchDirection == .backward {
            gaveUp = true
            return false
        }

        switch term.type {
        case .assertionBOL, .assertionEOL, .assertionBOI, .assertionEOI, .assertionWordBoundary, .parentheticalAssertion:
            return false
        case .patternCharacter:
            // A case-insensitive literal is always ASCII-alpha here (non-ASCII case-folding characters become character
            // classes).
            if term.ignoreCase && isASCIIAlpha(term.patternCharacter) {
                setBit(toASCIIUpper(term.patternCharacter))
                setBit(toASCIILower(term.patternCharacter))
            } else {
                setBit(term.patternCharacter)
            }
            return term.quantityMinCount > 0
        case .characterClass:
            // Classes are already case-folded at construction.
            let characterClass = pattern[characterClass: term.characterClass]
            if term.invert {
                addInvertedCharacterClass(characterClass)
            } else {
                addCharacterClass(characterClass)
            }
            return term.quantityMinCount > 0
        case .parenthesesSubpattern:
            if depth > 8 {
                gaveUp = true
                return false
            }
            addDisjunction(term.parentheses.disjunction, depth: depth + 1)
            return term.quantityMinCount > 0 && pattern[disjunction: term.parentheses.disjunction].minimumSize >= 1
        case .numberedBackReference, .namedBackReference, .numberedForwardReference, .namedForwardReference, .dotStarEnclosure:
            gaveUp = true
            return false
        }
    }

    // Returns true when the alternative definitely consumes >= 1 character. A false return with
    // `gaveUp` unset means the alternative can complete without consuming anything (matches empty).
    private mutating func addAlternative(_ alternative: PatternAlternativeIndex, depth: UInt32) -> Bool {
        var consumes = false
        for i in 0..<pattern.termCount(of: alternative) {
            let term = pattern[term: alternative, i]
            if consumes {
                // The first character is already pinned down, so no later term can add to the
                // bitmap - with one exception. A DotStarEnclosure is the residue left behind by
                // optimizeDotStarWrappedExpressions(), which DELETED a leading `^` and `.*` from
                // this alternative. The surviving first term is therefore not where the match
                // begins, so the bitmap we just built is a lie.
                if term.type == .dotStarEnclosure {
                    gaveUp = true
                    return false
                }
                continue
            }
            consumes = addTerm(term, depth: depth)
            if gaveUp {
                return false
            }
        }
        return consumes
    }

    private mutating func addDisjunction(_ disjunction: Int, depth: UInt32) {
        for i in 0..<pattern.alternativeCount(of: disjunction) {
            let consumes = addAlternative(PatternAlternativeIndex(disjunction: disjunction, alternative: i), depth: depth)
            if gaveUp {
                return
            }
            // A top-level alternative that can complete without consuming any character means the
            // pattern can match empty at position 0, so no first-character filter is sound. Nested
            // paren disjunctions are allowed to match empty; the enclosing paren term's own
            // `consumes` flag decides whether it contributes a guaranteed character.
            if depth == 0 && !consumes {
                gaveUp = true
                return
            }
        }
    }
}

// Computes the Latin-1 first-character fast-fail bitmap for a pattern. The bitmap content is the
// same in every mode; only the precondition on where it may be applied differs, and that is
// selected from the flags here.
private func yarrComputeFirstCharacterBitmap<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ patternString: Span<CodeUnit>,
    flags: UInt32,
    allowRegExpBufferBoundaries: Bool
) -> CharacterBitSet? {
    var error = YarrErrorCode.noError
    let pattern = yarrCompilePattern(
        patternString,
        flags: flags,
        executionMode: .includeSubpatterns,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        error: &error
    )
    guard error == YarrErrorCode.noError, pattern.disjunctionCount != 0 else {
        return nil
    }
    if !pattern.sticky {
        if pattern.global || pattern.containsModifiers {
            return nil
        }
        // Check the leading term rather than the alternative's `startsWithBOL`: the parser sets
        // that flag optimistically and recomputeStartsWithBOL() corrects it, but here an over-eager
        // flag is a wrong answer rather than a lost optimization. \A anchors at the start of input
        // regardless of the multiline flag, whereas a multiline ^ can also match after a line terminator.
        for i in 0..<pattern.alternativeCount(of: YarrPatternModel.body) {
            let alternative = PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: i)
            guard pattern.termCount(of: alternative) != 0 else {
                return nil
            }
            let firstTerm = pattern[term: alternative, 0]
            if (firstTerm.type != .assertionBOI && (firstTerm.type != .assertionBOL || firstTerm.multiline))
                || firstTerm.matchDirection != .forward
            {
                return nil
            }
        }
    }
    var builder = FirstCharacterBitmapBuilder(pattern)
    guard builder.build() else {
        return nil
    }
    return builder.bitmap
}

private func firstCharacterBitmapResult(_ bitmap: CharacterBitSet?) -> JSC.Yarr.YarrFirstCharacterBitmap {
    guard let bitmap else {
        return JSC.Yarr.YarrFirstCharacterBitmap(hasBitmap: false, word0: 0, word1: 0, word2: 0, word3: 0)
    }
    return JSC.Yarr.YarrFirstCharacterBitmap(
        hasBitmap: true,
        word0: bitmap.words[0],
        word1: bitmap.words[1],
        word2: bitmap.words[2],
        word3: bitmap.words[3]
    )
}

// The characters are the caller's StringView's, kept alive and unchanged for the call by its string; no reference to
// them outlives the call.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrComputeFirstCharacterBitmap8(
    _ pattern: JSC.Yarr.YarrSubject8,
    _ flags: UInt32,
    _ allowRegExpBufferBoundaries: Bool
) -> JSC.Yarr.YarrFirstCharacterBitmap {
    let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern)
    return firstCharacterBitmapResult(
        yarrComputeFirstCharacterBitmap(characters, flags: flags, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
    )
}

@_expose(Cxx)
func yarrComputeFirstCharacterBitmap16(
    _ pattern: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ allowRegExpBufferBoundaries: Bool
) -> JSC.Yarr.YarrFirstCharacterBitmap {
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern)
    return firstCharacterBitmapResult(
        yarrComputeFirstCharacterBitmap(characters, flags: flags, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
    )
}
