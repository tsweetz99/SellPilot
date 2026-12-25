import Foundation
import Observation

/// Scout answers "is this worth buying to resell?" in the store: scan a barcode (free, no AI) or identify the item from a photo
/// (one analysis), then see what similar items ask on eBay and the estimated profit at the store's price.

/// The money side of a Scout result. eBay's fee is an estimate: most categories charge a final value fee of about 13.6% of the
/// total plus $0.40 per order. Shipping is left out because buyers usually pay it.
enum ScoutMath {
    static let feeRate = 0.136
    static let feePerOrder = 0.40
    /// "Worth it" needs at least this much profit, and at least as much profit as the item costs (the money at least doubles).
    static let worthItProfit = 10.0
    /// Below this, the trip to the post office is not worth it.
    static let maybeProfit = 3.0

    enum Verdict: String, Codable, Equatable { case worthIt = "Worth it", maybe = "Maybe", skip = "Skip" }

    static func fees(onSale sale: Double) -> Double { sale <= 0 ? 0 : (sale * feeRate + feePerOrder) }
    static func profit(sale: Double, cost: Double) -> Double { sale - fees(onSale: sale) - cost }

    static func verdict(sale: Double, cost: Double) -> Verdict {
        let profit = profit(sale: sale, cost: cost)
        if profit >= worthItProfit && profit >= cost { return .worthIt }
        if profit >= maybeProfit { return .maybe }
        return .skip
    }

    /// eBay's own search of sold listings, which the app cannot read itself. Searches the barcode when there is one.
    static func soldListingsURL(for scan: ScoutScan) -> URL? {
        let query = scan.isbn ?? scan.gtin ?? scan.title
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        var components = URLComponents(string: "https://www.ebay.com/sch/i.html")!
        components.queryItems = [URLQueryItem(name: "_nkw", value: query), URLQueryItem(name: "LH_Sold", value: "1"), URLQueryItem(name: "LH_Complete", value: "1")]
        return components.url
    }
}

/// One scan, kept on the phone in the Scout history. It carries its own photo (a resized JPEG), so it never depends on the
/// photo files that belong to saved items.
struct ScoutScan: Codable, Equatable, Identifiable {
    enum Method: String, Codable { case barcode, photo }
    var id = UUID()
    var date = Date()
    var method: Method
    var title: String
    var brand = ""
    var model = ""
    var category = "Other"
    var condition: ItemCondition = .good
    var isbn: String? = nil
    var gtin: String? = nil
    var bookDetails: BookDetails? = nil
    var identification: ProductIdentification? = nil
    var comparables: [MarketComparable] = []
    var pricing: PricingRecommendation? = nil
    /// What the item costs in the store, if the seller entered it.
    var cost: Double? = nil
    var savedPlan: ScoutPlan?
    var plan: ScoutPlan { savedPlan ?? ScoutPlan() }
    var evidence: String {
        guard let p = pricing, p.source != nil else { return "Demo only" }
        guard listingCount >= 3 else { return "Insufficient matches" }
        guard p.soldMedian > 0, p.soldHigh - p.soldLow <= p.soldMedian * 0.6 else { return "Low · wide range" }
        return listingCount < 6 ? "Low" : (listingCount < 16 ? "Moderate" : "Higher")
    }
    var photo: Data
    /// Why there is no price, when there is none.
    var note: String? = nil

    var listingCount: Int { comparables.filter { $0.status == .active }.count }
    /// The likely sale price used for the profit estimate.
    var estimatedSale: Double? { pricing?.soldMedian }
    var verdict: ScoutMath.Verdict? {
        guard let sale = estimatedSale, let cost, cost >= 0 else { return nil }
        return plan.verdict(sale, cost)
    }

    /// A draft for the selling flow, starting at Confirm with everything Scout found filled in.
    func sellItem() throws -> SellItem {
        var item = SellItem()
        let saved = try SellItemPhoto(originalData: photo, previewData: photo)
        item.photos = [saved]; item.coverPhotoID = saved.id
        item.title = title; item.brand = brand; item.model = model; item.category = category; item.condition = condition
        item.isbn = isbn; item.gtin = gtin; item.bookDetails = bookDetails
        item.identification = identification; item.confidenceScore = identification?.confidenceScore ?? 0
        if let identification { item.subcategory = identification.subcategory; item.color = identification.color }
        item.comparables = comparables; item.pricing = pricing
        item.askingPrice = pricing?.price(for: item.pricingStrategy) ?? 0
        item.workflowStep = 1
        return item
    }
}

