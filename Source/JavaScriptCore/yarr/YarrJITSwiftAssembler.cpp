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
#include "YarrJITSwiftAssembler.h"

// The Yarr JIT is Swift's, and its offset encoding (YarrJITSwiftAssemblerInlines.h) knows only ARM64 (arm64e included)
// and X86_64 jumps: elsewhere, turn off ENABLE(YARR_JIT) and use the interpreter.
#if ENABLE(YARR_JIT) && !(CPU(ARM64) || CPU(X86_64))
#error "ENABLE(YARR_JIT) requires CPU(ARM64) or CPU(X86_64)"
#endif

#if ENABLE(YARR_JIT)

#include "CCallHelpers.h"
#include "Options.h"
#include "ProbeContext.h"
#include "StackAlignment.h"
#include "YarrCanonicalize.h"
#include "YarrJIT.h"
#include "YarrJITRegisters.h"
#include "YarrJITSwiftAssemblerInlines.h"
#include "YarrJITSwiftDisassembly.h"
#include "YarrMatchingContextHolder.h"
#include "YarrPattern.h"
#include <atomic>

// Out of line to C++, so Swift links them; inlined into the Swift across the thin-LTO link.
#define YARR_JIT_FORWARDER __attribute__((always_inline))

namespace JSC::Yarr {

// The values YarrJITGenerator.swift copies (YarrJITGeneratorConstants and YarrJITFailureReason).
static_assert(static_cast<int>(JSRegExpResult::JITCodeFailure) == -2 && static_cast<int>(JSRegExpResult::ErrorNoMatch) == -1);
static_assert(MatchingContextHolder::offsetOfStackLimit() == 8 && MatchingContextHolder::offsetOfFreeList() == 16);
static_assert(matchLimit == 100'000'000 && stackAlignmentBytes() == 16);
static_assert(!static_cast<unsigned>(JITFailureReason::Lookbehind) && static_cast<unsigned>(JITFailureReason::ParenthesisNestedTooDeep) == 1 && static_cast<unsigned>(JITFailureReason::ExecutableMemoryAllocationFailure) == 2);
static_assert(static_cast<unsigned>(JITFailureReason::OffsetTooLarge) == 3 && static_cast<unsigned>(JITFailureReason::GeneratedCodeSizeTooLarge) == 4);
// The CanonicalMode values the backreference code passes the areCanonicallyEquivalent thunk (YarrJITGenerator+BackReferences.swift).
static_assert(!static_cast<int>(CanonicalMode::UCS2) && static_cast<int>(CanonicalMode::Unicode) == 1);
// YarrJITDisassemblyPoint (YarrJITContext.swift), which markDisassembly takes as a uint8_t.
static_assert(!static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::StartOfCode) && static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::ForGenerate) == 1 && static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::ForBacktrack) == 2);
static_assert(static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::EndOfGenerate) == 3 && static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::EndOfBacktrack) == 4 && static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::EndOfCode) == 5 && static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::Comment) == 6);
// YarrJITGeneratorRegisters' roles are pinned with the operands, in YarrJITAssemblerOperations.cpp.

// YarrJITSwiftAssembler's shape: no data and no vtable, so Swift imports it as a safe type; not made, copied or
// assigned outside C++; a move that traps; a non-trivial destructor, so Swift never moves it bitwise and state(*this)
// stays at the entry's address.
static_assert(std::is_empty_v<YarrJITSwiftAssembler>);
static_assert(!std::is_polymorphic_v<YarrJITSwiftAssembler>);
static_assert(!std::is_default_constructible_v<YarrJITSwiftAssembler>);
static_assert(!std::is_copy_constructible_v<YarrJITSwiftAssembler>);
static_assert(!std::is_copy_assignable_v<YarrJITSwiftAssembler>);
static_assert(!std::is_move_assignable_v<YarrJITSwiftAssembler>);
static_assert(std::is_move_constructible_v<YarrJITSwiftAssembler>);
static_assert(!std::is_trivially_destructible_v<YarrJITSwiftAssembler>);

