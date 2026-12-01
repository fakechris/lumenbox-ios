import Compression
import CoreGraphics
import Foundation
import ImageIO

public struct RFBFrameSnapshot: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let desktopName: String
    public let bgraPixels: Data
    public let frameNumber: UInt64

    public init(width: Int, height: Int, desktopName: String, bgraPixels: Data, frameNumber: UInt64) {
        self.width = width
        self.height = height
        self.desktopName = desktopName
        self.bgraPixels = bgraPixels
        self.frameNumber = frameNumber
    }
}

public enum ReadOnlyRFBClientMessage: Sendable, Equatable {
    case version
    case securityNone
    case clientInit(shared: Bool)
    case setPixelFormat
    case setEncodings
    case framebufferUpdateRequest(incremental: Bool, x: Int, y: Int, width: Int, height: Int)

    func encoded() throws -> Data {
        switch self {
        case .version:
            return Data("RFB 003.008\n".utf8)
        case .securityNone:
            return Data([1])
        case .clientInit(let shared):
            return Data([shared ? 1 : 0])
        case .setPixelFormat:
            return Data([
                0, 0, 0, 0,
                32, 24, 0, 1,
                0, 255, 0, 255, 0, 255,
                16, 8, 0,
                0, 0, 0,
            ])
        case .setEncodings:
            var data = Data([2, 0, 0, 4])
            for encoding in [Int32(7), 1, 0, -223] {
                var value = encoding.bigEndian
                withUnsafeBytes(of: &value) { data.append(contentsOf: $0) }
            }
            return data
        case .framebufferUpdateRequest(let incremental, let x, let y, let width, let height):
            guard [x, y, width, height].allSatisfy({ (0...Int(UInt16.max)).contains($0) }) else {
                throw ReadOnlyRFBError("invalid_update_request", "RFB refresh request is outside the supported range")
            }
            var data = Data([3, incremental ? 1 : 0])
            for value in [x, y, width, height] {
                var encoded = UInt16(value).bigEndian
                withUnsafeBytes(of: &encoded) { data.append(contentsOf: $0) }
            }
            return data
        }
    }
}

public struct RFBDecoderOutput: Sendable, Equatable {
    public var messages: [ReadOnlyRFBClientMessage]
    public var frames: [RFBFrameSnapshot]

    public init(messages: [ReadOnlyRFBClientMessage] = [], frames: [RFBFrameSnapshot] = []) {
        self.messages = messages
        self.frames = frames
    }
}

public struct ReadOnlyRFBError: Error, Sendable, Equatable, LocalizedError {
    public let code: String
    public let message: String

    public var errorDescription: String? { message }

    public init(_ code: String, _ message: String) {
        self.code = code
        self.message = message
    }
}

