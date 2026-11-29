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
#include <JavaScriptCore/APICast.h>
#include <JavaScriptCore/Exception.h>
#include <JavaScriptCore/InitializeThreading.h>
#include <JavaScriptCore/JSLock.h>
#include <JavaScriptCore/JavaScript.h>
#include <JavaScriptCore/Options.h>
#include <JavaScriptCore/RegExp.h>
#include <JavaScriptCore/RegularExpression.h>
#include <JavaScriptCore/TopExceptionScope.h>
#include <JavaScriptCore/VM.h>
#include <JavaScriptCore/Yarr.h>
#include <JavaScriptCore/YarrErrorCode.h>
#include <JavaScriptCore/YarrFlags.h>
#include <JavaScriptCore/YarrJIT.h>
#include <JavaScriptCore/YarrJITTestEntries.h>
#include <JavaScriptCore/YarrSyntaxChecker.h>
#include <array>
#include <atomic>
#include <string>
#include <wtf/Threading.h>
#include <wtf/Vector.h>
#include <wtf/text/MakeString.h>
#include <wtf/text/StringBuilder.h>
#include <wtf/text/StringView.h>

namespace TestWebKitAPI {

using JSC::Yarr::RegularExpression;

TEST(JavaScriptCore_RegularExpression, DuplicateNamedCaptureGroupSimple)
{
    JSC::initialize();

    RegularExpression re("(?<a>x)|(?<a>y)"_s, { JSC::Yarr::Flags::UnicodeSets });
    EXPECT_TRUE(re.isValid());

    int matchLength = 0;
    EXPECT_EQ(0, re.match("x"_s, 0, &matchLength));
    EXPECT_EQ(1, matchLength);

    EXPECT_EQ(0, re.match("y"_s, 0, &matchLength));
    EXPECT_EQ(1, matchLength);
}

TEST(JavaScriptCore_RegularExpression, DuplicateNamedCaptureGroupMultiple)
{
    JSC::initialize();

    RegularExpression re("(?<a>x)|(?<a>y)|(?<b>x)|(?<b>y)|(?<c>x)|(?<c>y)"_s, { JSC::Yarr::Flags::UnicodeSets });
    EXPECT_TRUE(re.isValid());

    int matchLength = 0;
    EXPECT_EQ(0, re.match("x"_s, 0, &matchLength));
    EXPECT_EQ(1, matchLength);

    EXPECT_EQ(0, re.match("y"_s, 0, &matchLength));
    EXPECT_EQ(1, matchLength);
}

TEST(JavaScriptCore_RegularExpression, DuplicateNamedCaptureGroupNoMatch)
{
    JSC::initialize();

    RegularExpression re("(?<a>x)|(?<a>y)"_s, { JSC::Yarr::Flags::UnicodeSets });
    EXPECT_TRUE(re.isValid());

    int matchLength = 0;
    EXPECT_EQ(-1, re.match("z"_s, 0, &matchLength));
}

TEST(JavaScriptCore_RegularExpression, DuplicateNamedCaptureGroupSearchRev)
{
    JSC::initialize();

    RegularExpression re("(?<a>x)|(?<a>y)"_s, { JSC::Yarr::Flags::UnicodeSets });
    EXPECT_TRUE(re.isValid());

    EXPECT_EQ(3, re.searchRev("abxyz"_s));
    EXPECT_EQ(1, re.matchedLength());
}

static String repeatedString(ASCIILiteral piece, unsigned count)
{
    StringBuilder builder;
    for (unsigned i = 0; i < count; ++i)
        builder.append(piece);
    return builder.toString();
}

// The parser keeps the types of the open parentheses 32 to a word and pushes each further 32 levels into an outer word:
// nest past 32 and 64 with every type, and check that the type of a level in an outer word is still known when that
// word is popped.
TEST(JavaScriptCore_RegularExpression, CheckSyntaxDeepNesting)
{
    JSC::initialize();
    using JSC::Yarr::ErrorCode;
    static constexpr ASCIILiteral types[] = { "("_s, "(?:"_s, "(?="_s, "(?!"_s, "(?<="_s, "(?<!"_s };
    for (unsigned depth : { 31u, 32u, 33u, 63u, 64u, 65u, 129u }) {
        StringBuilder opens;
        for (unsigned i = 0; i < depth; ++i)
            opens.append(types[i % std::size(types)]);
        auto prefix = makeString(opens.toString(), 'a');
        EXPECT_EQ(ErrorCode::NoError, JSC::Yarr::checkSyntax(makeString(prefix, repeatedString(")"_s, depth)), ""_s)) << depth;
        EXPECT_EQ(ErrorCode::MissingParentheses, JSC::Yarr::checkSyntax(makeString(prefix, repeatedString(")"_s, depth - 1)), ""_s)) << depth;
        EXPECT_EQ(ErrorCode::ParenthesesUnmatched, JSC::Yarr::checkSyntax(makeString(prefix, repeatedString(")"_s, depth + 1)), ""_s)) << depth;
    }

    // A lookbehind can never be quantified, a lookahead only without the u flag; the quantified group is at level 32,
    // 33, 64 or 65, and 40 levels nested in it push and pop the level's outer word.
    for (unsigned level : { 32u, 33u, 64u, 65u }) {
        auto quantified = [&](ASCIILiteral type, ASCIILiteral flags) {
            return JSC::Yarr::checkSyntax(makeString(repeatedString("("_s, level - 1), type, repeatedString("("_s, 40), 'a', repeatedString(")"_s, 40), ")*"_s, repeatedString(")"_s, level - 1)), flags);
        };
        EXPECT_EQ(ErrorCode::CantQuantifyAtom, quantified("(?<="_s, ""_s)) << level;
        EXPECT_EQ(ErrorCode::CantQuantifyAtom, quantified("(?<="_s, "u"_s)) << level;
        EXPECT_EQ(ErrorCode::NoError, quantified("("_s, ""_s)) << level;
        EXPECT_EQ(ErrorCode::NoError, quantified("("_s, "u"_s)) << level;
        EXPECT_EQ(ErrorCode::NoError, quantified("(?="_s, ""_s)) << level;
        EXPECT_EQ(ErrorCode::QuantifierWithoutAtom, quantified("(?="_s, "u"_s)) << level;
    }

    // Push an outer word, unwind below it, push again, then quantify the outermost group.
    auto overflowTwice = makeString(repeatedString("("_s, 70), 'a', repeatedString(")"_s, 60), repeatedString("("_s, 60), 'b', repeatedString(")"_s, 70), ")+"_s);
    EXPECT_EQ(ErrorCode::CantQuantifyAtom, JSC::Yarr::checkSyntax(makeString("(?<="_s, overflowTwice), ""_s));
    EXPECT_EQ(ErrorCode::NoError, JSC::Yarr::checkSyntax(makeString("(?:"_s, overflowTwice), ""_s));
}

// The parser keeps no per-level name sets until the first named group, then builds one per open level: name a group
// first at depth 3 or more (and past an outer word of the parentheses stack), and check duplicates at, below and above
// it.
TEST(JavaScriptCore_RegularExpression, CheckSyntaxNamedGroupInsideParentheses)
{
    JSC::initialize();
    using JSC::Yarr::ErrorCode;
    for (unsigned depth : { 3u, 4u, 33u, 65u }) {
        auto open = repeatedString("("_s, depth);
        auto close = repeatedString(")"_s, depth);
        auto check = [](const String& pattern, ASCIILiteral flags = ""_s) {
            return JSC::Yarr::checkSyntax(pattern, flags);
        };
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<n>a)"_s, close))) << depth;
        EXPECT_EQ(ErrorCode::DuplicateGroupName, check(makeString(open, "(?<n>a)"_s, close, "(?<n>b)"_s))) << depth;
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<n>a)|(?<n>b)"_s, close))) << depth;
        EXPECT_EQ(ErrorCode::DuplicateGroupName, check(makeString(open, "(?<n>a)(?<n>b)"_s, close))) << depth;
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<n>a)"_s, close, "|(?<n>b)"_s))) << depth;
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<n>a)"_s, close, "\\k<n>"_s))) << depth;
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<n>a)|"_s, open, "(?<n>b)"_s, close, close), "u"_s)) << depth;
        EXPECT_EQ(ErrorCode::NoError, check(makeString(open, "(?<m>a)"_s, close, '|', open, "(?<n>a)(?<m>b)"_s, close), "v"_s)) << depth;
    }
}

