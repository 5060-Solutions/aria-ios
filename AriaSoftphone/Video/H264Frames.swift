import AVFoundation
import VideoToolbox

/// VideoToolbox represents NAL units with big-endian lengths. The Rust
/// packetizer and reassembler use Annex B. Never pass truncated lengths or
/// unbounded numbers of NAL units to the native codec.
enum H264Frames {
    static let limit = 2 * 1024 * 1024
    static let maxUnits = 256
    static let start = Data([0, 0, 0, 1])

    static func annexB(_ avcc: Data, lengthBytes: Int, parameterSets: [Data]) -> Data? {
        guard (1...4).contains(lengthBytes), !avcc.isEmpty, avcc.count <= limit else { return nil }
        var result = Data()
        var cursor = avcc.startIndex
        var count = 0
        var addedParameters = false
        while cursor < avcc.endIndex {
            guard count < maxUnits, avcc.endIndex - cursor >= lengthBytes else { return nil }
            var length = 0
            for _ in 0..<lengthBytes {
                length = (length << 8) | Int(avcc[cursor])
                cursor += 1
            }
            guard length > 0, length <= avcc.endIndex - cursor, avcc[cursor] & 0x80 == 0 else { return nil }
            if avcc[cursor] & 31 == 5, !parameterSets.isEmpty, !addedParameters {
                addedParameters = true
                for set in parameterSets {
                    guard !set.isEmpty, result.count + 4 + set.count <= limit else { return nil }
                    result.append(start)
                    result.append(set)
                }
            }
            result.append(start)
            result.append(avcc[cursor..<(cursor + length)])
            cursor += length
            count += 1
        }
        return result.count <= limit ? result : nil
    }

    static func units(_ data: Data) -> [Data]? {
        guard !data.isEmpty, data.count <= limit else { return nil }
        // NSData's search scans for 00 00 01 in native code. Strip trailing
        // zero bytes, including the fourth byte of longer start codes.
        let code = Data([0, 0, 1])
        var units: [Data] = []
        var cursor = data.startIndex
        guard let first = data.range(of: code),
              data[..<first.lowerBound].allSatisfy({ $0 == 0 }) else { return nil }
        cursor = first.upperBound
        while cursor < data.endIndex {
            let next = data.range(of: code, in: cursor..<data.endIndex)
            var end = next?.lowerBound ?? data.endIndex
            while end > cursor && data[end - 1] == 0 { end -= 1 }
            guard end > cursor, units.count < maxUnits, data[cursor] & 0x80 == 0,
                  (1...23).contains(data[cursor] & 31) else { return nil }
            units.append(data[cursor..<end])
            guard let next else { return units }
            cursor = next.upperBound
        }
        return nil
    }

    static func encode(_ sample: CMSampleBuffer) -> Data? {
        guard CMSampleBufferDataIsReady(sample),
              let format = CMSampleBufferGetFormatDescription(sample),
              let block = CMSampleBufferGetDataBuffer(sample) else { return nil }
        let size = CMBlockBufferGetDataLength(block)
        guard size > 0, size <= limit else { return nil }
        var bytes = Data(count: size)
        let status = bytes.withUnsafeMutableBytes { (target: UnsafeMutableRawBufferPointer) in
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: size, destination: target.baseAddress!)
        }
        guard status == noErr else { return nil }
        var count = 0
        var width: Int32 = 0
        guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
            format, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
            parameterSetCountOut: &count, nalUnitHeaderLengthOut: &width
        ) == noErr, (2...16).contains(count) else { return nil }
        var sets: [Data] = []
        for i in 0..<count {
            var address: UnsafePointer<UInt8>?
            var length = 0
            guard CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                format, parameterSetIndex: i, parameterSetPointerOut: &address, parameterSetSizeOut: &length,
                parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil
            ) == noErr, let address, length > 0, length <= 65535 else { return nil }
            sets.append(Data(bytes: address, count: length))
        }
        return annexB(bytes, lengthBytes: Int(width), parameterSets: sets)
    }

    static func format(sps: Data, pps: Data) -> CMVideoFormatDescription? {
        guard (4...65535).contains(sps.count), (2...65535).contains(pps.count),
              sps.first! & 31 == 7, pps.first! & 31 == 8 else { return nil }
        var format: CMVideoFormatDescription?
        let status = sps.withUnsafeBytes { a in
            pps.withUnsafeBytes { b in
                CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault, parameterSetCount: 2,
                    parameterSetPointers: [a.bindMemory(to: UInt8.self).baseAddress!,
                                           b.bindMemory(to: UInt8.self).baseAddress!],
                    parameterSetSizes: [sps.count, pps.count], nalUnitHeaderLength: 4,
                    formatDescriptionOut: &format)
            }
        }
        guard status == noErr, let format else { return nil }
        let size = CMVideoFormatDescriptionGetDimensions(format)
        guard size.width > 0, size.height > 0, max(size.width, size.height) <= 1920,
              min(size.width, size.height) <= 1088 else { return nil }
        return format
    }
}

/// The display layer decodes on the system's video path. Only complete access
/// units go there. A damaged dependency chain resumes on the next IDR.
struct H264Display {
    private var description: CMVideoFormatDescription?
    private var synchronized = false

    mutating func invalidate() { synchronized = false }

    mutating func sample(_ frame: VideoFrame) -> CMSampleBuffer? {
        guard let units = H264Frames.units(frame.data) else { return nil }
        var sps: Data?
        var pps: Data?
        var bytes = Data()
        var idr = false
        var slice = false
        for unit in units {
            switch unit.first! & 31 {
            case 7: sps = unit; continue
            case 8: pps = unit; continue
            case 5: idr = true; slice = true
            case 1: slice = true
            default: break
            }
            var length = UInt32(unit.count).bigEndian
            withUnsafeBytes(of: &length) { bytes.append(contentsOf: $0) }
            bytes.append(unit)
        }
        if sps != nil || pps != nil {
            guard idr, let sps, let pps, let new = H264Frames.format(sps: sps, pps: pps) else { return nil }
            description = new
        }
        guard let description, slice, idr || synchronized else { return nil }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: nil, blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: bytes.count, flags: 0, blockBufferOut: &block
        ) == noErr, let block else { return nil }
        let status = bytes.withUnsafeBytes { buffer in
            CMBlockBufferReplaceDataBytes(with: buffer.baseAddress!, blockBuffer: block,
                                          offsetIntoDestination: 0, dataLength: buffer.count)
        }
        guard status == noErr else { return nil }
        var time = CMSampleTimingInfo(duration: .invalid,
                                      presentationTimeStamp: CMTime(value: Int64(frame.timestamp), timescale: 90_000),
                                      decodeTimeStamp: .invalid)
        var size = bytes.count
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReady(allocator: kCFAllocatorDefault, dataBuffer: block,
                                        formatDescription: description, sampleCount: 1,
                                        sampleTimingEntryCount: 1, sampleTimingArray: &time,
                                        sampleSizeEntryCount: 1, sampleSizeArray: &size,
                                        sampleBufferOut: &sample) == noErr, let sample else { return nil }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
           CFArrayGetCount(attachments) > 0,
           let raw = CFArrayGetValueAtIndex(attachments, 0) {
            let properties = Unmanaged<CFMutableDictionary>.fromOpaque(raw).takeUnretainedValue()
            CFDictionarySetValue(properties, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        }
        synchronized = true
        return sample
    }
}
