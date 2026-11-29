import Foundation
import UIKit

struct ClothingIdentifyResult: Equatable {
    var brand: String?
    var color: String?
    var garmentType: String?
    var title: String?
    var size: String?
    var condition: String?
    var suggestedPrice: Double?
    var suggestedPriceMin: Double?
    var suggestedPriceMax: Double?
    var confidence: Confidence
    var matchedProductName: String?
    var sourceUrls: [URL]
    var department: String?
    var warningCode: String?
    /// Catalog group the scanner picked (tops, bottoms, footwear, ...). Nil from older API builds.
    var category: String? = nil

    enum Confidence: String, Codable, Equatable {
        case low, medium, high
    }

    var suggestedTitle: String {
        if let name = title?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return String(name.prefix(80))
        }
        if let name = matchedProductName?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
            return String(name.prefix(80))
        }
        let parts = [color, brand, garmentType]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let built = parts.joined(separator: " ")
        return String((built.isEmpty ? "Campus listing" : built).prefix(80))
    }

    var isLowConfidence: Bool { confidence == .low }
    var isUnbranded: Bool { warningCode == "NO_BRAND" || brand == nil }
}

struct ListingAIPrefill {
    let images: [UIImage]
    var title: String
    var brand: String
    var color: String
    var garmentType: String
    var department: String?
    /// Catalog group from the scan (e.g. "footwear"), so the sell screen opens the right size chart.
    var category: String? = nil
    var conditionID: String
    var sizeID: String
    /// The size exactly as the scan read it (e.g. "9.5", "32"), matched again once the category is known.
    var rawSize: String = ""
    var price: String
    var priceMin: Double?
    var priceMax: Double?
    var sourceUrls: [URL]
    var confidence: ClothingIdentifyResult.Confidence
}

enum ClothingIdentifyError: LocalizedError, Equatable {
    case noGarment(String)
    case ambiguous(String)
    case invalidImage(String)
    case rateLimited(String)
    case unavailable(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .noGarment(let message),
             .ambiguous(let message),
             .invalidImage(let message),
             .rateLimited(let message),
             .unavailable(let message),
             .failed(let message):
            return message
        }
    }

    var retryHint: String {
        switch self {
        case .noGarment: return "Retake with the item filling the frame."
        case .ambiguous: return "Try another angle, or enter the details yourself."
        case .rateLimited: return "Wait a minute, then scan again."
        case .unavailable: return "Check that the API is running, then try again."
        default: return "Take another photo or enter details manually."
        }
    }
}

enum ClothingIdentifyService {
    private struct SuccessDTO: Decodable {
        let brand: String?
        let color: String?
        let garmentType: String?
        let title: String?
        let size: String?
        let condition: String?
        let suggestedPrice: Double?
        let suggestedPriceMin: Double?
        let suggestedPriceMax: Double?
        let confidence: String
        let matchedProductName: String?
        let sourceUrls: [String]?
        let department: String?
        let warningCode: String?
        let category: String?
    }

    private struct ErrorDTO: Decodable {
        let code: String?
        let message: String?
    }

    private struct Body: Encodable {
        struct ImagePayload: Encodable {
            let imageBase64: String
            let mediaType: String
        }
        let images: [ImagePayload]
    }

