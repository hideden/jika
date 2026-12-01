import Foundation
import IOKit.hidsystem
import Security

/// A standard HID Digitizers/Touch Pad. Its owner serializes open, send and close.
final class MacVirtualTrackpad {
    struct Contact: Equatable {
        let id: UInt8
        let x: Double
        let y: Double
    }

    enum DeviceError: Error {
        case missingEntitlement, unavailable, invalidContacts
        case dispatchFailed(IOReturn)
    }

    static var isSupported: Bool {
        #if DEBUG && JIKA_EXPERIMENTAL_TRACKPAD
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.hid.virtual.device" as CFString, nil) as? Bool == true
        #else
        return false
        #endif
    }

    private var device: IOHIDUserDevice?
    private var previous: [Contact] = []

    private init(_ device: IOHIDUserDevice) {
        self.device = device
    }

    static func open() throws -> MacVirtualTrackpad {
        guard isSupported else { throw DeviceError.missingEntitlement }
        let properties: [String: Any] = [
            kIOHIDReportDescriptorKey: descriptor,
            kIOHIDProductKey: "JIKA Virtual Trackpad",
            kIOHIDManufacturerKey: "JIKA"
        ]
        let options = IOOptionBits(IOHIDUserDeviceOptions.createOnActivate.rawValue)
        guard let device = IOHIDUserDeviceCreateWithProperties(nil, properties as CFDictionary, options) else {
            throw DeviceError.unavailable
        }
        IOHIDUserDeviceSetDispatchQueue(device, DispatchQueue(label: "jika.virtual-trackpad.reports"))
        IOHIDUserDeviceRegisterGetReportBlock(device) { type, id, buffer, length in
            guard type == kIOHIDReportTypeFeature, id == 2 else { return kIOReturnUnsupported }
            guard length.pointee >= 2 else { return kIOReturnNoSpace }
            buffer[0] = 2
            buffer[1] = UInt8(maxContacts)
            length.pointee = 2
            return kIOReturnSuccess
        }
        // IOKit requires the device to survive until its cancellation callback.
        let cancellationLease = Unmanaged.passRetained(device)
        IOHIDUserDeviceSetCancelHandler(device) { cancellationLease.release() }
        IOHIDUserDeviceActivate(device)
        let trackpad = MacVirtualTrackpad(device)
        do {
            try trackpad.send([])
        } catch {
            trackpad.close()
            throw error
        }
        return trackpad
    }

    func send(_ contacts: [Contact]) throws {
        guard let device else { throw DeviceError.unavailable }
        let ticks = DispatchTime.now().uptimeNanoseconds / 100_000
        let bytes = try Self.report(previous: previous, current: contacts, scan: UInt16(truncatingIfNeeded: ticks))
        let status = IOHIDUserDeviceHandleReportWithTimeStamp(device, mach_absolute_time(), bytes, bytes.count)
        guard status == kIOReturnSuccess else { throw DeviceError.dispatchFailed(status) }
        previous = contacts
    }

    func close() {
        guard let device else { return }
        if !previous.isEmpty { try? send([]) }
        self.device = nil
        IOHIDUserDeviceCancel(device)
    }

    deinit { close() }

    static let maxContacts = 4
    static let descriptor: Data = {
        var bytes: [UInt8] = [
            0x05, 0x0D, 0x09, 0x05, 0xA1, 0x01, // Digitizers / Touch Pad
            0x85, 0x01                          // Input report 1
        ]
        for _ in 0..<maxContacts {
            bytes += [
                0x09, 0x22, 0xA1, 0x02,         // Finger logical collection
                0x09, 0x42, 0x09, 0x47,         // Tip Switch and Confidence
                0x15, 0, 0x25, 1, 0x75, 1, 0x95, 2, 0x81, 2,
                0x95, 6, 0x81, 3,              // Six padding bits
                0x09, 0x51, 0x25, 3, 0x75, 8, 0x95, 1, 0x81, 2,
                0xA4,                          // Scope the axis globals to this finger
                0x05, 1, 0x26, 0xFF, 0x7F,     // Desktop X/Y, logical range 0...32767
                0x35, 0, 0x55, 0x0E, 0x65, 0x11, 0x75, 16, // 0.01 cm
                0x09, 0x30, 0x46, 0x78, 0x05, 0x81, 2,    // X: 14.0 cm
                0x09, 0x31, 0x46, 0x20, 0x03, 0x81, 2,    // Y: 8.0 cm
                0xB4, 0xC0
            ]
        }
        bytes += [
            0x09, 0x54, 0x25, 4, 0x81, 2,      // Contact Count, including lifts
            0xA4, 0x09, 0x56, 0x26, 0xFF, 0xFF, 0x46, 0xFF, 0xFF,
            0x55, 0x0C, 0x66, 0x01, 0x10,      // Scan Time unit: 10^-4 seconds
            0x75, 16, 0x81, 2, 0xB4,
            0x85, 2, 0x09, 0x55, 0xB1, 2,      // Feature report 2: Contact Count Maximum
            0xC0
        ]
        return Data(bytes)
    }()

    /// Report only real contacts first. Lift events keep their last ID and coordinates.
    static func report(previous: [Contact], current: [Contact], scan: UInt16) throws -> [UInt8] {
        guard current.count <= maxContacts,
              Set(current.map(\.id)).count == current.count,
              current.allSatisfy({ $0.id < maxContacts && (0...1).contains($0.x) && (0...1).contains($0.y) }) else {
            throw DeviceError.invalidContacts
        }
        let lifted = previous.filter { last in !current.contains { $0.id == last.id } }
        var bytes: [UInt8] = [1]
        for (tip, contacts) in [(true, current), (false, lifted)] {
            for contact in contacts {
                bytes += [tip ? 3 : 2, contact.id]
                for coordinate in [contact.x, contact.y] {
                    let value = UInt16((coordinate * 32767).rounded())
                    bytes += [UInt8(truncatingIfNeeded: value), UInt8(value >> 8)]
                }
            }
        }
        let count = current.count + lifted.count
        bytes += Array(repeating: 0, count: (maxContacts - count) * 6)
        bytes += [UInt8(count), UInt8(truncatingIfNeeded: scan), UInt8(scan >> 8)]
        return bytes
    }
}
