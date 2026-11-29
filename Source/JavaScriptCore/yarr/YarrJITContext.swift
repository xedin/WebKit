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

// The compile context and its jump, label and list handles over YarrJITSwiftAssembler. A handle carries its context's
// generation, which the assembler checks when the handle is consumed.
//
// One `~Copyable, ~Escapable` context per entry call holds the entry's assembler, the ops' handle fields and the
// backtracking lists. It is made only by `YarrJITContext.with`, in this file, whose result is Escapable, so nothing
// made in it is returned past it. A stored jump or label is kept encoded for its slot, and a take or read makes a
// handle of it again with the context's generation.
//
// The helpers here are `@inline(__always)`, which the optimizer inlines and -Onone does not; Swift has no other spelling
// that inlines in optimized builds only (rdar://164677765). Inlined in Debug, each copy would keep stack slots of its
// own: below the compile's stack check (opCompileBody), the deepest emission path, compile through
// generateBackReference and matchBackreference, takes about 50 KB this way and would take about 84 KB inlined, against
// the 64 KB reserved zone the check leaves (Options::reservedZoneSize).

typealias YarrJITAssembler = JSC.Yarr.YarrJITSwiftAssembler
private typealias YarrJITJumpBits = JSC.Yarr.YarrJITJumpBits
private typealias YarrJITOffset = JSC.Yarr.YarrJITOffset
typealias YarrJITTableID = JSC.Yarr.YarrJITTableID

/// Where an encoded jump or offset is held: the assembler mixes the slot's id into the encoding.
///
/// `live` for a live handle or a local list, else a field of an op's YarrJITOpHandles, or a list of the context. An id
/// is taken mod 2^16, so two slots whose ids agree are not told apart; the generation catches a value moved to another
/// context regardless.
private enum YarrJITSlot: UInt16 {
    case live = 0
    case jumps = 1
    case zeroLengthMatch = 2
    case reentry = 3
    case returnAddress = 4
    case contentBacktrackEntryLabel = 5
    case laterFailures = 6
    case pendingReturns = 7 // and a backtrack record's data label, moved from there unchanged
    case backtrackLocation = 8
    case abortExecution = 9
    case hitMatchLimit = 10
    case inlinedMatched = 11
    case inlinedFailedMatch = 12
    case stringListLengthMismatches = 13
    case stringListGroupFailures = 14

    // The id of a list of the context, or of the live handles.
    var id: UInt16 { rawValue }

    // The id of this field of the YarrJITOpHandles at `index`.
    @inline(__always)
    func id(ofOp index: Int) -> UInt16 { UInt16(truncatingIfNeeded: index &<< 4) | rawValue }
}

/// The context's own jump lists (BacktrackingState's and InlineTest's), each stored under the slot of the same name.
private enum YarrJITContextList {
    case abortExecution
    case hitMatchLimit
    case inlinedMatched
    case inlinedFailedMatch
    case stringListLengthMismatches
    case stringListGroupFailures

    // @inline(__always): so that the switch folds for the list a caller names.
    @inline(__always)
    var slot: YarrJITSlot {
        switch self {
        case .abortExecution:
            .abortExecution
        case .hitMatchLimit:
            .hitMatchLimit
        case .inlinedMatched:
            .inlinedMatched
        case .inlinedFailedMatch:
            .inlinedFailedMatch
        case .stringListLengthMismatches:
            .stringListLengthMismatches
        case .stringListGroupFailures:
            .stringListGroupFailures
        }
    }
}

/// A jump, linked exactly once; dropping it unlinked traps.
struct YarrJITJump: ~Copyable, ~Escapable {
    fileprivate let bits: YarrJITJumpBits
    fileprivate let generation: UInt64

    @_lifetime(copy context)
    fileprivate init(_ bits: YarrJITJumpBits, _ context: borrowing YarrJITContext) {
        self.bits = bits
        self.generation = context.generation
    }

    fileprivate consuming func release() -> (YarrJITJumpBits, UInt64) {
        let result = (bits, generation)
        discard self
        return result
    }

    deinit { preconditionFailure("a jump was dropped unlinked") }
}

/// A label, read any number of times.
struct YarrJITLabel: ~Escapable {
    fileprivate let offset: YarrJITOffset
    fileprivate let generation: UInt64

    @_lifetime(copy context)
    fileprivate init(_ offset: YarrJITOffset, _ context: borrowing YarrJITContext) {
        self.offset = offset
        self.generation = context.generation
    }
}

/// A data label: the pointer stored at it is patched with a label's address at link time.
struct YarrJITDataLabelPtr: ~Escapable {
    fileprivate let offset: YarrJITOffset
    fileprivate let generation: UInt64

    @_lifetime(copy context)
    fileprivate init(_ offset: YarrJITOffset, _ context: borrowing YarrJITContext) {
        self.offset = offset
        self.generation = context.generation
    }
}

/// A local jump list, bound to its context like a jump, whose jumps are held as a Vector<Jump, 2> holds them
/// (YarrJITStoredJumps).
struct YarrJITJumpList: ~Copyable, ~Escapable {
    fileprivate var storage = YarrJITStoredJumps()
    fileprivate let generation: UInt64

    @_lifetime(copy context)
    fileprivate init(_ context: borrowing YarrJITContext) {
        generation = context.generation
    }

    @_lifetime(self: copy self)
    mutating func append(_ jump: consuming YarrJITJump, _ context: inout YarrJITContext) {
        let (bits, jumpGeneration) = jump.release()
        precondition(jumpGeneration == generation, "a jump of another compile appended to a list")
        context.appendLocal(bits, &storage)
    }

    var isEmpty: Bool { storage.isEmpty }

    fileprivate consuming func release() -> (YarrJITStoredJumps, UInt64) {
        let result = (storage, generation)
        storage.count = 0
        return result
    }

    deinit {
        if !storage.isEmpty {
            preconditionFailure("a jump list was dropped unlinked")
        }
    }
}

@available(*, unavailable)
extension YarrJITJump: Sendable {}
@available(*, unavailable)
extension YarrJITLabel: Sendable {}
@available(*, unavailable)
extension YarrJITDataLabelPtr: Sendable {}
@available(*, unavailable)
extension YarrJITJumpList: Sendable {}
@available(*, unavailable)
extension YarrJITContext: Sendable {}

/// A jump list's jumps (a local list's, a YarrJITOpHandles' and the context's lists').
///
/// Two inline jumps, then a range of the context's jump pool, all of the list's jumps in order once it holds more than
/// two. Trivial, so an op's handles are filled, never retained; only the context reads a range, and a list's range has
/// one owner field.
private struct YarrJITStoredJumps {
    fileprivate var inline = InlineArray<2, YarrJITJumpBits>(repeating: YarrJITJumpBits())
    fileprivate var start: UInt32 = 0
    fileprivate var count: UInt32 = 0

    var isEmpty: Bool { count == 0 }

    @inline(__always)
    fileprivate mutating func append(_ bits: YarrJITJumpBits, _ pool: inout UniqueArray<YarrJITJumpBits>) {
        if count < 2 {
            inline[Int(count)] = bits
        } else {
            moveToPool(bits, &pool)
        }
        count += 1
    }

    // The pool only grows at its end: the third jump moves the inline two there, and a list whose range is no longer
    // at the end is copied to it (the old range is dead and never read again).
    @inline(never)
    private mutating func moveToPool(_ bits: YarrJITJumpBits, _ pool: inout UniqueArray<YarrJITJumpBits>) {
        if count == 2 {
            start = UInt32(pool.count)
            pool.append(inline[0])
            pool.append(inline[1])
        } else if Int(start) + Int(count) != pool.count {
            let oldStart = Int(start)
            start = UInt32(pool.count)
            for index in oldStart..<(oldStart + Int(count)) {
                let moved = pool[index]
                pool.append(moved)
            }
        }
        pool.append(bits)
    }
}

/// The later failures (BacktrackingState's m_laterFailures): segments in append order, each a list moved whole from the
/// slot its jumps were stored under, and read only under that slot's id.
private struct YarrJITLaterFailureSegment {
    fileprivate var jumps: YarrJITStoredJumps
    fileprivate let slot: UInt16
}

/// YarrOp's handle fields, in its order.
private struct YarrJITOpHandles {
    fileprivate var jumps = YarrJITStoredJumps()
    fileprivate var zeroLengthMatch = YarrJITJumpBits()
    fileprivate var reentry = YarrJITOffset()
    fileprivate var returnAddress = YarrJITOffset()
    fileprivate var contentBacktrackEntryLabel = YarrJITOffset()
}

private struct YarrJITBacktrackRecord {
    fileprivate var dataLabel: YarrJITOffset
    fileprivate var backtrackLocation: YarrJITOffset
}

// The context's buffers between compiles: at most `count` sets, each kept at
// count 0 and only while its capacity is at most `bytes` in all, so at most 128 KiB is kept here; any thread's compile
// may take the set another thread's gave. Only count-0 buffers of trivial elements: no generation, slot, live count or
// descriptor. Their elements past count are never read, and a reused buffer's are written before they are. Each
// lock is held for one move; while another thread holds it, take makes new buffers and give frees them, never waiting.
private struct YarrJITContextSpareBuffers: ~Copyable {
    static let count = 2
    static let bytes = 64 * 1024

    var opHandles = UniqueArray<YarrJITOpHandles>()
    var pool = UniqueArray<YarrJITJumpBits>()
    var laterFailures = UniqueArray<YarrJITLaterFailureSegment>()
    var pendingReturns = UniqueArray<YarrJITOffset>()
    var backtrackRecords = UniqueArray<YarrJITBacktrackRecord>()

    static func take() -> YarrJITContextSpareBuffers {
        // The buffers cross the lock alone (each is Sendable; the set is not).
        var opHandles: UniqueArray<YarrJITOpHandles>?
        var pool: UniqueArray<YarrJITJumpBits>?
        var laterFailures: UniqueArray<YarrJITLaterFailureSegment>?
        var pendingReturns: UniqueArray<YarrJITOffset>?
        var backtrackRecords: UniqueArray<YarrJITBacktrackRecord>?
        _ = spareContextBuffers.withLockIfAvailable { sets in
            if !sets.isEmpty {
                let set = sets.removeLast()
                opHandles = Optional(set.opHandles)
                pool = Optional(set.pool)
                laterFailures = Optional(set.laterFailures)
                pendingReturns = Optional(set.pendingReturns)
                backtrackRecords = Optional(set.backtrackRecords)
            }
        }
        return YarrJITContextSpareBuffers(
            opHandles: opHandles.take() ?? UniqueArray(),
            pool: pool.take() ?? UniqueArray(),
            laterFailures: laterFailures.take() ?? UniqueArray(),
            pendingReturns: pendingReturns.take() ?? UniqueArray(),
            backtrackRecords: backtrackRecords.take() ?? UniqueArray()
        )
    }

