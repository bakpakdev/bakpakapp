import AVFoundation
import PhotosUI
import SwiftUI
import UIKit

struct SellFlowView: View {
    @EnvironmentObject private var appState: AppState
    @State private var phase: Phase = .scan
    @State private var prefill: ListingAIPrefill?
    @State private var scanSession = 0

    private enum Phase {
        case scan
        case listing
    }

    var body: some View {
        Group {
            switch phase {
            case .scan:
                IdentifyClothingView { draft in
                    prefill = draft
                    withAnimation(Motion.snappy) {
                        phase = .listing
                    }
                } onSkip: {
                    prefill = nil
                    withAnimation(Motion.snappy) {
                        phase = .listing
                    }
                }
                .id(scanSession)
            case .listing:
                CreateListingView(prefill: prefill) {
                    prefill = nil
                    scanSession += 1
                    withAnimation(Motion.snappy) {
                        phase = .scan
                    }
                }
            }
        }
        .onChange(of: appState.sellCameraToken) { token in
            guard token > 0 else { return }
            prefill = nil
            phase = .scan
            scanSession += 1
        }
    }
}

private struct ScanPhoto: Identifiable {
    let id: String
    let image: UIImage
}

struct IdentifyClothingView: View {
    var onConfirmed: (ListingAIPrefill) -> Void
    var onSkip: () -> Void

    @Environment(\.campusTheme) private var campusTheme

    @State private var photos: [ScanPhoto] = []
    @State private var result: ClothingIdentifyResult?
    @State private var isIdentifying = false
    @State private var identifyError: ClothingIdentifyError?
    @State private var showCamera = false
    @State private var showLibrary = false
    @State private var cameraUnavailable = false
    @State private var libraryItems: [PhotosPickerItem] = []
    @State private var didAttemptInitialCamera = false
    @State private var editingField: SummaryField?
    @State private var draftTitle = ""
    @State private var draftBrand = ""
    @State private var draftColor = ""
    @State private var draftType = ""
    @State private var draftConditionID = ""
    @State private var draftSizeID = ""
    @State private var draftPrice = ""
    @State private var draftPriceMin: Double?
    @State private var draftPriceMax: Double?
    @State private var draftDepartment = ""

    private enum SummaryField: String, Identifiable {
        case title, category, brand, condition, size, price, color
        var id: String { rawValue }
    }

    private var remainingSlots: Int { max(0, 5 - photos.count) }
    private var hasResult: Bool { result != nil && !isIdentifying && identifyError == nil && !photos.isEmpty }

    private var cameraAvailable: Bool {
        UIImagePickerController.isSourceTypeAvailable(.camera)
    }

    var body: some View {
        ZStack {
            AuroraBackground()

            if hasResult {
                confirmationScroll
            } else {
                captureLanding
            }

            if isIdentifying {
                identifyingOverlay
            }
        }
        .preferredColorScheme(campusTheme.isDark ? .dark : .light)
        .toolbar(.hidden, for: .navigationBar)
        .fullScreenCover(isPresented: $showCamera) {
            PopupCameraView(
                onCapture: { image in
                    appendPhotos([image])
                },
                onPickLibrary: {
                    showLibrary = true
                },
                maxCaptures: remainingSlots
            )
            .ignoresSafeArea()
        }
        .photosPicker(
            isPresented: $showLibrary,
            selection: $libraryItems,
            maxSelectionCount: max(1, remainingSlots),
            matching: .images
        )
        .onChange(of: libraryItems) { items in
            guard !items.isEmpty else { return }
            Task { await loadLibraryImages(items) }
        }
        .alert("Camera unavailable", isPresented: $cameraUnavailable) {
            Button("Open Settings") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            Button("Choose from library") { showLibrary = true }
            Button("Not now", role: .cancel) {}
        } message: {
            Text("Camera access is off. Turn it on in Settings, or choose photos from your library.")
        }
        .sheet(item: $editingField) { field in
            summaryEditSheet(field)
        }
        .onAppear {
            presentInitialCameraIfNeeded()
        }
    }

    private func pageHeader(title: String, subtitle: String, caption: String?, step: Int? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let step {
                SellStepProgress(step: step)
                    .padding(.bottom, 12)
            }
            Text(title)
                .font(Theme.syne(36, weight: .bold))
                .foregroundStyle(campusTheme.textPrimary)
            Text(subtitle)
                .font(Theme.syne(28, weight: .semibold))
                .foregroundStyle(campusTheme.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let caption {
                Text(caption)
                    .font(Theme.syne(14, weight: .regular))
                    .foregroundStyle(campusTheme.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.top, 10)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 22)
    }

    private func sectionTitle(_ title: String) -> some View {
        Text(title)
            .font(Theme.syne(18, weight: .semibold))
            .foregroundStyle(campusTheme.textPrimary)
    }

    private func cardBackground(cornerRadius: CGFloat = 26) -> some View {
        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            .fill(campusTheme.surface)
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(campusTheme.border, lineWidth: 1)
            )
    }

