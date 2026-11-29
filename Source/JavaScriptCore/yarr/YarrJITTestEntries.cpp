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
#include "YarrJITTestEntries.h"

#if ENABLE(YARR_JIT)

#include "CCallHelpers.h"
#include "JSCSwiftInlines.h"
#include "Options.h"
#include "YarrInterpreterSwiftTypes.h"
#include "YarrJIT.h"
#include "YarrJITSwiftAssemblerInlines.h"
#include "YarrJITSwiftDisassembly.h"
#include "YarrPattern.h"
#include <algorithm>
#include <array>
#include <optional>

namespace JSC::Yarr {

// The trap drivers need ARM64; the kept-pattern drivers after them do not.
#if CPU(ARM64)

// Death tests of the table members (friends of YarrJITSwiftAssembler, YarrJITSwiftAssembler.h). Each case makes
// one thing wrong and must trap on it; with `valid`, the same steps with that thing right must return, so the trap is
// the wrong thing's and not the setup's.
struct YarrJITSwiftAssemblerTableTrapTest {
    // yarrJITCageAndDisassemblyTrapForTesting's case 12: a thunk call on a state whose VM is `vm`, which traps when it
    // is null.
    static void thunkCall(VM*);

    // A Latin-1 table of `size` zero bytes (CharacterClass::latin1TableSize, 256, is the one the adder takes).
    static YarrJITTableID addLatin1Table(YarrJITSwiftAssemblerState& state, size_t size = CharacterClass::latin1TableSize)
    {
        Vector<uint8_t> table;
        table.fill(0, size);
        return state.addLatin1Table(table.span());
    }

    // A bit table of `indexCount` word indices, each `wordIndex` (limit 64 per index), and one word, `word`.
    static YarrJITTableID addBitTable(YarrJITSwiftAssemblerState& state, uint64_t word, uint16_t wordIndex = 0, size_t indexCount = 1)
    {
        Vector<uint16_t> wordIndices;
        wordIndices.fill(wordIndex, indexCount);
        std::array<uint64_t, 1> words { word };
        return state.addCharacterClassBitTable(wordIndices.span(), std::span<const uint64_t>(words));
    }

