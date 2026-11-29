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

#include "config.h"

#if ENABLE(YARR_JIT)

#include "Helpers/Test.h"
#include <JavaScriptCore/CCallHelpers.h>
#include <JavaScriptCore/InitializeThreading.h>
#include <JavaScriptCore/JSLock.h>
#include <JavaScriptCore/LinkBuffer.h>
#include <JavaScriptCore/VM.h>
#include <JavaScriptCore/YarrErrorCode.h>
#include <JavaScriptCore/YarrFlags.h>
#include <JavaScriptCore/YarrJIT.h>
#include <JavaScriptCore/YarrMatchingContextHolder.h>
#include <JavaScriptCore/YarrPattern.h>
#include <JavaScriptCore/YarrSyntaxChecker.h>
#include <cstdlib>
#include <iomanip>
#include <wtf/HexNumber.h>
#include <wtf/MonotonicTime.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/WTFString.h>

#if CPU(ARM64)
#include <JavaScriptCore/YarrJITRegisters.h>
#endif

// Speed of the regular expression compiler (JavaScriptCore's Yarr parser, pattern compiler and JIT), one TEST per kind
// of pattern. Each TEST calls the compiler's entry points directly: Yarr::YarrPattern and Yarr::jitCompile, which
// parse a pattern and compile it to machine code for a character size and an execution mode; Yarr::jitCompileInlinedTest,
// which emits the matcher into the code of the caller, as the DFG and FTL do; Yarr::checkSyntax, which the JavaScript
// parser calls for every regular expression literal; and Yarr::computeFirstCharacterBitmap.
//
// By default each TEST does one pass and checks a checksum of everything it observed: error codes, the reason a
// pattern was not compiled, the inline stats of the match-only code, capture counts and the match positions of that
// code on the sample subjects. The size of the linked code is not in it, since that depends on what the process
// compiled before. The inline stats are those of ARM64 code, so the checksums are checked on that CPU only. With
// WEBKIT_RUN_BENCHMARKS=1 in the environment it then repeats the pass a fixed number of times and prints
// "<Name>: <ms> ms <MB/s> MB/s checksum=<hex>", with the same checksum. MB/s counts the pattern source compiled, plus
// the subject text scanned by the TESTs that scan. Nothing asserts on time.

namespace TestWebKitAPI {

namespace {

using JSC::Yarr::Flags;

class Generator {
public:
    explicit Generator(uint32_t seed)
        : m_state(seed)
    {
    }

    unsigned below(unsigned n)
    {
        m_state = m_state * 1664525u + 1013904223u;
        return (m_state >> 8) % n;
    }

private:
    uint32_t m_state;
};

struct Checksum {
    uint64_t value { 1469598103934665603ull };

    void add(uint64_t word)
    {
        for (unsigned i = 0; i < 8; ++i) {
            value ^= (word >> (8 * i)) & 0xff;
            value *= 1099511628211ull;
        }
    }

