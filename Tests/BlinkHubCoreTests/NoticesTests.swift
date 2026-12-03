import BlinkHubCore
import Foundation
import Testing

/// The data-source notices (plan §12.5, Phase 6): wording rules, ids per answer, and the `/meta` example in sync.
struct NoticesTests {
    @Test func `The NOTAM notice states the provider's conditions`() {
        let text = Notices.faaNMS.text
        for phrase in ["FAA NOTAM Management Service", "not FAA data", "not an FAA product",
                       "not the authoritative source for non-US NOTAMs", "may be incomplete",
                       "No warranty of accuracy, completeness or timeliness"] {
            #expect(text.contains(phrase), "missing: \(phrase)")
        }
    }

    @Test(arguments: Notices.all)
    func `No notice calls the data official or FAA NOTAMs`(_ notice: Notice) {
        let text = (notice.title + " " + notice.text).lowercased()
        #expect(!text.contains("official"))
        #expect(!text.contains("faa notams"))
    }

    @Test func `Every notice has a distinct id and the supplementary notice covers everything`() {
        #expect(Set(Notices.all.map(\.id)).count == Notices.all.count)
        #expect(Notices.supplementary.providers.isEmpty)
        #expect(Notices.supplementary.text.contains("not an approved briefing source"))
        #expect(Notices.noaaTG.text.contains("centre named in each one"))
        #expect(Notices.noaa.text.contains("without a service level"))
    }

    @Test(arguments: [
        (["metar"], ["supplementary", "noaa"]),
        (["notam"], ["supplementary", "faa-nms"]),
        (["tca", "sigmet"], ["supplementary", "noaa", "noaa-tg"]),
        (["sigmet"], ["supplementary", "noaa", "noaa-tg"]),
        (SubscriptionScope.allProducts, ["supplementary", "noaa", "noaa-tg", "faa-nms"]),
    ])
    func `A subscription's notices follow its products`(_ products: [String], _ expected: [String]) {
        #expect(Notices.ids(providers: Notices.providers(products: products)) == expected)
    }

    @Test func `Pull answers name their notices`() {
        let t = Date(timeIntervalSince1970: 0)
        #expect(WeatherResponse(metars: [], tafs: [], coverage: [:]).notices == ["supplementary", "noaa"])
        #expect(SigmetsResponse(sigmets: [], complete: true).notices == ["supplementary", "noaa", "noaa-tg"])
        #expect(NotamsResponse(notams: [], removed: [], cursor: "c", fullReload: false, coverage: [:]).notices
            == ["supplementary", "faa-nms"])
        #expect(AdvisoriesResponse(advisories: [], removed: [], cursor: "c", fullReload: false, complete: true).notices
            == ["supplementary", "noaa-tg"])
        #expect(Notices.minute(t + 119) == t + 60)
    }

    @Test func `Advisory products are refreshed by the advisory feed, SIGMETs by both SIGMET feeds`() {
        #expect(Notices.feeds(product: "vaa") == ["advisory"])
        #expect(Notices.feeds(product: "tca") == ["advisory"])
        #expect(Notices.feeds(product: "metar") == ["metar"])
        #expect(Notices.feeds(product: "sigmet") == ["sigmet", "sigmet-gateway"])
        #expect(Notices.feeds(product: "other") == [])
    }

    @Test func `The meta example carries the notices as served`() throws {
        let data = try Data(contentsOf: OpenAPIExampleTests.docs.appendingPathComponent("examples/meta.json"))
        let meta = try WireJSON.decoder().decode(MetaResponse.self, from: data)
        #expect(meta.notices == Notices.block)
    }
}