// One process-wide counter: a context's generation is never 0 and never reused.
static std::atomic<uint64_t> s_lastGeneration { 0 };
// Whether a compile context is live on this thread: a check of nesting per compile (a second state over a borrowed
// CCallHelpers included), not of which thread uses a context.
static thread_local bool s_threadHasLiveContext { false };

static ALWAYS_INLINE YarrJITSwiftAssemblerState& state(YarrJITSwiftAssembler& assembler) { return static_cast<YarrJITSwiftAssemblerState&>(assembler); }
static ALWAYS_INLINE const YarrJITSwiftAssemblerState& state(const YarrJITSwiftAssembler& assembler) { return static_cast<const YarrJITSwiftAssemblerState&>(assembler); }

YarrJITSwiftAssembler::YarrJITSwiftAssembler(YarrJITSwiftAssembler&&)
{
    RELEASE_ASSERT_NOT_REACHED();
}

ALWAYS_INLINE CCallHelpers& YarrJITSwiftAssembler::jit() { return state(*this).m_jit; }

YarrJITSwiftAssembler::~YarrJITSwiftAssembler() = default;

YARR_JIT_FORWARDER uint32_t YarrJITSwiftAssembler::codeSize() { return jit().m_assembler.codeSize(); }

uint64_t YarrJITSwiftAssembler::beginContext()
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(!state.m_inContext);
    RELEASE_ASSERT(!s_threadHasLiveContext);
    state.m_inContext = true;
    s_threadHasLiveContext = true;
    state.m_calleeSaves = RegisterAtOffsetList();
    state.m_generation = s_lastGeneration.fetch_add(1, std::memory_order_relaxed) + 1;
    RELEASE_ASSERT(state.m_generation);
    return state.m_generation;
}

void YarrJITSwiftAssembler::endContext() const
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    state.m_inContext = false;
    state.m_generation = 0;
    state.m_calleeSaves = RegisterAtOffsetList();
    s_threadHasLiveContext = false;
}

YARR_JIT_FORWARDER void YarrJITSwiftAssembler::checkGeneration(uint64_t generation) const
{
    RELEASE_ASSERT(generation == state(*this).m_generation); // never 0 in a context
}

template<typename Handle>
ALWAYS_INLINE auto YarrJITSwiftAssembler::fresh(Handle handle)
{
    return YarrJITOffsetEncoding::fresh(handle, this, state(*this).m_generation);
}

YARR_JIT_FORWARDER YarrJITJumpBits YarrJITSwiftAssembler::adopt(YarrJITFreshJump jump)
{
    checkGeneration(jump.m_generation);
    return jump.m_bits;
}

YARR_JIT_FORWARDER YarrJITOffset YarrJITSwiftAssembler::adopt(YarrJITFreshLabel label)
{
    checkGeneration(label.m_generation);
    return label.m_offset;
}

YARR_JIT_FORWARDER YarrJITOffset YarrJITSwiftAssembler::adopt(YarrJITFreshDataLabelPtr label)
{
    checkGeneration(label.m_generation);
    return label.m_offset;
}

YARR_JIT_FORWARDER void YarrJITSwiftAssembler::link(YarrJITJumpBits jump, YarrJITSlot slot, uint64_t generation)
{
    checkGeneration(generation);
    YarrJITOffsetEncoding::decodeJump(jump, this, slot).link(&jit());
}

YARR_JIT_FORWARDER void YarrJITSwiftAssembler::linkTo(YarrJITJumpBits jump, YarrJITSlot slot, YarrJITOffset label, uint64_t generation)
{
    checkGeneration(generation);
    YarrJITOffsetEncoding::decodeJump(jump, this, slot).linkTo(YarrJITOffsetEncoding::decode<CCallHelpers::Label>(label, this), &jit());
}

YARR_JIT_FORWARDER void YarrJITSwiftAssembler::patch(YarrJITOffset dataLabel, YarrJITOffset label, uint64_t generation)
{
    checkGeneration(generation);
    state(*this).m_patches.append({ YarrJITOffsetEncoding::decode<CCallHelpers::DataLabelPtr>(dataLabel, this), YarrJITOffsetEncoding::decode<CCallHelpers::Label>(label, this) });
}