    void add(const String& string)
    {
        add(string.length());
        for (unsigned i = 0; i < string.length(); ++i)
            add(string[i]);
    }
};

struct PatternSpec {
    String pattern;
    OptionSet<Flags> flags;
};

enum class MatchKind : uint8_t {
    // One match from offset 0 on each subject, compiling for captures.
    Captures,
    // The same through the entry that compiles a match-only version.
    MatchOnly,
    // Every match from left to right on each subject.
    Scan,
};

struct Shape {
    Vector<PatternSpec> patterns;
    Vector<String> subjects;
    MatchKind matchKind { MatchKind::Captures };
};

static bool runsBenchmarks()
{
    auto* value = getenv("WEBKIT_RUN_BENCHMARKS");
    return value && *value && StringView::fromLatin1(value) != "0"_s;
}

static size_t byteLength(const String& string)
{
    return string.length() * (string.is8Bit() ? 1 : 2);
}

static void report(ASCIILiteral name, double seconds, double bytes, uint64_t checksum)
{
    SAFE_PRINTF("%s: %.1f ms %.1f MB/s checksum=%016llx\n", name, seconds * 1000, bytes / seconds / 1e6, static_cast<unsigned long long>(checksum));
}

static void checkChecksum(uint64_t actual, uint64_t expected)
{
#if !CPU(ARM64)
    UNUSED_PARAM(actual);
    UNUSED_PARAM(expected);
#else
    EXPECT_EQ(actual, expected) << "checksum=" << std::hex << std::setfill('0') << std::setw(16) << actual;
#endif
}

// The same text in 16-bit form: a character outside Latin-1 at its end makes the string 16-bit.
static String sixteenBit(const String& string)
{
    StringBuilder builder;
    builder.append(string);
    builder.append(static_cast<char16_t>(0x2603));
    String result = builder.toString();
    EXPECT_FALSE(result.is8Bit());
    return result;
}

static String utf8(const char* characters)
{
    return String::fromUTF8(characters);
}

static const std::array<ASCIILiteral, 24> words { {
    "the"_s, "quick"_s, "brown"_s, "fox"_s, "jumps"_s, "over"_s, "lazy"_s, "dog"_s, "function"_s, "return"_s, "value"_s,
    "string"_s, "number"_s, "object"_s, "array"_s, "length"_s, "index"_s, "match"_s, "pattern"_s, "regular"_s,
    "expression"_s, "running"_s, "unhappy"_s, "happy"_s
} };

static String proseText(uint32_t seed, unsigned wordCount)
{
    Generator generator(seed);
    StringBuilder builder;
    for (unsigned i = 0; i < wordCount; ++i) {
        if (i)
            builder.append(generator.below(12) ? " "_s : (generator.below(2) ? ".\n"_s : ", "_s));
        switch (generator.below(16)) {
        case 0:
            builder.append(generator.below(100000));
            break;
        case 1:
            builder.append('$', generator.below(1000), '.', generator.below(100));
            break;
        case 2:
            builder.append("needle"_s);
            break;
        case 3: {
            auto word = words[generator.below(words.size())];
            builder.append(word, ' ', word);
            break;
        }
        case 4:
            builder.append('"', words[generator.below(words.size())], '"');
            break;
        case 5:
            builder.append("Hello World"_s);
            break;
        case 6:
            builder.append(words[generator.below(words.size())], '@', words[generator.below(words.size())], ".com"_s);
            break;
        case 7:
            builder.append("2026-"_s, 10 + generator.below(3), '-', 10 + generator.below(18));
            break;
        default:
            builder.append(words[generator.below(words.size())]);
            break;
        }
    }
    return builder.toString();
}

// What a pattern with these flags is written as after the last slash of a literal.
static String flagLetters(OptionSet<Flags> flags)
{
    StringBuilder builder;
    if (flags.contains(Flags::HasIndices))
        builder.append('d');
    if (flags.contains(Flags::Global))
        builder.append('g');
    if (flags.contains(Flags::IgnoreCase))
        builder.append('i');
    if (flags.contains(Flags::Multiline))
        builder.append('m');
    if (flags.contains(Flags::DotAll))
        builder.append('s');
    if (flags.contains(Flags::Unicode))
        builder.append('u');
    if (flags.contains(Flags::UnicodeSets))
        builder.append('v');
    if (flags.contains(Flags::Sticky))
        builder.append('y');
    return builder.toString();
}

static constexpr uint64_t noFailure = 0xff;

// Runs the body with a fresh VM and the API lock. The VM is destroyed with the
// lock held, as JSContextGroupRelease does.
template<typename Body>
static void withFreshVM(Body&& body)
{
    RefPtr<JSC::VM> vm = JSC::VM::create();
    JSC::JSLockHolder locker(*vm);
    body(*vm);
    vm = nullptr;
}

// One pattern compiled by Yarr::jitCompile for one character size and execution mode, as the first match of a regular
// expression does, and run on the subjects of that size. Adds what it observes to the checksum, if there is one.
static void compileAndMatch(JSC::VM& vm, const PatternSpec& spec, const Vector<String>& subjects, bool wide, MatchKind matchKind, Checksum* checksum)
{
    using namespace JSC::Yarr;

    const String* sample = nullptr;
    for (auto& subject : subjects) {
        if (subject.is8Bit() != wide) {
            sample = &subject;
            break;
        }
    }
    if (!sample)
        return;

    auto mode = matchKind == MatchKind::MatchOnly ? ExecutionMode::MatchOnly : ExecutionMode::IncludeSubpatterns;
    ErrorCode errorCode { };
    YarrPattern pattern(spec.pattern, spec.flags, errorCode, mode);
    if (checksum)
        checksum->add(static_cast<uint64_t>(errorCode));
    if (errorCode != ErrorCode::NoError || pattern.m_containsUnsignedLengthPattern)
        return;

    YarrCodeBlock codeBlock(nullptr);
    // The compile adopts the model the YarrPattern just built, as a RegExp's compile adopts its creation's: one parse.
    jitCompile(spec.pattern, spec.flags, wide ? CharSize::Char16 : CharSize::Char8, StringView(*sample), &vm, codeBlock, mode, pattern.m_model.get());
    bool hasCode = mode == ExecutionMode::MatchOnly
        ? (wide ? codeBlock.has16BitCodeMatchOnly() : codeBlock.has8BitCodeMatchOnly())
        : (wide ? codeBlock.has16BitCode() : codeBlock.has8BitCode());
    if (checksum) {
        auto failureReason = codeBlock.failureReason();
        checksum->add(failureReason ? static_cast<uint64_t>(*failureReason) : noFailure);
        checksum->add(pattern.m_numSubpatterns);
        if (mode == ExecutionMode::MatchOnly && !wide) {
            auto& stats = codeBlock.get8BitInlineStats();
            checksum->add(stats.canInline());
            checksum->add(stats.codeSize());
            checksum->add(stats.stackSize());
            checksum->add(stats.needsTemp2());
        }
    }
    if (!hasCode)
        return;

    MatchingContextHolder context(vm, nullptr, MatchFrom::VMThread);
    Vector<int> output(pattern.offsetsSize());
    auto matchOnce = [&](const String& subject, unsigned offset) {
        std::fill(output.begin(), output.end(), -1);
        if (mode == ExecutionMode::MatchOnly)
            return wide ? codeBlock.execute(subject.span16(), offset, &context) : codeBlock.execute(subject.span8(), offset, &context);
        return wide ? codeBlock.execute(subject.span16(), offset, output.mutableSpan().data(), &context) : codeBlock.execute(subject.span8(), offset, output.mutableSpan().data(), &context);
    };
    auto observe = [&](JSC::MatchResult result) {
        if (!checksum)
            return;
        checksum->add(static_cast<uint32_t>(result.start));
        checksum->add(static_cast<uint32_t>(result.end));
        if (result && mode == ExecutionMode::IncludeSubpatterns) {
            for (unsigned i = 0; i < (pattern.m_numSubpatterns + 1) * 2; ++i)
                checksum->add(static_cast<uint32_t>(output[i]));
        }
    };

    for (auto& subject : subjects) {
        if (subject.is8Bit() == wide)
            continue;
        if (matchKind != MatchKind::Scan) {
            observe(matchOnce(subject, 0));
            continue;
        }
        unsigned offset = 0;
        while (offset <= subject.length()) {
            auto result = matchOnce(subject, offset);
            observe(result);
            if (!result)
                break;
            offset = result.end > result.start ? result.end : result.end + 1;
        }
    }
}

// One round: every pattern compiled for each character size among the subjects and run on them.
static void runRound(JSC::VM& vm, const Shape& shape, Checksum* checksum)
{
    for (auto& spec : shape.patterns) {
        compileAndMatch(vm, spec, shape.subjects, false, shape.matchKind, checksum);
        compileAndMatch(vm, spec, shape.subjects, true, shape.matchKind, checksum);
    }
}

static void runCompileBenchmark(ASCIILiteral name, Shape&& shape, unsigned rounds, uint64_t expectedChecksum)
{
    JSC::initialize();

    Checksum checksum;
    withFreshVM([&](JSC::VM& vm) {
        runRound(vm, shape, &checksum);
    });
    checkChecksum(checksum.value, expectedChecksum);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : shape.patterns)
        bytesPerRound += byteLength(spec.pattern);
    if (shape.matchKind == MatchKind::Scan) {
        size_t subjectBytes = 0;
        for (auto& subject : shape.subjects)
            subjectBytes += byteLength(subject);
        bytesPerRound += subjectBytes * shape.patterns.size();
    }