#if ENABLE(YARR_JIT) || !OS(WINDOWS)
static std::string toStdString(JSGlobalContextRef context, JSValueRef value)
{
    JSStringRef string = JSValueToStringCopy(context, value, nullptr);
    Vector<char> buffer(JSStringGetMaximumUTF8CStringSize(string));
    JSStringGetUTF8CString(string, buffer.mutableSpan().data(), buffer.size());
    JSStringRelease(string);
    return std::string(buffer.span().data());
}

static std::string evaluateToString(JSGlobalContextRef context, const char* script)
{
    JSStringRef source = JSStringCreateWithUTF8CString(script);
    JSValueRef exception = nullptr;
    JSValueRef value = JSEvaluateScript(context, source, nullptr, nullptr, 1, &exception);
    JSStringRelease(source);
    return toStdString(context, exception ? exception : value);
}
#endif

#if ENABLE(YARR_JIT) && CPU(ARM64) && !CPU(ARM64E) && !OS(WINDOWS)
// Each table-member case traps (an empty, wrong-kind or out-of-range table id; a pending word count
// that is not the adder's; a bit table whose word indices or sizes break its limit; a state that dies holding its
// Boyer-Moore maps), and the same steps made right return.
TEST(YarrJITDeathTest, TableMembersTrap)
{
    JSC::initialize();
    using namespace JSC::Yarr;
    ::testing::FLAGS_gtest_death_test_style = "threadsafe";
    // YarrJITTestEntries.cpp's YarrJITSwiftAssemblerTableTrapTest cases 0 to 22 (case 16: a shared class index of
    // 10; 17-22: the Unicode property, canonical set and canonical range wrappers' bounds).
    for (uint32_t testCase = 0; testCase < yarrJITTableTrapCaseCountForTesting; ++testCase) {
        yarrJITTableTrapForTesting(testCase, true);
        EXPECT_DEATH_IF_SUPPORTED(yarrJITTableTrapForTesting(testCase, false), "") << "case " << testCase;
    }
}

// Each frame-member case traps (a thunk call or an epilogue with no prologue, a second prologue, a
// prologue after the context's first instruction, a return without a frame after the prologue, a label at the
// prologue's address), and the same steps made right return.
TEST(YarrJITDeathTest, FrameMembersTrap)
{
    JSC::initialize();
    using namespace JSC::Yarr;
    auto trap = yarrJITFrameTrapForTesting;
    auto& vm = JSC::VM::create(JSC::HeapType::Large).leakRef();
    JSC::JSLockHolder locker(vm);
    ::testing::FLAGS_gtest_death_test_style = "threadsafe";
    for (auto testCase : yarrJITFrameTrapCasesForTesting) {
        trap(&vm, testCase, true);
        EXPECT_DEATH_IF_SUPPORTED(trap(&vm, testCase, false), "") << "case " << static_cast<uint32_t>(testCase);
    }
}