/// The last few scans, newest first, in one small file next to the app's data. Not part of backups: scans are scratch work.
@MainActor @Observable final class ScoutHistory {
    static let limit = 20
    private(set) var scans: [ScoutScan] = []
    private let url: URL?
    private(set) var warning: String?
    private var blocked = false

    init(url: URL? = ScoutHistory.defaultURL) {
        self.url = url
        guard let url else { warning = "History is available only during this session."; return }
        do {
            scans = try JSONDecoder().decode([ScoutScan].self, from: Data(contentsOf: url))
        } catch CocoaError.fileReadNoSuchFile {
            // First launch.
        } catch {
            blocked = true
            warning = "History could not be read. The original file is protected. New scans are temporary until recovery."
        }
    }

    nonisolated static var defaultURL: URL? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("--ui-testing"), let name = ProcessInfo.processInfo.environment["SELLPILOT_TEST_STORE"] {
            return support.appendingPathComponent("test-scout-\(name).json")
        }
        #endif
        return support.appendingPathComponent("scout-history.json")
    }

    func add(_ scan: ScoutScan) { scans.removeAll { $0.id == scan.id }; scans.insert(scan, at: 0); scans = Array(scans.prefix(Self.limit)); write() }
    func update(_ scan: ScoutScan) { guard let index = scans.firstIndex(where: { $0.id == scan.id }) else { return }; scans[index] = scan; write() }
    func remove(_ id: UUID) { scans.removeAll { $0.id == id }; write() }
    func clear() { scans = []; write() }

    func retry() {
        guard let url else { return }
        if blocked {
            do {
                let previous = try JSONDecoder().decode([ScoutScan].self, from: Data(contentsOf: url))
                let ids = Set(scans.map(\.id))
                scans = Array((scans + previous.filter { !ids.contains($0.id) }).prefix(Self.limit))
                blocked = false
            } catch { return }
        }
        write()
    }

    private func write() {
        guard let url, !blocked else { return }
        do {
            try JSONEncoder().encode(scans).write(to: url, options: [.atomic, .completeFileProtection])
            warning = nil
        } catch {
            warning = "History changes are in memory only. Check available storage and retry."
        }
    }
}

/// Runs one scan at a time for the Scout screen.
@MainActor @Observable final class ScoutSession {
    var services: AppServices
    let history: ScoutHistory
    var busy = false
    var stage: String?
    var error: String?
    /// Set when the seller is out of analyses; the screen then shows the plans.
    var paywallReason: String?
    /// A photo with no usable barcode, waiting for the seller to choose photo identification (which uses an analysis).
    var pendingPhoto: Data?
    /// Why the barcode path did not give an answer, shown above the "identify from photo" offer.
    var pendingReason: String?
    var current: ScoutScan?

    init(services: AppServices, history: ScoutHistory) { self.services = services; self.history = history }

    /// A new photo: try its barcode first, which costs nothing. Without one, hold the photo and offer photo identification.
    func scan(_ data: Data) async {
        guard !busy else { return }
        guard let photo = ImageResizer.jpeg(from: data, maxPixel: 1600, quality: 0.85) else { error = "That photo couldn't be read. Try another."; return }
        busy = true; defer { busy = false; stage = nil }
        current = nil; pendingPhoto = nil; pendingReason = nil
        stage = "Looking for a barcode…"
        guard let code = await BarcodeReader.productCode(in: data) else {
            pendingPhoto = photo; pendingReason = "No barcode found in this photo."
            return
        }
        var item = SellItem(); item.title = ""; item.condition = .good
        var details: BookDetails?
        if let isbn = ISBN.normalize(code) {
            item.isbn = isbn; item.category = "Books"
            stage = "Looking up the book…"
            details = try? await services.books?.lookup(isbn: isbn)
            if let details { item.title = details.listingTitle; item.brand = details.publisher ?? "" }
        } else { item.gtin = code }
        stage = "Checking eBay…"
        let comparables = (try? await services.research.research(item: item)) ?? []
        guard !comparables.isEmpty else {
            pendingPhoto = photo; pendingReason = "Barcode \(code) didn't match any eBay listings."
            return
        }
        if item.title.isEmpty { item.title = Self.productName(from: comparables) }
        var scan = ScoutScan(method: .barcode, title: item.title, brand: item.brand, category: item.category, condition: item.condition, isbn: item.isbn, gtin: item.gtin, bookDetails: details, comparables: comparables, photo: photo)
        item.title = scan.title
        await price(&scan, item: item)
        finish(scan)
    }