    consuming func give() {
        opHandles.removeAll()
        pool.removeAll()
        laterFailures.removeAll()
        pendingReturns.removeAll()
        backtrackRecords.removeAll()
        if capacityBytes > Self.bytes {
            return
        }
        var opHandles: UniqueArray<YarrJITOpHandles>? = Optional(opHandles)
        var pool: UniqueArray<YarrJITJumpBits>? = Optional(pool)
        var laterFailures: UniqueArray<YarrJITLaterFailureSegment>? = Optional(laterFailures)
        var pendingReturns: UniqueArray<YarrJITOffset>? = Optional(pendingReturns)
        var backtrackRecords: UniqueArray<YarrJITBacktrackRecord>? = Optional(backtrackRecords)
        _ = spareContextBuffers.withLockIfAvailable { sets in
            if sets.count < Self.count,
                let opHandles = opHandles.take(),
                let pool = pool.take(),
                let laterFailures = laterFailures.take(),
                let pendingReturns = pendingReturns.take(),
                let backtrackRecords = backtrackRecords.take()
            {
                sets.append(
                    YarrJITContextSpareBuffers(
                        opHandles: opHandles,
                        pool: pool,
                        laterFailures: laterFailures,
                        pendingReturns: pendingReturns,
                        backtrackRecords: backtrackRecords
                    )
                )
            }
        }
    }
}

@available(*, unavailable)
extension YarrJITContextSpareBuffers: Sendable {}

private let spareContextBuffers = Mutex<UniqueArray<YarrJITContextSpareBuffers>>(UniqueArray())

extension YarrJITContextSpareBuffers {
    var capacityBytes: Int {
        opHandles.capacity * MemoryLayout<YarrJITOpHandles>.stride
            + pool.capacity * MemoryLayout<YarrJITJumpBits>.stride
            + laterFailures.capacity * MemoryLayout<YarrJITLaterFailureSegment>.stride
            + pendingReturns.capacity * MemoryLayout<YarrJITOffset>.stride
            + backtrackRecords.capacity * MemoryLayout<YarrJITBacktrackRecord>.stride
    }
}

// Frees the context's kept buffer sets (yarrReleaseSpareStorage in YarrByteCompiler.swift).
func releaseSpareContextStorage() {
    spareContextBuffers.withLock { $0 = UniqueArray() }
}

/// The compile context: one per entry call, bound to the entry's assembler.
struct YarrJITContext: ~Copyable, ~Escapable {
    private var assembler: MutableRef<YarrJITAssembler>
    fileprivate let generation: UInt64
    // The five buffers below are taken from spareContextBuffers at the init and given back at the deinit.
    private var opHandles: UniqueArray<YarrJITOpHandles>
    // The lists' jump pool: ranges are reclaimed only at its end, or all at once when no stored jump is live.
    private var pool: UniqueArray<YarrJITJumpBits>
    // Every stored jump not yet linked or taken (opHandles, segments, the lists below): the deinit's dropped-jump
    // check.
    private var storedLive = 0
    // The local lists holding a pool range, which keeps the pool from being reclaimed whole.
    private var pooledLocalLists = 0
    private var laterFailures: UniqueArray<YarrJITLaterFailureSegment>
    private var pendingReturns: UniqueArray<YarrJITOffset>
    // The backtracking state's flag: the code up to here falls through into backtracking (the generator's
    // backtrackingFallthrough), linked or taken with the two lists above.
    var pendingFallthrough = false
    private var backtrackRecords: UniqueArray<YarrJITBacktrackRecord>
    private var abortExecution = YarrJITStoredJumps()
    private var hitMatchLimit = YarrJITStoredJumps()
    private var inlinedMatched = YarrJITStoredJumps()
    private var inlinedFailedMatch = YarrJITStoredJumps()
    private var stringListLengthMismatches = YarrJITStoredJumps()
    private var stringListGroupFailures = YarrJITStoredJumps()
    // The frame's and the cage's rules: each written only by the wrapper that owns it, below. They guard only the code
    // this context emits. Whether the state is borrowed and whether the JIT cage is on are not kept here: the wrappers
    // read the assembler's accessors at every emit. The code size when the context began: the prologue and the cage's
    // entry must be its first instruction.
    private let contextStart: UInt32
    private var frame = Frame.notStarted
    // The last disassembly point marked (markDisassembly*): the points' order is checked here; what
    // bounds the dump's reads stays in YarrJITSwiftDisassembly.h.
    private var lastDisassemblyPoint: YarrJITDisassemblyPoint?

    /// The only way to make a context: scoped to `body`, whose result is Escapable, so no handle, list or context is
    /// returned past it.
    @inline(__always)
    fileprivate static func with<Result>(
        _ assembler: inout YarrJITAssembler,
        ops count: Int,
        _ body: (inout YarrJITContext) -> Result
    ) -> Result {
        var context = YarrJITContext(&assembler, ops: count)
        return body(&context)
    }

    @_lifetime(&assembler)
    private init(_ assembler: inout YarrJITAssembler, ops count: Int) {
        generation = assembler.rawBeginContext()
        contextStart = assembler.codeSize()
        self.assembler = MutableRef(&assembler)
        // Taken after rawBeginContext, so a nested compile traps there before it reaches the store.
        let spare = YarrJITContextSpareBuffers.take()
        opHandles = spare.opHandles
        pool = spare.pool
        laterFailures = spare.laterFailures
        pendingReturns = spare.pendingReturns
        backtrackRecords = spare.backtrackRecords
        // Rebuilt, never revived: every op's handles are written before they are read.
        opHandles.append(addingCount: count) { $0.append(repeating: YarrJITOpHandles(), count: count) }
    }

    // One count stands for every stored jump; the walk only names what was dropped (and, in Debug, agrees with it).
    // The buffers are given back after the checks, so a compile that traps gives nothing, and before rawEndContext.
    deinit {
        assert(storedLiveByWalk() == storedLive, "the stored jump count disagrees with the stored jumps")
        if storedLive != 0 {
            reportDroppedJump()
        }
        YarrJITContextSpareBuffers(
            opHandles: opHandles,
            pool: pool,
            laterFailures: laterFailures,
            pendingReturns: pendingReturns,
            backtrackRecords: backtrackRecords
        )
        .give()
        assembler.value.rawEndContext()
    }

    // A compile past maximumCodeSize stops mid-body, so its stored jumps are never linked and its code is never
    // finalized.
    mutating func discardStoredJumpsOfFailedCompile() {
        for index in opHandles.indices {
            opHandles[index] = YarrJITOpHandles()
        }
        laterFailures.removeAll()
        pendingReturns.removeAll()
        backtrackRecords.removeAll()
        abortExecution = YarrJITStoredJumps()
        hitMatchLimit = YarrJITStoredJumps()
        inlinedMatched = YarrJITStoredJumps()
        inlinedFailedMatch = YarrJITStoredJumps()
        stringListLengthMismatches = YarrJITStoredJumps()
        stringListGroupFailures = YarrJITStoredJumps()
        pool.removeAll()
        storedLive = 0
    }

    private func storedLiveByWalk() -> Int {
        var total = 0
        for index in opHandles.indices {
            total += Int(opHandles[index].jumps.count) + (opHandles[index].zeroLengthMatch.isEmpty() ? 0 : 1)
        }
        for index in laterFailures.indices {
            total += Int(laterFailures[index].jumps.count)
        }
        total += Int(abortExecution.count) + Int(hitMatchLimit.count) + Int(inlinedMatched.count) + Int(inlinedFailedMatch.count)
        total += Int(stringListLengthMismatches.count) + Int(stringListGroupFailures.count)
        return total
    }

    private func reportDroppedJump() -> Never {
        for index in opHandles.indices where !opHandles[index].zeroLengthMatch.isEmpty() {
            preconditionFailure("a stored jump was dropped unlinked")
        }
        for index in opHandles.indices where !opHandles[index].jumps.isEmpty {
            preconditionFailure("a stored jump list was dropped unlinked")
        }
        if !laterFailures.isEmpty {
            preconditionFailure("a later failure was dropped unlinked")
        }
        if !abortExecution.isEmpty {
            preconditionFailure("an abort jump was dropped unlinked")
        }
        if !hitMatchLimit.isEmpty {
            preconditionFailure("a match limit jump was dropped unlinked")
        }
        if !inlinedMatched.isEmpty || !inlinedFailedMatch.isEmpty {
            preconditionFailure("an inlined test's exit jump was dropped unlinked")
        }
        if !stringListLengthMismatches.isEmpty || !stringListGroupFailures.isEmpty {
            preconditionFailure("a string list's jump was dropped unlinked")
        }
        preconditionFailure("a stored jump was dropped unlinked")
    }

    /// Runs `body` on the assembler, for the generated forwarders (YarrJITContextOperations.swift).
    ///
    /// Every member it can reach emits code or returns a fresh value that only `adopt` turns into a handle.
    @inline(__always)
    mutating func emit<Result: ~Copyable>(_ body: (inout YarrJITAssembler) -> Result) -> Result {
        body(&assembler.value)
    }

    var codeSize: UInt32 {
        mutating get { assembler.value.codeSize() }
    }

    // A fresh value adopted after the assembler checks its generation (for the generated forwarders).
    @_lifetime(copy self)
    @inline(__always)
    mutating func adopt(_ jump: consuming JSC.Yarr.YarrJITFreshJump) -> YarrJITJump {
        let bits = assembler.value.rawAdopt(jump)
        return YarrJITJump(bits, self)
    }

    @_lifetime(copy self)
    @inline(__always)
    mutating func adoptDataLabelPtr(_ label: JSC.Yarr.YarrJITFreshDataLabelPtr) -> YarrJITDataLabelPtr {
        let offset = assembler.value.rawAdopt(label)
        return YarrJITDataLabelPtr(offset, self)
    }

    @_lifetime(copy self)
    @inline(__always)
    mutating func label() -> YarrJITLabel {
        if codeSize == contextStart && frame == .notStarted {
            frame = .labelAtStart
        }
        let fresh = assembler.value.label()
        let offset = assembler.value.rawAdopt(fresh)
        return YarrJITLabel(offset, self)
    }

    @_lifetime(copy self)
    func jumpList() -> YarrJITJumpList { YarrJITJumpList(self) }

    // Consumers of live handles: each passes the handle's generation to the assembler's check.
    @inline(__always)
    mutating func link(_ jump: consuming YarrJITJump) {
        let (bits, generation) = jump.release()
        assembler.value.rawLink(bits, YarrJITSlot.live.id, generation)
    }