// The JIT cage's and disassembler's members trap (callee saves on ARM64, the JIT cage's entry and return off ARM64E, a
// borrowed state's prologue, epilogue and frameless return, and the disassembler's marks out of range, twice, out of
// order (Swift's markDisassembly*), at a lower offset or after EndOfCode), and the same steps made right return.
TEST(YarrJITDeathTest, CageAndDisassemblyMembersTrap)
{
    JSC::initialize();
    using namespace JSC::Yarr;
    auto trap = yarrJITCageAndDisassemblyTrapForTesting;
    auto& vm = JSC::VM::create(JSC::HeapType::Large).leakRef();
    JSC::JSLockHolder locker(vm);
    ::testing::FLAGS_gtest_death_test_style = "threadsafe";
    // Case 12: a thunk call with no VM.
    for (uint32_t testCase = 0; testCase < yarrJITCageAndDisassemblyTrapFirstCageCaseForTesting; ++testCase) {
        trap(&vm, testCase, true);
        EXPECT_DEATH_IF_SUPPORTED(trap(&vm, testCase, false), "") << "case " << testCase;
    }
    // Under the JIT cage (ARM64E with Options::useJITCage(), which needs the internal SDK and the verified-JIT
    // entitlement), the cage's entry after a label at the start, a prologue and a frameless return trap, and the cage's
    // entry and return in their place return: cases 13 to yarrJITCageAndDisassemblyTrapCaseCountForTesting - 1.
    // Elsewhere the valid steps trap too, so they are not run. Off ARM64E the assembler's cage is off whatever the
    // option says.
#if CPU(ARM64E)
    bool jitCage = JSC::Options::useJITCage();
#else
    bool jitCage = false;
#endif
    // TestsController reports a skipped test as a failure.
    if (!jitCage)
        return;
    for (uint32_t testCase = yarrJITCageAndDisassemblyTrapFirstCageCaseForTesting; testCase < yarrJITCageAndDisassemblyTrapCaseCountForTesting; ++testCase) {
        trap(&vm, testCase, true);
        EXPECT_DEATH_IF_SUPPORTED(trap(&vm, testCase, false), "") << "case " << testCase;
    }
}

// Each case runs on reused buffers: a take of an empty jump slot, a read of an empty label slot, a nested context, and
// each kind of stored jump dropped unlinked trap, and the same steps made right return. These return instead: a store
// in use is left unchanged, a set over the cap is not kept, 10,000 contexts keep at most two sets, a compile's exit
// gives the generator's and the model's sets back, and a parse keeps at most four spare nested class constructors of at
// most 4 KB of lists each.
TEST(YarrJITDeathTest, SpareBuffersTrap)
{
    JSC::initialize();
    using namespace JSC::Yarr;
    auto trap = yarrJITSpareTrapForTesting;
    auto& vm = JSC::VM::create(JSC::HeapType::Large).leakRef();
    JSC::JSLockHolder locker(vm);
    ::testing::FLAGS_gtest_death_test_style = "threadsafe";
    for (auto testCase : yarrJITSpareTrapCasesForTesting) {
        trap(&vm, testCase, true);
        EXPECT_DEATH_IF_SUPPORTED(trap(&vm, testCase, false), "") << "case " << static_cast<uint32_t>(testCase);
    }
    for (auto testCase : yarrJITSpareReturningCasesForTesting)
        trap(&vm, testCase, true);
}
#endif

#if ENABLE(YARR_JIT)
// The creation's Swift pattern model kept for the first compile (YarrKeptPattern.swift), through the test entries of
// YarrJITTestEntries.h.
using JSC::Yarr::ExecutionMode;
using JSC::Yarr::yarrKeptPatternBytesForTesting;
using JSC::Yarr::yarrKeptPatternMatchesFreshForTesting;

// yarrKeptPatternMatchesFreshForTesting's results.
static constexpr uint32_t keptPatternReused = 0;
static constexpr uint32_t keptPatternParsedAgain = 2;

// Whether a MatchOnly compile reuses the creation's model: modeInvariant's (a) and (b), the ^-anchored string list
// case, and captures under MatchOnly (YarrPatternConstructor.isModeInvariant). Every pattern is reused by an
// IncludeSubpatterns compile.
struct KeptPatternCase {
    const char* pattern;
    bool matchOnlyReused;
};
static constexpr KeptPatternCase keptPatternCases[] = {
    // (a): ignoreCaptures is false under MatchOnly too.
    { "(a)\\1b", true },
    { "(?<n>a)b|c", true },
    { "(?<=x)(a)b", true },
    { "^(?<n>foo|bar)", true },
    { "(?<a>x)(?<b>y)", true },
    { "(?<a>x)|(?<a>y)", true },
    // (b): no captures, and not one ^-anchored alternative.
    { "abc|def", true },
    { "a+b*c?", true },
    { "[a-z]+\\d", true },
    { "^abc|^def", true },
    { "(?:abc|def)$", true },
    // The ^-anchored string list case: no captures, one ^-anchored body alternative.
    { "^(?:foo|bar|baz)", false },
    { "^(?:foo|bar)$", false },
    { "^abc", false },
    // A capture under MatchOnly parses again.
    { "(a)b", false },
    { "^(foo|bar)", false },
    { "x(t0|t1)y", false },
};

static Vector<char16_t> keptPatternUnits(const char* pattern)
{
    Vector<char16_t> units;
    for (const char* character = pattern; *character; ++character)
        units.append(static_cast<char16_t>(*character));
    return units;
}

