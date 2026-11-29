/*
 * Copyright (C) 2009-2026 Apple Inc. All rights reserved.
 * Copyright (C) 2019-2026 the V8 project authors. All rights reserved.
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
#include "YarrJIT.h"

#include "CCallHelpers.h"
#include "JITThunks.h"
#include "JSCSwiftInlines.h"
#include "LinkBuffer.h"
#include "Options.h"
#include "VM.h"
#include "Yarr.h"
#include "YarrCanonicalize.h"
#include "YarrInterpreterSwiftTypes.h"
#include "YarrJITRegisters.h"
#include "YarrJITSwiftAssemblerInlines.h"
#include "YarrJITSwiftDisassembly.h"
#include <wtf/TZoneMallocInlines.h>

WTF_ALLOW_UNSAFE_BUFFER_USAGE_BEGIN

#if ENABLE(YARR_JIT)

namespace JSC { namespace Yarr {
static constexpr int32_t errorCodePoint = -1;

static MacroAssemblerCodeRef<JITThunkPtrTag> tryReadUnicodeCharSlowThunkGenerator(VM&);

JSC_DECLARE_NOEXCEPT_JIT_OPERATION(operationAreCanonicallyEquivalent, bool, (unsigned, unsigned, CanonicalMode));

static MacroAssemblerCodeRef<JITThunkPtrTag> areCanonicallyEquivalentThunkGenerator(VM&);

// Since the generator areCanonicallyEquivalentThunkGenerator() needs to be static,
// we set the incoming argument registers to the thunk here and ASSERT at runtime
// that they match.
#if CPU(ARM64)
static constexpr GPRReg areCanonicallyEquivalentCharArgReg = ARM64Registers::x6;
static constexpr GPRReg areCanonicallyEquivalentPattCharArgReg = ARM64Registers::x7;
static constexpr GPRReg areCanonicallyEquivalentCanonicalModeArgReg = ARM64Registers::x10;
#elif CPU(X86_64)
static constexpr GPRReg areCanonicallyEquivalentCharArgReg = X86Registers::eax;
static constexpr GPRReg areCanonicallyEquivalentPattCharArgReg = X86Registers::r9;
static constexpr GPRReg areCanonicallyEquivalentCanonicalModeArgReg = X86Registers::r13;

// The thunk code assumes that we return the result to areCanonicallyEquivalentCharArgReg.
static_assert(areCanonicallyEquivalentCharArgReg == GPRInfo::returnValueGPR);
#endif
#if CPU(ARM64) || CPU(X86_64)
// The registers the JIT passes these in (YarrJITGeneratorRegisters, generateYarrJITAssemblerFacade.py).
static_assert(areCanonicallyEquivalentCharArgReg == YarrJITDefaultRegisters::regT0 && areCanonicallyEquivalentPattCharArgReg == YarrJITDefaultRegisters::regT1
    && areCanonicallyEquivalentCanonicalModeArgReg == YarrJITDefaultRegisters::regUnicodeInputAndTrail);
#endif

WTF_MAKE_TZONE_ALLOCATED_IMPL(YarrBoyerMooreData);
WTF_MAKE_TZONE_ALLOCATED_IMPL(YarrCodeBlock);

#if CPU(ARM64E)
JSC_ANNOTATE_JIT_OPERATION_RETURN(vmEntryToYarrJITAfter);
#endif

static constexpr MacroAssembler::TrustedImm32 surrogateTagMask = MacroAssembler::TrustedImm32(0xfc00fc00);
// YarrJITTermConstants (YarrJITGenerator+Terms.swift) mirrors these values.
static_assert(errorCodePoint == -1 && surrogateTagMask.m_value == static_cast<int32_t>(0xfc00fc00));

static void tryReadUnicodeCharSlowImpl(CCallHelpers& jit)
{
    MacroAssembler::JumpList bmpOnly;
    MacroAssembler::JumpList isBMP;
    MacroAssembler::JumpList notSurrogatePair;
    MacroAssembler::JumpList checkForDanglingSurrogates;
    MacroAssembler::JumpList bmpDone;
    MacroAssembler::JumpList haveResult;

    YarrJITDefaultRegisters regs;

    // Slow path for tryReadUnicodeCharImpl. Handles edge cases like dangling surrogates.
    // Its "calling convention" is unconventional.
    // It assumes the following registers are already populated with these values:
    // regs.regUnicodeInputAndTrail is the string address to start reading from.
    // regs.input contains the pointer of the beginning of the string.
    // regs.endOfStringAddress contains the address one past the end of the string.
    // For architectures that put the surrogate masks and tags in registers,
    // regs.surrogateTagMask contains 0xfc00fc00 and regs.surrogatePairTags contains 0xdc00d800.
    // regs.unicodeAndSubpatternIdTemp is used as a temporary.
    // The result is returned via regs.regT0.

    auto resultReg = regs.regT0;

    // Check if we can read two UTF-16 characters at once.
    jit.add64(MacroAssembler::TrustedImm32(4), regs.regUnicodeInputAndTrail, regs.unicodeAndSubpatternIdTemp);
    bmpOnly.append(jit.branchPtr(MacroAssembler::Above, regs.unicodeAndSubpatternIdTemp, regs.endOfStringAddress));

    // Load and try to process two UTF-16 characters.
    // If they are a proper surrogate pair, compute the non-BMP codepoint.
    jit.load32(MacroAssembler::Address(regs.regUnicodeInputAndTrail), resultReg);
#if CPU(ARM64)
    jit.and32AndSetFlags(surrogateTagMask, resultReg, regs.unicodeAndSubpatternIdTemp);
    isBMP.append(jit.branch(MacroAssembler::Zero));
#else
    jit.and32(surrogateTagMask, resultReg, regs.unicodeAndSubpatternIdTemp);
    isBMP.append(jit.branch32(MacroAssembler::Equal, regs.unicodeAndSubpatternIdTemp, MacroAssembler::TrustedImm32(0)));
#endif

    // if it is surrogate pair, we already handled it in the inlined code.

    // Check if we can return the dangling surrogate or if it is part of a valid pair where the leading surrogate
    // that is offset one character before the load pointer.
    jit.and32(MacroAssembler::TrustedImm32(0xffff), regs.unicodeAndSubpatternIdTemp);
    // If it is a leading surrogate, the check above proved that it wasn't followed by a trailing surrogate.
    // If so fall through, otherwise perform other dangling checks.
    checkForDanglingSurrogates.append(jit.branch32(MacroAssembler::Equal, regs.unicodeAndSubpatternIdTemp, MacroAssembler::TrustedImm32(0xdc00)));

    isBMP.link(jit);
    jit.and32(MacroAssembler::TrustedImm32(0xffff), resultReg);

    jit.ret();

    checkForDanglingSurrogates.link(&jit);
    // Remove the second character that we loaded.
    jit.and32(MacroAssembler::TrustedImm32(0xffff), resultReg);
    MacroAssembler::Label checkForDanglingSurrogatesLabel(&jit);

    // Can ew read the prior character?
    jit.subPtr(MacroAssembler::TrustedImm32(2), regs.regUnicodeInputAndTrail);
    // If not, we branch to return the dangling surrogate.
    bmpDone.append(jit.branchPtr(MacroAssembler::Below, regs.regUnicodeInputAndTrail, regs.input));

    // Load the prior character and check if it is a leading surrogate.
    jit.load16Unaligned(MacroAssembler::Address(regs.regUnicodeInputAndTrail), regs.regUnicodeInputAndTrail);
    jit.and32(surrogateTagMask, regs.regUnicodeInputAndTrail, regs.unicodeAndSubpatternIdTemp);
    // It wasn't a leading surrogate, so return the original dangling surrogate.
    bmpDone.append(jit.branch32(MacroAssembler::NotEqual, regs.unicodeAndSubpatternIdTemp, MacroAssembler::TrustedImm32(0xd800)));

    // The prior characters was a leading surrogate, Ecma262 says that this is an error, so return the error code point.
    jit.move(MacroAssembler::TrustedImm32(errorCodePoint), resultReg);
    bmpDone.append(jit.jump());

    bmpOnly.link(&jit);
    // Can't read two characters, then just read one.
    jit.load16Unaligned(MacroAssembler::Address(regs.regUnicodeInputAndTrail), resultReg);

    // Is the character a trailing surrogate?
    jit.and32(surrogateTagMask, resultReg, regs.unicodeAndSubpatternIdTemp);
    // If so, branch back to handle the possibility that we loaded the second surrogate of a proper pair.
    jit.branch32(MacroAssembler::Equal, regs.unicodeAndSubpatternIdTemp, MacroAssembler::TrustedImm32(0xdc00)).linkTo(checkForDanglingSurrogatesLabel, jit);

    bmpDone.link(&jit);

    haveResult.link(&jit);
}

static MacroAssemblerCodeRef<JITThunkPtrTag> tryReadUnicodeCharSlowThunkGenerator(VM&)
{
    CCallHelpers jit(nullptr);

    jit.tagReturnAddress();
    tryReadUnicodeCharSlowImpl(jit);
    jit.ret();

    LinkBuffer patchBuffer(jit, GLOBAL_THUNK_ID, LinkBuffer::Profile::Thunk);

    return FINALIZE_THUNK(patchBuffer, JITThunkPtrTag, "Yarr tryReadUnicodeChar"_s, "YARR tryReadUnicodeChar thunk");
}

static MacroAssemblerCodeRef<JITThunkPtrTag> areCanonicallyEquivalentThunkGenerator(VM&)
{
    CCallHelpers jit(nullptr);

    unsigned pushCount = 0;

#if CPU(ARM64)
    constexpr unsigned registersToSave = 16;

    auto pushCallerSavePair = [&] {
        jit.pushPair(GPRInfo::toRegister(pushCount), GPRInfo::toRegister(pushCount + 1));
        pushCount += 2;
    };

    auto popCallerSavePair = [&] {
        pushCount -= 2;
        jit.popPair(GPRInfo::toRegister(pushCount), GPRInfo::toRegister(pushCount + 1));
    };
#elif CPU(X86_64)
    constexpr unsigned registersToSave = 7;

    constexpr GPRReg callerSaves[registersToSave] = {
        // We don't save RAX since the return value ends up there.
        X86Registers::ecx,
        X86Registers::edx,
        X86Registers::esi,
        X86Registers::edi,
        X86Registers::r8,
        X86Registers::r9,
        X86Registers::r10
    };

    auto pushCallerSave = [&] {
        jit.push(callerSaves[pushCount]);
        pushCount++;
    };

    auto popCallerSave = [&] {
        pushCount--;
        jit.pop(callerSaves[pushCount]);
    };
#endif

    jit.emitFunctionPrologue();

#if CPU(ARM64)
    while (pushCount < registersToSave)
        pushCallerSavePair();
#elif CPU(X86_64)
    while (pushCount < registersToSave)
        pushCallerSave();
#endif

    jit.setupArguments<decltype(operationAreCanonicallyEquivalent)>(areCanonicallyEquivalentCharArgReg, areCanonicallyEquivalentPattCharArgReg, areCanonicallyEquivalentCanonicalModeArgReg);
    jit.callOperation<OperationPtrTag>(operationAreCanonicallyEquivalent);

#if CPU(ARM64)
    // Convert 8-bit bool result into 32 bit value and save in IP0 while restoring callee saves.
    jit.zeroExtend8To32(GPRInfo::returnValueGPR, ARM64Registers::ip0);

    while (pushCount)
        popCallerSavePair();

    jit.move(ARM64Registers::ip0, areCanonicallyEquivalentCharArgReg);
#elif CPU(X86_64)
    // Convert 8-bit bool result into 32 bit value.
    jit.zeroExtend8To32(GPRInfo::returnValueGPR, GPRInfo::returnValueGPR);

    while (pushCount)
        popCallerSave();
#endif

    ASSERT(!pushCount);

    jit.emitFunctionEpilogue();
    jit.ret();

    LinkBuffer patchBuffer(jit, GLOBAL_THUNK_ID, LinkBuffer::Profile::Thunk);

    return FINALIZE_THUNK(patchBuffer, JITThunkPtrTag, "Yarr areCanonicallyEquivalent", "YARR areCanonicallyEquivalent call");
}

JSC_DEFINE_NOEXCEPT_JIT_OPERATION(operationAreCanonicallyEquivalent, bool, (unsigned a, unsigned b, CanonicalMode canonicalMode))
{
    return areCanonicallyEquivalent(static_cast<char32_t>(a), static_cast<char32_t>(b), canonicalMode);
}

static void dumpCompileFailure(JITFailureReason failure)
{
    switch (failure) {
    case JITFailureReason::Lookbehind:
        dataLog("Can't JIT a pattern containing this kind of lookbehind\n");
        break;
    case JITFailureReason::ParenthesisNestedTooDeep:
        dataLog("Can't JIT pattern due to parentheses nested too deeply\n");
        break;
    case JITFailureReason::ExecutableMemoryAllocationFailure:
        dataLog("Can't JIT because of failure of allocation of executable memory\n");
        break;
    case JITFailureReason::OffsetTooLarge:
        dataLog("Can't JIT because pattern exceeds string length limits\n");
        break;
    case JITFailureReason::GeneratedCodeSizeTooLarge:
        dataLog("Can't JIT because generated code size exceeds limit\n");
        break;
    case JITFailureReason::PatternNotCompiled:
        dataLog("Can't JIT because the pattern did not compile, or its call frame is too large\n");
        break;
    }
}

// The failure reason of a compile's result (YarrJITGeneratorResult, YarrJITGenerator.swift), if it failed. A result
// without emitted code (the pattern constructor failed, or the frame is too large) falls back to the interpreter
// instead of crashing.
static std::optional<JITFailureReason> compileFailureReason(const YarrJITCompileResult& result)
{
    if (!result.emittedCode)
        return JITFailureReason::PatternNotCompiled;
    if (!result.hasFailureReason)
        return std::nullopt;
    RELEASE_ASSERT(result.failureReason <= static_cast<uint8_t>(JITFailureReason::GeneratedCodeSizeTooLarge));
    return static_cast<JITFailureReason>(result.failureReason);
}

// Links each data label to its label's address.
static void linkSwiftPatches(LinkBuffer& linkBuffer, const Vector<YarrJITSwiftAssemblerState::PatchRecord>& patches)
{
    for (auto& record : patches)
        linkBuffer.patch(record.dataLabel, linkBuffer.locationOf<YarrBacktrackPtrTag>(record.label));
}

// The pattern and its flags as the pattern dump prints them (YarrPatternModel.dumpPatternString).
static void dumpPatternString(StringView patternString, OptionSet<Flags> flags)
{
    static constexpr std::array<std::pair<Flags, char>, 6> printedFlags { {
        { Flags::Global, 'g' }, { Flags::IgnoreCase, 'i' }, { Flags::Multiline, 'm' }, { Flags::Unicode, 'u' }, { Flags::UnicodeSets, 'v' }, { Flags::Sticky, 'y' },
    } };
    dataLog("/"_s, patternString, "/"_s);
    for (auto [flag, name] : printedFlags) {
        if (flags.contains(flag))
            dataLog(name);
    }
}

ErrorCode jitCompile(StringView patternString, OptionSet<Flags> flags, CharSize charSize, std::optional<StringView> sampleString, VM* vm, YarrCodeBlock& codeBlock, ExecutionMode mode, JSCSwift::YarrKeptPattern* keptPattern)
{
    CCallHelpers masm;

    ASSERT(mode == ExecutionMode::MatchOnly || mode == ExecutionMode::IncludeSubpatterns);

    // The generator (yarrJITCompile) emits the code; it is linked and finalized here.
    // YarrSubjectSampler samples the middle sampleWindowSize characters (its sampleSize) of the sample, widened to 16
    // bits into a buffer on the stack.
    static constexpr unsigned sampleWindowSize = 128;
    std::array<char16_t, sampleWindowSize> sampleWindow;
    unsigned sampleWindowLength = 0;
    if (sampleString) {
        unsigned half = sampleString->length() > sampleWindow.size() ? (sampleString->length() - sampleWindow.size()) / 2 : 0;
        unsigned end = std::min<unsigned>(sampleString->length(), half + sampleWindow.size());
        for (unsigned i = half; i < end; ++i)
            sampleWindow[sampleWindowLength++] = (*sampleString)[i];
    }
    std::optional<YarrJITSwiftDisassembly> disassembly;
    if (Options::dumpDisassembly() || Options::dumpRegExpDisassembly()) [[unlikely]]
        disassembly.emplace(flags, patternString);

    YarrJITCompileResult result { };
    Vector<YarrJITSwiftAssemblerState::PatchRecord> patches;
    Vector<UniqueRef<BoyerMooreBitmap::Map>> bmMaps;
    {
        YarrJITSwiftAssemblerState state(masm, vm, &codeBlock, &codeBlock);
        state.m_disassembly = disassembly ? &*disassembly : nullptr;
        auto kept = keptPattern ? *keptPattern : JSCSwift::YarrKeptPattern::init();
        bool is8Bit = patternString.is8Bit();
        // The stack limit is the VM's, which VM::isSafeToRecurse uses.
        result = JSCSwift::yarrJITCompile(state, is8Bit, is8Bit ? bytesOfLatin1Characters(patternString.span8()) : YarrSubject8 { }, is8Bit ? YarrSubject16 { } : patternString.span16(),
            flags.toRaw(), static_cast<uint8_t>(mode), charSize == CharSize::Char16, Options::useRegExpBufferBoundaries(), Options::maximumRegExpJITCodeSize(), vm ? std::bit_cast<uintptr_t>(vm->stackLimit()) : yarrStackLimit(), !!sampleString, std::span { sampleWindow }.first(sampleWindowLength), !!disassembly, Options::needDisassemblySupport(), Options::traceRegExpJITExecution(), Options::verboseRegExpCompilation(), kept);
        patches = WTF::move(state.m_patches);
        bmMaps = state.takeBoyerMooreMaps();
    }

    // A parse error (the stack ran out) is the caller's; no code and no failure reason.
    auto errorCode = errorCodeFromSwift(result.errorCode);
    if (hasError(errorCode)) {
        RELEASE_ASSERT(patches.isEmpty() && bmMaps.isEmpty());
        return errorCode;
    }

    if (auto reason = compileFailureReason(result))
        codeBlock.setFallBackWithFailureReason(*reason);
    else {
        if (!patches.isEmpty()) {
            masm.addLinkTask([patches = WTF::move(patches)](LinkBuffer& linkBuffer) {
                linkSwiftPatches(linkBuffer, patches);
            });
        }

        if (disassembly && disassembly->disassembler()) {
            // Disassemble after all link tasks are complete.
            masm.addLinkTask([&](LinkBuffer& linkBuffer) {
                disassembly->disassembler()->dump(linkBuffer);
            });
        }

        LinkBuffer linkBuffer(masm, &codeBlock, LinkBuffer::Profile::YarrJIT, JITCompilationCanFail);
        if (linkBuffer.didFailToAllocate())
            codeBlock.setFallBackWithFailureReason(JITFailureReason::ExecutableMemoryAllocationFailure);
        else if (mode == ExecutionMode::MatchOnly) {
            if (charSize == CharSize::Char8) {
                codeBlock.set8BitCodeMatchOnly(FINALIZE_REGEXP_CODE(linkBuffer, YarrMatchOnly8BitPtrTag, nullptr, "Match-only 8-bit regular expression"), WTF::move(bmMaps));
                codeBlock.set8BitInlineStats(result.codeSize, result.callFrameSizeInBytes, result.canInline, result.usesT2);
            } else {
                codeBlock.set16BitCodeMatchOnly(FINALIZE_REGEXP_CODE(linkBuffer, YarrMatchOnly16BitPtrTag, nullptr, "Match-only 16-bit regular expression"), WTF::move(bmMaps));
                codeBlock.set16BitInlineStats(result.codeSize, result.callFrameSizeInBytes, result.canInline, result.usesT2);
            }
        } else {
            if (charSize == CharSize::Char8)
                codeBlock.set8BitCode(FINALIZE_REGEXP_CODE(linkBuffer, Yarr8BitPtrTag, nullptr, "8-bit regular expression"), WTF::move(bmMaps));
            else
                codeBlock.set16BitCode(FINALIZE_REGEXP_CODE(linkBuffer, Yarr16BitPtrTag, nullptr, "16-bit regular expression"), WTF::move(bmMaps));
        }
    }
    // A failed compile's maps: no code holds their addresses.
    bmMaps.clear();

    if (auto failureReason = codeBlock.failureReason()) {
        if (Options::dumpCompiledRegExpPatterns()) [[unlikely]] {
            dumpPatternString(patternString, flags);
            dataLog(" : ");
            dumpCompileFailure(*failureReason);
        }
    }
    return ErrorCode::NoError;
}

// The DFG's and FTL's inlined RegExp test.
void jitCompileInlinedTest(StringView patternString, OptionSet<Yarr::Flags> flags, CharSize charSize, VM* vm, YarrBoyerMooreData& boyerMooreData, CCallHelpers& jit, YarrJITRegisters& jitRegisters, unsigned reservedFrameSizeInBytes)
{
    jitRegisters.validate();
    // The pattern dump, before the compile's own lines.
    dumpCompiledPattern(patternString, flags, ExecutionMode::InlineTest);

    auto registerByte = [](GPRReg reg) {
        return static_cast<uint8_t>(reg);
    };
    YarrJITInlinedTestRegisters registers {
        .input = registerByte(jitRegisters.input),
        .index = registerByte(jitRegisters.index),
        .length = registerByte(jitRegisters.length),
        .output = registerByte(jitRegisters.output),
        .matchingContext = registerByte(jitRegisters.matchingContext),
        .freelistRegister = registerByte(jitRegisters.freelistRegister),
        .returnRegister = registerByte(jitRegisters.returnRegister),
        .returnRegister2 = registerByte(jitRegisters.returnRegister2),
        .regT0 = registerByte(jitRegisters.regT0),
        .regT1 = registerByte(jitRegisters.regT1),
        .regT2 = registerByte(jitRegisters.regT2),
        .regT3 = registerByte(jitRegisters.regT3),
        .remainingMatchCount = registerByte(jitRegisters.remainingMatchCount),
        .regUnicodeInputAndTrail = registerByte(jitRegisters.regUnicodeInputAndTrail),
        .unicodeAndSubpatternIdTemp = registerByte(jitRegisters.unicodeAndSubpatternIdTemp),
        .endOfStringAddress = registerByte(jitRegisters.endOfStringAddress),
        .firstCharacterAdditionalReadSize = registerByte(jitRegisters.firstCharacterAdditionalReadSize),
    };

    YarrJITCompileResult result { };
    Vector<YarrJITSwiftAssemblerState::PatchRecord> patches;
    Vector<UniqueRef<BoyerMooreBitmap::Map>> bmMaps;
    // The generator (yarrJITCompileInline) emits into the caller's CCallHelpers through this state, which dies before
    // the caller emits again.
    {
        YarrJITSwiftAssemblerState state(YarrJITSwiftAssemblerState::BorrowedForInlinedTest { }, jit, vm, boyerMooreData);
        bool is8Bit = patternString.is8Bit();
        result = JSCSwift::yarrJITCompileInline(state, is8Bit, is8Bit ? bytesOfLatin1Characters(patternString.span8()) : YarrSubject8 { }, is8Bit ? YarrSubject16 { } : patternString.span16(),
            flags.toRaw(), charSize == CharSize::Char16, Options::useRegExpBufferBoundaries(), Options::maximumRegExpJITCodeSize(), yarrStackLimit(), registers,
            reservedFrameSizeInBytes, Options::needDisassemblySupport(), Options::traceRegExpJITExecution(), Options::verboseRegExpCompilation());
        patches = WTF::move(state.m_patches);
        bmMaps = state.takeBoyerMooreMaps();
    }
    // The generator emitted the JITCodeFailure result for every other failure reason. For PatternNotCompiled it emitted
    // nothing, so it is emitted here, which sends the caller to its slow path.
    // This path cannot clobber jitRegisters.regT1 as it is needed for the slow path we'll end up in.
    if (compileFailureReason(result) == JITFailureReason::PatternNotCompiled) {
        jit.move(MacroAssembler::TrustedImmPtr((void*)static_cast<size_t>(JSRegExpResult::JITCodeFailure)), jitRegisters.returnRegister);
        RELEASE_ASSERT(patches.isEmpty() && bmMaps.isEmpty());
        return;
    }

    if (!patches.isEmpty()) {
        jit.addLinkTask([patches = WTF::move(patches)](LinkBuffer& linkBuffer) {
            linkSwiftPatches(linkBuffer, patches);
        });
    }

    boyerMooreData.saveMaps(WTF::move(bmMaps));
}

CodeLocationLabel<NoPtrTag> yarrTryReadUnicodeCharSlowThunk(VM& vm)
{
    return CodeLocationLabel { vm.getCTIStub(tryReadUnicodeCharSlowThunkGenerator).template retaggedCode<NoPtrTag>() };
}

CodeLocationLabel<NoPtrTag> yarrAreCanonicallyEquivalentThunk(VM& vm)
{
    return CodeLocationLabel { vm.getCTIStub(areCanonicallyEquivalentThunkGenerator).retaggedCode<NoPtrTag>() };
}

void YarrCodeBlock::dumpSimpleName(PrintStream& out) const
{
    if (m_regExp)
        RegExp::dumpToStream(m_regExp, out);
    else
        out.print("unspecified");
}

}}

#endif

WTF_ALLOW_UNSAFE_BUFFER_USAGE_END
