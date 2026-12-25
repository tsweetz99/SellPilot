import SwiftUI
import PhotosUI
import AVFoundation

/// "What's it worth?": scan an item in a store and decide whether to buy it to resell.
struct ScoutView: View {
    @State var session: ScoutSession
    /// Called with a new draft when the seller taps "Sell this".
    var onSell: (SellItem) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var camera = false
    @State private var selection: PhotosPickerItem?
    @State private var askConsent = false
    private var showsDemo: Bool { ProcessInfo.processInfo.arguments.contains("--ui-testing") }

    var body: some View {
        NavigationStack {
            ScrollView { VStack(alignment: .leading, spacing: 20) {
                if let warning = session.history.warning {
                    Text(warning).font(.callout)
                    Button("Retry saving history") { session.history.retry() }
                }
                if let scan = session.current {
                    ScoutResultView(scan: scan, session: session, onSell: sell)
                } else {
                    intro
                    if session.busy { PilotCard { HStack(spacing: 12) { ProgressView(); Text(session.stage ?? "Working…") } }.accessibilityIdentifier("scoutWorking") }
                    else if session.pendingPhoto != nil { photoOffer }
                    recent
                }
            }.padding(22) }
            .background(PilotTheme.background)
            .navigationTitle("Scout").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { if session.current != nil { Button { session.reset() } label: { Label("Scan another", systemImage: "chevron.left") }.disabled(session.busy) } }
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() }.disabled(session.busy) }
            }
            .interactiveDismissDisabled(session.busy)
            .sheet(isPresented: $camera) { CameraPicker { data in Task { await session.scan(data) } } }
            .onChange(of: selection) { _, picked in
                guard let picked else { return }
                Task { defer { selection = nil }; if let data = try? await picked.loadTransferable(type: Data.self) { await session.scan(data) } else { session.error = "That photo couldn't be imported." } }
            }
            .confirmationDialog("Send this photo to an AI service?", isPresented: $askConsent, titleVisibility: .visible) {
                Button("Allow and identify") { AIConsent.given = true; Task { await session.identifyPendingPhoto() } }
                Button("Cancel", role: .cancel) {}
            } message: { Text(session.services.identification.disclosure ?? "") }
            .sheet(isPresented: Binding(get: { session.paywallReason != nil }, set: { if !$0 { session.paywallReason = nil } }), onDismiss: {
                // If the seller bought something, carry on with the identification they asked for.
                if session.pendingPhoto != nil, (PurchaseStore.shared.allowance?.available ?? 0) > 0 { Task { await session.identifyPendingPhoto() } }
            }) { PaywallView(reason: session.paywallReason) }
            .alert("Scout", isPresented: Binding(get: { session.error != nil }, set: { if !$0 { session.error = nil } })) { Button("OK") { session.error = nil } } message: { Text(session.error ?? "") }
        }
    }

    private var intro: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("What's it worth?").font(.largeTitle.bold())
            Text("Photograph the item's barcode to see what it's selling for on eBay. No barcode? SellPilot can identify it from a photo instead.").foregroundStyle(PilotTheme.muted)
            AdaptiveStack {
                Button { openCamera() } label: { Label("Camera", systemImage: "barcode.viewfinder").padding(14) }.accessibilityIdentifier("scoutCamera")
                PhotosPicker(selection: $selection, matching: .images) { Label("Photo library", systemImage: "photo.on.rectangle").padding(14) }
            }.buttonStyle(.bordered).disabled(session.busy)
            if showsDemo { Button("Try with a demo photo") { demo() }.accessibilityIdentifier("scoutDemo").disabled(session.busy) }
            Label("Barcode scans are free and unlimited.", systemImage: "checkmark.seal").font(.caption).foregroundStyle(PilotTheme.accent)
        }
    }

    private var photoOffer: some View {
        PilotCard {
            if let data = session.pendingPhoto, let image = UIImage(data: data) { Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 180).frame(maxWidth: .infinity).accessibilityLabel("The photo you took") }
            Text(session.pendingReason ?? "No barcode found.").font(.headline)
            Text("Identify it from the photo instead. This uses 1 analysis\(allowanceNote).").font(.subheadline).foregroundStyle(PilotTheme.muted)
            PrimaryButton(title: "Identify from photo", icon: "sparkles") {
                if session.services.usesLiveIdentification && !AIConsent.given { askConsent = true } else { Task { await session.identifyPendingPhoto() } }
            }.accessibilityIdentifier("scoutIdentify")
            Text("Or retake the photo with the barcode in focus, which is free.").font(.caption).foregroundStyle(PilotTheme.muted)
        }
    }

    private var allowanceNote: String {
        guard session.services.usesLiveIdentification, PurchaseStore.shared.paywallOn, let allowance = PurchaseStore.shared.allowance else { return "" }
        return " (\(allowance.summary.prefix(1).lowercased() + allowance.summary.dropFirst()))"
    }

    @ViewBuilder private var recent: some View {
        if !session.history.scans.isEmpty {
            HStack { Text("Recent scans").font(.title2.bold()); Spacer(); Button("Clear") { session.history.clear() }.font(.subheadline) }
            ForEach(session.history.scans) { scan in
                Button { session.show(scan) } label: { ScoutRow(scan: scan) }.buttonStyle(.plain)
                    .contextMenu { Button("Delete", role: .destructive) { session.history.remove(scan.id) } }
            }
        }
    }

    private func demo() {
        #if DEBUG
        if ScreenshotDemo.enabled, let scan = ScreenshotDemo.scoutScan() { session.show(scan); return }
        #endif
        Task { await session.scan(PhotoImport.demoPhoto()) }
    }

    private func openCamera() {
        Task {
            guard UIImagePickerController.isSourceTypeAvailable(.camera) else { session.error = "Camera unavailable on this device. Choose a photo from your library."; return }
            if await AVCaptureDevice.requestAccess(for: .video) { camera = true } else { session.error = "Allow camera access in Settings, or choose a photo from your library." }
        }
    }

    private func sell(_ scan: ScoutScan) {
        do { onSell(try scan.sellItem()); dismiss() }
        catch { session.error = "Couldn't save this photo on your device: \(error.localizedDescription)" }
    }
}