// Reused against fresh, on the model: every case x both modes x 8/16-bit, the parsed model's dump and metadata equal to
// a fresh parse's, its executionMode the compile's; reused exactly where the case says, and the kept bytes back to
// their value before each check.
TEST(YarrKeptPattern, ReusedMatchesFresh)
{
    JSC::initialize();
    bool allowRegExpBufferBoundaries = JSC::Options::useRegExpBufferBoundaries();
    for (auto& testCase : keptPatternCases) {
        auto units = keptPatternUnits(testCase.pattern);
        Vector<Latin1Character> latin1;
        for (char16_t unit : units)
            latin1.append(static_cast<Latin1Character>(unit));
        for (bool wide : { false, true }) {
            for (auto mode : { ExecutionMode::IncludeSubpatterns, ExecutionMode::MatchOnly }) {
                intptr_t before = yarrKeptPatternBytesForTesting();
                StringView pattern = wide ? StringView { units.span() } : StringView { latin1.span() };
                uint32_t result = yarrKeptPatternMatchesFreshForTesting(pattern, { }, mode, allowRegExpBufferBoundaries);
                bool reused = mode == ExecutionMode::IncludeSubpatterns || testCase.matchOnlyReused;
                EXPECT_EQ(reused ? keptPatternReused : keptPatternParsedAgain, result)
                    << testCase.pattern << (wide ? " 16-bit" : " 8-bit") << (mode == ExecutionMode::MatchOnly ? " MatchOnly" : " IncludeSubpatterns");
                EXPECT_EQ(before, yarrKeptPatternBytesForTesting()) << testCase.pattern;
            }
        }
    }
}

// useRegExpBufferBoundaries differs between the creation and the compile, so the compile parses again.
TEST(YarrKeptPattern, OptionsChangeParsesAgain)
{
    JSC::initialize();
    bool allowRegExpBufferBoundaries = JSC::Options::useRegExpBufferBoundaries();
    auto units = keptPatternUnits("abc|def");
    for (auto mode : { ExecutionMode::IncludeSubpatterns, ExecutionMode::MatchOnly })
        EXPECT_EQ(keptPatternParsedAgain, yarrKeptPatternMatchesFreshForTesting(StringView { units.span() }, { }, mode, !allowRegExpBufferBoundaries));
}

// Creating a RegExp keeps its model, and the first compile in either mode and the
// destruction of an uncompiled RegExp each give its bytes back. A creation error keeps nothing.
TEST(YarrKeptPattern, ReleasedByEveryExit)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    intptr_t before = yarrKeptPatternBytesForTesting();
    // A pattern of its own each time, so that RegExpCache does not hand back an earlier RegExp.
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.r1 = new RegExp('kept1(a)b'); 'ok'"));
    EXPECT_LT(before, yarrKeptPatternBytesForTesting());
    // The first compile, IncludeSubpatterns (exec).
    EXPECT_EQ("kept1ab,a", evaluateToString(context, "String(r1.exec('kept1ab'))"));
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
    // The first compile, MatchOnly (test).
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.r2 = new RegExp('kept2(a)b|c'); 'ok'"));
    EXPECT_LT(before, yarrKeptPatternBytesForTesting());
    EXPECT_EQ("true", evaluateToString(context, "String(r2.test('kept2ab'))"));
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
    // A creation error keeps nothing.
    EXPECT_EQ("SyntaxError", evaluateToString(context, "try { new RegExp('kept4(') } catch (e) { e.name }"));
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
    // 1,000 RegExps never compiled, dropped and collected, then the context released: nothing stays kept. The budget
    // caps what they keep at 64 KiB.
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.many = []; for (let i = 0; i < 1000; ++i) many.push(new RegExp('kept5_' + i + '(a)')); 'ok'"));
    EXPECT_GE(65536, yarrKeptPatternBytesForTesting() - before);
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.many = null; globalThis.r1 = globalThis.r2 = null; 'ok'"));
    JSGarbageCollect(context);
    // The last context of its group: the VM is destroyed, and every RegExp with it.
    JSGlobalContextRelease(context);
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
}

// Through RegExp: an error of the constructor's passes, not the parser's (OffsetTooLarge from
// setupOffsets, PatternTooLarge from optimizeBOL's copy), is thrown by `new RegExp`, not at the first match; and a
// creation the budget refuses (its holder stays empty, the kept bytes do not move) compiles and matches as a kept one.
TEST(YarrKeptPattern, CreationErrorsAndBudgetRefusal)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    intptr_t before = yarrKeptPatternBytesForTesting();
    EXPECT_EQ("Invalid regular expression: pattern exceeds string length limits", evaluateToString(context, "try { new RegExp('kept8x{2147483647}x{2147483647}x{2147483647}'); 'created' } catch (e) { e.message }"));
    EXPECT_EQ("Invalid regular expression: regular expression too large", evaluateToString(context, "try { new RegExp(Array(50000).join('(?:') + '(?:^|:|,)(?:kept9\\\\s*\\\\[)+' + Array(50000).join(')')); 'created' } catch (e) { e.message }"));
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
    // Fill the budget with RegExps never compiled, until a creation keeps nothing.
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.fill = []; for (let i = 0; i < 2000; ++i) fill.push(new RegExp('kept10_' + i + '(a)(b)(c)')); 'ok'"));
    intptr_t full = yarrKeptPatternBytesForTesting();
    EXPECT_GE(65536, full - before);
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.refused = new RegExp('kept11_longer_than_any_filler(a+)(b|c)\\\\1'); 'ok'"));
    EXPECT_EQ(full, yarrKeptPatternBytesForTesting());
    EXPECT_EQ("kept11_longer_than_any_filleraabaa,aa,b", evaluateToString(context, "String(refused.exec('xkept11_longer_than_any_filleraabaa'))"));
    EXPECT_EQ("false", evaluateToString(context, "String(refused.test('kept11_longer_than_any_filleraac'))"));
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.fill = globalThis.refused = null; 'ok'"));
    JSGarbageCollect(context);
    JSGlobalContextRelease(context);
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
}

