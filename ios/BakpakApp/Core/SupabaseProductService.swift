import Foundation
import Supabase

/// Marketplace listings from `public.products` + `images` + `profiles` (see `supabase/schema.sql`).
enum SupabaseProductService {
    private static let profileSelect =
        "id, username, email, avatar_url, first_name, last_name, bio, shop_name, date_of_birth, country, is_verified"

    private static let productSelect =
        "id, title, description, price, original_price, condition, size, brand, category, tags, is_sold, created_at, school, meetup_location, " +
        "images (id, url, is_primary), " +
        "profiles (\(profileSelect))"

    private static let knownLock = NSLock()
    private static var known: [String: Product] = [:]

    /// Keeps fetched listings so a tapped one can open before its refresh comes back.
    private static func remember(_ products: [Product]) -> [Product] {
        knownLock.lock()
        defer { knownLock.unlock() }
        for product in products { known[product.id.lowercased()] = product }
        return products
    }

    static func knownProduct(id: String) -> Product? {
        knownLock.lock()
        defer { knownLock.unlock() }
        return known[id.lowercased()]
    }

    static func fetchDiscover(client: SupabaseClient, school: String?) async throws -> [Product] {
        var q = client
            .from("products")
            .select(productSelect)
            .eq("is_sold", value: false)
        if let school, !school.isEmpty {
            q = q.eq("school", value: school)
        }
        let rows: [SupabaseProductRow] = try await q
            .order("created_at", ascending: false)
            .limit(100)
            .execute()
            .value
        return remember(rows.map(\.asProduct))
    }

    static func search(client: SupabaseClient, query: String, category: String?, school: String?) async throws -> [Product] {
        try await searchRanked(client: client, query: query, category: category, school: school).products
    }

    /// Recent listings reused across keystrokes while someone types, so live search
    /// doesn't refetch the same 100 listings for its typo fallback on every letter.
    private static let recentCacheLock = NSLock()
    private static var recentCache: [String: (at: Date, products: [Product])] = [:]

    private static func cachedRecent(client: SupabaseClient, school: String?) async throws -> [Product] {
        let key = school ?? ""
        recentCacheLock.lock()
        let hit = recentCache[key]
        recentCacheLock.unlock()
        if let hit, Date().timeIntervalSince(hit.at) < 45 { return hit.products }
        let fresh = try await fetchDiscover(client: client, school: school)
        recentCacheLock.lock()
        recentCache[key] = (Date(), fresh)
        recentCacheLock.unlock()
        return fresh
    }

    /// Like counts for a set of listings (likes are readable by any signed-in user).
    static func likeCounts(client: SupabaseClient, productIds: [String]) async throws -> [String: Int] {
        guard !productIds.isEmpty else { return [:] }
        struct Row: Decodable { let product_id: String }
        let rows: [Row] = try await client
            .from("likes")
            .select("product_id")
            .in("product_id", values: productIds)
            .limit(2000)
            .execute()
            .value
        var counts: [String: Int] = [:]
        for row in rows { counts[row.product_id.lowercased(), default: 0] += 1 }
        return counts
    }

    /// Number of unsold listings in one category at a school.
    static func countListings(client: SupabaseClient, category: String, school: String?) async throws -> Int {
        var q = client
            .from("products")
            .select("id", head: true, count: .exact)
            .eq("is_sold", value: false)
            .eq("category", value: category)
        if let school, !school.isEmpty {
            q = q.eq("school", value: school)
        }
        return try await q.execute().count ?? 0
    }