    /// Identifies the held photo with the AI service (one analysis), then prices it. The screen asks for consent first.
    func identifyPendingPhoto() async {
        guard !busy, let photo = pendingPhoto else { return }
        busy = true; defer { busy = false; stage = nil }
        stage = "Identifying the item…"
        let result: ProductIdentification
        do {
            // The identification services take saved photos; this one is removed as soon as the answer is back.
            let temporary = try SellItemPhoto(originalData: photo, previewData: nil)
            defer { PhotoStorage.shared.delete(ids: [temporary.id]) }
            result = try await services.identification.identify(photos: [temporary])
        } catch let failure as HostedAIError { paywallReason = failure.message; return }
        catch { self.error = "Couldn't identify the item: \(error.localizedDescription)"; return }
        pendingPhoto = nil; pendingReason = nil
        var item = SellItem()
        item.title = result.product.title; item.brand = result.product.brand; item.model = result.product.model; item.category = result.product.category
        item.condition = result.detectedCondition; item.subcategory = result.subcategory; item.color = result.color
        var scan = ScoutScan(method: .photo, title: item.title, brand: item.brand, model: item.model, category: item.category, condition: item.condition, identification: result, photo: photo)
        stage = "Checking eBay…"
        do { scan.comparables = try await services.research.research(item: item) }
        catch { scan.note = "Couldn't get eBay prices: \(error.localizedDescription)"; finish(scan); return }
        await price(&scan, item: item)
        finish(scan)
    }

    func setPlan(_ plan: ScoutPlan) {
        guard var scan = current else { return }
        scan.savedPlan = plan
        current = scan
        history.update(scan)
    }

    func setCost(_ cost: Double?) {
        guard var scan = current else { return }
        scan.cost = cost.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
        current = scan; history.update(scan)
    }

    func show(_ scan: ScoutScan) { current = scan; pendingPhoto = nil; pendingReason = nil }
    func reset() { current = nil; pendingPhoto = nil; pendingReason = nil }

    private func price(_ scan: inout ScoutScan, item: SellItem) async {
        do { scan.pricing = try await services.pricing.analyze(item: item, comparables: scan.comparables) }
        catch { scan.note = error.localizedDescription }
    }

    private func finish(_ scan: ScoutScan) { current = scan; history.add(scan) }

    /// A barcode gives no name, so use the title of eBay's best match for it.
    static func productName(from comparables: [MarketComparable]) -> String {
        comparables.lazy.map { $0.title.trimmingCharacters(in: .whitespacesAndNewlines) }.first { !$0.isEmpty } ?? "Scanned product"
    }
}

/// All amounts in USD. Shipping is the seller's unreimbursed expense.
struct ScoutPlan: Codable, Equatable {
    var shipping = 0.0
    var supplies = 0.0
    var tax = 0.0
    var fee = 13.6
    var fixed = 0.40
    var minimum = 10.0
    var roi = 100.0

    func proceeds(_ sale: Double) -> Double {
        sale * (1 - fee / 100) - fixed - shipping - supplies
    }
    func invested(_ price: Double) -> Double { price * (1 + tax / 100) }
    func profit(_ sale: Double, _ price: Double) -> Double { proceeds(sale) - invested(price) }
    func ceiling(_ sale: Double) -> Double? {
        let available = proceeds(sale)
        guard available >= minimum else { return nil }
        let budget = min(available - minimum, available / (1 + roi / 100))
        return floor(budget / (1 + tax / 100) * 100 + 1e-8) / 100
    }
    func verdict(_ sale: Double, _ price: Double) -> ScoutMath.Verdict {
        if let limit = ceiling(sale), price <= limit { return .worthIt }
        return profit(sale, price) >= ScoutMath.maybeProfit ? .maybe : .skip
    }
}