// Re-signed for the slot a value moves to: checked at an insert, as every consumption of a live handle is.
YARR_JIT_FORWARDER YarrJITJumpBits YarrJITSwiftAssembler::store(YarrJITJumpBits value, uint64_t generation, YarrJITSlot slot) const
{
    checkGeneration(generation);
    return YarrJITOffsetEncoding::resign(value, this, YarrJITOffsetEncoding::live, slot);
}

YARR_JIT_FORWARDER YarrJITOffset YarrJITSwiftAssembler::store(YarrJITOffset value, uint64_t generation, YarrJITSlot slot) const
{
    checkGeneration(generation);
    return YarrJITOffsetEncoding::resign(value, this, YarrJITOffsetEncoding::live, slot);
}

YARR_JIT_FORWARDER YarrJITJumpBits YarrJITSwiftAssembler::take(YarrJITJumpBits value, YarrJITSlot slot) const { return YarrJITOffsetEncoding::resign(value, this, slot, YarrJITOffsetEncoding::live); }
YARR_JIT_FORWARDER YarrJITOffset YarrJITSwiftAssembler::take(YarrJITOffset value, YarrJITSlot slot) const { return YarrJITOffsetEncoding::resign(value, this, slot, YarrJITOffsetEncoding::live); }

YARR_JIT_FORWARDER YarrJITFreshLabel YarrJITSwiftAssembler::label() { return fresh(jit().label()); }

// The code block's and Boyer-Moore data's tables (YarrJITSwiftAssembler.h): Swift passes contents, and the rows that
// emit a table's address resolve it from the id issued for them (YarrJITSwiftAssemblerState::resolveTableEntry).
YarrJITTableID YarrJITSwiftAssembler::addLatin1Table(YARR_JIT_NOESCAPE std::span<const uint8_t> contents)
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    RELEASE_ASSERT(state.m_boyerMooreData);
    RELEASE_ASSERT(contents.size() == CharacterClass::latin1TableSize);
    CharacterClass::ByteTable table;
    std::ranges::copy(contents, table.data.begin());
    state.m_boyerMooreData->addLatin1Table(table);
    YarrJITTableID id { YarrJITTableID::Kind::Latin1Table, static_cast<uint32_t>(state.m_boyerMooreData->latin1TableCount() - 1) };
    return id;
}

YarrJITTableID YarrJITSwiftAssembler::addCharacterClassBitTable(YARR_JIT_NOESCAPE std::span<const uint16_t> wordIndices, YARR_JIT_NOESCAPE std::span<const uint64_t> words)
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    if (!state.m_codeBlock)
        return { };
    // CharacterClassBitTable's constructor RELEASE_ASSERTs the sizes and every index below the word count, and copies
    // both.
    auto table = makeUniqueRef<CharacterClassBitTable>(wordIndices, words);
    size_t index = state.m_codeBlock->characterClassBitTableIndex(WTF::move(table));
    YarrJITTableID id { YarrJITTableID::Kind::CharacterClassBitTable, static_cast<uint32_t>(index) };
    return id;
}

YarrJITTableID YarrJITSwiftAssembler::boyerMooreBitmap(uint64_t word0, uint64_t word1)
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    RELEASE_ASSERT(state.m_boyerMooreData);
    BoyerMooreBitmap::Map map;
    static_assert(sizeof(BoyerMooreBitmap::Map::WordType) == sizeof(uint64_t));
    // YarrBoyerMooreMap's mapSize and its two words.
    static_assert(BoyerMooreBitmap::Map::size() == 2 * 64);
    map.storage()[0] = word0;
    map.storage()[1] = word1;
    size_t index;
    if (auto existing = state.m_boyerMooreData->reusableBoyerMooreBitmapIndex(map))
        index = *existing;
    else {
        index = state.m_boyerMooreData->boyerMooreBitmapCount() + state.m_bmMaps.size();
        state.m_bmMaps.append(makeUniqueRef<BoyerMooreBitmap::Map>(map));
    }
    YarrJITTableID id { YarrJITTableID::Kind::BoyerMooreBitmap, static_cast<uint32_t>(index) };
    return id;
}

