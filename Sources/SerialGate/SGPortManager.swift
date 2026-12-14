import AppKit
import Combine
import IOKit
import IOKit.serial
import Logput
import os

public final class SGPortManager: Sendable {
    public static let shared = SGPortManager()

    private let detector = SGSerialDeviceDetector()
    private let protectedTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    // Serializes changes to the port list. Device, sleep, wake and terminate notifications are
    // handled by separate tasks that can run at the same time.
    private let portsLock = OSAllocatedUnfairLock()

    private let availablePortsSubject = CurrentValueSubject<[SGPort], Never>([])
    public var availablePortsStream: AsyncStream<[SGPort]> {
        AsyncStream { continuation in
            let cancellable = availablePortsSubject.sink { value in
                continuation.yield(value)
            }
            continuation.onTermination = { _ in
                cancellable.cancel()
            }
        }
    }

    private init() {
        // Fill the port list before listening for device changes, so an early notification
        // can't add the same port twice.
        setAvailablePorts()
        registerNotifications()
    }

    // MARK: Notifications
    private func registerNotifications() {
        // Capture self weakly in the outer task too. Capturing it strongly here made the inner
        // [weak self] captures ineffective, and Swift 6 warns about the mismatch.
        let task = Task { [weak self, detector] in
            await withTaskGroup(of: Void.self) { group in
                // MARK: USB Detector
                group.addTask { [weak self, detector] in
                    for await _ in detector.devicesStream {
                        self?.updatePorts()
                    }
                }
                // MARK: Sleep/WakeUp
                group.addTask { [weak self] in
                    let notification = NSWorkspace.willSleepNotification
                    for await _ in NSWorkspace.shared.notificationCenter.publisher(for: notification).values {
                        self?.sleepPorts()
                    }
                }
                group.addTask { [weak self] in
                    let notification = NSWorkspace.didWakeNotification
                    for await _ in NSWorkspace.shared.notificationCenter.publisher(for: notification).values {
                        self?.wakeUpPorts()
                    }
                }
                // MARK: Terminate
                group.addTask { [weak self] in
                    let notification = NSApplication.willTerminateNotification
                    for await _ in NotificationCenter.default.publisher(for: notification).values {
                        self?.terminate()
                    }
                }
            }
        }
        protectedTask.withLock { $0 = task }
        detector.start()
    }

    // MARK: Serial Ports
    private func setAvailablePorts() {
        portsLock.withLockUnchecked {
            let device = findDevice()
            let portList = getPortList(device)
            availablePortsSubject.value.append(contentsOf: portList.map(SGPort.init))
        }
    }

    private func updatePorts() {
        portsLock.withLockUnchecked {
            let device = findDevice()
            let portList = getPortList(device)
            var ports = availablePortsSubject.value
            let removedPorts = ports.filter { !portList.contains($0.name) } // [0]
            removedPorts.forEach { $0.removed() }
            ports.removeAll { removedPorts.contains($0) }
            let addedPorts = portList.compactMap { portName in
                ports.contains(where: { $0.name == portName }) ? nil : SGPort(portName)
            }
            if !addedPorts.isEmpty {
                ports.insert(contentsOf: addedPorts, at: .zero)
            }
            availablePortsSubject.send(ports)
        }
    }

    private func sleepPorts() {
        portsLock.withLockUnchecked {
            availablePortsSubject.value.forEach { $0.fallSleep() }
        }
    }

    private func wakeUpPorts() {
        portsLock.withLockUnchecked {
            availablePortsSubject.value.forEach { $0.wakeUp() }
        }
    }

    private func terminate() {
        portsLock.withLockUnchecked {
            availablePortsSubject.value.removeAll()
        }
        protectedTask.withLock { $0?.cancel() }
        detector.stop()
    }

    private func findDevice() -> io_iterator_t {
        var portIterator: io_iterator_t = .zero
        let matchingDict: CFMutableDictionary = IOServiceMatching(kIOSerialBSDServiceValue)
        let typeKey_cf: CFString = kIOSerialBSDTypeKey as NSString
        let allTypes_cf: CFString = kIOSerialBSDAllTypes as NSString
        let typeKey = Unmanaged.passRetained(typeKey_cf).autorelease().toOpaque()
        let allTypes = Unmanaged.passRetained(allTypes_cf).autorelease().toOpaque()
        CFDictionarySetValue(matchingDict, typeKey, allTypes)
        let result = IOServiceGetMatchingServices(kIOMainPortDefault, matchingDict, &portIterator)
        guard result == KERN_SUCCESS else {
            logput("Error: IOServiceGetMatchingServices")
            return .zero
        }
        return portIterator
    }

    private func getPortList(_ iterator: io_iterator_t) -> [String] {
        var ports = [String]()
        while case let object = IOIteratorNext(iterator), object != IO_OBJECT_NULL {
            let cfKey: CFString = kIOCalloutDeviceKey as NSString
            // IORegistryEntryCreateCFProperty returns a +1 reference (Create rule): take ownership
            // so it's released. A value that isn't a string is skipped rather than crashing.
            if let cfStr = IORegistryEntryCreateCFProperty(object, cfKey, kCFAllocatorDefault, .zero),
               let portName = cfStr.takeRetainedValue() as? String {
                ports.append(portName)
            }
            IOObjectRelease(object)
        }
        IOObjectRelease(iterator)
        return ports.reversed()
    }
}