    @inline(__always)
    mutating func link(_ jump: consuming YarrJITJump, to label: YarrJITLabel) {
        let (bits, generation) = jump.release()
        assembler.value.checkGeneration(label.generation)
        assembler.value.rawLinkTo(bits, YarrJITSlot.live.id, label.offset, generation)
    }

    @inline(__always)
    mutating func patch(_ dataLabel: YarrJITDataLabelPtr, _ label: YarrJITLabel) {
        assembler.value.checkGeneration(label.generation)
        assembler.value.rawPatch(dataLabel.offset, label.offset, dataLabel.generation)
    }

    @inline(__always)
    mutating func link(_ list: consuming YarrJITJumpList) {
        let (storage, generation) = list.release()
        linkLocal(storage, YarrJITSlot.live.id, generation)
    }

    @inline(__always)
    mutating func link(_ list: consuming YarrJITJumpList, to label: YarrJITLabel) {
        let (storage, generation) = list.release()
        assembler.value.checkGeneration(label.generation)
        linkLocal(storage, YarrJITSlot.live.id, to: label.offset, generation)
    }

    // A list's jumps in order: its inline ones, or, once it holds more than two, its pool range, which `pooled` walks.
    // Both closures take the context as a parameter, so neither captures it.
    // Always inlined, so that each caller's closures are too, with no closure context or call.
    @inline(__always)
    private mutating func forEachJump(
        _ jumps: YarrJITStoredJumps,
        pooled: (inout YarrJITContext, YarrJITStoredJumps) -> Void,
        _ body: (inout YarrJITContext, YarrJITJumpBits) -> Void
    ) {
        let count = jumps.count
        if count > 2 {
            pooled(&self, jumps)
        } else if count != 0 {
            body(&self, jumps.inline[0])
            if count == 2 {
                body(&self, jumps.inline[1])
            }
        }
    }

    // The same walk with the pool range read in place.
    // @inline(__always): as above.
    @inline(__always)
    private mutating func forEachJump(_ jumps: YarrJITStoredJumps, _ body: (inout YarrJITContext, YarrJITJumpBits) -> Void) {
        forEachJump(jumps, pooled: { $0.forEachPooledJump($1, body) }, body)
    }

    // A pool range's jumps, read one at a time, so `body` may append to the pool.
    // @inline(__always): as above.
    @inline(__always)
    private mutating func forEachPooledJump(_ jumps: YarrJITStoredJumps, _ body: (inout YarrJITContext, YarrJITJumpBits) -> Void) {
        let start = Int(jumps.start)
        for index in start..<(start + Int(jumps.count)) {
            body(&self, pool[index])
        }
    }

    @inline(__always)
    private mutating func linkLocal(_ storage: YarrJITStoredJumps, _ slot: UInt16, _ generation: UInt64) {
        forEachJump(
            storage,
            pooled: { $0.linkLocalPooled($1, slot, generation) },
            { $0.assembler.value.rawLink($1, slot, generation) }
        )
    }

    @inline(__always)
    private mutating func linkLocal(_ storage: YarrJITStoredJumps, _ slot: UInt16, to label: YarrJITOffset, _ generation: UInt64) {
        forEachJump(
            storage,
            pooled: { $0.linkLocalPooled($1, slot, to: label, generation) },
            { $0.assembler.value.rawLinkTo($1, slot, label, generation) }
        )
    }

    // A local list's pool range, linked one jump at a time through the single-jump consumers: no pointer and count
    // crosses.
    @inline(never)
    private mutating func linkLocalPooled(_ jumps: YarrJITStoredJumps, _ slot: UInt16, _ generation: UInt64) {
        forEachPooledJump(jumps) { $0.assembler.value.rawLink($1, slot, generation) }
        releasedLocal(jumps)
    }

    @inline(never)
    private mutating func linkLocalPooled(_ jumps: YarrJITStoredJumps, _ slot: UInt16, to label: YarrJITOffset, _ generation: UInt64) {
        forEachPooledJump(jumps) { $0.assembler.value.rawLinkTo($1, slot, label, generation) }
        releasedLocal(jumps)
    }

    // A local list's jump: the third moves the list into the pool, as a stored list's does.
    @inline(__always)
    fileprivate mutating func appendLocal(_ bits: YarrJITJumpBits, _ storage: inout YarrJITStoredJumps) {
        if storage.count == 2 {
            pooledLocalLists += 1
        }
        storage.append(bits, &pool)
    }

    // A local list's pool range after its jumps were read: reclaimed as a stored list's is.
    private mutating func releasedLocal(_ jumps: YarrJITStoredJumps) {
        pooledLocalLists -= 1
        reclaim(jumps)
    }

    // Storing: an insert checks the handle's generation and keeps its encoded value, re-signed for its slot; a
    // take or read re-signs it live and rebuilds a handle with this context's generation. A stored jump is counted from
    // its store to its link or take (storedLive, trapping on overflow).
    @inline(__always)
    private mutating func storeJump(_ bits: YarrJITJumpBits, _ jumpGeneration: UInt64, _ slot: UInt16) -> YarrJITJumpBits {
        storedLive += 1
        return assembler.value.rawStore(bits, jumpGeneration, slot)
    }

    // A pool range is reclaimed when it is at the pool's end, or with the whole pool once no stored jump is live; never
    // reused from the middle. The list that owned it was reset before it was read.
    @inline(__always)
    private mutating func consumed(_ jumps: YarrJITStoredJumps) {
        storedLive -= Int(jumps.count)
        reclaim(jumps)
    }

    @inline(__always)
    private mutating func reclaim(_ jumps: YarrJITStoredJumps) {
        if storedLive == 0 && pooledLocalLists == 0 {
            pool.removeAll()
        } else if jumps.count > 2 && Int(jumps.start) + Int(jumps.count) == pool.count {
            pool.removeLast(Int(jumps.count))
        }
    }

    @inline(__always)
    private mutating func linkStored(_ jumps: YarrJITStoredJumps, _ slot: UInt16) {
        forEachJump(
            jumps,
            pooled: { $0.linkStoredPooled($1, slot) },
            { $0.assembler.value.rawLink($1, slot, $0.generation) }
        )
        consumed(jumps)
    }

    @inline(__always)
    private mutating func linkStored(_ jumps: YarrJITStoredJumps, _ slot: UInt16, to label: YarrJITOffset) {
        forEachJump(
            jumps,
            pooled: { $0.linkStoredPooled($1, slot, to: label) },
            { $0.assembler.value.rawLinkTo($1, slot, label, $0.generation) }
        )
        consumed(jumps)
    }

    // A stored list's pool range, linked one jump at a time through the single-jump consumers: no pointer and count
    // crosses.
    @inline(never)
    private mutating func linkStoredPooled(_ jumps: YarrJITStoredJumps, _ slot: UInt16) {
        forEachPooledJump(jumps) { $0.assembler.value.rawLink($1, slot, $0.generation) }
    }

    @inline(never)
    private mutating func linkStoredPooled(_ jumps: YarrJITStoredJumps, _ slot: UInt16, to label: YarrJITOffset) {
        forEachPooledJump(jumps) { $0.assembler.value.rawLinkTo($1, slot, label, $0.generation) }
    }

    // A stored list's jumps re-signed live, in order, into a local list (takeBacktracksToJumpList's form).
    private mutating func takeStored(_ jumps: YarrJITStoredJumps, _ slot: UInt16, into list: inout YarrJITStoredJumps) {
        forEachJump(jumps) { $0.appendLocal($0.assembler.value.rawTake($1, slot), &list) }
        consumed(jumps)
    }

    // A stored list's jumps moved into an op's handles, re-signed for their slot: still stored, so storedLive is
    // unchanged.
    private mutating func moveStored(_ jumps: YarrJITStoredJumps, _ slot: UInt16, intoOp index: Int) {
        let rowSlot = YarrJITSlot.jumps.id(ofOp: index)
        forEachJump(jumps) { context, bits in
            let live = context.assembler.value.rawTake(bits, slot)
            context.opHandles[index].jumps.append(context.assembler.value.rawStore(live, context.generation, rowSlot), &context.pool)
        }
    }

    @inline(__always)
    mutating func append(op index: Int, _ jump: consuming YarrJITJump) {
        let (bits, jumpGeneration) = jump.release()
        let stored = storeJump(bits, jumpGeneration, YarrJITSlot.jumps.id(ofOp: index))
        opHandles[index].jumps.append(stored, &pool)
    }

    // Linked in place; the op's jumps are emptied before they are read.
    @inline(__always)
    mutating func linkJumps(op index: Int) {
        let jumps = opHandles[index].jumps
        opHandles[index].jumps = YarrJITStoredJumps()
        linkStored(jumps, YarrJITSlot.jumps.id(ofOp: index))
    }

    @inline(__always)
    mutating func linkJumps(op index: Int, to label: YarrJITLabel) {
        assembler.value.checkGeneration(label.generation)
        let jumps = opHandles[index].jumps
        opHandles[index].jumps = YarrJITStoredJumps()
        linkStored(jumps, YarrJITSlot.jumps.id(ofOp: index), to: label.offset)
    }

    @inline(__always)
    mutating func setJump(op index: Int, _ jump: consuming YarrJITJump) {
        let (bits, jumpGeneration) = jump.release()
        precondition(opHandles[index].zeroLengthMatch.isEmpty(), "a stored jump overwritten")
        opHandles[index].zeroLengthMatch = storeJump(bits, jumpGeneration, YarrJITSlot.zeroLengthMatch.id(ofOp: index))
    }

    @_lifetime(copy self)
    @inline(__always)
    mutating func takeJump(op index: Int) -> YarrJITJump {
        let bits = opHandles[index].zeroLengthMatch
        precondition(!bits.isEmpty(), "take of an empty jump slot")
        opHandles[index].zeroLengthMatch = YarrJITJumpBits()
        storedLive -= 1
        return YarrJITJump(assembler.value.rawTake(bits, YarrJITSlot.zeroLengthMatch.id(ofOp: index)), self)
    }

    @inline(__always)
    fileprivate mutating func linkJump(op index: Int) { link(takeJump(op: index)) }

    @inline(__always)
    mutating func setReentry(op index: Int, _ label: YarrJITLabel) {
        opHandles[index].reentry = assembler.value.rawStore(label.offset, label.generation, YarrJITSlot.reentry.id(ofOp: index))
    }

    @_lifetime(copy self)
    @inline(__always)
    mutating func reentry(op index: Int) -> YarrJITLabel {
        let offset = opHandles[index].reentry
        precondition(!offset.isEmpty(), "read of an empty label slot")
        return YarrJITLabel(assembler.value.rawTake(offset, YarrJITSlot.reentry.id(ofOp: index)), self)
    }

