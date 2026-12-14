/*
 ContentViewModel.swift
 SerialGateDemo

 Created by Takuto Nakamura on 2024/02/29.

 */

import Combine
import Logput
import SwiftUI
import SerialGate

@MainActor
final class ContentViewModel: ObservableObject {
    private let portManager = SGPortManager.shared

    @Published var portList = [SGPort]()
    @Published var port: SGPort?
    @Published var portIsOpening = false
    @Published var receivedText = ""
    @Published var inputText = ""
    @Published var stateText = "stand-by"

    init() {}

    func onDisappear() {
        closePort()
    }

    func observeAvailablePorts() async {
        for await portList in portManager.availablePortsStream {
            self.portList = portList
            if let port, !portList.contains(port) {
                self.port = nil
                portIsOpening = false
            }
        }
    }

    func observePortState() async {
        guard let port else { return }
        for await portState in port.portStateStream {
            stateText = "Port: \(port.name) - \(String(describing: portState))"
        }
    }

    func observeReceivedText() async {
        guard let port else { return }
        for await result in port.textStream {
            switch result {
            case let .success(text):
                receivedText += text
            case let .failure(error):
                logput(error.localizedDescription)
            }
        }
    }

    func openPort() {
        guard let port, !portIsOpening else { return }
        do {
            try port.set(baudRate: B9600)
            try port.open()
            portIsOpening = true
            receivedText = ""
        } catch {
            logput(error.localizedDescription)
        }
    }

    func closePort() {
        guard let port, portIsOpening else { return }
        do {
            try port.close()
            portIsOpening = false
        } catch {
            logput(error.localizedDescription)
        }
    }

    func sendPort() {
        guard let port, portIsOpening else { return }
        do {
            try port.send(text: inputText)
        } catch {
            logput(error.localizedDescription)
        }
    }
}
