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

// The assembler's state and offset encoding, for its C++ only (Swift never sees this header). Encoded values carry the
// decoded fields of a Jump, Label or DataLabelPtr, never their bytes: AssemblerLabel is address-signed under
// JIT_SIGN_ASSEMBLER_BUFFER.

#include "CCallHelpers.h"
#include "RegisterAtOffsetList.h"
#include "YarrCanonicalize.h"
#include "YarrJIT.h"
#include "YarrJITSwiftAssembler.h"
#include <bit>
#include <wtf/PtrTag.h>
#include <wtf/Vector.h>

namespace JSC::Yarr {

class YarrJITSwiftDisassembly;

// The assembler's state over the CCallHelpers of one entry call (jitCompile's own, or the DFG's or FTL's,
// borrowed for an inlined test). Lives on the C++ entry's stack for the call.
class YarrJITSwiftAssemblerState final : public YarrJITSwiftAssembler {
    WTF_FORBID_HEAP_ALLOCATION;
public:
    struct PatchRecord {
        CCallHelpers::DataLabelPtr dataLabel;
        CCallHelpers::Label label;
    };

    // The private members, for C++ that drives a context without Swift (the assembler's checks).
    using YarrJITSwiftAssembler::beginContext, YarrJITSwiftAssembler::endContext, YarrJITSwiftAssembler::adopt, YarrJITSwiftAssembler::link,
        YarrJITSwiftAssembler::linkTo, YarrJITSwiftAssembler::patch, YarrJITSwiftAssembler::emitFunctionPrologueSavingLinkRegister,
        YarrJITSwiftAssembler::emitFunctionEpilogueAndReturn, YarrJITSwiftAssembler::returnWithoutFrame,
        YarrJITSwiftAssembler::enterJITCage, YarrJITSwiftAssembler::returnThroughJITCage,
        YarrJITSwiftAssembler::markDisassembly,
        YarrJITSwiftAssembler::nearCallTryReadUnicodeCharSlowThunk, YarrJITSwiftAssembler::nearCallAreCanonicallyEquivalentThunk;

    YarrJITSwiftAssemblerState(CCallHelpers& jit, VM* vm, YarrBoyerMooreData* boyerMooreData, YarrCodeBlock* codeBlock)
        : m_jit(jit)
        , m_vm(vm)
        , m_boyerMooreData(boyerMooreData)
        , m_codeBlock(codeBlock)
    {
        RELEASE_ASSERT(!codeBlock || static_cast<YarrBoyerMooreData*>(codeBlock) == boyerMooreData);
    }

    // The state over the DFG's or FTL's CCallHelpers, borrowed for one inlined test (jitCompileInlinedTest). Its
    // code goes on into the caller's: the frame and return members, which would push a frame or return from the middle
    // of the caller's code, trap on it.
    struct BorrowedForInlinedTest { };
    YarrJITSwiftAssemblerState(BorrowedForInlinedTest, CCallHelpers& jit, VM* vm, YarrBoyerMooreData& boyerMooreData)
        : m_jit(jit)
        , m_vm(vm)
        , m_boyerMooreData(&boyerMooreData)
        , m_codeBlock(nullptr)
        , m_borrowed(true)
    {
    }

    // The maps this compile added are the entry's to hand to set*Code or saveMaps before the code is linked, since the
    // code holds their addresses: a state that dies still holding one traps.
    ~YarrJITSwiftAssemblerState()
    {
        RELEASE_ASSERT(m_bmMaps.isEmpty());
    }

    // The Boyer-Moore maps, moved out: the one way they leave the state.
    Vector<UniqueRef<BoyerMooreBitmap::Map>> takeBoyerMooreMaps() { return std::exchange(m_bmMaps, { }); }

    CCallHelpers& m_jit;
    // The VM whose code block will hold the code, so that its thunks (nearCall*Thunk) outlive the code.
    // Every entry names it; null only where no thunk is emitted (the per-operation compare), and a thunk call traps.
    VM* const m_vm;
    // The compile's YarrDisassembler adapter (YarrJITSwiftDisassembly.h), set by the entry before the context when
    // Options::dumpDisassembly() || Options::dumpRegExpDisassembly(); null otherwise, and markDisassembly does nothing.
    YarrJITSwiftDisassembly* m_disassembly { nullptr };
    // The code block for jitCompile, the DFG's or FTL's YarrBoyerMooreData and no code block for an inlined test.
    // They outlive the code, which holds their tables' addresses. Null only where no table is
    // added (the per-operation compare), and adding one traps.
    YarrBoyerMooreData* const m_boyerMooreData;
    YarrCodeBlock* const m_codeBlock;
    // Set only by the BorrowedForInlinedTest constructor: the frame and return members trap on it.
    const bool m_borrowed { false };
    Vector<PatchRecord> m_patches;
    // Mutable: endContext() is const (YarrJITSwiftAssembler.h).
    mutable uint64_t m_generation { 0 };
    mutable bool m_inContext { false };

private:
    friend class YarrJITSwiftAssembler;
    // The Boyer-Moore maps this compile added, which the entry takes (takeBoyerMooreMaps) and hands to
    // set*Code or saveMaps.
    Vector<UniqueRef<BoyerMooreBitmap::Map>> m_bmMaps;

