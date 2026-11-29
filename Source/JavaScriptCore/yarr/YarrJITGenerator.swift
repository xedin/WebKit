//
// Copyright (C) 2009-2026 Apple Inc. All rights reserved.
// Copyright (C) 2019-2026 the V8 project authors. All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions
// are met:
// 1. Redistributions of source code must retain the above copyright
//    notice, this list of conditions and the following disclaimer.
// 2. Redistributions in binary form must reproduce the above copyright
//    notice, this list of conditions and the following disclaimer in the
//    documentation and/or other materials provided with the distribution.
//
// THIS SOFTWARE IS PROVIDED BY APPLE INC. ``AS IS'' AND ANY
// EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT LIMITED TO, THE
// IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR A PARTICULAR
// PURPOSE ARE DISCLAIMED.  IN NO EVENT SHALL APPLE INC. OR
// CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL, SPECIAL,
// EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT LIMITED TO,
// PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE, DATA, OR
// PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY THEORY
// OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.
//

internal import CxxStdlib
internal import JSCSwiftBoundary
import Synchronization

// This file holds the generator's state, the op list's construction for the body, the body alternatives' generate and
// backtrack, and the entry and exit. The other ops are in the YarrJITGenerator+*.swift extensions: assertions,
// back references, the Boyer-Moore start search, lookarounds, parentheses, SIMD prefilters and the character terms.

/// The ops of the generator's op list, in emission order.
enum YarrOpCode: UInt8 {
    case term
    case bodyAlternativeBegin
    case bodyAlternativeNext
    case bodyAlternativeEnd
    case nestedAlternativeBegin
    case nestedAlternativeNext
    case nestedAlternativeEnd
    case simpleNestedAlternativeBegin
    case simpleNestedAlternativeNext
    case simpleNestedAlternativeEnd
    case stringListAlternativeBegin
    case stringListAlternativeNext
    case stringListAlternativeEnd
    case parenthesesSubpatternOnceBegin
    case parenthesesSubpatternOnceEnd
    case parenthesesSubpatternTerminalBegin
    case parenthesesSubpatternTerminalEnd
    case parenthesesSubpatternFixedCountBegin
    case parenthesesSubpatternFixedCountEnd
    case parenthesesSubpatternBegin
    case parenthesesSubpatternEnd
    case parentheticalAssertionBegin
    case parentheticalAssertionEnd
    case matchFailed
}

extension YarrOpCode {
    // The op's name in the disassembly dump (the YarrJITInfo dumpFor of YarrJITSwiftDisassembly.h).
    var disassemblyName: String {
        switch self {
        case .term: "Term"
        case .bodyAlternativeBegin: "BodyAlternativeBegin"
        case .bodyAlternativeNext: "BodyAlternativeNext"
        case .bodyAlternativeEnd: "BodyAlternativeEnd"
        case .nestedAlternativeBegin: "NestedAlternativeBegin"
        case .nestedAlternativeNext: "NestedAlternativeNext"
        case .nestedAlternativeEnd: "NestedAlternativeEnd"
        case .simpleNestedAlternativeBegin: "SimpleNestedAlternativeBegin"
        case .simpleNestedAlternativeNext: "SimpleNestedAlternativeNext"
        case .simpleNestedAlternativeEnd: "SimpleNestedAlternativeEnd"
        case .stringListAlternativeBegin: "StringListAlternativeBegin"
        case .stringListAlternativeNext: "StringListAlternativeNext"
        case .stringListAlternativeEnd: "StringListAlternativeEnd"
        case .parenthesesSubpatternOnceBegin: "ParenthesesSubpatternOnceBegin"
        case .parenthesesSubpatternOnceEnd: "ParenthesesSubpatternOnceEnd"
        case .parenthesesSubpatternTerminalBegin: "ParenthesesSubpatternTerminalBegin"
        case .parenthesesSubpatternTerminalEnd: "ParenthesesSubpatternTerminalEnd"
        case .parenthesesSubpatternFixedCountBegin: "ParenthesesSubpatternFixedCountBegin"
        case .parenthesesSubpatternFixedCountEnd: "ParenthesesSubpatternFixedCountEnd"
        case .parenthesesSubpatternBegin: "ParenthesesSubpatternBegin"
        case .parenthesesSubpatternEnd: "ParenthesesSubpatternEnd"
        case .parentheticalAssertionBegin: "ParentheticalAssertionBegin"
        case .parentheticalAssertionEnd: "ParentheticalAssertionEnd"
        case .matchFailed: "MatchFailed"
        }
    }
}

/// An op of the list.
///
/// Its jumps and labels are the context's (YarrJITOpHandles).
///
/// Indices are stored as Int32 to keep the op list small; -1 is a missing term or alternative and Int32.max a missing
/// link, read back as nil and noLink. A model or op list too large for Int32 traps at the write.
struct YarrOp {
    var op: YarrOpCode
    var direction = YarrMatchDirection.forward
    fileprivate var hasReentry = false
    var isDeadCode = false
    var checkedOffset: UInt32 = 0
    var checkAdjust: UInt32 = 0
    private var termDisjunction: Int32 = -1
    private var termAlternative: Int32 = 0
    private var termIndex: Int32 = 0
    private var alternativeDisjunction: Int32 = -1
    private var alternativeIndex: Int32 = 0
    private var storedIndex: Int32 = 0
    private var storedPreviousOp = Int32.max
    private var storedNextOp = Int32.max
    private var storedEndOp = Int32.max

    // A missing link, as previousOp, nextOp or endOp read it back.
    static let noLink = Int.max

    init(_ op: YarrOpCode) {
        self.op = op
    }

    private static func link(_ stored: Int32) -> Int {
        stored == .max ? noLink : Int(stored)
    }

    private static func link(_ value: Int) -> Int32 {
        value == noLink ? .max : Int32(value)
    }

    // The term (its alternative and index in it) for a `.term` op.
    var term: (alternative: PatternAlternativeIndex, index: Int)? {
        get {
            guard termDisjunction >= 0 else {
                return nil
            }
            let alternative = PatternAlternativeIndex(disjunction: Int(termDisjunction), alternative: Int(termAlternative))
            return (alternative, Int(termIndex))
        }
        set {
            guard let newValue else {
                termDisjunction = -1
                return
            }
            termDisjunction = Int32(newValue.alternative.disjunction)
            termAlternative = Int32(newValue.alternative.alternative)
            termIndex = Int32(newValue.index)
        }
    }

    var alternative: PatternAlternativeIndex? {
        get {
            guard alternativeDisjunction >= 0 else {
                return nil
            }
            return PatternAlternativeIndex(disjunction: Int(alternativeDisjunction), alternative: Int(alternativeIndex))
        }
        set {
            guard let newValue else {
                alternativeDisjunction = -1
                return
            }
            alternativeDisjunction = Int32(newValue.disjunction)
            alternativeIndex = Int32(newValue.alternative)
        }
    }

    // The alternative of a body, nested or string list alternative op, which always has one.
    var requiredAlternative: PatternAlternativeIndex {
        guard let alternative else {
            preconditionFailure("an alternative op without its alternative")
        }
        return alternative
    }

    var index: Int {
        get { Int(storedIndex) }
        set { storedIndex = Int32(newValue) }
    }

    var previousOp: Int {
        get { Self.link(storedPreviousOp) }
        set { storedPreviousOp = Self.link(newValue) }
    }

    var nextOp: Int {
        get { Self.link(storedNextOp) }
        set { storedNextOp = Self.link(newValue) }
    }

    // A nested alternative's begin or next op: its group's end op.
    var endOp: Int {
        get { Self.link(storedEndOp) }
        set { storedEndOp = Self.link(newValue) }
    }
}

/// An open level of opCompileAlternative's walk: an alternative whose terms are being compiled, or the parentheses or
/// parenthetical assertion of one of its terms, whose alternatives are.
struct YarrOpCompileFrame {
    enum Kind {
        case alternative
        case parentheses
        case parentheticalAssertion
    }

    let kind: Kind
    // An alternative: its own checked offset and index. A group: those of the alternative holding its term.
    let checkedOffset: UInt32
    let alternativeIndex: PatternAlternativeIndex
    // An alternative: the next of its terms (in optimizedTermOrder's order) to compile. A group: its next alternative.
    var next = 0
    // An alternative: its terms in that order, as opCompileTermOrder[orderStart..<orderStart + orderCount], or in the
    // pattern's order when orderStart is nil.
    fileprivate var orderStart: Int?
    fileprivate var orderCount = 0
    // A group: its term, its disjunction, its begin op and the op before the alternative being compiled.
    var termIndex = 0
    var disjunction = 0
    var parenBegin = 0
    var lastOpIndex = 0
    // Parentheses: the op codes parenthesesSubpatternOpCodes chose.
    var alternativeNext = YarrOpCode.simpleNestedAlternativeNext
    var alternativeEnd = YarrOpCode.simpleNestedAlternativeEnd
    var parenthesesEnd = YarrOpCode.parenthesesSubpatternOnceEnd
    // A parenthetical assertion: the checked offset its alternatives start from, and the direction it restores.
    var nestedCheckedOffset: UInt32 = 0
    var previousDirection = YarrMatchDirection.forward

    init(alternative: PatternAlternativeIndex, checkedOffset: UInt32, order: (start: Int?, count: Int)) {
        kind = .alternative
        self.checkedOffset = checkedOffset
        alternativeIndex = alternative
        orderStart = order.start
        orderCount = order.count
    }

    init(
        group kind: Kind,
        checkedOffset: UInt32,
        alternativeIndex: PatternAlternativeIndex,
        termIndex: Int,
        disjunction: Int,
        parenBegin: Int
    ) {
        self.kind = kind
        self.checkedOffset = checkedOffset
        self.alternativeIndex = alternativeIndex
        self.termIndex = termIndex
        self.disjunction = disjunction
        self.parenBegin = parenBegin
    }
}

/// The JIT's registers, as the assembler's register numbers.
///
/// YarrJITRegisters.h's YarrJITDefaultRegisters, GPRInfo::argumentGPR4, the frame and stack pointers, and the
/// arguments of areCanonicallyEquivalentThunkGenerator() (YarrJIT.cpp). Its members are generated with the
/// static_asserts that pin them (generateYarrJITAssemblerFacade.py's REGISTER_ROLES).
enum YarrJITGeneratorRegisters {}

/// Constants copied from C++ headers that stay compiled (named at each), pinned by static_asserts in
/// YarrJITSwiftAssembler.cpp.
enum YarrJITGeneratorConstants {
    // JSRegExpResult::JITCodeFailure (Yarr.h)
    fileprivate static let jitCodeFailure = -2
    // MatchingContextHolder::offsetOfStackLimit() (YarrMatchingContextHolder.h)
    static let matchingContextHolderOffsetOfStackLimit: Int32 = 8
    // MatchingContextHolder::offsetOfFreeList() (YarrMatchingContextHolder.h)
    static let matchingContextHolderOffsetOfFreeList: Int32 = 16
    // JSRegExpResult::ErrorNoMatch (Yarr.h)
    fileprivate static let errorNoMatch = -1
    // Yarr::matchLimit (Yarr.h)
    static let matchLimit: UInt32 = 100_000_000
    // stackAlignmentBytes() (StackAlignment.h)
    static let stackAlignmentBytes: UInt32 = 16
}

// JITFailureReason (YarrJIT.h): the reasons the op list sets before any code is emitted, and the code size limit's.
// Pinned in YarrJITSwiftAssembler.cpp.
enum YarrJITFailureReason: UInt8 {
    case lookbehind = 0
    case parenthesisNestedTooDeep = 1
    case executableMemoryAllocationFailure = 2
    case offsetTooLarge = 3
    case generatedCodeSizeTooLarge = 4
}