// generateEnter's callee saves (calleeSaveRegisters, by register number), emitted with no instruction boundary after
// the prologue (or the cage's entry), so that no label can bind between them. None on ARM64.
static void emitSaveCalleeSaves(CCallHelpers& jit, RegisterAtOffsetList& calleeSaves, uint32_t registerMask)
{
    if (!registerMask)
        return;
#if CPU(X86_64)
    constexpr uint32_t allowed = (1u << X86Registers::ebx) | (1u << X86Registers::r12) | (1u << X86Registers::r13)
        | (1u << X86Registers::r14) | (1u << X86Registers::r15);
    RELEASE_ASSERT(!(registerMask & ~allowed));
    RegisterSet registers;
    for (unsigned reg = 0; reg < 32; ++reg) {
        if (registerMask & (1u << reg))
            registers.add(static_cast<GPRReg>(reg), IgnoreVectors);
    }
    calleeSaves = RegisterAtOffsetList(registers);
    size_t stackSizeForCalleeSaves = WTF::roundUpToMultipleOf<stackAlignmentBytes()>(calleeSaves.registerCount() * sizeof(UCPURegister));
    jit.subPtr(GPRInfo::callFrameRegister, CCallHelpers::TrustedImm32(stackSizeForCalleeSaves), MacroAssembler::stackPointerRegister);
    jit.emitSaveCalleeSavesFor(&calleeSaves);
#else
    // calleeSaveRegisters is empty on ARM64.
    UNUSED_PARAM(jit);
    UNUSED_PARAM(calleeSaves);
    RELEASE_ASSERT_NOT_REACHED();
#endif
}

// The frame members are raw: their rules are YarrJITContext.swift's (see YarrJITSwiftAssembler.h).
void YarrJITSwiftAssembler::emitFunctionPrologueSavingLinkRegister(uint32_t calleeSaveMask)
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    jit().emitFunctionPrologue();
    emitSaveCalleeSaves(jit(), state.m_calleeSaves, calleeSaveMask);
}

void YarrJITSwiftAssembler::emitFunctionEpilogueAndReturn()
{
    jit().emitRestoreCalleeSavesFor(&state(*this).m_calleeSaves);
    jit().emitFunctionEpilogue();
    jit().ret();
}

void YarrJITSwiftAssembler::returnWithoutFrame()
{
    // Callee saves are saved only by the prologue, below its frame.
    RELEASE_ASSERT(!state(*this).m_calleeSaves.registerCount());
    jit().ret();
}

void YarrJITSwiftAssembler::enterJITCage(uint32_t calleeSaveMask)
{
    // calleeSaveRegisters is empty on ARM64, the cage's only CPU.
    RELEASE_ASSERT(!calleeSaveMask);
    // useJITCage() is false off ARM64E.
    RELEASE_ASSERT(useJITCage());
}

void YarrJITSwiftAssembler::returnThroughJITCage()
{
    RELEASE_ASSERT(useJITCage());
#if CPU(ARM64E)
    jit().emitRestoreCalleeSavesFor(&state(*this).m_calleeSaves);
    jit().farJump(MacroAssembler::TrustedImmPtr(retagCodePtr<void*, CFunctionPtrTag, OperationPtrTag>(&vmEntryToYarrJITAfter)), OperationPtrTag);
#endif
}

bool YarrJITSwiftAssembler::useJITCage() const
{
#if CPU(ARM64E)
    return Options::useJITCage();
#else
    return false;
#endif
}

bool YarrJITSwiftAssembler::isBorrowed() const { return state(*this).m_borrowed; }

void YarrJITSwiftAssembler::markDisassembly(uint8_t point, uint32_t opIndex, const std::string& text, int8_t indentDelta)
{
    auto& state = JSC::Yarr::state(*this);
    RELEASE_ASSERT(state.m_inContext);
    RELEASE_ASSERT(point <= static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::Comment));
    if (point == static_cast<uint8_t>(YarrJITSwiftDisassembly::Point::Comment)) {
        // As JIT_COMMENT records it, for the LinkBuffer's dump; comment() checks Options::needDisassemblySupport().
        jit().comment(text.c_str());
        return;
    }
    if (!state.m_disassembly) [[likely]]
        return;
    // A raw label: never adopted, so it neither reaches Swift nor counts as a label at the prologue's address.
    state.m_disassembly->mark(static_cast<YarrJITSwiftDisassembly::Point>(point), opIndex, text, indentDelta, jit(), jit().m_assembler.codeSize());
}