// A compile of a long pattern gives its columns back for the next parse; a short pattern's creation after it is still
// kept (it does not take a column set larger than half the 64 KiB budget), and its first compile gives the bytes back.
// The long patterns step through the sizes on both sides of that half and of the largest column set that is given back.
TEST(YarrKeptPattern, ShortCreationAfterLongCompileIsKept)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    intptr_t before = yarrKeptPatternBytesForTesting();
    for (unsigned length = 120; length <= 520; length += 8) {
        std::string suffix = std::to_string(length);
        std::string subject = "'kept12_" + suffix + "' + 'x'.repeat(" + suffix + ")";
        EXPECT_EQ("2", evaluateToString(context, ("String(new RegExp(" + subject + " + '(a)').exec(" + subject + " + 'a').length)").c_str()));
        EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
        EXPECT_EQ("ok", evaluateToString(context, ("globalThis.r = new RegExp('kept13_" + suffix + "(a)b'); 'ok'").c_str()));
        EXPECT_LT(before, yarrKeptPatternBytesForTesting()) << "not kept after a pattern of length " << length;
        // Its charge: at most the 32 KiB column set it may take, and the model's other buffers.
        EXPECT_GE(before + 40960, yarrKeptPatternBytesForTesting());
        EXPECT_EQ("kept13_" + suffix + "ab,a", evaluateToString(context, ("String(r.exec('kept13_" + suffix + "ab'))").c_str()));
        EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
    }
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.r = null; 'ok'"));
    JSGlobalContextRelease(context);
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
}

// RegExp::deleteCode drops the model of a RegExp that was never compiled, before its early return
// for a RegExp with no code.
TEST(YarrKeptPattern, DeleteCodeDropsUncompiled)
{
    JSC::initialize();
    auto& vm = JSC::VM::create(JSC::HeapType::Large).leakRef();
    JSC::JSLockHolder locker(vm);
    intptr_t before = yarrKeptPatternBytesForTesting();
    auto* regExp = JSC::RegExp::create(vm, "kept6(a)b"_s, { });
    EXPECT_TRUE(regExp->isValid());
    EXPECT_LT(before, yarrKeptPatternBytesForTesting());
    // RegExpCache::deleteAllCode, which reaches every RegExp of the cache's weak map.
    vm.deleteAllCode(JSC::DeleteAllCodeIfNotCollecting);
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
}

// Two threads, each with two VMs, create 10,000 RegExps between them; the kept bytes never pass
// 64 KiB, and they are back to their value before once the RegExps are collected.
TEST(YarrKeptPattern, BudgetTwoThreads)
{
    JSC::initialize();
    intptr_t before = yarrKeptPatternBytesForTesting();
    std::atomic<intptr_t> peak { 0 };
    std::atomic<bool> done { false };
    auto create = [&](unsigned thread) {
        for (unsigned vmIndex = 0; vmIndex < 2; ++vmIndex) {
            JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
            auto script = makeString("for (let i = 0; i < 2500; ++i) new RegExp('kept7_"_s, thread, '_', vmIndex, "_' + i + '(a)b'); 'ok'"_s).ascii();
            EXPECT_EQ("ok", evaluateToString(context, script.data()));
            JSGarbageCollect(context);
            JSGlobalContextRelease(context);
        }
    };
    auto sampler = Thread::create("YarrKeptPattern budget sampler"_s, [&] {
        while (!done.load()) {
            intptr_t bytes = yarrKeptPatternBytesForTesting();
            intptr_t seen = peak.load();
            while (bytes > seen && !peak.compare_exchange_weak(seen, bytes)) { }
        }
    });
    auto first = Thread::create("YarrKeptPattern budget 1"_s, [&] {
        create(1);
    });
    auto second = Thread::create("YarrKeptPattern budget 2"_s, [&] {
        create(2);
    });
    first->waitForCompletion();
    second->waitForCompletion();
    done = true;
    sampler->waitForCompletion();
    EXPECT_GE(65536, peak.load());
    EXPECT_EQ(before, yarrKeptPatternBytesForTesting());
}

// The parser's spare store, on every CPU: a parse while the store is held leaves it unchanged, and the release empties
// it. A parse that locks the held store instead of going without it traps. A parse capped below the top spare column
// set takes the last set that fits, under it; one that took only the top set traps.
TEST(YarrPattern, SpareStoreInUseIsLeftUnchangedAndLastFittingSetIsTaken)
{
    JSC::initialize();
    JSC::Yarr::yarrConstructorScratchStepsForTesting();
}
#endif

#if !OS(WINDOWS)
#if ENABLE(YARR_JIT)
// The JIT's spare buffers: two threads, each in its own context, JIT-compile distinct RegExps at once, in both modes
// and for 8-bit and 16-bit subjects, including compiles that overrun the sets' cap (the wide alternation) and stop at a
// constructor error ("("). Each thread's answers are the answers of the same script run alone first.
TEST(YarrJIT, SpareBuffersTwoThreads)
{
    JSC::initialize();
    auto script = [](ASCIILiteral thread) {
        return makeString("const wide = Array.from({ length: 1500 }, (_, i) => 'w' + i + 'x').join('|');"
            "const shapes = ['(?:a|b|c|d|e|f|g|h|i|j)+x(?:k|l|m|n)*y', '^(\\\\d{1,3}\\\\.){3}\\\\d{1,3}$', '(a+)+b', '(?<year>\\\\d{4})-(?<month>\\\\d{2})-(?<day>\\\\d{2})',"
            "    '(?:foo|bar|baz)(?=qux)|(?!quux)corge', '\\\\b(\\\\w+)\\\\s+\\\\1\\\\b', '(', wide, 'abc', 'a*b', '[a-f][a-f]', 'x|y'];"
            "const subject = 'abcx klmy 10.0.0.1 aaab 2026-11-25 fooqux corge the the ff w700x';"
            "const answers = [];"
            "for (let round = 0; round < 25; ++round) {"
            "    for (const shape of shapes) {"
            "        for (const input of [subject, '\\u0100' + subject]) {"
            "            let regExp;"
            "            try { regExp = new RegExp(shape + '|\\u0001"_s, thread, "_' + round); } catch (error) { answers.push(error.name); continue; }"
            "            answers.push(regExp.test(input), String(regExp.exec(input)));"
            "        }"
            "    }"
            "}"
            "answers.join(',')"_s).ascii();
    };
    auto evaluate = [](const auto& source) {
        JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
        auto answers = evaluateToString(context, source.data());
        JSGlobalContextRelease(context);
        return answers;
    };
    auto expected = evaluate(script("alone"_s));
    EXPECT_NE(std::string::npos, expected.find("SyntaxError"));
    EXPECT_NE(std::string::npos, expected.find("w700x"));
    std::string firstAnswers;
    std::string secondAnswers;
    auto first = Thread::create("YarrJIT spare buffers 1"_s, [&] {
        firstAnswers = evaluate(script("first"_s));
    });
    auto second = Thread::create("YarrJIT spare buffers 2"_s, [&] {
        secondAnswers = evaluate(script("second"_s));
    });
    first->waitForCompletion();
    second->waitForCompletion();
    EXPECT_EQ(expected, firstAnswers);
    EXPECT_EQ(expected, secondAnswers);
}
#endif