    double seconds = 0;
    withFreshVM([&](JSC::VM& vm) {
        auto start = MonotonicTime::now();
        for (unsigned i = 0; i < rounds; ++i)
            runRound(vm, shape, nullptr);
        seconds = (MonotonicTime::now() - start).seconds();
    });
    report(name, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// Patterns through Yarr::YarrPattern alone: the parser and the pattern compiler, with no JIT, and the error code of
// each, for every flag combination in the list.
static void runParseBenchmark(ASCIILiteral name, const Vector<PatternSpec>& patterns, unsigned rounds, uint64_t expectedChecksum)
{
    JSC::initialize();

    auto runOnce = [&](Checksum* checksum) {
        for (auto& spec : patterns) {
            JSC::Yarr::ErrorCode errorCode { };
            JSC::Yarr::YarrPattern pattern(spec.pattern, spec.flags, errorCode);
            if (checksum) {
                checksum->add(static_cast<uint64_t>(errorCode));
                if (errorCode == JSC::Yarr::ErrorCode::NoError)
                    checksum->add(pattern.m_numSubpatterns);
            }
        }
    };

    Checksum checksum;
    runOnce(&checksum);
    checkChecksum(checksum.value, expectedChecksum);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : patterns)
        bytesPerRound += byteLength(spec.pattern);

    auto start = MonotonicTime::now();
    for (unsigned i = 0; i < rounds; ++i)
        runOnce(nullptr);
    double seconds = (MonotonicTime::now() - start).seconds();
    report(name, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// The patterns real pages and scripts compile: validators, tokenizers, trimmers, splitters, with the flags they use.
static Vector<PatternSpec> realisticPatterns()
{
    return {
        { "^[a-zA-Z0-9.!#$%&'*+\\/=?^_`{|}~-]+@[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(?:\\.[a-zA-Z0-9](?:[a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)*$"_s, { } },
        { "^(https?|ftp):\\/\\/([^\\s\\/?#]+)(\\/[^\\s?#]*)?(\\?[^\\s#]*)?(#\\S*)?$"_s, { Flags::IgnoreCase } },
        { "^(\\d{4})-(\\d{2})-(\\d{2})(?:T(\\d{2}):(\\d{2}):(\\d{2})(?:\\.(\\d+))?(Z|[+-]\\d{2}:\\d{2})?)?$"_s, { } },
        { "^#?([a-f\\d]{2})([a-f\\d]{2})([a-f\\d]{2})$"_s, { Flags::IgnoreCase } },
        { "^\\s+|\\s+$"_s, { Flags::Global } },
        { "[A-Za-z_$][A-Za-z0-9_$]*"_s, { Flags::Global } },
        { "\\b\\d+(?:\\.\\d+)?(?:px|em|rem|%|vh|vw)\\b"_s, { Flags::Global } },
        { "<([a-z][a-z0-9]*)\\b[^>]*>(.*?)<\\/\\1>"_s, { Flags::Global, Flags::IgnoreCase, Flags::DotAll } },
        { "(\\d+)\\.(\\d+)\\.(\\d+)(?:-([0-9A-Za-z-.]+))?(?:\\+([0-9A-Za-z-.]+))?"_s, { } },
        { "^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$"_s, { Flags::IgnoreCase } },
        { "^(?:(?:25[0-5]|2[0-4]\\d|1?\\d?\\d)(?:\\.(?!$)|$)){4}$"_s, { } },
        { "(?:^|,)(\"(?:[^\"]|\"\")*\"|[^,]*)"_s, { Flags::Global } },
        { "\\$\\{([^}]+)\\}"_s, { Flags::Global } },
        { "^\\s*(?:\\/\\/|#).*$"_s, { Flags::Multiline, Flags::Global } },
        { "([a-z])([A-Z])"_s, { Flags::Global } },
        { "[\\u0300-\\u036f]"_s, { Flags::Global } },
        { "^\\+?(\\d{1,3})?[-. (]*(\\d{3})[-. )]*(\\d{3})[-. ]*(\\d{4})$"_s, { } },
        { "^(?=.*[a-z])(?=.*[A-Z])(?=.*\\d)(?=.*[^\\w\\s]).{8,}$"_s, { } },
        { "\\s*,\\s*"_s, { Flags::Global } },
        { "(?:^|[^\\\\])\\\\(?:\\\\\\\\)*\\\"[^\\\"]*$"_s, { } },
        { "^(?:[a-z0-9+\\/]{4})*(?:[a-z0-9+\\/]{2}==|[a-z0-9+\\/]{3}=)?$"_s, { Flags::IgnoreCase } },
        { "\\bfunction\\s*\\(([^)]*)\\)"_s, { Flags::Global } },
        { "^\\/\\*[\\s\\S]*?\\*\\/"_s, { } },
        { "(['\"])(?:(?!\\1)[^\\\\]|\\\\.)*\\1"_s, { Flags::Global } },
        { "^([^:\\/?#]+):(?:\\/\\/([^\\/?#]*))?([^?#]*)(?:\\?([^#]*))?(?:#(.*))?"_s, { } },
        { "\\p{L}[\\p{L}\\p{Nd}_]*"_s, { Flags::Unicode, Flags::Global } },
        { "^(?<scheme>[a-z][a-z0-9+.-]*):\\/\\/(?<host>[^\\/:]+)(?::(?<port>\\d+))?"_s, { Flags::IgnoreCase } },
        { "\\r\\n|\\r|\\n"_s, { Flags::Global } },
        { "[&<>\"']"_s, { Flags::Global } },
        { "%[0-9a-f]{2}"_s, { Flags::Global, Flags::IgnoreCase } },
        { "^(?:\\+|-)?(?:\\d+\\.?\\d*|\\.\\d+)(?:e[+-]?\\d+)?$"_s, { Flags::IgnoreCase } },
        { "(\\w+)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|(\\S+))"_s, { Flags::Global } },
        { "^\\s*[-*+]\\s+(.+)$"_s, { Flags::Multiline } },
        { "\\b(?:true|false|null|undefined|NaN|Infinity)\\b"_s, { Flags::Global } },
        { "(?<=\\d)(?=(\\d{3})+(?!\\d))"_s, { Flags::Global } },
        { "^[\\w.+-]+@(?:[\\w-]+\\.)+[\\w-]{2,}$"_s, { Flags::Unicode } },
        { "(.)\\1{2,}"_s, { Flags::Global } },
        { "^(?:[01]\\d|2[0-3]):[0-5]\\d(?::[0-5]\\d)?$"_s, { } },
        { "\\.(?:png|jpe?g|gif|webp|avif|svg)(?:\\?.*)?$"_s, { Flags::IgnoreCase } },
        { "(?:\\d{1,3},)*\\d{1,3}(?:\\.\\d+)?"_s, { } },
    };
}

static Vector<String> sampleSubjects()
{
    return {
        "user.name+tag@example-host.co.uk"_s,
        "https://www.example.com:8080/path/to/page.html?query=1&b=2#frag"_s,
        "2026-10-24T13:45:09.123Z"_s,
        "  const value = 'a \"quoted\" string' + 12345.678px; // comment\n"_s,
        "<div class=\"x\">hello <b>world</b></div>"_s,
    };
}

static Vector<PatternSpec> allFlagCombinations(const Vector<PatternSpec>& patterns)
{
    Vector<PatternSpec> result;
    for (auto& spec : patterns) {
        result.append(spec);
        result.append({ spec.pattern, spec.flags | Flags::Unicode });
        result.append({ spec.pattern, spec.flags | Flags::UnicodeSets });
        result.append({ spec.pattern, spec.flags | Flags::IgnoreCase | Flags::Unicode });
    }
    return result;
}

// Patterns the parser rejects, one for most error codes, and under each of the flag sets that change what is an error.
static Vector<PatternSpec> invalidPatterns()
{
    Vector<PatternSpec> patterns {
        { "("_s, { } }, { ")"_s, { } }, { "[a"_s, { } }, { "[b-a]"_s, { } }, { "a{2,1}"_s, { } }, { "*a"_s, { } },
        { "a**"_s, { } }, { "+"_s, { } }, { "?"_s, { } }, { "a\\"_s, { } }, { "(?"_s, { } }, { "(?:a"_s, { } },
        { "(?<n>a)(?<n>b)"_s, { } }, { "(?<1a>x)"_s, { } }, { "(?<n"_s, { } }, { "\\k<x>"_s, { Flags::Unicode } },
        { "(?<a>x)\\k<b>"_s, { } }, { "\\p{Foo}"_s, { Flags::Unicode } }, { "\\p{L"_s, { Flags::Unicode } },
        { "\\u{110000}"_s, { Flags::Unicode } }, { "\\u{12"_s, { Flags::Unicode } }, { "{1}"_s, { Flags::Unicode } },
        { "a{1"_s, { Flags::Unicode } }, { "\\c"_s, { Flags::Unicode } }, { "\\-"_s, { Flags::Unicode } },
        { "\\_"_s, { Flags::Unicode } }, { "[\\d-a]"_s, { Flags::Unicode } }, { "\\1"_s, { Flags::Unicode } },
        { "(?=a)*"_s, { Flags::Unicode } }, { "(?<=a)+"_s, { } }, { "(?<!a)?"_s, { } }, { "(?i-i:a)"_s, { } },
        { "(?ii:a)"_s, { } }, { "(?-:a)"_s, { } }, { "(?z:a)"_s, { } }, { "[\\p{L}--"_s, { Flags::UnicodeSets } },
        { "[a&&&b]"_s, { Flags::UnicodeSets } }, { "[(]"_s, { Flags::UnicodeSets } }, { "[a--b&&c]"_s, { Flags::UnicodeSets } },
        { "[\\q{abc]"_s, { Flags::UnicodeSets } }, { "[^\\q{ab}]"_s, { Flags::UnicodeSets } },
        { "\\P{RGI_Emoji}"_s, { Flags::UnicodeSets } }, { "[\\P{Emoji_Keycap_Sequence}]"_s, { Flags::UnicodeSets } },
        { "(?<a>x)|(?<a>y)(?<a>z)"_s, { } }, { "a|*"_s, { } }, { "^*"_s, { } }, { "\\b+"_s, { Flags::Unicode } },
        { "x{99999999999999999999}"_s, { } }, { "[z-a]"_s, { Flags::Unicode } }, { "\\00"_s, { Flags::Unicode } },
    };

    // Nesting and size limits.
    StringBuilder deep;
    for (unsigned i = 0; i < 1000; ++i)
        deep.append("(?:"_s);
    deep.append('a');
    for (unsigned i = 0; i < 1000; ++i)
        deep.append(')');
    patterns.append({ deep.toString(), { } });

    StringBuilder unclosed;
    for (unsigned i = 0; i < 1000; ++i)
        unclosed.append('(');
    patterns.append({ unclosed.toString(), { } });

    StringBuilder groups;
    for (unsigned i = 0; i < 70000; ++i)
        groups.append("(a)"_s);
    patterns.append({ groups.toString(), { } });

    StringBuilder alternatives;
    for (unsigned i = 0; i < 70000; ++i)
        alternatives.append("a|"_s);
    patterns.append({ alternatives.toString(), { } });
    return patterns;
}

} // namespace

// Does nothing: the time of a process that runs only this TEST is its start-up, which a timing of the others can subtract.
TEST(YarrJITBench, StartUp)
{
}

// Patterns pages compile, as the first match of each compiles it.
static Shape compileRealisticShape()
{
    return { realisticPatterns(), sampleSubjects() };
}

TEST(YarrJITBench, CompileRealistic)
{
    runCompileBenchmark("CompileRealistic"_s, compileRealisticShape(), 10000, 0x181812293ea13dbc);
}

// The same patterns, each also under /u, /v and /iu, which change the character classes and the surrogate handling.
static Shape compileRealisticUnicodeShape()
{
    return { allFlagCombinations(realisticPatterns()), sampleSubjects() };
}

TEST(YarrJITBench, CompileRealisticUnicode)
{
    runCompileBenchmark("CompileRealisticUnicode"_s, compileRealisticUnicodeShape(), 2500, 0xeab62df8466cba9c);
}

// A few generated patterns whose size is the point: a long alternation of words, a long sequence of groups, a class of
// hundreds of ranges, and alternatives that share a prefix.
static Shape compileLargeShape()
{
    Generator generator(21);
    auto syllables = WTF::toArray<ASCIILiteral>({ "ka"_s, "to"_s, "mi"_s, "ra"_s, "ne"_s, "so"_s, "lu"_s, "vi"_s, "da"_s, "po"_s });
    auto word = [&] {
        StringBuilder builder;
        for (unsigned i = 0, count = 2 + generator.below(3); i < count; ++i)
            builder.append(syllables[generator.below(syllables.size())]);
        return builder.toString();
    };

    StringBuilder alternation;
    for (unsigned i = 0; i < 400; ++i)
        alternation.append(i ? "|"_s : ""_s, word());

    StringBuilder sequence;
    for (unsigned i = 0; i < 200; ++i)
        sequence.append("(?:[a-f0-9]{2}-|"_s, word(), ")?"_s);

    StringBuilder ranges;
    ranges.append('[');
    for (unsigned i = 0; i < 400; ++i) {
        char32_t low = 0x100 + 7 * i;
        ranges.append("\\u{"_s, hex(static_cast<unsigned>(low)), "}-\\u{"_s, hex(static_cast<unsigned>(low + 2 + generator.below(3))), '}');
    }
    ranges.append(']');

    StringBuilder shared;
    for (unsigned i = 0; i < 150; ++i)
        shared.append(i ? "|"_s : ""_s, "\\bfoo"_s, i, "\\d{2,4}"_s, word(), "\\b"_s);

    Vector<PatternSpec> patterns {
        { alternation.toString(), { } },
        { alternation.toString(), { Flags::IgnoreCase } },
        { sequence.toString(), { } },
        { ranges.toString(), { Flags::Unicode } },
        { shared.toString(), { } },
    };
    Vector<String> subjects { "kamira tolu 0x1f-ab foo7123 nesolu"_s, "no match at all in this subject"_s };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, CompileLarge)
{
    runCompileBenchmark("CompileLarge"_s, compileLargeShape(), 1500, 0xd0eabafbecacb49c);
}

// Class set operations, string literals and properties under the v flag, and the same properties under u.
static Shape classSetsShape()
{
    Vector<PatternSpec> patterns {
        { "[\\p{L}--[a-z]]+"_s, { Flags::UnicodeSets } },
        { "[[a-z]&&[^aeiou]]+"_s, { Flags::UnicodeSets } },
        { "[\\p{Nd}\\q{needle|fox|dog}]+"_s, { Flags::UnicodeSets } },
        { "[\\p{Script=Greek}&&\\p{Lu}]"_s, { Flags::UnicodeSets } },
        { "[[\\p{L}\\p{N}]--[\\p{Nd}--[0-5]]]+"_s, { Flags::UnicodeSets } },
        { "[\\q{abc|abd|aef|g}a-c]+"_s, { Flags::UnicodeSets, Flags::IgnoreCase } },
        { "[^\\p{ASCII}--\\p{Lu}]"_s, { Flags::UnicodeSets } },
        { "\\p{Emoji_Keycap_Sequence}+"_s, { Flags::UnicodeSets } },
        { "[\\p{RGI_Emoji}--\\q{\\u{1F600}}]"_s, { Flags::UnicodeSets } },
        { "\\p{Lu}\\p{Ll}+\\P{L}"_s, { Flags::Unicode } },
        { "[\\p{Script_Extensions=Latin}\\p{Mn}]+"_s, { Flags::Unicode } },
        { "\\p{ID_Start}\\p{ID_Continue}*"_s, { Flags::Unicode } },
        { "[\\d\\s\\w--\\W]"_s, { Flags::UnicodeSets } },
        { "[a-zA-Z\\u00C0-\\u024F\\u0370-\\u03FF\\u0400-\\u04FF]+"_s, { Flags::Unicode } },
    };
    Vector<String> subjects { utf8("Hello W\u00f6rld \u03a3\u03bf\u03c6\u03af\u03b1 12345 needle \U0001F600 1\uFE0F\u20E3"), utf8("abcabdaefg 3 \u0391\u0392\u0393") };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, ClassSets)
{
    runCompileBenchmark("ClassSets"_s, classSetsShape(), 60, 0xc05d7f3875e2d21b);
}

// Case-insensitive matching where canonicalization is not the identity: Latin-1, Greek, Kelvin sign, long s, sharp s.
static Shape caseInsensitiveUnicodeShape()
{
    Vector<PatternSpec> patterns {
        { "stra\\u00dfe"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "\\u212a[a-z]+"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "\\u017f+k"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "[\\u03c3\\u03c2]\\u03bf\\u03c6\\u03af\\u03b1"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "\\u03a3\\u039f\\u03a6\\u038a\\u0391"_s, { Flags::IgnoreCase } },
        { "[\\u00c0-\\u00de]+"_s, { Flags::IgnoreCase } },
        { "[\\u00c0-\\u00de]+"_s, { Flags::IgnoreCase, Flags::UnicodeSets } },
        { "\\u1e9e|ss"_s, { Flags::IgnoreCase, Flags::UnicodeSets } },
        { "[^\\u0130\\u0131]i"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "\\u{10400}\\u{10428}"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "[\\u{10400}-\\u{1044f}]+"_s, { Flags::IgnoreCase, Flags::UnicodeSets } },
        { "(?i:\\u00e9)caf\\u00c9"_s, { Flags::Unicode } },
        { "(\\u212a)\\1"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "\\w+\\u2126\\b"_s, { Flags::IgnoreCase, Flags::Unicode } },
        { "HELLO WORLD"_s, { Flags::IgnoreCase } },
        { "[a-zA-Z]+\\d*[\\u0100-\\u017f]"_s, { Flags::IgnoreCase, Flags::Unicode } },
    };
    Vector<String> subjects { utf8("Stra\u00dfe STRASSE \u212aelvin kelvin \u017f\u017fk \u03a3\u039f\u03a6\u038a\u0391 \U00010400\U00010428 caf\u00c9"), "hello world"_s };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, CaseInsensitiveUnicode)
{
    runCompileBenchmark("CaseInsensitiveUnicode"_s, caseInsensitiveUnicodeShape(), 25000, 0x305f876b48ad79af);
}

// Named groups, duplicate names in alternatives, and named references.
static Shape namedGroupsShape()
{
    Vector<PatternSpec> patterns {
        { "(?<year>\\d{4})-(?<month>\\d{2})-(?<day>\\d{2})"_s, { } },
        { "(?<year>\\d{4})-(?<month>\\d{2})-\\d{2}|(?<month>\\d{2})\\/\\d{2}\\/(?<year>\\d{4})"_s, { } },
        { "(?<quote>['\"]).*?\\k<quote>"_s, { } },
        { "(?<a>x)(?<b>y)(?<c>z)(?<d>w)(?<e>v)(?<f>u)(?<g>t)(?<h>s)"_s, { } },
        { "(?:(?<n>a)|(?<n>b)|(?<n>c))\\k<n>"_s, { } },
        { "(?<\\u{61}bc>z)\\k<\\u{61}bc>"_s, { Flags::Unicode } },
        { "(?<first>\\p{L}+)\\s(?<last>\\p{L}+)"_s, { Flags::UnicodeSets } },
        { "^(?<scheme>[a-z]+):\\/\\/(?<host>[^\\/:]+)(?::(?<port>\\d+))?(?<path>\\/[^?#]*)?"_s, { Flags::IgnoreCase } },
        { "(?<x>a)(?<y>(?<z>b)c)?"_s, { Flags::HasIndices } },
    };
    Vector<String> subjects { "2026-10-24 and 10/24/2026 'quoted' xyzwvuts aa bb Jane Doe"_s, "https://host:80/path?x"_s };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, NamedGroups)
{
    runCompileBenchmark("NamedGroups"_s, namedGroupsShape(), 45000, 0x4d067a457dcc31e5);
}

// The syntax check the JavaScript parser makes of each regular expression literal.
TEST(YarrJITBench, CheckSyntax)
{
    JSC::initialize();
    auto patterns = allFlagCombinations(realisticPatterns());

    auto runOnce = [&](Checksum* checksum) {
        for (unsigned copy = 0; copy < 6; ++copy) {
            for (auto& spec : patterns) {
                auto errorCode = JSC::Yarr::checkSyntax(spec.pattern, flagLetters(spec.flags));
                if (checksum)
                    checksum->add(static_cast<uint64_t>(errorCode));
            }
        }
    };

    Checksum checksum;
    runOnce(&checksum);
    checkChecksum(checksum.value, 0x9ddcc884b63b8583);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : patterns)
        bytesPerRound += 6 * byteLength(spec.pattern);
    constexpr unsigned rounds = 11000;
    auto start = MonotonicTime::now();
    for (unsigned i = 0; i < rounds; ++i)
        runOnce(nullptr);
    double seconds = (MonotonicTime::now() - start).seconds();
    report("CheckSyntax"_s, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// The syntax check's error paths: the error code of each invalid pattern.
TEST(YarrJITBench, CheckSyntaxErrors)
{
    JSC::initialize();
    auto patterns = invalidPatterns();

    auto runOnce = [&](Checksum* checksum) {
        for (auto& spec : patterns) {
            auto errorCode = JSC::Yarr::checkSyntax(spec.pattern, flagLetters(spec.flags));
            if (checksum)
                checksum->add(static_cast<uint64_t>(errorCode));
        }
    };

    Checksum checksum;
    runOnce(&checksum);
    checkChecksum(checksum.value, 0xd844ac9c4784a635);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : patterns)
        bytesPerRound += byteLength(spec.pattern);
    constexpr unsigned rounds = 2600;
    auto start = MonotonicTime::now();
    for (unsigned i = 0; i < rounds; ++i)
        runOnce(nullptr);
    double seconds = (MonotonicTime::now() - start).seconds();
    report("CheckSyntaxErrors"_s, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// The 8-bit match-only code that the DFG and FTL emit inline for the test of a constant regular expression: the compile
// that says whether the pattern can be inlined, then Yarr::jitCompileInlinedTest into a CCallHelpers of the test's own,
// linked as the compiler links it.
static void compileInlinedTest(JSC::VM& vm, const PatternSpec& spec, Checksum* checksum)
{
    using namespace JSC::Yarr;

    ErrorCode errorCode { };
    YarrPattern pattern(spec.pattern, spec.flags, errorCode, ExecutionMode::MatchOnly);
    if (checksum)
        checksum->add(static_cast<uint64_t>(errorCode));
    if (errorCode != ErrorCode::NoError || pattern.m_containsUnsignedLengthPattern)
        return;

    YarrCodeBlock codeBlock(nullptr);
    jitCompile(spec.pattern, spec.flags, CharSize::Char8, std::nullopt, &vm, codeBlock, ExecutionMode::MatchOnly, pattern.m_model.get());
    auto& stats = codeBlock.get8BitInlineStats();
    bool canInline = !codeBlock.failureReason() && stats.canInline();
    if (checksum) {
        auto failureReason = codeBlock.failureReason();
        checksum->add(failureReason ? static_cast<uint64_t>(*failureReason) : noFailure);
        checksum->add(canInline);
        checksum->add(stats.codeSize());
        checksum->add(stats.stackSize());
        checksum->add(stats.needsTemp2());
    }
    if (!canInline)
        return;

#if CPU(ARM64)
    JSC::CCallHelpers jit;
    YarrJITRegisters registers;
    registers.input = JSC::ARM64Registers::x0;
    registers.index = JSC::ARM64Registers::x1;
    registers.length = JSC::ARM64Registers::x2;
    registers.output = JSC::ARM64Registers::x3;
    registers.regT0 = JSC::ARM64Registers::x6;
    registers.regT1 = JSC::ARM64Registers::x7;
    if (stats.needsTemp2())
        registers.regT2 = JSC::ARM64Registers::x8;
    registers.returnRegister = JSC::ARM64Registers::x6;
    registers.returnRegister2 = JSC::ARM64Registers::x0;
    jit.move(JSC::CCallHelpers::TrustedImm32(0), registers.index);

    YarrBoyerMooreData boyerMooreData;
    jitCompileInlinedTest(spec.pattern, spec.flags, CharSize::Char8, &vm, boyerMooreData, jit, registers, stats.stackSize());

    JSC::LinkBuffer linkBuffer(jit, GLOBAL_THUNK_ID, JSC::LinkBuffer::Profile::YarrJIT);
    linkBuffer.finalizeCodeWithoutDisassembly<JSC::JITThunkPtrTag>("Yarr inline test benchmark"_s);
#endif
}

static Vector<PatternSpec> inlineTestPatterns()
{
    Vector<PatternSpec> patterns;
    for (auto source : WTF::toArray<ASCIILiteral>({
        "abc"_s, "[a-z]+\\d"_s, "^foo"_s, "\\d{3}-\\d{4}"_s, "(?:cat|dog)s?"_s, "\\bthe\\b"_s, "[aeiou]{2}"_s, "x+y"_s,
        "a.c"_s, "^\\s*$"_s, "\\w+@\\w+"_s, "colou?r"_s, "[0-9a-f]{6}"_s, "^#"_s, "\\.js$"_s, "hello|world"_s,
        "(?:ab)+c"_s, "[^x]y"_s, "\\d+$"_s, "q[uw]"_s, "needle in a haystack"_s, "(?:foo|bar|baz)+qux"_s,
        "^[a-z0-9_-]{3,16}$"_s, "\\bfunction\\b"_s }))
        patterns.append({ source, { } });
    patterns.append({ "[a-z]+"_s, { Flags::IgnoreCase } });
    patterns.append({ "^abc$"_s, { Flags::Multiline } });
    patterns.append({ "\\p{L}+"_s, { Flags::Unicode } });
    patterns.append({ "[\\u00e0-\\u00ff]x"_s, { Flags::IgnoreCase } });
    return patterns;
}

TEST(YarrJITBench, InlineTestCompile)
{
    JSC::initialize();
    auto patterns = inlineTestPatterns();

    auto runOnce = [&](JSC::VM& vm, Checksum* checksum) {
        for (auto& spec : patterns)
            compileInlinedTest(vm, spec, checksum);
    };

    Checksum checksum;
    withFreshVM([&](JSC::VM& vm) {
        runOnce(vm, &checksum);
    });
    checkChecksum(checksum.value, 0x923ab69b6edbab23);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : patterns)
        bytesPerRound += byteLength(spec.pattern);
    constexpr unsigned rounds = 23000;
    double seconds = 0;
    withFreshVM([&](JSC::VM& vm) {
        auto start = MonotonicTime::now();
        for (unsigned i = 0; i < rounds; ++i)
            runOnce(vm, nullptr);
        seconds = (MonotonicTime::now() - start).seconds();
    });
    report("InlineTestCompile"_s, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// The set of first characters of a pattern, which the DFG and the matcher use to skip the start positions that cannot match.
TEST(YarrJITBench, FirstCharacterBitmap)
{
    JSC::initialize();
    auto patterns = allFlagCombinations(realisticPatterns());

    auto runOnce = [&](Checksum* checksum) {
        for (auto& spec : patterns) {
            auto bitmap = JSC::Yarr::computeFirstCharacterBitmap(spec.pattern, spec.flags);
            if (!checksum)
                continue;
            checksum->add(!!bitmap);
            if (!bitmap)
                continue;
            for (unsigned i = 0; i < 256; ++i)
                checksum->add(bitmap->get(i));
        }
    };

    Checksum checksum;
    runOnce(&checksum);
    checkChecksum(checksum.value, 0x969357de819f0082);

    if (!runsBenchmarks())
        return;

    size_t bytesPerRound = 0;
    for (auto& spec : patterns)
        bytesPerRound += byteLength(spec.pattern);
    constexpr unsigned rounds = 8500;
    auto start = MonotonicTime::now();
    for (unsigned i = 0; i < rounds; ++i)
        runOnce(nullptr);
    double seconds = (MonotonicTime::now() - start).seconds();
    report("FirstCharacterBitmap"_s, seconds, static_cast<double>(bytesPerRound) * rounds, checksum.value);
}

// Patterns compiled and then run over text: compile time and the speed of the code it makes, together.
static Shape realisticMixShape()
{
    return { realisticPatterns(), { proseText(31, 1500) }, MatchKind::Scan };
}

TEST(YarrJITBench, RealisticMix)
{
    runCompileBenchmark("RealisticMix"_s, realisticMixShape(), 2500, 0xfd61b8df99752d2a);
}

// Patterns with a non-Latin-1 character, compiled and run on 16-bit subjects, and on the 8-bit subjects that cannot match.
static Shape wide16Shape()
{
    Vector<PatternSpec> patterns {
        { "\\u2603+"_s, { } },
        { "[\\u0100-\\u02ff]+x"_s, { } },
        { "\\u4e2d\\u6587[\\u4e00-\\u9fff]*"_s, { } },
        { "(?:\\u0416|\\u0436)\\u0435"_s, { Flags::IgnoreCase } },
        { "\\u{1F600}[\\u{1F600}-\\u{1F64F}]+"_s, { Flags::Unicode } },
        { "[^\\u0000-\\u00ff]+"_s, { } },
        { "\\u00e9+\\u2603?"_s, { } },
        { "\\p{Script=Han}+"_s, { Flags::Unicode } },
        { "\\ud83d\\ude00"_s, { } },
        { "^.\\u2603$"_s, { Flags::DotAll } },
        { "\\u0430[\\u0430-\\u044f]{2,5}"_s, { Flags::IgnoreCase } },
        { "[\\u3040-\\u309f\\u30a0-\\u30ff]+"_s, { } },
    };
    Vector<String> subjects {
        sixteenBit(utf8("plain text with snowman \u2603\u2603 and \u0416\u0435 more")),
        utf8("\u4e2d\u6587\u4e2d\u6587\u6587 \U0001F600\U0001F601 \u00e9\u00e9\u2603 \u0430\u0431\u0432\u0433"),
        utf8("latin one text only \u00e9"),
    };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, Wide16)
{
    runCompileBenchmark("Wide16"_s, wide16Shape(), 70000, 0x51b62b9395c0b373);
}

// Patterns the Boyer-Moore search applies to: a long literal prefix or an alternation of literals no shorter than the
// shortest, searched in a long subject that mostly lacks them.
static Shape boyerMooreShape()
{
    Vector<PatternSpec> patterns {
        { "needle in a haystack"_s, { } },
        { "(?:function|return|const|class|import|export)\\s"_s, { } },
        { "[a-z]needle[0-9]"_s, { } },
        { "quick brown|lazy dog|over the"_s, { Flags::IgnoreCase } },
        { "\\$\\d+\\.\\d\\d"_s, { } },
        { "Hello World|Hello Swift|Hello Yarr"_s, { } },
        { "(?:abcdefgh|abcdexyz|zzabcdef)q"_s, { } },
        { "xyz[0-9]{4}end"_s, { Flags::Multiline } },
        { "\\u00e9\\u00e8\\u00ea"_s, { } },
        { "regular expression"_s, { Flags::Unicode } },
    };
    Vector<String> subjects { proseText(41, 4000), sixteenBit(proseText(42, 2000)) };
    return { WTF::move(patterns), WTF::move(subjects), MatchKind::Scan };
}

TEST(YarrJITBench, BoyerMoore)
{
    runCompileBenchmark("BoyerMoore"_s, boyerMooreShape(), 3700, 0xbe1e50f449fb5e27);
}

// Back references, forward references, and lookarounds, which keep state across alternatives and backtrack into it.
static Shape backReferencesLookaroundsShape()
{
    Vector<PatternSpec> patterns {
        { "\\b(\\w+) \\1\\b"_s, { } },
        { "(['\"])[^'\"]*\\1"_s, { } },
        { "(?:\\2b|(a))+"_s, { } },
        { "(a*)b\\1+"_s, { } },
        { "(?<=\\$)\\d+(?=\\.)"_s, { } },
        { "\\b\\w+(?=ing\\b)"_s, { } },
        { "(?<!un)happy"_s, { } },
        { "(?<=(\\d)(\\d))x\\2\\1"_s, { } },
        { "(?=(a+))a*b\\1"_s, { } },
        { "(?!(a))\\1b"_s, { } },
        { "(?<=\\b(?:Mr|Mrs|Dr)\\. )[A-Z]\\w+"_s, { } },
        { "(?=.*\\d)(?=.*[a-z])(?=.*[A-Z]).{6,}"_s, { } },
        { "(?:(?=(\\w+))\\1:)+"_s, { Flags::IgnoreCase } },
        { "(\\w)(\\w)\\2\\1"_s, { Flags::Unicode } },
        { "(?<a>.)\\k<a>(?<=\\k<a>\\k<a>)"_s, { } },
    };
    Vector<String> subjects { proseText(51, 800) };
    return { WTF::move(patterns), WTF::move(subjects), MatchKind::Scan };
}

TEST(YarrJITBench, BackReferencesLookarounds)
{
    runCompileBenchmark("BackReferencesLookarounds"_s, backReferencesLookaroundsShape(), 3800, 0x0a0b4cf082cab834);
}

// Sticky and multiline flags, anchors, and the dot-all and has-indices variants.
static Shape stickyMultilineShape()
{
    Vector<PatternSpec> patterns {
        { "\\w+"_s, { Flags::Sticky } },
        { "\\s*(\\d+|[a-z]+|.)"_s, { Flags::Sticky, Flags::Global } },
        { "^\\w+"_s, { Flags::Multiline } },
        { "\\w+$"_s, { Flags::Multiline } },
        { "^$"_s, { Flags::Multiline, Flags::Global } },
        { "^.*\\.$"_s, { Flags::Multiline } },
        { ".+"_s, { Flags::DotAll } },
        { "(?:^|\\n)\\s*(\\w+):"_s, { Flags::Multiline, Flags::Sticky } },
        { "^\\s*\\/\\/.*$"_s, { Flags::Multiline, Flags::IgnoreCase, Flags::HasIndices } },
        { "\\bthe\\b"_s, { Flags::Sticky, Flags::IgnoreCase } },
        { "\\B\\w"_s, { Flags::Sticky, Flags::Unicode } },
        { "(?:^|(?<=\\n))\\d+"_s, { Flags::Multiline, Flags::Unicode } },
    };
    Vector<String> subjects { proseText(61, 600) };
    return { WTF::move(patterns), WTF::move(subjects), MatchKind::Scan };
}

TEST(YarrJITBench, StickyMultiline)
{
    runCompileBenchmark("StickyMultiline"_s, stickyMultilineShape(), 22000, 0x44a7852774997922);
}

// Quantifier counts from small to the largest the parser accepts, fixed, bounded and open, on a literal, a class and a group.
static Shape largeQuantifiersShape()
{
    Vector<PatternSpec> patterns {
        { "a{10}"_s, { } },
        { "a{100}"_s, { } },
        { "a{1000}"_s, { } },
        { "a{10000}"_s, { } },
        { "[a-z]{1,1000}x"_s, { } },
        { "[a-z]{0,65535}x"_s, { } },
        { "\\d{3,}"_s, { } },
        { "x{0,4294967295}y"_s, { } },
        { "(?:ab){0,500}c"_s, { } },
        { "(?:ab){500,}c"_s, { } },
        { "(?:a|b){200}c"_s, { } },
        { "(a{10}){10}"_s, { } },
        { "(?:a{100}){100}"_s, { } },
        { "(?:(?:a{2}){3}){4}b"_s, { } },
        { "a{4294967295}"_s, { } },
        { "(?:x?){1000}"_s, { } },
        { "\\w{50}\\d{50}\\s{50}"_s, { Flags::Unicode } },
    };
    Vector<String> subjects { "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaab"_s, "ababababab c"_s };
    return { WTF::move(patterns), WTF::move(subjects) };
}

TEST(YarrJITBench, LargeQuantifiers)
{
    runCompileBenchmark("LargeQuantifiers"_s, largeQuantifiersShape(), 55000, 0x8f68e4f7dac24846);
}

// The compile through the match-only entry, which makes a different JIT code with no capture stores.
static Shape matchOnlyShape()
{
    return { realisticPatterns(), sampleSubjects(), MatchKind::MatchOnly };
}

TEST(YarrJITBench, MatchOnly)
{
    runCompileBenchmark("MatchOnly"_s, matchOnlyShape(), 10000, 0x2675ee080986c341);
}

// Patterns the parser rejects, each with the error it gives: the parser and the pattern compiler alone, for every code.
TEST(YarrJITBench, ParseErrors)
{
    runParseBenchmark("ParseErrors"_s, invalidPatterns(), 250, 0x49ae2bfa087c5915);
}

// Valid patterns through the parser and pattern compiler, with no JIT.
TEST(YarrJITBench, ParseOnly)
{
    runParseBenchmark("ParseOnly"_s, allFlagCombinations(realisticPatterns()), 8500, 0xd0eb57c3e3b8d520);
}

} // namespace TestWebKitAPI

#endif // ENABLE(YARR_JIT)
