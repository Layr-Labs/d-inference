import Foundation
import Testing

@testable import ProviderCore

private let before = Date(timeIntervalSince1970: 1_798_000_000)

private func entry(_ metadata: String?) throws -> CatalogModel {
    let field = metadata.map { ",\"metadata\":\($0)" } ?? ""
    return try JSONDecoder().decode(
        CatalogModel.self,
        from: Data(
            #"{"id":"org/m","s3_name":"m","display_name":"M","model_type":"text","size_gb":20.2,"min_ram_gb":64\#(field)}"#.utf8))
}

/// The catalog's list as the coordinator publishes it, read by the whole chip
/// name and the memory of this Mac.
@Test func theCatalogSuggestsAModelToTheMacsItNames() throws {
    let model = try entry(
        #"{"suggested_for":[{"chips":["Apple M3 Ultra","Apple M4 Max"],"min_memory_gb":96,"until":"2027-01-31T18:00:00Z"},{"chips":["Apple M5 Pro"],"min_memory_gb":64,"until":"2027-01-31T18:00:00Z"}]}"#)
    #expect(model.isSuggested(chipName: "Apple M4 Max", memoryGb: 128, now: before))
    #expect(model.isSuggested(chipName: "Apple M3 Ultra", memoryGb: 96, now: before))
    #expect(model.isSuggested(chipName: "Apple M5 Pro", memoryGb: 64, now: before))
    #expect(!model.isSuggested(chipName: "Apple M4 Max", memoryGb: 64, now: before))
    #expect(!model.isSuggested(chipName: "Apple M4", memoryGb: 128, now: before))
    #expect(!model.isSuggested(chipName: "Apple M5 Ultra", memoryGb: 512, now: before))
    #expect(!model.isSuggested(chipName: "", memoryGb: 512, now: before))
}

/// The suggestion ends by this Mac's clock, at the second the rule names.
@Test func aSuggestionEndsByItself() throws {
    let model = try entry(
        #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":96,"until":"2027-01-31T18:00:00Z"}]}"#)
    let end = Date(timeIntervalSince1970: 1_801_418_400)
    #expect(model.isSuggested(chipName: "Apple M4 Max", memoryGb: 128, now: end.addingTimeInterval(-1)))
    #expect(!model.isSuggested(chipName: "Apple M4 Max", memoryGb: 128, now: end))
    #expect(!model.isSuggested(chipName: "Apple M4 Max", memoryGb: 128, now: end.addingTimeInterval(86_400)))
}

/// Without the list, and with one this build cannot read, the model is
/// suggested to nobody and the catalog still decodes.
@Test(arguments: [
    nil, "{}", #"{"suggested_for":null}"#, #"{"suggested_for":[]}"#, #"{"suggested_for":true}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"until":"2027-01-31T18:00:00Z"}]}"#, #"{"suggested_for":[{"min_memory_gb":64,"until":"2027-01-31T18:00:00Z"}]}"#,
    #"{"suggested_for":[{"chips":"Apple M4 Max","min_memory_gb":64,"until":"2027-01-31T18:00:00Z"}]}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":-1,"until":"2027-01-31T18:00:00Z"}]}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":96}]}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":96,"until":null}]}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":96,"until":"soon"}]}"#,
    #"{"suggested_for":[{"chips":["Apple M4 Max"],"min_memory_gb":"64","until":"2027-01-31T18:00:00Z"}]}"#,
])
func anAbsentOrUnreadableListSuggestsNothing(metadata: String?) throws {
    #expect(try !entry(metadata).isSuggested(chipName: "Apple M4 Max", memoryGb: 128, now: before))
}
