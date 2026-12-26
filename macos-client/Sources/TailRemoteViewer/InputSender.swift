import Foundation
import QuartzCore
import TailRemoteKit
import WebRTC

/// Orders and paces input on the two DataChannels. Main thread only.
///
/// Hover moves go over the lossy `mouse` channel, everything else over the reliable `input` channel.
/// Because hover packets can be lost, the final position is repeated a few times after motion stops
/// and is resent reliably before any key or scroll that depends on it.
final class InputSender {
    private let reliable: RTCDataChannel
    private let lossy: RTCDataChannel
    private var sequence: UInt32 = 0
    private var pendingMove: (RemotePoint, Modifiers, dragging: Bool)?
    private var unconfirmedHover: (RemotePoint, Modifiers)?
    /// Game mouse motion not sent yet, including fractions of a pixel.
    private var motion = (dx: 0.0, dy: 0.0, modifiers: Modifiers())
    private var settle: DispatchWorkItem?
    /// Non-nil while input is held back, e.g. until the clipboard has reached the host.
    private var held: [() -> Void]?

    private static let settleDelays: [TimeInterval] = [0.022, 0.048, 0.1, 0.185]

    init(reliable: RTCDataChannel, lossy: RTCDataChannel) {
        self.reliable = reliable
        self.lossy = lossy
    }

    func move(to p: RemotePoint, modifiers: Modifiers, dragging: Bool) {
        // While input is held back the latest position still wins; it is sent with the next event.
        pendingMove = (p, modifiers, dragging)
        if held == nil { flushMove() }
    }

    /// Every bit of motion counts, so it uses the reliable channel and adds up while that is backed up.
    func moveBy(dx: Double, dy: Double, modifiers: Modifiers) {
        clearMoves()
        motion = (motion.dx + dx, motion.dy + dy, modifiers)
        if held == nil, reliable.bufferedAmount == 0 { flushMotion() }
    }

    private func flushMotion() {
        let limit = Double(Int16.max)
        let dx = max(-limit, min(limit, motion.dx.rounded(.towardZero))), dy = max(-limit, min(limit, motion.dy.rounded(.towardZero)))
        guard dx != 0 || dy != 0 else { return }
        motion.dx -= dx
        motion.dy -= dy
        send(InputFrame.relativeMove(dx: Int16(dx), dy: Int16(dy), modifiers: motion.modifiers))
    }

    /// Presses or releases without moving the remote pointer.
    func button(_ button: UInt8, down: Bool, modifiers: Modifiers) {
        perform { [self] in
            clearMoves()
            flushMotion()
            send(InputFrame.relativeButton(button, down: down, modifiers: modifiers))
        }
    }

    func button(_ button: UInt8, down: Bool, at p: RemotePoint, modifiers: Modifiers) {
        perform { [self] in
            if let (q, m, dragging) = pendingMove, dragging {
                send(InputFrame.move(q, modifiers: m, sequence: nextSequence()))
            }
            clearMoves()
            send(InputFrame.button(button, down: down, at: p, modifiers: modifiers, sequence: nextSequence()))
        }
    }

    func wheel(dx: Double, dy: Double, at p: RemotePoint?, modifiers: Modifiers) {
        perform { [self] in
            confirmPosition()
            send(InputFrame.wheel(dx: Float(dx), dy: Float(dy), at: p, modifiers: modifiers))
        }
    }

    func magnify(_ phase: MagnifyPhase, amount: Double, at p: RemotePoint) {
        perform { [self] in
            confirmPosition()
            send(InputFrame.magnify(phase, amount: Float(amount), at: p))
        }
    }

    func key(_ code: String, down: Bool, modifiers: Modifiers, isRepeat: Bool) {
        guard let frame = InputFrame.key(code, down: down, modifiers: modifiers, isRepeat: isRepeat) else { return }
        perform { [self] in
            confirmPosition()
            send(frame)
        }
    }

    /// Queues later input until `work` finishes, preserving order.
    func holdInput(until work: @escaping () async -> Void) {
        guard held == nil else { return }
        held = []
        Task { @MainActor in
            await work()
            let queued = held ?? []
            held = nil
            queued.forEach { $0() }
            flushMove()
            flushMotion()
        }
    }

    func channelDrained() {
        guard held == nil else { return }
        flushMove()
        if reliable.bufferedAmount == 0 { flushMotion() }
    }

    func stop() {
        clearMoves()
        held = nil
    }

    private func perform(_ action: @escaping () -> Void) {
        if held != nil { held?.append(action) } else { action() }
    }

    private func flushMove() {
        guard let (p, modifiers, dragging) = pendingMove else { return }
        let useLossy = !dragging && lossy.readyState == .open
        let channel = useLossy ? lossy : reliable
        // Coalesce to the newest position while the channel is backed up; channelDrained() retries.
        guard channel.readyState == .open, channel.bufferedAmount == 0 else { return }
        pendingMove = nil
        settle?.cancel()
        channel.sendData(RTCDataBuffer(data: InputFrame.move(p, modifiers: modifiers, sequence: nextSequence()), isBinary: true))
        unconfirmedHover = useLossy ? (p, modifiers) : nil
        if useLossy { scheduleSettle(0) }
    }

    private func scheduleSettle(_ step: Int) {
        guard step < Self.settleDelays.count else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, let (p, modifiers) = unconfirmedHover, lossy.readyState == .open else { return }
            if lossy.bufferedAmount == 0 {
                lossy.sendData(RTCDataBuffer(data: InputFrame.move(p, modifiers: modifiers, sequence: nextSequence()), isBinary: true))
            }
            scheduleSettle(step + 1)
        }
        settle = item
        let previous = step == 0 ? 0 : Self.settleDelays[step - 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.settleDelays[step] - previous, execute: item)
    }

    private func confirmPosition() {
        flushMotion()
        let position = pendingMove.map { ($0.0, $0.1) } ?? unconfirmedHover
        clearMoves()
        if let (p, modifiers) = position { send(InputFrame.move(p, modifiers: modifiers, sequence: nextSequence())) }
    }

    private func clearMoves() {
        settle?.cancel()
        settle = nil
        pendingMove = nil
        unconfirmedHover = nil
    }

    private func nextSequence() -> UInt32 {
        sequence &+= 1
        if sequence == 0 { sequence = 1 }
        return sequence
    }

    private func send(_ data: Data) {
        guard reliable.readyState == .open else { return }
        reliable.sendData(RTCDataBuffer(data: data, isBinary: true))
    }
}
