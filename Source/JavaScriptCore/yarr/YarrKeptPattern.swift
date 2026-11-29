// Copyright (C) 2026 Apple Inc. All rights reserved.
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

internal import CxxStdlib
internal import JSCSwiftBoundary
import Synchronization

// The model `keptPattern` keeps for these characters and flags when its takeModel gives it (`reused` set), else a parse
// of `characters`, whose ErrorCode is `error`.
func yarrKeptModelOrParse<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ keptPattern: YarrKeptPattern?,
    _ characters: Span<CodeUnit>,
    flags: UInt32,
    executionMode: ExecutionMode,
    allowRegExpBufferBoundaries: Bool,
    error: inout UInt32,
    reused: inout Bool
) -> YarrPatternModel {
    if let keptPattern,
        let model = keptPattern.takeModel(
            for: executionMode,
            flags: flags,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries
        )
    {
        reused = true
        return model
    }
    return yarrCompilePattern(
        characters,
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        error: &error
    )
}

// yarrKeptModelOrParse for a caller that does not ask whether the model was reused.
func yarrKeptModelOrParse<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ keptPattern: YarrKeptPattern?,
    _ characters: Span<CodeUnit>,
    flags: UInt32,
    executionMode: ExecutionMode,
    allowRegExpBufferBoundaries: Bool,
    error: inout UInt32
) -> YarrPatternModel {
    var reused = false
    return yarrKeptModelOrParse(
        keptPattern,
        characters,
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        error: &error,
        reused: &reused
    )
}

// A pattern model kept for a later use, in one of two roles. A RegExp's creation model, kept for its first compile so
// that the compile does not parse the pattern again: RegExp::m_keptPattern holds it from finishCreation until the
// first compile in any mode, deleteCode or ~RegExp, whichever comes first. The RegExp's cellLock orders every access,
// and it never goes to another thread. keep(_:allowRegExpBufferBoundaries:) fills it once, at creation, and
// takeModel(for:flags:allowRegExpBufferBoundaries:) empties it; a failed IncludeSubpatterns JIT compile fills it again
// with its model (keepFailedCompileModel), for the byte compile RegExp::compile falls back to. Or a YarrPattern's
// model (YarrPattern::m_model), filled by parse(...) and emptied by byteCompile(_:) or by a compile that takes it (a
// YarrPattern's model handed to jitCompile).
// The two roles are one type because the JIT entry takes the model's holder from C++, which cannot name a Swift
// ~Copyable model, and both a RegExp's creation and a YarrPattern hand it the model they hold.
@_expose(Cxx)
final class YarrKeptPattern {
    private var kept: YarrKeptModel?

    @_expose(Cxx)
    init() {}

    // A model nothing took gives its columns to the next parse (finish()), as a JIT compile's model does.
    deinit {
        if let kept = kept.take() {
            kept.model.finish()
        }
    }

    // Keeps `model`, an IncludeSubpatterns model built with `allowRegExpBufferBoundaries`. Nothing is kept when the
    // model does not fit in yarrKeptBudget, and the first compile then parses again.
    func keep(_ model: consuming YarrPatternModel, allowRegExpBufferBoundaries: Bool) {
        guard let charge = YarrKeptCharge.charge(yarrKeptModelBytes(model)) else {
            model.finish()
            return
        }
        let modeInvariant = model.modeInvariant
        kept = YarrKeptModel(
            model: model,
            charge: charge,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
            modeInvariant: modeInvariant
        )
    }

    // Keeps the model of a JIT compile that failed, for the byte compile its caller falls back to (YarrJITGenerator's
    // finish). Not charged: that byte compile takes it next.
    func keepFailedCompileModel(_ model: consuming YarrPatternModel, allowRegExpBufferBoundaries: Bool) {
        kept = YarrKeptModel(model: model, charge: nil, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries, modeInvariant: false)
    }

    // The parsed model, for a compile in `executionMode` with `allowRegExpBufferBoundaries`, when it is the model that
    // compile would build: the compile's mode is the model's (a creation's is IncludeSubpatterns, a YarrPattern's its
    // own) or the model is mode invariant, and the buffer boundaries option is the one it was built with. Its
    // executionMode is then the compile's. Otherwise nil. Either way nothing is kept afterwards, and a charged model's
    // bytes are back in the budget. Precondition: the compile's pattern is the one the model was parsed from (C++ pairs
    // them: RegExp::m_keptPattern is its own pattern's); its flags are checked, the characters are not.
    func takeModel(
        for executionMode: ExecutionMode,
        flags: UInt32,
        allowRegExpBufferBoundaries: Bool
    ) -> YarrPatternModel? {
        guard let kept = kept.take() else {
            return nil
        }
        precondition(kept.model.flags == flags)
        guard
            kept.allowRegExpBufferBoundaries == allowRegExpBufferBoundaries
                && (executionMode == kept.model.executionMode || kept.modeInvariant)
        else {
            kept.model.finish()
            return nil
        }
        var model = kept.model
        model.executionMode = executionMode
        return model
    }