    // A single later failure goes in a segment of the laterFailures slot: the last one if it is that slot's.
    mutating func appendLaterFailure(_ jump: consuming YarrJITJump) {
        let (bits, jumpGeneration) = jump.release()
        let stored = storeJump(bits, jumpGeneration, YarrJITSlot.laterFailures.id)
        let last = laterFailures.count - 1
        if last >= 0 && laterFailures[last].slot == YarrJITSlot.laterFailures.id {
            laterFailures[last].jumps.append(stored, &pool)
        } else {
            var jumps = YarrJITStoredJumps()
            jumps.append(stored, &pool)
            laterFailures.append(YarrJITLaterFailureSegment(jumps: jumps, slot: YarrJITSlot.laterFailures.id))
        }
    }

    // The segments are taken out before they are read, linked in append order, and their capacity kept.
    mutating func linkLaterFailures() {
        consumeLaterFailures { $0.linkStored($1.jumps, $1.slot) }
    }

    // The later failures' segments in append order, with the buffer moved out while `body` runs and given back empty.
    // Always inlined, so that each caller's closure is too, with no closure context or call.
    @inline(__always)
    private mutating func consumeLaterFailures(_ body: (inout YarrJITContext, YarrJITLaterFailureSegment) -> Void) {
        var segments = UniqueArray<YarrJITLaterFailureSegment>()
        swap(&segments, &laterFailures)
        for index in segments.indices {
            body(&self, segments[index])
        }
        segments.removeAll()
        swap(&segments, &laterFailures)
    }

    mutating func appendPendingReturn(_ dataLabel: YarrJITDataLabelPtr) {
        pendingReturns.append(assembler.value.rawStore(dataLabel.offset, dataLabel.generation, YarrJITSlot.pendingReturns.id))
    }

    mutating func linkPendingReturns(to label: YarrJITLabel) {
        let backtrackLocation = assembler.value.rawStore(label.offset, label.generation, YarrJITSlot.backtrackLocation.id)
        for index in pendingReturns.indices {
            backtrackRecords.append(YarrJITBacktrackRecord(dataLabel: pendingReturns[index], backtrackLocation: backtrackLocation))
        }
        pendingReturns.removeAll()
    }

    var hasPendingReturns: Bool { !pendingReturns.isEmpty }

    // The backtracking state's lists beyond the above, for the terms: appending a local list, linking the
    // later failures and taking them into a list, and an op's jumps filled from a local list.
    mutating func append(op index: Int, _ list: consuming YarrJITJumpList) {
        let (storage, listGeneration) = list.release()
        precondition(listGeneration == generation, "a list of another compile")
        let slot = YarrJITSlot.jumps.id(ofOp: index)
        forEachJump(storage) { context, bits in
            let stored = context.storeJump(bits, listGeneration, slot)
            context.opHandles[index].jumps.append(stored, &context.pool)
        }
        if storage.count > 2 {
            releasedLocal(storage)
        }
    }

    // The op's jumps move to the later failures whole, as one segment that keeps
    // the slot they were signed under; the row is emptied first, and an empty row adds no segment. Emptying sets the
    // count alone: a list reads its inline slots and its pool range only below its count, and `start` is rewritten by
    // the append that next makes the count 3.
    mutating func appendLaterFailures(op index: Int) {
        guard !opHandles[index].jumps.isEmpty else {
            return
        }
        let jumps = opHandles[index].jumps
        opHandles[index].jumps.count = 0
        laterFailures.append(YarrJITLaterFailureSegment(jumps: jumps, slot: YarrJITSlot.jumps.id(ofOp: index)))
    }

    mutating func linkLaterFailures(to label: YarrJITLabel) {
        assembler.value.checkGeneration(label.generation)
        let offset = label.offset
        consumeLaterFailures { $0.linkStored($1.jumps, $1.slot, to: offset) }
    }

    mutating func takeLaterFailures(into list: inout YarrJITJumpList) {
        precondition(list.generation == generation, "a list of another compile")
        consumeLaterFailures { $0.takeStored($1.jumps, $1.slot, into: &list.storage) }
    }

    var hasLaterFailures: Bool { !laterFailures.isEmpty }

    // For the parentheses: an op's return address and content backtrack entry, the zero-length match jump's
    // presence, the abort jumps, and the data labels' links.
    func hasJump(op index: Int) -> Bool { !opHandles[index].zeroLengthMatch.isEmpty() }

    @inline(__always)
    mutating func setReturnAddress(op index: Int, _ dataLabel: YarrJITDataLabelPtr) {
        opHandles[index].returnAddress = assembler.value.rawStore(
            dataLabel.offset,
            dataLabel.generation,
            YarrJITSlot.returnAddress.id(ofOp: index)
        )
    }

    // Queues the op's return address to be linked to the next backtrack label.
    mutating func appendPendingReturn(op index: Int) {
        let offset = opHandles[index].returnAddress
        precondition(!offset.isEmpty(), "read of an empty data label slot")
        let live = assembler.value.rawTake(offset, YarrJITSlot.returnAddress.id(ofOp: index))
        pendingReturns.append(assembler.value.rawStore(live, generation, YarrJITSlot.pendingReturns.id))
    }

    @inline(__always)
    mutating func setContentBacktrackEntryLabel(op index: Int, _ label: YarrJITLabel) {
        opHandles[index].contentBacktrackEntryLabel = assembler.value.rawStore(
            label.offset,
            label.generation,
            YarrJITSlot.contentBacktrackEntryLabel.id(ofOp: index)
        )
    }

    // m_contentBacktrackEntryLabel, read where the generated code jumps to it (ParenthesesSubpatternBegin's backtrack).
    @_lifetime(copy self)
    @inline(__always)
    mutating func contentBacktrackEntryLabel(op index: Int) -> YarrJITLabel {
        let offset = opHandles[index].contentBacktrackEntryLabel
        precondition(!offset.isEmpty(), "read of an empty label slot")
        return YarrJITLabel(assembler.value.rawTake(offset, YarrJITSlot.contentBacktrackEntryLabel.id(ofOp: index)), self)
    }

    mutating func appendAbortExecution(_ jump: consuming YarrJITJump) { append(jump, to: .abortExecution) }

    var hasAbortExecution: Bool { has(.abortExecution) }

    mutating func linkAbortExecution() { link(.abortExecution) }

    // m_hitMatchLimit: filled by allocateParenContext, linked by generateJITFailReturn.
    mutating func appendHitMatchLimit(_ jump: consuming YarrJITJump) { append(jump, to: .hitMatchLimit) }

    var hasHitMatchLimit: Bool { has(.hitMatchLimit) }

    mutating func linkHitMatchLimit() { link(.hitMatchLimit) }

    // m_stringListLengthMismatches and m_stringListGroupFailures: filled and linked by the string list alternatives'
    // generate, or moved into an alternative's op jumps (`op.m_jumps.append(list); list.clear()`).
    var hasStringListLengthMismatches: Bool { has(.stringListLengthMismatches) }

    var hasStringListGroupFailures: Bool { has(.stringListGroupFailures) }

    mutating func appendStringListLengthMismatch(_ jump: consuming YarrJITJump) {
        append(jump, to: .stringListLengthMismatches)
    }

    mutating func appendStringListGroupFailure(_ jump: consuming YarrJITJump) { append(jump, to: .stringListGroupFailures) }

    mutating func linkStringListLengthMismatches() { link(.stringListLengthMismatches) }

    mutating func moveStringListLengthMismatches(intoOp index: Int) { move(.stringListLengthMismatches, intoOp: index) }

    mutating func moveStringListGroupFailures(intoOp index: Int) { move(.stringListGroupFailures, intoOp: index) }

    // InlineTest's m_inlinedMatched and m_inlinedFailedMatch: the returns of an inlined test jump to the end of its
    // code, where both lists are linked.
    mutating func appendInlinedMatched(_ jump: consuming YarrJITJump) { append(jump, to: .inlinedMatched) }

    mutating func appendInlinedFailedMatch(_ jump: consuming YarrJITJump) { append(jump, to: .inlinedFailedMatch) }

    mutating func linkInlinedMatched() { link(.inlinedMatched) }

    mutating func linkInlinedFailedMatch() { link(.inlinedFailedMatch) }

    // The members above, once for every list. Each switch is on a list its caller names, so it folds away.
    // @inline(__always): so that each caller's switch folds to the one stored property it names, as the member written
    // out for that list did.
    @inline(__always)
    private mutating func append(_ jump: consuming YarrJITJump, to list: YarrJITContextList) {
        let (bits, jumpGeneration) = jump.release()
        let stored = storeJump(bits, jumpGeneration, list.slot.id)
        // Each case names its own property, since a list and the pool cannot be borrowed through one accessor at once.
        switch list {
        case .abortExecution:
            abortExecution.append(stored, &pool)
        case .hitMatchLimit:
            hitMatchLimit.append(stored, &pool)
        case .inlinedMatched:
            inlinedMatched.append(stored, &pool)
        case .inlinedFailedMatch:
            inlinedFailedMatch.append(stored, &pool)
        case .stringListLengthMismatches:
            stringListLengthMismatches.append(stored, &pool)
        case .stringListGroupFailures:
            stringListGroupFailures.append(stored, &pool)
        }
    }

    // @inline(__always): as for append(_:to:).
    @inline(__always)
    private func jumps(in list: YarrJITContextList) -> YarrJITStoredJumps {
        switch list {
        case .abortExecution:
            abortExecution
        case .hitMatchLimit:
            hitMatchLimit
        case .inlinedMatched:
            inlinedMatched
        case .inlinedFailedMatch:
            inlinedFailedMatch
        case .stringListLengthMismatches:
            stringListLengthMismatches
        case .stringListGroupFailures:
            stringListGroupFailures
        }
    }

    // The list's jumps, with the list emptied before they are read.
    // @inline(__always): as for append(_:to:).
    @inline(__always)
    private mutating func take(_ list: YarrJITContextList) -> YarrJITStoredJumps {
        let taken = jumps(in: list)
        switch list {
        case .abortExecution:
            abortExecution = YarrJITStoredJumps()
        case .hitMatchLimit:
            hitMatchLimit = YarrJITStoredJumps()
        case .inlinedMatched:
            inlinedMatched = YarrJITStoredJumps()
        case .inlinedFailedMatch:
            inlinedFailedMatch = YarrJITStoredJumps()
        case .stringListLengthMismatches:
            stringListLengthMismatches = YarrJITStoredJumps()
        case .stringListGroupFailures:
            stringListGroupFailures = YarrJITStoredJumps()
        }
        return taken
    }

    // @inline(__always): as for append(_:to:).
    @inline(__always)
    private func has(_ list: YarrJITContextList) -> Bool { !jumps(in: list).isEmpty }

