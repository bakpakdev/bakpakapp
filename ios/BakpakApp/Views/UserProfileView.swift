import SwiftUI

/// Closet / Sold / Reviews, same as your own profile. Sold drops out when the seller hides it.
private enum PublicProfileTab: String, CaseIterable {
    case closet, sold, reviews

    var title: String {
        switch self {
        case .closet: return "Closet"
        case .sold: return "Sold"
        case .reviews: return "Reviews"
        }
    }
}

/// Someone else's profile, in the same "closet first" glass layout as `ProfileView`:
/// centered photo with a glass ring, counts, Follow / Message pills, then the closet.
struct UserProfileView: View {
    let userId: String

    @EnvironmentObject private var appState: AppState
    @EnvironmentObject private var authVM: AuthViewModel
    @EnvironmentObject private var blockStore: BlockStore
    @Environment(\.campusTheme) private var campusTheme
    @Environment(\.dismiss) private var dismiss

    @State private var user: User?
    @State private var products: [Product] = []
    @State private var isLoading = true
    @State private var errorMessage: String?

    @State private var activeTab: PublicProfileTab = .closet
    @State private var followCounts = FollowCounts()
    @State private var isFollowing = false
    @State private var followBusy = false
    @State private var reviews: [SellerReview] = []
    @State private var reviewsLoading = false
    @State private var purchases: [ReviewablePurchase] = []
    @State private var showLeaveReview = false
    @State private var isBlocked = false
    @State private var showBlockConfirm = false
    @State private var isUnavailable = false
    /// The seller's Settings → Privacy choices. Your own profile always shows everything.
    @State private var privacy = ProfilePrivacy()
    @State private var contentWidth: CGFloat = UIScreen.main.bounds.width

    private let service = ProductService()
    private let feedColumns = 3

    private var isOwnProfile: Bool {
        guard let mine = authVM.user?.id.lowercased() else { return false }
        return mine == userId.lowercased()
    }

