import Foundation
import Combine
import GameController
import AppKit


enum ControllerCommand {
    enum Direction {
        case left
        case right
        case up
        case down
    }

    case move(Direction)
    case moveRepeat(Direction)
    case stop(Direction)
    case select
    case cancel
}

final class ControllerInputManager: ObservableObject {
    static let shared = ControllerInputManager()

    private struct DirectionState {
        var horizontal: Int = 0
        var vertical: Int = 0
        var repeatTimers: [ControllerCommand.Direction: DispatchSourceTimer] = [:]
    }

    private let axisThreshold: Float = 0.6
    private let commandSubject = PassthroughSubject<ControllerCommand, Never>()

    private var observers: [NSObjectProtocol] = []
    private var directionStates: [ObjectIdentifier: DirectionState] = [:]
    private var isRunning = false

    var isActive: Bool { isRunning }

    @Published private(set) var connectedControllerNames: [String] = []

    var commands: AnyPublisher<ControllerCommand, Never> {
        commandSubject.eraseToAnyPublisher()
    }

    private init() {
        
        // Always listen to scroll/swipe events regardless of controller toggle.
        registerScrollWheelMonitor()
        
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true

        registerNotificationObservers()
        GCController.controllers().forEach { attachHandlers(to: $0) }
        refreshConnectedControllerNames()
        GCController.startWirelessControllerDiscovery(completionHandler: nil)

        // Note: Scroll monitor is now always active (registered in init()).
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()

        GCController.controllers().forEach { detachHandlers(from: $0) }
        for (_, state) in directionStates {
            for (_, timer) in state.repeatTimers {
                timer.cancel()
            }
        }
        directionStates.removeAll()
        refreshConnectedControllerNames()
        GCController.stopWirelessControllerDiscovery()

        // Do NOT unregister scroll monitor here; it should work regardless of the toggle.
    }

    // MARK: - Notifications

    private func registerNotificationObservers() {
        let center = NotificationCenter.default

        let connect = center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            self?.attachHandlers(to: controller)
            self?.refreshConnectedControllerNames()
        }