#if arch(x86_64)
extension YarrJITGPR {
    // The register's bit in calleeSaveRegisterMask.
    fileprivate var calleeSaveBit: UInt32 { 1 << UInt32(rawValue) }
}
#endif

/// The registers of one compile: YarrJITRegisters.h's runtime members, in its order.
///
/// jitCompile's are the defaults (YarrJITDefaultRegisters); the DFG's or FTL's inlined test passes the ones it
/// allocated, checked once (init(_:)). A member they may leave unassigned (InvalidGPRReg) is stored as nil, and
/// reading it then traps.
struct YarrJITGeneratorRegisterAssignment {
    // Argument registers
    let input: YarrJITGPR
    let index: YarrJITGPR
    let length: YarrJITGPR
    let output: YarrJITGPR

    var matchingContext: YarrJITGPR { Self.assigned(assignedMatchingContext) }
    var freelistRegister: YarrJITGPR { Self.assigned(assignedFreelistRegister) }

    let returnRegister: YarrJITGPR
    let returnRegister2: YarrJITGPR

    // Scratch registers
    let regT0: YarrJITGPR
    let regT1: YarrJITGPR
    var regT2: YarrJITGPR { Self.assigned(assignedRegT2) }
    fileprivate var isRegT2Assigned: Bool { assignedRegT2 != nil }
    var regT3: YarrJITGPR { Self.assigned(assignedRegT3) }

    // Unicode character processing
    var remainingMatchCount: YarrJITGPR { Self.assigned(assignedRemainingMatchCount) }
    var regUnicodeInputAndTrail: YarrJITGPR { Self.assigned(assignedRegUnicodeInputAndTrail) }
    var unicodeAndSubpatternIdTemp: YarrJITGPR { Self.assigned(assignedUnicodeAndSubpatternIdTemp) }
    var endOfStringAddress: YarrJITGPR { Self.assigned(assignedEndOfStringAddress) }
    var firstCharacterAdditionalReadSize: YarrJITGPR { Self.assigned(assignedFirstCharacterAdditionalReadSize) }

    private let assignedMatchingContext: YarrJITGPR?
    private let assignedFreelistRegister: YarrJITGPR?
    private let assignedRegT2: YarrJITGPR?
    private let assignedRegT3: YarrJITGPR?
    private let assignedRemainingMatchCount: YarrJITGPR?
    private let assignedRegUnicodeInputAndTrail: YarrJITGPR?
    private let assignedUnicodeAndSubpatternIdTemp: YarrJITGPR?
    private let assignedEndOfStringAddress: YarrJITGPR?
    private let assignedFirstCharacterAdditionalReadSize: YarrJITGPR?

    // `@inline(__always)`, which the optimizer inlines and -Onone does not (rdar://164677765): it is read at every
    // register use of compile's chain down to matchBackreference, whose Debug frames are kept under the 64 KB reserved
    // zone of the compile's stack check, as YarrJITContext.swift says.
    @inline(__always)
    private static func assigned(_ register: YarrJITGPR?) -> YarrJITGPR {
        guard let register else {
            preconditionFailure("YarrJITRegisters member read but not assigned")
        }
        return register
    }

    /// YarrJITDefaultRegisters (YarrJITRegisters.h).
    fileprivate static var defaults: Self {
        typealias Fixed = YarrJITGeneratorRegisters
        #if arch(arm64)
        let freelistRegister: YarrJITGPR? = Fixed.freelistRegister
        let firstCharacterAdditionalReadSize: YarrJITGPR? = Fixed.firstCharacterAdditionalReadSize
        #else
        let freelistRegister: YarrJITGPR? = nil
        let firstCharacterAdditionalReadSize: YarrJITGPR? = nil
        #endif
        return Self(
            input: Fixed.input,
            index: Fixed.index,
            length: Fixed.length,
            output: Fixed.output,
            matchingContext: Fixed.matchingContext,
            freelistRegister: freelistRegister,
            returnRegister: Fixed.returnRegister,
            returnRegister2: Fixed.returnRegister2,
            regT0: Fixed.regT0,
            regT1: Fixed.regT1,
            regT2: Fixed.regT2,
            regT3: Fixed.regT3,
            remainingMatchCount: Fixed.remainingMatchCount,
            regUnicodeInputAndTrail: Fixed.regUnicodeInputAndTrail,
            unicodeAndSubpatternIdTemp: Fixed.unicodeAndSubpatternIdTemp,
            endOfStringAddress: Fixed.endOfStringAddress,
            firstCharacterAdditionalReadSize: firstCharacterAdditionalReadSize
        )
    }

    private init(
        input: YarrJITGPR,
        index: YarrJITGPR,
        length: YarrJITGPR,
        output: YarrJITGPR,
        matchingContext: YarrJITGPR?,
        freelistRegister: YarrJITGPR?,
        returnRegister: YarrJITGPR,
        returnRegister2: YarrJITGPR,
        regT0: YarrJITGPR,
        regT1: YarrJITGPR,
        regT2: YarrJITGPR?,
        regT3: YarrJITGPR?,
        remainingMatchCount: YarrJITGPR?,
        regUnicodeInputAndTrail: YarrJITGPR?,
        unicodeAndSubpatternIdTemp: YarrJITGPR?,
        endOfStringAddress: YarrJITGPR?,
        firstCharacterAdditionalReadSize: YarrJITGPR?
    ) {
        self.input = input
        self.index = index
        self.length = length
        self.output = output
        assignedMatchingContext = matchingContext
        assignedFreelistRegister = freelistRegister
        self.returnRegister = returnRegister
        self.returnRegister2 = returnRegister2
        self.regT0 = regT0
        self.regT1 = regT1
        assignedRegT2 = regT2
        assignedRegT3 = regT3
        assignedRemainingMatchCount = remainingMatchCount
        assignedRegUnicodeInputAndTrail = regUnicodeInputAndTrail
        assignedUnicodeAndSubpatternIdTemp = unicodeAndSubpatternIdTemp
        assignedEndOfStringAddress = endOfStringAddress
        assignedFirstCharacterAdditionalReadSize = firstCharacterAdditionalReadSize
    }
}

extension YarrJITGeneratorRegisterAssignment {
    /// The DFG's or FTL's YarrJITRegisters, as jitCompileInlinedTest passes them.
    ///
    /// Each member is checked here, once per inline compile: a register or, where YarrJITRegisters allows it,
    /// unassigned (InvalidGPRReg, 0xff).
    init(_ registers: JSC.Yarr.YarrJITInlinedTestRegisters) {
        func required(_ register: UInt8) -> YarrJITGPR {
            guard let register = YarrJITGPR(checkingAllocated: register) else {
                preconditionFailure("YarrJITRegisters member not assigned")
            }
            return register
        }
        self.init(
            input: required(registers.input),
            index: required(registers.index),
            length: required(registers.length),
            output: required(registers.output),
            matchingContext: YarrJITGPR(checkingAllocated: registers.matchingContext),
            freelistRegister: YarrJITGPR(checkingAllocated: registers.freelistRegister),
            returnRegister: required(registers.returnRegister),
            returnRegister2: required(registers.returnRegister2),
            regT0: required(registers.regT0),
            regT1: required(registers.regT1),
            regT2: YarrJITGPR(checkingAllocated: registers.regT2),
            regT3: YarrJITGPR(checkingAllocated: registers.regT3),
            remainingMatchCount: YarrJITGPR(checkingAllocated: registers.remainingMatchCount),
            regUnicodeInputAndTrail: YarrJITGPR(checkingAllocated: registers.regUnicodeInputAndTrail),
            unicodeAndSubpatternIdTemp: YarrJITGPR(checkingAllocated: registers.unicodeAndSubpatternIdTemp),
            endOfStringAddress: YarrJITGPR(checkingAllocated: registers.endOfStringAddress),
            firstCharacterAdditionalReadSize: YarrJITGPR(checkingAllocated: registers.firstCharacterAdditionalReadSize)
        )
    }
}

/// What a compile reports to its C++ entry.
struct YarrJITGeneratorResult {
    var emittedCode = false
    var canInline = false
    var usesT2 = false
    var codeSize: UInt32 = 0
    var failureReason: YarrJITFailureReason?
    var callFrameSizeInBytes: UInt32 = 0
    var errorCode = YarrErrorCode.noError

    var compileResult: JSC.Yarr.YarrJITCompileResult {
        JSC.Yarr.YarrJITCompileResult(
            codeSize: codeSize,
            callFrameSizeInBytes: callFrameSizeInBytes,
            emittedCode: emittedCode,
            canInline: canInline,
            usesT2: usesT2,
            hasFailureReason: failureReason != nil,
            failureReason: failureReason?.rawValue ?? 0,
            errorCode: errorCode
        )
    }
}

/// The generator's state and its op list.
// The emitting helpers are `mutating` even where they only read the generator: a nonmutating call from a mutating
// one passes the generator by value, a copy of the whole generator at each call that is not inlined.
struct YarrJITGenerator: ~Copyable {
    typealias Regs = YarrJITGeneratorRegisters
    typealias Cond = YarrJITRelationalCondition

    // The model is the generator's own: the EOL string list's reorder (opCompileParenthesesSubpattern) changes it in
    // place.
    var pattern: YarrPatternModel
    let executionMode: ExecutionMode
    let regs: YarrJITGeneratorRegisterAssignment
    let decodeSurrogatePairs: Bool
    let charSize16: Bool
    let decode16BitForBackreferencesWithCalls: Bool
    let callFrameSizeInBytes: UInt32
    let needsInternalSubpatternOutput: Bool
    let internalSubpatternOutputOffsetInFrame: UInt32
    let maximumCodeSize: UInt32
    // The lowest stack address at which the op list may still recurse: the VM's stack limit.
    let stackLimit: UInt
    // Set by the op list, which then emits nothing, or by hasExceededCodeSizeLimit, which stops the emission.
    var failureReason: YarrJITFailureReason?
    // The op list, by index; reserved before opCompileBody fills it.
    var ops = UniqueArray<YarrOp>()
    // opCompileAlternative's open levels and generatePatternCharacterOnce's term positions: each borrowed by its
    // function and given back empty, so one compile allocates them once.
    private var opCompileFrames = UniqueArray<YarrOpCompileFrame>()
    // The open alternative frames' term orders, a stack in the frames' order: a frame's order is pushed with it and
    // dropped when it is popped.
    var opCompileTermOrder = UniqueArray<Int32>()
    var patternCharacterOnceSlots = UniqueArray<PatternCharacterOnceSlot>()

    // A position in generatePatternCharacterOnce's list of terms: the term op there, or a hole, and what it matches.
    struct PatternCharacterOnceSlot {
        static let hole = Int.max