    // @inline(__always): as for append(_:to:).
    @inline(__always)
    private mutating func link(_ list: YarrJITContextList) { linkStored(take(list), list.slot.id) }

    // @inline(__always): as for append(_:to:).
    @inline(__always)
    private mutating func move(_ list: YarrJITContextList, intoOp index: Int) {
        moveStored(take(list), list.slot.id, intoOp: index)
    }

    // Each record's data label is authenticated with the slot it was stored under (pendingReturns, moved from there
    // unchanged) and its location with backtrackLocation, at this context's generation.
    mutating func linkBacktrackRecords() {
        precondition(pendingReturns.isEmpty, "a return address was left pending")
        for index in backtrackRecords.indices {
            let record = backtrackRecords[index]
            let dataLabel = assembler.value.rawTake(record.dataLabel, YarrJITSlot.pendingReturns.id)
            let location = assembler.value.rawTake(record.backtrackLocation, YarrJITSlot.backtrackLocation.id)
            assembler.value.rawPatch(dataLabel, location, generation)
        }
        backtrackRecords.removeAll()
    }
}

// The assembler's private members (SWIFT_PRIVATE_FILEID in YarrJITSwiftAssembler.h): reachable only from this file, and
// called only by the context above, after it consumes a move-only handle or checks a live one.
extension YarrJITAssembler {
    @inline(__always)
    fileprivate mutating func rawBeginContext() -> UInt64 { beginContext() }
    @inline(__always)
    fileprivate func rawEndContext() { endContext() }
    @inline(__always)
    fileprivate mutating func rawAdopt(_ jump: consuming JSC.Yarr.YarrJITFreshJump) -> YarrJITJumpBits { adopt(jump) }
    @inline(__always)
    fileprivate mutating func rawAdopt(_ label: JSC.Yarr.YarrJITFreshLabel) -> YarrJITOffset { adopt(label) }
    @inline(__always)
    fileprivate mutating func rawAdopt(_ label: JSC.Yarr.YarrJITFreshDataLabelPtr) -> YarrJITOffset { adopt(label) }
    @inline(__always)
    fileprivate mutating func rawLink(_ bits: YarrJITJumpBits, _ slot: UInt16, _ generation: UInt64) { link(bits, slot, generation) }
    @inline(__always)
    fileprivate mutating func rawLinkTo(_ bits: YarrJITJumpBits, _ slot: UInt16, _ label: YarrJITOffset, _ generation: UInt64) {
        linkTo(bits, slot, label, generation)
    }
    @inline(__always)
    fileprivate mutating func rawPatch(_ dataLabel: YarrJITOffset, _ label: YarrJITOffset, _ generation: UInt64) {
        patch(dataLabel, label, generation)
    }
    // Insert (generation checked) and take: the value re-signed for its new slot.
    @inline(__always)
    fileprivate func rawStore(_ bits: YarrJITJumpBits, _ generation: UInt64, _ slot: UInt16) -> YarrJITJumpBits {
        store(bits, generation, slot)
    }
    @inline(__always)
    fileprivate func rawStore(_ offset: YarrJITOffset, _ generation: UInt64, _ slot: UInt16) -> YarrJITOffset {
        store(offset, generation, slot)
    }
    @inline(__always)
    fileprivate func rawTake(_ bits: YarrJITJumpBits, _ slot: UInt16) -> YarrJITJumpBits { take(bits, slot) }
    @inline(__always)
    fileprivate func rawTake(_ offset: YarrJITOffset, _ slot: UInt16) -> YarrJITOffset { take(offset, slot) }
    // The table and thunk members: each emits one instruction whose address the assembler resolves from a name.
    @inline(__always)
    fileprivate mutating func rawBranchTest8SharedCharacterClassTable(
        _ condition: YarrJITResultCondition,
        _ sharedCharacterClass: UInt32,
        _ character: YarrJITGPR
    ) -> JSC.Yarr.YarrJITFreshJump {
        branchTest8SharedCharacterClassTable(condition.operand, sharedCharacterClass, character.operand)
    }
    @inline(__always)
    fileprivate mutating func rawLoad16Latin1CanonicalizationTable(_ character: YarrJITGPR, _ destination: YarrJITGPR) {
        load16Latin1CanonicalizationTable(character.operand, destination.operand)
    }
    @inline(__always)
    fileprivate mutating func rawNearCallTryReadUnicodeCharSlowThunk() { nearCallTryReadUnicodeCharSlowThunk() }
    @inline(__always)
    fileprivate mutating func rawNearCallAreCanonicallyEquivalentThunk() { nearCallAreCanonicallyEquivalentThunk() }
    // The code block's and Boyer-Moore data's tables: each emitting member names a table by the id a (public) adder
    // issued.
    @inline(__always)
    fileprivate mutating func rawBranchTest8Table(
        _ condition: YarrJITResultCondition,
        _ latin1Table: YarrJITTableID,
        _ character: YarrJITGPR
    ) -> JSC.Yarr.YarrJITFreshJump {
        branchTest8Table(condition.operand, latin1Table, character.operand)
    }
    @inline(__always)
    fileprivate mutating func rawBranchBitTableIndexAboveLimit(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) -> JSC.Yarr.YarrJITFreshJump
    {
        branchBitTableIndexAboveLimit(index.operand, bitTable)
    }
    @inline(__always)
    fileprivate mutating func rawLoad16BitTableWordIndex(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) {
        load16BitTableWordIndex(bitTable, index.operand, index.operand)
    }
    @inline(__always)
    fileprivate mutating func rawLoad64BitTableWord(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) {
        load64BitTableWord(bitTable, index.operand, index.operand)
    }
    @inline(__always)
    fileprivate mutating func rawMoveTableAddress(_ boyerMooreBitmap: YarrJITTableID, _ destination: YarrJITGPR) {
        moveTableAddress(boyerMooreBitmap, destination.operand)
    }
    // Read at every emit by the frame and cage wrappers: Options::useJITCage() on ARM64E, false
    // elsewhere; whether the state is borrowed for an inlined test.
    @inline(__always)
    fileprivate func rawUseJITCage() -> Bool { useJITCage() }
    @inline(__always)
    fileprivate func rawIsBorrowed() -> Bool { isBorrowed() }
    // The frame and the cage: raw emitters, each called only by its wrapper below, which checks the frame's rules.
    @inline(__always)
    fileprivate mutating func rawEmitFunctionPrologueSavingLinkRegister(_ calleeSaveMask: UInt32) {
        emitFunctionPrologueSavingLinkRegister(calleeSaveMask)
    }
    @inline(__always)
    fileprivate mutating func rawEmitFunctionEpilogueAndReturn() { emitFunctionEpilogueAndReturn() }
    @inline(__always)
    fileprivate mutating func rawReturnWithoutFrame() { returnWithoutFrame() }
    // The JIT cage's entry and return, and the disassembler's points.
    @inline(__always)
    fileprivate mutating func rawEnterJITCage(_ calleeSaveMask: UInt32) { enterJITCage(calleeSaveMask) }
    @inline(__always)
    fileprivate mutating func rawReturnThroughJITCage() { returnThroughJITCage() }
    @inline(__always)
    fileprivate mutating func rawMarkDisassembly(_ point: UInt8, _ opIndex: UInt32, _ text: std.string, _ indentDelta: Int8) {
        markDisassembly(point, opIndex, text, indentDelta)
    }
    @inline(__always)
    fileprivate func rawLogVerboseCompilation(_ text: std.string) { logVerboseCompilation(text) }
    // Options::traceRegExpJITExecution()'s probe.
    @inline(__always)
    fileprivate mutating func rawTraceExecution(_ opIndex: UInt32, _ text: std.string, _ index: YarrJITGPR) {
        traceExecution(opIndex, text, index.operand)
    }
}

// MARK: - The tables and thunks

// The process-wide tables and VM thunks the generated code holds the address of. Each member names the table or thunk,
// never an address: the assembler resolves it and emits the instruction. Each takes only a register, a
// condition and an enum, so no value it computes becomes an address.
extension YarrJITContext {
    // branchTest8(condition, ExtendedAddress(character, the shared class's BMP table)) (matchCharacterClassTable).
    @_lifetime(copy self)
    mutating func branchTest8SharedCharacterClassTable(
        _ condition: YarrJITResultCondition,
        _ table: SharedCharacterClass,
        _ character: YarrJITGPR
    ) -> YarrJITJump {
        let fresh = assembler.value.rawBranchTest8SharedCharacterClassTable(condition, table.cxxClass.rawValue, character)
        return adopt(fresh)
    }

    // load16(ExtendedAddress(character, &latin1CanonicalizationTable), destination) (matchBackreference).
    mutating func load16Latin1CanonicalizationTable(_ character: YarrJITGPR, _ destination: YarrJITGPR) {
        assembler.value.rawLoad16Latin1CanonicalizationTable(character, destination)
    }

    // nearCallThunk of the VM's tryReadUnicodeChar slow thunk (tryReadUnicodeCharImpl). A thunk call overwrites the
    // link register, so it is emitted only in a frame that saved it.
    mutating func nearCallTryReadUnicodeCharSlowThunk() {
        precondition(frameSaved, "a thunk call needs the frame that saved the link register")
        assembler.value.rawNearCallTryReadUnicodeCharSlowThunk()
    }

    // nearCallThunk of the VM's areCanonicallyEquivalent thunk (matchBackreference).
    mutating func nearCallAreCanonicallyEquivalentThunk() {
        precondition(frameSaved, "a thunk call needs the frame that saved the link register")
        assembler.value.rawNearCallAreCanonicallyEquivalentThunk()
    }

    // Options::verboseRegExpCompilation()'s lines logged so far, through the assembler's dataLog; `text` is emptied.
    // Out of line, so a caller keeps only the option's test.
    @inline(never)
    mutating func logVerboseCompilation(_ text: inout String) {
        if text.isEmpty {
            return
        }
        assembler.value.rawLogVerboseCompilation(std.string(text))
        text = ""
    }
}

// MARK: - The code block's tables

// The tables the generated code holds the address of that belong to the compile's code block or Boyer-Moore data:
// the Latin-1 class tables, the CharacterClassBitTables and the Boyer-Moore bitmaps. The generator computes a table's
// contents from the pattern and hands them over as a Span (the assembler's adders are public); the assembler keeps a
// copy and returns its id, which names that copy, never an address.
extension YarrJITContext {
    // m_boyerMooreData->addLatin1Table(table) (matchCharacterClassMatchesAndRanges).
    mutating func addLatin1Table(_ table: Span<UInt8>) -> YarrJITTableID {
        assembler.value.addLatin1Table(table)
    }

