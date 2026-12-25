import XCTest
import UIKit
@testable import SellPilot

private final class ScoutEbayStub: URLProtocol {
    static var handler: ((URLRequest) -> (Int, Data))?
    static var requests: [URLRequest] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests.append(request)
        let (status, data) = Self.handler!(request)
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data); client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

/// Records what it was asked, and answers with fixed listings.
private final class FakeResearch: MarketResearchService, @unchecked Sendable {
    var asked: [SellItem] = []
    var answer: [MarketComparable]
    init(_ answer: [MarketComparable]) { self.answer = answer }
    func research(item: SellItem) async throws -> [MarketComparable] { asked.append(item); return answer }
}

private final class FakeIdentification: ProductIdentificationService, @unchecked Sendable {
    var calls = 0
    var failure: Error?
    func identify(photos: [SellItemPhoto]) async throws -> ProductIdentification {
        calls += 1
        if let failure { throw failure }
        return ProductIdentification(product: ProductMatch(title: "Pyrex 4-Cup Measuring Cup", brand: "Pyrex", model: "", category: "Household items"), subcategory: "Kitchen", color: "Clear", detectedCondition: .good, possibleModelNumber: nil, confidenceScore: 0.8, alternateMatches: [], recognizedAttributes: [:], provider: "test")
    }
}

final class ScoutTests: XCTestCase {
    func testMoneyShowsBothCentsDigitsOrNone() {
        XCTAssertEqual(61.0.money, "$61"); XCTAssertEqual(37.3.money, "$37.30"); XCTAssertEqual(8.704.money, "$8.70"); XCTAssertEqual(59.999.money, "$60"); XCTAssertEqual(1234.5.money, "$1,234.50")
    }

    private var root: URL!
    override func setUp() {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("scout-\(UUID().uuidString)")
        PhotoStorage.shared = PhotoStorage(root: root.appendingPathComponent("photos"))
        ScoutEbayStub.handler = nil; ScoutEbayStub.requests = []
    }
    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private func listing(_ title: String, _ price: Double) -> MarketComparable {
        MarketComparable(title: title, marketplace: .ebay, price: price, status: .active, condition: .good, date: Date(), verifiedMatch: true)
    }
    private func photo() -> Data { UIGraphicsImageRenderer(size: CGSize(width: 200, height: 200)).jpegData(withCompressionQuality: 0.9) { $0.fill(CGRect(x: 0, y: 0, width: 200, height: 200)) } }

    // MARK: Barcodes

    func testGTINAcceptsValidCodesAndRejectsBadOnes() {
        XCTAssertEqual(GTIN.normalize("036000291452"), "036000291452", "UPC-A")
        XCTAssertEqual(GTIN.normalize("4006381333931"), "4006381333931", "EAN-13")
        XCTAssertEqual(GTIN.normalize("96385074"), "96385074", "EAN-8")
        XCTAssertNil(GTIN.normalize("036000291453"), "wrong check digit")
        XCTAssertNil(GTIN.normalize("03600029145"), "11 digits")
        XCTAssertNil(GTIN.normalize("03600A291452"), "letters")
    }

    func testUPCEIsExpandedToTheUPCAItStandsFor() {
        XCTAssertEqual(GTIN.expandUPCE("04252614"), "042100005264")
        XCTAssertNil(GTIN.expandUPCE("04252615"), "bad check digit")
        XCTAssertNil(GTIN.expandUPCE("24252614"), "UPC-E starts with 0 or 1")
    }

    func testProductBarcodesAreReadFromAPhoto() async {
        let product = await BarcodeReader.productCode(in: ean13Image("4006381333931"))
        XCTAssertEqual(product, "4006381333931")
        let book = await BarcodeReader.productCode(in: ean13Image("9780735211292"))
        XCTAssertEqual(book, "9780735211292", "a book's barcode is its ISBN")
        let nothing = await BarcodeReader.productCode(in: photo())
        XCTAssertNil(nothing)
    }