// The forwarders' operand conversions. An operand is made only from a generated constant pinned to its enum (the
// static_asserts in YarrJITAssemblerOperations.cpp) or a DFG or FTL register checked once per inline compile
// (YarrJITContextOperations.swift), so these only ASSERT: a C++ enum with no fixed type has no value outside its
// enumerators' bits.
ALWAYS_INLINE static MacroAssembler::RegisterID yarrJITRegister(YarrJITGPROperand operand)
{
    ASSERT(operand.value() <= MacroAssembler::lastRegister());
    return static_cast<MacroAssembler::RegisterID>(operand.value());
}

ALWAYS_INLINE static MacroAssembler::FPRegisterID yarrJITFPRegister(YarrJITFPROperand operand)
{
    ASSERT(operand.value() <= MacroAssembler::lastFPRegister());
    return static_cast<MacroAssembler::FPRegisterID>(operand.value());
}

template<typename Enum, Enum... enumerators>
ALWAYS_INLINE static Enum yarrJITEnumerator(uint8_t value)
{
    static_assert(((static_cast<unsigned>(enumerators) < 64) && ...));
    ASSERT(value < 64 && (((((uint64_t { 1 } << static_cast<unsigned>(enumerators)) | ...)) >> value) & 1));
    return static_cast<Enum>(value);
}

ALWAYS_INLINE static MacroAssembler::Scale yarrJITScale(YarrJITScaleOperand operand)
{
    using MA = MacroAssembler;
    return yarrJITEnumerator<MA::Scale, MA::TimesOne, MA::TimesTwo, MA::TimesFour, MA::TimesEight>(operand.value());
}

ALWAYS_INLINE static MacroAssembler::RelationalCondition yarrJITRelationalCondition(YarrJITRelationalConditionOperand operand)
{
    using MA = MacroAssembler;
    return yarrJITEnumerator<MA::RelationalCondition, MA::Equal, MA::NotEqual, MA::Above, MA::AboveOrEqual, MA::Below, MA::BelowOrEqual,
        MA::GreaterThan, MA::GreaterThanOrEqual, MA::LessThan, MA::LessThanOrEqual>(operand.value());
}

ALWAYS_INLINE static MacroAssembler::ResultCondition yarrJITResultCondition(YarrJITResultConditionOperand operand)
{
    using MA = MacroAssembler;
    return yarrJITEnumerator<MA::ResultCondition, MA::Carry, MA::Overflow, MA::Signed, MA::PositiveOrZero, MA::Zero, MA::NonZero>(operand.value());
}

ALWAYS_INLINE static SIMDInfo yarrJITSIMDInfo(YarrJITSIMDLaneOperand lane, YarrJITSIMDSignModeOperand sign)
{
    ASSERT(lane.value() <= static_cast<uint8_t>(SIMDLane::f64x2) && sign.value() <= static_cast<uint8_t>(SIMDSignMode::Unsigned));
    return SIMDInfo { static_cast<SIMDLane>(lane.value()), static_cast<SIMDSignMode>(sign.value()) };
}

void YarrJITSwiftAssembler::logVerboseCompilation(const std::string& text) const
{
    dataLog(text.c_str());
}

void YarrJITSwiftAssembler::traceExecution(uint32_t opIndex, const std::string& text, YarrJITGPROperand index)
{
    RELEASE_ASSERT(JSC::Yarr::state(*this).m_inContext);
    MacroAssembler::RegisterID indexReg = yarrJITRegister(index);
    jit().probeDebug([=](Probe::Context& ctx) {
        int32_t indexValue = static_cast<int32_t>(ctx.gpr(indexReg));
        dataLogLn("RegExpJIT [", opIndex, "] ", text.c_str(), " index=", indexValue);
    });
}

#include "YarrJITAssemblerOperations.cpp"

} // namespace JSC::Yarr

#endif // ENABLE(YARR_JIT)