    private var displayName: String {
        if let s = user?.shopName?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        if let u = user?.username, !u.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return u }
        if let f = user?.firstName?.trimmingCharacters(in: .whitespacesAndNewlines), !f.isEmpty { return f }
        return "Seller"
    }

    private var usernameHandle: String? {
        guard let u = user?.username.trimmingCharacters(in: .whitespacesAndNewlines), !u.isEmpty else { return nil }
        return "@\(u)"
    }

    private var universityLabel: String {
        if let c = user?.country?.trimmingCharacters(in: .whitespacesAndNewlines), !c.isEmpty {
            return CampusTheme.displaySchoolName(c)
        }
        return sellerCampusTheme.shortName == "OSU"
            ? "Oregon State University"
            : "University of Oregon"
    }

    private var sellerCampusTheme: CampusTheme {
        CampusTheme.from(schoolName: user?.country, appearance: appState.appearance, monochrome: appState.monochrome)
    }

    /// Black text on the white pill in dark mode, white on black in light mode.
    private var onPillText: Color { campusTheme.isDark ? .black : .white }

    private var visibleTabs: [PublicProfileTab] {
        PublicProfileTab.allCases.filter { $0 != .sold || privacy.showSoldItems }
    }

    /// Opens the report form for this person, with their active listings to pick from.
    private func reportUser() {
        let listings = activeShopItems.map { product in
            ReportListingOption(
                productId: product.id,
                title: product.title,
                imageURL: product.images?.first(where: { $0.isPrimary == true })?.url ?? product.images?.first?.url,
                price: product.price
            )
        }
        appState.path.append(
            .reportUser(ReportUserTarget(userId: userId, displayName: displayName, listings: listings))
        )
    }

    private var activeShopItems: [Product] {
        products.filter { $0.isSold != true }
    }

    private var soldShopItems: [Product] {
        guard privacy.showSoldItems else { return [] }
        return products.filter { $0.isSold == true }
    }

    private var listingCount: Int { activeShopItems.count }
    private var soldCount: Int { soldShopItems.count }

    var body: some View {
        // Grid size comes from a measured width rather than a GeometryReader around the page
        // (on iOS 26 the reader's closure stopped re-running on state changes; see ProfileView).
        let horizontalPad: CGFloat = 20
        let gridGap: CGFloat = 10
        let usable = contentWidth - (horizontalPad * 2) - (gridGap * CGFloat(feedColumns - 1))
        let itemSize = max(usable / CGFloat(feedColumns), 1)

        ZStack(alignment: .top) {
            AuroraBackground()

            if isUnavailable || (isLoading && user == nil) || (errorMessage != nil && user == nil) {
                VStack(spacing: 0) {
                    topBar
                        .padding(.top, Self.statusBarInset + 22)
                        .padding(.horizontal, horizontalPad)
                    statusView
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        topBar
                            .padding(.top, Self.statusBarInset + 22)
                            .padding(.horizontal, horizontalPad)
                            .padding(.bottom, 6)

                        heroSection
                            .padding(.horizontal, horizontalPad)
                            .padding(.bottom, 18)

                        actionButtons
                            .padding(.horizontal, horizontalPad)
                            .padding(.bottom, 16)

                        closetTabs
                            .padding(.horizontal, horizontalPad)
                            .padding(.bottom, 14)

                        feed(itemSize: itemSize, horizontalPad: horizontalPad, gridGap: gridGap)

                        Spacer(minLength: 110)
                    }
                }
                .refreshable { await reload() }
            }
        }
        .preferredColorScheme(campusTheme.isDark ? .dark : .light)
        .toolbar(.hidden, for: .navigationBar)
        .navigationBarBackButtonHidden(true)
        .hidesSystemNavigationBar(true)
        .ignoresSafeArea(edges: .top)
        .topEdgeScrim(aurora: true)
        .background {
            GeometryReader { geo in
                Color.clear
                    .onAppear { contentWidth = geo.size.width }
                    .onChange(of: geo.size.width) { contentWidth = $0 }
            }
        }
        .overlay {
            if showBlockConfirm {
                ConfirmActionCard(
                    title: "block \(displayName)?",
                    message: "You won’t see each other in search, shop, or chat. Unblock anytime in Privacy.",
                    confirmTitle: "Block",
                    confirmIcon: "hand.raised.fill",
                    onConfirm: {
                        showBlockConfirm = false
                        Task {
                            await blockStore.block(userId: userId, name: displayName)
                            isBlocked = true
                            if isFollowing {
                                await toggleFollow()
                            }
                            Motion.haptic(.medium)
                        }
                    },
                    onCancel: { showBlockConfirm = false }
                )
                .ignoresSafeArea()
                .zIndex(20)
            }
        }
        .task {
            await blockStore.refreshIfNeeded()
            isBlocked = blockStore.didIBlock(userId)
            if blockStore.isHidden(userId) && !isBlocked && !isOwnProfile {
                isUnavailable = true
                isLoading = false
                return
            }
            if !isOwnProfile {
                privacy = await ProfilePrivacyService.fetchOrDefault(userId: userId)
            }
            await reload()
        }
        .sheet(isPresented: $showLeaveReview) {
            LeaveReviewSheet(
                sellerId: userId,
                sellerName: displayName,
                purchases: purchases,
                onSubmitted: { Task { await loadReviews() } }
            )
            .environment(\.campusTheme, campusTheme)
        }
    }

    // MARK: - Status (unavailable / loading / error)

    @ViewBuilder
    private var statusView: some View {
        if isUnavailable {
            VStack(spacing: 12) {
                Image(systemName: "person.slash")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(campusTheme.textMuted)
                Text("User unavailable")
                    .font(Theme.syne(17, weight: .bold))
                    .foregroundStyle(campusTheme.textPrimary)
                Text("You can’t view this profile.")
                    .font(Theme.syne(14))
                    .foregroundStyle(campusTheme.textMuted)
            }
        } else if let errorMessage, user == nil {
            VStack(spacing: 12) {
                Image(systemName: "person.crop.circle.badge.exclamationmark")
                    .font(.system(size: 36, weight: .medium))
                    .foregroundStyle(campusTheme.textMuted)
                Text("Couldn't load profile")
                    .font(Theme.syne(17, weight: .bold))
                    .foregroundStyle(campusTheme.textPrimary)
                Text(errorMessage)
                    .font(Theme.syne(14))
                    .foregroundStyle(campusTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
        } else {
            ProgressView()
                .tint(campusTheme.textPrimary)
        }
    }

    // MARK: - Top bar

    /// Real status bar / Dynamic Island height. The page ignores the top safe area, so read
    /// it from the window rather than the layout.
    private static var statusBarInset: CGFloat {
        let window = UIApplication.shared.connectedScenes
            .compactMap { ($0 as? UIWindowScene)?.keyWindow }
            .first
        return max(window?.safeAreaInsets.top ?? 0, 20)
    }

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                Motion.haptic(.light)
                dismiss()
            } label: {
                glassCircle("chevron.left", weight: .semibold)
            }
            .buttonStyle(BouncyButtonStyle(pressedScale: 0.92))
            .accessibilityLabel("Back")

            Spacer(minLength: 8)

            if let handle = usernameHandle, !isUnavailable {
                Text(handle)
                    .font(Theme.syne(15, weight: .semibold))
                    .foregroundStyle(campusTheme.textMuted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            Spacer(minLength: 8)

            if !isOwnProfile && !isUnavailable && user != nil {
                Menu {
                    Button(role: .destructive) {
                        reportUser()
                    } label: {
                        Label("Report", systemImage: "flag")
                    }
                    Button(role: isBlocked ? nil : .destructive) {
                        if isBlocked {
                            Task {
                                await blockStore.unblock(userId: userId)
                                isBlocked = false
                                Motion.haptic(.light)
                            }
                        } else {
                            showBlockConfirm = true
                        }
                    } label: {
                        Label(isBlocked ? "Unblock" : "Block", systemImage: "hand.raised")
                    }
                } label: {
                    glassCircle("ellipsis", weight: .semibold)
                        .contentShape(Circle())
                }
                .accessibilityLabel("Report or block")
            } else {
                // Keeps the handle centered.
                Color.clear.frame(width: 44, height: 44)
            }
        }
    }

    private func glassCircle(_ systemName: String, weight: Font.Weight = .medium) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 16, weight: weight))
            .foregroundStyle(campusTheme.textPrimary)
            .frame(width: 44, height: 44)
            .background(Circle().fill(campusTheme.glass))
            .overlay(Circle().stroke(campusTheme.border, lineWidth: 1))
    }

    // MARK: - Hero

    private var heroSection: some View {
        VStack(spacing: 0) {
            AvatarView(
                urlString: user?.avatar,
                size: 88,
                cornerRadius: 44,
                initials: displayName
            )
            .padding(4)
            .background(
                Circle().fill(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(campusTheme.isDark ? 0.55 : 0.95),
                            Color.white.opacity(campusTheme.isDark ? 0.08 : 0.35)
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            )
            .shadow(color: Color.black.opacity(0.25), radius: 14, y: 8)

            Text(displayName)
                .font(Theme.syne(26, weight: .bold))
                .foregroundStyle(campusTheme.textPrimary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.top, 12)

            HStack(spacing: 8) {
                RatingBadge(reviews: reviews)
                if privacy.showSchoolBadge {
                    Text(universityLabel)
                        .font(Theme.syne(12, weight: .medium))
                        .foregroundStyle(campusTheme.textMuted)
                        .lineLimit(1)
                }
                if user?.isVerified == true {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(campusTheme.textPrimary)
                        .accessibilityLabel("Verified")
                }
            }
            .padding(.top, 4)

            if let bio = user?.bio?.trimmingCharacters(in: .whitespacesAndNewlines), !bio.isEmpty {
                Text(bio)
                    .font(Theme.syne(13))
                    .foregroundStyle(campusTheme.textMuted)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .padding(.top, 8)
                    .padding(.horizontal, 12)
            }

            HStack(spacing: 0) {
                profileStat(value: "\(listingCount)", label: listingCount == 1 ? "listing" : "listings")
                if privacy.showSoldItems {
                    profileStat(value: "\(soldCount)", label: "sold")
                }
                if privacy.showFollowerCounts {
                    profileStat(value: "\(followCounts.followers)", label: "followers")
                    profileStat(value: "\(followCounts.following)", label: "following")
                }
            }
            .padding(.top, 16)
        }
        .frame(maxWidth: .infinity)
    }

    private func profileStat(value: String, label: String) -> some View {
        VStack(spacing: 3) {
            Text(value)
                .font(Theme.syne(19, weight: .bold))
                .foregroundStyle(campusTheme.textPrimary)
            Text(label)
                .font(Theme.syne(11, weight: .medium))
                .foregroundStyle(campusTheme.textMuted)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - Follow / Message

    @ViewBuilder
    private var actionButtons: some View {
        if isOwnProfile {
            Button {
                appState.path.append(.editProfile)
            } label: {
                pillLabel(icon: "pencil", title: "Edit profile", filled: true)
            }
            .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
        } else if isBlocked {
            VStack(spacing: 10) {
                Text("you blocked this person")
                    .font(Theme.syne(14, weight: .semibold))
                    .foregroundStyle(campusTheme.textMuted)
                Button {
                    Task {
                        await blockStore.unblock(userId: userId)
                        isBlocked = false
                        Motion.haptic(.light)
                    }
                } label: {
                    pillLabel(icon: "hand.raised", title: "Unblock", filled: false)
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
            }
        } else {
            HStack(spacing: 10) {
                Button {
                    Task { await toggleFollow() }
                } label: {
                    pillLabel(
                        icon: isFollowing ? "checkmark" : "person.badge.plus",
                        title: isFollowing ? "Following" : "Follow",
                        filled: !isFollowing
                    )
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
                .disabled(followBusy)
                .accessibilityLabel(isFollowing ? "Unfollow \(displayName)" : "Follow \(displayName)")

                Button {
                    Motion.haptic(.medium)
                    appState.path.append(.conversation("", userId, nil))
                } label: {
                    pillLabel(icon: "bubble.left", title: "Message", filled: false)
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
            }
        }
    }

    /// Filled = the white (dark mode) / black (light mode) pill; otherwise see-through glass.
    private func pillLabel(icon: String, title: String, filled: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
            Text(title)
                .font(Theme.syne(15, weight: .bold))
                .lineLimit(1)
        }
        .foregroundStyle(filled ? onPillText : campusTheme.textPrimary)
        .frame(maxWidth: .infinity)
        .frame(height: 50)
        .background(Capsule().fill(filled ? campusTheme.textPrimary : campusTheme.glass))
        .overlay(Capsule().stroke(filled ? Color.clear : campusTheme.border, lineWidth: 1))
        .contentShape(Capsule())
    }

    // MARK: - Closet / Sold / Reviews

    private var closetTabs: some View {
        HStack(spacing: 4) {
            ForEach(visibleTabs, id: \.self) { tab in
                let isActive = activeTab == tab
                Button {
                    Motion.haptic(.light)
                    withAnimation(Motion.snappy) { activeTab = tab }
                } label: {
                    Text(tab.title)
                        .font(Theme.syne(13, weight: .bold))
                        .foregroundStyle(isActive ? onPillText : campusTheme.textMuted)
                        .frame(maxWidth: .infinity)
                        .frame(height: 38)
                        .background(Capsule().fill(isActive ? campusTheme.textPrimary : Color.clear))
                        .contentShape(Capsule())
                }
                .buttonStyle(BouncyButtonStyle(pressedScale: 0.96))
                .accessibilityAddTraits(isActive ? .isSelected : [])
            }
        }
        .padding(4)
        .background(Capsule().fill(campusTheme.glass))
        .overlay(Capsule().stroke(campusTheme.border, lineWidth: 1))
    }

    @ViewBuilder
    private func feed(itemSize: CGFloat, horizontalPad: CGFloat, gridGap: CGFloat) -> some View {
        switch activeTab {
        case .reviews:
            SellerReviewsSection(
                reviews: reviews,
                isLoading: reviewsLoading,
                isOwnProfile: isOwnProfile,
                purchases: purchases,
                onLeaveReview: { showLeaveReview = true }
            )
            .padding(.horizontal, horizontalPad)
        case .closet, .sold:
            let items = activeTab == .closet ? activeShopItems : soldShopItems
            if isLoading {
                SoftListingSkeletonGrid(count: 4)
                    .padding(.horizontal, horizontalPad)
            } else if items.isEmpty {
                emptyFeedView
            } else {
                productGrid(items: items, itemSize: itemSize, horizontalPad: horizontalPad, gridGap: gridGap)
            }
        }
    }

    private var emptyFeedView: some View {
        let sold = activeTab == .sold
        return VStack(spacing: 12) {
            Image(systemName: sold ? "checkmark.seal" : "tshirt")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(campusTheme.textMuted)
            Text(sold ? "Nothing sold yet" : (soldShopItems.isEmpty ? "No listings yet" : "No active listings"))
                .font(Theme.syne(17, weight: .bold))
                .foregroundStyle(campusTheme.textPrimary)
            Text(sold ? "Pieces they sell at a meetup show up here." : "This seller hasn’t posted anything yet.")
                .font(Theme.syne(14))
                .foregroundStyle(campusTheme.textMuted)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 40)
    }

    private func productGrid(
        items: [Product],
        itemSize: CGFloat,
        horizontalPad: CGFloat,
        gridGap: CGFloat
    ) -> some View {
        let rows = stride(from: 0, to: items.count, by: feedColumns).map {
            Array(items[$0 ..< min($0 + feedColumns, items.count)])
        }
        return VStack(spacing: gridGap) {
            ForEach(rows.indices, id: \.self) { rowIdx in
                HStack(spacing: gridGap) {
                    ForEach(rows[rowIdx]) { item in
                        ShopProductCell(product: item, itemSize: itemSize) {
                            appState.path.append(.productDetail(item.id))
                        }
                    }
                    if rows[rowIdx].count < feedColumns {
                        ForEach(0 ..< (feedColumns - rows[rowIdx].count), id: \.self) { _ in
                            Color.clear
                                .frame(width: itemSize, height: itemSize * 1.33)
                        }
                    }
                }
            }
        }
        .padding(.horizontal, horizontalPad)
    }

    // MARK: - Data

    private func reload() async {
        isLoading = true
        errorMessage = nil
        async let social: Void = loadSocial()
        async let reviewsTask: Void = loadReviews()
        do {
            async let profileTask = service.publicProfile(userId: userId)
            async let productsTask = service.userProducts(userId: userId, school: campusTheme.schoolID)
            let (profile, listings) = try await (profileTask, productsTask)
            user = profile
            // Students only see their own campus; someone from another school is off-limits.
            let theirSchool = CampusTheme.from(schoolName: profile.country).schoolID
            if !isOwnProfile && theirSchool != campusTheme.schoolID {
                isUnavailable = true
                products = []
            } else {
                products = listings
            }
        } catch {
            if user == nil {
                errorMessage = error.localizedDescription
            }
        }
        isLoading = false
        _ = await (social, reviewsTask)
    }

    private func loadSocial() async {
        if let counts = try? await FollowReviewService.counts(userId: userId) {
            followCounts = counts
        }
        if !isOwnProfile, let following = try? await FollowReviewService.isFollowing(userId: userId) {
            isFollowing = following
        }
    }

    private func loadReviews() async {
        reviewsLoading = true
        defer { reviewsLoading = false }
        if let list = try? await FollowReviewService.reviews(sellerId: userId) {
            reviews = list
        }
        if !isOwnProfile, let bought = try? await FollowReviewService.reviewablePurchases(sellerId: userId) {
            purchases = bought
        }
    }

    private func toggleFollow() async {
        guard !isOwnProfile, !followBusy else { return }
        Motion.haptic(.medium)
        let next = !isFollowing
        followBusy = true
        withAnimation(Motion.snappy) {
            isFollowing = next
            followCounts.followers = max(0, followCounts.followers + (next ? 1 : -1))
        }
        do {
            try await FollowReviewService.setFollowing(userId: userId, following: next)
        } catch {
            withAnimation(Motion.snappy) {
                isFollowing = !next
                followCounts.followers = max(0, followCounts.followers + (next ? -1 : 1))
            }
        }
        followBusy = false
    }
}
