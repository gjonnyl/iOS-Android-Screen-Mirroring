import Foundation

/// Clean-room MIT Swift inspector & low-latency VUI patcher for H.264 SPS NALUs (NAL unit type 7).
/// Many Android hardware H.264 encoders omit `bitstream_restriction_flag` / `max_num_reorder_frames = 0` in VUI,
/// which can cause VideoToolbox to allocate a multi-frame reorder DPB buffer and add hidden display latency.
/// Fails safely: if any syntax element is unrecognized or out-of-bounds, returns the original untouched SPS bytes.
public enum H264SpsLowLatencyPatcher {
    public struct InspectionResult: Sendable, Equatable {
        public let profileIdc: UInt8
        public let maxNumRefFrames: UInt32
        public let vuiPresent: Bool
        public let hadBitstreamRestriction: Bool
        public let originalMaxReorderFrames: UInt32?
    }

    /// Removes Annex-B emulation prevention bytes (`00 00 03` -> `00 00`) from a raw NAL payload (excluding start code).
    public static func removeEmulationPrevention(_ nalu: Data) -> Data {
        var out = Data()
        out.reserveCapacity(nalu.count)
        let bytes = [UInt8](nalu)
        var i = 0
        while i < bytes.count {
            if i + 2 < bytes.count && bytes[i] == 0x00 && bytes[i + 1] == 0x00 && bytes[i + 2] == 0x03 {
                out.append(0x00)
                out.append(0x00)
                i += 3
            } else {
                out.append(bytes[i])
                i += 1
            }
        }
        return out
    }

    /// Re-inserts Annex-B emulation prevention bytes (`00 00 00/01/02/03` -> `00 00 03 xx`) for safe bitstream output.
    public static func addEmulationPrevention(_ rbsp: Data) -> Data {
        var out = Data()
        out.reserveCapacity(rbsp.count + 8)
        var zeroCount = 0
        for byte in rbsp {
            if zeroCount == 2 && byte <= 0x03 {
                out.append(0x03)
                zeroCount = 0
            }
            out.append(byte)
            if byte == 0x00 {
                zeroCount += 1
            } else {
                zeroCount = 0
            }
        }
        return out
    }