    // m_codeBlock->addCharacterClassBitTable() (bitTableFor): nil with no code block, as for an inlined test.
    mutating func addCharacterClassBitTable(_ table: CharacterClassBitTable) -> YarrJITTableID? {
        let id = assembler.value.addCharacterClassBitTable(table.wordIndices.span, table.words.span)
        return id.isEmpty() ? nil : id
    }

    // getBoyerMooreBitmap(map): a map an earlier compile saved into the code block, or one of this compile's. The map's
    // two words, as BoyerMooreBitmap::Map holds them.
    mutating func boyerMooreBitmap(_ word0: UInt64, _ word1: UInt64) -> YarrJITTableID {
        assembler.value.boyerMooreBitmap(word0, word1)
    }

    // branchTest8(condition, ExtendedAddress(character, the Latin-1 table)).
    @_lifetime(copy self)
    mutating func branchTest8Table(
        _ condition: YarrJITResultCondition,
        _ latin1Table: YarrJITTableID,
        _ character: YarrJITGPR
    ) -> YarrJITJump {
        let fresh = assembler.value.rawBranchTest8Table(condition, latin1Table, character)
        return adopt(fresh)
    }

    // branch32(AboveOrEqual, index, Imm32(bitTable.limit() >> CharacterClassBitTable::wordShift))
    // (matchCharacterClassBitTable): the bound is the stored table's, so it always matches the id the loads take.
    @_lifetime(copy self)
    mutating func branchBitTableIndexAboveLimit(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) -> YarrJITJump {
        let fresh = assembler.value.rawBranchBitTableIndexAboveLimit(bitTable, index)
        return adopt(fresh)
    }

    // load16(ExtendedAddress(index, bitTable.wordIndices().data()), index) (matchCharacterClassBitTable).
    mutating func load16BitTableWordIndex(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) {
        assembler.value.rawLoad16BitTableWordIndex(bitTable, index)
    }

    // load64(ExtendedAddress(index, bitTable.words().data()), index) (matchCharacterClassBitTable).
    mutating func load64BitTableWord(_ bitTable: YarrJITTableID, _ index: YarrJITGPR) {
        assembler.value.rawLoad64BitTableWord(bitTable, index)
    }

    // move(TrustedImmPtr(the bitmap's words), destination) (generateBoyerMooreScalarLoop).
    mutating func moveTableAddress(_ boyerMooreBitmap: YarrJITTableID, _ destination: YarrJITGPR) {
        assembler.value.rawMoveTableAddress(boyerMooreBitmap, destination)
    }
}

// MARK: - The frame

// generateEnter's emitFunctionPrologue and generateReturn's emitFunctionEpilogue and ret. The thunk calls above
// overwrite the link register, so the assembler emits them only after this context's prologue saved it: the prologue
// must be the context's first instruction, and a thunk call or an epilogue without it traps. The epilogue and ret are
// one member, so nothing is emitted between them.
extension YarrJITContext {
    // With generateEnter's callee saves (calleeSaveRegisters as a mask; none on ARM64): subPtr(callFrameRegister, their
    // stack size, stackPointerRegister) and emitSaveCalleeSavesFor, in the same member, so nothing is emitted between
    // the prologue and them. The assembler keeps the list; the return members restore it. The prologue must be the
    // context's first instruction and its only prologue, with no label at its address; never on a borrowed state (an
    // inlined test's code goes on into the caller's) nor under the cage, whose thunk does it.
    mutating func emitFunctionPrologue(savingCalleeSaves calleeSaveMask: UInt32) {
        precondition(!assembler.value.rawIsBorrowed(), "no frame on a borrowed assembler")
        precondition(!assembler.value.rawUseJITCage(), "the JIT cage's code enters through enterJITCage")
        checkFrameStart()
        assembler.value.rawEmitFunctionPrologueSavingLinkRegister(calleeSaveMask)
        frame = .prologue
    }

    // Pops only the frame the prologue pushed: the cage pushed none of this code's.
    mutating func emitFunctionEpilogueAndReturn() {
        precondition(!assembler.value.rawIsBorrowed(), "no return on a borrowed assembler")
        precondition(frame == .prologue, "an epilogue needs this context's prologue")
        assembler.value.rawEmitFunctionEpilogueAndReturn()
    }

    // ret with no frame, after tagReturnAddress.
    mutating func returnWithoutFrame() {
        precondition(!assembler.value.rawIsBorrowed(), "no return on a borrowed assembler")
        precondition(!assembler.value.rawUseJITCage(), "the JIT cage's code returns through returnThroughJITCage")
        precondition(!frameSaved, "a frameless return after a prologue")
        assembler.value.rawReturnWithoutFrame()
    }

    // generateEnter under Options::useJITCage(): the cage's thunk does the prologue, so nothing is emitted, and the
    // thunk calls may follow, as after emitFunctionPrologue.
    mutating func enterJITCage(savingCalleeSaves calleeSaveMask: UInt32) {
        precondition(!assembler.value.rawIsBorrowed(), "no frame on a borrowed assembler")
        precondition(assembler.value.rawUseJITCage(), "enterJITCage without the JIT cage")
        checkFrameStart()
        assembler.value.rawEnterJITCage(calleeSaveMask)
        frame = .jitCage
    }

    // generateReturn under Options::useJITCage(): the callee saves restored, then farJump(vmEntryToYarrJITAfter).
    mutating func returnThroughJITCage() {
        precondition(!assembler.value.rawIsBorrowed(), "no return on a borrowed assembler")
        precondition(frame == .jitCage, "returnThroughJITCage without enterJITCage")
        assembler.value.rawReturnThroughJITCage()
    }

    // Options::useJITCage() on ARM64E, read from the assembler at each use, never kept.
    var useJITCage: Bool {
        mutating get { assembler.value.rawUseJITCage() }
    }

    // Where the context is in its frame's life, which only the wrappers above change.
    fileprivate enum Frame {
        // Nothing yet.
        case notStarted
        // A label was taken at contextStart (label(), the one adopter of a fresh label): no prologue may follow it.
        case labelAtStart
        // The prologue saved the link register: the thunk calls and the epilogue need it.
        case prologue
        // enterJITCage ran and the cage's thunk saved the link register: returnThroughJITCage, not the epilogue,
        // returns.
        case jitCage
    }

    private var frameSaved: Bool { frame == .prologue || frame == .jitCage }

    private mutating func checkFrameStart() {
        precondition(!frameSaved, "a second prologue")
        precondition(codeSize == contextStart, "the prologue must be the context's first instruction")
        precondition(frame != .labelAtStart, "a label at the prologue's address")
    }
}

// MARK: - The disassembler

/// YarrJITSwiftDisassembly::Point (YarrJITSwiftDisassembly.h, static_asserted in YarrJITSwiftAssembler.cpp); the
/// assembler takes each label itself.
enum YarrJITDisassemblyPoint: UInt8 {
    case startOfCode = 0
    case forGenerate = 1
    case forBacktrack = 2
    case endOfGenerate = 3
    case endOfBacktrack = 4
    case endOfCode = 5
    case comment = 6
}

extension YarrJITContext {
    // m_disassembler->setStartOfCode(m_jit.label()), with the op list's size, which sizes the adapter, and the text of
    // its variant().
    mutating func markDisassemblyStartOfCode(opCount: Int, variant: String) {
        precondition(lastDisassemblyPoint == nil, "StartOfCode is the first disassembly point, once")
        lastDisassemblyPoint = .startOfCode
        assembler.value.rawMarkDisassembly(YarrJITDisassemblyPoint.startOfCode.rawValue, UInt32(opCount), std.string(variant), 0)
    }

    // m_disassembler->setEndOfGenerate(m_jit.label()) and the other end points. Out of line, so compile keeps one
    // call per point.
    @inline(never)
    mutating func markDisassembly(_ point: YarrJITDisassemblyPoint) {
        precondition(point == .endOfGenerate || point == .endOfBacktrack || point == .endOfCode)
        orderDisassemblyPoint(point)
        assembler.value.rawMarkDisassembly(point.rawValue, 0, std.string(), 0)
    }

    // m_disassembler->setForGenerate(opIndex, m_jit.label()) or setForBacktrack: with the line the adapter's dumpFor
    // prints for the op and its indent change (YarrPatternModel.disassemblyLine).
    mutating func markDisassembly(
        _ point: YarrJITDisassemblyPoint,
        _ opIndex: Int,
        _ line: (bytes: [UInt8], indentDelta: Int8)
    ) {
        precondition(point == .forGenerate || point == .forBacktrack)
        orderDisassemblyPoint(point)
        var text = std.string()
        for byte in line.bytes {
            text.push_back(CChar(bitPattern: byte))
        }
        assembler.value.rawMarkDisassembly(point.rawValue, UInt32(opIndex), text, line.indentDelta)
    }

    // JIT_COMMENT's comment() (AbstractMacroAssembler.h), before EndOfCode: the assembler records `text` here, for
    // the RegExp's dump or that of the DFG or FTL code that inlines the test. Only the generator's jitComment calls it.
    @inline(never)
    mutating func markDisassemblyComment(_ text: () -> String) {
        precondition(lastDisassemblyPoint != .endOfCode, "a comment outside the code")
        assembler.value.rawMarkDisassembly(YarrJITDisassemblyPoint.comment.rawValue, 0, std.string(text()), 0)
    }

    // A probe under the option, at a reentry label (defineReentryLabel) or a backtrack link (`backtrack`): the code
    // prints the op and the index register when it runs.
    mutating func traceExecution(_ opIndex: Int, _ op: YarrOpCode, backtrack: Bool, index: YarrJITGPR) {
        let text = backtrack ? op.disassemblyName + ".bt" : op.disassemblyName
        assembler.value.rawTraceExecution(UInt32(opIndex), std.string(text), index)
    }

    // The YarrDisassembler's order: StartOfCode, ForGenerate*, EndOfGenerate, ForBacktrack*, EndOfBacktrack, EndOfCode.
    private mutating func orderDisassemblyPoint(_ point: YarrJITDisassemblyPoint) {
        switch point {
        case .startOfCode:
            preconditionFailure("StartOfCode is marked by markDisassemblyStartOfCode")
        case .comment:
            preconditionFailure("a comment is marked by markDisassemblyComment, and orders nothing")
        case .forGenerate, .endOfGenerate:
            precondition(lastDisassemblyPoint == .startOfCode || lastDisassemblyPoint == .forGenerate, "a generate point out of order")
        case .forBacktrack, .endOfBacktrack:
            precondition(lastDisassemblyPoint == .endOfGenerate || lastDisassemblyPoint == .forBacktrack, "a backtrack point out of order")
        case .endOfCode:
            precondition(lastDisassemblyPoint == .endOfBacktrack, "EndOfCode out of order")
        }
        lastDisassemblyPoint = point
    }
}

// MARK: - The generator's entry