    static func identify(images: [UIImage]) async throws -> ClothingIdentifyResult {
        let payloads: [Body.ImagePayload] = images.prefix(5).compactMap { image in
            guard let jpeg = image.jpegForIdentify(maxDimension: 1100, maxBytes: 450_000) else { return nil }
            return .init(imageBase64: jpeg.base64EncodedString(), mediaType: "image/jpeg")
        }
        guard !payloads.isEmpty else {
            throw ClothingIdentifyError.invalidImage("Couldn’t read those photos. Try another one.")
        }

        let body = try JSONEncoder().encode(Body(images: payloads))
        var request = URLRequest(url: try endpoint())
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 120
        if let token = await APIClient.shared.resolveAuthToken() {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if let deviceId = UIDevice.current.identifierForVendor?.uuidString {
            request.setValue(deviceId, forHTTPHeaderField: "X-Device-Id")
        }

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ClothingIdentifyError.unavailable("Couldn’t reach the scanner. Check your connection.")
        }

        guard let http = response as? HTTPURLResponse else {
            throw ClothingIdentifyError.failed("Invalid response from server.")
        }

        if !(200...299).contains(http.statusCode) {
            throw mapError(status: http.statusCode, data: data)
        }

        let dto = try JSONDecoder().decode(SuccessDTO.self, from: data)
        let urls = (dto.sourceUrls ?? []).compactMap { URL(string: $0) }
        let confidence = ClothingIdentifyResult.Confidence(rawValue: dto.confidence.lowercased()) ?? .low
        return ClothingIdentifyResult(
            brand: dto.brand?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            color: dto.color?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            garmentType: dto.garmentType?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            title: dto.title?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            size: dto.size?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            condition: dto.condition?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            suggestedPrice: dto.suggestedPrice,
            suggestedPriceMin: dto.suggestedPriceMin,
            suggestedPriceMax: dto.suggestedPriceMax,
            confidence: confidence,
            matchedProductName: dto.matchedProductName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            sourceUrls: urls,
            department: dto.department?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            warningCode: dto.warningCode,
            category: dto.category?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().nilIfEmpty
        )
    }

    private static func endpoint() throws -> URL {
        var base = PaymentsConfig.apiBaseURL
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base + "/identify-clothing") else {
            throw ClothingIdentifyError.failed("Invalid server URL.")
        }
        return url
    }

    private static func mapError(status: Int, data: Data) -> ClothingIdentifyError {
        let dto = try? JSONDecoder().decode(ErrorDTO.self, from: data)
        let message = dto?.message?.trimmingCharacters(in: .whitespacesAndNewlines)
        let code = (dto?.code ?? "").uppercased()
        switch (status, code) {
        case (422, "NO_GARMENT"):
            return .noGarment(message ?? "We couldn’t find a clothing item in that photo.")
        case (422, "AMBIGUOUS"):
            return .ambiguous(message ?? "We’re not sure what this is.")
        case (400, _), (_, "INVALID_IMAGE"):
            return .invalidImage(message ?? "That photo couldn’t be scanned.")
        case (429, _), (_, "RATE_LIMITED"):
            return .rateLimited(message ?? "Too many scans. Try again shortly.")
        case (503, _), (_, "API_UNAVAILABLE"):
            return .unavailable(message ?? "The scanner is unavailable right now.")
        default:
            return .failed(message ?? "Scan failed. Try another photo.")
        }
    }
}

enum SellListingLookups {
    static let conditions: [(id: String, name: String)] = [
        ("new", "Brand New"),
        ("like-new", "Like New"),
        ("good", "Good"),
        ("fair", "Fair"),
    ]

    static let sizes: [(id: String, name: String)] = [
        ("xxs", "XXS"),
        ("xs", "XS"),
        ("s", "S"),
        ("m", "M"),
        ("l", "L"),
        ("xl", "XL"),
        ("xxl", "XXL"),
        ("xxxl", "XXXL"),
        ("one-size", "One Size"),
        ("other", "Other"),
    ]

    static func conditionName(id: String) -> String? {
        conditions.first { $0.id == id }?.name
    }

    static func sizeName(id: String) -> String? {
        sizes.first { $0.id == id }?.name
    }

    static func conditionID(from raw: String?) -> String {
        let v = (raw ?? "").lowercased().replacingOccurrences(of: " ", with: "-")
        if conditions.contains(where: { $0.id == v }) { return v }
        if v.contains("brand-new") || v == "new" { return "new" }
        if v.contains("like") { return "like-new" }
        if v.contains("fair") || v.contains("poor") { return "fair" }
        if v.contains("good") { return "good" }
        return ""
    }

