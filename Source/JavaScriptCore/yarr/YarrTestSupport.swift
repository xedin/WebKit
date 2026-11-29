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

// MARK: - Testing: the parsed model against a fresh parse

// yarrCompilePatternForTesting: what the reused-vs-fresh check (YarrJITTestEntries.cpp's
// yarrKeptPatternMatchesFreshForTesting) compares: the ErrorCode, and without an error the creation's words
// (yarrAppendCreationMetadata, named groups sorted by name), the dump's byte count and bytes four to a word, and the
// other scalars. The dump prints every term and character class list, so the class tables (functions of those lists)
// are not repeated, and the first-character bitmap is left out because it is computed from the characters, not from
// the model. Given a creation's YarrKeptPattern, the model is the kept one when its takeModel gives it, and two last
// words follow: the model's executionMode, and 1 if it was reused, 0 if parsed.
private func yarrCompilePatternForTesting<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ characters: Span<CodeUnit>,
    patternString: String,
    flags: UInt32,
    executionMode: UInt8,
    allowRegExpBufferBoundaries: Bool,
    keptPattern: YarrKeptPattern?
) -> JSC.Yarr.YarrCompiledWords {
    var error = YarrErrorCode.noError
    guard let mode = ExecutionMode(rawValue: executionMode) else {
        preconditionFailure()
    }
    var reused = false
    let pattern = yarrKeptModelOrParse(
        keptPattern,
        characters,
        flags: flags,
        executionMode: mode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        error: &error,
        reused: &reused
    )
    var result = JSC.Yarr.YarrCompiledWords()
    if error == YarrErrorCode.noError {
        yarrAppendCreationMetadata(pattern, into: &result, sortingNames: true)
        result.append(countedBytes: pattern.dump(patternString: patternString))
        result.push_back(pattern.endAnchoredFixedSize)
        result.push_back(pattern.initialStartValueFrameLocation)
        result.push_back(pattern.maxParenContextFrameSize)
        let bits: [Bool] = [
            pattern.containsBackreferences, pattern.containsBOL, pattern.containsLookbehinds,
            pattern.containsUnsignedLengthPattern, pattern.containsModifiers, pattern.hasCopiedParenSubexpressions,
            pattern.hasNamedCaptureGroups, pattern.saveInitialStartValue,
        ]
        result.push_back(bits.enumerated().reduce(0) { $0 | ($1.element ? 1 << UInt32($1.offset) : 0) })
        result.push_back(UInt32(pattern.duplicateNamedGroupForSubpatternId.count))
        for id in pattern.duplicateNamedGroupForSubpatternId {
            result.push_back(id)
        }
    } else {
        result.push_back(error)
    }
    if keptPattern != nil {
        result.push_back(UInt32(pattern.executionMode.rawValue))
        result.push_back(reused ? 1 : 0)
    }
    return result
}

// The characters are the caller's StringView's, kept alive and unchanged for the call by its string; no reference to
// them outlives the call.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrCompilePattern8ForTesting(
    _ pattern: JSC.Yarr.YarrSubject8,
    _ flags: UInt32,
    _ executionMode: UInt8,
    _ allowRegExpBufferBoundaries: Bool,
    _ keptPattern: YarrKeptPattern?
) -> JSC.Yarr.YarrCompiledWords {
    let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern)
    return yarrCompilePatternForTesting(
        characters,
        patternString: String(patternCharacters: characters),
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        keptPattern: keptPattern
    )
}

@_expose(Cxx)
func yarrCompilePattern16ForTesting(
    _ pattern: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ executionMode: UInt8,
    _ allowRegExpBufferBoundaries: Bool,
    _ keptPattern: YarrKeptPattern?
) -> JSC.Yarr.YarrCompiledWords {
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern)
    return yarrCompilePatternForTesting(
        characters,
        patternString: String(patternCharacters: characters),
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        keptPattern: keptPattern
    )
}
