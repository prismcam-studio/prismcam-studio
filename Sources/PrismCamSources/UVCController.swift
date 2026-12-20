import Foundation
import CoreFoundation
import IOKit
import IOKit.usb
import PrismCamCore

/// Hardware USB Video Class (UVC 1.1 / 1.5) camera controller using macOS IOKit USB interfaces.
public final class UVCController {
    private let transferLock = NSLock()

    // MARK: - UVC Spec Constants

    private enum UVCConstants {
        // USB Video Interface Class / SubClass (USB Device Class Definition for Video Devices 1.1/1.5)
        static let videoInterfaceClass: UInt8 = 0x0E
        static let videoControlSubClass: UInt8 = 0x01

        // Default Entity / Unit IDs (overridden dynamically when USB config descriptors are available)
        static let defaultCameraTerminalID: UInt8 = 0x01
        static let defaultProcessingUnitID: UInt8 = 0x02

        // UVC Class-Specific Request Codes
        static let requestSetCur: UInt8 = 0x01
        static let requestGetCur: UInt8 = 0x81
        static let requestGetMin: UInt8 = 0x82
        static let requestGetMax: UInt8 = 0x83
        static let requestGetDef: UInt8 = 0x87

        // bmRequestType for UVC class-specific interface control transfers
        static let bmRequestTypeSetInterface: UInt8 = 0x21 // Host-to-Device | Class | Interface
        static let bmRequestTypeGetInterface: UInt8 = 0xA1 // Device-to-Host | Class | Interface

        // Companion Auto-Mode Selectors (best-effort switched to manual before manual SET_CUR)
        static let ctAutoExposureModeSelector: UInt8 = 0x02 // 1 byte: 0x01 = Manual Mode
        static let ctFocusAutoSelector: UInt8 = 0x08        // 1 byte: 0x00 = Manual Focus
        static let puWhiteBalanceAutoSelector: UInt8 = 0x0B // 1 byte: 0x00 = Manual White Balance

        // USB Descriptor Types / Subtypes for dynamic entity discovery
        static let descriptorTypeInterface: UInt8 = 0x04
        static let descriptorTypeCSInterface: UInt8 = 0x24
        static let vcSubtypeInputTerminal: UInt8 = 0x02
        static let vcSubtypeProcessingUnit: UInt8 = 0x05
        static let terminalTypeCamera: UInt16 = 0x0201
    }

    // IOKit COM / CFPlugIn UUIDs (from <IOKit/IOCFPlugIn.h> and <IOKit/usb/IOUSBLib.h>)
    private static let kIOCFPlugInInterfaceUUID: CFUUID = CFUUIDGetConstantUUIDWithBytes(
        kCFAllocatorDefault,
        0xC2, 0x44, 0xE8, 0x58, 0x10, 0x9C, 0x11, 0xD4,
        0x91, 0xD4, 0x00, 0x50, 0xE4, 0xC6, 0x42, 0x6F
    )

    private static let kIOUSBDeviceUserClientTypeUUID: CFUUID = CFUUIDGetConstantUUIDWithBytes(
        kCFAllocatorDefault,
        0x9D, 0xC7, 0xB7, 0x80, 0x9E, 0xC0, 0x11, 0xD4,
        0xA5, 0x4F, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61
    )

    private static let kIOUSBInterfaceUserClientTypeUUID: CFUUID = CFUUIDGetConstantUUIDWithBytes(
        kCFAllocatorDefault,
        0x2D, 0x97, 0x86, 0xC6, 0x9E, 0xF3, 0x11, 0xD4,
        0xAD, 0x51, 0x00, 0x0A, 0x27, 0x05, 0x28, 0x61
    )

    private static let kIOUSBDeviceInterface182UUID: CFUUID = CFUUIDGetConstantUUIDWithBytes(
        kCFAllocatorDefault,
        0x15, 0x2F, 0xC4, 0x96, 0x48, 0x91, 0x11, 0xD5,
        0x9D, 0x52, 0x00, 0x0A, 0x27, 0x80, 0x1E, 0x86
    )