    /// Same as `search`, but also says whether the results match every word or are only
    /// the closest listings, so the screen doesn't have to rank them a second time.
    static func searchRanked(client: SupabaseClient, query: String, category: String?, school: String?) async throws -> SearchEngine.Ranked {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cat = category?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hasCat = !cat.isEmpty
        let hasQ = !trimmed.isEmpty

        if !hasCat && !hasQ {
            return SearchEngine.Ranked(products: try await fetchDiscover(client: client, school: school), exact: true)
        }

        var q = client
            .from("products")
            .select(productSelect)
            .eq("is_sold", value: false)
        if let school, !school.isEmpty {
            q = q.eq("school", value: school)
        }
        if hasCat {
            q = q.eq("category", value: cat)
        }
        guard hasQ else {
            let rows: [SupabaseProductRow] = try await q
                .order("created_at", ascending: false)
                .limit(100)
                .execute()
                .value
            return SearchEngine.Ranked(products: remember(rows.map(\.asProduct)), exact: true)
        }

        // Candidates: any listing that mentions any word (or synonym) of the query, plus the
        // seller's username, plus recent listings so typos still find something. SearchEngine
        // then ranks them: every-word matches first, closest matches after.
        let words = SearchEngine.candidateWords(for: trimmed)
            .map { $0.replacingOccurrences(of: ",", with: " ").replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "") }
        var clauses = words.flatMap { w in
            ["title.ilike.%\(w)%", "brand.ilike.%\(w)%", "description.ilike.%\(w)%", "category.ilike.%\(w)%"]
        }
        let sellerIds = (try? await sellerIds(client: client, matching: trimmed)) ?? []
        if !sellerIds.isEmpty {
            clauses.append("user_id.in.(\(sellerIds.joined(separator: ",")))")
        }
        async let matchedRows: [SupabaseProductRow] = clauses.isEmpty ? [] : q
            .or(clauses.joined(separator: ","))
            .order("created_at", ascending: false)
            .limit(200)
            .execute()
            .value
        async let recent = cachedRecent(client: client, school: school)
        let matched = (try? await matchedRows)?.map(\.asProduct) ?? []
        var pool = matched
        var seen = Set(matched.map(\.id))
        for p in (try? await recent) ?? [] where seen.insert(p.id).inserted {
            if !hasCat || p.category == cat { pool.append(p) }
        }
        return SearchEngine.rank(pool, query: trimmed)
    }

    static func fetchProduct(client: SupabaseClient, id: String) async throws -> Product {
        let rows: [SupabaseProductRow] = try await client
            .from("products")
            .select(productSelect)
            .eq("id", value: id)
            .limit(1)
            .execute()
            .value
        guard let row = rows.first else {
            throw SupabaseDataError.notFound
        }
        return remember([row.asProduct])[0]
    }

    static func fetchProductsByIds(client: SupabaseClient, ids: [String]) async throws -> [Product] {
        let unique = Array(Set(ids.map { $0.lowercased() })).filter { !$0.isEmpty }
        guard !unique.isEmpty else { return [] }
        let rows: [SupabaseProductRow] = try await client
            .from("products")
            .select(productSelect)
            .in("id", values: unique)
            .execute()
            .value
        return remember(rows.map(\.asProduct))
    }

    /// A seller's listings on one campus. Legacy rows with no school count for the
    /// seller's own campus, but never for DEV.
    static func fetchBySeller(client: SupabaseClient, userId: String, school: String? = nil) async throws -> [Product] {
        var q = client
            .from("products")
            .select(productSelect)
            .eq("user_id", value: userId)
        if let school, !school.isEmpty {
            q = school == "dev"
                ? q.eq("school", value: school)
                : q.or("school.eq.\(school),school.is.null")
        }
        let rows: [SupabaseProductRow] = try await q
            .order("created_at", ascending: false)
            .execute()
            .value
        return remember(rows.map(\.asProduct))
    }

    private static func sellerIds(client: SupabaseClient, matching query: String) async throws -> [String] {
        struct Row: Decodable { let id: String }
        let handle = query.replacingOccurrences(of: "@", with: "")
        guard handle.count >= 3 else { return [] }
        let rows: [Row] = try await client
            .from("profiles")
            .select("id")
            .ilike("username", pattern: "%\(handle)%")
            .limit(20)
            .execute()
            .value
        return rows.map(\.id)
    }

    static func fetchPublicProfile(client: SupabaseClient, userId: String) async throws -> User {
        let rows: [SupabaseProfileRow] = try await client
            .from("profiles")
            .select(profileSelect)
            .eq("id", value: userId)
            .limit(1)
            .execute()
            .value
        guard let row = rows.first else { throw SupabaseDataError.notFound }
        return row.asUser
    }

    static func fetchPublicProfileByUsername(client: SupabaseClient, username: String) async throws -> User {
        let handle = username.trimmingCharacters(in: .whitespacesAndNewlines)
        let rows: [SupabaseProfileRow] = try await client
            .from("profiles")
            .select(profileSelect)
            .ilike("username", value: handle)
            .limit(1)
            .execute()
            .value
        guard let row = rows.first else { throw SupabaseDataError.notFound }
        return row.asUser
    }
}