    static void run(uint32_t testCase, bool valid)
    {
        CCallHelpers jit(nullptr);
        YarrCodeBlock codeBlock(nullptr);
        YarrJITSwiftAssemblerState state(jit, nullptr, &codeBlock, &codeBlock);
        state.beginContext();
        auto latin1 = addLatin1Table(state);
        auto bitTable = addBitTable(state, 1);
        auto bitmap = state.boyerMooreBitmap(1, 2);
        const YarrJITGPROperand reg(1);
        switch (testCase) {
        case 0: // an empty id to each emitter
            (void)state.adopt(state.branchTest8Table(YarrJITResultConditionOperand(static_cast<uint8_t>(MacroAssembler::Zero)), valid ? latin1 : YarrJITTableID(), reg));
            break;
        case 1:
            state.load16BitTableWordIndex(valid ? bitTable : YarrJITTableID(), reg, reg);
            break;
        case 2:
            state.load64BitTableWord(valid ? bitTable : YarrJITTableID(), reg, reg);
            break;
        case 3:
            state.moveTableAddress(valid ? bitmap : YarrJITTableID(), reg);
            break;
        case 4:
            (void)state.adopt(state.branchBitTableIndexAboveLimit(reg, valid ? bitTable : YarrJITTableID()));
            break;
        case 5: // a Latin-1 id where a bit table's is taken
            state.load16BitTableWordIndex(valid ? bitTable : latin1, reg, reg);
            break;
        case 6: { // a bit table id issued in a state whose code block has 2, used in one whose code block has 1
            auto second = addBitTable(state, 2);
            // The adders RELEASE_ASSERT a live context, and a thread has one at a time.
            state.endContext();
            CCallHelpers otherJIT(nullptr);
            YarrCodeBlock otherCodeBlock(nullptr);
            YarrJITSwiftAssemblerState other(otherJIT, nullptr, &otherCodeBlock, &otherCodeBlock);
            other.beginContext();
            addBitTable(other, 1);
            other.load64BitTableWord(valid ? bitTable : second, reg, reg);
            other.endContext();
            codeBlock.saveMaps(state.takeBoyerMooreMaps());
            return;
        }
        case 7: { // a Boyer-Moore map index of saved + m_bmMaps.size()
            state.endContext();
            CCallHelpers otherJIT(nullptr);
            YarrCodeBlock otherCodeBlock(nullptr);
            YarrJITSwiftAssemblerState other(otherJIT, nullptr, &otherCodeBlock, &otherCodeBlock);
            other.beginContext();
            if (valid)
                other.boyerMooreBitmap(3, 4);
            other.moveTableAddress(bitmap, reg);
            other.endContext();
            otherCodeBlock.saveMaps(other.takeBoyerMooreMaps());
            codeBlock.saveMaps(state.takeBoyerMooreMaps());
            return;
        }
        // The adders take spans, so these four cases trap on the contents' sizes, which are RELEASE_ASSERTed before any
        // read.
        case 8: // a Latin-1 table one byte short
            addLatin1Table(state, valid ? CharacterClass::latin1TableSize : CharacterClass::latin1TableSize - 1);
            break;
        case 9: // a Latin-1 table one byte long
            addLatin1Table(state, valid ? CharacterClass::latin1TableSize : CharacterClass::latin1TableSize + 1);
            break;
        case 10: // a bit table whose word index is the word count
            addBitTable(state, 3, valid ? 0 : 1);
            break;
        case 11: // a bit table of more word indices than maxLimit >> wordShift
            addBitTable(state, 3, 0, (CharacterClassBitTable::maxLimit >> CharacterClassBitTable::wordShift) + (valid ? 0 : 1));
            break;
        case 12: { // the bit-table constructor: a word index past the words
            std::array<uint16_t, 2> wordIndices { 0, static_cast<uint16_t>(valid ? 1 : 2) };
            std::array<uint64_t, 2> words { 1, 2 };
            CharacterClassBitTable table { std::span<const uint16_t>(wordIndices), std::span<const uint64_t>(words) };
            break;
        }
        case 13: { // more word indices than maxLimit >> wordShift
            Vector<uint16_t> wordIndices;
            wordIndices.fill(0, (CharacterClassBitTable::maxLimit >> CharacterClassBitTable::wordShift) + (valid ? 0 : 1));
            std::array<uint64_t, 1> words { 1 };
            CharacterClassBitTable table { wordIndices.span(), std::span<const uint64_t>(words) };
            break;
        }
        case 14: { // more words than word indices
            std::array<uint16_t, 2> wordIndices { 0, 1 };
            std::array<uint64_t, 3> words { 1, 2, 3 };
            CharacterClassBitTable table { std::span<const uint16_t>(wordIndices), std::span<const uint64_t>(words).first(valid ? 2 : 3) };
            break;
        }
        case 15: // the state dies holding its maps
            if (valid)
                codeBlock.saveMaps(state.takeBoyerMooreMaps());
            state.endContext();
            return;
        case 16: { // a shared class index past the last class (Wordchar, \w, has a table); Swift's enum cannot name one
            uint32_t index = valid ? static_cast<uint32_t>(YarrSharedCharacterClass::Wordchar) : yarrSharedCharacterClassCount;
            (void)state.adopt(state.branchTest8SharedCharacterClassTable(YarrJITResultConditionOperand(static_cast<uint8_t>(MacroAssembler::Zero)), index, reg));
            break;
        }
        case 17: { // a Unicode property class id past the last property
            unsigned last = static_cast<unsigned>(BuiltInCharacterClassID::BaseUnicodePropertyID) + unicodePropertyCharacterClassCount() - 1;
            yarrUnicodePropertyCharacterClass(valid ? last : last + 1);
            break;
        }
        case 18: // a class id below the first property (DotClassID)
            yarrUnicodePropertyCharacterClass(static_cast<unsigned>(valid ? BuiltInCharacterClassID::BaseUnicodePropertyID : BuiltInCharacterClassID::DotClassID));
            break;
        case 19: // a canonical set past the UCS2 table's 23 sets
            yarrCanonicalCharacterSetEntry(valid ? 22 : 23, 0, false);
            break;
        case 20: // a position past the terminating 0 of a set of 3 (UCS2 set 0)
            yarrCanonicalCharacterSetEntry(0, valid ? 3 : 4, false);
            break;
        case 21: // a character past the UCS2 table's last range
            yarrCanonicalRangeInfoFor(valid ? 0xFFFF : 0x10000, false);
            break;
        case 22: // a character past the Unicode table's last range
            yarrCanonicalRangeInfoFor(valid ? UCHAR_MAX_VALUE : UCHAR_MAX_VALUE + 1, true);
            break;
        default:
            RELEASE_ASSERT_NOT_REACHED();
        }
        state.endContext();
        codeBlock.saveMaps(state.takeBoyerMooreMaps());
    }
};

// A thunk call on a state with no VM traps in the assembler's resolver. The assembler member is called
// directly, past YarrJITContext.swift's frame precondition, so that the resolver's RELEASE_ASSERT is what traps.
void YarrJITSwiftAssemblerTableTrapTest::thunkCall(VM* vm)
{
    CCallHelpers jit(nullptr);
    YarrJITSwiftAssemblerState state(jit, vm, nullptr, nullptr);
    state.beginContext();
    state.emitFunctionPrologueSavingLinkRegister(0);
    state.nearCallTryReadUnicodeCharSlowThunk();
    state.endContext();
}

void yarrJITTableTrapForTesting(uint32_t testCase, bool valid)
{
    YarrJITSwiftAssemblerTableTrapTest::run(testCase, valid);
}

template<size_t count>
static bool containsCase(const std::array<YarrJITTrapStepCase, count>& cases, YarrJITTrapStepCase testCase)
{
    return std::ranges::find(cases, testCase) != cases.end();
}

// The frame's rules (YarrJITContext.swift's preconditions): the cases are yarrJITFrameTrapCasesForTesting's, driven
// through the Swift wrappers the generator calls. LabelAtPrologueAddress (`valid`) also runs ThunkCallInSecondContext
// after it: a frame does not outlive its context.
void yarrJITFrameTrapForTesting(VM* vm, YarrJITTrapStepCase testCase, bool valid)
{
    RELEASE_ASSERT(containsCase(yarrJITFrameTrapCasesForTesting, testCase));
    CCallHelpers jit(nullptr);
    YarrJITSwiftAssemblerState state(jit, vm, nullptr, nullptr);
    JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(testCase), valid);
    if (testCase == YarrJITTrapStepCase::LabelAtPrologueAddress)
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(YarrJITTrapStepCase::ThunkCallInSecondContext), valid);
}