    /// Inspects an H.264 SPS NALU (raw payload starting with NAL header byte, e.g. 0x67).
    public static func inspect(spsNalu: Data) -> InspectionResult? {
        guard spsNalu.count >= 4, (spsNalu[spsNalu.startIndex] & 0x1F) == 7 else { return nil }
        let rbsp = removeEmulationPrevention(spsNalu)
        var reader = BitReader(data: rbsp)
        guard reader.readBits(8) != nil else { return nil } // NAL header

        guard let profileIdc = reader.readBits(8).map(UInt8.init),
              reader.readBits(8) != nil, // constraint flags
              reader.readBits(8) != nil, // level_idc
              reader.readUE() != nil     // seq_parameter_set_id
        else { return nil }

        let highProfiles: Set<UInt8> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        if highProfiles.contains(profileIdc) {
            guard let chromaFormatIdc = reader.readUE() else { return nil }
            if chromaFormatIdc == 3 {
                guard reader.readBits(1) != nil else { return nil } // separate_colour_plane_flag
            }
            guard reader.readUE() != nil, // bit_depth_luma_minus8
                  reader.readUE() != nil, // bit_depth_chroma_minus8
                  reader.readBits(1) != nil, // qpprime_y_zero_transform_bypass_flag
                  let seqScalingMatrixPresent = reader.readBits(1)
            else { return nil }

            if seqScalingMatrixPresent == 1 {
                let count = (chromaFormatIdc != 3) ? 8 : 12
                for i in 0..<count {
                    guard let present = reader.readBits(1) else { return nil }
                    if present == 1 {
                        guard skipScalingList(&reader, size: i < 6 ? 16 : 64) else { return nil }
                    }
                }
            }
        }

        guard reader.readUE() != nil, // log2_max_frame_num_minus4
              let picOrderCntType = reader.readUE()
        else { return nil }

        if picOrderCntType == 0 {
            guard reader.readUE() != nil else { return nil }
        } else if picOrderCntType == 1 {
            guard reader.readBits(1) != nil,
                  reader.readSE() != nil,
                  reader.readSE() != nil,
                  let numRefFramesInCycle = reader.readUE()
            else { return nil }
            for _ in 0..<min(numRefFramesInCycle, 256) {
                guard reader.readSE() != nil else { return nil }
            }
        }

        guard let maxNumRefFrames = reader.readUE(),
              reader.readBits(1) != nil, // gaps_in_frame_num_value_allowed_flag
              reader.readUE() != nil,    // pic_width_in_mbs_minus1
              reader.readUE() != nil,    // pic_height_in_map_units_minus1
              let frameMbsOnlyFlag = reader.readBits(1)
        else { return nil }

        if frameMbsOnlyFlag == 0 {
            guard reader.readBits(1) != nil else { return nil } // mb_adaptive_frame_field_flag
        }
        guard reader.readBits(1) != nil, // direct_8x8_inference_flag
              let frameCroppingFlag = reader.readBits(1)
        else { return nil }

        if frameCroppingFlag == 1 {
            guard reader.readUE() != nil,
                  reader.readUE() != nil,
                  reader.readUE() != nil,
                  reader.readUE() != nil
            else { return nil }
        }

        guard let vuiPresentBit = reader.readBits(1) else { return nil }
        if vuiPresentBit == 0 {
            return InspectionResult(
                profileIdc: profileIdc,
                maxNumRefFrames: maxNumRefFrames,
                vuiPresent: false,
                hadBitstreamRestriction: false,
                originalMaxReorderFrames: nil
            )
        }

        guard skipVuiBeforeBitstreamRestriction(&reader) else { return nil }
        guard let brFlag = reader.readBits(1) else { return nil }
        if brFlag == 0 {
            return InspectionResult(
                profileIdc: profileIdc,
                maxNumRefFrames: maxNumRefFrames,
                vuiPresent: true,
                hadBitstreamRestriction: false,
                originalMaxReorderFrames: nil
            )
        }

        guard reader.readBits(1) != nil, // motion_vectors_over_pic_boundaries_flag
              reader.readUE() != nil,    // max_bytes_per_pic_denom
              reader.readUE() != nil,    // max_bits_per_mb_denom
              reader.readUE() != nil,    // log2_max_mv_length_horizontal
              reader.readUE() != nil,    // log2_max_mv_length_vertical
              let maxReorder = reader.readUE(),
              reader.readUE() != nil     // max_dec_frame_buffering
        else { return nil }

        return InspectionResult(
            profileIdc: profileIdc,
            maxNumRefFrames: maxNumRefFrames,
            vuiPresent: true,
            hadBitstreamRestriction: true,
            originalMaxReorderFrames: maxReorder
        )
    }