// The generator's copy of the sample string, empty when the entry has none (an empty sample weights nothing, as none).
// A UniqueArray, not an Array or an Optional: neither's storage nor Optional's metadata is then instantiated on the
// compile path.
private func yarrJITSampleString(_ hasSampleString: Bool, _ characters: Span<UInt16>) -> UniqueArray<UInt16> {
    var sample = UniqueArray<UInt16>()
    if hasSampleString {
        sample.append(copying: characters)
    }
    return sample
}

// MARK: - The production entries (jitCompile and jitCompileInlinedTest call these)

// yarrJITCompile: the emission for jitCompile, through `assembler` over jitCompile's own CCallHelpers; the C++ links
// and finalizes. Returns YarrJITGeneratorResult.compileResult, whose emittedCode is false when the pattern constructor
// failed (with its errorCode) or the frame is too large. `is8Bit` is the pattern string's width, not the subject's: the
// characters are `pattern8` when it is set and `pattern16` otherwise, and the other span is empty. disassemble is
// whether the entry set the state's YarrJITSwiftDisassembly, and needDisassemblySupport is that option's value.
// While the assembler is borrowed the compile calls only its own members (YarrJITSwiftAssembler.h), the table readers
// in YarrPattern.cpp, yarrIsSafeToRecurse and yarrStackLimit, and keptPattern's members; none reaches the assembler but
// through `this`, calls back into the compile or runs script.
// The characters and the sample string are the caller's, unchanged for the call; no reference to them outlives it.
// keptPattern is RegExp::m_keptPattern, borrowed under its cellLock, or an empty one; its model is used when
// takeModel(for:flags:allowRegExpBufferBoundaries:) gives it, and nothing is kept when this returns.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrJITCompile(
    _ assembler: inout JSC.Yarr.YarrJITSwiftAssembler,
    _ is8Bit: Bool,
    _ pattern8: JSC.Yarr.YarrSubject8,
    _ pattern16: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ executionMode: UInt8,
    _ charSize16: Bool,
    _ allowRegExpBufferBoundaries: Bool,
    _ maximumCodeSize: UInt32,
    _ stackLimit: UInt,
    _ hasSampleString: Bool,
    _ sampleString: JSC.Yarr.YarrSubject16,
    _ disassemble: Bool,
    _ needDisassemblySupport: Bool,
    _ traceExecution: Bool,
    _ verboseCompilation: Bool,
    _ keptPattern: YarrKeptPattern
) -> JSC.Yarr.YarrJITCompileResult {
    let sampleCharacters = unsafe Span<UInt16>(_unsafeCxxSpan: sampleString)
    let sample = yarrJITSampleString(hasSampleString, sampleCharacters)
    if is8Bit {
        let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern8)
        return yarrJITGenerateCompile(
            &assembler,
            characters,
            flags,
            executionMode,
            charSize16,
            allowRegExpBufferBoundaries,
            maximumCodeSize,
            stackLimit,
            sample,
            disassemble,
            needDisassemblySupport,
            traceExecution,
            verboseCompilation,
            keptPattern
        )
    }
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern16)
    return yarrJITGenerateCompile(
        &assembler,
        characters,
        flags,
        executionMode,
        charSize16,
        allowRegExpBufferBoundaries,
        maximumCodeSize,
        stackLimit,
        sample,
        disassemble,
        needDisassemblySupport,
        traceExecution,
        verboseCompilation,
        keptPattern
    )
}

private func yarrJITGenerateCompile<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ assembler: inout YarrJITAssembler,
    _ characters: Span<CodeUnit>,
    _ flags: UInt32,
    _ executionMode: UInt8,
    _ charSize16: Bool,
    _ allowRegExpBufferBoundaries: Bool,
    _ maximumCodeSize: UInt32,
    _ stackLimit: UInt,
    _ sampleString: consuming UniqueArray<UInt16>,
    _ disassemble: Bool,
    _ needDisassemblySupport: Bool,
    _ traceExecution: Bool,
    _ verboseCompilation: Bool,
    _ keptPattern: YarrKeptPattern
) -> JSC.Yarr.YarrJITCompileResult {
    yarrJITGenerate(
        &assembler,
        characters,
        flags: flags,
        executionMode: executionMode,
        wide: charSize16,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        maximumCodeSize: maximumCodeSize,
        stackLimit: stackLimit,
        sampleString: sampleString,
        disassemble: disassemble,
        needDisassemblySupport: needDisassemblySupport,
        traceExecution: traceExecution,
        verboseCompilation: verboseCompilation,
        keptPattern: keptPattern
    ) { generator, assembler in
        YarrJITContext.with(&assembler, ops: generator.ops.count) { generator.compile(&$0).compileResult }
    }
}

// yarrJITCompileInline: the emission for jitCompileInlinedTest (InlineTest; the DFG and FTL call it for an 8-bit
// subject), with the registers they allocated. `is8Bit` is the pattern string's width, as in yarrJITCompile.
// `assembler` is the state over the DFG's or FTL's CCallHelpers, borrowed for this call by jitCompileInlinedTest (the
// state's BorrowedForInlinedTest constructor, on which the frame and return members trap); the caller emits nothing
// into it until this returns. While it is live the compile calls only what yarrJITCompile names. A failure reason
// emits the JITCodeFailure result here, as compileInline does; a result without emittedCode emits nothing, and the
// C++ entry emits the JITCodeFailure result.
// The characters are the frozen RegExp's pattern, unchanged for the call; no reference to them outlives it.
// FIXME: Take Span parameters once a std::span can cross safely (rdar://186723514).
@_expose(Cxx)
func yarrJITCompileInline(
    _ assembler: inout JSC.Yarr.YarrJITSwiftAssembler,
    _ is8Bit: Bool,
    _ pattern8: JSC.Yarr.YarrSubject8,
    _ pattern16: JSC.Yarr.YarrSubject16,
    _ flags: UInt32,
    _ charSize16: Bool,
    _ allowRegExpBufferBoundaries: Bool,
    _ maximumCodeSize: UInt32,
    _ stackLimit: UInt,
    _ registers: JSC.Yarr.YarrJITInlinedTestRegisters,
    _ reservedFrameSizeInBytes: UInt32,
    _ needDisassemblySupport: Bool,
    _ traceExecution: Bool,
    _ verboseCompilation: Bool
) -> JSC.Yarr.YarrJITCompileResult {
    if is8Bit {
        let characters = unsafe Span<UInt8>(_unsafeCxxSpan: pattern8)
        return yarrJITGenerateInline(
            &assembler,
            characters,
            flags,
            charSize16,
            allowRegExpBufferBoundaries,
            maximumCodeSize,
            stackLimit,
            registers,
            reservedFrameSizeInBytes,
            needDisassemblySupport,
            traceExecution,
            verboseCompilation
        )
    }
    let characters = unsafe Span<UInt16>(_unsafeCxxSpan: pattern16)
    return yarrJITGenerateInline(
        &assembler,
        characters,
        flags,
        charSize16,
        allowRegExpBufferBoundaries,
        maximumCodeSize,
        stackLimit,
        registers,
        reservedFrameSizeInBytes,
        needDisassemblySupport,
        traceExecution,
        verboseCompilation
    )
}

private func yarrJITGenerateInline<CodeUnit: FixedWidthInteger & UnsignedInteger>(
    _ assembler: inout YarrJITAssembler,
    _ characters: Span<CodeUnit>,
    _ flags: UInt32,
    _ charSize16: Bool,
    _ allowRegExpBufferBoundaries: Bool,
    _ maximumCodeSize: UInt32,
    _ stackLimit: UInt,
    _ registers: JSC.Yarr.YarrJITInlinedTestRegisters,
    _ reservedFrameSizeInBytes: UInt32,
    _ needDisassemblySupport: Bool,
    _ traceExecution: Bool,
    _ verboseCompilation: Bool
) -> JSC.Yarr.YarrJITCompileResult {
    yarrJITGenerate(
        &assembler,
        characters,
        flags: flags,
        executionMode: ExecutionMode.inlineTest.rawValue,
        wide: charSize16,
        allowRegExpBufferBoundaries: allowRegExpBufferBoundaries,
        // hasExceededCodeSizeLimit reads the whole buffer's size, the DFG's or FTL's code included.
        maximumCodeSize: maximumCodeSize,
        stackLimit: stackLimit,
        sampleString: UniqueArray(),
        regs: YarrJITGeneratorRegisterAssignment(registers),
        // An inlined test is never disassembled.
        disassemble: false,
        needDisassemblySupport: needDisassemblySupport,
        traceExecution: traceExecution,
        verboseCompilation: verboseCompilation
    ) { generator, assembler in
        YarrJITContext.with(&assembler, ops: generator.ops.count) {
            generator.compileInline(&$0, reservedFrameSizeInBytes: reservedFrameSizeInBytes).compileResult
        }
    }
}

extension YarrJITGenerator {
    // The compile's Options::verboseRegExpCompilation() lines, through the assembler's dataLog, once it has ended.
    func printVerboseCompilationLog(_ assembler: inout YarrJITAssembler) {
        if verboseCompilationLog.isEmpty {
            return
        }
        assembler.rawLogVerboseCompilation(std.string(verboseCompilationLog))
    }

    // Before a VM thunk call: the VM builds the thunk when it is first asked for it (getCTIStub) and may log it, so the
    // lines logged so far print before the thunk's.
    mutating func flushVerboseCompilationLog(_ context: inout YarrJITContext) {
        if verboseCompilation {
            context.logVerboseCompilation(&verboseCompilationLog)
        }
    }
}

// MARK: - The frame's rules, driven for the death tests