    func testEbaySearchUsesTheProductBarcode() async throws {
        ScoutEbayStub.handler = { request in
            if request.url!.path.contains("oauth2/token") { return (200, Data(#"{"access_token":"t","expires_in":7200}"#.utf8)) }
            let items = (0..<6).map { ["itemId": "v1|\($0)", "title": "Lego 10696 Bricks #\($0)", "price": ["value": "\(20 + $0)", "currency": "USD"], "conditionId": "3000"] as [String: Any] }
            return (200, try! JSONSerialization.data(withJSONObject: ["itemSummaries": items]))
        }
        let config = URLSessionConfiguration.ephemeral; config.protocolClasses = [ScoutEbayStub.self]
        let service = EbayBrowseMarketResearchService(configuration: .init(credentials: .init(appID: "a", certID: "c")), session: URLSession(configuration: config))
        var item = SellItem(); item.title = ""; item.gtin = "4006381333931"
        let found = try await service.research(item: item)
        XCTAssertEqual(found.count, 6); XCTAssertTrue(found.allSatisfy { $0.verifiedMatch == true }, "a barcode match is the same product")
        let search = try XCTUnwrap(ScoutEbayStub.requests.last.flatMap { URLComponents(url: $0.url!, resolvingAgainstBaseURL: false) })
        XCTAssertEqual(search.queryItems?.first { $0.name == "gtin" }?.value, "4006381333931")
        XCTAssertNil(search.queryItems?.first { $0.name == "q" })
    }

    // MARK: Money

    func testFeesProfitAndVerdicts() {
        XCTAssertEqual(ScoutMath.fees(onSale: 100), 14, accuracy: 0.001)
        XCTAssertEqual(ScoutMath.fees(onSale: 0), 0)
        XCTAssertEqual(ScoutMath.profit(sale: 100, cost: 20), 66, accuracy: 0.001)
        XCTAssertEqual(ScoutMath.verdict(sale: 100, cost: 20), .worthIt)
        XCTAssertEqual(ScoutMath.verdict(sale: 30, cost: 15), .maybe, "$10.52 profit, but less than the $15 it costs")
        XCTAssertEqual(ScoutMath.verdict(sale: 10, cost: 5), .maybe, "$3.24 profit")
        XCTAssertEqual(ScoutMath.verdict(sale: 8, cost: 5), .skip)
        XCTAssertEqual(ScoutMath.verdict(sale: 20, cost: 30), .skip, "a loss")
    }

    func testAScanHasNoVerdictUntilThereIsAPriceAndACost() {
        var scan = ScoutScan(method: .barcode, title: "Thing", photo: Data())
        scan.cost = 5; XCTAssertNil(scan.verdict, "no price yet")
        scan.pricing = PricingRecommendation(sellFastPrice: 40, recommendedPrice: 45, maximizeReturnPrice: 50, soldMedian: 42, askingMedian: 50, soldLow: 35, soldHigh: 48, confidence: 0.5, rationale: "", dataSourceSummary: "")
        XCTAssertEqual(scan.verdict, .worthIt)
        scan.cost = nil; XCTAssertNil(scan.verdict)
    }

    func testSoldListingsLinkSearchesTheBarcodeWhenThereIsOne() throws {
        var scan = ScoutScan(method: .photo, title: "Pyrex 4-Cup Measuring Cup", photo: Data())
        var url = try XCTUnwrap(ScoutMath.soldListingsURL(for: scan))
        var items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(url.host, "www.ebay.com")
        XCTAssertEqual(items.first { $0.name == "_nkw" }?.value, "Pyrex 4-Cup Measuring Cup")
        XCTAssertEqual(items.first { $0.name == "LH_Sold" }?.value, "1")
        scan.gtin = "036000291452"
        url = try XCTUnwrap(ScoutMath.soldListingsURL(for: scan)); items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(items.first { $0.name == "_nkw" }?.value, "036000291452")
    }

    // MARK: History

    @MainActor func testHistoryKeepsTheNewestScansAndSurvivesARestart() {
        let file = root.appendingPathComponent("scout.json")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let history = ScoutHistory(url: file)
        for index in 0..<(ScoutHistory.limit + 5) { history.add(ScoutScan(method: .barcode, title: "Item \(index)", photo: Data([1]))) }
        XCTAssertEqual(history.scans.count, ScoutHistory.limit)
        XCTAssertEqual(history.scans.first?.title, "Item \(ScoutHistory.limit + 4)", "newest first")
        var changed = history.scans[0]; changed.cost = 3; history.update(changed)
        let reopened = ScoutHistory(url: file)
        XCTAssertEqual(reopened.scans.count, ScoutHistory.limit); XCTAssertEqual(reopened.scans.first?.cost, 3)
        reopened.clear(); XCTAssertTrue(ScoutHistory(url: file).scans.isEmpty)
    }

    // MARK: Scanning

    @MainActor private func session(research: FakeResearch, identification: FakeIdentification = FakeIdentification()) -> ScoutSession {
        var services = AppServices(); services.research = research; services.pricing = AskingPricePricingService(); services.identification = identification
        return ScoutSession(services: services, history: ScoutHistory(url: nil))
    }

    @MainActor func testABarcodeScanPricesTheItemWithoutTheAI() async {
        let research = FakeResearch([listing("LEGO Classic 10696 Medium Creative Brick Box", 30), listing("LEGO 10696 bricks lot extra", 34), listing("LEGO 10696", 36), listing("LEGO 10696 box", 40)])
        let identification = FakeIdentification()
        let scout = session(research: research, identification: identification)
        await scout.scan(ean13Image("4006381333931"))
        let scan = try? XCTUnwrap(scout.current)
        XCTAssertEqual(scan?.method, .barcode); XCTAssertEqual(scan?.gtin, "4006381333931")
        XCTAssertEqual(scan?.title, "LEGO Classic 10696 Medium Creative Brick Box", "eBay's best match names the product")
        XCTAssertNotNil(scan?.pricing); XCTAssertEqual(identification.calls, 0, "barcode scans are free")
        XCTAssertEqual(research.asked.first?.gtin, "4006381333931")
        XCTAssertEqual(scout.history.scans.count, 1)
    }

    @MainActor func testWithoutABarcodeThePhotoWaitsForTheSellerToChooseAnAnalysis() async {
        let research = FakeResearch([listing("Pyrex 4 cup", 12), listing("Pyrex 4-cup measuring", 14), listing("Pyrex measuring cup 4", 15)])
        let identification = FakeIdentification()
        let scout = session(research: research, identification: identification)
        await scout.scan(photo())
        XCTAssertNil(scout.current); XCTAssertNotNil(scout.pendingPhoto); XCTAssertEqual(identification.calls, 0, "nothing is spent until the seller asks")
        await scout.identifyPendingPhoto()
        XCTAssertEqual(identification.calls, 1)
        XCTAssertEqual(scout.current?.method, .photo); XCTAssertEqual(scout.current?.title, "Pyrex 4-Cup Measuring Cup")
        XCTAssertNil(scout.pendingPhoto)
        XCTAssertTrue(PhotoStorage.shared.sweep(keeping: []) == 0, "the photo sent for identification is not left behind")
    }

    @MainActor func testABarcodeWithNoListingsOffersPhotoIdentification() async {
        let scout = session(research: FakeResearch([]))
        await scout.scan(ean13Image("4006381333931"))
        XCTAssertNil(scout.current); XCTAssertNotNil(scout.pendingPhoto)
        XCTAssertEqual(scout.pendingReason, "Barcode 4006381333931 didn't match any eBay listings.")
    }

    @MainActor func testRunningOutOfAnalysesShowsThePlans() async {
        let identification = FakeIdentification(); identification.failure = HostedAIError(message: "You've used your free analyses.")
        let scout = session(research: FakeResearch([]), identification: identification)
        await scout.scan(photo()); await scout.identifyPendingPhoto()
        XCTAssertEqual(scout.paywallReason, "You've used your free analyses."); XCTAssertNil(scout.error)
        XCTAssertNotNil(scout.pendingPhoto, "kept, so the scan can carry on after a purchase")
    }

    @MainActor func testSellThisMakesADraftAtConfirmWithEverythingFilledIn() throws {
        var scan = ScoutScan(method: .barcode, title: "LEGO 10696", brand: "LEGO", category: "Hobby equipment", gtin: "4006381333931", comparables: [listing("LEGO 10696", 30)], photo: photo())
        scan.pricing = PricingRecommendation(sellFastPrice: 24, recommendedPrice: 27, maximizeReturnPrice: 30, soldMedian: 26, askingMedian: 30, soldLow: 22, soldHigh: 30, confidence: 0.4, rationale: "", dataSourceSummary: "")
        let item = try scan.sellItem()
        XCTAssertEqual(item.workflowStep, 1); XCTAssertEqual(item.title, "LEGO 10696"); XCTAssertEqual(item.gtin, "4006381333931")
        XCTAssertEqual(item.photos.count, 1); XCTAssertTrue(item.photos[0].isAvailable); XCTAssertEqual(item.coverPhotoID, item.photos[0].id)
        XCTAssertEqual(item.askingPrice, 27, "the recommended price"); XCTAssertEqual(item.comparables.count, 1)
    }

    /// Draws a real EAN-13 barcode (same as BookTests), so the reader is tested on an actual image.
    private func ean13Image(_ digits: String) -> Data {
        let l = ["0001101", "0011001", "0010011", "0111101", "0100011", "0110001", "0101111", "0111011", "0110111", "0001011"]
        let g = ["0100111", "0110011", "0011011", "0100001", "0011101", "0111001", "0000101", "0010001", "0001001", "0010111"]
        let r = ["1110010", "1100110", "1101100", "1000010", "1011100", "1001110", "1010000", "1000100", "1001000", "1110100"]
        let parity = ["LLLLLL", "LLGLGG", "LLGGLG", "LLGGGL", "LGLLGG", "LGGLLG", "LGGGLL", "LGLGLG", "LGLGGL", "LGGLGL"]
        let d = digits.compactMap { Int(String($0)) }
        var bits = "101"
        for (i, ch) in parity[d[0]].enumerated() { bits += ch == "L" ? l[d[i + 1]] : g[d[i + 1]] }
        bits += "01010"
        for i in 7...12 { bits += r[d[i]] }
        bits += "101"
        let unit: CGFloat = 4, quiet: CGFloat = 40, height: CGFloat = 240
        let size = CGSize(width: CGFloat(bits.count) * unit + quiet * 2, height: height + quiet * 2)
        return UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.95) { context in
            UIColor.white.setFill(); context.fill(CGRect(origin: .zero, size: size))
            UIColor.black.setFill()
            for (i, bit) in bits.enumerated() where bit == "1" { context.fill(CGRect(x: quiet + CGFloat(i) * unit, y: quiet, width: unit, height: height)) }
        }
    }
}

final class ScoutBuyingLimitTests: XCTestCase {
    func testExpenseAdjustedLimitAndProfit() throws {
        let plan = ScoutPlan(shipping: 8.50, supplies: 1.50, tax: 7)
        XCTAssertEqual(plan.profit(50, 20), 11.40, accuracy: 0.001)
        XCTAssertEqual(plan.verdict(50, 20), .maybe)
        let limit = try XCTUnwrap(plan.ceiling(50))
        XCTAssertEqual(limit, 15.32, accuracy: 0.001)
        XCTAssertEqual(plan.verdict(50, limit), .worthIt)
        XCTAssertNotEqual(plan.verdict(50, limit + 0.01), .worthIt)
    }

    func testMinimumProfitCanBindOrBeUnattainable() {
        let plan = ScoutPlan(fee: 0, fixed: 0, minimum: 12, roi: 25)
        XCTAssertNil(plan.ceiling(11))
        XCTAssertEqual(plan.ceiling(12), 0)
        XCTAssertEqual(plan.ceiling(20), 8)
        XCTAssertEqual(plan.verdict(20, 8.01), .maybe)
    }

    func testLegacyScanDefaultsAndCustomPlanRoundTrip() throws {
        var scan = ScoutScan(method: .barcode, title: "Book", photo: Data())
        let old = try JSONEncoder().encode(scan)
        XCTAssertEqual(try JSONDecoder().decode(ScoutScan.self, from: old).plan, ScoutPlan())
        scan.savedPlan = ScoutPlan(shipping: 6, tax: 7, roi: 40)
        let updated = try JSONEncoder().encode(scan)
        XCTAssertEqual(try JSONDecoder().decode(ScoutScan.self, from: updated), scan)
    }

    @MainActor func testUnreadableHistorySurvivesAndRetryMerges() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let damaged = Data("broken".utf8)
        try damaged.write(to: file)
        let history = ScoutHistory(url: file)
        history.add(ScoutScan(method: .barcode, title: "New", photo: Data()))
        XCTAssertNotNil(history.warning)
        XCTAssertEqual(try Data(contentsOf: file), damaged)
        let old = ScoutScan(method: .barcode, title: "Old", photo: Data())
        try JSONEncoder().encode([old]).write(to: file)
        history.retry()
        XCTAssertNil(history.warning)
        XCTAssertEqual(ScoutHistory(url: file).scans.map(\.title), ["New", "Old"])
    }

    @MainActor func testFailedWriteCanBeRetried() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("history.json")
        let history = ScoutHistory(url: file)
        history.add(ScoutScan(method: .barcode, title: "Book", photo: Data()))
        XCTAssertNotNil(history.warning)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        history.retry()
        XCTAssertNil(history.warning)
        XCTAssertEqual(ScoutHistory(url: file).scans.count, 1)
    }
}
