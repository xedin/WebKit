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

// The assembler the Swift Yarr JIT drives (YarrJITContext.swift). Swift imports this header, so it names no
// assembler header: values cross as plain words, and YarrJITSwiftAssembler.cpp converts them. The forwarders are
// generated from YarrJITAssemblerOperations.in; the checks are here and in the .cpp, written by hand.
//
// Safety model: Swift makes one compile context per entry call, which
// calls beginContext() and takes a 64-bit generation from one process-wide counter (never 0, never reused). Every
// live handle carries it, and every consumption of a live handle passes it back here, where it is RELEASE_ASSERTed
// against the context's. A producer returns a fresh value carrying the context's generation, which Swift can
// neither forge nor copy (a fresh jump is move-only) and which the context adopts once, checked. Every member that
// takes or returns an encoded value, or changes the context state, is private: Swift reaches it only from the
// fileprivate members of YarrJITContext.swift's extension (SWIFT_PRIVATE_FILEID), and C++ only through
// YarrJITSwiftAssemblerState.

#include <cstdint>
#include <span>
#include <string>

// ENABLE(JIT_SIGN_ASSEMBLER_BUFFER), which this header cannot see (asserted in YarrJITSwiftAssemblerInlines.h):
// encoded offsets are then tagInt-signed 64-bit words.
#if defined(__has_feature) && __has_feature(ptrauth_calls)
#define YARR_JIT_SIGNED_OFFSETS 1
#else
#define YARR_JIT_SIGNED_OFFSETS 0
#endif

namespace JSC {
class CCallHelpers;
class VM;
}

namespace JSC::Yarr {

struct YarrJITOffsetEncoding;

#if YARR_JIT_SIGNED_OFFSETS
using YarrJITOffsetWord = uint64_t;
#else
using YarrJITOffsetWord = uint32_t;
#endif

// The forwarders' register, scale, condition and SIMD operands. Each is one byte that only the generated
// YarrJITContextOperations.swift can make (its private constructor, SWIFT_PRIVATE_FILEID), from the Swift operand type
// of the same kind, whose values are the generated constants static_asserted against the C++ enums in
// YarrJITAssemblerOperations.cpp, or a register the DFG or FTL passed, checked once per inline compile. So the
// forwarders only ASSERT what they convert. C++ makes them only in YarrJITSwiftAssemblerTableTrapTest
// (YarrJITTestEntries.cpp).
#define YARR_JIT_SWIFT_OPERATIONS_FILE __attribute__((swift_attr("private_fileid:JSCSwift/YarrJITContextOperations.swift")))
#define YARR_JIT_OPERAND(Name) \
    class YARR_JIT_SWIFT_OPERATIONS_FILE Name { \
    public: \
        Name() = delete; \
        uint8_t value() const { return m_value; } \
    private: \
        friend struct YarrJITSwiftAssemblerTableTrapTest; \
        explicit Name(uint8_t value) \
            : m_value(value) \
        { \
        } \
        uint8_t m_value; \
    };
YARR_JIT_OPERAND(YarrJITGPROperand)
YARR_JIT_OPERAND(YarrJITFPROperand)
YARR_JIT_OPERAND(YarrJITScaleOperand)
YARR_JIT_OPERAND(YarrJITRelationalConditionOperand)
YARR_JIT_OPERAND(YarrJITResultConditionOperand)
YARR_JIT_OPERAND(YarrJITSIMDLaneOperand)
YARR_JIT_OPERAND(YarrJITSIMDSignModeOperand)
#undef YARR_JIT_OPERAND

// Where an encoded value is held, for the encoding's diversifier (YarrJITContext.swift's YarrJITSlot).
using YarrJITSlot = uint16_t;

// A Jump's encoded value: CCallHelpers::Jump::Bits with its offset encoded (its size; 16 bytes signed). Empty is the
// unset offset, which is never signed.
struct YarrJITJumpBits {
    YarrJITJumpBits() = default;
    bool isEmpty() const { return static_cast<uint32_t>(m_offset) == 0xffffffff; }
private:
    friend struct YarrJITOffsetEncoding;
    YarrJITOffsetWord m_offset { static_cast<YarrJITOffsetWord>(~0ull) };
#if defined(__aarch64__)
    // Jump::Bits after its offset: ARM64's bit number, jump type, condition, width and compare register.
    uint32_t m_rest[2] { 0, 0 };
#endif
};

// A Label's or DataLabelPtr's encoded value: its encoded offset (4 bytes, 8 signed). Empty is the unset offset.
struct YarrJITOffset {
    YarrJITOffset() = default;
    bool isEmpty() const { return static_cast<uint32_t>(m_offset) == 0xffffffff; }
private:
    friend struct YarrJITOffsetEncoding;
    YarrJITOffsetWord m_offset { static_cast<YarrJITOffsetWord>(~0ull) };
};

// A jump just emitted: its encoded value and the generation of the context it was emitted in. Move-only in Swift, and
// made only here, so a producer's jump is adopted into a handle once.
struct __attribute__((swift_attr("~Copyable"))) YarrJITFreshJump {
private:
    friend class YarrJITSwiftAssembler;
    friend struct YarrJITOffsetEncoding;
    YarrJITFreshJump() = default;
    YarrJITJumpBits m_bits;
    uint64_t m_generation { 0 };
};

// A label or data label just emitted: its offset and the generation of the context it was emitted in. Two types, so
// a label's offset never becomes a data label's.
struct YarrJITFreshLabel {
private:
    friend class YarrJITSwiftAssembler;
    friend struct YarrJITOffsetEncoding;
    YarrJITFreshLabel() = default;
    YarrJITOffset m_offset;
    uint64_t m_generation { 0 };
};

struct YarrJITFreshDataLabelPtr {
private:
    friend class YarrJITSwiftAssembler;
    friend struct YarrJITOffsetEncoding;
    YarrJITFreshDataLabelPtr() = default;
    YarrJITOffset m_offset;
    uint64_t m_generation { 0 };
};

// A table of the compile's code block or Boyer-Moore data, as the assembler issued it: its kind and its index in that
// kind's list. Swift holds it and passes it back, never an address; the assembler RELEASE_ASSERTs it in range at every
// use. The default value names no table.
struct YarrJITTableID {
    enum class Kind : uint8_t { None, Latin1Table, CharacterClassBitTable, BoyerMooreBitmap };

