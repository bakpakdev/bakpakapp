import Foundation
import StripeConnect
import SwiftUI
import UIKit

/// Seller payout state from GET /payments/stripe/status.
struct PayoutAccountStatus: Decodable {
    let configured: Bool?
    let environment: String?
    let connected: Bool?
    let accountId: String?
    let chargesEnabled: Bool?
    let payoutsEnabled: Bool?
    let detailsSubmitted: Bool?
    let onboardingComplete: Bool?
    let requiresAction: Bool?
    let requirementsDue: [String]?
    let disabledReason: String?
    let availableCents: Int?
    let pendingCents: Int?
    let lifetimeEarnedCents: Int?
    let lifetimePaidOutCents: Int?
    /// What an instant cash out would send to the seller's debit card (after the fee). 0 when
    /// they have no eligible debit card or Instant Payouts aren't on for popup.
    let instantCents: Int?
    let instantFeeCents: Int?
    /// Cleared money a standard cash out can send right now (server 1.0 build 11+).
    let cashOutCents: Int?

    var standardCashOutCents: Int { cashOutCents ?? (availableCents ?? 0) }

    /// Instant cash out is offered: set up, eligible debit card, at least $1.
    var canCashOutInstantly: Bool { onboardingComplete == true && (instantCents ?? 0) >= 100 }
    /// Standard cash out to the bank: at least $1 has cleared.
    var canCashOutStandard: Bool { onboardingComplete == true && standardCashOutCents >= 100 }
    var canCashOut: Bool { canCashOutStandard || canCashOutInstantly }

    var availableDollars: Double {
        Double(availableCents ?? 0) / 100.0
    }

    /// Everything you've earned that hasn't gone to your bank yet: ready + still clearing.
    var totalCents: Int { (availableCents ?? 0) + (pendingCents ?? 0) }
    var totalDollars: Double { Double(totalCents) / 100.0 }
    var clearingCents: Int { pendingCents ?? 0 }

    /// Started Stripe signup but Stripe still needs something (ID, SSN last 4, bank).
    var needsMoreInfo: Bool {
        connected == true && onboardingComplete != true
    }
}

struct StripeLinkResponse: Decodable {
    let url: String?
    let requiresOnboarding: Bool?
}

/// POST /payments/stripe/account-session: lets Stripe's in-app screens act for this seller.
struct AccountSessionResponse: Decodable {
    let clientSecret: String
    let publishableKey: String
    let onboardingComplete: Bool?
}

enum CashOutSpeed: String, Encodable {
    case standard
    case instant
}

private struct CashOutRequest: Encodable {
    let amountCents: Int?
    let method: CashOutSpeed
}

struct CashOutResponse: Decodable {
    let requiresOnboarding: Bool?
    let url: String?
    let amountCents: Int?
    let message: String?
    let status: PayoutAccountStatus?
}

@MainActor
final class StripeConnectService {
    static let shared = StripeConnectService()
    private let api = APIClient.shared
    private init() {}

    func fetchStatus() async throws -> PayoutAccountStatus {
        try await api.request(path: "/payments/stripe/status")
    }

    /// Shows Stripe's payout signup inside popup (name, date of birth, ID, bank) and
    /// returns when the seller finishes or closes it. Stripe prefills what popup knows.
    func runOnboarding() async throws {
        try await PayoutMFAGate.shared.requireCode(for: "Enter your authenticator code to set up payouts.")
        try await presentOnboarding()
    }

    /// Payouts and bank screen inside popup. Sends the seller to signup instead when
    /// Stripe still needs something from them.
    func openDashboard() async throws {
        try await PayoutMFAGate.shared.requireCode(for: "Enter your authenticator code to manage your payout bank.")
        let session = try await fetchAccountSession()
        if session.onboardingComplete != true {
            try await presentOnboarding(firstSession: session)
            return
        }
        let manager = makeManager(firstSession: session)
        let payouts = manager.createPayoutsViewController()
        payouts.title = "Payouts"
        let nav = UINavigationController(rootViewController: payouts)
        payouts.navigationItem.rightBarButtonItem = UIBarButtonItem(
            systemItem: .done,
            primaryAction: UIAction { [weak nav] _ in nav?.dismiss(animated: true) }
        )
        connectManager = manager
        guard let host = Self.topViewController() else {
            throw APIError.server("Couldn’t open payouts.")
        }
        Self.matchAppChrome(nav)
        host.present(nav, animated: true)
    }