    private var captureLanding: some View {
        VStack(spacing: 0) {
            pageHeader(
                title: "sell",
                subtitle: "scan your piece",
                caption: photos.isEmpty
                    ? "Take a photo of your item. We’ll identify it for you."
                    : "Add up to 5 photos. We’ll use all of them to identify the listing.",
                step: 1
            )

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    if !photos.isEmpty {
                        sectionTitle("your photos")
                    }
                    if photos.isEmpty {
                        cameraFirstPrompt
                    } else {
                        photoGrid
                    }

                    if let identifyError {
                        VStack(spacing: 8) {
                            Text(identifyError.localizedDescription)
                                .font(Theme.syne(14, weight: .semibold))
                                .foregroundStyle(campusTheme.textPrimary)
                                .multilineTextAlignment(.center)
                            Text(identifyError.retryHint)
                                .font(Theme.syne(13))
                                .foregroundStyle(campusTheme.textMuted)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(16)
                        .background(cardBackground())
                    }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, PopupTabBar.clearance)
            }

            if !photos.isEmpty {
                VStack(spacing: 10) {
                    Button {
                        Motion.haptic(.medium)
                        Task { await identifyPhotos() }
                    } label: {
                        labelButton(
                            title: "Scan \(photos.count) photo\(photos.count == 1 ? "" : "s")",
                            filled: true
                        )
                    }
                    .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
                    .disabled(isIdentifying)

                    skipScanButton
                }
                .padding(.horizontal, 20)
                .padding(.top, 8)
                .padding(.bottom, PopupTabBar.clearance)
            }
        }
    }

    private var skipScanButton: some View {
        Button {
            Motion.haptic(.light)
            onSkip()
        } label: {
            VStack(spacing: 4) {
                Text("Skip scan, type details")
                    .font(Theme.syne(15, weight: .bold))
                Text("Fill in title, brand, and price yourself")
                    .font(Theme.syne(12, weight: .medium))
                    .opacity(0.8)
            }
            .foregroundStyle(campusTheme.textPrimary)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 14)
            .background(campusTheme.elevatedSurface)
            .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .stroke(campusTheme.border, lineWidth: 1)
            )
        }
        .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
        .accessibilityLabel("Skip scan and type listing details yourself")
    }

    private var cameraFirstPrompt: some View {
        VStack(spacing: 16) {
            Image(systemName: "camera.viewfinder")
                .font(.system(size: 38, weight: .medium))
                .foregroundStyle(campusTheme.tint)
                .frame(width: 104, height: 104)
                .background(Circle().fill(campusTheme.elevatedSurface))
                .padding(.top, 10)

            Text("Point your camera at the item")
                .font(Theme.syne(18, weight: .bold))
                .foregroundStyle(campusTheme.textPrimary)
                .multilineTextAlignment(.center)

            Button {
                Motion.haptic(.medium)
                openCamera()
            } label: {
                labelButton(title: "Open camera", filled: true)
            }
            .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))

            Button {
                Motion.haptic(.light)
                showLibrary = true
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "photo.on.rectangle")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Choose from camera roll")
                        .font(Theme.syne(15, weight: .bold))
                }
                .foregroundStyle(campusTheme.textPrimary)
                .frame(maxWidth: .infinity)
                .frame(height: 58)
                .background(campusTheme.elevatedSurface)
                .clipShape(Capsule())
            }
            .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))

            Text("Pick up to 5 photos from your camera roll")
                .font(Theme.syne(12))
                .foregroundStyle(campusTheme.textMuted)

            skipScanButton
                .padding(.top, 4)
        }
        .padding(16)
        .frame(maxWidth: .infinity)
        .background(cardBackground())
    }

    private var photoGrid: some View {
        let columns = [GridItem(.flexible()), GridItem(.flexible()), GridItem(.flexible())]
        return LazyVGrid(columns: columns, spacing: 10) {
            ForEach(Array(photos.enumerated()), id: \.element.id) { idx, photo in
                ZStack(alignment: .topTrailing) {
                    Image(uiImage: photo.image)
                        .resizable()
                        .scaledToFill()
                        .frame(height: 108)
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                    if idx == 0 {
                        Text("Cover")
                            .font(Theme.syne(9, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(campusTheme.primary)
                            .clipShape(Capsule())
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    }
                    Button {
                        photos.removeAll { $0.id == photo.id }
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 22, height: 22)
                            .background(Color.black.opacity(0.55))
                            .clipShape(Circle())
                    }
                    .padding(8)
                }
            }
            if remainingSlots > 0 {
                addPhotoTile(icon: "camera.fill", title: "Camera") {
                    openCamera()
                }
                addPhotoTile(icon: "photo.on.rectangle", title: "Roll") {
                    showLibrary = true
                }
            }
        }
    }

    private func addPhotoTile(icon: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(campusTheme.textPrimary)
                    .frame(width: 42, height: 42)
                    .background(Circle().fill(campusTheme.elevatedSurface))
                Text(title)
                    .font(Theme.syne(12, weight: .semibold))
                    .foregroundStyle(campusTheme.textPrimary)
            }
            .frame(maxWidth: .infinity)
            .frame(height: 108)
            .background(cardBackground(cornerRadius: 20))
        }
        .buttonStyle(BouncyButtonStyle(pressedScale: 0.96))
    }

    private var confirmationScroll: some View {
        VStack(spacing: 0) {
            pageHeader(title: "review", subtitle: "is this the item?", caption: nil, step: 2)

            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 16) {
                    photoStrip

                    if result?.isLowConfidence == true {
                        notice(icon: "questionmark.circle.fill", text: "We’re not fully sure — confirm or edit anything that’s off.")
                    }

                    sectionTitle("details")
                        .padding(.top, 6)

                    summaryCard

                    if let urls = result?.sourceUrls, !urls.isEmpty {
                        VStack(alignment: .leading, spacing: 8) {
                            sectionTitle("verified via")
                            ForEach(urls.prefix(3), id: \.absoluteString) { url in
                                Link(destination: url) {
                                    Text(url.host ?? url.absoluteString)
                                        .font(Theme.syne(13, weight: .semibold))
                                        .foregroundStyle(campusTheme.tint)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }

                    Text("Next opens the listing so you can add a description. Edit opens the same form with these details selected.")
                        .font(Theme.syne(12))
                        .foregroundStyle(campusTheme.textMuted)
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
            }

            VStack(spacing: 10) {
                Button {
                    Motion.haptic(.medium)
                    goToListing()
                } label: {
                    labelButton(title: "Next", filled: true)
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))

                HStack(spacing: 10) {
                    Button {
                        Motion.haptic(.light)
                        goToListing()
                    } label: {
                        Text("Edit")
                            .font(Theme.syne(14, weight: .semibold))
                            .foregroundStyle(campusTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(campusTheme.elevatedSurface)
                            .clipShape(Capsule())
                    }
                    .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))

                    Button {
                        result = nil
                        identifyError = nil
                    } label: {
                        Text("Change photos")
                            .font(Theme.syne(14, weight: .semibold))
                            .foregroundStyle(campusTheme.textPrimary)
                            .frame(maxWidth: .infinity)
                            .frame(height: 52)
                            .background(campusTheme.surface)
                            .clipShape(Capsule())
                            .overlay(Capsule().stroke(campusTheme.border, lineWidth: 1))
                    }
                    .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
            .padding(.bottom, PopupTabBar.clearance)
        }
    }

    private var photoStrip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    Image(uiImage: photo.image)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 104, height: 104)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
            }
        }
    }

    private var summaryCard: some View {
        VStack(spacing: 0) {
            summaryRow(field: .title, label: "Title", value: draftTitle)
            divider
            summaryRow(field: .category, label: "Category", value: categoryDisplay)
            divider
            summaryRow(field: .brand, label: "Brand", value: draftBrand)
            divider
            summaryRow(field: .size, label: "Size", value: SellListingLookups.sizeName(id: draftSizeID, chart: draftSizeChart) ?? "")
            divider
            summaryRow(field: .price, label: "Price", value: draftPriceSummary)
            divider
            summaryRow(field: .color, label: "Color", value: draftColor)
        }
        .background(cardBackground())
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
    }

    /// The scanner's category only counts while the type is still the one it read.
    private var draftCategory: String? {
        guard let result, (result.garmentType ?? "") == draftType else { return nil }
        return result.category
    }

    /// Size list for the item as currently described (shoe sizes for shoes, waist sizes for jeans, ...).
    private var draftSizeChart: ListingSizeChart {
        SellListingLookups.sizeChart(forType: draftType, category: draftCategory, department: draftDepartment)
    }

    private var draftPriceSummary: String {
        if let label = SellListingLookups.priceRangeLabel(min: draftPriceMin, max: draftPriceMax) {
            return label
        }
        return draftPrice.isEmpty ? "" : "$\(draftPrice)"
    }

    private var categoryDisplay: String {
        SellListingLookups.categoryDisplay(garmentType: draftType, department: draftDepartment.nilIfEmpty)
    }

    private var divider: some View {
        Rectangle()
            .fill(campusTheme.border)
            .frame(height: 1)
            .padding(.leading, 16)
    }

    private func summaryRow(field: SummaryField, label: String, value: String) -> some View {
        let empty = value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(label)
                    .font(Theme.syne(12, weight: .medium))
                    .foregroundStyle(campusTheme.textMuted)
                Text(empty ? "Not found" : value)
                    .font(Theme.syne(15, weight: .semibold))
                    .foregroundStyle(empty ? campusTheme.textMuted : campusTheme.textPrimary)
            }
            Spacer(minLength: 8)
            if empty {
                Button {
                    Motion.haptic(.light)
                    editingField = field
                } label: {
                    Text("Edit")
                        .font(Theme.syne(12, weight: .bold))
                        .foregroundStyle(campusTheme.tint)
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(campusTheme.elevatedSurface)
                        .clipShape(Capsule())
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.96))
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
    }

    private func summaryEditSheet(_ field: SummaryField) -> some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                switch field {
                case .title:
                    TextField("Title", text: $draftTitle)
                        .textFieldStyle(IdentifyFieldStyle())
                case .brand:
                    TextField("Brand", text: $draftBrand)
                        .textFieldStyle(IdentifyFieldStyle())
                case .color:
                    TextField("Color", text: $draftColor)
                        .textFieldStyle(IdentifyFieldStyle())
                case .category:
                    TextField("Type, e.g. hoodie", text: $draftType)
                        .textFieldStyle(IdentifyFieldStyle())
                    Picker("Department", selection: $draftDepartment) {
                        Text("Unisex").tag("unisex")
                        Text("Men").tag("mens")
                        Text("Women").tag("womens")
                    }
                    .pickerStyle(.segmented)
                case .price:
                    HStack(spacing: 8) {
                        Text("$")
                            .font(Theme.syne(18, weight: .semibold))
                            .foregroundStyle(campusTheme.textPrimary)
                        MoneyCentsField(text: $draftPrice, fontSize: 18, textColor: campusTheme.textPrimary)
                            .frame(height: 24)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .background(campusTheme.elevatedSurface)
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                case .condition:
                    Picker("Condition", selection: $draftConditionID) {
                        Text("Select").tag("")
                        ForEach(SellListingLookups.conditions, id: \.id) { item in
                            Text(item.name).tag(item.id)
                        }
                    }
                    .pickerStyle(.wheel)
                case .size:
                    Picker("Size", selection: $draftSizeID) {
                        Text("Select").tag("")
                        ForEach(SellListingLookups.sizeOptions(for: draftSizeChart)) { item in
                            Text(item.name).tag(item.id)
                        }
                    }
                    .pickerStyle(.wheel)
                }
                Spacer()
            }
            .padding(20)
            .background(campusTheme.wash.ignoresSafeArea())
            .navigationTitle(field.rawValue.capitalized)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { editingField = nil }
                        .font(Theme.syne(15, weight: .bold))
                }
            }
        }
        .presentationDetents([.medium])
    }

    private func notice(icon: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(campusTheme.tint)
            Text(text)
                .font(Theme.syne(13))
                .foregroundStyle(campusTheme.textMuted)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(campusTheme.primary.opacity(0.08))
        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var identifyingOverlay: some View {
        ZStack {
            Color.black.opacity(0.28).ignoresSafeArea()
            VStack(spacing: 14) {
                if let first = photos.first?.image {
                    Image(uiImage: first)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 92, height: 92)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                ProgressView()
                    .tint(campusTheme.primary)
                Text("Identifying your piece…")
                    .font(Theme.syne(16, weight: .bold))
                    .foregroundStyle(campusTheme.textPrimary)
                Text(photos.count > 1 ? "Checking \(photos.count) photos and the web" : "Checking the photo and the web")
                    .font(Theme.syne(13))
                    .foregroundStyle(campusTheme.textMuted)
            }
            .padding(28)
            .background(campusTheme.surface)
            .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    private func labelButton(title: String, filled: Bool) -> some View {
        Text(title)
            .font(Theme.syne(16, weight: .bold))
            .foregroundStyle(filled ? Color.white : campusTheme.primary)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(filled ? campusTheme.primary : campusTheme.primary.opacity(0.12))
            .clipShape(Capsule())
    }

    private func appendPhotos(_ images: [UIImage]) {
        let slots = remainingSlots
        guard slots > 0 else { return }
        for image in images.prefix(slots) {
            photos.append(ScanPhoto(id: UUID().uuidString, image: image))
        }
        result = nil
        identifyError = nil
    }

    private func presentInitialCameraIfNeeded() {
        guard !didAttemptInitialCamera, photos.isEmpty else { return }
        didAttemptInitialCamera = true
        openCamera()
    }

    private func openCamera() {
        guard remainingSlots > 0 else { return }
        guard cameraAvailable else {
            cameraUnavailable = true
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            showCamera = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { showCamera = true }
                    else { cameraUnavailable = true }
                }
            }
        default:
            cameraUnavailable = true
        }
    }

    private func loadLibraryImages(_ items: [PhotosPickerItem]) async {
        var images: [UIImage] = []
        for item in items.prefix(remainingSlots) {
            if let data = try? await item.loadTransferable(type: Data.self),
               let image = UIImage(data: data) {
                images.append(image)
            }
        }
        await MainActor.run {
            appendPhotos(images)
            libraryItems = []
        }
    }

    private func identifyPhotos() async {
        guard !photos.isEmpty else { return }
        isIdentifying = true
        identifyError = nil
        defer { isIdentifying = false }
        do {
            let identified = try await ClothingIdentifyService.identify(images: photos.map(\.image))
            applyIdentified(identified)
        } catch let error as ClothingIdentifyError {
            identifyError = error
            result = nil
        } catch {
            identifyError = .failed(error.localizedDescription)
            result = nil
        }
    }

    private func applyIdentified(_ identified: ClothingIdentifyResult) {
        result = identified
        draftTitle = identified.suggestedTitle
        draftBrand = identified.brand ?? ""
        draftColor = identified.color ?? ""
        draftType = identified.garmentType ?? ""
        draftDepartment = identified.department ?? "unisex"
        // Condition is the seller's call (wear doesn't show in photos), so the scan never fills it.
        draftConditionID = ""
        draftSizeID = SellListingLookups.sizeID(
            from: identified.size,
            chart: SellListingLookups.sizeChart(
                forType: identified.garmentType ?? "",
                category: identified.category,
                department: identified.department
            )
        )
        draftPrice = MoneyAmount.formatted(identified.suggestedPrice ?? 0)
        draftPriceMin = identified.suggestedPriceMin
        draftPriceMax = identified.suggestedPriceMax
        if draftPriceMin != nil, draftPriceMax != nil {
            draftPrice = ""
        }
    }

    private func goToListing() {
        guard !photos.isEmpty else { return }
        onConfirmed(
            ListingAIPrefill(
                images: photos.map(\.image),
                title: draftTitle,
                brand: draftBrand,
                color: draftColor,
                garmentType: draftType,
                department: draftDepartment.nilIfEmpty,
                category: draftCategory,
                conditionID: draftConditionID,
                sizeID: draftSizeID,
                rawSize: SellListingLookups.sizeName(id: draftSizeID, chart: draftSizeChart) ?? (result?.size ?? ""),
                price: draftPrice,
                priceMin: draftPriceMin,
                priceMax: draftPriceMax,
                sourceUrls: result?.sourceUrls ?? [],
                confidence: result?.confidence ?? .low
            )
        )
    }
}

private struct IdentifyFieldStyle: TextFieldStyle {
    func _body(configuration: TextField<Self._Label>) -> some View {
        configuration
            .padding(.horizontal, 18)
            .frame(height: 54)
            .background(Color.gray.opacity(0.12))
            .clipShape(Capsule())
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// "Step 2 of 3" with a three-part bar, shared by the scan, review and post screens.
struct SellStepProgress: View {
    let step: Int
    var detail: String? = nil
    @Environment(\.campusTheme) private var campusTheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                ForEach(1...3, id: \.self) { index in
                    Capsule()
                        .fill(index <= step ? campusTheme.primary : campusTheme.border)
                        .frame(height: 4)
                }
            }
            Text(detail.map { "Step \(step) of 3 · \($0)" } ?? "Step \(step) of 3")
                .font(Theme.syne(12, weight: .bold))
                .foregroundStyle(campusTheme.textMuted)
        }
        .accessibilityElement(children: .combine)
    }
}