    static func sizeID(from raw: String?) -> String {
        let v = (raw ?? "").lowercased().replacingOccurrences(of: " ", with: "")
        if v.isEmpty { return "" }
        if let match = sizes.first(where: { $0.id == v || $0.name.lowercased().replacingOccurrences(of: " ", with: "") == v }) {
            return match.id
        }
        switch v {
        case "small": return "s"
        case "medium": return "m"
        case "large": return "l"
        case "os", "onesize": return "one-size"
        default: return ""
        }
    }

    static func departmentLabel(_ department: String?) -> String? {
        switch (department ?? "").lowercased() {
        case "mens", "men": return "Men"
        case "womens", "women": return "Women"
        case "unisex": return "Unisex"
        default: return nil
        }
    }

    static func categoryDisplay(garmentType: String, department: String?) -> String {
        let type = garmentType.trimmingCharacters(in: .whitespacesAndNewlines)
        if type.isEmpty { return "" }
        if let dept = departmentLabel(department) {
            return "\(dept) · \(type.capitalized)"
        }
        return type.capitalized
    }

    static func priceString(_ value: Double?) -> String {
        guard let value, value > 0 else { return "" }
        if value.rounded() == value { return String(Int(value)) }
        return String(format: "%.2f", value)
    }

    static func priceRangeLabel(min: Double?, max: Double?) -> String? {
        guard let min, let max, min > 0, max >= min else { return nil }
        let low = priceString(min) ?? ""
        let high = priceString(max) ?? ""
        guard !low.isEmpty, !high.isEmpty else { return nil }
        if low == high { return "$\(low)" }
        return "$\(low)–$\(high)"
    }
}

// MARK: - Size charts (the size list follows the item's category)

struct ListingSizeOption: Identifiable, Hashable {
    let id: String
    let name: String
    let desc: String
}

enum ListingSizeChart: Equatable {
    /// XXS–XXXL for tops, coats, sleepwear, swimwear and the like.
    case clothing
    /// Letter sizes first, then waist sizes (shorts, skirts, leggings, joggers).
    case bottoms
    /// Waist sizes first, then letters (jeans, trousers, chinos, cargo pants).
    case waist
    /// Letters, then US dress numbers.
    case dresses
    case shoesMen
    case shoesWomen
    /// Bags, jewelry, watches, sunglasses, scarves.
    case oneSize
    /// Hats, belts, socks: one size or S–XL.
    case fitted

    /// Short note shown above the options.
    var caption: String {
        switch self {
        case .clothing: return "Clothing sizes"
        case .bottoms, .waist: return "Letter or waist size (inches)"
        case .dresses: return "Letter or US dress size"
        case .shoesMen: return "US men's shoe sizes"
        case .shoesWomen: return "US women's shoe sizes"
        case .oneSize: return "Most accessories are one size"
        case .fitted: return "One size or a fitted size"
        }
    }

    /// Number-heavy charts read best as a grid of chips.
    var usesGrid: Bool {
        switch self {
        case .bottoms, .waist, .dresses, .shoesMen, .shoesWomen: return true
        case .clothing, .oneSize, .fitted: return false
        }
    }
}

extension SellListingLookups {
    private static let letterSizes: [ListingSizeOption] = [
        .init(id: "xxs", name: "XXS", desc: "Extra extra small"),
        .init(id: "xs", name: "XS", desc: "Extra small"),
        .init(id: "s", name: "S", desc: "Small"),
        .init(id: "m", name: "M", desc: "Medium"),
        .init(id: "l", name: "L", desc: "Large"),
        .init(id: "xl", name: "XL", desc: "Extra large"),
        .init(id: "xxl", name: "XXL", desc: "2X large"),
        .init(id: "xxxl", name: "XXXL", desc: "3X large"),
    ]

    private static let oneSizeOption = ListingSizeOption(id: "one-size", name: "One Size", desc: "Fits most / adjustable")

    private static func otherOption(_ desc: String) -> ListingSizeOption {
        ListingSizeOption(id: "other", name: "Other", desc: desc)
    }

    private static func numberLabel(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }

    private static func shoeSizes(from low: Double, to high: Double, halvesUpTo halfLimit: Double, prefix: String, desc: String) -> [ListingSizeOption] {
        var out: [ListingSizeOption] = []
        var v = low
        while v <= high {
            let label = numberLabel(v)
            out.append(.init(id: "\(prefix)-\(label)", name: label, desc: desc))
            v += v < halfLimit ? 0.5 : 1
        }
        return out
    }

    private static let waistSizes: [ListingSizeOption] =
        (24...36).map { ListingSizeOption(id: "w\($0)", name: "\($0)", desc: "Waist \($0) in") }
        + [38, 40, 42].map { ListingSizeOption(id: "w\($0)", name: "\($0)", desc: "Waist \($0) in") }

    private static let dressNumbers: [ListingSizeOption] =
        ["00", "0", "2", "4", "6", "8", "10", "12", "14", "16"].map {
            ListingSizeOption(id: "d\($0)", name: $0, desc: "US dress size \($0)")
        }

    /// The options to offer for a size chart, always ending in Other.
    static func sizeOptions(for chart: ListingSizeChart) -> [ListingSizeOption] {
        switch chart {
        case .clothing:
            return letterSizes + [oneSizeOption, otherOption("Numeric or custom size — note in description")]
        case .bottoms:
            return Array(letterSizes.prefix(7)) + waistSizes + [otherOption("Custom size — note in description")]
        case .waist:
            return waistSizes + Array(letterSizes.prefix(7)) + [otherOption("Custom size — note in description")]
        case .dresses:
            return Array(letterSizes.prefix(7)) + dressNumbers + [otherOption("Custom size — note in description")]
        case .shoesMen:
            return shoeSizes(from: 4, to: 15, halvesUpTo: 13, prefix: "m", desc: "US men's")
                + [otherOption("EU, UK or kids' size — note in description")]
        case .shoesWomen:
            return shoeSizes(from: 4, to: 13, halvesUpTo: 12, prefix: "w", desc: "US women's")
                + [otherOption("EU, UK or kids' size — note in description")]
        case .oneSize:
            return [oneSizeOption, otherOption("Has a size — note in description")]
        case .fitted:
            return [oneSizeOption] + Array(letterSizes[1...5]) + [otherOption("Custom size — note in description")]
        }
    }

    /// Which size chart a catalog pick uses.
    static func sizeChart(groupID: String, pieceID: String, genderID: String) -> ListingSizeChart {
        switch groupID {
        case "footwear":
            return genderID == "womens" ? .shoesWomen : .shoesMen
        case "bottoms":
            return ["jeans", "trousers", "chinos", "cargo-pants"].contains(pieceID) ? .waist : .bottoms
        case "suits":
            return pieceID == "suit-trousers" ? .waist : .clothing
        case "dresses":
            return .dresses
        case "accessories":
            return ["hats", "belts"].contains(pieceID) ? .fitted : .oneSize
        case "underwear":
            return pieceID == "socks" ? .fitted : .clothing
        default:
            return .clothing
        }
    }

    /// Best-guess catalog group from the scanner's category, or from the garment words when the API didn't send one.
    static func groupHint(type: String, category: String?) -> String? {
        let known = ["tops", "bottoms", "dresses", "outerwear", "jumpsuits", "suits", "footwear",
                     "accessories", "sleepwear", "underwear", "swimwear", "costume"]
        if let category = category?.lowercased(), known.contains(category) { return category }
        let t = type.lowercased()
        func has(_ words: [String]) -> Bool { words.contains { t.contains($0) } }
        if has(["swim", "bikini", "trunks"]) { return "swimwear" }
        if has(["jean", "pant", "trouser", "shorts", "skirt", "legging", "jogger", "chino", "bootcut"]) {
            return "bottoms"
        }
        if has(["shoe", "sneaker", "trainer", "boot", "heel", "sandal", "slide", "loafer", "cleat",
                "slipper", "clog", "mule", "flats", "pumps", "espadrille"]) {
            return "footwear"
        }
        if t.contains("dress") && !t.contains("dress shirt") { return "dresses" }
        if has(["jacket", "coat", "parka", "blazer", "windbreaker", "puffer", "anorak"]) { return "outerwear" }
        if has(["bag", "backpack", "purse", "tote", "hat", "cap", "beanie", "belt", "necklace", "bracelet",
                "earring", "ring", "jewel", "watch", "sunglass", "scarf", "wallet"]) {
            return "accessories"
        }
        if has(["jumpsuit", "romper", "overall", "playsuit"]) { return "jumpsuits" }
        if has(["shirt", "tee", "hoodie", "sweater", "sweatshirt", "polo", "tank", "blouse", "cardigan", "jersey", "top"]) {
            return "tops"
        }
        return nil
    }