// The spare buffer cases, YarrJITTrapStepCase's Spare*. SpareCompileExit frees the
// stores before each of a compile, a parse error and a quantifier error, and checks the generator's and the model's.
// SpareClassConstructorCount and SpareClassConstructorBytes check the parse's spare nested class constructor caps.
void yarrJITSpareTrapForTesting(VM* vm, YarrJITTrapStepCase testCase, bool valid)
{
    RELEASE_ASSERT(containsCase(yarrJITSpareTrapCasesForTesting, testCase) || containsCase(yarrJITSpareReturningCasesForTesting, testCase));
    CCallHelpers jit(nullptr);
    YarrJITSwiftAssemblerState state(jit, vm, nullptr, nullptr);
    if (testCase != YarrJITTrapStepCase::SpareCompileExit) {
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(testCase), valid);
        return;
    }
    for (auto [pattern, givesSets] : std::array { std::pair { "a+b|c"_s, true }, std::pair { "(a"_s, false }, std::pair { "a{2,1}"_s, false } }) {
        JSCSwift::yarrReleaseSpareStorage();
        YarrCodeBlock codeBlock(nullptr);
        jitCompile(StringView(pattern), { }, CharSize::Char8, std::nullopt, vm, codeBlock, ExecutionMode::IncludeSubpatterns);
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(testCase), givesSets);
    }
}