    YarrJITTableID() = default;
    bool isEmpty() const { return m_kind == Kind::None; }
private:
    friend class YarrJITSwiftAssembler;
    friend class YarrJITSwiftAssemblerState;
    YarrJITTableID(Kind kind, uint32_t index)
        : m_kind(kind)
        , m_index(index)
    {
    }
    Kind m_kind { Kind::None };
    uint32_t m_index { 0 };
};

// What a compile reports to jitCompile or jitCompileInlinedTest (YarrJITGeneratorResult, YarrJITGenerator.swift).
// Without emittedCode the other members are zero.
struct YarrJITCompileResult {
    uint32_t codeSize;
    uint32_t callFrameSizeInBytes;
    bool emittedCode;
    bool canInline;
    bool usesT2;
    bool hasFailureReason;
    // A JITFailureReason, read only when hasFailureReason.
    uint8_t failureReason;
    // An ErrorCode: the parse failed, which for a pattern RegExp accepted means it ran out of stack. No code then.
    uint32_t errorCode;
};

// The DFG's or FTL's YarrJITRegisters for an inlined test, in its order, each a GPRReg; InvalidGPRReg is 0xff.
struct YarrJITInlinedTestRegisters {
    uint8_t input;
    uint8_t index;
    uint8_t length;
    uint8_t output;
    uint8_t matchingContext;
    uint8_t freelistRegister;
    uint8_t returnRegister;
    uint8_t returnRegister2;
    uint8_t regT0;
    uint8_t regT1;
    uint8_t regT2;
    uint8_t regT3;
    uint8_t remainingMatchCount;
    uint8_t regUnicodeInputAndTrail;
    uint8_t unicodeAndSubpatternIdTemp;
    uint8_t endOfStringAddress;
    uint8_t firstCharacterAdditionalReadSize;
};

// SWIFT_PRIVATE_FILEID (wtf/SwiftBridging.h), spelled out since this header includes no WTF header: the private
// members below are reachable from YarrJITContext.swift's extensions and from no other Swift file.
#define YARR_JIT_SWIFT_CONTEXT_FILE __attribute__((swift_attr("private_fileid:JSCSwift/YarrJITContext.swift")))
// NOESCAPE (wtf/Compiler.h), spelled out for the same reason: a parameter the member does not keep past its return.
#define YARR_JIT_NOESCAPE __attribute__((noescape))

class __attribute__((swift_attr("~Sendable"))) YARR_JIT_SWIFT_CONTEXT_FILE YarrJITSwiftAssembler {
public:
    YarrJITSwiftAssembler(const YarrJITSwiftAssembler&) = delete;
    YarrJITSwiftAssembler& operator=(const YarrJITSwiftAssembler&) = delete;
    [[noreturn]] YarrJITSwiftAssembler(YarrJITSwiftAssembler&&);
    ~YarrJITSwiftAssembler();

#include "YarrJITAssemblerOperations.h"