    /// Returns a patched H.264 SPS NALU with `bitstream_restriction_flag = 1`,
    /// `max_num_reorder_frames = 0`, and `max_dec_frame_buffering = max(1, max_num_ref_frames)`
    /// whenever the original SPS omitted bitstream_restriction or had `max_num_reorder_frames > 0`.
    /// Returns the original `spsNalu` unchanged if already optimal or if parsing is inconclusive.
    public static func ensureZeroReorderFrames(spsNalu: Data) -> Data {
        guard spsNalu.count >= 4, (spsNalu[spsNalu.startIndex] & 0x1F) == 7 else { return spsNalu }
        guard let info = inspect(spsNalu: spsNalu) else { return spsNalu }
        if info.hadBitstreamRestriction && info.originalMaxReorderFrames == 0 {
            return spsNalu
        }

        let rbsp = removeEmulationPrevention(spsNalu)
        var reader = BitReader(data: rbsp)
        var writer = BitWriter()

        // Re-walk to the exact bit position of `vui_parameters_present_flag` (or `bitstream_restriction_flag`)
        guard let nalHeader = reader.readBits(8),
              let profileIdc = reader.readBits(8),
              let constraintFlags = reader.readBits(8),
              let levelIdc = reader.readBits(8),
              let spsId = reader.readUE()
        else { return spsNalu }

        writer.writeBits(nalHeader, count: 8)
        writer.writeBits(profileIdc, count: 8)
        writer.writeBits(constraintFlags, count: 8)
        writer.writeBits(levelIdc, count: 8)
        writer.writeUE(spsId)

        let highProfiles: Set<UInt32> = [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135]
        if highProfiles.contains(profileIdc) {
            guard let chromaFormatIdc = reader.readUE() else { return spsNalu }
            writer.writeUE(chromaFormatIdc)
            if chromaFormatIdc == 3 {
                guard let sep = reader.readBits(1) else { return spsNalu }
                writer.writeBits(sep, count: 1)
            }
            guard let bdl = reader.readUE(),
                  let bdc = reader.readUE(),
                  let qp = reader.readBits(1),
                  let sm = reader.readBits(1)
            else { return spsNalu }
            writer.writeUE(bdl)
            writer.writeUE(bdc)
            writer.writeBits(qp, count: 1)
            writer.writeBits(sm, count: 1)
            if sm == 1 {
                // Keep complex custom scaling-matrix SPS untouched for maximum safety
                return spsNalu
            }
        }

        guard let log2MaxFrame = reader.readUE(),
              let pocType = reader.readUE()
        else { return spsNalu }
        writer.writeUE(log2MaxFrame)
        writer.writeUE(pocType)

        if pocType == 0 {
            guard let v = reader.readUE() else { return spsNalu }
            writer.writeUE(v)
        } else if pocType == 1 {
            guard let d = reader.readBits(1),
                  let o1 = reader.readSE(),
                  let o2 = reader.readSE(),
                  let cnt = reader.readUE()
            else { return spsNalu }
            writer.writeBits(d, count: 1)
            writer.writeSE(o1)
            writer.writeSE(o2)
            writer.writeUE(cnt)
            for _ in 0..<cnt {
                guard let off = reader.readSE() else { return spsNalu }
                writer.writeSE(off)
            }
        }

        guard let maxRef = reader.readUE(),
              let gaps = reader.readBits(1),
              let wMbs = reader.readUE(),
              let hMbs = reader.readUE(),
              let frameMbsOnly = reader.readBits(1)
        else { return spsNalu }

        writer.writeUE(maxRef)
        writer.writeBits(gaps, count: 1)
        writer.writeUE(wMbs)
        writer.writeUE(hMbs)
        writer.writeBits(frameMbsOnly, count: 1)

        if frameMbsOnly == 0 {
            guard let mbAff = reader.readBits(1) else { return spsNalu }
            writer.writeBits(mbAff, count: 1)
        }

        guard let direct8x8 = reader.readBits(1),
              let cropFlag = reader.readBits(1)
        else { return spsNalu }
        writer.writeBits(direct8x8, count: 1)
        writer.writeBits(cropFlag, count: 1)

        if cropFlag == 1 {
            guard let cl = reader.readUE(),
                  let cr = reader.readUE(),
                  let ct = reader.readUE(),
                  let cb = reader.readUE()
            else { return spsNalu }
            writer.writeUE(cl)
            writer.writeUE(cr)
            writer.writeUE(ct)
            writer.writeUE(cb)
        }

        guard let vuiPresent = reader.readBits(1) else { return spsNalu }
        writer.writeBits(1, count: 1) // vui_parameters_present_flag = 1

        if vuiPresent == 0 {
            // Minimal VUI with all optional blocks disabled except bitstream_restriction
            writer.writeBits(0, count: 1) // aspect_ratio_info_present_flag
            writer.writeBits(0, count: 1) // overscan_info_present_flag
            writer.writeBits(0, count: 1) // video_signal_type_present_flag
            writer.writeBits(0, count: 1) // chroma_loc_info_present_flag
            writer.writeBits(0, count: 1) // timing_info_present_flag
            writer.writeBits(0, count: 1) // nal_hrd_parameters_present_flag
            writer.writeBits(0, count: 1) // vcl_hrd_parameters_present_flag
            writer.writeBits(0, count: 1) // pic_struct_present_flag
        } else {
            let startBit = reader.bitOffset
            guard skipVuiBeforeBitstreamRestriction(&reader) else { return spsNalu }
            let endBit = reader.bitOffset
            // Copy VUI prefix bits verbatim
            var copyReader = BitReader(data: rbsp)
            copyReader.bitOffset = startBit
            for _ in startBit..<endBit {
                guard let bit = copyReader.readBits(1) else { return spsNalu }
                writer.writeBits(bit, count: 1)
            }
        }

        // Write bitstream_restriction_flag = 1 with max_num_reorder_frames = 0
        writer.writeBits(1, count: 1)  // bitstream_restriction_flag
        writer.writeBits(1, count: 1)  // motion_vectors_over_pic_boundaries_flag
        writer.writeUE(0)              // max_bytes_per_pic_denom
        writer.writeUE(0)              // max_bits_per_mb_denom
        writer.writeUE(16)             // log2_max_mv_length_horizontal
        writer.writeUE(16)             // log2_max_mv_length_vertical
        writer.writeUE(0)              // max_num_reorder_frames = 0 (ZERO REORDER BUFFERING!)
        writer.writeUE(max(1, maxRef)) // max_dec_frame_buffering

        // RBSP trailing bits: 1 followed by 0s to byte boundary
        writer.writeTrailingBits()
        return addEmulationPrevention(writer.data)
    }