// The frame steps (YarrJITTrapStepCase.h) that yarrJITCageAndDisassemblyTrapForTesting's cases run in Swift: the
// frame's rules on a borrowed state and with no cage (cases 1 to 5), the disassembly points' order (9), and under the
// JIT cage (13 to 15).
static std::optional<YarrJITTrapStepCase> cageAndDisassemblyFrameStep(uint32_t testCase)
{
    switch (testCase) {
    case 1:
        return YarrJITTrapStepCase::CageEntryWithoutCage;
    case 2:
        return YarrJITTrapStepCase::CageReturnWithoutEntry;
    case 3:
        return YarrJITTrapStepCase::BorrowedPrologue;
    case 4:
        return YarrJITTrapStepCase::BorrowedEpilogue;
    case 5:
        return YarrJITTrapStepCase::BorrowedFramelessReturn;
    case 9:
        return YarrJITTrapStepCase::DisassemblyPointsOutOfOrder;
    case 13:
        return YarrJITTrapStepCase::CageEntryAfterLabel;
    case 14:
        return YarrJITTrapStepCase::CagePrologue;
    case 15:
        return YarrJITTrapStepCase::CageFramelessReturn;
    default:
        return std::nullopt;
    }
}

// The cage's and disassembler's members (YarrJITSwiftAssembler.h) and the disassembler adapter's protocol
// (YarrJITSwiftDisassembly.h). Each case breaks one rule; `valid` makes it right.
void yarrJITCageAndDisassemblyTrapForTesting(VM* vm, uint32_t testCase, bool valid)
{
    RELEASE_ASSERT(testCase < yarrJITCageAndDisassemblyTrapCaseCountForTesting);
    CCallHelpers jit(nullptr);
    YarrBoyerMooreData boyerMooreData;
    // Cases 3 to 5: the frame and return wrappers on a borrowed state trap; on a production state they do not.
    bool borrowed = !valid && testCase >= 3 && testCase <= 5;
    std::optional<YarrJITSwiftAssemblerState> production;
    std::optional<YarrJITSwiftAssemblerState> borrowedState;
    if (borrowed)
        borrowedState.emplace(YarrJITSwiftAssemblerState::BorrowedForInlinedTest { }, jit, vm, boyerMooreData);
    else
        production.emplace(jit, vm, nullptr, nullptr);
    auto& state = borrowed ? *borrowedState : *production;
    YarrJITSwiftDisassembly disassembly({ }, "a"_s);
    using Point = YarrJITSwiftDisassembly::Point;
    auto mark = [&](Point point, uint32_t opIndex = 0) {
        state.markDisassembly(static_cast<uint8_t>(point), opIndex, { }, 0);
    };
    // Cases 1 to 5 are the frame's rules, YarrJITContext.swift's preconditions: through the Swift
    // wrappers (cageAndDisassemblyFrameStep). Case 0's callee save mask stays an assembler RELEASE_ASSERT.
    if (testCase >= 1 && testCase <= 5) {
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(*cageAndDisassemblyFrameStep(testCase)), valid);
        return;
    }
    if (testCase == 12) {
        YarrJITSwiftAssemblerTableTrapTest::thunkCall(valid ? vm : nullptr);
        return;
    }
    // Cases 13 to 15, under the JIT cage (ARM64E, Options::useJITCage()): cageAndDisassemblyFrameStep's.
    if (testCase >= yarrJITCageAndDisassemblyTrapFirstCageCaseForTesting) {
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(*cageAndDisassemblyFrameStep(testCase)), valid);
        return;
    }
    // Case 9, the points' order, is YarrJITContext.swift's markDisassembly*: DisassemblyPointsOutOfOrder.
    if (testCase == 9) {
        state.m_disassembly = &disassembly;
        JSCSwift::yarrJITFrameStepsForTesting(state, static_cast<uint32_t>(*cageAndDisassemblyFrameStep(testCase)), valid);
        RELEASE_ASSERT(disassembly.disassembler());
        return;
    }
    state.beginContext();
    switch (testCase) {
    case 0: // callee saves on ARM64, where calleeSaveRegisters is empty
        state.emitFunctionPrologueSavingLinkRegister(valid ? 0 : 1u << 19);
        break;
    case 6: // a disassembly point value past the last (Comment)
        state.m_disassembly = &disassembly;
        state.markDisassembly(valid ? static_cast<uint8_t>(Point::StartOfCode) : static_cast<uint8_t>(Point::Comment) + 1, 1, { }, 0);
        break;
    case 7: // StartOfCode twice
        state.m_disassembly = &disassembly;
        mark(Point::StartOfCode, 1);
        if (!valid)
            mark(Point::StartOfCode, 1);
        break;
    case 8: // an op index past the op count
        state.m_disassembly = &disassembly;
        mark(Point::StartOfCode, 1);
        mark(Point::ForGenerate, valid ? 0 : 1);
        break;
    case 11: // a point after EndOfCode, which the adapter checks (the order before it is Swift's)
        state.m_disassembly = &disassembly;
        mark(Point::StartOfCode, 1);
        mark(Point::EndOfGenerate);
        mark(Point::EndOfBacktrack);
        mark(Point::EndOfCode);
        RELEASE_ASSERT(disassembly.disassembler());
        if (!valid)
            mark(Point::EndOfBacktrack);
        break;
    case 10: { // a label offset below the one before it (only the adapter sees offsets: called directly)
        state.m_disassembly = &disassembly;
        mark(Point::StartOfCode, 1);
        state.m_jit.breakpoint();
        mark(Point::EndOfGenerate);
        // An incomplete protocol gives no disassembler, so nothing is dumped.
        RELEASE_ASSERT(!disassembly.disassembler());
        disassembly.mark(Point::EndOfBacktrack, 0, { }, 0, state.m_jit, valid ? state.m_jit.m_assembler.codeSize() : 0);
        break;
    }
    }
    state.endContext();
}

