import Dispatch
import IOKit.usb
import os

final class SGSerialDeviceDetector: Sendable {
    private let protectedNotificationPort = OSAllocatedUnfairLock<IONotificationPortRef?>(uncheckedState: nil)
    private let protectedAddedIterator = OSAllocatedUnfairLock<io_iterator_t>(initialState: .zero)
    private let protectedRemovedIterator = OSAllocatedUnfairLock<io_iterator_t>(initialState: .zero)
    private let protectedDevicesHandler = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)
    private let notificationQueue = DispatchQueue(label: "SerialGate.SGSerialDeviceDetector.notification")

    var devicesStream: AsyncStream<Void> {
        AsyncStream { continuation in
            protectedDevicesHandler.withLock {
                $0 = { continuation.yield() }
            }
            continuation.onTermination = { [weak self] _ in
                self?.protectedDevicesHandler.withLock { $0 = nil }
            }
        }
    }

    func start() {
        let notificationPort = IONotificationPortCreate(kIOMainPortDefault)
        protectedNotificationPort.withLockUnchecked { $0 = notificationPort }

        let matchingDict = IOServiceMatching(kIOSerialBSDServiceValue)
        let opaqueSelf = Unmanaged.passUnretained(self).toOpaque()

        // MARK: Added Notification
        let addedCallback: IOServiceMatchingCallback = { (pointer, iterator) in
            let detector = Unmanaged<SGSerialDeviceDetector>.fromOpaque(pointer!).takeUnretainedValue()
            detector.protectedDevicesHandler.withLock { $0?() }
            while case let device = IOIteratorNext(iterator), device != IO_OBJECT_NULL {
                IOObjectRelease(device)
            }
        }
        var addedIterator = protectedAddedIterator.withLock(\.self)
        IOServiceAddMatchingNotification(notificationPort,
                                         kIOMatchedNotification,
                                         matchingDict,
                                         addedCallback,
                                         opaqueSelf,
                                         &addedIterator)
        while case let device = IOIteratorNext(addedIterator), device != IO_OBJECT_NULL {
            IOObjectRelease(device)
        }

        // MARK: Removed Notification
        let removedCallback: IOServiceMatchingCallback = { (pointer, iterator) in
            let detector = Unmanaged<SGSerialDeviceDetector>.fromOpaque(pointer!).takeUnretainedValue()
            detector.protectedDevicesHandler.withLock { $0?() }
            while case let device = IOIteratorNext(iterator), device != IO_OBJECT_NULL {
                IOObjectRelease(device)
            }
        }
        var removedIterator = protectedRemovedIterator.withLock(\.self)
        IOServiceAddMatchingNotification(notificationPort,
                                         kIOTerminatedNotification,
                                         matchingDict,
                                         removedCallback,
                                         opaqueSelf,
                                         &removedIterator)
        while case let device = IOIteratorNext(removedIterator), device != IO_OBJECT_NULL {
            IOObjectRelease(device)
        }

        IONotificationPortSetDispatchQueue(notificationPort, notificationQueue)
    }

    func stop() {
        protectedAddedIterator.withLock { _ = IOObjectRelease($0) }
        protectedRemovedIterator.withLock { _ = IOObjectRelease($0) }

        guard let notificationPort = protectedNotificationPort.withLockUnchecked(\.self) else { return }
        IONotificationPortDestroy(notificationPort)
    }
}
