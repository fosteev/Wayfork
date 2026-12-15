import Foundation
import Testing

@testable import WayforkCore

@Test func exitPickerFilterMatchesEmptyAndMultiTokenQueries() {
    #expect(ExitPickerFilter.matches(query: "", fields: ["Germany VLESS"]))
    #expect(ExitPickerFilter.matches(query: "   ", fields: ["Germany VLESS"]))
    #expect(ExitPickerFilter.matches(query: "germ", fields: ["Germany VLESS"]))
    #expect(ExitPickerFilter.matches(query: "de vless", fields: ["DE-01", "VLESS"]))
    #expect(ExitPickerFilter.matches(query: "DE  01", fields: ["DE-01", "VLESS"]))
    #expect(!ExitPickerFilter.matches(query: "de wireguard", fields: ["DE-01", "VLESS"]))
    #expect(ExitPickerFilter.matches(query: "zurich", fields: ["Zürich", "VLESS"]))
}

@Test func exitPickerStepNavigatesAndWraps() {
    let ids = ["a", "b", "c"]
    #expect(ExitPickerFilter.step(from: nil, delta: 1, in: ids) == "a")
    #expect(ExitPickerFilter.step(from: nil, delta: -1, in: ids) == "c")
    #expect(ExitPickerFilter.step(from: "a", delta: 1, in: ids) == "b")
    #expect(ExitPickerFilter.step(from: "c", delta: 1, in: ids) == "a")
    #expect(ExitPickerFilter.step(from: "a", delta: -1, in: ids) == "c")
    #expect(ExitPickerFilter.step(from: "missing", delta: 1, in: ids) == "a")
    #expect(ExitPickerFilter.step(from: "a", delta: 1, in: []) == nil)
}
