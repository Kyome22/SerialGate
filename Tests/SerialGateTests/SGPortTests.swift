import Foundation
import Testing
@testable import SerialGate

/// Runs `body` and returns the `SGError` it throws, or nil if it throws nothing (or another error).
func sgError(_ body: () throws -> Void) -> SGError? {
    do {
        try body()
        return nil
    } catch let error as SGError {
        return error
    } catch {
        return nil
    }
}

private let missingPath = "/dev/cu.SerialGateTests-does-not-exist"

/// Tests that need no serial device at all.
@Suite("SGPort without a device")
struct SGPortTests {
    @Test func newPortIsClosedWithDefaultSettings() {
        let port = SGPort(missingPath)
        #expect(port.name == missingPath)
        #expect(port.id == missingPath)
        #expect(port.portState == .closed)
        #expect(port.baudRate == B9600)
        #expect(port.parity == .none)
        #expect(port.stopBits == 1)
        #expect(port.rts == nil)
        #expect(port.dtr == nil)
    }

    @Test func openingAMissingDeviceThrowsAndStaysClosed() {
        let port = SGPort(missingPath)
        let error = sgError { try port.open() }
        #expect(error?.errorDescription == SGError.failedToOpenPort(missingPath).errorDescription)
        #expect(port.portState == .closed)
    }

    @Test func closingAPortThatIsNotOpenThrows() {
        let port = SGPort(missingPath)
        let error = sgError { try port.close() }
        #expect(error?.errorDescription == SGError.portIsNotOpen(missingPath).errorDescription)
    }

    @Test func sendingOnAPortThatIsNotOpenThrows() {
        let port = SGPort(missingPath)
        let expected = SGError.portIsNotOpen(missingPath).errorDescription
        #expect(sgError { try port.send(data: Data([0x41])) }?.errorDescription == expected)
        #expect(sgError { try port.send(text: "A") }?.errorDescription == expected)
    }

    @Test func settingsMadeBeforeOpenAreStored() throws {
        let port = SGPort(missingPath)
        try port.set(baudRate: B19200)
        try port.set(parity: .even)
        try port.set(stopBits: 2)
        try port.set(rts: false)
        try port.set(dtr: true)
        #expect(port.baudRate == B19200)
        #expect(port.parity == .even)
        #expect(port.stopBits == 2)
        #expect(port.rts == false)
        #expect(port.dtr == true)
    }

    @Test func removingAPortThatWasNeverOpened() {
        let port = SGPort(missingPath)
        port.removed()
        #expect(port.portState == .removed)
        // A removed port can't be opened again.
        #expect(sgError { try port.open() } != nil)
    }

    @Test func portsAreComparedByIdentity() {
        let first = SGPort(missingPath)
        let second = SGPort(missingPath)
        #expect(first == first)
        #expect(first != second)
        #expect(Set([first, second, first]).count == 2)
    }

    @Test(arguments: [
        SGError.failedToOpenPort("port-name"),
        .portIsNotOpen("port-name"),
        .failedToClosePort("port-name"),
        .failedToSetOptions("port-name"),
        .failedToEncodeText("port-name"),
        .failedToEncodeData("port-name"),
        .failedToWriteData("port-name"),
        .failedToSetModemControlLines("port-name"),
    ])
    func everyErrorNamesItsPort(_ error: SGError) {
        #expect(error.errorDescription?.contains("port-name") == true)
    }
}
