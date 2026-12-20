import Foundation
import CoreVideo
import CoreImage

/// High-throughput lock-free single-writer / multi-reader shared-memory ring buffer
/// for transferring rendered BGRA frames from PrismCam Studio to the CoreMediaIO
/// Virtual Camera Extension (and external local consumers).
public final class SharedFrameBridge {
    public static let magic: UInt32 = 0x5043414D // "PCAM"
    public static let version: UInt32 = 1
    public static let headerSize = 64
    public static let maxWidth = 3840
    public static let maxHeight = 2160
    public static let maxFrameBytes = maxWidth * maxHeight * 4
    public static let slotCount = 2
    public static let totalMappedSize = headerSize + (maxFrameBytes * slotCount)

    public struct Header {
        public var magic: UInt32
        public var version: UInt32
        public var width: UInt32
        public var height: UInt32
        public var bytesPerRow: UInt32
        public var activeSlot: UInt32
        public var sequenceNumber: UInt64
        public var timestampNanos: UInt64
        public var fps: UInt32
        public var reserved: (UInt32, UInt32, UInt32, UInt32, UInt32, UInt32, UInt32)
    }

    public static var defaultSharedFileURL: URL {
        // Supports signed Team-prefixed App Group containers (both app and CMIO System Extension),
        // falling back cleanly to /tmp for unsigned local development builds.
        var candidateGroupIDs: [String] = []
        if let plistGroup = Bundle.main.object(forInfoDictionaryKey: "PrismCamAppGroupIdentifier") as? String,
           !plistGroup.isEmpty,
           !plistGroup.contains("$(") {
            candidateGroupIDs.append(plistGroup)
        }
        candidateGroupIDs.append("group.dev.aimickyj.prismcam")
        candidateGroupIDs.append("group.com.prismcam.studio")

        for groupID in candidateGroupIDs {
            if let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) {
                return container.appendingPathComponent("prismcam_frame_bridge.shm")
            }
        }
        return FileManager.default.temporaryDirectory
            .appendingPathComponent("prismcam_frame_bridge.shm")
    }

    public let fileURL: URL
    private var fileDescriptor: Int32 = -1
    private var mappedPointer: UnsafeMutableRawPointer?
    private let lock = NSLock()
    private var sequence: UInt64 = 0

    public init(fileURL: URL = SharedFrameBridge.defaultSharedFileURL) {
        self.fileURL = fileURL
    }

    deinit {
        close()
    }

    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return mappedPointer != nil
    }

    @discardableResult
    public func openForWriting() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if mappedPointer != nil { return true }

        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let fd = Darwin.open(fileURL.path, O_RDWR | O_CREAT | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { return false }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid() else {
            Darwin.close(fd)
            return false
        }
        _ = fchmod(fd, S_IRUSR | S_IWUSR)

        if ftruncate(fd, off_t(Self.totalMappedSize)) != 0 {
            Darwin.close(fd)
            return false
        }

        let ptr = mmap(nil, Self.totalMappedSize, PROT_READ | PROT_WRITE, MAP_SHARED, fd, 0)
        guard ptr != MAP_FAILED, let validPtr = ptr else {
            Darwin.close(fd)
            return false
        }

        fileDescriptor = fd
        mappedPointer = validPtr

        // Initialize header
        var hdr = validPtr.assumingMemoryBound(to: Header.self).pointee
        if hdr.magic != Self.magic {
            hdr.magic = Self.magic
            hdr.version = Self.version
            hdr.width = 0
            hdr.height = 0
            hdr.bytesPerRow = 0
            hdr.activeSlot = 0
            hdr.sequenceNumber = 0
            hdr.timestampNanos = 0
            hdr.fps = 30
            validPtr.assumingMemoryBound(to: Header.self).pointee = hdr
        }
        return true
    }

    @discardableResult
    public func openForReading() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if mappedPointer != nil { return true }

        let fd = Darwin.open(fileURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return false }

        var st = stat()
        guard fstat(fd, &st) == 0,
              (st.st_mode & S_IFMT) == S_IFREG,
              Int(st.st_size) >= Self.totalMappedSize else {
            Darwin.close(fd)
            return false
        }

        let ptr = mmap(nil, Self.totalMappedSize, PROT_READ, MAP_SHARED, fd, 0)
        guard ptr != MAP_FAILED, let validPtr = ptr else {
            Darwin.close(fd)
            return false
        }

        fileDescriptor = fd
        mappedPointer = validPtr
        return true
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        if let ptr = mappedPointer {
            munmap(ptr, Self.totalMappedSize)
            mappedPointer = nil
        }
        if fileDescriptor >= 0 {
            Darwin.close(fileDescriptor)
            fileDescriptor = -1
        }
    }

    /// Writes a BGRA CVPixelBuffer into the next ring slot and atomically publishes the sequence counter.
    @discardableResult
    public func writeFrame(_ pixelBuffer: CVPixelBuffer, fps: Int = 30) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard let basePtr = mappedPointer else { return false }

        let width = CVPixelBufferGetWidth(pixelBuffer)
        let height = CVPixelBufferGetHeight(pixelBuffer)
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight else { return false }

        CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }
        guard let srcBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return false }

        let srcBytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let dstBytesPerRow = width * 4
        let nextSlot = Int((sequence + 1) % UInt64(Self.slotCount))
        let dstSlotPtr = basePtr.advanced(by: Self.headerSize + nextSlot * Self.maxFrameBytes)

        if srcBytesPerRow == dstBytesPerRow {
            memcpy(dstSlotPtr, srcBase, dstBytesPerRow * height)
        } else {
            for row in 0..<height {
                memcpy(
                    dstSlotPtr.advanced(by: row * dstBytesPerRow),
                    srcBase.advanced(by: row * srcBytesPerRow),
                    dstBytesPerRow
                )
            }
        }

        sequence &+= 1
        let headerPtr = basePtr.assumingMemoryBound(to: Header.self)
        headerPtr.pointee.magic = Self.magic
        headerPtr.pointee.version = Self.version
        headerPtr.pointee.width = UInt32(width)
        headerPtr.pointee.height = UInt32(height)
        headerPtr.pointee.bytesPerRow = UInt32(dstBytesPerRow)
        headerPtr.pointee.fps = UInt32(max(1, fps))
        headerPtr.pointee.timestampNanos = DispatchTime.now().uptimeNanoseconds
        headerPtr.pointee.activeSlot = UInt32(nextSlot)
        OSMemoryBarrier()
        headerPtr.pointee.sequenceNumber = sequence
        return true
    }

    /// Reads the latest frame into a freshly allocated BGRA CVPixelBuffer if sequence changed.
    public func readLatestFrame(lastSequence: inout UInt64) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        guard let basePtr = mappedPointer else { return nil }

        let header = basePtr.assumingMemoryBound(to: Header.self).pointee
        guard header.magic == Self.magic, header.sequenceNumber != 0 else { return nil }
        guard header.sequenceNumber != lastSequence else { return nil }

        let width = Int(header.width)
        let height = Int(header.height)
        let bpr = Int(header.bytesPerRow)
        let slot = Int(header.activeSlot) % Self.slotCount
        guard width > 0, height > 0, width <= Self.maxWidth, height <= Self.maxHeight, bpr >= width * 4 else { return nil }
        let (requiredBytes, overflow) = bpr.multipliedReportingOverflow(by: height)
        guard !overflow, requiredBytes > 0, requiredBytes <= Self.maxFrameBytes else { return nil }

        var pb: CVPixelBuffer?
        let attrs: [String: Any] = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        guard CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attrs as CFDictionary, &pb) == kCVReturnSuccess,
              let pixelBuffer = pb else { return nil }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let dstBase = CVPixelBufferGetBaseAddress(pixelBuffer) else { return nil }

        let srcSlotPtr = basePtr.advanced(by: Self.headerSize + slot * Self.maxFrameBytes)
        let dstBpr = CVPixelBufferGetBytesPerRow(pixelBuffer)
        let copyRowBytes = min(bpr, dstBpr)

        if bpr == dstBpr {
            memcpy(dstBase, srcSlotPtr, bpr * height)
        } else {
            for row in 0..<height {
                memcpy(dstBase.advanced(by: row * dstBpr), srcSlotPtr.advanced(by: row * bpr), copyRowBytes)
            }
        }

        lastSequence = header.sequenceNumber
        return pixelBuffer
    }
}