    uint32_t codeSize();
    YarrJITFreshLabel label();

    // RELEASE_ASSERTs that a live handle's generation is the context's: at every consumption, a store insert included.
    void checkGeneration(uint64_t) const;

    // The tables of the compile's code block or Boyer-Moore data. Swift passes a table's contents (a Span: these
    // members are public, so Swift gets the safe overload) and gets back the id of the copy the assembler keeps:
    // addLatin1Table appends to the Boyer-Moore data's list (addLatin1Table); addCharacterClassBitTable dedupes into
    // the code block's list and is empty with no code block (bitTableFor); boyerMooreBitmap reuses a map an earlier
    // compile saved, or appends to the compile's own maps (getBoyerMooreBitmap). Each RELEASE_ASSERTs a live context
    // and the contents' sizes before reading them, and copies them before returning, keeping no pointer into them.
    // Tables only grow, and each emitting member (private) checks the id it is given, so an add from anywhere costs
    // only memory.
    YarrJITTableID addLatin1Table(YARR_JIT_NOESCAPE std::span<const uint8_t> table);
    YarrJITTableID addCharacterClassBitTable(YARR_JIT_NOESCAPE std::span<const uint16_t> wordIndices, YARR_JIT_NOESCAPE std::span<const uint64_t> words);
    YarrJITTableID boyerMooreBitmap(uint64_t word0, uint64_t word1);

protected:
    // The state is YarrJITSwiftAssemblerState's (YarrJITSwiftAssemblerInlines.h), which Swift never sees: with no
    // fields here, Swift imports this class as a safe type.
    YarrJITSwiftAssembler() = default;

private:
    friend class YarrJITSwiftAssemblerState;
    // Test-only: defined only in YarrJITTestEntries.cpp, where yarrJITTableTrapForTesting drives the table members
    // with ids and contents they trap on.
    friend struct YarrJITSwiftAssemblerTableTrapTest;

    // The compile context's state. beginContext RELEASE_ASSERTs that this assembler is not in a context and that no
    // context is live on this thread, and returns the context's generation; endContext clears both.
    uint64_t beginContext();
    void endContext() const; // const: the context's deinit holds the assembler immutably
    // A fresh value's encoded value, after RELEASE_ASSERTing that it was emitted in this context.
    YarrJITJumpBits adopt(YarrJITFreshJump);
    YarrJITOffset adopt(YarrJITFreshLabel);
    YarrJITOffset adopt(YarrJITFreshDataLabelPtr);

    // The raw consumers: a jump linked twice appends two link records, so these take encoded values and are reached
    // only from the context's fileprivate members, which consume a move-only handle first. A jump's slot is where its
    // value is held; a label is live.
    void link(YarrJITJumpBits, YarrJITSlot, uint64_t generation);
    void linkTo(YarrJITJumpBits, YarrJITSlot, YarrJITOffset, uint64_t generation);
    // Records that the pointer stored at the data label is the label's address, patched at link time. Both live.
    void patch(YarrJITOffset dataLabel, YarrJITOffset label, uint64_t generation);
    // A value moved into a stored slot (an insert, generation checked) or out to a live handle (a take or a read),
    // re-signed for the new slot as AssemblerLabel's copy is.
    YarrJITJumpBits store(YarrJITJumpBits, uint64_t generation, YarrJITSlot) const;
    YarrJITOffset store(YarrJITOffset, uint64_t generation, YarrJITSlot) const;
    YarrJITJumpBits take(YarrJITJumpBits, YarrJITSlot) const;
    YarrJITOffset take(YarrJITOffset, YarrJITSlot) const;