    func cashOut(amountCents: Int? = nil, speed: CashOutSpeed = .standard) async throws -> CashOutResponse {
        try await PayoutMFAGate.shared.requireCode(for: "Enter your authenticator code to cash out.")
        let body = try JSONEncoder().encode(CashOutRequest(amountCents: amountCents, method: speed))
        return try await api.request(path: "/payments/stripe/cashout", method: "POST", body: body)
    }

    /// Cash out found Stripe still needs details (code already entered).
    func continueOnboarding(url _: String?) async throws {
        try await presentOnboarding()
    }

    // MARK: - Stripe's in-app screens (Connect embedded components)

    /// Kept alive while a Stripe screen is on screen; it refreshes the session itself.
    private var connectManager: EmbeddedComponentManager?
    private var onboardingDelegate: OnboardingExitHandler?

    private func fetchAccountSession() async throws -> AccountSessionResponse {
        try await api.request(
            path: "/payments/stripe/account-session",
            method: "POST",
            body: Data("{}".utf8)
        )
    }

    private func makeManager(firstSession: AccountSessionResponse) -> EmbeddedComponentManager {
        var pending: String? = firstSession.clientSecret
        return EmbeddedComponentManager(
            apiClient: STPAPIClient(publishableKey: firstSession.publishableKey),
            appearance: Self.appearance,
            fonts: Self.fonts,
            fetchClientSecret: { [weak self] in
                // First load uses the session we already have; later calls are Stripe
                // refreshing an expired one.
                if let secret = pending {
                    pending = nil
                    return secret
                }
                return try? await self?.fetchAccountSession().clientSecret
            }
        )
    }