enum SupabaseDataError: LocalizedError, Equatable {
    case notFound
    case notAuthenticated

    var errorDescription: String? {
        switch self {
        case .notFound: return "Not found."
        case .notAuthenticated: return "Sign in to continue."
        }
    }
}

// MARK: - Row DTOs (snake_case from PostgREST)

struct SupabaseImageRow: Decodable {
    let id: String
    let url: String
    let isPrimary: Bool?

    enum CodingKeys: String, CodingKey {
        case id, url
        case isPrimary = "is_primary"
    }
}

struct SupabaseProfileRow: Decodable {
    let id: String
    let username: String
    let email: String?
    let firstName: String?
    let lastName: String?
    let avatarUrl: String?
    let bio: String?
    let shopName: String?
    let dateOfBirth: String?
    let country: String?
    let isVerified: Bool?

    enum CodingKeys: String, CodingKey {
        case id, username, email, bio, country
        case firstName = "first_name"
        case lastName = "last_name"
        case avatarUrl = "avatar_url"
        case shopName = "shop_name"
        case dateOfBirth = "date_of_birth"
        case isVerified = "is_verified"
    }

    var asUser: User {
        User(
            id: id,
            email: email,
            username: username,
            firstName: firstName,
            lastName: lastName,
            avatar: avatarUrl,
            bio: bio,
            shopName: shopName,
            dateOfBirth: dateOfBirth,
            country: country,
            isVerified: isVerified
        )
    }
}

struct SupabaseProductRow: Decodable {
    let id: String
    let title: String
    let description: String
    let price: Double
    let originalPrice: Double?
    let condition: String
    let size: String?
    let brand: String?
    let category: String
    let isSold: Bool
    let createdAt: String?
    let school: String?
    let meetupLocation: String?
    let images: [SupabaseImageRow]?
    let profiles: SupabaseProfileRow?

    let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case id, title, description, price, condition, size, brand, category, tags, school
        case originalPrice = "original_price"
        case isSold = "is_sold"
        case createdAt = "created_at"
        case meetupLocation = "meetup_location"
        case images
        case profiles
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        title = try c.decode(String.self, forKey: .title)
        description = try c.decode(String.self, forKey: .description)
        price = try c.decode(Double.self, forKey: .price)
        originalPrice = try? c.decodeIfPresent(Double.self, forKey: .originalPrice)
        condition = try c.decode(String.self, forKey: .condition)
        size = try c.decodeIfPresent(String.self, forKey: .size)
        brand = try c.decodeIfPresent(String.self, forKey: .brand)
        category = try c.decode(String.self, forKey: .category)
        isSold = try c.decode(Bool.self, forKey: .isSold)
        createdAt = try c.decodeIfPresent(String.self, forKey: .createdAt)
        school = try c.decodeIfPresent(String.self, forKey: .school)
        meetupLocation = try c.decodeIfPresent(String.self, forKey: .meetupLocation)
        images = try c.decodeIfPresent([SupabaseImageRow].self, forKey: .images)
        profiles = try c.decodeIfPresent(SupabaseProfileRow.self, forKey: .profiles)
        tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? nil
    }

    var asProduct: Product {
        Product(
            id: id,
            title: title,
            description: description,
            price: price,
            condition: condition,
            size: size,
            brand: brand,
            category: category,
            tags: tags,
            isSold: isSold,
            createdAt: createdAt,
            school: school,
            meetupLocation: meetupLocation,
            images: images?.map { ProductImage(id: $0.id, url: $0.url, isPrimary: $0.isPrimary) },
            user: profiles.map { $0.asUser },
            count: nil,
            originalPrice: originalPrice
        )
    }
}