    // The kinds of table address the code holds; a bit table has two.
    enum class TableAddressKind : uint8_t { Latin1Table = 1, CharacterClassBitTableWordIndices, CharacterClassBitTableWords, BoyerMooreBitmap };

    // The address of a table this state issued `table` for, as its kind's member embeds it. RELEASE_ASSERTs the id's
    // kind and index.
    const void* tableAddress(YarrJITTableID table, TableAddressKind addressKind) const
    {
        size_t index = table.m_index;
        switch (addressKind) {
        case TableAddressKind::Latin1Table:
            RELEASE_ASSERT(table.m_kind == YarrJITTableID::Kind::Latin1Table);
            RELEASE_ASSERT(m_boyerMooreData && index < m_boyerMooreData->latin1TableCount());
            return m_boyerMooreData->latin1Table(index).data.data();
        case TableAddressKind::CharacterClassBitTableWordIndices:
        case TableAddressKind::CharacterClassBitTableWords: {
            auto& bitTable = ownCharacterClassBitTable(table);
            if (addressKind == TableAddressKind::CharacterClassBitTableWordIndices)
                return bitTable.wordIndices().data();
            return bitTable.words().data();
        }
        case TableAddressKind::BoyerMooreBitmap: {
            RELEASE_ASSERT(table.m_kind == YarrJITTableID::Kind::BoyerMooreBitmap);
            RELEASE_ASSERT(m_boyerMooreData);
            size_t savedCount = m_boyerMooreData->boyerMooreBitmapCount();
            if (index < savedCount)
                return m_boyerMooreData->boyerMooreBitmap(index).storage().data();
            RELEASE_ASSERT(index - savedCount < m_bmMaps.size());
            return m_bmMaps[index - savedCount]->storage().data();
        }
        }
        RELEASE_ASSERT_NOT_REACHED();
    }

    // The bit table this state issued `table` for. RELEASE_ASSERTs the id's kind and index.
    const CharacterClassBitTable& ownCharacterClassBitTable(YarrJITTableID table) const
    {
        RELEASE_ASSERT(table.m_kind == YarrJITTableID::Kind::CharacterClassBitTable);
        RELEASE_ASSERT(m_codeBlock && table.m_index < m_codeBlock->characterClassBitTableCount());
        return m_codeBlock->characterClassBitTable(table.m_index);
    }

    // The resolvers of the private rows' kinds (generateYarrJITAssemblerFacade.py's PRIVATE_ARGUMENTS): the generated
    // bodies call one per operand and carry no check, so every check of a name Swift passes is here, written by hand
    // and reviewed as unsafe code. sharedClassTableEntry: the BMP table of a shared class, RELEASE_ASSERTed in range
    // and present.
    static intptr_t resolveSharedCharacterClassTable(uint32_t sharedCharacterClass)
    {
        return std::bit_cast<intptr_t>(yarrSharedCharacterClassTable(sharedCharacterClass));
    }
    // latin1CanonicalizationEntry.
    static intptr_t resolveLatin1CanonicalizationTable() { return std::bit_cast<intptr_t>(&latin1CanonicalizationTable); }
    // latin1TableEntry, bitTableWordIndexEntry, bitTableWordEntry and boyerMooreBitmapAddress: tableAddress, which
    // RELEASE_ASSERTs the id's kind and index.
    intptr_t resolveTableEntry(YarrJITTableID table, TableAddressKind addressKind) { return std::bit_cast<intptr_t>(tableAddress(table, addressKind)); }
    const void* resolveTableAddress(YarrJITTableID table, TableAddressKind addressKind) { return tableAddress(table, addressKind); }
    // bitTableLimit: the stored table's bound, so that no limit can be paired with another table's id.
    MacroAssembler::TrustedImm32 resolveBitTableLimit(YarrJITTableID table) const
    {
        return MacroAssembler::TrustedImm32(static_cast<int32_t>(ownCharacterClassBitTable(table).limit() >> CharacterClassBitTable::wordShift));
    }
    // tryReadUnicodeCharSlowThunk and areCanonicallyEquivalentThunk: the VM's stub, fetched as YarrJIT.cpp fetches it;
    // the VM is RELEASE_ASSERTed set. The frame that saved the link register, which the call overwrites, is
    // YarrJITContext.swift's precondition.
    CodeLocationLabel<NoPtrTag> resolveThunk(CodeLocationLabel<NoPtrTag> (*thunk)(VM&)) const
    {
        RELEASE_ASSERT(m_vm);
        return thunk(*m_vm);
    }