    private static let kIOUSBInterfaceInterface190UUID: CFUUID = CFUUIDGetConstantUUIDWithBytes(
        kCFAllocatorDefault,
        0x8F, 0xDB, 0x84, 0x55, 0x74, 0xA6, 0x11, 0xD6,
        0x97, 0xB1, 0x00, 0x30, 0x65, 0xD3, 0x60, 0x8E
    )

    public init() {}

    // MARK: - Pure Testable UVC Descriptor Metadata

    /// Returns canonical UVC 1.1/1.5 unit ID, control selector, wire payload length in bytes, and signedness.
    /// - Camera Terminal (CT) controls use canonical unitID `0x01`.
    /// - Processing Unit (PU) controls use canonical unitID `0x02`.
    public static func uvcSelectorMetadata(for control: UVCControlID) -> (unitID: UInt8, selector: UInt8, byteLength: Int, isSigned: Bool) {
        switch control {
        // Processing Unit Controls (UVC 1.1/1.5 Table A-13)
        case .backlightCompensation:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x01, byteLength: 2, isSigned: false)
        case .brightness:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x02, byteLength: 2, isSigned: true)
        case .contrast:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x03, byteLength: 2, isSigned: false)
        case .gain:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x04, byteLength: 2, isSigned: false)
        case .powerLineFrequency:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x05, byteLength: 1, isSigned: false)
        case .saturation:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x07, byteLength: 2, isSigned: false)
        case .sharpness:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x08, byteLength: 2, isSigned: false)
        case .whiteBalanceTemp:
            return (unitID: UVCConstants.defaultProcessingUnitID, selector: 0x0A, byteLength: 2, isSigned: false)

        // Camera Terminal Controls (UVC 1.1/1.5 Table A-12)
        case .exposureAbsolute:
            return (unitID: UVCConstants.defaultCameraTerminalID, selector: 0x04, byteLength: 4, isSigned: false)
        case .focusAbsolute:
            return (unitID: UVCConstants.defaultCameraTerminalID, selector: 0x06, byteLength: 2, isSigned: false)
        case .zoomAbsolute:
            return (unitID: UVCConstants.defaultCameraTerminalID, selector: 0x0B, byteLength: 2, isSigned: false)
        case .panAbsolute:
            // CT_PANTILT_ABSOLUTE_CONTROL (0x0D) carries 8 bytes: 4-byte signed pan + 4-byte signed tilt
            return (unitID: UVCConstants.defaultCameraTerminalID, selector: 0x0D, byteLength: 8, isSigned: true)
        case .tiltAbsolute:
            return (unitID: UVCConstants.defaultCameraTerminalID, selector: 0x0D, byteLength: 8, isSigned: true)
        }
    }

    /// Parses raw USB Configuration Descriptor bytes to extract actual Camera Terminal ID,
    /// Processing Unit ID, and Video Control Interface number.
    public static func parseUVCUnitIDs(
        from descriptorBytes: [UInt8]
    ) -> (cameraTerminalID: UInt8, processingUnitID: UInt8, videoControlInterface: UInt8)? {
        var offset = 0
        var inVideoControl = false
        var foundVideoControl = false
        var vcInterfaceNumber: UInt8 = 0
        var cameraTerminalID = UVCConstants.defaultCameraTerminalID
        var processingUnitID = UVCConstants.defaultProcessingUnitID

        while offset + 2 <= descriptorBytes.count {
            let length = Int(descriptorBytes[offset])
            if length < 2 || offset + length > descriptorBytes.count {
                break
            }
            let descriptorType = descriptorBytes[offset + 1]

            if descriptorType == UVCConstants.descriptorTypeInterface && length >= 9 {
                let interfaceNumber = descriptorBytes[offset + 2]
                let interfaceClass = descriptorBytes[offset + 5]
                let interfaceSubClass = descriptorBytes[offset + 6]
                if interfaceClass == UVCConstants.videoInterfaceClass &&
                    interfaceSubClass == UVCConstants.videoControlSubClass {
                    inVideoControl = true
                    foundVideoControl = true
                    vcInterfaceNumber = interfaceNumber
                } else {
                    inVideoControl = false
                }
            } else if inVideoControl && descriptorType == UVCConstants.descriptorTypeCSInterface && length >= 4 {
                let subtype = descriptorBytes[offset + 2]
                if subtype == UVCConstants.vcSubtypeInputTerminal && length >= 8 {
                    let terminalID = descriptorBytes[offset + 3]
                    let terminalType = UInt16(descriptorBytes[offset + 4]) | (UInt16(descriptorBytes[offset + 5]) << 8)
                    if terminalType == UVCConstants.terminalTypeCamera {
                        cameraTerminalID = terminalID
                    }
                } else if subtype == UVCConstants.vcSubtypeProcessingUnit && length >= 4 {
                    processingUnitID = descriptorBytes[offset + 3]
                }
            }

            offset += length
        }

        guard foundVideoControl else { return nil }
        return (cameraTerminalID, processingUnitID, vcInterfaceNumber)
    }

    // MARK: - Device Discovery

    /// Scans the macOS IORegistry for USB devices exposing a UVC Video Control interface
    /// (`bInterfaceClass == 0x0E`, `bInterfaceSubClass == 0x01`) or USB Video Class device descriptors.
    public func discoverUVCDevices() -> [DiscoveredUVCDevice] {
        var discovered: [DiscoveredUVCDevice] = []
        var seenLocations = Set<UInt32>()

        // Primary scan via standard kIOUSBDeviceClassName; secondary scan for Apple Silicon IOUSBHostDevice.
        let matchingClassNames: [String] = [kIOUSBDeviceClassName, "IOUSBHostDevice"]

        for className in matchingClassNames {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
            guard kr == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(iterator) }

            while true {
                let usbDevice = IOIteratorNext(iterator)
                if usbDevice == 0 { break }
                defer { IOObjectRelease(usbDevice) }

                guard let locationID = Self.uint32Property("locationID", on: usbDevice),
                      locationID != 0,
                      !seenLocations.contains(locationID) else {
                    continue
                }

                let hasVideoControl: Bool
                if let vcService = Self.findVideoControlInterfaceService(under: usbDevice) {
                    IOObjectRelease(vcService)
                    hasVideoControl = true
                } else {
                    hasVideoControl = false
                }
                let deviceClass = Self.uint8Property("bDeviceClass", on: usbDevice)
                let isVideoClassDevice = deviceClass == UVCConstants.videoInterfaceClass

                guard hasVideoControl || isVideoClassDevice else { continue }

                let vendorID = Self.uint16Property("idVendor", on: usbDevice) ?? 0
                let productID = Self.uint16Property("idProduct", on: usbDevice) ?? 0
                let productName = Self.productName(for: usbDevice)

                seenLocations.insert(locationID)
                discovered.append(
                    DiscoveredUVCDevice(
                        name: productName,
                        vendorID: vendorID,
                        productID: productID,
                        locationID: locationID
                    )
                )
            }
        }

        return discovered.sorted { lhs, rhs in
            if lhs.name != rhs.name {
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            return lhs.locationID < rhs.locationID
        }
    }

    // MARK: - Capability Query & Control Transfers

    /// Queries all UVC Processing Unit & Camera Terminal controls (`UVCControlID.allCases`)
    /// supported by the USB camera at `locationID`. Safely returns `[]` if unavailable.
    public func queryCapabilities(locationID: UInt32) -> [UVCCapabilityRange] {
        guard locationID != 0 else { return [] }

        transferLock.lock()
        defer { transferLock.unlock() }

        guard let session = openControlSession(locationID: locationID) else {
            return []
        }
        defer { session.close() }

        var results: [UVCCapabilityRange] = []

        for control in UVCControlID.allCases {
            let meta = Self.uvcSelectorMetadata(for: control)
            let unitID = session.resolvedUnitID(for: control, defaultUnitID: meta.unitID)

            guard let minVal = readControlValue(
                session: session,
                control: control,
                unitID: unitID,
                selector: meta.selector,
                byteLength: meta.byteLength,
                isSigned: meta.isSigned,
                request: UVCConstants.requestGetMin
            ),
            let maxVal = readControlValue(
                session: session,
                control: control,
                unitID: unitID,
                selector: meta.selector,
                byteLength: meta.byteLength,
                isSigned: meta.isSigned,
                request: UVCConstants.requestGetMax
            ),
            let curVal = readControlValue(
                session: session,
                control: control,
                unitID: unitID,
                selector: meta.selector,
                byteLength: meta.byteLength,
                isSigned: meta.isSigned,
                request: UVCConstants.requestGetCur
            ) else {
                continue
            }

            let defVal = readControlValue(
                session: session,
                control: control,
                unitID: unitID,
                selector: meta.selector,
                byteLength: meta.byteLength,
                isSigned: meta.isSigned,
                request: UVCConstants.requestGetDef
            ) ?? curVal

            guard minVal <= maxVal else { continue }

            results.append(
                UVCCapabilityRange(
                    control: control,
                    minValue: minVal,
                    maxValue: maxVal,
                    defaultValue: defVal,
                    currentValue: curVal
                )
            )
        }

        return results
    }

    /// Sends a UVC `SET_CUR` (0x01) control transfer to set a hardware camera parameter.
    @discardableResult
    public func setControl(_ control: UVCControlID, value: Int32, locationID: UInt32) -> Bool {
        guard locationID != 0 else { return false }

        transferLock.lock()
        defer { transferLock.unlock() }

        guard let session = openControlSession(locationID: locationID) else {
            return false
        }
        defer { session.close() }

        let meta = Self.uvcSelectorMetadata(for: control)
        let unitID = session.resolvedUnitID(for: control, defaultUnitID: meta.unitID)

        // Best-effort switch paired auto modes to manual so firmware accepts manual SET_CUR
        prepareManualModeIfNeeded(session: session, for: control, unitID: unitID)

        var payload: [UInt8]
        if control == .panAbsolute || control == .tiltAbsolute {
            // Read-modify-write 8-byte Pan/Tilt payload to preserve the companion axis
            var existing = [UInt8](repeating: 0, count: 8)
            _ = performControlTransfer(
                interface: session.usbInterface,
                interfaceNumber: session.interfaceNumber,
                unitID: unitID,
                selector: meta.selector,
                request: UVCConstants.requestGetCur,
                data: &existing
            )
            payload = existing
            let encoded = Self.encodeLittleEndian(value: value, byteLength: 4)
            let startOffset = (control == .panAbsolute) ? 0 : 4
            for i in 0..<4 {
                payload[startOffset + i] = encoded[i]
            }
        } else {
            payload = Self.encodeLittleEndian(value: value, byteLength: meta.byteLength)
        }

        return performControlTransfer(
            interface: session.usbInterface,
            interfaceNumber: session.interfaceNumber,
            unitID: unitID,
            selector: meta.selector,
            request: UVCConstants.requestSetCur,
            data: &payload
        )
    }

    /// Resets every supported UVC control on the device at `locationID` back to its firmware default (`GET_DEF`).
    public func resetAllToDefaults(locationID: UInt32) {
        let capabilities = queryCapabilities(locationID: locationID)
        for capability in capabilities {
            _ = setControl(capability.control, value: capability.defaultValue, locationID: locationID)
        }
    }

    // MARK: - Control Session Management

    private struct UVCControlSession {
        let usbInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface190>?>
        let interfaceNumber: UInt8
        let cameraTerminalID: UInt8
        let processingUnitID: UInt8

        func resolvedUnitID(for control: UVCControlID, defaultUnitID: UInt8) -> UInt8 {
            switch control {
            case .exposureAbsolute, .focusAbsolute, .zoomAbsolute, .panAbsolute, .tiltAbsolute:
                return cameraTerminalID
            case .brightness, .contrast, .saturation, .sharpness, .gain,
                 .backlightCompensation, .powerLineFrequency, .whiteBalanceTemp:
                return processingUnitID
            }
        }

        func close() {
            if let vtable = usbInterface.pointee {
                _ = vtable.pointee.Release(usbInterface)
            }
        }
    }

    private func openControlSession(locationID: UInt32) -> UVCControlSession? {
        guard let located = Self.locateUVCDeviceAndInterface(locationID: locationID) else {
            return nil
        }
        defer {
            if located.deviceService != 0 {
                IOObjectRelease(located.deviceService)
            }
            IOObjectRelease(located.interfaceService)
        }

        // Parse actual CT/PU entity IDs from device config descriptors when accessible
        var cameraTerminalID = UVCConstants.defaultCameraTerminalID
        var processingUnitID = UVCConstants.defaultProcessingUnitID
        var interfaceNumber = Self.uint8Property("bInterfaceNumber", on: located.interfaceService) ?? 0

        if located.deviceService != 0,
           let parsed = Self.inspectDeviceDescriptorUnitIDs(deviceService: located.deviceService) {
            cameraTerminalID = parsed.cameraTerminalID
            processingUnitID = parsed.processingUnitID
            interfaceNumber = parsed.videoControlInterface
        }

        guard let usbInterface = Self.createUSBInterface190(for: located.interfaceService) else {
            return nil
        }

        // Refine interfaceNumber directly from IOUSBInterfaceInterface190 if available
        if let vtable = usbInterface.pointee {
            var queriedInterfaceNum: UInt8 = interfaceNumber
            if vtable.pointee.GetInterfaceNumber(usbInterface, &queriedInterfaceNum) == kIOReturnSuccess {
                interfaceNumber = queriedInterfaceNum
            }
        }

        return UVCControlSession(
            usbInterface: usbInterface,
            interfaceNumber: interfaceNumber,
            cameraTerminalID: cameraTerminalID,
            processingUnitID: processingUnitID
        )
    }

    // MARK: - Low-Level USB Control Transfer Helpers

    private func prepareManualModeIfNeeded(session: UVCControlSession, for control: UVCControlID, unitID: UInt8) {
        switch control {
        case .whiteBalanceTemp:
            var manual: [UInt8] = [0x00]
            _ = performControlTransfer(
                interface: session.usbInterface,
                interfaceNumber: session.interfaceNumber,
                unitID: unitID,
                selector: UVCConstants.puWhiteBalanceAutoSelector,
                request: UVCConstants.requestSetCur,
                data: &manual
            )
        case .exposureAbsolute:
            var manual: [UInt8] = [0x01] // D0 = Manual Exposure Mode
            _ = performControlTransfer(
                interface: session.usbInterface,
                interfaceNumber: session.interfaceNumber,
                unitID: unitID,
                selector: UVCConstants.ctAutoExposureModeSelector,
                request: UVCConstants.requestSetCur,
                data: &manual
            )
        case .focusAbsolute:
            var manual: [UInt8] = [0x00]
            _ = performControlTransfer(
                interface: session.usbInterface,
                interfaceNumber: session.interfaceNumber,
                unitID: unitID,
                selector: UVCConstants.ctFocusAutoSelector,
                request: UVCConstants.requestSetCur,
                data: &manual
            )
        default:
            break
        }
    }

    private func readControlValue(
        session: UVCControlSession,
        control: UVCControlID,
        unitID: UInt8,
        selector: UInt8,
        byteLength: Int,
        isSigned: Bool,
        request: UInt8
    ) -> Int32? {
        guard byteLength > 0 && byteLength <= 8 else { return nil }
        var buffer = [UInt8](repeating: 0, count: byteLength)

        let ok = performControlTransfer(
            interface: session.usbInterface,
            interfaceNumber: session.interfaceNumber,
            unitID: unitID,
            selector: selector,
            request: request,
            data: &buffer
        )
        guard ok else { return nil }

        if control == .panAbsolute && byteLength == 8 {
            return Self.decodeLittleEndian(bytes: Array(buffer[0..<4]), isSigned: true)
        }
        if control == .tiltAbsolute && byteLength == 8 {
            return Self.decodeLittleEndian(bytes: Array(buffer[4..<8]), isSigned: true)
        }
        return Self.decodeLittleEndian(bytes: buffer, isSigned: isSigned)
    }

    private func performControlTransfer(
        interface: UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface190>?>,
        interfaceNumber: UInt8,
        unitID: UInt8,
        selector: UInt8,
        request: UInt8,
        data: inout [UInt8]
    ) -> Bool {
        guard let vtable = interface.pointee else { return false }
        let isSet = (request == UVCConstants.requestSetCur)
        let bmRequestType = isSet
            ? UVCConstants.bmRequestTypeSetInterface
            : UVCConstants.bmRequestTypeGetInterface
        let wValue = UInt16(selector) << 8
        let wIndex = (UInt16(unitID) << 8) | UInt16(interfaceNumber)
        let expectedLength = data.count

        func sendTransfer(_ buffer: inout [UInt8]) -> (IOReturn, UInt32) {
            buffer.withUnsafeMutableBytes { rawBuffer in
                var devRequest = IOUSBDevRequest(
                    bmRequestType: bmRequestType,
                    bRequest: request,
                    wValue: wValue,
                    wIndex: wIndex,
                    wLength: UInt16(expectedLength),
                    pData: rawBuffer.baseAddress,
                    wLenDone: 0
                )
                let status = vtable.pointee.ControlRequest(interface, 0, &devRequest)
                return (status, devRequest.wLenDone)
            }
        }

        // Sending UVC class requests on control pipe 0 usually works without seizing exclusive access
        // (preserving live AVCaptureSession streaming). If the driver requires open state, open briefly.
        var (status, lenDone) = sendTransfer(&data)
        if status == kIOReturnNotOpen {
            if vtable.pointee.USBInterfaceOpen(interface) == kIOReturnSuccess {
                defer { _ = vtable.pointee.USBInterfaceClose(interface) }
                (status, lenDone) = sendTransfer(&data)
            }
        }

        guard status == kIOReturnSuccess else { return false }
        if !isSet {
            return Int(lenDone) >= expectedLength
        }
        return true
    }

    // MARK: - Little-Endian Integer Codec

    static func decodeLittleEndian(bytes: [UInt8], isSigned: Bool) -> Int32 {
        switch bytes.count {
        case 1:
            return isSigned ? Int32(Int8(bitPattern: bytes[0])) : Int32(bytes[0])
        case 2:
            let raw = UInt16(bytes[0]) | (UInt16(bytes[1]) << 8)
            return isSigned ? Int32(Int16(bitPattern: raw)) : Int32(raw)
        case 4:
            let raw = UInt32(bytes[0])
                | (UInt32(bytes[1]) << 8)
                | (UInt32(bytes[2]) << 16)
                | (UInt32(bytes[3]) << 24)
            return isSigned ? Int32(bitPattern: raw) : Int32(clamping: raw)
        default:
            var acc: UInt32 = 0
            for idx in 0..<min(bytes.count, 4) {
                acc |= UInt32(bytes[idx]) << (idx * 8)
            }
            return isSigned ? Int32(bitPattern: acc) : Int32(clamping: acc)
        }
    }

    static func encodeLittleEndian(value: Int32, byteLength: Int) -> [UInt8] {
        let bits = UInt32(bitPattern: value)
        var bytes = [UInt8](repeating: 0, count: max(1, byteLength))
        for idx in 0..<min(bytes.count, 4) {
            bytes[idx] = UInt8(truncatingIfNeeded: bits >> (idx * 8))
        }
        return bytes
    }

    // MARK: - IOKit Service Lookup & Descriptor Inspection

    private static func locateUVCDeviceAndInterface(
        locationID: UInt32
    ) -> (deviceService: io_service_t, interfaceService: io_service_t)? {
        let matchingClassNames: [String] = [kIOUSBDeviceClassName, "IOUSBHostDevice"]

        for className in matchingClassNames {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }

            while true {
                let device = IOIteratorNext(iterator)
                if device == 0 { break }

                if let devLoc = uint32Property("locationID", on: device), devLoc == locationID,
                   let vcInterface = findVideoControlInterfaceService(under: device) {
                    return (deviceService: device, interfaceService: vcInterface)
                }
                IOObjectRelease(device)
            }
        }

        // Fallback: scan USB interfaces directly for matching locationID + Video Control class/subclass
        let interfaceClassNames: [String] = [kIOUSBInterfaceClassName, "IOUSBHostInterface"]
        for className in interfaceClassNames {
            guard let matching = IOServiceMatching(className) else { continue }
            var iterator: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iterator) }

            while true {
                let iface = IOIteratorNext(iterator)
                if iface == 0 { break }

                let ifaceLoc = uint32Property("locationID", on: iface)
                let cls = uint8Property("bInterfaceClass", on: iface)
                let sub = uint8Property("bInterfaceSubClass", on: iface)

                if ifaceLoc == locationID &&
                    cls == UVCConstants.videoInterfaceClass &&
                    sub == UVCConstants.videoControlSubClass {
                    return (deviceService: 0, interfaceService: iface)
                }
                IOObjectRelease(iface)
            }
        }

        return nil
    }

    /// Walks the IOKit service plane beneath `deviceService` and returns a retained `io_service_t`
    /// for its Video Control interface (`bInterfaceClass == 0x0E`, `bInterfaceSubClass == 0x01`).
    private static func findVideoControlInterfaceService(under deviceService: io_service_t) -> io_service_t? {
        var childIterator: io_iterator_t = 0
        let kr = IORegistryEntryCreateIterator(
            deviceService,
            kIOServicePlane,
            IOOptionBits(kIORegistryIterateRecursively),
            &childIterator
        )
        guard kr == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(childIterator) }

        while true {
            let entry = IOIteratorNext(childIterator)
            if entry == 0 { break }

            let cls = uint8Property("bInterfaceClass", on: entry)
            let sub = uint8Property("bInterfaceSubClass", on: entry)
            if cls == UVCConstants.videoInterfaceClass && sub == UVCConstants.videoControlSubClass {
                return entry // caller releases
            }
            IOObjectRelease(entry)
        }

        return nil
    }

    private static func createUSBInterface190(
        for interfaceService: io_service_t
    ) -> UnsafeMutablePointer<UnsafeMutablePointer<IOUSBInterfaceInterface190>?>? {
        var plugInInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0

        let kr = IOCreatePlugInInterfaceForService(
            interfaceService,
            kIOUSBInterfaceUserClientTypeUUID,
            kIOCFPlugInInterfaceUUID,
            &plugInInterface,
            &score
        )
        guard kr == kIOReturnSuccess, let plugIn = plugInInterface, let vtable = plugIn.pointee else {
            return nil
        }
        defer { _ = IODestroyPlugInInterface(plugIn) }

        var rawPtr: UnsafeMutableRawPointer?
        let hr = withUnsafeMutablePointer(to: &rawPtr) { outPtr in
            vtable.pointee.QueryInterface(
                plugIn,
                CFUUIDGetUUIDBytes(kIOUSBInterfaceInterface190UUID),
                outPtr
            )
        }
        guard hr == 0, let validPtr = rawPtr else {
            return nil
        }
        return validPtr.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBInterfaceInterface190>?.self)
    }

    private static func inspectDeviceDescriptorUnitIDs(
        deviceService: io_service_t
    ) -> (cameraTerminalID: UInt8, processingUnitID: UInt8, videoControlInterface: UInt8)? {
        var plugInInterface: UnsafeMutablePointer<UnsafeMutablePointer<IOCFPlugInInterface>?>?
        var score: Int32 = 0

        let kr = IOCreatePlugInInterfaceForService(
            deviceService,
            kIOUSBDeviceUserClientTypeUUID,
            kIOCFPlugInInterfaceUUID,
            &plugInInterface,
            &score
        )
        guard kr == kIOReturnSuccess, let plugIn = plugInInterface, let vtable = plugIn.pointee else {
            return nil
        }
        defer { _ = IODestroyPlugInInterface(plugIn) }

        var rawPtr: UnsafeMutableRawPointer?
        let hr = withUnsafeMutablePointer(to: &rawPtr) { outPtr in
            vtable.pointee.QueryInterface(
                plugIn,
                CFUUIDGetUUIDBytes(kIOUSBDeviceInterface182UUID),
                outPtr
            )
        }
        guard hr == 0, let validPtr = rawPtr else { return nil }

        let usbDevice = validPtr.assumingMemoryBound(to: UnsafeMutablePointer<IOUSBDeviceInterface182>?.self)
        guard let devVtable = usbDevice.pointee else { return nil }
        defer { _ = devVtable.pointee.Release(usbDevice) }

        var numConfigs: UInt8 = 0
        guard devVtable.pointee.GetNumberOfConfigurations(usbDevice, &numConfigs) == kIOReturnSuccess,
              numConfigs > 0 else {
            return nil
        }

        for configIndex in 0..<numConfigs {
            var configDescPtr: IOUSBConfigurationDescriptorPtr?
            let descResult = devVtable.pointee.GetConfigurationDescriptorPtr(usbDevice, configIndex, &configDescPtr)
            guard descResult == kIOReturnSuccess, let descPtr = configDescPtr else { continue }

            let totalLength = Int(CFSwapInt16LittleToHost(descPtr.pointee.wTotalLength))
            guard totalLength >= MemoryLayout<IOUSBConfigurationDescriptor>.size && totalLength <= 65535 else {
                continue
            }

            let rawBuffer = UnsafeRawBufferPointer(start: UnsafeRawPointer(descPtr), count: totalLength)
            let bytes = Array(rawBuffer)
            if let parsed = parseUVCUnitIDs(from: bytes) {
                return parsed
            }
        }

        return nil
    }

    // MARK: - IORegistry Property Readers

    private static func numberProperty(_ key: String, on entry: io_registry_entry_t) -> NSNumber? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return unmanaged.takeRetainedValue() as? NSNumber
    }

    private static func uint8Property(_ key: String, on entry: io_registry_entry_t) -> UInt8? {
        numberProperty(key, on: entry)?.uint8Value
    }

    private static func uint16Property(_ key: String, on entry: io_registry_entry_t) -> UInt16? {
        numberProperty(key, on: entry)?.uint16Value
    }

    private static func uint32Property(_ key: String, on entry: io_registry_entry_t) -> UInt32? {
        numberProperty(key, on: entry)?.uint32Value
    }

    private static func stringProperty(_ key: String, on entry: io_registry_entry_t) -> String? {
        guard let unmanaged = IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0) else {
            return nil
        }
        return unmanaged.takeRetainedValue() as? String
    }

    private static func productName(for entry: io_registry_entry_t) -> String {
        for key in ["USB Product Name", "kUSBProductString", "Product Name"] {
            if let value = stringProperty(key, on: entry)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !value.isEmpty {
                return value
            }
        }

        var nameBuffer = [CChar](repeating: 0, count: 128)
        if IORegistryEntryGetName(entry, &nameBuffer) == KERN_SUCCESS {
            let fallback = String(cString: nameBuffer).trimmingCharacters(in: .whitespacesAndNewlines)
            if !fallback.isEmpty {
                return fallback
            }
        }
        return "USB UVC Camera"
    }
}