public actor ReadOnlyRFB38Decoder {
    private static let maxDimension = 4096
    private static let maxPixels = maxDimension * maxDimension
    private static let maxPayloadBytes = maxPixels * 4
    private static let maxNameBytes = 65_536

    private enum Phase {
        case serverBanner
        case securityCount
        case securityTypes(Int)
        case securityFailureLength
        case securityFailureText(Int)
        case securityResult
        case serverInit
        case serverName(Int)
        case serverMessageType
        case framebufferUpdateHeader
        case rectangleHeader
        case rawRectangle(Int)
        case copyRectangle
        case tightControl
        case tightFill
        case tightFilter(compressed: Bool, stream: Int)
        case tightPaletteCount(compressed: Bool, stream: Int)
        case tightPaletteEntries(count: Int, compressed: Bool, stream: Int)
        case tightLength(TightLengthKind)
        case tightJPEG(Int)
        case tightRaw(Int)
        case tightCompressed(Int, stream: Int)
        case colourMapHeader
        case colourMapEntries(Int)
        case cutTextHeader
        case cutText(Int)
    }

    private enum TightLengthKind {
        case jpeg
        case compressed(stream: Int)
    }

    private enum TightFilter {
        case copy
        case palette
        case gradient
    }

    private var buffer = Data()
    private var cursor = 0
    private var phase = Phase.serverBanner
    private var width = 0
    private var height = 0
    private var name = ""
    private var pixels = Data()
    private var frameNumber: UInt64 = 0
    private var remainingRectangles = 0
    private var rectX = 0
    private var rectY = 0
    private var rectWidth = 0
    private var rectHeight = 0
    private var tightFilter = TightFilter.copy
    private var tightPalette: [UInt8] = []
    private var zlibStreams: [TightZlibInflater?] = Array(repeating: nil, count: 4)

    public init() {}

    public func consume(_ chunk: Data) throws -> RFBDecoderOutput {
        guard chunk.count <= Self.maxPayloadBytes else {
            throw ReadOnlyRFBError("frame_too_large", "RFB data chunk exceeds the size limit")
        }
        buffer.append(chunk)
        var output = RFBDecoderOutput()
        while try step(&output) {}
        compactBuffer()
        return output
    }

    public func fullRefreshRequest() -> ReadOnlyRFBClientMessage? {
        guard width > 0, height > 0 else { return nil }
        return .framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: width, height: height)
    }

    private func step(_ output: inout RFBDecoderOutput) throws -> Bool {
        switch phase {
        case .serverBanner:
            guard available >= 12 else { return false }
            let banner = String(decoding: take(12), as: UTF8.self)
            guard banner == "RFB 003.008\n" else {
                throw ReadOnlyRFBError("invalid_rfb_banner", "Expected an RFB 3.8 server banner")
            }
            output.messages.append(.version)
            phase = .securityCount
            return true

        case .securityCount:
            guard available >= 1 else { return false }
            let count = Int(readUInt8())
            phase = count == 0 ? .securityFailureLength : .securityTypes(count)
            return true

        case .securityTypes(let count):
            guard available >= count else { return false }
            let types = take(count)
            guard types.contains(1) else {
                throw ReadOnlyRFBError("unsupported_security_type", "The ticketed desktop did not offer RFB None security")
            }
            output.messages.append(.securityNone)
            phase = .securityResult
            return true

        case .securityFailureLength:
            guard available >= 4 else { return false }
            let length = readUInt32()
            guard length <= Self.maxNameBytes else {
                throw ReadOnlyRFBError("security_failed", "RFB security failure message exceeds the size limit")
            }
            phase = .securityFailureText(length)
            return true

        case .securityFailureText(let length):
            guard available >= length else { return false }
            _ = take(length)
            throw ReadOnlyRFBError("security_failed", "RFB server rejected the ticketed connection")

        case .securityResult:
            guard available >= 4 else { return false }
            let result = readUInt32()
            guard result == 0 else {
                throw ReadOnlyRFBError("security_result_failed", "RFB security negotiation failed")
            }
            output.messages.append(.clientInit(shared: true))
            phase = .serverInit
            return true

        case .serverInit:
            guard available >= 24 else { return false }
            let newWidth = readUInt16()
            let newHeight = readUInt16()
            _ = take(16)
            let nameLength = readUInt32()
            try validateDimensions(width: newWidth, height: newHeight)
            guard nameLength <= Self.maxNameBytes else {
                throw ReadOnlyRFBError("invalid_name_length", "RFB desktop name exceeds the size limit")
            }
            width = newWidth
            height = newHeight
            pixels = Self.blackPixels(width: width, height: height)
            phase = .serverName(nameLength)
            return true

        case .serverName(let length):
            guard available >= length else { return false }
            name = String(decoding: take(length), as: UTF8.self)
            output.messages.append(.setPixelFormat)
            output.messages.append(.setEncodings)
            output.messages.append(.framebufferUpdateRequest(incremental: false, x: 0, y: 0, width: width, height: height))
            phase = .serverMessageType
            return true

        case .serverMessageType:
            guard available >= 1 else { return false }
            switch readUInt8() {
            case 0: phase = .framebufferUpdateHeader
            case 1: phase = .colourMapHeader
            case 2: break
            case 3: phase = .cutTextHeader
            default: throw ReadOnlyRFBError("unknown_server_message", "Unsupported RFB server message")
            }
            return true

        case .framebufferUpdateHeader:
            guard available >= 3 else { return false }
            _ = readUInt8()
            remainingRectangles = readUInt16()
            if remainingRectangles == 0 {
                finishFramebufferUpdate(&output)
            } else {
                phase = .rectangleHeader
            }
            return true

        case .rectangleHeader:
            guard available >= 12 else { return false }
            rectX = readUInt16()
            rectY = readUInt16()
            rectWidth = readUInt16()
            rectHeight = readUInt16()
            let encoding = Int32(truncatingIfNeeded: readUInt32())
            switch encoding {
            case -223:
                try validateDimensions(width: rectWidth, height: rectHeight)
                width = rectWidth
                height = rectHeight
                pixels = Self.blackPixels(width: width, height: height)
                advanceRectangle(&output)
            case 0:
                try validateRectangle()
                let size = rectWidth * rectHeight * 4
                guard size <= Self.maxPayloadBytes else {
                    throw ReadOnlyRFBError("rectangle_too_large", "RFB rectangle exceeds the size limit")
                }
                phase = .rawRectangle(size)
            case 1:
                try validateRectangle()
                phase = .copyRectangle
            case 7:
                try validateRectangle()
                phase = .tightControl
            default:
                throw ReadOnlyRFBError("unsupported_encoding", "The server selected an unsupported RFB encoding")
            }
            return true

        case .rawRectangle(let byteCount):
            guard available >= byteCount else { return false }
            applyRawRectangle(take(byteCount))
            advanceRectangle(&output)
            return true

        case .copyRectangle:
            guard available >= 4 else { return false }
            let sourceX = readUInt16()
            let sourceY = readUInt16()
            try applyCopyRectangle(sourceX: sourceX, sourceY: sourceY)
            advanceRectangle(&output)
            return true

        case .tightControl:
            guard available >= 1 else { return false }
            let control = readUInt8()
            for stream in 0..<4 where control & UInt8(1 << stream) != 0 {
                zlibStreams[stream]?.reset()
            }
            switch control & 0xf0 {
            case 0x80:
                phase = .tightFill
            case 0x90:
                phase = .tightLength(.jpeg)
            case 0xa0:
                tightFilter = .copy
                phase = .tightRaw(rectWidth * rectHeight * 3)
            case 0xe0:
                phase = .tightFilter(compressed: false, stream: 0)
            case 0x00, 0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70:
                let stream = Int((control >> 4) & 0x03)
                if control & 0x40 != 0 {
                    phase = .tightFilter(compressed: true, stream: stream)
                } else {
                    tightFilter = .copy
                    guard tightRawLength >= 12 else {
                        throw ReadOnlyRFBError("invalid_tight_length", "Tight data below 12 bytes must use the uncompressed subencoding")
                    }
                    phase = .tightLength(.compressed(stream: stream))
                }
            default:
                throw ReadOnlyRFBError("unsupported_tight_subencoding", "The server selected an unsupported Tight subencoding")
            }
            return true

        case .tightFill:
            guard available >= 3 else { return false }
            applyTightFill(take(3))
            advanceRectangle(&output)
            return true

        case .tightFilter(let compressed, let stream):
            guard available >= 1 else { return false }
            switch readUInt8() {
            case 0: tightFilter = .copy
            case 1: tightFilter = .palette
            case 2: tightFilter = .gradient
            default: throw ReadOnlyRFBError("unsupported_tight_filter", "The server selected an unsupported Tight filter")
            }
            if case .palette = tightFilter {
                phase = .tightPaletteCount(compressed: compressed, stream: stream)
            } else if compressed {
                guard tightRawLength >= 12 else {
                    throw ReadOnlyRFBError("invalid_tight_length", "Tight data below 12 bytes must use the uncompressed subencoding")
                }
                phase = .tightLength(.compressed(stream: stream))
            } else {
                phase = .tightRaw(tightRawLength)
            }
            return true

        case .tightPaletteCount(let compressed, let stream):
            guard available >= 1 else { return false }
            let count = Int(readUInt8()) + 1
            phase = .tightPaletteEntries(count: count, compressed: compressed, stream: stream)
            return true

        case .tightPaletteEntries(let count, let compressed, let stream):
            guard count <= 256, available >= count * 3 else { return false }
            tightPalette = Array(take(count * 3))
            if compressed {
                guard tightRawLength >= 12 else {
                    throw ReadOnlyRFBError("invalid_tight_length", "Tight data below 12 bytes must use the uncompressed subencoding")
                }
                phase = .tightLength(.compressed(stream: stream))
            } else {
                phase = .tightRaw(tightRawLength)
            }
            return true

        case .tightLength(let kind):
            guard let length = readCompactLength() else { return false }
            guard length > 0, length <= Self.maxPayloadBytes else {
                throw ReadOnlyRFBError("invalid_tight_length", "Tight payload exceeds the size limit")
            }
            switch kind {
            case .jpeg: phase = .tightJPEG(length)
            case .compressed(let stream): phase = .tightCompressed(length, stream: stream)
            }
            return true

        case .tightJPEG(let length):
            guard available >= length else { return false }
            try applyJPEG(take(length))
            advanceRectangle(&output)
            return true

        case .tightRaw(let length):
            guard available >= length else { return false }
            try applyTightPixels(take(length))
            advanceRectangle(&output)
            return true

        case .tightCompressed(let length, let stream):
            guard available >= length else { return false }
            let compressed = take(length)
            let inflater: TightZlibInflater
            if let existing = zlibStreams[stream] {
                inflater = existing
            } else {
                let created = try TightZlibInflater()
                zlibStreams[stream] = created
                inflater = created
            }
            let decoded = try inflater.inflate(compressed, maximumOutput: tightRawLength)
            try applyTightPixels(decoded)
            advanceRectangle(&output)
            return true

        case .colourMapHeader:
            guard available >= 5 else { return false }
            _ = take(3)
            let entries = readUInt16()
            phase = .colourMapEntries(entries * 6)
            return true

        case .colourMapEntries(let length):
            guard available >= length else { return false }
            _ = take(length)
            phase = .serverMessageType
            return true

        case .cutTextHeader:
            guard available >= 7 else { return false }
            _ = take(3)
            let length = readUInt32()
            guard length <= Self.maxNameBytes else {
                throw ReadOnlyRFBError("cut_text_too_large", "RFB server cut text exceeds the size limit")
            }
            phase = .cutText(length)
            return true

        case .cutText(let length):
            guard available >= length else { return false }
            _ = take(length)
            phase = .serverMessageType
            return true
        }
    }

    private var available: Int { buffer.count - cursor }

    private var tightRawLength: Int {
        switch tightFilter {
        case .copy, .gradient: return rectWidth * rectHeight * 3
        case .palette: return tightPalette.count == 6 ? ((rectWidth + 7) / 8) * rectHeight : rectWidth * rectHeight
        }
    }

    private func readUInt8() -> UInt8 {
        defer { cursor += 1 }
        return buffer[cursor]
    }

    private func readUInt16() -> Int {
        let value = (Int(buffer[cursor]) << 8) | Int(buffer[cursor + 1])
        cursor += 2
        return value
    }

    private func readUInt32() -> Int {
        let value = (UInt32(buffer[cursor]) << 24) | (UInt32(buffer[cursor + 1]) << 16)
            | (UInt32(buffer[cursor + 2]) << 8) | UInt32(buffer[cursor + 3])
        cursor += 4
        return Int(value)
    }

    private func take(_ count: Int) -> Data {
        defer { cursor += count }
        return buffer.subdata(in: cursor..<(cursor + count))
    }

    private func readCompactLength() -> Int? {
        guard available >= 1 else { return nil }
        var value = Int(buffer[cursor] & 0x7f)
        var count = 1
        if buffer[cursor] & 0x80 != 0 {
            guard available >= 2 else { return nil }
            value |= Int(buffer[cursor + 1] & 0x7f) << 7
            count = 2
            if buffer[cursor + 1] & 0x80 != 0 {
                guard available >= 3 else { return nil }
                value |= Int(buffer[cursor + 2]) << 14
                count = 3
            }
        }
        cursor += count
        return value
    }

    private func validateDimensions(width: Int, height: Int) throws {
        guard width > 0, height > 0, width <= Self.maxDimension, height <= Self.maxDimension,
              width * height <= Self.maxPixels else {
            throw ReadOnlyRFBError("invalid_dimensions", "RFB framebuffer dimensions exceed the supported range")
        }
    }

    private func validateRectangle() throws {
        guard rectWidth > 0, rectHeight > 0,
              rectX <= width, rectY <= height,
              rectWidth <= width - rectX, rectHeight <= height - rectY else {
            throw ReadOnlyRFBError("invalid_rectangle", "RFB rectangle lies outside the framebuffer")
        }
    }

    private func applyRawRectangle(_ bytes: Data) {
        bytes.withUnsafeBytes { source in
            let src = source.bindMemory(to: UInt8.self)
            pixels.withUnsafeMutableBytes { destination in
                let dst = destination.bindMemory(to: UInt8.self)
                for row in 0..<rectHeight {
                    for column in 0..<rectWidth {
                        let from = (row * rectWidth + column) * 4
                        let to = ((rectY + row) * width + rectX + column) * 4
                        dst[to] = src[from]
                        dst[to + 1] = src[from + 1]
                        dst[to + 2] = src[from + 2]
                        dst[to + 3] = 255
                    }
                }
            }
        }
    }

    private func applyCopyRectangle(sourceX: Int, sourceY: Int) throws {
        guard sourceX <= width, sourceY <= height,
              rectWidth <= width - sourceX, rectHeight <= height - sourceY else {
            throw ReadOnlyRFBError("invalid_copy_rect", "RFB CopyRect source lies outside the framebuffer")
        }
        let rowBytes = rectWidth * 4
        var copy = Data(count: rowBytes * rectHeight)
        copy.withUnsafeMutableBytes { target in
            pixels.withUnsafeBytes { source in
                for row in 0..<rectHeight {
                    let from = ((sourceY + row) * width + sourceX) * 4
                    target.baseAddress!.advanced(by: row * rowBytes).copyMemory(
                        from: source.baseAddress!.advanced(by: from), byteCount: rowBytes
                    )
                }
            }
        }
        copy.withUnsafeBytes { source in
            pixels.withUnsafeMutableBytes { target in
                for row in 0..<rectHeight {
                    let to = ((rectY + row) * width + rectX) * 4
                    target.baseAddress!.advanced(by: to).copyMemory(
                        from: source.baseAddress!.advanced(by: row * rowBytes), byteCount: rowBytes
                    )
                }
            }
        }
    }

    private func applyTightFill(_ colour: Data) {
        pixels.withUnsafeMutableBytes { destination in
            let dst = destination.bindMemory(to: UInt8.self)
            for row in 0..<rectHeight {
                for column in 0..<rectWidth {
                    let index = ((rectY + row) * width + rectX + column) * 4
                    dst[index] = colour[2]
                    dst[index + 1] = colour[1]
                    dst[index + 2] = colour[0]
                    dst[index + 3] = 255
                }
            }
        }
    }

    private func applyJPEG(_ bytes: Data) throws {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width == rectWidth, image.height == rectHeight else {
            throw ReadOnlyRFBError("invalid_tight_jpeg", "Tight JPEG rectangle could not be decoded")
        }
        var data = Data(count: rectWidth * rectHeight * 4)
        let rendered = data.withUnsafeMutableBytes { destination -> Bool in
            guard let context = CGContext(
                data: destination.baseAddress,
                width: rectWidth,
                height: rectHeight,
                bitsPerComponent: 8,
                bytesPerRow: rectWidth * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: rectWidth, height: rectHeight))
            return true
        }
        guard rendered else {
            throw ReadOnlyRFBError("invalid_tight_jpeg", "Tight JPEG rectangle could not be decoded")
        }
        data.withUnsafeBytes { source in
            pixels.withUnsafeMutableBytes { destination in
                for row in 0..<rectHeight {
                    let from = row * rectWidth * 4
                    let to = ((rectY + row) * width + rectX) * 4
                    destination.baseAddress!.advanced(by: to).copyMemory(
                        from: source.baseAddress!.advanced(by: from), byteCount: rectWidth * 4
                    )
                }
            }
        }
    }

    private func applyTightPixels(_ bytes: Data) throws {
        guard bytes.count == tightRawLength else {
            throw ReadOnlyRFBError("invalid_tight_payload", "Tight decompressed data has an invalid size")
        }
        var rgb = [UInt8](repeating: 0, count: rectWidth * rectHeight * 3)
        switch tightFilter {
        case .copy:
            rgb = Array(bytes)
        case .palette:
            let twoColours = tightPalette.count == 6
            for row in 0..<rectHeight {
                for column in 0..<rectWidth {
                    let index: Int
                    if twoColours {
                        let packed = Int(bytes[row * ((rectWidth + 7) / 8) + column / 8])
                        index = (packed >> (7 - column % 8)) & 1
                    } else {
                        index = Int(bytes[row * rectWidth + column])
                    }
                    guard index * 3 + 2 < tightPalette.count else {
                        throw ReadOnlyRFBError("invalid_tight_palette", "Tight palette index is outside the palette")
                    }
                    let pixel = (row * rectWidth + column) * 3
                    rgb[pixel] = tightPalette[index * 3]
                    rgb[pixel + 1] = tightPalette[index * 3 + 1]
                    rgb[pixel + 2] = tightPalette[index * 3 + 2]
                }
            }
        case .gradient:
            let residuals = Array(bytes)
            for row in 0..<rectHeight {
                for column in 0..<rectWidth {
                    for component in 0..<3 {
                        let index = (row * rectWidth + column) * 3 + component
                        let left = column == 0 ? 0 : Int(rgb[index - 3])
                        let up = row == 0 ? 0 : Int(rgb[index - rectWidth * 3])
                        let upperLeft = row == 0 || column == 0 ? 0 : Int(rgb[index - rectWidth * 3 - 3])
                        let estimate = min(max(left + up - upperLeft, 0), 255)
                        rgb[index] = UInt8((estimate + Int(residuals[index])) & 0xff)
                    }
                }
            }
        }
        pixels.withUnsafeMutableBytes { destination in
            let dst = destination.bindMemory(to: UInt8.self)
            for row in 0..<rectHeight {
                for column in 0..<rectWidth {
                    let source = (row * rectWidth + column) * 3
                    let target = ((rectY + row) * width + rectX + column) * 4
                    dst[target] = rgb[source + 2]
                    dst[target + 1] = rgb[source + 1]
                    dst[target + 2] = rgb[source]
                    dst[target + 3] = 255
                }
            }
        }
    }

    private func advanceRectangle(_ output: inout RFBDecoderOutput) {
        remainingRectangles -= 1
        if remainingRectangles == 0 {
            finishFramebufferUpdate(&output)
        } else {
            phase = .rectangleHeader
        }
    }

    private func finishFramebufferUpdate(_ output: inout RFBDecoderOutput) {
        frameNumber &+= 1
        output.frames.append(RFBFrameSnapshot(width: width, height: height, desktopName: name, bgraPixels: pixels, frameNumber: frameNumber))
        output.messages.append(.framebufferUpdateRequest(incremental: true, x: 0, y: 0, width: width, height: height))
        phase = .serverMessageType
    }

    private func compactBuffer() {
        if cursor == buffer.count {
            buffer.removeAll(keepingCapacity: true)
            cursor = 0
        } else if cursor > 65_536 {
            buffer.removeSubrange(0..<cursor)
            cursor = 0
        }
    }

    private static func blackPixels(width: Int, height: Int) -> Data {
        var data = Data(repeating: 0, count: width * height * 4)
        data.withUnsafeMutableBytes { bytes in
            for offset in stride(from: 3, to: bytes.count, by: 4) { bytes[offset] = 255 }
        }
        return data
    }
}