/// The answer for one scan: price, profit at the store's price, and what to do next.
struct ScoutResultView: View {
    var scan: ScoutScan
    var session: ScoutSession
    var onSell: (ScoutScan) -> Void
    @State private var editingPlan = false
    @State private var costText = ""
    @FocusState private var costFocused: Bool
    @Environment(\.dynamicTypeSize) private var textSize

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let image = UIImage(data: scan.photo) { Image(uiImage: image).resizable().scaledToFit().frame(maxHeight: 220).frame(maxWidth: .infinity).clipShape(RoundedRectangle(cornerRadius: 16)).accessibilityLabel("Photo of the item") }
            VStack(alignment: .leading, spacing: 6) {
                Text(scan.title).font(.title2.bold()).accessibilityIdentifier("scoutTitle")
                Label(scan.method == .barcode ? "Matched by barcode" : "Identified from your photo by AI. Check it's right.", systemImage: scan.method == .barcode ? "barcode" : "sparkles").font(.caption).foregroundStyle(PilotTheme.muted)
            }
            prices
            if scan.estimatedSale != nil { profit }
            if let url = ScoutMath.soldListingsURL(for: scan) {
                Link(destination: url) { Label("Check sold prices on eBay", systemImage: "safari").frame(maxWidth: .infinity).padding(12) }.buttonStyle(.bordered).accessibilityIdentifier("scoutSold")
            }
            PrimaryButton(title: "Sell this", icon: "tag.fill") { onSell(scan) }.accessibilityIdentifier("scoutSell")
            Button { session.reset() } label: { Label("Scan another", systemImage: "barcode.viewfinder").frame(maxWidth: .infinity).padding(12) }.buttonStyle(.bordered)
        }
        .onAppear { costText = scan.cost.map { String(format: "%.2f", $0) } ?? "" }
        .sheet(isPresented: $editingPlan) { ScoutPlanForm(scan: scan) { session.setPlan($0) } }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if scan.estimatedSale != nil {
                    Button { costFocused = false; editingPlan = true } label: {
                        Image(systemName: "dollarsign.circle").imageScale(.large)
                    }
                    .accessibilityLabel("Costs and profit targets")
                    .accessibilityIdentifier("scoutEditPlan")
                }
            }
            ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { costFocused = false } } }
    }

    @ViewBuilder private var prices: some View {
        PilotCard {
            if let pricing = scan.pricing {
                Text(pricing.source == nil ? "SIMULATED PRICES · Demo data" : "EBAY ASKING PRICES · Not sold prices").font(.caption.bold()).foregroundStyle(PilotTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Likely sells for").font(.caption).foregroundStyle(PilotTheme.muted)
                    Text(pricing.soldMedian.money).font(.system(.largeTitle, design: .rounded).weight(.bold)).accessibilityIdentifier("scoutSale")
                    Text("Usually \(pricing.soldLow.money)–\(pricing.soldHigh.money)").font(.subheadline)
                }
                Divider()
                AdaptiveStack(spacing: 16) {
                    stat("Typical asking", pricing.askingMedian.money)
                    if !textSize.isAccessibilitySize { Spacer() }
                    stat("Listings found", "\(scan.listingCount)")
                }
                Text(pricing.dataSourceSummary).font(.caption).foregroundStyle(PilotTheme.muted)
            } else {
                Text("Not enough to price").font(.headline)
                Text(scan.note ?? "Too few similar listings were found.").font(.subheadline).foregroundStyle(PilotTheme.muted)
                if scan.listingCount > 0 { Text("\(scan.listingCount) listing\(scan.listingCount == 1 ? "" : "s") found. Check sold prices on eBay before buying.").font(.caption) }
            }
        }
    }

    private var profit: some View {
        PilotCard {
            Text("What does it cost here?").font(.headline)
            HStack {
                Text("$").foregroundStyle(PilotTheme.muted)
                TextField("Store price", text: $costText).keyboardType(.decimalPad).focused($costFocused).accessibilityIdentifier("scoutCost")
                    .onChange(of: costText) { _, text in session.setCost(Double(text.replacingOccurrences(of: ",", with: "."))) }
            }.font(.title3)
            if let sale = scan.estimatedSale, let cost = scan.cost, let verdict = scan.verdict {
                let net = scan.plan.profit(sale, cost)
                HStack(alignment: .firstTextBaseline) {
                    Text(verdict.rawValue).font(.title.bold()).foregroundStyle(color(verdict)).accessibilityIdentifier("scoutVerdict")
                    Spacer()
                    Text("\(net >= 0 ? "" : "−")\(abs(net).money) profit").font(.headline)
                }
                Text("\(sale.money) estimated sale · \(scan.plan.invested(cost).money) cost with tax").font(.caption).foregroundStyle(PilotTheme.muted)
            } else {
                Text("Enter the price to see the estimated profit.").font(.subheadline).foregroundStyle(PilotTheme.muted)
            }
            if let sale = scan.estimatedSale {
                Text(scan.plan.ceiling(sale).map { "Pay up to \($0.money) before tax." } ?? "Profit target out of reach.").font(.headline).accessibilityIdentifier("scoutLimit")
                Text("Confidence: \(scan.evidence). Tap the dollar icon for costs and targets.").font(.caption).foregroundStyle(PilotTheme.muted)
            }
        }
    }

    private func stat(_ title: String, _ value: String) -> some View { VStack(alignment: .leading, spacing: 4) { Text(title).font(.caption).foregroundStyle(PilotTheme.muted); Text(value).font(.title3.bold()) } }
    private func color(_ verdict: ScoutMath.Verdict) -> Color { switch verdict { case .worthIt: PilotTheme.accent; case .maybe: PilotTheme.caution; case .skip: PilotTheme.negative } }
}

