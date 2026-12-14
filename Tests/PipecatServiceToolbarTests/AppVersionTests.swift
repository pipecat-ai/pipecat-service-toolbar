import Testing

@testable import PipecatToolbarCore

@Suite struct AppVersionTests {
    @Test func showsVersionAndBuild() {
        #expect(AppVersion.label(short: "0.4.2", build: "475") == "Version 0.4.2 (475)")
    }

    @Test func showsVersionAloneWithoutABuild() {
        #expect(AppVersion.label(short: "0.4.2", build: nil) == "Version 0.4.2")
        #expect(AppVersion.label(short: "0.4.2", build: "  ") == "Version 0.4.2")
    }

    @Test func aBundleWithoutAVersionIsADevelopmentBuild() {
        #expect(AppVersion.label(short: nil, build: "475") == "Development build")
        #expect(AppVersion.label(short: "", build: nil) == "Development build")
    }

    @Test func trimsWhitespace() {
        #expect(AppVersion.label(short: " 0.4.2\n", build: " 475 ") == "Version 0.4.2 (475)")
    }
}
