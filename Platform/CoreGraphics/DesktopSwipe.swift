import CoreGraphics
import Foundation

/// Emits a horizontal Spaces gesture without opening Mission Control.
enum DesktopSwipe {
    private enum Phase: Int64, CaseIterable {
        case began = 1
        case changed = 2
        case ended = 4
    }

    private enum Field {
        static let eventType = CGEventField(rawValue: 55)!
        static let hidType = CGEventField(rawValue: 110)!
        static let motion = CGEventField(rawValue: 123)!
        static let progress = CGEventField(rawValue: 124)!
        static let positionX = CGEventField(rawValue: 125)!
        static let velocityX = CGEventField(rawValue: 129)!
        static let phase = CGEventField(rawValue: 132)!
        static let phaseAlias = CGEventField(rawValue: 134)!
        static let zoomDeltaY = CGEventField(rawValue: 138)!
        static let timestampAlias = CGEventField(rawValue: 169)!
        static let rawHIDPayload: UInt16 = 4205
    }

    static func post(towardRight: Bool, steps: Int) -> Bool {
        guard #available(macOS 27, *), steps > 0, CGPreflightPostEventAccess() else { return false }
        let naturalScrolling = UserDefaults.standard.object(forKey: "com.apple.swipescrolldirection") as? Bool ?? true
        // A small displacement keeps outgoing content visible until the destination is ready.
        // End velocity commits the gesture independently of that displacement.
        let progress: Double = towardRight == naturalScrolling ? -0.1 : 0.1
        var events: [CGEvent] = []
        for _ in 0..<steps {
            for phase in Phase.allCases {
                guard let swipe = swipeEvent(phase: phase, progress: progress),
                      let companion = CGEvent(source: nil) else { return false }
                companion.setIntegerValueField(Field.eventType, value: 29)
                events.append(swipe)
                events.append(companion)
            }
        }
        for event in events { event.post(tap: .cgSessionEventTap) }
        return true
    }

    private static func swipeEvent(phase: Phase, progress: Double) -> CGEvent? {
        guard let event = CGEvent(source: nil) else { return nil }
        let velocity = phase == .ended ? copysign(9_999, progress) : 0
        let positionX = 0.1
        event.setIntegerValueField(Field.eventType, value: 30)
        event.setIntegerValueField(Field.hidType, value: 23)
        event.setIntegerValueField(Field.motion, value: 1)
        event.setIntegerValueField(Field.phase, value: phase.rawValue)
        event.setIntegerValueField(Field.phaseAlias, value: phase.rawValue)
        event.setDoubleValueField(Field.progress, value: progress)
        event.setDoubleValueField(Field.positionX, value: positionX)
        event.setDoubleValueField(Field.zoomDeltaY, value: 3)
        event.setDoubleValueField(Field.timestampAlias, value: Double(mach_absolute_time()))
        if phase == .ended { event.setDoubleValueField(Field.velocityX, value: velocity) }

        // macOS 27 validates the CGEvent against a serialized IOHID queue element.
        // Field layout and companion events adapted from joshuarli/iss (0BSD).
        // https://github.com/joshuarli/iss/blob/main/iss.c
        guard let encoded = event.data else { return nil }
        var bytes = encoded as Data
        guard bytes.starts(with: [0, 0, 0, 2]) else { return nil }
        let payload = hidPayload(phase: phase, timestamp: event.timestamp, positionX: positionX,
                                 progress: progress, velocity: velocity)
        append(UInt16(payload.count).bigEndian, to: &bytes)
        append(Field.rawHIDPayload.bigEndian, to: &bytes)
        bytes.append(payload)
        return CGEvent(withDataAllocator: nil, data: bytes as CFData)
    }