/// A recent scan in the history list.
struct ScoutRow: View {
    var scan: ScoutScan
    var body: some View {
        HStack(spacing: 14) {
            if let image = UIImage(data: scan.photo) { Image(uiImage: image).resizable().scaledToFill().frame(width: 64, height: 64).clipShape(RoundedRectangle(cornerRadius: 12)).accessibilityHidden(true) }
            VStack(alignment: .leading, spacing: 4) {
                Text(scan.title).font(.headline).lineLimit(2)
                Text(scan.estimatedSale.map { "Likely \($0.money)" } ?? "No price").font(.subheadline)
                Text(scan.date, style: .relative).font(.caption2).foregroundStyle(PilotTheme.muted)
            }
            Spacer(minLength: 0)
            if let verdict = scan.verdict { Text(verdict.rawValue).font(.caption.bold()).padding(7).background(PilotTheme.accent.opacity(0.10), in: Capsule()) }
        }.padding(14).background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 18))
            .accessibilityElement(children: .combine)
    }
}

private struct ScoutPlanForm: View {
    @Environment(\.dismiss) private var dismiss
    @State private var entries: [String]
    let save: (ScoutPlan) -> Void
    private let labels = ["Shipping you cover ($)", "Packaging ($)", "Purchase tax (%)", "Selling fee (%)", "Per-order fee ($)", "Minimum profit ($)", "Minimum return (%)"]

