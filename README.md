# SerialGate

Serial Communication Library for macOS written in Swift.

## Requirements

- Development with Xcode 27.0+
- Written in Swift 6.0
- Compatible with macOS 13.0+

## Installation

1. DependencyList is available through [Swift Package Manager](https://github.com/apple/swift-package-manager).
2. Put a check mark for "USB" in Capabilities of Targets (SandBox)
   <img width="540" alt="sandbox" src="https://github.com/user-attachments/assets/4243e56c-8485-4025-8be8-f465c94b7c3e" />
3. Edit the entitlements and add `com.apple.security.device.serial`
   <img width="470" alt="entitlements" src="https://github.com/user-attachments/assets/69a6000c-095d-48ce-8849-4c2ddec66343" />

## Example

Serial Communication Example App for Arduino is in this Project.

<img width="432" alt="example" src="https://github.com/user-attachments/assets/c8a18d73-c599-4b9e-9837-bacfc72b3cb4" />

Sample Arduino code is [here](Arduino/TestForSerialGate.ino).

## Usage

- Get serial ports

```swift
import SerialGate

Task {
    for await ports in SGPortManager.shared.availablePortsStream {
        // get ports
    }
}
```

- Open a serial port

```swift
try? port.set(baudRate: B9600)
try? port.open()
```

- Control the RTS and DTR lines

  Lines you don't set are left as the system sets them. If you set them before `open()`, they are applied when the port opens. The system may still assert them briefly while opening.

```swift
try? port.set(rts: false)
try? port.set(dtr: false)
```

- Close a serial port

```swift
try? port.close()
```

- Send a message

```swift
try? port.send(text: "Hello World")
// or
try? port.send(data: Data())
```

- Read messages

```swift
Task {
    for await result in port.textStream {
        switch result {
        case let .success(text):
            Swift.print(text)
        case let .failure(error):
            Swift.print(error.localizedDescription)
        }
    }
}
// or
Task {
    for await result in port.dataStream {
        switch result {
        case let .success(data):
            // use data
        case let .failure(error):
            Swift.print(error.localizedDescription)
        }
    }
}
```

- Notifications about Port State

```swift
Task {
    for await portState in port.portStateStream {
        Swift.print(String(describing: portState))
    }
}
```