        var opIndex = hole
        var isPatternCharacter = false
        var character: UInt32 = 0
        var ignoreCase = false
    }
    var direction = YarrMatchDirection.forward
    var containsNestedSubpatterns = false
    var usesT2 = false
    // Options::dumpDisassembly() || Options::dumpRegExpDisassembly(), read by the entry. YarrJITSwiftDisassembly marks
    // its points.
    var disassemble = false
    // Options::needDisassemblySupport(), read by the entry: the JIT_COMMENT texts (jitComment), which a RegExp's
    // disassembly and a DFG or FTL dump of the inlined test print.
    var needDisassemblySupport = false
    // Options::traceRegExpJITExecution(), read by the entry: the trace probes at reentry labels and backtrack links.
    var traceExecution = false
    // Options::verboseRegExpCompilation(), read by the entry, and the lines the compile logs under it, which are
    // printed before a VM thunk call and when the compile ends: opCompileBody logs before the assembler is bound.
    var verboseCompilation = false
    var verboseCompilationLog = ""
    // The disassembly dump's header.
    private var disassemblyVariant: String {
        if executionMode == .matchOnly {
            return charSize16 ? "Match-only 16-bit regular expression" : "Match-only 8-bit regular expression"
        }
        return charSize16 ? "16-bit regular expression" : "8-bit regular expression"
    }
    private let useFirstNonBMPCharacterOptimization: Bool
    // The repeated alternatives' BodyAlternativeBegin and its shared lead, when opCompileBody sets one.
    private var bodyAlternativeSharedLead: (opIndex: Int, lead: UInt16)?
    // The repeated alternatives' BodyAlternativeBegin and its Boyer-Moore and masked alternative info, when
    // opCompileBody sets them.
    var bodyAlternativeBoyerMooreOpIndex: Int?
    var boyerMooreInfo = YarrBoyerMooreInfo()
    var boyerMooreCollectStacks = YarrBoyerMooreCollectStacks()
    var bodyAlternativeMaskedAlternativeInfo: (opIndex: Int, info: YarrMaskedAlternativeInfo)?
    // The subject the Boyer-Moore search's character choice is weighted by, empty when none is given.
    var sampleString = UniqueArray<UInt16>()
    var subjectSampler = YarrSubjectSampler()
    var usesSIMD = false

    init(
        _ pattern: consuming YarrPatternModel,
        executionMode: ExecutionMode,
        wide: Bool,
        maximumCodeSize: UInt32,
        stackLimit: UInt,
        regs: YarrJITGeneratorRegisterAssignment = .defaults
    ) {
        self.pattern = pattern
        self.executionMode = executionMode
        self.regs = regs
        self.maximumCodeSize = maximumCodeSize
        self.stackLimit = stackLimit
        charSize16 = wide
        decodeSurrogatePairs = wide && self.pattern.eitherUnicode
        decode16BitForBackreferencesWithCalls =
            wide && self.pattern.containsBackreferences && (self.pattern.ignoreCase || self.pattern.containsModifiers)
        let body = self.pattern[disjunction: YarrPatternModel.body]
        var callFrameSize = body.callFrameSize
        // For MatchOnly mode with backreferences, we need internal storage for subpattern results
        // since regs.output is not available for subpattern storage in MatchOnly mode.
        needsInternalSubpatternOutput = executionMode == .matchOnly && self.pattern.containsBackreferences
        // Store subpattern output after the regular frame data
        internalSubpatternOutputOffsetInFrame = needsInternalSubpatternOutput ? body.callFrameSize : 0
        if needsInternalSubpatternOutput {
            // Each subpattern needs 2 slots (start and end index), plus space for duplicate named groups
            // The addition traps on 2^32 slots or more, which alignCallFrameSizeInBytes's multiplication traps on too.
            callFrameSize += (self.pattern.numSubpatterns + 1) * 2 + self.pattern.numDuplicateNamedCaptureGroups
        }
        callFrameSizeInBytes = Self.alignCallFrameSizeInBytes(callFrameSize)
        #if arch(arm64)
        // A zero minimum-size alternative (e.g. /aa|\B/u) can match in the middle of a surrogate pair, so it must not
        // be skipped.
        useFirstNonBMPCharacterOptimization =
            decodeSurrogatePairs && executionMode != .inlineTest && !self.pattern.multiline
            && !self.pattern.containsBOL && !self.pattern.containsLookbehinds && !self.pattern.containsModifiers && body.minimumSize != 0
        #else
        useFirstNonBMPCharacterOptimization = false
        #endif
        // The InlineTest constructor's.
        if executionMode == .inlineTest && self.pattern.containsBackreferences {
            usesT2 = true
        }
        let spare = YarrJITGeneratorSpareBuffers.take()
        ops = spare.ops
        opCompileFrames = spare.opCompileFrames
        opCompileTermOrder = spare.opCompileTermOrder
        patternCharacterOnceSlots = spare.patternCharacterOnceSlots
        boyerMooreInfo = YarrBoyerMooreInfo(spare.boyerMooreBitmaps)
        boyerMooreCollectStacks = YarrBoyerMooreCollectStacks(
            alternatives: spare.boyerMooreOpenAlternatives,
            parentheses: spare.boyerMooreOpenParentheses
        )
    }

    /// Ends the generator, keeping its op list's buffers and its model's columns for the next compile.
    ///
    /// Every exit of a generator calls it: yarrJITGenerate's, after the entry's body and when the pattern is not
    /// compiled.
    consuming func finish(givingModelTo holder: (pattern: YarrKeptPattern, allowRegExpBufferBoundaries: Bool)? = nil) {
        // A failed IncludeSubpatterns compile gives its model back to the RegExp's holder, for the byte compile
        // RegExp::compile falls back to: with optimizeAlternative's swaps and the string lists' sort in it, the
        // bytecode has the terms in the order the JIT compiled them.
        let holder = executionMode == .includeSubpatterns ? holder : nil
        if holder != nil {
            swapTermsOfReachedAlternatives()
        }
        YarrJITGeneratorSpareBuffers(
            ops: ops,
            opCompileFrames: opCompileFrames,
            opCompileTermOrder: opCompileTermOrder,
            patternCharacterOnceSlots: patternCharacterOnceSlots,
            boyerMooreBitmaps: boyerMooreInfo.takeCharacters(),
            boyerMooreOpenAlternatives: boyerMooreCollectStacks.alternatives,
            boyerMooreOpenParentheses: boyerMooreCollectStacks.parentheses
        )
        .give()
        if let holder {
            holder.pattern.keepFailedCompileModel(
                pattern,
                allowRegExpBufferBoundaries: holder.allowRegExpBufferBoundaries
            )
        } else {
            pattern.finish()
        }
    }

    // JIT_COMMENT(m_jit, text): records `text` at this point for the dump, under Options::needDisassemblySupport().
    // Inlined, so each caller keeps only the test; markDisassemblyComment builds the text out of line.
    @inline(always)
    func jitComment(_ context: inout YarrJITContext, _ text: @autoclosure () -> String) {
        if needDisassemblySupport {
            context.markDisassemblyComment(text)
        }
    }

    static func alignCallFrameSizeInBytes(_ originalCallFrameSize: UInt32) -> UInt32 {
        if originalCallFrameSize == 0 {
            return 0
        }
        let callFrameSize = originalCallFrameSize * 8
        // The addition traps only on 0x1fff_ffff slots, whose size rounded up to 16 bytes would wrap to zero.
        return (callFrameSize + 15) & ~15
    }

    var mayCall: Bool { decodeSurrogatePairs || decode16BitForBackreferencesWithCalls }

    var isSafeToRecurse: Bool { JSC.Yarr.yarrIsSafeToRecurse(stackLimit) }

    var shouldRecordSubpatterns: Bool { executionMode == .includeSubpatterns || needsInternalSubpatternOutput }

    // MARK: - Op list construction

    mutating func appendOp(_ op: consuming YarrOp) {
        op.index = ops.count
        op.direction = direction
        ops.append(op)
    }

    func alternative(_ index: PatternAlternativeIndex) -> PatternAlternative {
        pattern[alternative: index]
    }

    // opCompileAlternative
    // Walks the terms with the open levels on a heap stack, so the native stack does not grow with nesting;
    // opCompileBody checks ParenthesisNestedTooDeep once.
    mutating func opCompileAlternative(_ checkedOffset: UInt32, _ alternativeIndex: PatternAlternativeIndex) {
        var frames = UniqueArray<YarrOpCompileFrame>()
        swap(&frames, &opCompileFrames)
        defer {
            frames.removeAll()
            swap(&frames, &opCompileFrames)
        }
        frames.append(
            YarrOpCompileFrame(alternative: alternativeIndex, checkedOffset: checkedOffset, order: pushOptimizedTermOrder(alternativeIndex))
        )
        while let top = frames.indices.last {
            switch frames[top].kind {
            case .alternative:
                let next = frames[top].next
                guard next < frames[top].orderCount else {
                    if frames[top].orderStart != nil {
                        opCompileTermOrder.removeLast(frames[top].orderCount)
                    }
                    _ = frames.removeLast()
                    continue
                }
                let index = frames[top].orderStart.map { Int(opCompileTermOrder[$0 + next]) } ?? next
                frames[top].next = next + 1
                let checkedOffset = frames[top].checkedOffset
                let alternativeIndex = frames[top].alternativeIndex
                switch pattern[term: alternativeIndex, index].type {
                case .parenthesesSubpattern:
                    frames.append(opCompileParenthesesSubpatternBegin(checkedOffset, alternativeIndex, index))
                case .parentheticalAssertion:
                    frames.append(opCompileParentheticalAssertionBegin(checkedOffset, alternativeIndex, index))
                default:
                    opCompileTerm(checkedOffset, alternativeIndex, index)
                }
            case .parentheses, .parentheticalAssertion:
                if let nested = opCompileNestedAlternative(&frames[top]) {
                    frames.append(nested)
                } else {
                    _ = frames.removeLast()
                }
            }
        }
    }

    // The loop of opCompileParenthesesSubpattern and opCompileParentheticalAssertion over their alternatives, one step:
    // the next op after the alternative that has just been compiled, if any; then the next alternative's frame, or nil
    // after the group's end ops (or when its checked offset overflows).
    private mutating func opCompileNestedAlternative(_ group: inout YarrOpCompileFrame) -> YarrOpCompileFrame? {
        let isParentheses = group.kind == .parentheses
        let alternativeNextOpCode = isParentheses ? group.alternativeNext : .simpleNestedAlternativeNext
        if group.next > 0 {
            let compiled = PatternAlternativeIndex(disjunction: group.disjunction, alternative: group.next - 1)
            appendNestedNext(alternativeNextOpCode, group.lastOpIndex, compiled, group.alternativeIndex, group.termIndex)
        }
        if group.next == pattern.alternativeCount(of: group.disjunction) {
            if isParentheses {
                appendNestedEnd(
                    group.parenBegin,
                    group.alternativeNext,
                    group.alternativeEnd,
                    group.parenthesesEnd,
                    group.checkedOffset,
                    group.alternativeIndex,
                    group.termIndex
                )
            } else {
                appendParentheticalAssertionEnd(
                    group.parenBegin,
                    group.nestedCheckedOffset,
                    group.previousDirection,
                    group.checkedOffset,
                    group.alternativeIndex,
                    group.termIndex
                )
            }
            return nil
        }

        let lastOpIndex = ops.count - 1
        let nestedAlternativeIndex = PatternAlternativeIndex(disjunction: group.disjunction, alternative: group.next)
        let nestedCheckedOffset: UInt32
        if isParentheses {
            guard
                let offset = setNestedCheck(
                    group.checkedOffset,
                    lastOpIndex,
                    nestedAlternativeIndex,
                    group.alternativeIndex,
                    group.termIndex
                )
            else {
                failureReason = .offsetTooLarge
                return nil
            }
            nestedCheckedOffset = offset
        } else {
            nestedCheckedOffset = setParentheticalAssertionNestedCheck(group.nestedCheckedOffset, lastOpIndex, nestedAlternativeIndex)
        }
        group.lastOpIndex = lastOpIndex
        group.next += 1
        return YarrOpCompileFrame(
            alternative: nestedAlternativeIndex,
            checkedOffset: nestedCheckedOffset,
            order: pushOptimizedTermOrder(nestedAlternativeIndex)
        )
    }

