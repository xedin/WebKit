/*
 * Copyright (C) 2011, 2016 Apple Inc. All rights reserved.
 * Copyright (C) 2025 Tetsuharu Ohzeki <tetsuharu.ohzeki@gmail.com>.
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
#include "YarrSyntaxChecker.h"

#include "JSCSwiftInlines.h"
#include "Options.h"
#include "YarrFlags.h"
#include "YarrParser.h"
#include "YarrPattern.h"
#include <wtf/StdLibExtras.h>
#include <wtf/text/StringView.h>

namespace JSC { namespace Yarr {

// The values YarrParser.swift and YarrSyntaxChecker.swift spell as literals.
static_assert(static_cast<uint16_t>(Flags::HasIndices) == 1 << 0 && static_cast<uint16_t>(Flags::Global) == 1 << 1 && static_cast<uint16_t>(Flags::IgnoreCase) == 1 << 2 && static_cast<uint16_t>(Flags::Multiline) == 1 << 3);
static_assert(static_cast<uint16_t>(Flags::DotAll) == 1 << 4 && static_cast<uint16_t>(Flags::Unicode) == 1 << 5 && static_cast<uint16_t>(Flags::UnicodeSets) == 1 << 6 && static_cast<uint16_t>(Flags::Sticky) == 1 << 7);
static_assert(!static_cast<unsigned>(ErrorCode::NoError) && static_cast<unsigned>(ErrorCode::PatternTooLarge) == 1 && static_cast<unsigned>(ErrorCode::QuantifierOutOfOrder) == 2);
static_assert(static_cast<unsigned>(ErrorCode::QuantifierWithoutAtom) == 3 && static_cast<unsigned>(ErrorCode::QuantifierTooLarge) == 4 && static_cast<unsigned>(ErrorCode::QuantifierIncomplete) == 5);
static_assert(static_cast<unsigned>(ErrorCode::CantQuantifyAtom) == 6 && static_cast<unsigned>(ErrorCode::MissingParentheses) == 7 && static_cast<unsigned>(ErrorCode::BracketUnmatched) == 8);
static_assert(static_cast<unsigned>(ErrorCode::ParenthesesUnmatched) == 9 && static_cast<unsigned>(ErrorCode::ParenthesesTypeInvalid) == 10 && static_cast<unsigned>(ErrorCode::InvalidGroupName) == 11);
static_assert(static_cast<unsigned>(ErrorCode::DuplicateGroupName) == 12 && static_cast<unsigned>(ErrorCode::CharacterClassUnmatched) == 13 && static_cast<unsigned>(ErrorCode::CharacterClassRangeOutOfOrder) == 14);
static_assert(static_cast<unsigned>(ErrorCode::CharacterClassRangeInvalid) == 15 && static_cast<unsigned>(ErrorCode::ClassStringDisjunctionUnmatched) == 16 && static_cast<unsigned>(ErrorCode::EscapeUnterminated) == 17);
static_assert(static_cast<unsigned>(ErrorCode::InvalidUnicodeEscape) == 18 && static_cast<unsigned>(ErrorCode::InvalidUnicodeCodePointEscape) == 19 && static_cast<unsigned>(ErrorCode::InvalidBackreference) == 20);
static_assert(static_cast<unsigned>(ErrorCode::InvalidNamedBackReference) == 21 && static_cast<unsigned>(ErrorCode::InvalidIdentityEscape) == 22 && static_cast<unsigned>(ErrorCode::InvalidOctalEscape) == 23);
static_assert(static_cast<unsigned>(ErrorCode::InvalidControlLetterEscape) == 24 && static_cast<unsigned>(ErrorCode::InvalidUnicodePropertyExpression) == 25 && static_cast<unsigned>(ErrorCode::OffsetTooLarge) == 26);
static_assert(static_cast<unsigned>(ErrorCode::InvalidRegularExpressionFlags) == 27 && static_cast<unsigned>(ErrorCode::InvalidClassSetOperation) == 28 && static_cast<unsigned>(ErrorCode::NegatedClassSetMayContainStrings) == 29);
static_assert(static_cast<unsigned>(ErrorCode::InvalidClassSetCharacter) == 30 && static_cast<unsigned>(ErrorCode::InvalidRegularExpressionModifier) == 31 && static_cast<unsigned>(ErrorCode::TooManyCaptures) == 32);
static_assert(static_cast<unsigned>(ErrorCode::FrameTooLarge) == 33 && static_cast<unsigned>(ErrorCode::TooManyDisjunctions) == 34);
static_assert(!static_cast<unsigned>(BuiltInCharacterClassID::DigitClassID) && static_cast<unsigned>(BuiltInCharacterClassID::SpaceClassID) == 1 && static_cast<unsigned>(BuiltInCharacterClassID::WordClassID) == 2);
static_assert(static_cast<unsigned>(BuiltInCharacterClassID::DotClassID) == 3 && static_cast<unsigned>(BuiltInCharacterClassID::BaseUnicodePropertyID) == 4);
static_assert(!Forward && Backward == 1 && quantifyInfinite == std::numeric_limits<uint32_t>::max());
static_assert(UCHAR_MAX_VALUE == 0x10FFFF);
static_assert(U_GC_L_MASK == 0x3E && U_GC_MN_MASK == 1 << 6 && U_GC_MC_MASK == 1 << 8 && U_GC_ND_MASK == 1 << 9 && U_GC_PC_MASK == 1 << 22);

ErrorCode checkSyntax(StringView pattern, StringView flags)
{
    auto parsedFlags = parseFlags(flags);
    if (!parsedFlags)
        return ErrorCode::InvalidRegularExpressionFlags;

    bool allowRegExpBufferBoundaries = Options::useRegExpBufferBoundaries();
    uint32_t rawFlags = parsedFlags->toRaw();
    if (pattern.is8Bit())
        return errorCodeFromSwift(JSCSwift::yarrCheckSyntax8(bytesOfLatin1Characters(pattern.span8()), rawFlags, allowRegExpBufferBoundaries));
    return errorCodeFromSwift(JSCSwift::yarrCheckSyntax16(pattern.span16(), rawFlags, allowRegExpBufferBoundaries));
}

static_assert(!static_cast<uint8_t>(CompileMode::Legacy) && static_cast<uint8_t>(CompileMode::Unicode) == 1 && static_cast<uint8_t>(CompileMode::UnicodeSets) == 2);
static_assert(!static_cast<uint8_t>(CharacterClassSetOp::Default) && static_cast<uint8_t>(CharacterClassSetOp::Union) == 1 && static_cast<uint8_t>(CharacterClassSetOp::Intersection) == 2 && static_cast<uint8_t>(CharacterClassSetOp::Subtraction) == 3);
static_assert(!static_cast<uint8_t>(CreateDisjunctionPurpose::NotForNextAlternative) && static_cast<uint8_t>(CreateDisjunctionPurpose::ForNextAlternative) == 1);

Vector<uint32_t> recordParseEvents(StringView pattern, CompileMode compileMode, unsigned backReferenceLimit, bool isNamedForwardReferenceAllowed, bool allowRegExpBufferBoundaries)
{
    auto mode = static_cast<uint8_t>(compileMode);
    auto words = pattern.is8Bit()
        ? JSCSwift::yarrParseEvents8(bytesOfLatin1Characters(pattern.span8()), mode, backReferenceLimit, isNamedForwardReferenceAllowed, allowRegExpBufferBoundaries)
        : JSCSwift::yarrParseEvents16(pattern.span16(), mode, backReferenceLimit, isNamedForwardReferenceAllowed, allowRegExpBufferBoundaries);
    // Copied into a Vector: the Swift's words are freed by yarrFastFree, which WebCore, where parse() is inlined,
    // cannot call.
    return Vector<uint32_t>(std::span<const uint32_t> { words });
}

}} // JSC::Yarr
