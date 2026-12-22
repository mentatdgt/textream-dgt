import Foundation
import Testing

nonisolated enum HEVCConfiguration {
    struct BitDepth: Equatable {
        let luma: Int
        let chroma: Int
    }

    static func bitDepth(_ data: Data) -> BitDepth? {
        // ISO/IEC 14496-15 HEVCDecoderConfigurationRecord payload (hvcC).
        // The low three bits at offsets 17 and 18 encode bitDepthMinus8.
        guard data.count >= 23, data.first == 1 else { return nil }
        return BitDepth(
            luma: 8 + Int(data[data.startIndex + 17] & 7),
            chroma: 8 + Int(data[data.startIndex + 18] & 7)
        )
    }
}

@Suite("HEVC configuration")
struct HEVCConfigurationTests {
    @Test
    func readsActualComponentDepthIndependentlyOfProfile() {
        var record = Data(repeating: 0, count: 23)
        record[0] = 1
        record[1] = 2 // Main 10 profile ID
        record[17] = 0xf8
        record[18] = 0xf8
        #expect(HEVCConfiguration.bitDepth(record) == .init(luma: 8, chroma: 8))

        record[17] = 0xfa
        record[18] = 0xfa
        #expect(HEVCConfiguration.bitDepth(record) == .init(luma: 10, chroma: 10))

        record[18] = 0xf8
        #expect(HEVCConfiguration.bitDepth(record) == .init(luma: 10, chroma: 8))
    }

    @Test
    func rejectsMissingTruncatedAndUnrecognizedRecords() {
        #expect(HEVCConfiguration.bitDepth(Data()) == nil)
        #expect(HEVCConfiguration.bitDepth(Data(repeating: 1, count: 18)) == nil)
        #expect(HEVCConfiguration.bitDepth(Data(repeating: 2, count: 23)) == nil)
    }
}
