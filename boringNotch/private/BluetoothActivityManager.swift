//
//  BluetoothActivityManager.swift
//  boringNotch
//
//  Shows a short island when a Bluetooth device connects or disconnects,
//  with its battery level when the device reports one (AirPods, Beats, most headphones).
//

import Defaults
import Foundation
import IOBluetooth

@MainActor
final class BluetoothActivityManager: NSObject {
    static let shared = BluetoothActivityManager()

    private var connectNotification: IOBluetoothUserNotification?
    private var disconnectNotifications: [String: IOBluetoothUserNotification] = [:]
    private var startedAt = Date.distantFuture

    func start() {
        guard connectNotification == nil else { return }
        startedAt = Date()
        connectNotification = IOBluetoothDevice.register(
            forConnectNotifications: self,
            selector: #selector(deviceConnected(_:device:))
        )
    }

    @objc private func deviceConnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        let address = device.addressString ?? UUID().uuidString
        disconnectNotifications[address] = device.register(
            forDisconnectNotification: self,
            selector: #selector(deviceDisconnected(_:device:))
        )
        // Devices already connected at launch are reported right away: stay quiet for those.
        guard Date().timeIntervalSince(startedAt) > 3 else { return }
        // Battery values arrive a moment after the connection.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.announce(device, connected: true)
        }
    }

    @objc private func deviceDisconnected(_ notification: IOBluetoothUserNotification, device: IOBluetoothDevice) {
        notification.unregister()
        if let address = device.addressString { disconnectNotifications[address] = nil }
        announce(device, connected: false)
    }

    private func announce(_ device: IOBluetoothDevice, connected: Bool) {
        guard Defaults[.bluetoothActivityEnabled] else { return }
        ClaudeBridge.shared.showBluetooth(symbol: Self.symbol(for: device),
                                          battery: connected ? Self.battery(of: device) : nil,
                                          connected: connected)
    }

    /// Battery level exposed by Apple's Bluetooth stack for audio devices (not public API, read defensively).
    private static func battery(of device: IOBluetoothDevice) -> Int? {
        let keys = ["batteryPercentCombined", "batteryPercentSingle", "batteryPercentLeft", "batteryPercentRight"]
        let values = keys.compactMap { key -> Int? in
            guard device.responds(to: NSSelectorFromString(key)),
                  let value = device.value(forKey: key) as? NSNumber, value.intValue > 0 else { return nil }
            return value.intValue
        }
        return values.first
    }

    private static func symbol(for device: IOBluetoothDevice) -> String {
        let name = (device.name ?? "").lowercased()
        if name.contains("airpods max") { return "airpodsmax" }
        if name.contains("airpods pro") { return "airpodspro" }
        if name.contains("airpods") { return "airpods" }
        switch device.deviceClassMajor {
        case 0x04: return "headphones"                           // audio
        case 0x05:                                               // peripheral
            return name.contains("mouse") || name.contains("souris") ? "computermouse.fill" : "keyboard.fill"
        case 0x02: return "iphone"                               // phone
        default: return "dot.radiowaves.left.and.right"
        }
    }
}