    // MARK: - Internal VUI & Bit Helpers

    private static func skipScalingList(_ reader: inout BitReader, size: Int) -> Bool {
        var lastScale = 8
        var nextScale = 8
        for _ in 0..<size {
            if nextScale != 0 {
                guard let delta = reader.readSE() else { return false }
                nextScale = (lastScale + Int(delta) + 256) % 256
            }
            lastScale = (nextScale == 0) ? lastScale : nextScale
        }
        return true
    }

    private static func skipHrdParameters(_ reader: inout BitReader) -> Bool {
        guard let cpbCntMinus1 = reader.readUE(),
              reader.readBits(4) != nil, // bit_rate_scale
              reader.readBits(4) != nil  // cpb_size_scale
        else { return false }
        for _ in 0...min(cpbCntMinus1, 31) {
            guard reader.readUE() != nil,
                  reader.readUE() != nil,
                  reader.readBits(1) != nil
            else { return false }
        }
        guard reader.readBits(5) != nil,
              reader.readBits(5) != nil,
              reader.readBits(5) != nil,
              reader.readBits(5) != nil
        else { return false }
        return true
    }

    private static func skipVuiBeforeBitstreamRestriction(_ reader: inout BitReader) -> Bool {
        guard let arPresent = reader.readBits(1) else { return false }
        if arPresent == 1 {
            guard let idc = reader.readBits(8) else { return false }
            if idc == 255 {
                guard reader.readBits(16) != nil, reader.readBits(16) != nil else { return false }
            }
        }
        guard let overscan = reader.readBits(1) else { return false }
        if overscan == 1 { guard reader.readBits(1) != nil else { return false } }

        guard let videoSignal = reader.readBits(1) else { return false }
        if videoSignal == 1 {
            guard reader.readBits(3) != nil,
                  reader.readBits(1) != nil,
                  let colourDesc = reader.readBits(1)
            else { return false }
            if colourDesc == 1 {
                guard reader.readBits(8) != nil,
                      reader.readBits(8) != nil,
                      reader.readBits(8) != nil
                else { return false }
            }
        }

        guard let chromaLoc = reader.readBits(1) else { return false }
        if chromaLoc == 1 {
            guard reader.readUE() != nil, reader.readUE() != nil else { return false }
        }

        guard let timing = reader.readBits(1) else { return false }
        if timing == 1 {
            guard reader.readBits(32) != nil,
                  reader.readBits(32) != nil,
                  reader.readBits(1) != nil
            else { return false }
        }

        guard let nalHrd = reader.readBits(1) else { return false }
        if nalHrd == 1 { guard skipHrdParameters(&reader) else { return false } }

        guard let vclHrd = reader.readBits(1) else { return false }
        if vclHrd == 1 { guard skipHrdParameters(&reader) else { return false } }

        if nalHrd == 1 || vclHrd == 1 {
            guard reader.readBits(1) != nil else { return false } // low_delay_hrd_flag
        }

        guard reader.readBits(1) != nil else { return false } // pic_struct_present_flag
        return true
    }