    // The callee saves: empty until the prologue saves them, cleared when a context begins and ends. The
    // return members restore it.
    mutable RegisterAtOffsetList m_calleeSaves;
};

static_assert(std::is_trivially_copyable_v<CCallHelpers::Jump::Bits>);
#if ENABLE(JIT_SIGN_ASSEMBLER_BUFFER)
static_assert(YARR_JIT_SIGNED_OFFSETS);
static_assert(sizeof(YarrJITJumpBits) == 16);
static_assert(sizeof(YarrJITOffset) == 8);
#else
static_assert(!YARR_JIT_SIGNED_OFFSETS);
static_assert(sizeof(YarrJITJumpBits) == sizeof(CCallHelpers::Jump::Bits));
static_assert(alignof(YarrJITJumpBits) == alignof(CCallHelpers::Jump::Bits));
static_assert(sizeof(YarrJITOffset) == sizeof(uint32_t));
#endif

// Under JIT_SIGN_ASSEMBLER_BUFFER an encoded offset is tagInt-signed with the process-dependent data key, as
// AssemblerLabel signs it, diversified by the assembler's address and the value's slot: a Swift value has no stable
// address. Without it, sign, authenticate and resign are identities.
struct YarrJITOffsetEncoding {
    static constexpr YarrJITSlot live = 0;
    struct Fields {
        uint32_t offset;
#if CPU(ARM64)
        uint32_t rest[2];
#endif
    };
    static_assert(sizeof(Fields) == sizeof(CCallHelpers::Jump::Bits));

    static ALWAYS_INLINE CCallHelpers::Jump decodeJump(const YarrJITJumpBits& bits, const void* assembler, YarrJITSlot slot)
    {
#if CPU(ARM64)
        Fields fields { authenticate(bits.m_offset, assembler, slot), { bits.m_rest[0], bits.m_rest[1] } };
#else
        Fields fields { authenticate(bits.m_offset, assembler, slot) };
#endif
        return CCallHelpers::Jump::fromBits(std::bit_cast<CCallHelpers::Jump::Bits>(fields));
    }
    template<typename Handle> static ALWAYS_INLINE Handle decode(YarrJITOffset value, const void* assembler) { return Handle::fromOffset(authenticate(value.m_offset, assembler, live)); }

    // YarrJITJumpBits or YarrJITOffset, moved between slots.
    template<typename Value> static ALWAYS_INLINE Value resign(Value value, const void* assembler, YarrJITSlot from, YarrJITSlot to)
    {
        value.m_offset = resign(value.m_offset, assembler, from, to);
        return value;
    }

    static ALWAYS_INLINE YarrJITFreshJump fresh(const CCallHelpers::Jump& jump, const void* assembler, uint64_t generation)
    {
        Fields fields = std::bit_cast<Fields>(jump.bits());
        YarrJITFreshJump result;
        result.m_bits.m_offset = sign(fields.offset, assembler, live);
#if CPU(ARM64)
        result.m_bits.m_rest[0] = fields.rest[0];
        result.m_bits.m_rest[1] = fields.rest[1];
#endif
        result.m_generation = generation;
        return result;
    }
    static ALWAYS_INLINE YarrJITFreshLabel fresh(CCallHelpers::Label label, const void* assembler, uint64_t generation) { return freshOffset<YarrJITFreshLabel>(label.offset(), assembler, generation); }
    static ALWAYS_INLINE YarrJITFreshDataLabelPtr fresh(CCallHelpers::DataLabelPtr label, const void* assembler, uint64_t generation) { return freshOffset<YarrJITFreshDataLabelPtr>(label.offset(), assembler, generation); }

private:
    template<typename Fresh> static ALWAYS_INLINE Fresh freshOffset(uint32_t offset, const void* assembler, uint64_t generation)
    {
        Fresh result;
        result.m_offset.m_offset = sign(offset, assembler, live);
        result.m_generation = generation;
        return result;
    }

#if ENABLE(JIT_SIGN_ASSEMBLER_BUFFER)
    static ALWAYS_INLINE PtrTag diversifier(const void* assembler, YarrJITSlot slot) { return std::bit_cast<PtrTag>(ptrauth_blend_discriminator(assembler, slot)); }
    static ALWAYS_INLINE uint64_t sign(uint32_t offset, const void* assembler, YarrJITSlot slot) { return tagInt(static_cast<uint64_t>(offset), diversifier(assembler, slot)); }
    // As AssemblerLabel's, a failed authentication truncated to 32 bits is caught only where FPAC traps.
    static ALWAYS_INLINE uint32_t authenticate(uint64_t word, const void* assembler, YarrJITSlot slot) { return static_cast<uint32_t>(untagInt(word, diversifier(assembler, slot))); }
    static ALWAYS_INLINE uint64_t resign(uint64_t word, const void* assembler, YarrJITSlot from, YarrJITSlot to)
    {
        return std::bit_cast<uint64_t>(ptrauth_auth_and_resign(std::bit_cast<void*>(word), ptrauth_key_process_dependent_data, diversifier(assembler, from), ptrauth_key_process_dependent_data, diversifier(assembler, to)));
    }
#else
    static ALWAYS_INLINE uint32_t sign(uint32_t offset, const void*, YarrJITSlot) { return offset; }
    static ALWAYS_INLINE uint32_t authenticate(uint32_t word, const void*, YarrJITSlot) { return word; }
    static ALWAYS_INLINE uint32_t resign(uint32_t word, const void*, YarrJITSlot, YarrJITSlot) { return word; }
#endif
};

} // namespace JSC::Yarr