    // The rows naming a table or a thunk: generated from the private rows of YarrJITAssemblerOperations.in, each
    // emitting one MacroAssembler instruction. Swift names a process-wide table, a table by the id an adder
    // issued, or a VM thunk, never an address; the generated body converts each by one hand-written resolver of
    // YarrJITSwiftAssemblerState (YarrJITSwiftAssemblerInlines.h), which RELEASE_ASSERTs it (a shared class in range
    // with a table; an id of its kind and in range; the VM set and the frame that saved the link register), and carries
    // no check or branch itself. The tables are const statics, the code block's or the Boyer-Moore data's, and the
    // thunks the VM's, so every address outlives the code.
#include "YarrJITAssemblerPrivateOperations.h"

    // The frame and the JIT cage (generateEnter and generateReturn), raw: the frame's rules (the prologue first in the
    // context and once, no label at its address, the epilogue only after it, a frameless return only without it, the
    // cage's entry only under the option, none of them on a borrowed state) guard only emitted code, and are
    // YarrJITContext.swift's preconditions, in the one wrapper that calls each member. C++ calls these only from the
    // test friend. What guards C++ memory stays here: the callee save mask (within rbx, r12-r15 on x86_64; none on
    // ARM64 or in the cage) and the list the returns restore. emitFunctionPrologue, then generateEnter's callee saves
    // with no instruction boundary between, so no label can bind there: subPtr(callFrameRegister, their rounded size,
    // stackPointerRegister) and emitSaveCalleeSavesFor.
    void emitFunctionPrologueSavingLinkRegister(uint32_t calleeSaveMask);
    // The callee saves restored, emitFunctionEpilogue, then ret: one member, so nothing is emitted between them.
    void emitFunctionEpilogueAndReturn();
    // ret, for code with no frame (tagReturnAddress); RELEASE_ASSERTs that no callee save was saved.
    void returnWithoutFrame();
    // generateEnter under Options::useJITCage() (ARM64E only): the cage's thunk did the prologue, so nothing is
    // emitted.
    void enterJITCage(uint32_t calleeSaveMask);
    // generateReturn under the cage (ARM64E only): the callee saves restored, then farJump(vmEntryToYarrJITAfter).
    void returnThroughJITCage();
    // Read-only, for the frame wrappers, which read them at every emit and keep neither:
    // Options::useJITCage() on ARM64E and false elsewhere; whether the state is borrowed for an inlined test, set
    // only by its constructor.
    bool useJITCage() const;
    bool isBorrowed() const;
    // The YarrDisassembler's points (YarrJITDisassemblyPoint in YarrJITContext.swift): a Comment is recorded as
    // JIT_COMMENT records it; any other point only with a disassembler for the compile, whose label is taken here,
    // never handed to Swift, and so is no jump target (the prologue's no-label check does not count it).
    // RELEASE_ASSERTs the point; StartOfCode carries the op count in opIndex, once, and the adapter RELEASE_ASSERTs
    // every per-op point's index below it.
    // `text` is Swift's: the variant at StartOfCode, the op's dumpFor line at ForGenerate and ForBacktrack, with
    // `indentDelta`, its dumpFor result, and at Comment a comment's text.
    void markDisassembly(uint8_t point, uint32_t opIndex, const std::string& text, int8_t indentDelta);
    // Options::verboseRegExpCompilation()'s lines, which the compile collects under the option and prints here before
    // a VM thunk call and when it ends: `text` is Swift's, each line ending in a newline.
    void logVerboseCompilation(const std::string& text) const;
    // The probe emitted under Options::traceRegExpJITExecution() at each reentry label and backtrack link, which
    // prints "RegExpJIT [<op>] <text> index=<index>" when the code runs. `text` is Swift's: the op's name, with ".bt"
    // at a backtrack link.
    void traceExecution(uint32_t opIndex, const std::string& text, YarrJITGPROperand index);

    CCallHelpers& jit();
    // A Jump, Label or DataLabelPtr made fresh with this context's generation (defined in the .cpp).
    template<typename Handle> auto fresh(Handle);
};

} // namespace JSC::Yarr