// A pattern shallow enough to create at the top of the stack and compiled first near the stack's end. The loop's catch
// skips the RangeError of a stack run out, JavaScript's own or the parse's (TooManyDisjunctions, which
// Yarr::errorToThrow makes an out of memory RangeError), and tries a shallower depth until the match answers; nothing
// crashes, and no other error appears. The pattern is too large to keep (yarrKeptBudget), so every compile parses.
TEST(YarrKeptPattern, DeepCompileOfShallowCreation)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    // The creation, at the top of the stack, succeeds.
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.r = new RegExp('(?:'.repeat(1500) + 'a' + ')'.repeat(1500)); 'ok'"));
    auto outcome = evaluateToString(context,
        "function deep(n) { return n ? deep(n - 1) : r.test('a'); }"
        "let outcome = 'none';"
        "for (let n = 200000; n > 0 && outcome === 'none'; n = Math.floor(n * 0.9)) {"
        "    try { outcome = String(deep(n)); } catch (e) { if (!(e instanceof RangeError)) outcome = e.name + ': ' + e.message; }"
        "}"
        "outcome");
    JSGlobalContextRelease(context);
    EXPECT_EQ("true", outcome);
}

// Calls `function` with at most `margin` bytes of stack above `limit`, one 256-byte frame per level.
template<typename Function>
static NEVER_INLINE auto callNearStackLimit(const void* limit, uintptr_t margin, const Function& function) -> decltype(function())
{
    std::array<volatile char, 256> frame { };
    auto result = reinterpret_cast<uintptr_t>(&frame) > reinterpret_cast<uintptr_t>(limit) + margin ? callNearStackLimit(limit, margin, function) : function();
    frame[0] = 1; // Not a tail call: every level keeps its frame.
    return result;
}

// The current thread's recursion limit, which the parse checks (yarrStackLimit).
static const void* threadRecursionLimit()
{
    return Thread::currentSingleton().stack().recursionLimit();
}

#if ENABLE(YARR_JIT)
// The tier order: an 8-bit compile at the top of the stack (the pattern is too large to keep, so it parses), a 16-bit
// compile near the stack's end, whose parse runs out of stack at some margin, then both again at the top of the stack.
// The exec near the end throws the parse's error (RegExp::compile's ParseError; Yarr::errorToThrow makes
// TooManyDisjunctions an out of memory RangeError) and resets the RegExp; the RegExp then ends on the JIT with 16-bit
// code and no failure reason, since a parse that ran out of stack is not recorded on the code block.
TEST(YarrKeptPattern, DeepCompileThenShallowUsesJIT)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    auto* globalObject = toJS(context);
    auto& vm = globalObject->vm();
    JSC::JSLockHolder locker(vm);
    auto* regExp = JSC::RegExp::create(vm, makeString(repeatedString("(?:"_s, 1400), 'a', repeatedString(")"_s, 1400)), { });
    ASSERT_TRUE(regExp->isValid());
    std::array<char16_t, 2> units { 0x100, 'a' };
    StringView subject8 = "a"_s;
    StringView subject16 { std::span<const char16_t> { units } };
    std::array<int, 16> ovector;
    auto scope = DECLARE_TOP_EXCEPTION_SCOPE(vm);
    EXPECT_EQ(0, regExp->match(globalObject, subject8, 0, ovector));
    EXPECT_FALSE(scope.exception());
    bool threw = false;
    for (uintptr_t margin = 256; margin <= 64 * KB && !threw; margin *= 2) {
        int start = callNearStackLimit(threadRecursionLimit(), margin, [&] {
            return regExp->match(globalObject, subject16, 0, ovector);
        });
        if (!scope.exception()) {
            EXPECT_EQ(1, start);
            break;
        }
        // Cleared before the string conversion, which returns no string while an exception is pending.
        JSC::JSValue error = scope.exception()->value();
        scope.clearException();
        EXPECT_EQ("RangeError: Out of memory: Invalid regular expression: too many nested disjunctions", toStdString(context, toRef(globalObject, error)));
        threw = true;
    }
    ASSERT_TRUE(threw) << "no 16-bit compile ran out of stack";
    EXPECT_EQ(0, regExp->match(globalObject, subject8, 0, ovector));
    EXPECT_EQ(1, regExp->match(globalObject, subject16, 0, ovector));
    EXPECT_FALSE(scope.exception());
    auto* codeBlock = regExp->getRegExpJITCodeBlock();
    ASSERT_TRUE(codeBlock) << "not on the JIT";
    EXPECT_FALSE(codeBlock->failureReason());
    EXPECT_TRUE(codeBlock->has8BitCode());
    EXPECT_TRUE(codeBlock->has16BitCode());
    JSGlobalContextRelease(context);
}