        let disconnect = center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] notification in
            guard let controller = notification.object as? GCController else { return }
            self?.detachHandlers(from: controller)
            self?.refreshConnectedControllerNames()
        }

        observers.append(contentsOf: [connect, disconnect])
    }

    // MARK: - Controller Handling

    private func attachHandlers(to controller: GCController) {
        let identifier = ObjectIdentifier(controller)
        directionStates[identifier] = DirectionState()

        controller.controllerPausedHandler = { [weak self] _ in
            self?.emit(.cancel)
        }

        if let extended = controller.extendedGamepad {
            configure(gamepad: extended, controller: controller)
        }

        if let micro = controller.microGamepad {
            configure(microGamepad: micro, controller: controller)
        }
    }

    private func detachHandlers(from controller: GCController) {
        let identifier = ObjectIdentifier(controller)
        if let state = directionStates.removeValue(forKey: identifier) {
            for (direction, timer) in state.repeatTimers {
                timer.cancel()
                emit(.stop(direction))
            }
        }

        controller.controllerPausedHandler = nil

        if let extended = controller.extendedGamepad {
            extended.dpad.valueChangedHandler = nil
            extended.leftThumbstick.valueChangedHandler = nil
            extended.buttonA.valueChangedHandler = nil
            extended.buttonB.valueChangedHandler = nil
            if #available(macOS 11.3, *) {
                extended.buttonMenu.valueChangedHandler = nil
            }
        }

        if let micro = controller.microGamepad {
            micro.dpad.valueChangedHandler = nil
            micro.buttonA.valueChangedHandler = nil
            if #available(macOS 11.3, *) {
                micro.buttonMenu.valueChangedHandler = nil
            }
        }
    }

    private func configure(gamepad: GCExtendedGamepad, controller: GCController) {
        gamepad.dpad.valueChangedHandler = { [weak self, weak controller] _, xValue, yValue in
            guard let controller else { return }
            self?.handleDirectionalInput(from: controller, horizontal: xValue, vertical: yValue)
        }

        gamepad.leftThumbstick.valueChangedHandler = { [weak self, weak controller] _, xValue, yValue in
            guard let controller else { return }
            self?.handleDirectionalInput(from: controller, horizontal: xValue, vertical: yValue)
        }

        gamepad.buttonA.valueChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            self?.emit(.select)
        }

        gamepad.buttonB.valueChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            self?.emit(.cancel)
        }

        if #available(macOS 11.3, *) {
            gamepad.buttonMenu.valueChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                self?.emit(.cancel)
            }
        }
    }

    private func configure(microGamepad: GCMicroGamepad, controller: GCController) {
        microGamepad.allowsRotation = true

        microGamepad.dpad.valueChangedHandler = { [weak self, weak controller] _, xValue, yValue in
            guard let controller else { return }
            self?.handleDirectionalInput(from: controller, horizontal: xValue, vertical: yValue)
        }

        microGamepad.buttonA.valueChangedHandler = { [weak self] _, _, pressed in
            guard pressed else { return }
            self?.emit(.select)
        }

        if #available(macOS 11.3, *) {
            microGamepad.buttonMenu.valueChangedHandler = { [weak self] _, _, pressed in
                guard pressed else { return }
                self?.emit(.cancel)
            }
        }
    }

    private func handleDirectionalInput(from controller: GCController, horizontal: Float?, vertical: Float?) {
        let identifier = ObjectIdentifier(controller)
        var state = directionStates[identifier] ?? DirectionState()

        if let horizontal {
            let direction = discreteDirection(from: horizontal)
            state = updateState(state,
                                for: identifier,
                                axis: .horizontal,
                                newValue: direction)
        }

        if let vertical {
            let direction = discreteDirection(from: vertical)
            state = updateState(state,
                                for: identifier,
                                axis: .vertical,
                                newValue: direction)
        }

        directionStates[identifier] = state
    }

    private enum Axis {
        case horizontal
        case vertical
    }

    private func discreteDirection(from value: Float) -> Int {
        if value >= axisThreshold { return 1 }
        if value <= -axisThreshold { return -1 }
        return 0
    }

    private func direction(for axis: Axis, value: Int) -> ControllerCommand.Direction? {
        guard value != 0 else { return nil }
        switch axis {
        case .horizontal:
            return value == -1 ? .left : .right
        case .vertical:
            return value == 1 ? .up : .down
        }
    }

    private func updateState(_ state: DirectionState,
                             for identifier: ObjectIdentifier,
                             axis: Axis,
                             newValue: Int) -> DirectionState {
        var updated = state

        let oldValue: Int
        switch axis {
        case .horizontal:
            oldValue = state.horizontal
            updated.horizontal = newValue
        case .vertical:
            oldValue = state.vertical
            updated.vertical = newValue
        }

        if oldValue == newValue { return updated }

        if let oldDirection = direction(for: axis, value: oldValue) {
            cancelRepeat(state: &updated, direction: oldDirection)
            emit(.stop(oldDirection))
        }

        if let newDirection = direction(for: axis, value: newValue) {
            emit(.move(newDirection))
            startRepeat(state: &updated, direction: newDirection)
        }

        return updated
    }

    private func startRepeat(state: inout DirectionState, direction: ControllerCommand.Direction) {
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + 0.25, repeating: 0.14)
        timer.setEventHandler { [weak self] in
            self?.emit(.moveRepeat(direction))
        }
        state.repeatTimers[direction] = timer
        timer.resume()
    }

    private func cancelRepeat(state: inout DirectionState, direction: ControllerCommand.Direction) {
        if let timer = state.repeatTimers.removeValue(forKey: direction) {
            timer.cancel()
        }
    }

    private func emit(_ command: ControllerCommand) {
        DispatchQueue.main.async { [weak self] in
            self?.commandSubject.send(command)
        }
    }

    private func refreshConnectedControllerNames() {
        let controllers = GCController.controllers()
        let names = controllers.enumerated().map { index, controller -> String in
            let trimmed = controller.vendorName?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let trimmed, !trimmed.isEmpty {
                return trimmed
            }
            return String(format: "Controller %d", index + 1)
        }

        DispatchQueue.main.async { [weak self] in
            self?.connectedControllerNames = names
        }
    }

    // macOS Mouse Wheel -> ControllerCommand

    private var scrollWheelMonitor: Any?
    private struct MouseScrollState {
        var accumX: CGFloat = 0
        var accumY: CGFloat = 0
        var activeHorizontal: ControllerCommand.Direction?
        var activeVertical: ControllerCommand.Direction?
        var stopTimer: DispatchSourceTimer?
    }
    private var mouseScroll = MouseScrollState()

    // Sensitivity thresholds. Horizontal is primary; vertical can be mapped to horizontal for wheel users.
    private let preciseThresholdHorizontal: CGFloat = 0.6
    private let nonPreciseThresholdHorizontal: CGFloat = 0.8
    private let preciseThresholdVerticalAsHorizontal: CGFloat = 0.8
    private let nonPreciseThresholdVerticalAsHorizontal: CGFloat = 1.0
    private let scrollStopDebounce: TimeInterval = 0.18

    private func registerScrollWheelMonitor() {
        guard scrollWheelMonitor == nil else { return }
        scrollWheelMonitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe]) { [weak self] event in
            guard let self else { return event }
            switch event.type {
            case .swipe:
                self.handleSwipe(event)
            case .scrollWheel:
                self.handleScrollWheel(event)
            default:
                break
            }
            // Always return the event so native scrolling/gestures still work where appropriate.
            return event
        }
    }

    private func unregisterScrollWheelMonitor() {
        if let monitor = scrollWheelMonitor {
            NSEvent.removeMonitor(monitor)
            scrollWheelMonitor = nil
        }
        cancelMouseScrollStopTimer()
        // Send stop for any lingering directions
        if let dir = mouseScroll.activeHorizontal { emit(.stop(dir)) }
        if let dir = mouseScroll.activeVertical { emit(.stop(dir)) }
        mouseScroll = MouseScrollState()
    }

    // Direct handling of two-finger swipe events (page-like gestures).
    private func handleSwipe(_ event: NSEvent) {
        // Respond regardless of controller state, but only when app is active.
        guard NSApp.isActive else { return }
        // deltaX is typically -1 or 1 for swipe events
        let dx = event.deltaX
        let direction: ControllerCommand.Direction?
        if dx > 0 {
            direction = .left
        } else if dx < 0 {
            direction = .right
        } else {
            direction = nil
        }
        guard let dir = direction else { return }

        if mouseScroll.activeHorizontal == dir {
            emit(.moveRepeat(dir))
        } else {
            if let prev = mouseScroll.activeHorizontal, prev != dir {
                emit(.stop(prev))
            }
            mouseScroll.activeHorizontal = dir
            emit(.move(dir))
        }
        scheduleMouseScrollStopTimer()
    }

    private func handleScrollWheel(_ event: NSEvent) {
        // Respond regardless of controller state, but only when app is active.
        guard NSApp.isActive else { return }

        // Reset accumulators at the beginning of a new gesture (if we get a begin phase)
        if event.phase == .began {
            mouseScroll.accumX = 0
            mouseScroll.accumY = 0
        }

        // Gather deltas
        let dx: CGFloat
        let dy: CGFloat
        let hThreshold: CGFloat
        let vThreshold: CGFloat
        if event.hasPreciseScrollingDeltas {
            dx = event.scrollingDeltaX
            dy = event.scrollingDeltaY
            hThreshold = preciseThresholdHorizontal
            vThreshold = preciseThresholdVerticalAsHorizontal
        } else {
            dx = CGFloat(event.deltaX)
            dy = CGFloat(event.deltaY)
            hThreshold = nonPreciseThresholdHorizontal
            vThreshold = nonPreciseThresholdVerticalAsHorizontal
        }

        // Prefer actual horizontal movement; if none (typical mouse wheel), map vertical to horizontal.
        let useVerticalAsHorizontal = abs(dx) < 0.01 && abs(dy) >= 0.01
        if useVerticalAsHorizontal {
            // Map vertical to horizontal: scroll up -> left, scroll down -> right.
            processScroll(delta: dy, isVertical: false, threshold: vThreshold, verticalMapped: true)
        } else {
            processScroll(delta: dx, isVertical: false, threshold: hThreshold, verticalMapped: false)
        }

        // Stop when gesture/momentum ends (if phases are provided)
        if event.phase == .ended || event.momentumPhase == .ended {
            stopActiveScrollDirections()
        } else {
            // Debounced stop if no more events arrive shortly
            scheduleMouseScrollStopTimer()
        }
    }

    private func processScroll(delta: CGFloat,
                               isVertical: Bool,
                               threshold: CGFloat,
                               verticalMapped: Bool = false) {
        guard delta != 0 else { return }

        if isVertical {
            // Not used: we intentionally route vertical movement into horizontal mapping when needed.
            return
        } else {
            // If we're mapping vertical->horizontal, accumulate in X so the repeat cadence is consistent.
            mouseScroll.accumX += delta
            let steps = Int(abs(mouseScroll.accumX) / threshold)
            guard steps > 0 else { return }

            // Determine direction:
            // - For true horizontal: positive X -> left, negative X -> right (AppKit convention).
            // - For mapped vertical: positive Y (scroll up) -> left, negative Y (scroll down) -> right.
            let positiveMeansLeft = true // both cases map "positive" to left
            let isPositive = mouseScroll.accumX > 0
            let direction: ControllerCommand.Direction = (positiveMeansLeft == isPositive) ? .left : .right

            for _ in 0..<steps {
                if mouseScroll.activeHorizontal == direction {
                    emit(.moveRepeat(direction))
                } else {
                    if let prev = mouseScroll.activeHorizontal, prev != direction {
                        emit(.stop(prev))
                    }
                    mouseScroll.activeHorizontal = direction
                    emit(.move(direction))
                }
            }
            mouseScroll.accumX -= CGFloat(steps) * threshold * (mouseScroll.accumX > 0 ? 1 : -1)
        }
    }

    private func stopActiveScrollDirections() {
        if let dir = mouseScroll.activeHorizontal {
            emit(.stop(dir))
        }
        if let dir = mouseScroll.activeVertical {
            emit(.stop(dir))
        }
        mouseScroll.activeHorizontal = nil
        mouseScroll.activeVertical = nil
        mouseScroll.accumX = 0
        mouseScroll.accumY = 0
        cancelMouseScrollStopTimer()
    }

    private func scheduleMouseScrollStopTimer() {
        cancelMouseScrollStopTimer()
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.main)
        timer.schedule(deadline: .now() + scrollStopDebounce)
        timer.setEventHandler { [weak self] in
            self?.stopActiveScrollDirections()
        }
        mouseScroll.stopTimer = timer
        timer.resume()
    }

    private func cancelMouseScrollStopTimer() {
        if let t = mouseScroll.stopTimer {
            t.cancel()
            mouseScroll.stopTimer = nil
        }
    }

    // No interactive-hit filtering; accept events over SwiftUI/AppKit content.
    private func isInteractiveHit(_ event: NSEvent) -> Bool { false }
    private func viewIsInteractive(_ view: NSView?) -> Bool { false }
    
}