    private func presentOnboarding(firstSession: AccountSessionResponse? = nil) async throws {
        let session: AccountSessionResponse
        if let firstSession {
            session = firstSession
        } else {
            session = try await fetchAccountSession()
        }
        guard let host = Self.topViewController() else {
            throw APIError.server("Couldn’t open payout setup.")
        }
        let manager = makeManager(firstSession: session)
        connectManager = manager
        let onboarding = manager.createAccountOnboardingController(
            fullTermsOfServiceUrl: LegalLinks.terms,
            recipientTermsOfServiceUrl: LegalLinks.terms,
            privacyPolicyUrl: LegalLinks.privacy
        )
        onboarding.title = "Set up payouts"
        // Only auto-close for a seller who wasn't set up yet; someone reopening setup
        // to update details closes it themselves.
        let wasComplete = session.onboardingComplete == true
        var watcher: Task<Void, Never>?
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let handler = OnboardingExitHandler { [weak self] in
                watcher?.cancel()
                self?.onboardingDelegate = nil
                self?.connectManager = nil
                continuation.resume()
            }
            onboardingDelegate = handler
            onboarding.delegate = handler
            onboarding.present(from: host)
            // Stripe builds its own navigation controller for the sheet.
            if let sheet = host.presentedViewController { Self.matchAppChrome(sheet) }
            if !wasComplete {
                watcher = Task { [weak self] in
                    await self?.showDoneWhenSetUp(host: host, handler: handler)
                }
            }
        }
    }

    /// Stripe's sheet stays on its last screen after the seller finishes instead of
    /// closing, so it isn't obvious they're done. Watch the account and, as soon as
    /// Stripe has everything, cover the sheet with a "you're all set" screen.
    private func showDoneWhenSetUp(host: UIViewController, handler: OnboardingExitHandler) async {
        // Stops when the seller closes the sheet (the exit handler cancels this task);
        // the cap only guards against a sheet that vanished without telling us.
        let deadline = Date().addingTimeInterval(45 * 60)
        while !Task.isCancelled, Date() < deadline {
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            guard let status = try? await fetchStatus() else { continue }
            let done = status.onboardingComplete == true
                || (status.detailsSubmitted == true && (status.requirementsDue ?? []).isEmpty)
            guard done else { continue }
            // Look the sheet up now rather than when it opened: Stripe can still be
            // presenting it (e.g. right after the authenticator code prompt closes).
            guard let sheet = host.presentedViewController, !sheet.isBeingDismissed else { continue }
            presentDone(over: sheet, host: host, ready: status.onboardingComplete == true, handler: handler)
            return
        }
    }

    private func presentDone(
        over sheet: UIViewController,
        host: UIViewController,
        ready: Bool,
        handler: OnboardingExitHandler
    ) {
        // Sits on whatever Stripe is showing at the top of its own stack.
        var top = sheet
        while let presented = top.presentedViewController, !presented.isBeingDismissed {
            top = presented
        }
        let done = PayoutSetupDoneController(ready: ready) { [weak host] in
            guard let host else { return handler.finish() }
            host.dismiss(animated: true) { handler.finish() }
        }
        done.onGone = { handler.finish() }
        done.modalPresentationStyle = .overCurrentContext
        done.modalTransitionStyle = .crossDissolve
        top.definesPresentationContext = true
        Motion.haptic(.medium)
        top.present(done, animated: true)
    }

    /// Close / Done buttons in black (white in dark mode) instead of iOS's default blue.
    private static func matchAppChrome(_ controller: UIViewController) {
        controller.view.tintColor = .label
        guard let nav = controller as? UINavigationController else { return }
        nav.navigationBar.tintColor = .label
        let bar = UINavigationBarAppearance()
        bar.configureWithOpaqueBackground()
        bar.backgroundColor = .systemBackground
        bar.shadowColor = .clear
        bar.titleTextAttributes = [.foregroundColor: UIColor.label]
        nav.navigationBar.standardAppearance = bar
        nav.navigationBar.scrollEdgeAppearance = bar
        // iOS 26 draws `.done` items as a blue filled bubble that ignores the bar tint.
        for item in nav.viewControllers.flatMap({ $0.navigationItem.rightBarButtonItems ?? [] }) {
            item.style = .plain
            item.tintColor = .label
        }
    }

    private static var appearance: EmbeddedComponentManager.Appearance {
        var appearance = EmbeddedComponentManager.Appearance()
        appearance.colors.primary = .label
        appearance.colors.text = .label
        appearance.colors.secondaryText = .secondaryLabel
        appearance.colors.background = .systemBackground
        appearance.colors.border = .separator
        appearance.colors.actionPrimaryText = .label
        appearance.colors.actionSecondaryText = .secondaryLabel
        appearance.colors.formAccent = .label
        appearance.colors.formHighlightBorder = .label
        appearance.buttonPrimary.colorBackground = .label
        appearance.buttonPrimary.colorBorder = .label
        appearance.buttonPrimary.colorText = .systemBackground
        appearance.cornerRadius.base = 12
        appearance.cornerRadius.button = 12
        appearance.cornerRadius.form = 10
        if let syne = UIFont(name: "Syne", size: 16) {
            appearance.typography.font = syne
        }
        return appearance
    }

    private static var fonts: [EmbeddedComponentManager.CustomFontSource] {
        guard let url = Bundle.main.url(forResource: "Syne-wght", withExtension: "ttf"),
              let syne = UIFont(name: "Syne", size: 16),
              let source = try? EmbeddedComponentManager.CustomFontSource(font: syne, fileUrl: url)
        else { return [] }
        return [source]
    }

    private static func topViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let window = scenes.flatMap(\.windows).first(where: \.isKeyWindow)
        var controller = window?.rootViewController
        // Skip a sheet that's on its way out (the authenticator code prompt closes just
        // before payout setup opens), or Stripe's sheet would have nothing to sit on.
        while let presented = controller?.presentedViewController, !presented.isBeingDismissed {
            controller = presented
        }
        return controller
    }
}

enum CashOutCopy {
    static func money(_ cents: Int) -> String {
        String(format: "$%.2f", Double(cents) / 100)
    }
}