// A pattern small enough to keep: the RegExp is created at the top of the stack, which keeps its model,
// and is first compiled 16-bit near the thread's recursion limit. On the main thread vm.stackLimit() is far above
// that limit (the test checks it is at least 64 KB above), so a compile from the kept model does not parse and fails
// the JIT's stack check: an exec 256 bytes above the limit throws, and the code block has ParenthesisNestedTooDeep
// (the byte compiler's parse, after the JIT declined, is what threw). A compile that parsed would have run out of
// stack in its parse, before the JIT's check, and left no failure reason.
TEST(YarrKeptPattern, DeepCompileFromKeptModelFailsJITStackCheck)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    auto* globalObject = toJS(context);
    auto& vm = globalObject->vm();
    JSC::JSLockHolder locker(vm);
    ASSERT_GT(reinterpret_cast<uintptr_t>(vm.stackLimit()), reinterpret_cast<uintptr_t>(threadRecursionLimit()) + 64 * KB) << "the main thread's stack is too small for this test";
    std::array<char16_t, 2> units { 0x100, 'a' };
    StringView subject16 { std::span<const char16_t> { units } };
    std::array<int, 16> ovector;
    auto scope = DECLARE_TOP_EXCEPTION_SCOPE(vm);
    intptr_t before = yarrKeptPatternBytesForTesting();
    auto* regExp = JSC::RegExp::create(vm, makeString(repeatedString("(?:"_s, 100), 'a', repeatedString(")"_s, 100)), { });
    ASSERT_TRUE(regExp->isValid());
    ASSERT_LT(before, yarrKeptPatternBytesForTesting()) << "the creation kept no model";
    callNearStackLimit(threadRecursionLimit(), 256, [&] {
        return regExp->match(globalObject, subject16, 0, ovector);
    });
    ASSERT_TRUE(scope.exception()) << "the exec near the limit answered";
    // Cleared before the string conversion, which returns no string while an exception is pending.
    JSC::JSValue error = scope.exception()->value();
    scope.clearException();
    EXPECT_EQ("RangeError: Out of memory: Invalid regular expression: too many nested disjunctions", toStdString(context, toRef(globalObject, error)));
    // A failed exec resets the RegExp; this getter does not test the RegExp's state.
    auto* codeBlock = regExp->getRegExpJITCodeBlockConcurrently();
    ASSERT_TRUE(codeBlock);
    auto reason = codeBlock->failureReason();
    ASSERT_TRUE(reason) << "the compile parsed";
    EXPECT_EQ(JSC::Yarr::JITFailureReason::ParenthesisNestedTooDeep, *reason);
    JSGlobalContextRelease(context);
}

// A JIT compile with no parsed model whose parse runs out of stack returns TooManyDisjunctions and leaves its code
// block without code and without a failure reason (PatternNotCompiled is not recorded), so the same code block's
// compile from a shallow stack produces code.
TEST(YarrJIT, StackParseErrorRecordsNoFailureReason)
{
    JSC::initialize();
    auto& vm = JSC::VM::create(JSC::HeapType::Large).leakRef();
    JSC::JSLockHolder locker(vm);
    String pattern = makeString(repeatedString("(?:"_s, 1500), 'a', repeatedString(")"_s, 1500));
    JSC::Yarr::YarrCodeBlock codeBlock(nullptr);
    bool ranOut = false;
    for (uintptr_t margin = 256; margin <= 64 * KB && !ranOut; margin *= 2) {
        auto errorCode = callNearStackLimit(threadRecursionLimit(), margin, [&] {
            return JSC::Yarr::jitCompile(pattern, { }, JSC::Yarr::CharSize::Char8, std::nullopt, &vm, codeBlock, JSC::Yarr::ExecutionMode::IncludeSubpatterns);
        });
        if (errorCode == JSC::Yarr::ErrorCode::NoError)
            break;
        EXPECT_EQ(JSC::Yarr::ErrorCode::TooManyDisjunctions, errorCode);
        ranOut = true;
    }
    ASSERT_TRUE(ranOut) << "no compile ran out of stack";
    EXPECT_FALSE(codeBlock.failureReason());
    EXPECT_FALSE(codeBlock.has8BitCode());
    EXPECT_EQ(JSC::Yarr::ErrorCode::NoError, JSC::Yarr::jitCompile(pattern, { }, JSC::Yarr::CharSize::Char8, std::nullopt, &vm, codeBlock, JSC::Yarr::ExecutionMode::IncludeSubpatterns));
    EXPECT_FALSE(codeBlock.failureReason());
    EXPECT_TRUE(codeBlock.has8BitCode());
}

