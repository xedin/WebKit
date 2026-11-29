/*
 * Copyright (C) 2026 Apple Inc. All rights reserved.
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
 * THIS SOFTWARE IS PROVIDED BY APPLE INC. AND ITS CONTRIBUTORS ``AS IS''
 * AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO,
 * THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
 * PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL APPLE INC. OR ITS CONTRIBUTORS
 * BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL, EXEMPLARY, OR
 * CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO, PROCUREMENT OF
 * SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR PROFITS; OR BUSINESS
 * INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY OF LIABILITY, WHETHER IN
 * CONTRACT, STRICT LIABILITY, OR TORT (INCLUDING NEGLIGENCE OR OTHERWISE)
 * ARISING IN ANY WAY OUT OF THE USE OF THIS SOFTWARE, EVEN IF ADVISED OF
 * THE POSSIBILITY OF SUCH DAMAGE.
 */

#pragma once

#include <bit>
#include <cstddef>
#include <cstdint>
#include <span>
#include <vector>

namespace JSC::Yarr {

// The bytecode compiler's result is allocated with fastMalloc: the system allocator keeps the pages of freed blocks of
// this size.
void* yarrFastMalloc(size_t);
void yarrFastFree(void*);
template<typename T> struct YarrFastAllocator {
    using value_type = T;
    YarrFastAllocator() = default;
    template<typename U> YarrFastAllocator(const YarrFastAllocator<U>&) { }
    T* allocate(size_t count) { return static_cast<T*>(yarrFastMalloc(count * sizeof(T))); }
    void deallocate(T* pointer, size_t) { yarrFastFree(pointer); }
    friend bool operator==(const YarrFastAllocator&, const YarrFastAllocator&) { return true; }
};
// What the bytecode compiler returns: an ErrorCode, the dump's text, then the bytecode.
using YarrCompiledWords = std::vector<uint32_t, YarrFastAllocator<uint32_t>>;
// A BytecodePattern's bytecode.
using YarrBytecodeWords = std::span<const uint32_t>;
using YarrSubject8 = std::span<const uint8_t>;
using YarrSubject16 = std::span<const char16_t>;
using YarrOutput = std::span<unsigned>;

// The delegate calls of one parse, as YarrSyntaxChecker.swift's recorder writes them and parse() in YarrParser.h
// replays them: a call is a word whose low 8 bits are its event and whose upper bits hold its one small argument,
// followed by the words of its other arguments.
enum class YarrParseEvent : uint8_t {
    AssertionBOL,
    AssertionEOL,
    AssertionBOI,
    AssertionEOI,
    AssertionWordBoundary,
    AtomPatternCharacter,
    AtomBuiltInCharacterClass,
    AtomCharacterClassBegin,
    AtomCharacterClassAtom,
    AtomCharacterClassRange,
    AtomCharacterClassBuiltIn,
    AtomClassStringDisjunction,
    AtomCharacterClassSetOp,
    AtomCharacterClassPushNested,
    AtomCharacterClassPopNested,
    AtomCharacterClassEnd,
    AtomParenthesesSubpatternBegin,
    AtomParentheticalAssertionBegin,
    AtomParentheticalModifierBegin,
    AtomParenthesesEnd,
    AtomBackReference,
    AtomNamedBackReference,
    AtomNamedForwardReference,
    QuantifyAtom,
    Disjunction,
    ResetForReparsing,
};
constexpr unsigned yarrParseEventArgumentShift = 8;
static_assert(yarrParseEventArgumentShift == 8 * sizeof(YarrParseEvent));

// The lowest stack address at which the current thread may still recurse (WTF::StackCheck's limit).
uintptr_t yarrStackLimit();
// The stack check matchDisjunction makes on every call, inline so that it is a compare in the caller: the caller's
// frame address against the limit yarrStackLimit() computed once per match. The frame address is above the stack
// pointer, by at most the caller's frame, which the reserved zone below the limit holds.
inline bool yarrIsSafeToRecurse(uintptr_t stackLimit)
{
    return std::bit_cast<uintptr_t>(__builtin_frame_address(0)) >= stackLimit;
}
bool yarrAreCanonicallyEquivalent(uint32_t, uint32_t, bool unicode);

// A BuiltInCharacterClassID, or none: the Swift importer gives a function that returns a std::optional no Span
// overload.
struct YarrPropertyMatch {
    bool found;
    unsigned classID;
};

// What the pattern parser in YarrParser.swift asks of the Unicode property tables: the BuiltInCharacterClassID of a
// property name (and, for the second, a name and a value), or not found when it is not one. The names are ASCII.
// The spans are not kept: noescape gives Swift an overload that takes a Span.
YarrPropertyMatch yarrUnicodeMatchProperty([[clang::noescape]] std::span<const uint8_t> name, bool unicodeSets);
YarrPropertyMatch yarrUnicodeMatchPropertyValue([[clang::noescape]] std::span<const uint8_t> name, [[clang::noescape]] std::span<const uint8_t> value);
bool yarrCharacterClassMayContainStrings(unsigned classID);
// The JIT's reorder of an EOL string list's alternatives, longest first: writes to order[position] the index of the
// alternative std::ranges::sort puts at position, given each alternative's minimum size. Not stable, so the order of
// alternatives of equal size is libc++'s. The spans are not kept: noescape gives Swift an overload that takes spans.
void yarrSortAlternativesLongestFirst([[clang::noescape]] std::span<const uint32_t> minimumSizes, [[clang::noescape]] std::span<uint32_t> order);
// ICU's u_charType, which Swift cannot call itself (urename.h makes it a macro, and the toolchain's ICU is not the
// system's): the UCharCategory of a code point.
int8_t yarrCharType(int32_t codePoint);

// A CharacterClass as words, for YarrCharacterClass.swift to read: a header word, the five lists' lengths, each string
// as its length and characters, then the lists, a range as two words.
using YarrCharacterClassWords = std::vector<uint32_t>;
// The header word's bits. From yarrCharacterClassHeaderTableShift on, it holds the built-in class whose m_table the
// class has, plus one.
enum class YarrCharacterClassHeader : uint32_t {
    WidthsMask = 3,
    TableInverted = 1 << 2,
    AnyCharacter = 1 << 4,
    InCanonicalForm = 1 << 5,
};
constexpr unsigned yarrCharacterClassHeaderTableShift = 8;
// The built-in classes a table names; SharedCharacterClass.cxxClass (YarrCharacterClass.swift) maps to them by name.
enum class YarrSharedCharacterClass : uint32_t {
    AnyCharacter,
    Newline,
    Digits,
    Spaces,
    Wordchar,
    WordUnicodeIgnoreCaseChar,
    Nondigits,
    Nonspaces,
    Nonwordchar,
    NonwordUnicodeIgnoreCaseChar,
};
constexpr unsigned yarrSharedCharacterClassCount = static_cast<unsigned>(YarrSharedCharacterClass::NonwordUnicodeIgnoreCaseChar) + 1;
// createUnicodeCharacterClassFor()'s class.
YarrCharacterClassWords yarrUnicodePropertyCharacterClass(unsigned classID);

// YarrKeptPattern.parse's result: the ErrorCode, and without an error the scalars YarrPattern reads.
struct YarrParsedPatternScalars {
    uint32_t errorCode;
    uint32_t numSubpatterns;
    uint32_t numDuplicateNamedCaptureGroups;
    bool containsUnsignedLengthPattern;
    uint32_t minimumSize;
};

// yarrCreationMetadata's result: the parse's scalars, its SpecificPattern, and the words decodeCreationMetadata reads,
// empty unless the pattern has an atom or capture group names.
struct YarrCreationScalars {
    YarrParsedPatternScalars scalars;
    uint32_t specificPattern;
    YarrCompiledWords words;
};

// computeFirstCharacterBitmap()'s result: whether the pattern has a bitmap, and its 256 bits, character c at bit c % 64
// of word c / 64.
struct YarrFirstCharacterBitmap {
    bool hasBitmap;
    uint64_t word0;
    uint64_t word1;
    uint64_t word2;
    uint64_t word3;
};

// A CanonicalizationRange, and its index in the canonicalization table.
struct YarrCanonicalizationRange {
    uint32_t index;
    uint32_t begin;
    uint32_t end;
    uint32_t value;
    uint32_t type;
};
// canonicalRangeInfoFor(), and the table's entry at an index, of the Unicode table or the UCS2 one.
YarrCanonicalizationRange yarrCanonicalRangeInfoFor(uint32_t ch, bool unicode);
YarrCanonicalizationRange yarrCanonicalRangeInfoAt(uint32_t index, bool unicode);
// The character at a position in a set of canonicalCharacterSetInfo(), whose last is 0.
uint32_t yarrCanonicalCharacterSetEntry(uint32_t set, uint32_t position, bool unicode);

} // namespace JSC::Yarr