    // opCompileAlternative's simple term.
    private mutating func opCompileTerm(_ checkedOffset: UInt32, _ alternativeIndex: PatternAlternativeIndex, _ index: Int) {
        var op = YarrOp(.term)
        op.term = (alternativeIndex, index)
        op.checkedOffset = checkedOffset
        appendOp(op)
    }

    // opCompileBody
    // This method compiles the body disjunction of the regular expression.
    // The body consists of two sets of alternatives - zero or more 'once
    // through' (BOL anchored) alternatives, followed by zero or more
    // repeated alternatives.
    mutating func opCompileBody() {
        guard isSafeToRecurse else {
            failureReason = .parenthesisNestedTooDeep
            return
        }
        // A capacity estimate from the pattern's term, alternative and disjunction counts; the array grows past it.
        ops.reserveCapacity(2 * pattern.termColumn.count + 3 * pattern.alternativeColumn.count + 3 * pattern.disjunctions.count + 2)

        let body = YarrPatternModel.body
        let alternativeCount = pattern.alternativeCount(of: body)
        var currentAlternativeIndex = 0

        // Emit the 'once through' alternatives.
        if alternativeCount != 0 && pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: 0)].onceThrough {
            var begin = YarrOp(.bodyAlternativeBegin)
            begin.previousOp = YarrOp.noLink
            appendOp(begin)

            repeat {
                let lastOpIndex = ops.count - 1
                let alternativeIndex = PatternAlternativeIndex(disjunction: body, alternative: currentAlternativeIndex)
                let minimumSize = pattern[alternative: alternativeIndex].minimumSize
                ops[lastOpIndex].checkedOffset = minimumSize
                opCompileAlternative(minimumSize, alternativeIndex)

                let thisOpIndex = ops.count
                appendOp(YarrOp(.bodyAlternativeNext))

                ops[lastOpIndex].alternative = alternativeIndex
                ops[lastOpIndex].nextOp = thisOpIndex
                ops[thisOpIndex].previousOp = lastOpIndex

                currentAlternativeIndex += 1
            } while currentAlternativeIndex < alternativeCount
                && pattern[alternative: PatternAlternativeIndex(disjunction: body, alternative: currentAlternativeIndex)].onceThrough

            let last = ops.count - 1
            assert(ops[last].op == .bodyAlternativeNext)
            ops[last].op = .bodyAlternativeEnd
            ops[last].alternative = nil
            ops[last].nextOp = YarrOp.noLink
            ops[last].checkedOffset = 0
        }

        if currentAlternativeIndex == alternativeCount {
            appendOp(YarrOp(.matchFailed))
            ops[ops.count - 1].checkedOffset = 0
            return
        }

        // Emit the repeated alternatives.
        let repeatLoop = ops.count
        var begin = YarrOp(.bodyAlternativeBegin)
        begin.previousOp = YarrOp.noLink
        appendOp(begin)

        if pattern[disjunction: body].minimumSize != 0 && !pattern.sticky {
            opCompileBodyStartPrefilters(currentAlternativeIndex)
        }

        repeat {
            let lastOpIndex = ops.count - 1
            let alternativeIndex = PatternAlternativeIndex(disjunction: body, alternative: currentAlternativeIndex)
            assert(!pattern[alternative: alternativeIndex].onceThrough)
            let minimumSize = pattern[alternative: alternativeIndex].minimumSize
            ops[lastOpIndex].checkedOffset = minimumSize
            opCompileAlternative(minimumSize, alternativeIndex)

            let thisOpIndex = ops.count
            appendOp(YarrOp(.bodyAlternativeNext))

            ops[lastOpIndex].alternative = alternativeIndex
            ops[lastOpIndex].nextOp = thisOpIndex
            ops[thisOpIndex].previousOp = lastOpIndex

            currentAlternativeIndex += 1
        } while currentAlternativeIndex < alternativeCount
        let last = ops.count - 1
        assert(ops[last].op == .bodyAlternativeNext)
        ops[last].op = .bodyAlternativeEnd
        ops[last].alternative = nil
        ops[last].nextOp = repeatLoop
        ops[last].checkedOffset = 0
    }

    // opCompileBody's choice of start-position prefilter for the repeated alternatives, from
    // currentAlternativeIndex on, when the body has a minimum size and the pattern is not sticky.
    @inline(never)
    private mutating func opCompileBodyStartPrefilters(_ currentAlternativeIndex: Int) {
        opCompileBodyStartSearches(currentAlternativeIndex)

        // If every repeated alternative starts with a non-BMP character class whose members
        // all share the same UTF-16 lead surrogate, then any candidate match position must
        // have that lead at the first character. We hoist a single load+compare above the
        // per-alt dispatch and skip positions that cannot match any alternative.
        if decodeSurrogatePairs && bodyAlternativeMaskedAlternativeInfo == nil {
            var sharedLead: UInt16?
            for index in currentAlternativeIndex..<pattern.alternativeCount(of: YarrPatternModel.body) {
                guard let lead = firstTermSharedLead(PatternAlternativeIndex(disjunction: YarrPatternModel.body, alternative: index)) else {
                    sharedLead = nil
                    break
                }
                if sharedLead == nil {
                    sharedLead = lead
                } else if sharedLead != lead {
                    sharedLead = nil
                    break
                }
            }
            if let sharedLead {
                if verboseCompilation {
                    verboseCompilationLog += "Found shared-lead body-alt prefilter: U+\(String(sharedLead, radix: 16, uppercase: true))\n"
                }
                bodyAlternativeSharedLead = (ops.count - 1, sharedLead)
            }
        }
    }

    // Walk an alternative's first significant term and report the shared UTF-16 lead surrogate
    // of its character class, if every codepoint that could match at position 0 shares the same
    // UTF-16 lead surrogate. Recurses through single-alternative groups so that capture groups
    // and non-capturing groups are transparent.
    private func firstTermSharedLead(_ alternativeIndex: PatternAlternativeIndex) -> UInt16? {
        var alternative = alternativeIndex
        while true {
            guard pattern.termCount(of: alternative) != 0 else {
                return nil
            }
            let firstTerm = pattern[term: alternative, 0]
            switch firstTerm.type {
            case .patternCharacter:
                if firstTerm.quantityMinCount == 0 {
                    return nil
                }
                let codePoint = firstTerm.patternCharacter
                if isBMP(codePoint) {
                    return nil
                }
                return leadSurrogate(codePoint)

            case .characterClass:
                if firstTerm.invert {
                    return nil
                }
                if firstTerm.quantityMinCount == 0 {
                    return nil
                }
                return pattern.sharedLeadSurrogate(pattern[characterClass: firstTerm.characterClass])

            case .parenthesesSubpattern:
                if firstTerm.quantityMinCount == 0 {
                    return nil
                }
                if firstTerm.matchDirection != .forward {
                    return nil
                }
                if firstTerm.invert {
                    return nil
                }
                let subpattern = firstTerm.parentheses.disjunction
                if pattern.alternativeCount(of: subpattern) != 1 {
                    return nil
                }
                alternative = PatternAlternativeIndex(disjunction: subpattern, alternative: 0)

            default:
                return nil
            }
        }
    }

    /// Whether the pattern is compiled: false when the frame is larger than 0xff_ffff bytes.
    fileprivate var frameSizeFits: Bool {
        if failureReason != nil {
            return true
        }
        if callFrameSizeInBytes > 0xff_ffff {
            return false
        }
        return true
    }

    // MARK: - Emission helpers

    func subpatternStartOffset(_ subpatternId: UInt32) -> Int32 {
        Int32((subpatternId << 1) * 4)
    }

    @_lifetime(copy context)
    mutating func jumpIfNoAvailableInput(_ context: inout YarrJITContext, _ countToCheck: UInt32 = 0) -> YarrJITJump {
        if countToCheck != 0 {
            consumeIndex(&context, blinded: Int32(bitPattern: countToCheck))
        }
        if direction == .backward {
            return context.branch32(Cond.lessThan, regs.index, 0)
        }
        return context.branch32(Cond.above, regs.index, regs.length)
    }

    @_lifetime(copy context)
    mutating func jumpIfAvailableInput(_ context: inout YarrJITContext, _ countToCheck: UInt32) -> YarrJITJump {
        consumeIndex(&context, blinded: Int32(bitPattern: countToCheck))
        return checkInput(&context)
    }

    @_lifetime(copy context)
    private mutating func checkInput(_ context: inout YarrJITContext) -> YarrJITJump {
        if direction == .backward {
            return context.branch32(Cond.greaterThanOrEqual, regs.index, 0)
        }
        return context.branch32(Cond.belowOrEqual, regs.index, regs.length)
    }

    func consumeIndex(_ context: inout YarrJITContext, blinded count: Int32) {
        if direction == .backward {
            context.sub32BlindedImmReg(count, regs.index)
        } else {
            context.add32BlindedImmReg(count, regs.index)
        }
    }

    func rewindIndex(_ context: inout YarrJITContext, blinded count: Int32) {
        if direction == .backward {
            context.add32BlindedImmReg(count, regs.index)
        } else {
            context.sub32BlindedImmReg(count, regs.index)
        }
    }

    mutating func clearSubpattern(_ context: inout YarrJITContext, _ subpattern: UInt32) {
        let address = subpatternStartAddress(subpattern)
        context.store64(-1, address.base, address.offset)
    }

    private mutating func emitClearAllCaptures(_ context: inout YarrJITContext) {
        if !shouldRecordSubpatterns {
            return
        }
        for subpatternId in 0..<(pattern.numSubpatterns + 1) {
            clearSubpattern(&context, subpatternId)
        }
        if pattern.numDuplicateNamedCaptureGroups != 0 {
            for index in 1...pattern.numDuplicateNamedCaptureGroups {
                let address = duplicateNamedGroupAddress(index)
                context.store32(0, address.base, address.offset)
            }
        }
    }

    mutating func setMatchStart(_ context: inout YarrJITContext, _ reg: YarrJITGPR) {
        assert(!pattern[disjunction: YarrPatternModel.body].hasFixedSize)
        if shouldRecordSubpatterns {
            let address = subpatternStartAddress(0)
            context.store32(reg, address.base, address.offset)
        } else {
            context.move(reg, regs.output)
        }
    }

    func getMatchStart(_ context: inout YarrJITContext, _ reg: YarrJITGPR) {
        assert(!pattern[disjunction: YarrPatternModel.body].hasFixedSize)
        if shouldRecordSubpatterns {
            let address = subpatternStartAddress(0)
            context.load32(address.base, address.offset, reg)
        } else {
            context.move(regs.output, reg)
        }
    }

    // The match start a start-position prefilter stores, when the body's size is not fixed: the index less the
    // alternative's minimum size.
    mutating func setMatchStartBeforeAlternative(_ context: inout YarrJITContext, _ minimumSize: UInt32) {
        if pattern[disjunction: YarrPatternModel.body].hasFixedSize {
            return
        }
        if minimumSize != 0 {
            context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: minimumSize), regs.regT0)
            setMatchStart(&context, regs.regT0)
        } else {
            setMatchStart(&context, regs.index)
        }
    }

    // Sets firstCharacterAdditionalReadSize to 1 iff the match start position (index - minimumSize) holds a
    // complete non-BMP surrogate pair, so that a failed match attempt advances past the whole code point.
    // Emitted whenever an alternative is entered as the first one attempted at a start position;
    // |minimumSize| code units are known to be readable there.
    private mutating func initAdvanceLatch(_ context: inout YarrJITContext, _ minimumSize: UInt32) {
        #if arch(arm64)
        if !useFirstNonBMPCharacterOptimization {
            return
        }

        assert(minimumSize != 0)

        context.move32Imm(0, regs.firstCharacterAdditionalReadSize)

        // If only one unit is known readable and it is the last one, no pair can follow.
        if minimumSize == 1 {
            let startIsLastUnit = atEndOfInput(&context)
            loadAdvanceLatch(&context, minimumSize)
            context.link(startIsLastUnit)
        } else {
            loadAdvanceLatch(&context, minimumSize)
        }
        #endif
    }

    #if arch(arm64)
    private mutating func loadAdvanceLatch(_ context: inout YarrJITContext, _ minimumSize: UInt32) {
        let address = negativeOffsetIndexedAddress(&context, minimumSize, regs.regT0, regs.index)
        context.load32(address, regs.regT0)
        context.and32(YarrJITTermConstants.surrogateTagMask, regs.regT0)
        context.compare32(
            YarrJITRelationalCondition.equal,
            regs.regT0,
            YarrJITTermConstants.surrogatePairTags,
            regs.firstCharacterAdditionalReadSize
        )
    }
    #endif

    // The start-position prefilters of BodyAlternativeBegin.
    // These may advance |index| to a candidate position before entering the body.
    private mutating func emitStartPositionPrefilters(_ context: inout YarrJITContext, _ opIndex: Int, _ minimumSize: UInt32) {
        #if arch(arm64) || arch(x86_64)
        // Try multi-pattern SIMD search first if available (more selective for alternation patterns)
        if let maskedAlternativeInfo = bodyAlternativeMaskedAlternativeInfo, maskedAlternativeInfo.opIndex == opIndex {
            if verboseCompilation {
                verboseCompilationLog += "Using multi-pattern SIMD search\n"
            }
            emitMultiPatternSIMDSearchPrefilter(&context, opIndex, minimumSize, maskedAlternativeInfo.info)
            return
        }
        #endif

        if bodyAlternativeBoyerMooreOpIndex == opIndex {
            emitBoyerMoorePrefilter(&context, opIndex, minimumSize)
            return
        }

        guard let sharedLead = bodyAlternativeSharedLead, sharedLead.opIndex == opIndex else {
            return
        }
        // Shared-lead per-position prefilter for /u patterns whose alternatives all
        // start with non-BMP character classes sharing the same UTF-16 lead surrogate.
        // We scan input one UTF-16 unit at a time, falling through to per-alt dispatch
        // only when the lead matches. Mismatch advances index by 1 and retries.
        assert(decodeSurrogatePairs)

        // We are intentionally not using tryReadUnicodeChar here as we decomposed a non-BMP character into lead and
        // trail surrogates and searching for a shared lead surrogate.
        jitComment(&context, "Shared-lead-surrogate body-alt filter")
        let loopHead = context.label()
        let address = negativeOffsetIndexedAddress(&context, ops[opIndex].checkedOffset, regs.regT0)
        context.load16Unaligned(address, regs.regT0)
        let matched = context.branch32(YarrJITRelationalCondition.equal, regs.regT0, Int32(sharedLead.lead))
        let hasInput = jumpIfAvailableInput(&context, 1)
        context.link(hasInput, to: loopHead)

        // Out of input: hand off to alt failure path.
        setMatchStartBeforeAlternative(&context, minimumSize)
        let outOfInput = context.jump()
        context.append(op: opIndex, outOfInput)

        context.link(matched)
        setMatchStartBeforeAlternative(&context, minimumSize)
    }

    mutating func defineReentryLabel(_ context: inout YarrJITContext, _ opIndex: Int) {
        let reentry = context.label()
        context.setReentry(op: opIndex, reentry)
        ops[opIndex].hasReentry = true
        if traceExecution {
            context.traceExecution(opIndex, ops[opIndex].op, backtrack: false, index: regs.index)
        }
    }

    // MARK: - Entry and exit

    // calleeSaveRegisters, as a mask of register numbers (RegisterAtOffsetList orders them by number, so the mask is
    // the list): none on ARM64.
    private var calleeSaveRegisterMask: UInt32 {
        var registers: UInt32 = 0
        #if arch(x86_64)
        if containsNestedSubpatterns {
            registers |= Regs.matchingContext.calleeSaveBit | Regs.remainingMatchCount.calleeSaveBit
        }

        if mayCall || callFrameSizeInBytes != 0 {
            registers |=
                Regs.regUnicodeInputAndTrail.calleeSaveBit | Regs.unicodeAndSubpatternIdTemp.calleeSaveBit
                | Regs.endOfStringAddress.calleeSaveBit
        } else if pattern.hasDuplicateNamedCaptureGroups {
            registers |= Regs.unicodeAndSubpatternIdTemp.calleeSaveBit
        }
        #endif
        return registers
    }

    // The callee saves' size, rounded up to stackAlignmentBytes().
    var stackSizeForCalleeSaves: Int32 {
        Int32((calleeSaveRegisterMask.nonzeroBitCount * 8 + 15) & ~15)
    }

    // The callee saves (subPtr(callFrameRegister, stackSizeForCalleeSaves, stackPointerRegister) and
    // emitSaveCalleeSavesFor) are emitted by the prologue member itself, and restored by the return members.
    private func generateEnter(_ context: inout YarrJITContext) {
        #if arch(x86_64)
        context.emitFunctionPrologue(savingCalleeSaves: calleeSaveRegisterMask)
        #elseif arch(arm64)
        // JITCage code is doing prologue and epilogue in thunk.
        if context.useJITCage {
            // The cage's thunk saved the link register: the frame the thunk calls need.
            context.enterJITCage(savingCalleeSaves: calleeSaveRegisterMask)
        } else if mayCall || callFrameSizeInBytes != 0 || containsNestedSubpatterns {
            context.emitFunctionPrologue(savingCalleeSaves: calleeSaveRegisterMask)
        } else {
            precondition(calleeSaveRegisterMask == 0)
            context.tagReturnAddress()
        }
        #endif
    }

    private func generateReturn(_ context: inout YarrJITContext) {
        if executionMode == .inlineTest {
            context.appendInlinedMatched(context.jump())
            return
        }

        // emitRestoreCalleeSavesFor, and its JIT_COMMENT, is the first part of each return member below but the frameless
        // return's, which restores nothing; its comment is made here.
        #if arch(x86_64)
        context.emitFunctionEpilogueAndReturn()
        #elseif arch(arm64)
        // JITCage code is doing prologue and epilogue in thunk.
        if context.useJITCage {
            // farJump(vmEntryToYarrJITAfter) (CPU(ARM64E)).
            context.returnThroughJITCage()
        } else if mayCall || callFrameSizeInBytes != 0 || containsNestedSubpatterns {
            context.emitFunctionEpilogueAndReturn()
        } else {
            jitComment(&context, "emitRestoreCalleeSavesFor")
            context.returnWithoutFrame()
        }
        #endif
    }

    private func generateJITFailReturn(_ context: inout YarrJITContext) {
        if !context.hasAbortExecution && !context.hasHitMatchLimit {
            return
        }

        var finishExiting = context.jumpList()
        if context.hasAbortExecution {
            context.linkAbortExecution()
            context.moveImmPtrReg(UInt(bitPattern: YarrJITGeneratorConstants.jitCodeFailure), regs.returnRegister)
            finishExiting.append(context.jump(), &context)
        }

        if context.hasHitMatchLimit {
            context.linkHitMatchLimit()
            context.moveImmPtrReg(UInt(bitPattern: YarrJITGeneratorConstants.errorNoMatch), regs.returnRegister)
        }

        context.link(finishExiting)
        context.move32Imm(0, regs.returnRegister2)
        generateReturn(&context)
    }

    private mutating func generateFailReturn(_ context: inout YarrJITContext) {
        context.moveImmPtrReg(UInt.max, regs.returnRegister) // WTF::notFound
        context.move32Imm(0, regs.returnRegister2)

        if executionMode == .inlineTest {
            context.appendInlinedFailedMatch(context.jump())
            return
        }

        generateReturn(&context)
    }

    // MacroAssembler::jump(Label): a jump linked to the label at once.
    func jump(_ context: inout YarrJITContext, to label: YarrJITLabel) {
        let jump = context.jump()
        context.link(jump, to: label)
    }

    private mutating func hasExceededCodeSizeLimit(_ context: inout YarrJITContext) -> Bool {
        if failureReason != nil {
            return true
        }
        if context.codeSize > maximumCodeSize {
            failureReason = .generatedCodeSizeTooLarge
            return true
        }
        return false
    }

    // MARK: - generate and backtrack

    // Forwards generate the matching code.
    private mutating func generate(_ context: inout YarrJITContext) {
        var opIndex = 0
        var termMatchTargets = UniqueArray<YarrJITMatchTargets>()
        termMatchTargets.reserveCapacity(8)
        termMatchTargets.append(YarrJITMatchTargets())
        repeat {
            if disassemble {
                context.markDisassembly(.forGenerate, opIndex, pattern.disassemblyLine(ops[opIndex], opIndex: opIndex))
            }

            direction = ops[opIndex].direction
            switch ops[opIndex].op {
            case .term:
                precondition(!termMatchTargets.isEmpty, "no match targets")
                generateTerm(&context, opIndex, termMatchTargets[termMatchTargets.count - 1])

            case .bodyAlternativeBegin:
                let minimumSize = alternative(ops[opIndex].requiredAlternative).minimumSize
                #if arch(arm64)
                // Initialize before input check to prevent uninitialized data in arithmetic.
                if useFirstNonBMPCharacterOptimization {
                    context.move32Imm(0, regs.firstCharacterAdditionalReadSize)
                }
                #endif
                // Upon entry at the head of the set of alternatives, check if input is available
                // to run the first alternative. (This progresses the input position).
                let noInput = jumpIfNoAvailableInput(&context, minimumSize)
                context.append(op: opIndex, noInput)
                // We will reenter after the check, and assume the input position to have been
                // set as appropriate to this alternative.
                defineReentryLabel(&context, opIndex)

                emitStartPositionPrefilters(&context, opIndex, minimumSize)

                initAdvanceLatch(&context, minimumSize)

            case .bodyAlternativeNext, .bodyAlternativeEnd:
                generateBodyAlternativeNextOrEnd(&context, opIndex)

            case .matchFailed:
                generateFailReturn(&context)

            case .simpleNestedAlternativeBegin, .stringListAlternativeBegin, .nestedAlternativeBegin:
                generateNestedAlternativeBegin(&context, opIndex, &termMatchTargets)

            case .simpleNestedAlternativeNext, .stringListAlternativeNext, .nestedAlternativeNext:
                generateNestedAlternativeNext(&context, opIndex, &termMatchTargets)

            case .simpleNestedAlternativeEnd, .stringListAlternativeEnd, .nestedAlternativeEnd:
                generateNestedAlternativeEnd(&context, opIndex)

            case .parenthesesSubpatternOnceBegin:
                generateParenthesesSubpatternOnceBegin(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternOnceEnd:
                generateParenthesesSubpatternOnceEnd(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternTerminalBegin:
                generateParenthesesSubpatternTerminalBegin(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternTerminalEnd:
                generateParenthesesSubpatternTerminalEnd(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternFixedCountBegin:
                generateParenthesesSubpatternFixedCountBegin(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternFixedCountEnd:
                generateParenthesesSubpatternFixedCountEnd(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternBegin:
                generateParenthesesSubpatternBegin(&context, opIndex, &termMatchTargets)

            case .parenthesesSubpatternEnd:
                generateParenthesesSubpatternEnd(&context, opIndex, &termMatchTargets)

            case .parentheticalAssertionBegin:
                generateParentheticalAssertionBegin(&context, opIndex, &termMatchTargets)

            case .parentheticalAssertionEnd:
                generateParentheticalAssertionEnd(&context, opIndex, &termMatchTargets)
            }
            opIndex += 1
        } while opIndex < ops.count && !hasExceededCodeSizeLimit(&context)
    }

    private mutating func generateBodyAlternativeNextOrEnd(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let priorAlternative = alternative(ops[op.previousOp].requiredAlternative)

        // If we get here, the prior alternative matched - return success.

        // Load appropriate values into the return register and the first output
        // slot, and return. In the case of pattern with a fixed size, we will
        // not have yet set the value in the first
        if pattern[disjunction: YarrPatternModel.body].hasFixedSize {
            if priorAlternative.minimumSize != 0 {
                context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: priorAlternative.minimumSize), regs.returnRegister)
            } else {
                context.move(regs.index, regs.returnRegister)
            }
            if shouldRecordSubpatterns {
                let address = subpatternStartAddress(0)
                context.storePair32RegRegAddress(regs.returnRegister, regs.index, address.base, address.offset)
            }
        } else {
            getMatchStart(&context, regs.returnRegister)
            if shouldRecordSubpatterns {
                let address = subpatternEndAddress(0)
                context.store32(regs.index, address.base, address.offset)
            }
        }
        context.move(regs.index, regs.returnRegister2)
        generateReturn(&context)

        // This is the divide between the tail of the prior alternative, above, and
        // the head of the subsequent alternative, below.

        if op.op == .bodyAlternativeNext {
            let minimumSize = alternative(op.requiredAlternative).minimumSize
            // This is the reentry point for the Next alternative. We expect any code
            // that jumps here to do so with the input position matching that of the
            // PRIOR alteranative, and we will only check input availability if we
            // need to progress it forwards.
            defineReentryLabel(&context, opIndex)
            if shouldRecordSubpatterns && priorAlternative.needToCleanupCaptures {
                var subpattern = priorAlternative.firstCleanupSubpatternId
                while subpattern <= priorAlternative.lastSubpatternId {
                    clearSubpattern(&context, subpattern)
                    subpattern += 1
                }
            }
            if minimumSize > priorAlternative.minimumSize {
                context.add32BlindedImmReg(Int32(bitPattern: minimumSize - priorAlternative.minimumSize), regs.index)
                let noInput = jumpIfNoAvailableInput(&context)
                context.append(op: opIndex, noInput)
            } else if priorAlternative.minimumSize > minimumSize {
                context.sub32BlindedImmReg(Int32(bitPattern: priorAlternative.minimumSize - minimumSize), regs.index)
            }
        } else if op.nextOp == YarrOp.noLink {
            // This is the reentry point for the End of 'once through' alternatives,
            // jumped to when the last alternative fails to match.
            defineReentryLabel(&context, opIndex)
            context.sub32BlindedImmReg(Int32(bitPattern: priorAlternative.minimumSize), regs.index)
        }
    }

    // Backwards generate the backtracking code.
    private mutating func backtrack(_ context: inout YarrJITContext) {
        var opIndex = ops.count
        repeat {
            opIndex -= 1

            if disassemble {
                context.markDisassembly(.forBacktrack, opIndex, pattern.disassemblyLine(ops[opIndex], opIndex: opIndex))
            }

            direction = ops[opIndex].direction
            switch ops[opIndex].op {
            case .term:
                backtrackTerm(&context, opIndex)

            case .bodyAlternativeBegin, .bodyAlternativeNext:
                backtrackBodyAlternative(&context, opIndex)

            case .bodyAlternativeEnd:
                // We should never backtrack back into a body disjunction.
                assert(backtrackingIsEmpty(&context))
                break

            case .matchFailed:
                break

            case .simpleNestedAlternativeBegin, .simpleNestedAlternativeNext, .stringListAlternativeBegin, .stringListAlternativeNext,
                .nestedAlternativeBegin, .nestedAlternativeNext:
                backtrackNestedAlternativeBeginOrNext(&context, opIndex)

            case .simpleNestedAlternativeEnd, .stringListAlternativeEnd, .nestedAlternativeEnd:
                backtrackNestedAlternativeEnd(&context, opIndex)

            case .parenthesesSubpatternOnceBegin:
                backtrackParenthesesSubpatternOnceBegin(&context, opIndex)

            case .parenthesesSubpatternOnceEnd:
                backtrackParenthesesSubpatternOnceEnd(&context, opIndex)

            case .parenthesesSubpatternTerminalBegin:
                backtrackParenthesesSubpatternTerminalBegin(&context, opIndex)

            case .parenthesesSubpatternTerminalEnd:
                backtrackParenthesesSubpatternTerminalEnd(&context, opIndex)

            case .parenthesesSubpatternFixedCountBegin:
                backtrackParenthesesSubpatternFixedCountBegin(&context, opIndex)

            case .parenthesesSubpatternFixedCountEnd:
                backtrackParenthesesSubpatternFixedCountEnd(&context, opIndex)

            case .parenthesesSubpatternBegin:
                backtrackParenthesesSubpatternBegin(&context, opIndex)

            case .parenthesesSubpatternEnd:
                backtrackParenthesesSubpatternEnd(&context, opIndex)

            case .parentheticalAssertionBegin:
                backtrackParentheticalAssertionBegin(&context, opIndex)

            case .parentheticalAssertionEnd:
                backtrackParentheticalAssertionEnd(&context, opIndex)
            }
        } while opIndex != 0 && !hasExceededCodeSizeLimit(&context)
    }

    private mutating func backtrackBodyAlternative(_ context: inout YarrJITContext, _ opIndex: Int) {
        let op = ops[opIndex]
        let minimumSize = alternative(op.requiredAlternative).minimumSize
        let bodyHasFixedSize = pattern[disjunction: YarrPatternModel.body].hasFixedSize

        // Is this the last alternative? If not, then if we backtrack to this point we just
        // need to jump to try to match the next alternative.
        if ops[op.nextOp].op != .bodyAlternativeEnd {
            let nextReentry = context.reentry(op: op.nextOp)
            backtrackingLink(&context, to: nextReentry)
            return
        }
        let endOpIndex = op.nextOp

        var beginOpIndex = opIndex
        while ops[beginOpIndex].op != .bodyAlternativeBegin {
            assert(ops[beginOpIndex].op == .bodyAlternativeNext)
            beginOpIndex = ops[beginOpIndex].previousOp
        }
        let beginMinimumSize = alternative(ops[beginOpIndex].requiredAlternative).minimumSize

        let onceThrough = ops[endOpIndex].nextOp == YarrOp.noLink

        var lastStickyAlternativeFailures = context.jumpList()

        // First, generate code to handle cases where we backtrack out of an attempted match
        // of the last alternative. If this is a 'once through' set of alternatives then we
        // have nothing to do - link this straight through to the End.
        if onceThrough {
            let endReentry = context.reentry(op: endOpIndex)
            backtrackingLink(&context, to: endReentry)
        } else if pattern.sticky {
            // It is a sticky pattern and the last alternative failed, jump to the end.
            backtrackingTake(&context, into: &lastStickyAlternativeFailures)
        } else if bodyHasFixedSize && minimumSize > beginMinimumSize && minimumSize - beginMinimumSize == 1 {
            // If we don't need to move the input position, and the pattern has a fixed size
            // (in which case we omit the store of the start index until the pattern has matched)
            // then we can just link the backtrack out of the last alternative straight to the
            // head of the first alternative.
            let beginReentry = context.reentry(op: beginOpIndex)
            backtrackingLink(&context, to: beginReentry)
        } else {
            backtrackOutOfLastBodyAlternative(
                &context,
                opIndex,
                minimumSize: minimumSize,
                beginOpIndex: beginOpIndex,
                beginMinimumSize: beginMinimumSize,
                bodyHasFixedSize: bodyHasFixedSize
            )
        }

        // Either way, we have just failed the input check for the first alternative.
        let firstInputCheckFailed = context.label()

        backtrackBodyAlternativeInputCheckFailures(&context, beginOpIndex)

        // We fall through to here if there is insufficient input to run the last alternative.

        // If there is insufficient input to run the last alternative, then for 'once through'
        // alternatives we are done - just jump back up into the forwards matching path at the End.
        if onceThrough {
            let endReentry = context.reentry(op: endOpIndex)
            context.linkJumps(op: opIndex, to: endReentry)
            jump(&context, to: endReentry)
            context.link(lastStickyAlternativeFailures)
            return
        }

        // For repeating alternatives, link any input check failure from the last alternative to
        // this point.
        context.linkJumps(op: opIndex)

        loopToNextBodyStartPosition(
            &context,
            minimumSize: minimumSize,
            beginOpIndex: beginOpIndex,
            beginMinimumSize: beginMinimumSize,
            firstInputCheckFailed: firstInputCheckFailed
        )

        context.link(lastStickyAlternativeFailures)
        generateFailReturn(&context)
    }

    // We need to generate a trampoline of code to execute before looping back
    // around to the first alternative.
    private mutating func backtrackOutOfLastBodyAlternative(
        _ context: inout YarrJITContext,
        _ opIndex: Int,
        minimumSize: UInt32,
        beginOpIndex: Int,
        beginMinimumSize: UInt32,
        bodyHasFixedSize: Bool
    ) {
        backtrackingLink(&context, opIndex)

        // If the pattern size is not fixed, then store the start index for use if we match.
        if !bodyHasFixedSize {
            if minimumSize == 1 {
                setMatchStartAfterFirstCharacter(&context)
            } else {
                if minimumSize != 0 {
                    context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: minimumSize - 1), regs.regT0)
                } else {
                    context.add32(1, regs.index, regs.regT0)
                }
                #if arch(arm64)
                if useFirstNonBMPCharacterOptimization {
                    context.add32(regs.firstCharacterAdditionalReadSize, regs.regT0)
                }
                #endif
                setMatchStart(&context, regs.regT0)
            }
        }

        // Generate code to loop. Check whether the last alternative is longer than the
        // first (e.g. /a|xy/ or /a|xyz/).
        if minimumSize > beginMinimumSize {
            // We want to loop, and increment input position. If the delta is 1, it is
            // already correctly incremented, if more than one then decrement as appropriate.
            let delta = minimumSize - beginMinimumSize
            #if arch(arm64)
            if useFirstNonBMPCharacterOptimization {
                context.add32(regs.firstCharacterAdditionalReadSize, regs.index)
                if delta != 1 {
                    context.sub32BlindedImmReg(Int32(bitPattern: delta - 1), regs.index)
                }
                let hasInput = checkInput(&context)
                let target = context.reentry(op: beginOpIndex)
                context.link(hasInput, to: target)
            } else {
                loopToFirstAlternative(&context, delta, beginOpIndex)
            }
            #else
            loopToFirstAlternative(&context, delta, beginOpIndex)
            #endif
        } else {
            // If the first alternative has minimum size 0xFFFFFFFFu, then there cannot
            // be sufficent input available to handle this, so just fall through.
            let delta = beginMinimumSize - minimumSize
            if delta != 0xFFFF_FFFF {
                // We need to check input because we are incrementing the input.
                #if arch(arm64)
                if useFirstNonBMPCharacterOptimization {
                    context.add32(regs.firstCharacterAdditionalReadSize, regs.index)
                }
                #endif
                context.add32BlindedImmReg(Int32(bitPattern: delta + 1), regs.index)
                let hasInput = checkInput(&context)
                let target = context.reentry(op: beginOpIndex)
                context.link(hasInput, to: target)
            }
        }
    }

    // Generate code to handle input check failures from alternatives except the last.
    private mutating func backtrackBodyAlternativeInputCheckFailures(_ context: inout YarrJITContext, _ beginOpIndex: Int) {
        // prevOp is the alternative we're handling a bail out from (initially Begin), and
        // nextOp is the alternative we will be attempting to reenter into.
        var prevOpIndex = beginOpIndex
        var nextOpIndex = ops[beginOpIndex].nextOp
        while ops[nextOpIndex].op != .bodyAlternativeEnd {
            context.linkJumps(op: prevOpIndex)
            let prevMinimumSize = alternative(ops[prevOpIndex].requiredAlternative).minimumSize
            let nextMinimumSize = alternative(ops[nextOpIndex].requiredAlternative).minimumSize

            // We only get here if an input check fails, it is only worth checking again
            // if the next alternative has a minimum size less than the last.
            if prevMinimumSize > nextMinimumSize {
                let delta = prevMinimumSize - nextMinimumSize
                context.sub32BlindedImmReg(Int32(bitPattern: delta), regs.index)
                let fail = jumpIfNoAvailableInput(&context)
                // The next alternative is entered as the first one attempted at this start position,
                // bypassing the latch setup in BodyAlternativeBegin.
                initAdvanceLatch(&context, nextMinimumSize)
                context.add32BlindedImmReg(Int32(bitPattern: delta), regs.index)
                let target = context.reentry(op: nextOpIndex)
                jump(&context, to: target)
                context.link(fail)
            } else if prevMinimumSize < nextMinimumSize {
                context.add32BlindedImmReg(Int32(bitPattern: nextMinimumSize - prevMinimumSize), regs.index)
            }
            prevOpIndex = nextOpIndex
            nextOpIndex = ops[nextOpIndex].nextOp
        }
    }

    // For repeating alternatives, after the last alternative's input check failed: advance the start position and loop
    // back to the first alternative, or fall through when no input is left.
    private mutating func loopToNextBodyStartPosition(
        _ context: inout YarrJITContext,
        minimumSize: UInt32,
        beginOpIndex: Int,
        beginMinimumSize: UInt32,
        firstInputCheckFailed: YarrJITLabel
    ) {
        let bodyMinimumSize = pattern[disjunction: YarrPatternModel.body].minimumSize
        let bodyHasFixedSize = pattern[disjunction: YarrPatternModel.body].hasFixedSize
        var needsToUpdateMatchStart = !bodyHasFixedSize

        // Check for cases where input position is already incremented by 1 for the last
        // alternative (this is particularly useful where the minimum size of the body
        // disjunction is 0, e.g. /a*|b/).
        if needsToUpdateMatchStart && minimumSize == 1 {
            // index is already incremented by 1, so just store it now!
            setMatchStart(&context, regs.index)
            needsToUpdateMatchStart = false
        }

        if !pattern.sticky {
            // Check whether there is sufficient input to loop. Increment the input position by
            // one, and check. Also add in the minimum disjunction size before checking - there
            // is no point in looping if we're just going to fail all the input checks around
            // the next iteration.
            if minimumSize == bodyMinimumSize {
                // If the last alternative had the same minimum size as the disjunction,
                // just simply increment input pos by 1, no adjustment based on minimum size.
                #if arch(arm64)
                if useFirstNonBMPCharacterOptimization {
                    context.add32(regs.firstCharacterAdditionalReadSize, regs.index)
                }
                #endif
                context.add32(1, regs.index)
            } else {
                // If the minumum for the last alternative was one greater than than that
                // for the disjunction, we're already progressed by 1, nothing to do!
                let delta = (minimumSize - bodyMinimumSize) - 1
                if delta != 0 {
                    context.sub32BlindedImmReg(Int32(bitPattern: delta), regs.index)
                }
            }
            let matchFailed = jumpIfNoAvailableInput(&context)

            if needsToUpdateMatchStart {
                if bodyMinimumSize == 0 {
                    setMatchStart(&context, regs.index)
                } else {
                    context.sub32RegBlindedImmReg(regs.index, Int32(bitPattern: bodyMinimumSize), regs.regT0)
                    setMatchStart(&context, regs.regT0)
                }
            }

            // Calculate how much more input the first alternative requires than the minimum
            // for the body as a whole. If no more is needed then we dont need an additional
            // input check here - jump straight back up to the start of the first alternative.
            if beginMinimumSize == bodyMinimumSize {
                let target = context.reentry(op: beginOpIndex)
                jump(&context, to: target)
            } else {
                if beginMinimumSize > bodyMinimumSize {
                    context.add32BlindedImmReg(Int32(bitPattern: beginMinimumSize - bodyMinimumSize), regs.index)
                } else {
                    context.sub32BlindedImmReg(Int32(bitPattern: bodyMinimumSize - beginMinimumSize), regs.index)
                }
                let hasInput = checkInput(&context)
                let target = context.reentry(op: beginOpIndex)
                context.link(hasInput, to: target)
                jump(&context, to: firstInputCheckFailed)
            }

            // We jump to here if we iterate to the point that there is insufficient input to
            // run any matches, and need to return a failure state from JIT code.
            context.link(matchFailed)
        }
    }

    // The start index the trampoline stores when the last alternative's minimum size is 1.
    private mutating func setMatchStartAfterFirstCharacter(_ context: inout YarrJITContext) {
        #if arch(arm64)
        if useFirstNonBMPCharacterOptimization {
            context.add32(regs.firstCharacterAdditionalReadSize, regs.index, regs.regT0)
            setMatchStart(&context, regs.regT0)
            return
        }
        #endif
        setMatchStart(&context, regs.index)
    }

    // The trampoline's loop when the last alternative is longer than the first: the index is one past the delta.
    private func loopToFirstAlternative(_ context: inout YarrJITContext, _ delta: UInt32, _ beginOpIndex: Int) {
        if delta != 1 {
            context.sub32BlindedImmReg(Int32(bitPattern: delta - 1), regs.index)
        }
        let target = context.reentry(op: beginOpIndex)
        jump(&context, to: target)
    }

    // MARK: - compile

    private func skipToEndAnchoredStart(_ context: inout YarrJITContext) {
        if !pattern.hasEndAnchoredFixedSize {
            return
        }

        let endAnchoredFixedSize = pattern.endAnchoredFixedSize
        var noStartAdjustment = context.jumpList()
        noStartAdjustment.append(
            context.branch32(YarrJITRelationalCondition.below, regs.length, Int32(bitPattern: endAnchoredFixedSize)),
            &context
        )
        context.sub32(regs.length, Int32(bitPattern: endAnchoredFixedSize), regs.regT0)
        noStartAdjustment.append(context.branch32(YarrJITRelationalCondition.aboveOrEqual, regs.index, regs.regT0), &context)
        context.move(regs.regT0, regs.index)
        context.link(noStartAdjustment)
    }

    /// Emits the code for a compiled pattern, from the prologue to the JIT failure return; the caller links and
    /// finalizes it.
    mutating func compile(_ context: inout YarrJITContext) -> YarrJITGeneratorResult {
        var result = YarrJITGeneratorResult()
        result.emittedCode = true
        if let failureReason {
            result.failureReason = failureReason
            return result
        }
        result.callFrameSizeInBytes = callFrameSizeInBytes

        if disassemble {
            context.markDisassemblyStartOfCode(opCount: ops.count, variant: disassemblyVariant)
        }

        generateEnter(&context)

        let startOfMainCode = context.codeSize

        let hasInput = checkInput(&context)
        generateFailReturn(&context)
        context.link(hasInput)

        skipToEndAnchoredStart(&context)

        if callFrameSizeInBytes != 0 {
            // Check stack size
            context.addPtrImmRegReg(-Int32(bitPattern: callFrameSizeInBytes), Regs.stackPointerRegister, regs.regT0)

            // The MatchingContextHolder* arrives in the 5th argument register.
            let matchingContext = Regs.argumentGPR4
            let stackOk = context.branchPtr(
                Cond.belowOrEqual,
                matchingContext,
                YarrJITGeneratorConstants.matchingContextHolderOffsetOfStackLimit,
                regs.regT0
            )

            // Exceeded stack limit, punt to the interpreter.
            context.moveImmPtrReg(UInt(bitPattern: YarrJITGeneratorConstants.jitCodeFailure), regs.returnRegister)
            context.move32Imm(0, regs.returnRegister2)
            generateReturn(&context)

            context.link(stackOk)
            context.move(regs.regT0, Regs.stackPointerRegister)
        }

        if decodeSurrogatePairs {
            context.getEffectiveAddress(
                YarrJITBaseIndex(base: regs.input, index: regs.length, scale: .timesTwo, offset: 0),
                regs.endOfStringAddress
            )
        }

        if containsNestedSubpatterns {
            #if arch(x86_64)
            // Preserve the MatchingContextHolder* in regs.matchingContext.
            context.move(Regs.argumentGPR4, regs.matchingContext)
            #else
            assert(Regs.argumentGPR4 == regs.matchingContext)
            #endif
            context.move32Imm(Int32(bitPattern: YarrJITGeneratorConstants.matchLimit), regs.remainingMatchCount)

            // Initialize freelist to null - contexts will be allocated from stack
            // and freed contexts will be added to the freelist for reuse
            #if arch(arm64)
            context.moveImmPtrReg(0, regs.freelistRegister)
            #else
            context.storePtrImmPtrAddress(0, regs.matchingContext, YarrJITGeneratorConstants.matchingContextHolderOffsetOfFreeList)
            #endif
        }

        // Initialize subpatterns' starts. And initialize matchStart if the body has no fixed size.
        // If shouldRecordSubpatterns(), then matchStart is subpatterns[0]'s start.
        emitClearAllCaptures(&context)
        if !pattern[disjunction: YarrPatternModel.body].hasFixedSize {
            assert(!pattern.hasEndAnchoredFixedSize)
            setMatchStart(&context, regs.index)
        }

        if pattern.saveInitialStartValue {
            assert(!pattern.hasEndAnchoredFixedSize)
            storeToFrame(&context, regs.index, pattern.initialStartValueFrameLocation)
        }

        generate(&context)
        if disassemble {
            context.markDisassembly(.endOfGenerate)
        }
        if let failureReason {
            context.discardStoredJumpsOfFailedCompile()
            result.failureReason = failureReason
            return result
        }
        backtrack(&context)
        if disassemble {
            context.markDisassembly(.endOfBacktrack)
        }
        if let failureReason {
            context.discardStoredJumpsOfFailedCompile()
            result.failureReason = failureReason
            return result
        }

        result.codeSize = context.codeSize - startOfMainCode
        result.canInline =
            executionMode != .includeSubpatterns && !pattern.global && !pattern.sticky && !mayCall && !containsNestedSubpatterns
            && !pattern.containsBackreferences && !pattern.saveInitialStartValue && !context.hasAbortExecution
            // SIMD search path uses Vector scratch registers which is not assigned from DFG / FTL.
            && !usesSIMD
        result.usesT2 = usesT2
        generateJITFailReturn(&context)

        if disassemble {
            context.markDisassembly(.endOfCode)
        }

        context.linkBacktrackRecords()
        return result
    }

    /// Emits the code for a pattern inlined into the DFG's or FTL's code.
    ///
    /// The context is over their borrowed assembler. The matched and failed paths jump to the end of the emitted code,
    /// where the caller's code goes on; a failure reason emits the JITCodeFailure result, which sends the caller to its
    /// slow path.
    mutating func compileInline(_ context: inout YarrJITContext, reservedFrameSizeInBytes: UInt32) -> YarrJITGeneratorResult {
        precondition(!pattern.containsBackreferences)
        precondition(callFrameSizeInBytes <= reservedFrameSizeInBytes)

        precondition(!containsNestedSubpatterns)

        var result = YarrJITGeneratorResult()
        result.emittedCode = true

        if let failureReason {
            context.moveImmPtrReg(UInt(bitPattern: YarrJITGeneratorConstants.jitCodeFailure), regs.returnRegister)
            context.move32Imm(0, regs.returnRegister2)
            result.failureReason = failureReason
            return result
        }

        assert(!usesT2 || regs.isRegT2Assigned)

        let hasInput = checkInput(&context)
        generateFailReturn(&context)
        context.link(hasInput)

        skipToEndAnchoredStart(&context)

        if decodeSurrogatePairs {
            context.getEffectiveAddress(
                YarrJITBaseIndex(base: regs.input, index: regs.length, scale: .timesTwo, offset: 0),
                regs.endOfStringAddress
            )
        }

        emitClearAllCaptures(&context)
        if !pattern[disjunction: YarrPatternModel.body].hasFixedSize {
            assert(!pattern.hasEndAnchoredFixedSize)
            setMatchStart(&context, regs.index)
        }

        if pattern.saveInitialStartValue {
            assert(!pattern.hasEndAnchoredFixedSize)
            storeToFrame(&context, regs.index, pattern.initialStartValueFrameLocation)
        }

        generate(&context)
        // The start prefilters' SIMD search (generate, the only place usesSIMD is set) uses the fixed vector registers
        // (Regs.vector*), which are not the DFG's or FTL's: canInline excludes SIMD, and this does not rely on it.
        precondition(!usesSIMD)
        backtrack(&context)

        precondition(!context.hasAbortExecution)
        precondition(!context.hasHitMatchLimit)

        context.linkInlinedFailedMatch()
        context.linkInlinedMatched()

        context.linkBacktrackRecords()
        result.usesT2 = usesT2
        return result
    }
}

// MARK: - The entries' generator

// The generator over the pattern, its op list built, passed to `body` (an entry in YarrJITContext.swift, which emits
// its code into `assembler`) in this frame, never moved, and ended here once. Returns body's result, or a result
// without emittedCode when the pattern constructor fails (with its errorCode) or the frame is too large. The lines the
// compile logged are printed through `assembler` once it ends, whichever way it ends after opCompileBody.
func yarrJITGenerate<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ assembler: inout YarrJITAssembler,
    _ characters: Span<CodeUnit>,
    flags: UInt32,
    executionMode: UInt8,
    wide: Bool,
    allowRegExpBufferBoundaries: Bool,
    maximumCodeSize: UInt32,
    stackLimit: UInt,
    sampleString: consuming UniqueArray<UInt16>,
    regs: YarrJITGeneratorRegisterAssignment = .defaults,
    disassemble: Bool,
    needDisassemblySupport: Bool = false,
    traceExecution: Bool = false,
    verboseCompilation: Bool = false,
    keptPattern: YarrKeptPattern? = nil,
    _ body: (inout YarrJITGenerator, inout YarrJITAssembler) -> JSC.Yarr.YarrJITCompileResult
) -> JSC.Yarr.YarrJITCompileResult {
    guard let executionMode = ExecutionMode(rawValue: executionMode) else {
        preconditionFailure()
    }
    var error = YarrErrorCode.noError
    // A model the RegExp kept for these characters and flags is used as is; the generator's finish() returns its
    // storage, or gives the model back to keptPattern after a failed compile.
    let pattern = yarrKeptModelOrParse(
        keptPattern,
        characters,
        flags: flags,
        executionMode: executionMode,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        error: &error
    )
    if error != YarrErrorCode.noError {
        pattern.finish()
        var result = YarrJITGeneratorResult()
        result.errorCode = error
        return result.compileResult
    }
    var generator = YarrJITGenerator(
        pattern,
        executionMode: executionMode,
        wide: wide,
        maximumCodeSize: maximumCodeSize,
        stackLimit: stackLimit,
        regs: regs
    )
    generator.sampleString = sampleString
    generator.disassemble = disassemble
    generator.needDisassemblySupport = needDisassemblySupport
    generator.traceExecution = traceExecution
    generator.verboseCompilation = verboseCompilation
    generator.opCompileBody()
    guard generator.frameSizeFits else {
        generator.printVerboseCompilationLog(&assembler)
        generator.finish(
            givingModelTo: keptPattern.map { (pattern: $0, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries) }
        )
        return YarrJITGeneratorResult().compileResult
    }
    let result = body(&generator, &assembler)
    generator.printVerboseCompilationLog(&assembler)
    if result.hasFailureReason {
        generator.finish(
            givingModelTo: keptPattern.map { (pattern: $0, allowRegExpBufferBoundaries: allowRegExpBufferBoundaries) }
        )
    } else {
        generator.finish()
    }
    return result
}