// The JIT checks the stack once, at opCompileBody, against the VM's stack limit; the code emission below that check has
// no check of its own and has to fit in the reserved zone under the limit. On a thread whose stack is under
// Options::maxPerThreadStackUsage(), vm.stackLimit() is the stack's end plus that zone. A 16-bit /iu compile of
// back-references takes the deepest emission path (generateBackReference, matchBackreference, tryReadUnicodeChar).
// Each RegExp is created at the top of the stack, so its first compile uses the creation's model and does not parse:
// a parse near the limit runs out of stack before the JIT's check (its own checks are deeper), and would hide it.
// Stepping the margin above vm.stackLimit() by 256 bytes, each compile fails with ParenthesisNestedTooDeep until one
// produces code; none crashes.
TEST(YarrJIT, BackReferenceCompileAtStackCheck)
{
    JSC::initialize();
    bool sawTooDeep = false;
    bool sawCode = false;
    auto thread = Thread::create("YarrJIT stack check"_s, [&] {
        JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
        auto* globalObject = toJS(context);
        auto& vm = globalObject->vm();
        JSC::JSLockHolder locker(vm);
        auto scope = DECLARE_TOP_EXCEPTION_SCOPE(vm);
        std::array<char16_t, 3> units { 0x100, 'a', 'b' };
        StringView subject16 { std::span<const char16_t> { units } };
        std::array<int, 16> ovector;
        for (uintptr_t margin = 0; margin <= 128 * KB && !sawCode; margin += 256) {
            // A pattern of its own each time, so that RegExpCache does not hand back an earlier, compiled RegExp.
            auto* regExp = JSC::RegExp::create(vm, makeString("(a)\\1(?<n>b)\\k<n>|z"_s, margin), { JSC::Yarr::Flags::IgnoreCase, JSC::Yarr::Flags::Unicode });
            ASSERT_TRUE(regExp->isValid());
            callNearStackLimit(vm.stackLimit(), margin, [&] {
                return regExp->match(globalObject, subject16, 0, ovector);
            });
            scope.clearException();
            // A failed exec resets the RegExp; this getter does not test the RegExp's state.
            auto* codeBlock = regExp->getRegExpJITCodeBlockConcurrently();
            ASSERT_TRUE(codeBlock) << "margin " << margin;
            if (auto reason = codeBlock->failureReason()) {
                // Below the JIT's check the RegExp falls back to the byte compiler,
                // which parses here and may run out of stack too.
                EXPECT_EQ(JSC::Yarr::JITFailureReason::ParenthesisNestedTooDeep, *reason) << "margin " << margin;
                sawTooDeep = true;
                continue;
            }
            // Below vm.softStackLimit() the code returns to the interpreter at its entry, whose byte compile parses
            // here and may run out of stack: only the compile is tested.
            EXPECT_TRUE(codeBlock->has16BitCode()) << "margin " << margin;
            sawCode = true;
        }
        JSGlobalContextRelease(context);
    }, ThreadType::JavaScript, Thread::defaultQOS, Thread::defaultSchedulingPolicy, StackAllocationSpecification::RequestSize(1 * MB));
    thread->waitForCompletion();
    EXPECT_TRUE(sawTooDeep) << "no compile failed the JIT's stack check";
    EXPECT_TRUE(sawCode) << "no compile produced code";
}
#endif

// A creation that runs out of stack fails with TooManyDisjunctions, a soft error, and reads no metadata. The first exec
// throws it and clears it; the compile of the next exec, from a shallow stack, reads the metadata as a creation would
// have, so the match has its captures and its named group.
TEST(YarrKeptPattern, ShallowCompileOfDeepCreation)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    auto* globalObject = toJS(context);
    auto& vm = globalObject->vm();
    JSC::JSLockHolder locker(vm);
    JSC::RegExp* regExp = nullptr;
    for (uintptr_t margin = 256; margin <= 64 * KB && !regExp; margin *= 2) {
        // A pattern of its own each time, so that RegExpCache does not hand back an earlier RegExp.
        auto pattern = makeString("(a)(?<n>b)"_s, repeatedString("(?:"_s, 50), 'c', repeatedString(")"_s, 50), "|z"_s, margin);
        auto* candidate = callNearStackLimit(threadRecursionLimit(), margin, [&] {
            return JSC::RegExp::create(vm, pattern, { });
        });
        if (!candidate->isValid() && String(candidate->errorMessage()) == "Invalid regular expression: too many nested disjunctions"_s)
            regExp = candidate;
    }
    ASSERT_TRUE(regExp) << "no creation ran out of stack";
    std::array<int, 16> ovector;
    ovector.fill(-2);
    auto scope = DECLARE_TOP_EXCEPTION_SCOPE(vm);
    EXPECT_EQ(-1, regExp->match(globalObject, "xabc"_s, 0, ovector));
    EXPECT_TRUE(scope.exception());
    scope.clearException();
    EXPECT_TRUE(regExp->isValid());
    for (unsigned exec = 0; exec < 2; ++exec) {
        ovector.fill(-2);
        int start = regExp->match(globalObject, "xabc"_s, 0, ovector);
        EXPECT_FALSE(scope.exception());
        EXPECT_EQ(1, start) << exec;
        EXPECT_EQ(2u, regExp->numSubpatterns());
        EXPECT_TRUE(regExp->hasNamedCaptures());
        EXPECT_EQ("n"_s, regExp->getCaptureGroupNameForSubpatternId(2));
        EXPECT_EQ(2u, regExp->subpatternIdForGroupName("n"_s, ovector.data()));
        EXPECT_EQ(1, ovector[2]);
        EXPECT_EQ(2, ovector[3]);
        EXPECT_EQ(2, ovector[4]);
        EXPECT_EQ(3, ovector[5]);
    }
    JSGlobalContextRelease(context);
}

// A pattern that creates but whose bytecode compile fails with OffsetTooLarge leaves its RegExp in ParseError, so every
// exec throws. A failed compile writes no minimum size, so a subject shorter than 2 (from |bc) still reaches the throw:
// test and exec, 8- and 16-bit, the same object.
TEST(YarrKeptPattern, InvalidRegExpThrowsOnEveryExec)
{
    JSC::initialize();
    JSGlobalContextRef context = JSGlobalContextCreate(nullptr);
    static constexpr auto expected = "SyntaxError: Invalid regular expression: pattern exceeds string length limits";
    EXPECT_EQ("ok", evaluateToString(context, "globalThis.r = /(?:a{2147483648}|)a{2147483648}|bc/; 'ok'"));
    for (auto* script : { "r.test('x')", "r.test('x')", "r.exec('x')", "r.exec('')", "r.test('x\\u1234')", "r.test('x')", "r.exec('xbc')" }) {
        auto outcome = evaluateToString(context, makeString("try { String("_s, String::fromLatin1(script), ") } catch (e) { String(e) }"_s).ascii().data());
        EXPECT_EQ(expected, outcome) << script;
    }
    // A literal evaluated again names the cached RegExp, which stays in ParseError.
    EXPECT_EQ("3", evaluateToString(context, "let thrown = 0; for (let i = 0; i < 3; ++i) { try { /(?:a{2147483648}|)a{2147483648}|bc/.test('x'); } catch (e) { ++thrown; } } String(thrown)"));
    JSGlobalContextRelease(context);
}
#endif

} // namespace TestWebKitAPI
