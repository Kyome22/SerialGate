# SerialGate

Serial Communication Library for macOS written in Swift.

## Requirements

- Development with Xcode 16.0+
- Written in Swift 6.0
- Compatible with macOS 13.0+

## Installation

1. DependencyList is available through [Swift Package Manager](https://github.com/apple/swift-package-manager).
2. Put a check mark for "USB" in Capabilities of Targets (SandBox)
   <img src="Screenshots/sandbox.png" alt="sandbox" width="540px" />
3. Edit the entitlements and add `com.apple.security.device.serial`
   <img src="Screenshots/entitlements.png" alt="entitlements" width="470px" />

## Demo

Serial Communication Demo App for Arduino is in this Project.

<img src="Screenshots/demo.png" alt="demo" width="432px" />

Sample Arduino code is [here](Arduino/TestForSerialGate.ino).

## Development

- **Library and tests:** open `Package.swift` in Xcode (File ▸ Open…, or `xed .` in the
  repository folder). Choose the `SerialGate-Package` scheme, then build (⌘B) or run the
  tests (⌘U). From the command line: `swift build` and `swift test`.
- **Demo app:** open `Demo/SerialGateDemo.xcodeproj`. It uses the package from this
  repository, so changes to the library are picked up when you build the demo.
- The tests need no hardware: they run the port over a pseudo-terminal.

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