// The generator's buffers between compiles, as YarrJITContext.swift keeps the context's: at most `count` sets, each
// kept at count 0 and only while its capacity is at most `bytes` in all. They are filled by opCompileBody before the
// context begins, so they are taken in the generator's init and given by finish().
private struct YarrJITGeneratorSpareBuffers: ~Copyable {
    static let count = 2
    static let bytes = 64 * 1024

    var ops = UniqueArray<YarrOp>()
    var opCompileFrames = UniqueArray<YarrOpCompileFrame>()
    var opCompileTermOrder = UniqueArray<Int32>()
    var patternCharacterOnceSlots = UniqueArray<YarrJITGenerator.PatternCharacterOnceSlot>()
    var boyerMooreBitmaps = UniqueArray<YarrBoyerMooreBitmap>()
    var boyerMooreOpenAlternatives = UniqueArray<YarrBoyerMooreCollectStacks.OpenAlternative>()
    var boyerMooreOpenParentheses = UniqueArray<YarrBoyerMooreCollectStacks.OpenParentheses>()

    static func take() -> YarrJITGeneratorSpareBuffers {
        // The buffers cross the lock alone (each is Sendable; the set is not).
        var ops: UniqueArray<YarrOp>?
        var opCompileFrames: UniqueArray<YarrOpCompileFrame>?
        var opCompileTermOrder: UniqueArray<Int32>?
        var patternCharacterOnceSlots: UniqueArray<YarrJITGenerator.PatternCharacterOnceSlot>?
        var boyerMooreBitmaps: UniqueArray<YarrBoyerMooreBitmap>?
        var boyerMooreOpenAlternatives: UniqueArray<YarrBoyerMooreCollectStacks.OpenAlternative>?
        var boyerMooreOpenParentheses: UniqueArray<YarrBoyerMooreCollectStacks.OpenParentheses>?
        _ = spareGeneratorBuffers.withLockIfAvailable { sets in
            if !sets.isEmpty {
                let set = sets.removeLast()
                ops = Optional(set.ops)
                opCompileFrames = Optional(set.opCompileFrames)
                opCompileTermOrder = Optional(set.opCompileTermOrder)
                patternCharacterOnceSlots = Optional(set.patternCharacterOnceSlots)
                boyerMooreBitmaps = Optional(set.boyerMooreBitmaps)
                boyerMooreOpenAlternatives = Optional(set.boyerMooreOpenAlternatives)
                boyerMooreOpenParentheses = Optional(set.boyerMooreOpenParentheses)
            }
        }
        return YarrJITGeneratorSpareBuffers(
            ops: ops.take() ?? UniqueArray(),
            opCompileFrames: opCompileFrames.take() ?? UniqueArray(),
            opCompileTermOrder: opCompileTermOrder.take() ?? UniqueArray(),
            patternCharacterOnceSlots: patternCharacterOnceSlots.take() ?? UniqueArray(),
            boyerMooreBitmaps: boyerMooreBitmaps.take() ?? UniqueArray(),
            boyerMooreOpenAlternatives: boyerMooreOpenAlternatives.take() ?? UniqueArray(),
            boyerMooreOpenParentheses: boyerMooreOpenParentheses.take() ?? UniqueArray()
        )
    }