    private struct BitReader {
        let bytes: [UInt8]
        var bitOffset: Int = 0

        init(data: Data) {
            self.bytes = [UInt8](data)
        }

        mutating func readBits(_ count: Int) -> UInt32? {
            guard count >= 0 && count <= 32 else { return nil }
            guard bitOffset + count <= bytes.count * 8 else { return nil }
            var value: UInt32 = 0
            for _ in 0..<count {
                let byteIdx = bitOffset >> 3
                let bitIdx = 7 - (bitOffset & 7)
                let bit = UInt32((bytes[byteIdx] >> bitIdx) & 1)
                value = (value << 1) | bit
                bitOffset += 1
            }
            return value
        }

        mutating func readUE() -> UInt32? {
            var leadingZeros = 0
            while true {
                guard let bit = readBits(1) else { return nil }
                if bit == 1 { break }
                leadingZeros += 1
                if leadingZeros > 31 { return nil }
            }
            if leadingZeros == 0 { return 0 }
            guard let suffix = readBits(leadingZeros) else { return nil }
            return ((1 << leadingZeros) - 1) + suffix
        }

        mutating func readSE() -> Int32? {
            guard let ue = readUE() else { return nil }
            if ue == 0 { return 0 }
            let mag = Int32((ue + 1) >> 1)
            return (ue & 1) == 1 ? mag : -mag
        }
    }

    private struct BitWriter {
        var bytes: [UInt8] = []
        private var currentByte: UInt8 = 0
        private var bitCount: Int = 0

        var data: Data { Data(bytes) }

        mutating func writeBits(_ value: UInt32, count: Int) {
            guard count > 0 else { return }
            for i in stride(from: count - 1, through: 0, by: -1) {
                let bit = UInt8((value >> i) & 1)
                currentByte = (currentByte << 1) | bit
                bitCount += 1
                if bitCount == 8 {
                    bytes.append(currentByte)
                    currentByte = 0
                    bitCount = 0
                }
            }
        }

        mutating func writeUE(_ value: UInt32) {
            let codeNum = value &+ 1
            let bitLength = 32 - codeNum.leadingZeroBitCount
            let leadingZeros = bitLength - 1
            for _ in 0..<leadingZeros {
                writeBits(0, count: 1)
            }
            writeBits(codeNum, count: bitLength)
        }

        mutating func writeSE(_ value: Int32) {
            let mapped: UInt32
            if value <= 0 {
                mapped = UInt32(-value) * 2
            } else {
                mapped = UInt32(value) * 2 - 1
            }
            writeUE(mapped)
        }

        mutating func writeTrailingBits() {
            writeBits(1, count: 1)
            while bitCount != 0 {
                writeBits(0, count: 1)
            }
        }
    }
}