    // Parses `characters`, or takes the model out of `creation` when
    // takeModel(for:flags:allowRegExpBufferBoundaries:) gives it for `executionMode`. Returns the ErrorCode and,
    // without an error, the scalars YarrPattern reads. After an error nothing is held. C++ calls it through
    // yarrParseKeptPattern.
    fileprivate func parse<CodeUnit: FixedWidthInteger & UnsignedInteger>(
        _ characters: Span<CodeUnit>,
        flags: UInt32,
        executionMode: ExecutionMode,
        allowRegExpBufferBoundaries: Bool,
        creation: YarrKeptPattern
    ) -> JSC.Yarr.YarrParsedPatternScalars {
        var error = YarrErrorCode.noError
        let pattern = yarrKeptModelOrParse(
            creation,
            characters,
            flags: flags,
            executionMode: executionMode,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
            error: &error
        )
        guard error == YarrErrorCode.noError else {
            pattern.finish()
            return JSC.Yarr.YarrParsedPatternScalars(
                errorCode: error,
                numSubpatterns: 0,
                numDuplicateNamedCaptureGroups: 0,
                containsUnsignedLengthPattern: false,
                minimumSize: 0
            )
        }
        let scalars = JSC.Yarr.YarrParsedPatternScalars(
            errorCode: error,
            numSubpatterns: pattern.numSubpatterns,
            numDuplicateNamedCaptureGroups: pattern.numDuplicateNamedCaptureGroups,
            containsUnsignedLengthPattern: pattern.containsUnsignedLengthPattern,
            minimumSize: pattern[disjunction: YarrPatternModel.body].minimumSize
        )
        kept = YarrKeptModel(
            model: consume pattern,
            charge: nil,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
            modeInvariant: false
        )
        return scalars
    }

    // The pattern dump for the parsed model, whose pattern string is `characters`: its byte count, then its
    // bytes four to a word. C++ calls it through yarrDumpKeptPattern.
    fileprivate func dump<CodeUnit: FixedWidthInteger & UnsignedInteger>(
        _ characters: Span<CodeUnit>
    ) -> JSC.Yarr.YarrCompiledWords {
        guard let held = kept.take() else {
            preconditionFailure()
        }
        let dump = held.model.dump(patternString: String(patternCharacters: characters))
        kept = consume held
        var result = JSC.Yarr.YarrCompiledWords()
        result.append(countedBytes: dump)
        return result
    }

    /// Compiles the model to bytecode (byteCompile() in YarrInterpreter.cpp) and takes it out.
    ///
    /// A YarrPattern is compiled once. Returns what yarrByteCompileModel returns.
    @_expose(Cxx)
    func byteCompile(_ dump: Bool) -> JSC.Yarr.YarrCompiledWords {
        guard let held = kept.take() else {
            preconditionFailure()
        }
        return yarrByteCompileModel(held.model, dump: dump)
    }
}

// YarrKeptPattern.parse for C++: the characters of `pattern8` when `is8Bit` and of `pattern16` otherwise. A top-level
// function, since only a function's parameter can be made a Span from a std::span. The characters are the caller's
// StringView's, kept alive and unchanged for the call by its string; Swift keeps no reference to them.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrParseKeptPattern(
    _ keptPattern: YarrKeptPattern,
    _ is8Bit: Bool,
    _ pattern8: JSC.Yarr.YarrSubject8,
    _ pattern16: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ executionMode: UInt8,
    _ allowRegExpBufferBoundaries: Bool,
    _ creation: YarrKeptPattern
) -> JSC.Yarr.YarrParsedPatternScalars {
    guard let executionMode = ExecutionMode(rawValue: executionMode) else {
        preconditionFailure()
    }
    if is8Bit {
        let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern8)
        return keptPattern.parse(
            characters,
            flags: flags,
            executionMode: executionMode,
            allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
            creation: creation
        )
    }
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern16)
    return keptPattern.parse(
        characters,
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        creation: creation
    )
}

// YarrKeptPattern.dump for C++, whose pattern string is `pattern8` when `is8Bit` and `pattern16` otherwise; a
// top-level function for the same reason.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrDumpKeptPattern(
    _ keptPattern: YarrKeptPattern,
    _ is8Bit: Bool,
    _ pattern8: JSC.Yarr.YarrSubject8,
    _ pattern16: JSC.Yarr.YarrSubject16
) -> JSC.Yarr.YarrCompiledWords {
    if is8Bit {
        let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern8)
        return keptPattern.dump(characters)
    }
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern16)
    return keptPattern.dump(characters)
}

