import Testing

@testable import SearchKit

@Suite struct ReindexIdentifierTests {

    /// What the phone logged on 2026-12-10: the system asks by the document's identifier.
    @Test func theSystemsDocumentIdentifierNamesItsEntity() {
        let asked = ["conversation:conv-seg-1796276121325-99757e02-75", "conversation:conv-a"]
        #expect(
            SpotlightDonation.entityIds(reindexing: asked, kind: .conversation)
                == ["conv-seg-1796276121325-99757e02-75", "conv-a"])
        #expect(
            SpotlightDonation.entityIds(reindexing: ["followup:f1"], kind: .followUp) == ["f1"])
        #expect(
            SpotlightDonation.entityIds(reindexing: ["recap:day-2026-12-09"], kind: .recap)
                == ["day-2026-12-09"])
    }

    @Test func aBareIdAndAnotherKindsIdentifierAreLeftAlone() {
        #expect(SpotlightDonation.entityIds(reindexing: ["conv-a"], kind: .conversation) == ["conv-a"])
        #expect(SpotlightDonation.entityIds(reindexing: ["note:n1"], kind: .conversation) == ["note:n1"])
    }
}
