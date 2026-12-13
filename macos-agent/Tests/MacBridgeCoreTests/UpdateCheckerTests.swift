import Testing
@testable import MacBridgeCore

@Test func comparesSemanticVersionsAndPrereleases() {
    #expect(ReleaseVersion.compare("0.2.0", "0.1.0") == 1)
    #expect(ReleaseVersion.compare("v0.1.0", "0.1.0") == 0)
    #expect(ReleaseVersion.compare("0.1.9", "0.1.10") == -1)
    #expect(ReleaseVersion.compare("0.2.0", "0.2.0-rc.1") == 1)
    #expect(ReleaseVersion.compare("0.2.0-rc.1", "0.2.0") == -1)
}

@Test func mapsMacAssetNamesAndParsesChecksums() {
    #expect(ReleaseChecksum.expectedMacAssetName(version: "0.2.0", arch: "arm64") == "MacBridge_0.2.0_macos_arm64.zip")
    #expect(ReleaseChecksum.expectedMacAssetName(version: "0.2.0", arch: "x86_64") == "MacBridge_0.2.0_macos_amd64.zip")

    let hex = String(repeating: "a", count: 64)
    #expect(ReleaseChecksum.extractDigest("sha256:\(hex)") == hex)
    #expect(ReleaseChecksum.extractDigest("md5:\(hex)") == nil)

    let sums = "\(hex)  MacBridge_0.2.0_macos_amd64.zip\n"
    #expect(ReleaseChecksum.parseSHA256Sums(sums, filename: "MacBridge_0.2.0_macos_amd64.zip") == hex)
    #expect(ReleaseChecksum.parseSHA256Sums(sums, filename: "other.zip") == nil)
}
