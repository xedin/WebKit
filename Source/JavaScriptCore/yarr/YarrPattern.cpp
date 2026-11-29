/*
 * Copyright (C) 2009-2023 Apple Inc. All rights reserved.
 * Copyright (C) 2010 Peter Varga (pvarga@inf.u-szeged.hu), University of Szeged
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
 * OF LIABILITY, WHETHER IN  IN CONTRACT, STRICT LIABILITY, OR TORT
 * (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
 * OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE. 
 */

#include "config.h"
#include "YarrPattern.h"

#include "JSCSwiftInlines.h"
#include "Options.h"
#include "Yarr.h"
#include "YarrCanonicalize.h"
#include "YarrInterpreterSwiftTypes.h"
#include <limits>
#include <mutex>
#include <wtf/BitSet.h>
#include <wtf/DataLog.h>
#include <wtf/NeverDestroyed.h>
#include <wtf/Vector.h>

WTF_ALLOW_UNSAFE_BUFFER_USAGE_BEGIN

namespace JSC { namespace Yarr {

#include "RegExpJitTables.h"

template<std::unique_ptr<CharacterClass> (*create)()>
const CharacterClass* YarrPattern::sharedCharacterClass()
{
    static LazyNeverDestroyed<std::unique_ptr<CharacterClass>> characterClass;
    static std::once_flag onceFlag;
    std::call_once(onceFlag, [] {
        characterClass.construct(create());
    });
    return characterClass->get();
}

const CharacterClass* YarrPattern::anyCharacterClass() { return sharedCharacterClass<anycharCreate>(); }
const CharacterClass* YarrPattern::newlineCharacterClass() { return sharedCharacterClass<newlineCreate>(); }
const CharacterClass* YarrPattern::digitsCharacterClass() { return sharedCharacterClass<digitsCreate>(); }
const CharacterClass* YarrPattern::spacesCharacterClass() { return sharedCharacterClass<spacesCreate>(); }
const CharacterClass* YarrPattern::wordcharCharacterClass() { return sharedCharacterClass<wordcharCreate>(); }
const CharacterClass* YarrPattern::wordUnicodeIgnoreCaseCharCharacterClass() { return sharedCharacterClass<wordUnicodeIgnoreCaseCharCreate>(); }
const CharacterClass* YarrPattern::nondigitsCharacterClass() { return sharedCharacterClass<nondigitsCreate>(); }
const CharacterClass* YarrPattern::nonspacesCharacterClass() { return sharedCharacterClass<nonspacesCreate>(); }
const CharacterClass* YarrPattern::nonwordcharCharacterClass() { return sharedCharacterClass<nonwordcharCreate>(); }
const CharacterClass* YarrPattern::nonwordUnicodeIgnoreCaseCharCharacterClass() { return sharedCharacterClass<nonwordUnicodeIgnoreCaseCharCreate>(); }

YarrPattern::YarrPattern(StringView pattern, OptionSet<Flags> flags, ErrorCode& error, ExecutionMode executionMode)
{
    auto kept = JSCSwift::YarrKeptPattern::init();
    build(pattern, flags, error, executionMode, kept);
    if (!hasError(error) && Options::dumpCompiledRegExpPatterns()) [[unlikely]]
        dump(pattern);
}

YarrPattern::YarrPattern(StringView pattern, OptionSet<Flags> flags, ErrorCode& error, JSCSwift::YarrKeptPattern& kept)
{
    build(pattern, flags, error, ExecutionMode::IncludeSubpatterns, kept);
}

YarrPattern::~YarrPattern() = default;

void YarrPattern::build(StringView pattern, OptionSet<Flags> flags, ErrorCode& error, ExecutionMode executionMode, JSCSwift::YarrKeptPattern& kept)
{
    m_model = makeUniqueWithoutFastMallocCheck<JSCSwift::YarrKeptPattern>(JSCSwift::YarrKeptPattern::init());
    bool allowRegExpBufferBoundaries = Options::useRegExpBufferBoundaries();
    uint8_t mode = static_cast<uint8_t>(executionMode);
    bool is8Bit = pattern.is8Bit();
    auto pattern8 = is8Bit ? bytesOfLatin1Characters(pattern.span8()) : YarrSubject8 { };
    auto pattern16 = is8Bit ? YarrSubject16 { } : pattern.span16();
    auto scalars = JSCSwift::yarrParseKeptPattern(*m_model, is8Bit, pattern8, pattern16, flags.toRaw(), mode, allowRegExpBufferBoundaries, kept);
    error = errorCodeFromSwift(scalars.errorCode);
    if (hasError(error))
        return;
    m_numSubpatterns = scalars.numSubpatterns;
    m_numDuplicateNamedCaptureGroups = scalars.numDuplicateNamedCaptureGroups;
    m_containsUnsignedLengthPattern = scalars.containsUnsignedLengthPattern;
    m_minimumSize = scalars.minimumSize;
}

void YarrPattern::dump(StringView pattern)
{
    auto pattern8 = pattern.is8Bit() ? bytesOfLatin1Characters(pattern.span8()) : YarrSubject8 { };
    auto pattern16 = pattern.is8Bit() ? YarrSubject16 { } : pattern.span16();
    auto dump = JSCSwift::yarrDumpKeptPattern(*m_model, pattern.is8Bit(), pattern8, pattern16);
    std::span<const uint32_t> words(dump.data(), dump.size());
    RELEASE_ASSERT(!words.empty());
    auto dumpText = byteCast<char>(asBytes(words.subspan(1)).first(words[0]));
    RELEASE_ASSERT(dumpText.size() <= static_cast<size_t>(std::numeric_limits<int>::max()));
    WTF::dataFile().printf("%.*s", static_cast<int>(dumpText.size()), dumpText.data());
}

NEVER_INLINE void dumpCompiledPattern(StringView patternString, OptionSet<Flags> flags, ExecutionMode mode)
{
    if (!Options::dumpCompiledRegExpPatterns()) [[likely]]
        return;
    ErrorCode error { };
    YarrPattern { patternString, flags, error, mode };
}

std::unique_ptr<CharacterClass> anycharCreate()
{
    auto characterClass = makeUnique<CharacterClass>();
    characterClass->m_ranges8.append(CharacterRange(0x00, 0xff));
    characterClass->m_ranges32.append(CharacterRange(0x0100, UCHAR_MAX_VALUE));
    characterClass->m_characterWidths = CharacterClassWidths::HasBothBMPAndNonBMP;
    characterClass->m_anyCharacter = true;
    return characterClass;
}

CharacterClassBitTable::CharacterClassBitTable(std::span<const uint16_t> wordIndices, std::span<const uint64_t> words)
    : m_wordIndices(wordIndices)
    , m_words(words)
{
    RELEASE_ASSERT(wordIndices.size() <= (maxLimit >> wordShift));
    RELEASE_ASSERT(words.size() <= wordIndices.size());
    for (auto wordIndex : wordIndices)
        RELEASE_ASSERT(wordIndex < words.size());
}

// The bitmap is computed by yarrComputeFirstCharacterBitmap() in YarrFirstCharacterBitmap.swift.
std::optional<WTF::BitSet<256>> computeFirstCharacterBitmap(StringView patternString, OptionSet<Flags> flags)
{
    dumpCompiledPattern(patternString, flags, ExecutionMode::IncludeSubpatterns);
    bool allowRegExpBufferBoundaries = Options::useRegExpBufferBoundaries();
    auto result = patternString.is8Bit()
        ? JSCSwift::yarrComputeFirstCharacterBitmap8(bytesOfLatin1Characters(patternString.span8()), flags.toRaw(), allowRegExpBufferBoundaries)
        : JSCSwift::yarrComputeFirstCharacterBitmap16(patternString.span16(), flags.toRaw(), allowRegExpBufferBoundaries);
    if (!result.hasBitmap)
        return std::nullopt;
    std::array<uint64_t, 4> words { result.word0, result.word1, result.word2, result.word3 };
    WTF::BitSet<256> bitmap;
    for (unsigned i = 0; i < 256; ++i) {
        if (words[i / 64] & (1ULL << (i % 64)))
            bitmap.set(i);
    }
    return bitmap;
}

// yarrCreationMetadata()'s words (YarrPatternCreation.swift's yarrAppendCreationStrings), in its order.
YarrCreationMetadata decodeCreationMetadata(std::span<const uint32_t> words)
{
    size_t position = 0;
    auto next = [&] -> uint32_t {
        RELEASE_ASSERT(position < words.size());
        return words[position++];
    };
    // An empty string is YarrPattern's null one: an atom or a group name is never empty.
    auto nextString = [&] -> String {
        unsigned length = next();
        if (!length)
            return String();
        Vector<char16_t, 32> characters(length, [&](size_t) {
            return static_cast<char16_t>(next());
        });
        return StringImpl::create8BitIfPossible(characters.span());
    };

    YarrCreationMetadata metadata;
    metadata.m_atom = nextString();
    for (unsigned count = next(); count; --count)
        metadata.m_captureGroupNames.append(nextString());
    // A named group's name is the one of its first subpattern: indices[1] when indices[0] is a duplicateNamedGroupId.
    for (unsigned count = next(); count; --count) {
        Vector<unsigned> indices(next(), [&](size_t) {
            return next();
        });
        String name = metadata.m_captureGroupNames[indices[indices.size() == 1 ? 0 : 1]];
        RELEASE_ASSERT(!name.isNull());
        metadata.m_namedGroupToParenIndices.add(WTF::move(name), WTF::move(indices));
    }
    RELEASE_ASSERT(position == words.size());
    return metadata;
}

static const CharacterClass* yarrSharedCharacterClassFor(unsigned index)
{
    switch (static_cast<YarrSharedCharacterClass>(index)) {
    case YarrSharedCharacterClass::AnyCharacter: return YarrPattern::anyCharacterClass();
    case YarrSharedCharacterClass::Newline: return YarrPattern::newlineCharacterClass();
    case YarrSharedCharacterClass::Digits: return YarrPattern::digitsCharacterClass();
    case YarrSharedCharacterClass::Spaces: return YarrPattern::spacesCharacterClass();
    case YarrSharedCharacterClass::Wordchar: return YarrPattern::wordcharCharacterClass();
    case YarrSharedCharacterClass::WordUnicodeIgnoreCaseChar: return YarrPattern::wordUnicodeIgnoreCaseCharCharacterClass();
    case YarrSharedCharacterClass::Nondigits: return YarrPattern::nondigitsCharacterClass();
    case YarrSharedCharacterClass::Nonspaces: return YarrPattern::nonspacesCharacterClass();
    case YarrSharedCharacterClass::Nonwordchar: return YarrPattern::nonwordcharCharacterClass();
    case YarrSharedCharacterClass::NonwordUnicodeIgnoreCaseChar: return YarrPattern::nonwordUnicodeIgnoreCaseCharCharacterClass();
    }
    RELEASE_ASSERT_NOT_REACHED();
}

// The Swift CharacterClassBitTable and CharacterClassWidths mirror these values.
static_assert(CharacterClassBitTable::wordShift == 6 && CharacterClassBitTable::maxLimit == 0x20000);
static_assert(static_cast<uint32_t>(CharacterClassWidths::HasBMPChars) == 1 && static_cast<uint32_t>(CharacterClassWidths::HasNonBMPChars) == 2);
static_assert(static_cast<uint32_t>(CharacterClassWidths::HasBothBMPAndNonBMP) == static_cast<uint32_t>(YarrCharacterClassHeader::WidthsMask));

// The words YarrCharacterClass.swift's appendCharacterClass(fromWords:) reads. A table is named by the first built-in
// class that has it, plus one.
static YarrCharacterClassWords yarrCharacterClassWords(const CharacterClass& characterClass)
{
    unsigned tableIndex = 0;
    if (characterClass.m_table) {
        for (unsigned index = 0; index < yarrSharedCharacterClassCount; ++index) {
            if (yarrSharedCharacterClassFor(index)->m_table == characterClass.m_table) {
                tableIndex = index + 1;
                break;
            }
        }
        RELEASE_ASSERT(tableIndex);
    }

    YarrCharacterClassWords words;
    words.push_back(static_cast<uint32_t>(characterClass.m_characterWidths)
        | (characterClass.m_tableInverted ? static_cast<uint32_t>(YarrCharacterClassHeader::TableInverted) : 0)
        | (characterClass.m_anyCharacter ? static_cast<uint32_t>(YarrCharacterClassHeader::AnyCharacter) : 0)
        | (characterClass.m_inCanonicalForm ? static_cast<uint32_t>(YarrCharacterClassHeader::InCanonicalForm) : 0)
        | tableIndex << yarrCharacterClassHeaderTableShift);
    words.push_back(characterClass.m_strings.size());
    words.push_back(characterClass.m_matches8.size());
    words.push_back(characterClass.m_ranges8.size());
    words.push_back(characterClass.m_matches32.size());
    words.push_back(characterClass.m_ranges32.size());
    for (auto& string : characterClass.m_strings) {
        words.push_back(string.size());
        for (auto ch : string)
            words.push_back(ch);
    }
    for (auto ch : characterClass.m_matches8)
        words.push_back(ch);
    for (auto& range : characterClass.m_ranges8) {
        words.push_back(range.begin);
        words.push_back(range.end);
    }
    for (auto ch : characterClass.m_matches32)
        words.push_back(ch);
    for (auto& range : characterClass.m_ranges32) {
        words.push_back(range.begin);
        words.push_back(range.end);
    }
    return words;
}

const char* yarrSharedCharacterClassTable(unsigned index)
{
    RELEASE_ASSERT(index < yarrSharedCharacterClassCount);
    const char* table = yarrSharedCharacterClassFor(index)->m_table;
    RELEASE_ASSERT(table);
    return table;
}

YarrCharacterClassWords yarrUnicodePropertyCharacterClass(unsigned classID)
{
    constexpr unsigned base = static_cast<unsigned>(BuiltInCharacterClassID::BaseUnicodePropertyID);
    RELEASE_ASSERT(classID >= base && classID - base < unicodePropertyCharacterClassCount());
    return yarrCharacterClassWords(*createUnicodeCharacterClassFor(static_cast<BuiltInCharacterClassID>(classID)));
}

// YarrCharacterClassConstructor.swift's CanonicalizationType, which `type` below is.
static_assert(!CanonicalizeUnique && CanonicalizeSet == 1 && CanonicalizeRangeLo == 2 && CanonicalizeRangeHi == 3 && CanonicalizeAlternatingAligned == 4 && CanonicalizeAlternatingUnaligned == 5);

static YarrCanonicalizationRange yarrCanonicalizationRange(const CanonicalizationRange* info, bool unicode)
{
    const CanonicalizationRange* table = unicode ? unicodeRangeInfo : ucs2RangeInfo;
    return { static_cast<uint32_t>(info - table), info->begin, info->end, info->value, static_cast<uint32_t>(info->type) };
}

YarrCanonicalizationRange yarrCanonicalRangeInfoFor(uint32_t ch, bool unicode)
{
    // The search below assumes a character the table covers: its last range ends at the mode's last code point.
    RELEASE_ASSERT(ch <= (unicode ? UCHAR_MAX_VALUE : 0xFFFFu));
    return yarrCanonicalizationRange(canonicalRangeInfoFor(ch, unicode ? CanonicalMode::Unicode : CanonicalMode::UCS2), unicode);
}

YarrCanonicalizationRange yarrCanonicalRangeInfoAt(uint32_t index, bool unicode)
{
    RELEASE_ASSERT(index < (unicode ? UNICODE_CANONICALIZATION_RANGES : ucs2CanonicalizationRanges));
    return yarrCanonicalizationRange((unicode ? unicodeRangeInfo : ucs2RangeInfo) + index, unicode);
}

// The sets are numbered from 0 by the CanonicalizeSet ranges that name them, so the count is one past the largest name.
static uint32_t canonicalCharacterSetCount(bool unicode)
{
    static const std::array<uint32_t, 2> counts = [] {
        std::array<uint32_t, 2> result { };
        for (bool mode : { false, true }) {
            std::span ranges(mode ? unicodeRangeInfo : ucs2RangeInfo, mode ? UNICODE_CANONICALIZATION_RANGES : ucs2CanonicalizationRanges);
            for (auto& range : ranges) {
                if (range.type == CanonicalizeSet)
                    result[mode] = std::max<uint32_t>(result[mode], range.value + 1);
            }
        }
        return result;
    }();
    return counts[unicode];
}

uint32_t yarrCanonicalCharacterSetEntry(uint32_t set, uint32_t position, bool unicode)
{
    RELEASE_ASSERT(set < canonicalCharacterSetCount(unicode));
    const char32_t* entries = canonicalCharacterSetInfo(set, unicode ? CanonicalMode::Unicode : CanonicalMode::UCS2);
    // A position is at or before the set's terminating 0.
    for (uint32_t index = 0; index < position; ++index)
        RELEASE_ASSERT(entries[index]);
    return entries[position];
}

void yarrSortAlternativesLongestFirst([[clang::noescape]] std::span<const uint32_t> minimumSizes, [[clang::noescape]] std::span<uint32_t> order)
{
    RELEASE_ASSERT(minimumSizes.size() == order.size());
    // The sort is not stable: alternatives of equal size end in the order libc++'s sort leaves them for this
    // comparison, whatever the element type, so these {minimumSize, index} pairs order as the pattern's alternatives do.
    struct Alternative {
        uint32_t minimumSize;
        uint32_t index;
    };
    Vector<Alternative> alternatives(minimumSizes.size(), [&](size_t index) {
        return Alternative { minimumSizes[index], static_cast<uint32_t>(index) };
    });
    std::ranges::sort(alternatives, [](auto& l, auto& r) {
        return l.minimumSize > r.minimumSize;
    });
    for (size_t position = 0; position < order.size(); ++position)
        order[position] = alternatives[position].index;
}

} } // namespace JSC::Yarr

WTF_ALLOW_UNSAFE_BUFFER_USAGE_END