/// Resumes the setup flow once when the seller leaves Stripe's onboarding screen.
private final class OnboardingExitHandler: AccountOnboardingControllerDelegate {
    private var onExit: (() -> Void)?

    init(onExit: @escaping () -> Void) {
        self.onExit = onExit
    }

    func accountOnboardingDidExit(_ accountOnboarding: AccountOnboardingController) {
        finish()
    }

    func accountOnboarding(_ accountOnboarding: AccountOnboardingController, didFailLoadWithError error: Error) {
        // Stripe shows its own error and retry inside the sheet; closing it still exits.
        print("Stripe onboarding failed to load:", error)
    }

    func finish() {
        onExit?()
        onExit = nil
    }
}

/// Covers Stripe's setup sheet once the seller has finished, so it's obvious they're done.
private final class PayoutSetupDoneController: UIHostingController<PayoutSetupDoneView> {
    /// Runs once the screen goes away, however it was closed.
    var onGone: (() -> Void)?

    init(ready: Bool, onClose: @escaping () -> Void) {
        super.init(rootView: PayoutSetupDoneView(ready: ready, onClose: onClose))
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        // Swiping the sheet down would skip the Done button; keep it a deliberate tap.
        isModalInPresentation = true
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        onGone?()
        onGone = nil
    }
}

struct PayoutSetupDoneView: View {
    /// Stripe has fully switched payouts on (otherwise it's still checking the details).
    let ready: Bool
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var appeared = false

    private var theme: CampusTheme {
        CampusTheme.from(
            schoolName: nil,
            appearance: colorScheme == .dark ? .dark : .light,
            monochrome: UserDefaults.standard.bool(forKey: "popup.monochrome")
        )
    }

    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            AuroraBackground()
                .environment(\.campusTheme, theme)

            VStack(spacing: 0) {
                Spacer()

                checkBadge
                    .scaleEffect(appeared ? 1 : 0.4)
                    .opacity(appeared ? 1 : 0)
                    .padding(.bottom, 28)

                VStack(spacing: 10) {
                    Text(ready ? "You’re all set" : "You’re done")
                        .font(Theme.syne(30, weight: .bold))
                        .foregroundStyle(theme.textPrimary)
                    Text(message)
                        .font(Theme.syne(16, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 32)
                .opacity(appeared ? 1 : 0)
                .offset(y: appeared ? 0 : 10)

                Spacer()

                VStack(spacing: 12) {
                    Text("You can close this screen.")
                        .font(Theme.syne(14, weight: .medium))
                        .foregroundStyle(theme.textMuted)
                    Button(action: onClose) {
                        Text("Done")
                            .font(Theme.syne(16, weight: .semibold))
                            .foregroundStyle(isDark ? Color.black : Color.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 56)
                            .background(isDark ? Color.white : Color.black, in: Capsule())
                    }
                    .buttonStyle(BouncyButtonStyle(pressedScale: 0.97))
                    .accessibilityHint("Closes payout setup")
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 24)
                .opacity(appeared ? 1 : 0)
            }
        }
        .environment(\.campusTheme, theme)
        .onAppear {
            withAnimation(.spring(response: 0.5, dampingFraction: 0.7).delay(0.1)) {
                appeared = true
            }
        }
    }

    private var message: String {
        ready
            ? "Payouts are set up. You can cash out your sales to your bank anytime."
            : "Stripe has your details and is giving them a quick check, which usually takes a few minutes. You’ll be able to cash out once it’s done."
    }

    private var checkBadge: some View {
        ZStack {
            glassCircle
                .frame(width: 112, height: 112)
            Image(systemName: "checkmark")
                .font(.system(size: 44, weight: .bold))
                .foregroundStyle(theme.textPrimary)
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private var glassCircle: some View {
        if #available(iOS 26.0, *) {
            Circle()
                .fill(Color.white.opacity(isDark ? 0.06 : 0.25))
                .glassEffect(.regular, in: Circle())
        } else {
            Circle()
                .fill(.ultraThinMaterial)
                .overlay(Circle().strokeBorder(Color.white.opacity(isDark ? 0.18 : 0.6), lineWidth: 1))
        }
    }
}