    let scan: ScoutScan
    init(scan: ScoutScan, save: @escaping (ScoutPlan) -> Void) {
        self.scan = scan
        let plan = scan.plan
        self.save = save
        _entries = State(initialValue: [plan.shipping, plan.supplies, plan.tax, plan.fee, plan.fixed, plan.minimum, plan.roi].map { String(format: "%.2f", $0) })
    }

    private var validated: ScoutPlan? {
        let values = entries.compactMap { Double($0.replacingOccurrences(of: ",", with: ".")) }
        guard values.count == labels.count, values.allSatisfy({ $0.isFinite && $0 >= 0 && $0 <= 1_000_000 }),
              values[2] <= 100, values[3] <= 100 else { return nil }
        return ScoutPlan(shipping: values[0], supplies: values[1], tax: values[2], fee: values[3], fixed: values[4], minimum: values[5], roi: values[6])
    }

    var body: some View {
        NavigationStack {
            Form {
                if let plan = validated, let p = scan.pricing {
                    Section("Estimated from asking prices") {
                        Text("Confidence: \(scan.evidence) based on listing count and price spread. Check sold listings before buying.")
                        Text("After fees and expenses: \(plan.proceeds(p.soldMedian).money)")
                        if let cost = scan.cost {
                            Text("Profit range: \(plan.profit(p.soldLow, cost).money) to \(plan.profit(p.soldHigh, cost).money)")
                        }
                        Text(plan.ceiling(p.soldMedian).map { "Maximum before tax: \($0.money)" } ?? "Profit target out of reach.")
                    }
                }
                Section("For this scan") {
                    ForEach(labels.indices, id: \.self) { i in
                        VStack(alignment: .leading) {
                            Text(labels[i]).font(.caption)
                            TextField(labels[i], text: $entries[i]).keyboardType(.decimalPad).accessibilityLabel(Text(labels[i]))
                        }
                    }
                }
                Text("Return is profit divided by store price including purchase tax. Enter only shipping you pay out of pocket. Fees are estimated on the item price.")
                if validated == nil { Text("Use nonnegative numbers. Purchase tax and selling fee cannot exceed 100%.").foregroundStyle(.red) }
            }
            .navigationTitle("Costs and targets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { if let plan = validated { save(plan); dismiss() } }.disabled(validated == nil)
                }
            }
        }
    }
}
