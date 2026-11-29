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

// MARK: - The creation entry

// yarrCreationMetadata: what RegExp::finishCreation reads of a pattern (RegExp::parseForMetadata), from the pattern
// constructor's model in IncludeSubpatterns mode: the ErrorCode, and without an error the scalars, the SpecificPattern
// and, only when the pattern has an atom or capture group names, their words (yarrAppendCreationStrings), so that most
// creations allocate none. Keeps the model in `keptPattern`, the creation's empty YarrKeptPattern, for the RegExp's
// first compile; after an error nothing is kept.
private func yarrCreationMetadata<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ characters: Span<CodeUnit>,
    flags: UInt32,
    allowRegExpBufferBoundaries: Bool,
    keepInto keptPattern: YarrKeptPattern
) -> JSC.Yarr.YarrCreationScalars {
    var result = JSC.Yarr.YarrCreationScalars()
    var error = YarrErrorCode.noError
    let pattern = yarrCompilePattern(
        characters,
        flags: flags,
        executionMode: .includeSubpatterns,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        spareColumnsMaximumBytes: yarrKeptSpareColumnsMaximumBytes(patternLength: characters.count),
        error: &error
    )
    result.scalars.errorCode = error
    guard error == YarrErrorCode.noError else {
        pattern.finish()
        return result
    }
    result.scalars.numSubpatterns = pattern.numSubpatterns
    result.scalars.numDuplicateNamedCaptureGroups = pattern.numDuplicateNamedCaptureGroups
    result.scalars.containsUnsignedLengthPattern = pattern.containsUnsignedLengthPattern
    result.scalars.minimumSize = pattern[disjunction: YarrPatternModel.body].minimumSize
    result.specificPattern = UInt32(pattern.specificPattern.rawValue)
    if pattern.atom.count != 0 || !pattern.captureGroupNames.isEmpty {
        yarrAppendCreationStrings(pattern, into: &result.words)
    }
    keptPattern.keep(pattern, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries)
    return result
}

// The creation's scalars for `pattern`, parsed without an error, as words appended to `result`: the ErrorCode
// (NoError), numSubpatterns, numDuplicateNamedCaptureGroups, the SpecificPattern, containsUnsignedLengthPattern and the
// body's minimum size, then yarrAppendCreationStrings's words. For the test driver (YarrTestSupport.swift), which
// appends its own fields after them and sorts the named groups by name so that two models' words compare equal
// whatever their dictionaries' order.
func yarrAppendCreationMetadata(
    _ pattern: borrowing YarrPatternModel,
    into result: inout JSC.Yarr.YarrCompiledWords,
    sortingNames: Bool
) {
    result.push_back(YarrErrorCode.noError)
    result.push_back(pattern.numSubpatterns)
    result.push_back(pattern.numDuplicateNamedCaptureGroups)
    result.push_back(UInt32(pattern.specificPattern.rawValue))
    result.push_back(pattern.containsUnsignedLengthPattern ? 1 : 0)
    result.push_back(pattern[disjunction: YarrPatternModel.body].minimumSize)
    yarrAppendCreationStrings(pattern, into: &result, sortingNames: sortingNames)
}

// The atom (its length and characters, length 0 for none), the capture group names (their count, then each as its
// length and characters, length 0 for a group with none: a name is never empty), and the named groups (their count,
// then each one's indices' count and values; its name is the capture group name of its first subpattern), appended to
// `result`. decodeCreationMetadata() in YarrPattern.cpp reads them in this order, and needs the names before the named
// groups: it takes each group's name from them. yarrCreationMetadata returns the scalars beside these words, in
// YarrCreationScalars.
private func yarrAppendCreationStrings(
    _ pattern: borrowing YarrPatternModel,
    into result: inout JSC.Yarr.YarrCompiledWords,
    sortingNames: Bool = false
) {
    // The words' exact count, so that a creation's vector is allocated once: the atom with its length, the names with
    // their count and lengths, the named groups with their count and index counts.
    var wordCount = (1 + pattern.atom.count) + (1 + pattern.captureGroupNames.count) + 1
    for name in pattern.captureGroupNames {
        wordCount += name?.count ?? 0
    }
    for (_, indices) in pattern.namedGroupToParenIndices {
        wordCount += 1 + indices.count
    }
    let first = Int(result.size())
    result.reserve(UInt(first + wordCount))
    result.append(countedUnits: pattern.atom.span)
    result.push_back(UInt32(pattern.captureGroupNames.count))
    for name in pattern.captureGroupNames {
        if let name {
            result.append(countedUnits: name.span)
        } else {
            result.push_back(0) // length 0 for a group with none
        }
    }
    result.push_back(UInt32(pattern.namedGroupToParenIndices.count))
    if sortingNames {
        for (name, indices) in pattern.namedGroupToParenIndices.sorted(by: { $0.key.lexicographicallyPrecedes($1.key) }) {
            result.append(namedGroup: name, indices, captureGroupNames: pattern.captureGroupNames)
        }
    } else {
        for (name, indices) in pattern.namedGroupToParenIndices {
            result.append(namedGroup: name, indices, captureGroupNames: pattern.captureGroupNames)
        }
    }
    assert(Int(result.size()) == first + wordCount)
}

// MARK: - Words for C++

extension JSC.Yarr.YarrCompiledWords {
    // `units` as its count, then one word per unit.
    mutating func append(countedUnits units: Span<UInt16>) {
        push_back(UInt32(units.count))
        for index in units.indices {
            push_back(UInt32(units[index]))
        }
    }

    // A named group: its paren indices' count and values. The decoder takes its name from the capture group names, at
    // its first subpattern: indices[0] for a single group, indices[1] for a duplicate one.
    mutating func append(namedGroup name: YarrGroupName, _ indices: [UInt32], captureGroupNames: [YarrGroupName?]) {
        assert(indices.count == 1 || indices.count > 2)
        assert(captureGroupNames[Int(indices[indices.count == 1 ? 0 : 1])] == name)
        push_back(UInt32(indices.count))
        for index in indices {
            push_back(index)
        }
    }

    // `bytes` as its count, then the bytes four to a word, the last word zero-padded.
    mutating func append(countedBytes bytes: [UInt8]) {
        push_back(UInt32(bytes.count))
        var word: UInt32 = 0
        for (i, byte) in bytes.enumerated() {
            word |= UInt32(byte) << (8 * UInt32(i % 4))
            if i % 4 == 3 {
                push_back(word)
                word = 0
            }
        }
        if bytes.count % 4 != 0 {
            push_back(word)
        }
    }
}

// The characters are the caller's pattern string, immutable for the call: its StringImpl keeps them alive and
// unchanged; every value is a valid character, and no reference to them outlives the call.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrCreationMetadata8(
    _ pattern: JSC.Yarr.YarrSubject8,
    _ flags: UInt32,
    _ allowRegExpBufferBoundaries: Bool,
    _ keptPattern: YarrKeptPattern
) -> JSC.Yarr.YarrCreationScalars {
    let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern)
    return yarrCreationMetadata(
        characters,
        flags: flags,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        keepInto: keptPattern
    )
}

@_expose(Cxx)
func yarrCreationMetadata16(
    _ pattern: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ allowRegExpBufferBoundaries: Bool,
    _ keptPattern: YarrKeptPattern
) -> JSC.Yarr.YarrCreationScalars {
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern)
    return yarrCreationMetadata(
        characters,
        flags: flags,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        keepInto: keptPattern
    )
}
