import Foundation
import Testing
@testable import IPSWSync

/// The order a whole drive is worked through, and what devices are called.
struct OrderAndNameTests {
    @Test func newestDeviceThenNewestBuildFirst() {
        let files = [
            "iPad8,1_18.7.2_22H124_Restore.ipsw",
            "iPhone12,1_26.6.2_23G90_Restore.ipsw",
            "iPhone19,4_27.2_24B91020_Restore.ipsw",
            "iPhone_4.7_P3_16.7.16_20H380_Restore.ipsw",
            "iPhone19,4_27.2.1_24B91034_Restore.ipsw",
            "iPhone19,2,iPhone19,3,iPhone19,7_27.2.1_24B156_Restore.ipsw",
            "iPad13,1_27.2.1_24B156_Restore.ipsw",
        ]
        // The model-named one is only known through the catalog.
        let catalog = ["iPhone_4.7_P3_16.7.16_20H380_Restore.ipsw": ["iPhone10,1"]]
        let sorted = files.sorted { Firmware.comesFirst($0, $1, devices: { catalog[$0] ?? [] }) }
        #expect(sorted == [
            "iPad13,1_27.2.1_24B156_Restore.ipsw",
            "iPad8,1_18.7.2_22H124_Restore.ipsw",
            // Sorted by the highest device it covers, iPhone19,7.
            "iPhone19,2,iPhone19,3,iPhone19,7_27.2.1_24B156_Restore.ipsw",
            "iPhone19,4_27.2.1_24B91034_Restore.ipsw",
            "iPhone19,4_27.2_24B91020_Restore.ipsw",
            "iPhone12,1_26.6.2_23G90_Restore.ipsw",
            "iPhone_4.7_P3_16.7.16_20H380_Restore.ipsw",
        ])
    }

    @Test func aNameTheCatalogGivesIsUsed() {
        let duo = Firmware(id: "x", name: "iPhone Duo", devices: ["iPhone99,4"], filename: "f",
                           url: URL(string: "https://updates.cdn-apple.com/f.ipsw")!, sha1: nil, signed: true)
        #expect(DeviceNames.name("iPhone99,4") == "iPhone99,4")
        DeviceNames.learn(from: [Release(id: "r", version: "27.2", build: "24B1", releasedAt: nil, firmwares: [duo])])
        #expect(DeviceNames.name("iPhone99,4") == "iPhone Duo")
    }
}