    /// Size chart for a scan result before a catalog piece is chosen.
    static func sizeChart(forType type: String, category: String?, department: String?) -> ListingSizeChart {
        let group = groupHint(type: type, category: category) ?? ""
        let t = type.lowercased()
        let piece: String = {
            if group == "bottoms", ["jean", "trouser", "chino", "cargo"].contains(where: { t.contains($0) }) { return "jeans" }
            if group == "accessories", ["hat", "cap", "beanie", "belt"].contains(where: { t.contains($0) }) { return "hats" }
            return ""
        }()
        return sizeChart(groupID: group, pieceID: piece, genderID: (department ?? "").lowercased())
    }

    static func sizeName(id: String, chart: ListingSizeChart) -> String? {
        sizeOptions(for: chart).first { $0.id == id }?.name
    }

    /// Matches a size read off a tag ("9.5", "W32", "M", "one size") to an option in the chart, or "" if none fits.
    static func sizeID(from raw: String?, chart: ListingSizeChart) -> String {
        let options = sizeOptions(for: chart)
        var v = (raw ?? "").lowercased()
            .replacingOccurrences(of: "½", with: ".5")
            .replacingOccurrences(of: " 1/2", with: ".5")
            .replacingOccurrences(of: " ", with: "")
        if v.isEmpty { return "" }

        // Letter sizes and "one size" read the same on every chart.
        let letter = sizeID(from: v)
        if !letter.isEmpty, options.contains(where: { $0.id == letter }) { return letter }

        // Drop US/men's/women's/waist prefixes, keep the number ("w32x30" -> "32", "us9.5" -> "9.5").
        for prefix in ["us", "men's", "mens", "women's", "womens", "m", "w", "size"] where v.hasPrefix(prefix) {
            v.removeFirst(prefix.count)
        }
        if v.hasPrefix("eu") || v.hasPrefix("uk") { return "" }
        let number = String(v.prefix { $0.isNumber || $0 == "." })
        guard !number.isEmpty else { return "" }
        if let value = Double(number) {
            let label = numberLabel(value)
            if let hit = options.first(where: { $0.name == label && $0.id != "other" }) { return hit.id }
        }
        if let hit = options.first(where: { $0.name == number }) { return hit.id }
        return ""
    }
}

private extension String {
    var nilIfEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

extension UIImage {
    func jpegForIdentify(maxDimension: CGFloat = 1280, maxBytes: Int = 900_000) -> Data? {
        let scaled = resizedForIdentify(maxDimension: maxDimension)
        var quality: CGFloat = 0.78
        var data = scaled.jpegData(compressionQuality: quality)
        while let current = data, current.count > maxBytes, quality > 0.4 {
            quality -= 0.1
            data = scaled.jpegData(compressionQuality: quality)
        }
        return data
    }

    fileprivate func resizedForIdentify(maxDimension: CGFloat) -> UIImage {
        let longest = max(size.width, size.height)
        guard longest > maxDimension, longest > 0 else { return self }
        let scale = maxDimension / longest
        let newSize = CGSize(width: size.width * scale, height: size.height * scale)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        return UIGraphicsImageRenderer(size: newSize, format: format).image { _ in
            draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
}