// The parsed model and what decides its reuse: the Options::useRegExpBufferBoundaries() value the creation parsed with,
// and whether the model is the one a MatchOnly compile builds too (YarrPatternModel.modeInvariant). The charge returns
// the model's bytes to the budget when the parsed model dies, on every path. A YarrPattern's model has no charge: the
// YarrPattern lives for the call that compiles it.
private struct YarrKeptModel: ~Copyable {
    var model: YarrPatternModel
    let charge: YarrKeptCharge?
    let allowRegExpBufferBoundaries: Bool
    let modeInvariant: Bool
}

// The bytes of the creation models kept in the process, never above yarrKeptBudget. It publishes no data, so relaxed.
private let yarrKeptBytes = Atomic<Int>(0)
// The most bytes the kept creation models may hold at once.
private let yarrKeptBudget = 64 * 1024

// The largest spare column set a creation parse takes, since keep(_:allowRegExpBufferBoundaries:) charges the model by
// its capacity: half of yarrKeptBudget, or twice what the parse reserves for a longer pattern.
func yarrKeptSpareColumnsMaximumBytes(patternLength: Int) -> Int {
    max(yarrKeptBudget / 2, 2 * YarrPatternModel.reservedColumnsBytes(patternLength: patternLength))
}

private struct YarrKeptCharge: ~Copyable {
    let bytes: Int

    // Charges `bytes` to the budget, or returns nil when that would take it past yarrKeptBudget. A compare-exchange, so
    // concurrent creators on several VMs never overshoot.
    static func charge(_ bytes: Int) -> YarrKeptCharge? {
        var current = yarrKeptBytes.load(ordering: .relaxed)
        while current + bytes <= yarrKeptBudget {
            let (exchanged, original) = yarrKeptBytes.compareExchange(
                expected: current,
                desired: current + bytes,
                ordering: .relaxed
            )
            if exchanged {
                return YarrKeptCharge(bytes: bytes)
            }
            current = original
        }
        return nil
    }

    deinit {
        yarrKeptBytes.subtract(bytes, ordering: .relaxed)
    }
}

// The heap bytes the model holds, from its buffers' capacities.
private func yarrKeptModelBytes(_ model: borrowing YarrPatternModel) -> Int {
    var bytes = model.disjunctions.capacity * MemoryLayout<PatternDisjunction>.stride
    bytes += model.alternativeColumn.capacity * MemoryLayout<PatternAlternative>.stride
    bytes += model.termColumn.capacity * MemoryLayout<PatternTerm>.stride
    bytes += model.characterClasses.capacity * MemoryLayout<CharacterClass>.stride
    bytes += model.characterClassPool.matches.capacity * MemoryLayout<UInt32>.stride
    bytes += model.characterClassPool.ranges.capacity * MemoryLayout<CharacterRange>.stride
    bytes += model.characterClassPool.strings.capacity * MemoryLayout<CharacterClassSlice>.stride
    bytes += model.characterClassPool.stringCharacters.capacity * MemoryLayout<UInt32>.stride
    bytes += model.characterClassPool.latin1Tables.capacity
    bytes += model.atom.capacity * MemoryLayout<UInt16>.stride
    guard let rareData = model.rareData else {
        return bytes
    }
    bytes += rareData.duplicateNamedGroupForSubpatternId.capacity * MemoryLayout<UInt32>.stride
    bytes += rareData.captureGroupNames.capacity * MemoryLayout<YarrGroupName?>.stride
    for name in rareData.captureGroupNames {
        bytes += (name?.capacity ?? 0) * MemoryLayout<UInt16>.stride
    }
    bytes += rareData.namedGroupToParenIndices.capacity * (MemoryLayout<YarrGroupName>.stride + MemoryLayout<[UInt32]>.stride)
    for (name, indices) in rareData.namedGroupToParenIndices {
        bytes += name.capacity * MemoryLayout<UInt16>.stride + indices.capacity * MemoryLayout<UInt32>.stride
    }
    bytes += rareData.unicodePropertiesCached.capacity * (MemoryLayout<UInt32>.stride + MemoryLayout<Int>.stride)
    return bytes
}

// The bytes the kept creation models hold now, process-wide, for the tests of the budget and of every release path
// (TestWebKitAPI's YarrKeptPattern tests).
@_expose(Cxx)
func yarrKeptBytesForTesting() -> Int {
    yarrKeptBytes.load(ordering: .relaxed)
}