    consuming func give() {
        ops.removeAll()
        opCompileFrames.removeAll()
        opCompileTermOrder.removeAll()
        patternCharacterOnceSlots.removeAll()
        boyerMooreBitmaps.removeAll()
        boyerMooreOpenAlternatives.removeAll()
        boyerMooreOpenParentheses.removeAll()
        let capacity =
            ops.capacity * MemoryLayout<YarrOp>.stride
            + opCompileFrames.capacity * MemoryLayout<YarrOpCompileFrame>.stride
            + opCompileTermOrder.capacity * MemoryLayout<Int32>.stride
            + patternCharacterOnceSlots.capacity * MemoryLayout<YarrJITGenerator.PatternCharacterOnceSlot>.stride
            + boyerMooreBitmaps.capacity * MemoryLayout<YarrBoyerMooreBitmap>.stride
            + boyerMooreOpenAlternatives.capacity * MemoryLayout<YarrBoyerMooreCollectStacks.OpenAlternative>.stride
            + boyerMooreOpenParentheses.capacity * MemoryLayout<YarrBoyerMooreCollectStacks.OpenParentheses>.stride
        if capacity > Self.bytes {
            return
        }
        var ops: UniqueArray<YarrOp>? = Optional(ops)
        var opCompileFrames: UniqueArray<YarrOpCompileFrame>? = Optional(opCompileFrames)
        var opCompileTermOrder: UniqueArray<Int32>? = Optional(opCompileTermOrder)
        var patternCharacterOnceSlots: UniqueArray<YarrJITGenerator.PatternCharacterOnceSlot>? =
            Optional(patternCharacterOnceSlots)
        var boyerMooreBitmaps: UniqueArray<YarrBoyerMooreBitmap>? = Optional(boyerMooreBitmaps)
        var boyerMooreOpenAlternatives: UniqueArray<YarrBoyerMooreCollectStacks.OpenAlternative>? =
            Optional(boyerMooreOpenAlternatives)
        var boyerMooreOpenParentheses: UniqueArray<YarrBoyerMooreCollectStacks.OpenParentheses>? =
            Optional(boyerMooreOpenParentheses)
        _ = spareGeneratorBuffers.withLockIfAvailable { sets in
            if sets.count < Self.count,
                let ops = ops.take(),
                let opCompileFrames = opCompileFrames.take(),
                let opCompileTermOrder = opCompileTermOrder.take(),
                let patternCharacterOnceSlots = patternCharacterOnceSlots.take(),
                let boyerMooreBitmaps = boyerMooreBitmaps.take(),
                let boyerMooreOpenAlternatives = boyerMooreOpenAlternatives.take(),
                let boyerMooreOpenParentheses = boyerMooreOpenParentheses.take()
            {
                sets.append(
                    YarrJITGeneratorSpareBuffers(
                        ops: ops,
                        opCompileFrames: opCompileFrames,
                        opCompileTermOrder: opCompileTermOrder,
                        patternCharacterOnceSlots: patternCharacterOnceSlots,
                        boyerMooreBitmaps: boyerMooreBitmaps,
                        boyerMooreOpenAlternatives: boyerMooreOpenAlternatives,
                        boyerMooreOpenParentheses: boyerMooreOpenParentheses
                    )
                )
            }
        }
    }
}

@available(*, unavailable)
extension YarrJITGeneratorSpareBuffers: Sendable {}

private let spareGeneratorBuffers = Mutex<UniqueArray<YarrJITGeneratorSpareBuffers>>(UniqueArray())

// Frees the generator's spare buffers (yarrReleaseSpareStorage in YarrByteCompiler.swift).
func releaseSpareGeneratorStorage() {
    spareGeneratorBuffers.withLock { $0 = UniqueArray() }
}

// Test-only (yarrJITFrameStepsForTesting's spare cases): how many sets the store holds.
func yarrSpareGeneratorBufferCountForTesting() -> Int {
    spareGeneratorBuffers.withLock { $0.count }
}
