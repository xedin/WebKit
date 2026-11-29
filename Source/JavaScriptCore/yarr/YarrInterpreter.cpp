/*
 * Copyright (C) 2009-2026 Apple Inc. All rights reserved.
 * Copyright (C) 2010 Peter Varga (pvarga@inf.u-szeged.hu), University of Szeged
 *
 * Redistribution and use in source and binary forms, with or without
 * modification, are permitted provided that the following conditions
 * are met:
 * 1. Redistributions of source code must retain the above copyright
 *    notice, this list of conditions and the following disclaimer.
 * 2. Redistributions in binary form must reproduce the above copyright
 *    notice, this list of conditions and the following disclaimer in the
 *    documentation and/or other materials provided with the distribution.
 *
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
 * EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
 * IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
 * CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
 * EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
 * PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
 * PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
 * OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
 */

#include "config.h"
#include "YarrInterpreter.h"

#include "JSCSwiftInlines.h"
#include "Options.h"
#include "YarrCanonicalize.h"
#include "YarrInterpreterSwiftTypes.h"
#include <wtf/DataLog.h>
#include <wtf/StackBounds.h>
#include <wtf/StdLibExtras.h>
#include <wtf/TZoneMallocInlines.h>
#include <wtf/Threading.h>

namespace JSC { namespace Yarr {

WTF_MAKE_TZONE_ALLOCATED_IMPL(BytecodePattern);

// The values of YarrPattern.swift's shared constants, which YarrByteCompiler.swift and YarrInterpreterMatcher.swift
// use; the flags, error codes, match directions and quantifyInfinite are pinned in YarrSyntaxChecker.cpp.
static_assert(static_cast<unsigned>(QuantifierType::FixedCount) == 0 && static_cast<unsigned>(QuantifierType::Greedy) == 1 && static_cast<unsigned>(QuantifierType::NonGreedy) == 2);
static_assert(offsetNoMatch == std::numeric_limits<uint32_t>::max() && matchLimit == 100'000'000);
// YarrPattern.swift's YarrStackSpaceForBackTrackInfo, SpecificPattern and ExecutionMode.
static_assert(YarrStackSpaceForBackTrackInfoParenthesesOnce == 2 && YarrStackSpaceForBackTrackInfoParenthesesTerminal == 2 && YarrStackSpaceForBackTrackInfoParentheticalAssertion == 1);
static_assert(YarrStackSpaceForBackTrackInfoPatternCharacter == 2 && YarrStackSpaceForBackTrackInfoCharacterClass == 2 && YarrStackSpaceForBackTrackInfoBackReference == 3);
static_assert(YarrStackSpaceForBackTrackInfoAlternative == 1 && YarrStackSpaceForBackTrackInfoParentheses == 4 && YarrStackSpaceForDotStarEnclosure == 1);
static_assert(!static_cast<unsigned>(SpecificPattern::None) && static_cast<unsigned>(SpecificPattern::Atom) == 1 && static_cast<unsigned>(SpecificPattern::LeadingSpacesStar) == 2 && static_cast<unsigned>(SpecificPattern::LeadingSpacesPlus) == 3);
static_assert(static_cast<unsigned>(SpecificPattern::TrailingSpacesStar) == 4 && static_cast<unsigned>(SpecificPattern::TrailingSpacesPlus) == 5 && static_cast<unsigned>(SpecificPattern::Newlines) == 6 && static_cast<unsigned>(SpecificPattern::OptionalCRThenLF) == 7);
static_assert(!static_cast<unsigned>(ExecutionMode::MatchOnly) && static_cast<unsigned>(ExecutionMode::IncludeSubpatterns) == 1 && static_cast<unsigned>(ExecutionMode::InlineTest) == 2);

std::unique_ptr<BytecodePattern> byteCompile(YarrPattern& pattern, ErrorCode& errorCode)
{
    auto compiled = pattern.m_model->byteCompile(Options::dumpCompiledRegExpPatterns());
    std::span<const uint32_t> words(compiled.data(), compiled.size());
    RELEASE_ASSERT(words.size() >= 2);

    auto error = errorCodeFromSwift(words[0]);
    size_t dumpLength = words[1];
    auto dumpWords = words.subspan(2, (dumpLength + 3) / 4);
    if (dumpLength) {
        auto dumpText = byteCast<char>(asBytes(dumpWords).first(dumpLength));
        RELEASE_ASSERT(dumpText.size() <= static_cast<size_t>(std::numeric_limits<int>::max()));
        WTF::dataFile().printf("%.*s", static_cast<int>(dumpText.size()), dumpText.data());
    }
    if (hasError(error)) {
        errorCode = error;
        return nullptr;
    }
    auto bytecode = words.subspan(2 + dumpWords.size());
    return makeUnique<BytecodePattern>(Vector<uint32_t>(bytecode), pattern.offsetsSize());
}

void releaseSpareStorage()
{
    JSCSwift::yarrReleaseSpareStorage();
}

unsigned interpret(BytecodePattern* bytecode, StringView input, unsigned start, unsigned* output)
{
    // The callers size the output vector with m_offsetsSize entries.
    auto outputSpan = unsafeMakeSpan(output, bytecode->m_offsetsSize);
    if (input.is8Bit())
        return JSCSwift::yarrInterpret8(bytecode->m_bytecode.span(), bytesOfLatin1Characters(input.span8()), start, outputSpan, Options::maxRegExpStackSize(), WTF::pageSize());
    return JSCSwift::yarrInterpret16(bytecode->m_bytecode.span(), input.span16(), start, outputSpan, Options::maxRegExpStackSize(), WTF::pageSize());
}

void* yarrFastMalloc(size_t size)
{
    return fastMalloc(size);
}

void yarrFastFree(void* pointer)
{
    fastFree(pointer);
}

uintptr_t yarrStackLimit()
{
    return std::bit_cast<uintptr_t>(Thread::currentSingleton().stack().recursionLimit(StackBounds::DefaultReservedZone));
}

bool yarrAreCanonicallyEquivalent(uint32_t a, uint32_t b, bool unicode)
{
    return areCanonicallyEquivalent(a, b, unicode ? CanonicalMode::Unicode : CanonicalMode::UCS2);
}

} } // namespace JSC::Yarr
