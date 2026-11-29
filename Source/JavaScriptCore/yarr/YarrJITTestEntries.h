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

// The entries TestWebKitAPI's YarrJITDeathTest and YarrKeptPattern tests call (YarrJITTestEntries.cpp): test-only,
// called by no production code.

#pragma once

#if ENABLE(YARR_JIT)

#include "Yarr.h"
#include "YarrFlags.h"
#include "YarrJITTrapStepCase.h"
#include <array>
#include <cstddef>
#include <cstdint>
#include <wtf/OptionSet.h>
#include <wtf/text/StringView.h>

namespace JSC {
class VM;
}

namespace JSC::Yarr {

#if CPU(ARM64)
static constexpr uint32_t yarrJITTableTrapCaseCountForTesting = 23;
// The frame steps (YarrJITTrapStepCase.h) yarrJITFrameTrapForTesting runs.
static constexpr std::array yarrJITFrameTrapCasesForTesting {
    YarrJITTrapStepCase::ThunkCallWithoutPrologue,
    YarrJITTrapStepCase::ThunkCallEquivalentWithoutPrologue,
    YarrJITTrapStepCase::EpilogueWithoutPrologue,
    YarrJITTrapStepCase::SecondPrologue,
    YarrJITTrapStepCase::PrologueAfterFirstInstruction,
    YarrJITTrapStepCase::FramelessReturnAfterPrologue,
    YarrJITTrapStepCase::LabelAtPrologueAddress,
};
// The spare buffer steps yarrJITSpareTrapForTesting runs: the first set traps when !valid, the second returns.
static constexpr std::array yarrJITSpareTrapCasesForTesting {
    YarrJITTrapStepCase::SpareOpHandlesJumpTaken,
    YarrJITTrapStepCase::SpareOpHandlesLabelRead,
    YarrJITTrapStepCase::SpareNestedContext,
    YarrJITTrapStepCase::SpareInlineOpHandlesJumpDropped,
    YarrJITTrapStepCase::SpareZeroLengthMatchDropped,
    YarrJITTrapStepCase::SpareAbortExecutionDropped,
    YarrJITTrapStepCase::SpareHitMatchLimitDropped,
    YarrJITTrapStepCase::SpareInlinedMatchedDropped,
    YarrJITTrapStepCase::SpareStringListMismatchDropped,
};
static constexpr std::array yarrJITSpareReturningCasesForTesting {
    YarrJITTrapStepCase::SpareCompileWhileLocked,
    YarrJITTrapStepCase::SpareSetOverCap,
    YarrJITTrapStepCase::SpareManyContexts,
    YarrJITTrapStepCase::SpareCompileExit,
    YarrJITTrapStepCase::SpareClassConstructorCount,
    YarrJITTrapStepCase::SpareClassConstructorBytes,
};
static constexpr uint32_t yarrJITCageAndDisassemblyTrapCaseCountForTesting = 16;
static constexpr uint32_t yarrJITCageAndDisassemblyTrapFirstCageCaseForTesting = 13;

JS_EXPORT_PRIVATE void yarrJITTableTrapForTesting(uint32_t testCase, bool valid);
JS_EXPORT_PRIVATE void yarrJITFrameTrapForTesting(VM*, YarrJITTrapStepCase, bool valid);
JS_EXPORT_PRIVATE void yarrJITSpareTrapForTesting(VM*, YarrJITTrapStepCase, bool valid);
JS_EXPORT_PRIVATE void yarrJITCageAndDisassemblyTrapForTesting(VM*, uint32_t testCase, bool valid);
#endif // CPU(ARM64)

JS_EXPORT_PRIVATE void yarrConstructorScratchStepsForTesting();
JS_EXPORT_PRIVATE intptr_t yarrKeptPatternBytesForTesting();
JS_EXPORT_PRIVATE uint32_t yarrKeptPatternMatchesFreshForTesting(StringView pattern, OptionSet<Flags>, ExecutionMode, bool creationAllowsRegExpBufferBoundaries);

} // namespace JSC::Yarr

#endif // ENABLE(YARR_JIT)