#endif // CPU(ARM64)

void yarrConstructorScratchStepsForTesting()
{
    JSCSwift::yarrConstructorScratchStepsForTesting();
}

intptr_t yarrKeptPatternBytesForTesting()
{
    return JSCSwift::yarrKeptBytesForTesting();
}

// TestWebKitAPI's YarrKeptPattern.ReusedMatchesFresh and OptionsChangeParsesAgain: one pattern (8- or 16-bit) created
// with `creationAllowsRegExpBufferBoundaries`, then compiled in `executionMode` from the parsed
// model and from a fresh parse. Returns 0 when the parsed model was reused and equals the fresh one, plus 2 when it was
// parsed again, plus 1 when the two differ; 4 when the creation fails.
uint32_t yarrKeptPatternMatchesFreshForTesting(StringView pattern, OptionSet<Flags> patternFlags, ExecutionMode patternExecutionMode, bool creationAllowsRegExpBufferBoundaries)
{
    uint32_t flags = patternFlags.toRaw();
    uint8_t executionMode = static_cast<uint8_t>(patternExecutionMode);
    auto keptPattern = JSCSwift::YarrKeptPattern::init();
    auto creation = pattern.is8Bit()
        ? JSCSwift::yarrCreationMetadata8(bytesOfLatin1Characters(pattern.span8()), flags, creationAllowsRegExpBufferBoundaries, keptPattern)
        : JSCSwift::yarrCreationMetadata16(pattern.span16(), flags, creationAllowsRegExpBufferBoundaries, keptPattern);
    if (creation.scalars.errorCode != static_cast<uint32_t>(ErrorCode::NoError))
        return 4;
    bool allowRegExpBufferBoundaries = Options::useRegExpBufferBoundaries();
    auto compile = [&](swift::Optional<JSCSwift::YarrKeptPattern> keptPattern) {
        return pattern.is8Bit()
            ? JSCSwift::yarrCompilePattern8ForTesting(bytesOfLatin1Characters(pattern.span8()), flags, executionMode, allowRegExpBufferBoundaries, keptPattern)
            : JSCSwift::yarrCompilePattern16ForTesting(pattern.span16(), flags, executionMode, allowRegExpBufferBoundaries, keptPattern);
    };
    auto kept = compile(swift::Optional<JSCSwift::YarrKeptPattern>::init(keptPattern));
    auto fresh = compile(swift::Optional<JSCSwift::YarrKeptPattern>::none());
    RELEASE_ASSERT(kept.size() >= 2);
    bool reused = kept[kept.size() - 1];
    bool same = kept[kept.size() - 2] == executionMode
        && std::equal(kept.begin(), kept.end() - 2, fresh.begin(), fresh.end());
    return (reused ? 0 : 2) + (same ? 0 : 1);
}

} // namespace JSC::Yarr

#endif // ENABLE(YARR_JIT)
