/*
 * Copyright (C) 2009-2023 Apple Inc. All rights reserved.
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

#pragma once

#include <JavaScriptCore/Yarr.h>
#include <JavaScriptCore/YarrErrorCode.h>
#include <JavaScriptCore/YarrFlags.h>
#include <JavaScriptCore/YarrUnicodeProperties.h>
#include <array>
#include <wtf/BitSet.h>
#include <wtf/FixedVector.h>
#include <wtf/HashMap.h>
#include <wtf/OptionSet.h>
#include <wtf/TZoneMalloc.h>
#include <wtf/Vector.h>
#include <wtf/text/StringHash.h>

namespace JSCSwift {
class YarrKeptPattern;
}

namespace JSC { namespace Yarr {

// Superset of the Latin-1 bytes that can begin a match (a clear bit guarantees no match begins
// there), or nullopt when no sound filter exists. The filter position is selected from the flags:
// sticky filters at lastIndex; a non-global non-sticky pattern filters at position 0 (only when
// ^-anchored and not multiline); any other pattern has no filter. Safe to call on a compiler thread.
JS_EXPORT_PRIVATE std::optional<WTF::BitSet<256>> computeFirstCharacterBitmap(StringView, OptionSet<Flags>);

// The strings RegExp::finishCreation reads of a pattern with an atom or capture group names, from the words
// yarrCreationMetadata() in YarrPatternCreation.swift writes. The members are named as YarrPattern's, which
// RegExp::updateMetadataFromPattern reads the same way.
struct YarrCreationMetadata {
    String m_atom;
    Vector<String> m_captureGroupNames;
    HashMap<String, Vector<unsigned>> m_namedGroupToParenIndices;
};
YarrCreationMetadata decodeCreationMetadata(std::span<const uint32_t> words);

enum class CompileMode : uint8_t {
    Legacy,
    Unicode,
    UnicodeSets
};

struct CharacterRange {
    char32_t begin { 0 };
    char32_t end { UCHAR_MAX_VALUE };

    constexpr CharacterRange(char32_t begin, char32_t end)
        : begin(begin)
        , end(end)
    {
    }
};

enum struct CharacterClassWidths : unsigned char {
    Unknown = 0x0,
    HasBMPChars = 0x1,
    HasNonBMPChars = 0x2,
    HasBothBMPAndNonBMP = HasBMPChars | HasNonBMPChars
};

inline CharacterClassWidths operator|(CharacterClassWidths lhs, CharacterClassWidths rhs)
{
    return static_cast<CharacterClassWidths>(static_cast<unsigned>(lhs) | static_cast<unsigned>(rhs));
}

inline bool operator&(CharacterClassWidths lhs, CharacterClassWidths rhs)
{
    return static_cast<unsigned>(lhs) & static_cast<unsigned>(rhs);
}

inline CharacterClassWidths& operator|=(CharacterClassWidths& lhs, CharacterClassWidths rhs)
{
    lhs = lhs | rhs;
    return lhs;
}

struct CharacterClass {
    WTF_MAKE_TZONE_ALLOCATED(CharacterClass);
public:
    using Table = const char*;
    static constexpr unsigned tableSize = 65536;

    // All CharacterClass instances have to have the full set of matches and ranges,
    // they may have an optional m_table for faster lookups (which must match the
    // specified matches and ranges)
    CharacterClass()
        : m_table(nullptr)
        , m_characterWidths(CharacterClassWidths::Unknown)
        , m_anyCharacter(false)
    {
    }

    CharacterClass(Table table, bool inverted)
        : m_table(table)
        , m_characterWidths(CharacterClassWidths::Unknown)
        , m_tableInverted(inverted)
        , m_anyCharacter(false)
    {
    }

    CharacterClass(std::initializer_list<char32_t> matches8, std::initializer_list<CharacterRange> ranges8, std::initializer_list<char32_t> matches32, std::initializer_list<CharacterRange> ranges32, CharacterClassWidths widths)
        : m_matches8(matches8)
        , m_ranges8(ranges8)
        , m_matches32(matches32)
        , m_ranges32(ranges32)
        , m_table(nullptr)
        , m_characterWidths(widths)
        , m_tableInverted(false)
        , m_anyCharacter(false)
    {
    }

    CharacterClass(std::initializer_list<Vector<char32_t>> strings, std::initializer_list<char32_t> matches8, std::initializer_list<CharacterRange> ranges8, std::initializer_list<char32_t> matches32, std::initializer_list<CharacterRange> ranges32, CharacterClassWidths widths, bool inCanonicalForm)
        : m_strings(strings)
        , m_matches8(matches8)
        , m_ranges8(ranges8)
        , m_matches32(matches32)
        , m_ranges32(ranges32)
        , m_table(nullptr)
        , m_characterWidths(widths)
        , m_tableInverted(false)
        , m_anyCharacter(false)
        , m_inCanonicalForm(inCanonicalForm)
    {
    }

    Vector<Vector<char32_t>> m_strings;
    Vector<char32_t> m_matches8;
    Vector<CharacterRange> m_ranges8;
    Vector<char32_t> m_matches32;
    Vector<CharacterRange> m_ranges32;

    static constexpr unsigned latin1TableSize = 256;
    struct ByteTable {
        WTF_MAKE_TZONE_ALLOCATED(ByteTable);
    public:
        std::array<uint8_t, latin1TableSize> data { { } };
    };

    Table m_table;
    CharacterClassWidths m_characterWidths;
    bool m_tableInverted : 1;
    bool m_anyCharacter : 1;
    bool m_inCanonicalForm : 1;
};

// A code point c < limit() is in the class iff bit (c & 63) of words()[wordIndices()[c >> 6]] is set.
class CharacterClassBitTable final {
    WTF_MAKE_TZONE_ALLOCATED(CharacterClassBitTable);
    WTF_MAKE_NONCOPYABLE(CharacterClassBitTable);
public:
    static constexpr unsigned wordShift = 6;
    static constexpr char32_t maxLimit = 0x20000;

    // A table the JIT computed: RELEASE_ASSERTs that its limit is within maxLimit and every word index is in
    // range, as far as the code that reads it relies on.
    CharacterClassBitTable(std::span<const uint16_t> wordIndices, std::span<const uint64_t> words);

    char32_t limit() const { return m_wordIndices.size() << wordShift; }
    std::span<const uint16_t> wordIndices() const LIFETIME_BOUND { return m_wordIndices.span(); }
    std::span<const uint64_t> words() const LIFETIME_BOUND { return m_words.span(); }

    friend bool operator==(const CharacterClassBitTable&, const CharacterClassBitTable&) = default;

private:
    FixedVector<uint16_t> m_wordIndices;
    FixedVector<uint64_t> m_words;
};

enum class QuantifierType : uint8_t {
    FixedCount,
    Greedy,
    NonGreedy,
};

enum MatchDirection : uint8_t {
    // The code assumes that Forward is 0 and Backward is 1.
    Forward = 0,
    Backward = 1
};

// You probably don't want to be calling these functions directly
// (please to be calling newlineCharacterClass() et al on your
// friendly neighborhood YarrPattern instance to get nicely
// cached copies).

std::unique_ptr<CharacterClass> anycharCreate();
std::unique_ptr<CharacterClass> newlineCreate();
std::unique_ptr<CharacterClass> digitsCreate();
std::unique_ptr<CharacterClass> spacesCreate();
std::unique_ptr<CharacterClass> wordcharCreate();
std::unique_ptr<CharacterClass> wordUnicodeIgnoreCaseCharCreate();
std::unique_ptr<CharacterClass> nondigitsCreate();
std::unique_ptr<CharacterClass> nonspacesCreate();
std::unique_ptr<CharacterClass> nonwordcharCreate();
std::unique_ptr<CharacterClass> nonwordUnicodeIgnoreCaseCharCreate();

// A parsed pattern (a YarrKeptPattern holds its model), which byteCompile() compiles, and the scalars its
// readers read. Nothing else of the pattern is copied into C++.
struct YarrPattern {
    WTF_MAKE_NONCOPYABLE(YarrPattern);
public:
    JS_EXPORT_PRIVATE YarrPattern(StringView pattern, OptionSet<Flags>, ErrorCode&, ExecutionMode = ExecutionMode::IncludeSubpatterns);
    // Adopts the RegExp's creation model when it is the model this one would be (YarrKeptPattern.takeModel), and parses
    // otherwise; `kept` holds nothing afterwards either way. It prints no dump: the RegExp compile that
    // calls it has printed one.
    YarrPattern(StringView pattern, OptionSet<Flags>, ErrorCode&, JSCSwift::YarrKeptPattern&);
    JS_EXPORT_PRIVATE ~YarrPattern();

    unsigned offsetsSize() const { return (m_numSubpatterns + 1) * 2 + m_numDuplicateNamedCaptureGroups; }

private:
    template<std::unique_ptr<CharacterClass> (*create)()>
    static const CharacterClass* sharedCharacterClass();

public:
    static const CharacterClass* anyCharacterClass();
    static const CharacterClass* newlineCharacterClass();
    static const CharacterClass* digitsCharacterClass();
    static const CharacterClass* spacesCharacterClass();
    static const CharacterClass* wordcharCharacterClass();
    static const CharacterClass* wordUnicodeIgnoreCaseCharCharacterClass();
    static const CharacterClass* nondigitsCharacterClass();
    static const CharacterClass* nonspacesCharacterClass();
    static const CharacterClass* nonwordcharCharacterClass();
    static const CharacterClass* nonwordUnicodeIgnoreCaseCharCharacterClass();

    unsigned m_numSubpatterns { 0 };
    unsigned m_numDuplicateNamedCaptureGroups { 0 };
    unsigned m_minimumSize { 0 };
    bool m_containsUnsignedLengthPattern { false };
    // The model, which byteCompile() takes out: empty after an error and after the byte compile.
    std::unique_ptr<JSCSwift::YarrKeptPattern> m_model;

private:
    void build(StringView, OptionSet<Flags>, ErrorCode&, ExecutionMode, JSCSwift::YarrKeptPattern&);
    // The --dumpCompiledRegExpPatterns dump of the parsed model, whose pattern string is `pattern`.
    void dump(StringView pattern);
};

// The --dumpCompiledRegExpPatterns dump of the pattern in `mode`, when the option is on and the pattern parses. Out of
// line, so the YarrPattern is not in its callers' frames.
void dumpCompiledPattern(StringView, OptionSet<Flags>, ExecutionMode);

// The BMP table of YarrCharacterClass.swift's SharedCharacterClass index, for YarrJITSwiftAssembler: RELEASE_ASSERTs
// that the index is in range and that the class has a table.
const char* yarrSharedCharacterClassTable(unsigned index);

} } // namespace JSC::Yarr

using JSC::Yarr::MatchDirection;