// Runs one YarrJITTrapStepCase (YarrJITTrapStepCase.h) through the wrappers the generator calls, so a precondition
// here, not an assembler RELEASE_ASSERT, traps; `valid` makes the step right. The spare cases go to
// yarrSpareStepsForTesting below. The C++ passes the case's number.
@_expose(Cxx)
func yarrJITFrameStepsForTesting(_ assembler: inout JSC.Yarr.YarrJITSwiftAssembler, _ stepNumber: UInt32, _ valid: Bool) {
    guard let step = JSC.Yarr.YarrJITTrapStepCase(rawValue: stepNumber) else {
        preconditionFailure("not a YarrJITTrapStepCase")
    }
    switch step {
    case .SpareOpHandlesJumpTaken, .SpareOpHandlesLabelRead, .SpareNestedContext, .SpareInlineOpHandlesJumpDropped,
        .SpareZeroLengthMatchDropped, .SpareAbortExecutionDropped, .SpareHitMatchLimitDropped,
        .SpareInlinedMatchedDropped, .SpareStringListMismatchDropped, .SpareCompileWhileLocked, .SpareSetOverCap,
        .SpareManyContexts, .SpareCompileExit, .SpareClassConstructorCount, .SpareClassConstructorBytes:
        yarrSpareStepsForTesting(&assembler, step, valid)
        return
    case .ThunkCallWithoutPrologue, .ThunkCallEquivalentWithoutPrologue, .EpilogueWithoutPrologue, .SecondPrologue,
        .PrologueAfterFirstInstruction, .FramelessReturnAfterPrologue, .LabelAtPrologueAddress, .CageEntryWithoutCage,
        .CageReturnWithoutEntry, .BorrowedPrologue, .BorrowedEpilogue, .BorrowedFramelessReturn,
        .ThunkCallInSecondContext, .DisassemblyPointsOutOfOrder, .CageEntryAfterLabel, .CagePrologue,
        .CageFramelessReturn:
        break
    }
    YarrJITContext.with(&assembler, ops: 0) { context in
        switch step {
        case .ThunkCallWithoutPrologue, .ThunkCallEquivalentWithoutPrologue:
            if valid {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            }
            if step == .ThunkCallWithoutPrologue {
                context.nearCallTryReadUnicodeCharSlowThunk()
            } else {
                context.nearCallAreCanonicallyEquivalentThunk()
            }
        case .EpilogueWithoutPrologue, .BorrowedEpilogue:
            if valid {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            }
            context.emitFunctionEpilogueAndReturn()
        case .SecondPrologue:
            context.emitFunctionPrologue(savingCalleeSaves: 0)
            if !valid {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            }
        case .PrologueAfterFirstInstruction:
            if !valid {
                context.move32Imm(0, YarrJITGeneratorRegisters.returnRegister)
            }
            context.emitFunctionPrologue(savingCalleeSaves: 0)
        case .FramelessReturnAfterPrologue:
            if !valid {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            }
            context.returnWithoutFrame()
        case .LabelAtPrologueAddress:
            if !valid {
                _ = context.label()
            }
            context.emitFunctionPrologue(savingCalleeSaves: 0)
            if valid {
                _ = context.label()
            }
        case .CageEntryWithoutCage:
            if valid {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            } else {
                context.enterJITCage(savingCalleeSaves: 0)
            }
        case .CageReturnWithoutEntry:
            context.emitFunctionPrologue(savingCalleeSaves: 0)
            if valid {
                context.emitFunctionEpilogueAndReturn()
            } else {
                context.returnThroughJITCage()
            }
        case .BorrowedPrologue:
            context.emitFunctionPrologue(savingCalleeSaves: 0)
        case .BorrowedFramelessReturn:
            context.returnWithoutFrame()
        case .ThunkCallInSecondContext:
            if !valid {
                context.nearCallTryReadUnicodeCharSlowThunk()
            }
        case .DisassemblyPointsOutOfOrder:
            context.markDisassemblyStartOfCode(opCount: 0, variant: "")
            if valid {
                context.markDisassembly(.endOfGenerate)
            }
            context.markDisassembly(.endOfBacktrack)
            if valid {
                context.markDisassembly(.endOfCode)
            }
        case .CageEntryAfterLabel:
            if !valid {
                _ = context.label()
            }
            context.enterJITCage(savingCalleeSaves: 0)
        case .CagePrologue:
            if valid {
                context.enterJITCage(savingCalleeSaves: 0)
            } else {
                context.emitFunctionPrologue(savingCalleeSaves: 0)
            }
        case .CageFramelessReturn:
            if valid {
                context.enterJITCage(savingCalleeSaves: 0)
                context.returnThroughJITCage()
            } else {
                context.returnWithoutFrame()
            }
        case .SpareOpHandlesJumpTaken, .SpareOpHandlesLabelRead, .SpareNestedContext, .SpareInlineOpHandlesJumpDropped,
            .SpareZeroLengthMatchDropped, .SpareAbortExecutionDropped, .SpareHitMatchLimitDropped,
            .SpareInlinedMatchedDropped, .SpareStringListMismatchDropped, .SpareCompileWhileLocked, .SpareSetOverCap,
            .SpareManyContexts, .SpareCompileExit, .SpareClassConstructorCount, .SpareClassConstructorBytes:
            preconditionFailure("a spare case reached the frame's steps")
        }
    }
    // A frame is the context's: the next context's thunk call needs its own prologue (ThunkCallInSecondContext runs
    // after ThunkCallWithoutPrologue's).
    if step == .ThunkCallWithoutPrologue && valid {
        YarrJITContext.with(&assembler, ops: 0) { context in
            context.emitFunctionPrologue(savingCalleeSaves: 0)
            context.nearCallTryReadUnicodeCharSlowThunk()
        }
    }
}

// MARK: - The kept buffer sets, driven for the death tests

// The first context of yarrSpareStepsForTesting's trap cases: it fills row 0 and links everything, so that its set is
// given back.
private func yarrSpareFillAndGiveBackRowZero(_ assembler: inout YarrJITAssembler) {
    YarrJITContext.with(&assembler, ops: 1) { context in
        for _ in 0..<3 {
            let jump = context.jump()
            context.append(op: 0, jump)
        }
        context.linkJumps(op: 0)
        let label = context.label()
        context.setReentry(op: 0, label)
        let jump = context.jump()
        context.setJump(op: 0, jump)
        context.linkJump(op: 0)
    }
    precondition(yarrSpareContextBuffersForTesting().sets >= 1, "no set was given back")
}

// Runs one of YarrJITTrapStepCase's Spare* cases (YarrJITTrapStepCase.h); `valid` makes the step right. A trap case
// first compiles a context that fills row 0 (jumps in the pool, a label, a zeroLengthMatch) and links everything, so its
// set is given back, then runs a second context on that reused set.
private func yarrSpareStepsForTesting(_ assembler: inout YarrJITAssembler, _ step: JSC.Yarr.YarrJITTrapStepCase, _ valid: Bool) {
    switch step {
    case .SpareOpHandlesJumpTaken:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            if valid {
                let jump = context.jump()
                context.setJump(op: 0, jump)
            }
            context.linkJump(op: 0)
        }
    case .SpareOpHandlesLabelRead:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            if valid {
                let label = context.label()
                context.setReentry(op: 0, label)
            }
            let jump = context.jump()
            let reentry = context.reentry(op: 0)
            context.link(jump, to: reentry)
        }
    case .SpareInlineOpHandlesJumpDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.append(op: 0, jump)
            if valid {
                context.linkJumps(op: 0)
            }
        }
    case .SpareZeroLengthMatchDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.setJump(op: 0, jump)
            if valid {
                context.linkJump(op: 0)
            }
        }
    case .SpareAbortExecutionDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.appendAbortExecution(jump)
            if valid {
                context.linkAbortExecution()
            }
        }
    case .SpareHitMatchLimitDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.appendHitMatchLimit(jump)
            if valid {
                context.linkHitMatchLimit()
            }
        }
    case .SpareInlinedMatchedDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.appendInlinedMatched(jump)
            if valid {
                context.linkInlinedMatched()
            }
        }
    case .SpareStringListMismatchDropped:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            let jump = context.jump()
            context.appendStringListLengthMismatch(jump)
            if valid {
                context.linkStringListLengthMismatches()
            }
        }
    case .SpareNestedContext:
        yarrSpareFillAndGiveBackRowZero(&assembler)
        YarrJITContext.with(&assembler, ops: 1) { context in
            if !valid {
                context.emit { nested in YarrJITContext.with(&nested, ops: 1) { _ in } }
            }
        }
        if valid {
            YarrJITContext.with(&assembler, ops: 1) { _ in }
        }
    case .SpareCompileWhileLocked:
        let before = yarrSpareContextBuffersForTesting()
        spareContextBuffers.withLock { _ in
            YarrJITContext.with(&assembler, ops: 1) { context in
                let jump = context.jump()
                context.append(op: 0, jump)
                context.linkJumps(op: 0)
            }
        }
        let after = yarrSpareContextBuffersForTesting()
        precondition(before.sets == after.sets && before.largestBytes == after.largestBytes, "a store in use was changed")
    case .SpareSetOverCap:
        releaseSpareContextStorage()
        YarrJITContext.with(&assembler, ops: 4096) { _ in }
        precondition(yarrSpareContextBuffersForTesting().sets == 0, "a set over the cap was kept")
        YarrJITContext.with(&assembler, ops: 4) { _ in }
        precondition(yarrSpareContextBuffersForTesting().sets == 1, "a set under the cap was not kept")
    case .SpareManyContexts:
        for round in 0..<10_000 {
            YarrJITContext.with(&assembler, ops: 1 + round % 64) { context in
                let jump = context.jump()
                context.append(op: round % (1 + round % 64), jump)
                context.linkJumps(op: round % (1 + round % 64))
            }
        }
        let sets = yarrSpareContextBuffersForTesting()
        precondition(sets.sets <= YarrJITContextSpareBuffers.count, "the store holds more sets than its count")
        precondition(sets.largestBytes <= YarrJITContextSpareBuffers.bytes, "the store holds a set over its cap")
    case .SpareCompileExit:
        let generatorSets = yarrSpareGeneratorBufferCountForTesting()
        let modelSets = yarrSparePatternColumnsCountForTesting()
        if valid {
            precondition(generatorSets == 1 && modelSets == 1, "a compile's exit gave no set back")
        } else {
            precondition(generatorSets <= 2 && modelSets <= 2, "a store holds more sets than its count")
        }
    case .SpareClassConstructorCount:
        YarrPatternConstructor.spareCharacterClassConstructorStepsForTesting(.count)
    case .SpareClassConstructorBytes:
        YarrPatternConstructor.spareCharacterClassConstructorStepsForTesting(.bytes)
    case .ThunkCallWithoutPrologue, .ThunkCallEquivalentWithoutPrologue, .EpilogueWithoutPrologue, .SecondPrologue,
        .PrologueAfterFirstInstruction, .FramelessReturnAfterPrologue, .LabelAtPrologueAddress, .CageEntryWithoutCage,
        .CageReturnWithoutEntry, .BorrowedPrologue, .BorrowedEpilogue, .BorrowedFramelessReturn,
        .ThunkCallInSecondContext, .DisassemblyPointsOutOfOrder, .CageEntryAfterLabel, .CagePrologue,
        .CageFramelessReturn:
        preconditionFailure("a frame case reached the spare steps")
    }
}

// For yarrJITFrameStepsForTesting's buffer cases: the sets kept, and the largest
// one's capacity in bytes.
private func yarrSpareContextBuffersForTesting() -> (sets: Int, largestBytes: Int) {
    spareContextBuffers.withLock { sets in
        var largestBytes = 0
        for index in sets.indices {
            largestBytes = max(largestBytes, sets[index].capacityBytes)
        }
        return (sets.count, largestBytes)
    }
}