private final class TightZlibInflater {
    private let placeholder: UnsafeMutablePointer<UInt8>
    private var stream: compression_stream
    private var initialized = false
    private var needsZlibHeader = true

    init() throws {
        let placeholder = UnsafeMutablePointer<UInt8>.allocate(capacity: 1)
        placeholder.initialize(to: 0)
        self.placeholder = placeholder
        stream = compression_stream(
            dst_ptr: placeholder,
            dst_size: 0,
            src_ptr: UnsafePointer(placeholder),
            src_size: 0,
            state: nil
        )
        try initialize()
    }

    deinit {
        if initialized { compression_stream_destroy(&stream) }
        placeholder.deallocate()
    }

    func reset() {
        if initialized { compression_stream_destroy(&stream) }
        initialized = false
        needsZlibHeader = true
        try? initialize()
    }

    func inflate(_ input: Data, maximumOutput: Int) throws -> Data {
        guard initialized, !input.isEmpty else {
            throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib stream is unavailable")
        }
        let deflateData: Data
        if needsZlibHeader {
            guard input.count >= 2 else {
                throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib stream has no wrapper header")
            }
            let cmf = input[input.startIndex]
            let flg = input[input.startIndex + 1]
            guard Int(cmf & 0x0f) == 8,
                  Int(cmf >> 4) <= 7,
                  ((Int(cmf) << 8) | Int(flg)) % 31 == 0,
                  flg & 0x20 == 0 else {
                throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib stream has an invalid wrapper header")
            }
            deflateData = Data(input.dropFirst(2))
        } else {
            deflateData = input
        }
        guard !deflateData.isEmpty else {
            throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib stream contains no deflate data")
        }
        var output = Data()
        try deflateData.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            guard let sourcePointer = source.bindMemory(to: UInt8.self).baseAddress else { return }
            stream.src_ptr = sourcePointer
            stream.src_size = source.count
            while true {
                var destination = [UInt8](repeating: 0, count: 4096)
                let (status, produced, remainingSource) = destination.withUnsafeMutableBufferPointer { target in
                    stream.dst_ptr = target.baseAddress!
                    stream.dst_size = target.count
                    let status = compression_stream_process(&stream, 0)
                    return (status, target.count - stream.dst_size, stream.src_size)
                }
                if produced > 0 { output.append(contentsOf: destination.prefix(produced)) }
                guard output.count <= maximumOutput else {
                    throw ReadOnlyRFBError("tight_output_too_large", "Tight decompressed data exceeds its expected size")
                }
                if status == COMPRESSION_STATUS_ERROR {
                    throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib data could not be decoded")
                }
                if status == COMPRESSION_STATUS_END { break }
                if remainingSource == 0, produced == 0 { break }
                if remainingSource == source.count, produced == 0 {
                    throw ReadOnlyRFBError("invalid_tight_compression", "Tight zlib decoder made no progress")
                }
            }
        }
        needsZlibHeader = false
        return output
    }

    private func initialize() throws {
        guard compression_stream_init(&stream, COMPRESSION_STREAM_DECODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw ReadOnlyRFBError("zlib_unavailable", "Tight zlib decoder could not be initialized")
        }
        initialized = true
    }
}