    private static func hidPayload(
        phase: Phase, timestamp: UInt64, positionX: Double, progress: Double, velocity: Double
    ) -> Data {
        var bytes = Data()
        // IOHIDSystemQueueElement header.
        append((timestamp == 0 ? mach_absolute_time() : timestamp).littleEndian, to: &bytes)
        append(UInt64(0), to: &bytes)  // sender ID
        append(UInt32(0), to: &bytes)  // options
        append(UInt32(0), to: &bytes)  // attributes length
        append(UInt32(phase == .ended ? 2 : 1).littleEndian, to: &bytes)

        // FluidTouchGesture, horizontal motion, primary Dock gesture.
        append(UInt32(40).littleEndian, to: &bytes)  // event size
        append(UInt32(23).littleEndian, to: &bytes)  // event type
        append((UInt32(phase.rawValue) << 24).littleEndian, to: &bytes)
        append(UInt32(0), to: &bytes)  // depth and reserved bytes
        append(fixedPoint(positionX), to: &bytes)
        append(UInt64(0), to: &bytes)  // Y and Z positions
        append(UInt32(0), to: &bytes)  // swipe mask
        append(UInt16(1).littleEndian, to: &bytes)
        append(UInt16(3).littleEndian, to: &bytes)
        append(fixedPoint(progress), to: &bytes)

        if phase == .ended {
            append(UInt32(28).littleEndian, to: &bytes)  // event size
            append(UInt32(9).littleEndian, to: &bytes)   // velocity type
            append(UInt32(0), to: &bytes)  // options
            append(UInt32(1).littleEndian, to: &bytes)   // depth and reserved bytes
            append(fixedPoint(velocity), to: &bytes)
            append(UInt64(0), to: &bytes)  // Y and Z velocities
        }
        return bytes
    }

    private static func fixedPoint(_ value: Double) -> Int32 {
        Int32(value * 65_536).littleEndian
    }

    private static func append<T: FixedWidthInteger>(_ value: T, to bytes: inout Data) {
        withUnsafeBytes(of: value) { bytes.append(contentsOf: $0) }
    }
}

// WindowServer owns the outgoing frame throughout the transition. No pixels are
// read into the app. A separate queue releases it even if an AX action stalls.
final class DesktopWindowTransition {
    private typealias Begin = @convention(c) (Int32, UnsafeRawPointer, UnsafeMutablePointer<Int32>) -> Int32
    private typealias Invoke = @convention(c) (Int32, Int32, Float) -> Int32
    private typealias Release = @convention(c) (Int32, Int32) -> Int32
    private static let api: (connection: Int32, begin: Begin, invoke: Invoke, release: Release)? = {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY),
              let connection = dlsym(library, "SLSMainConnectionID"),
              let begin = dlsym(library, "SLSNewTransition"),
              let invoke = dlsym(library, "SLSInvokeTransition"),
              let release = dlsym(library, "SLSReleaseTransition") else { return nil }
        return (unsafeBitCast(connection, to: (@convention(c) () -> Int32).self)(),
                unsafeBitCast(begin, to: Begin.self), unsafeBitCast(invoke, to: Invoke.self),
                unsafeBitCast(release, to: Release.self))
    }()

    private let lock = NSLock()
    private var handle: Int32

    init?() {
        guard let api = Self.api else { return nil }
        // CGSTransitionSpec: flags, dissolve, options, window (0 = entire display),
        // followed by a null background-color pointer on 64-bit macOS.
        let spec: [UInt32] = [0, 1, 0, 0, 0, 0]
        var handle: Int32 = 0
        guard spec.withUnsafeBytes({ api.begin(api.connection, $0.baseAddress!, &handle) }) == 0,
              handle != 0 else { return nil }
        self.handle = handle
        DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + 0.55) { self.finish() }
    }

    func finish() {
        lock.lock()
        defer { lock.unlock() }
        guard handle != 0, let api = Self.api else { return }
        _ = api.invoke(api.connection, handle, 0)
        _ = api.release(api.connection, handle)
        handle = 0
    }
}
