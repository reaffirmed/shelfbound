import LocalAuthentication
import SwiftUI
import UIKit

/// Applies the theme and tab bar choices to the app's windows. UIKit's own overrides are
/// used rather than SwiftUI's `preferredColorScheme`, which can't go back to following
/// the device once set, and they reach sheets and the reader too.
@MainActor
enum AppearanceController {
    static func apply(_ settings: AppSettings) {
        for window in windows {
            window.overrideUserInterfaceStyle = settings.appTheme.interfaceStyle
            // Pure black: sheets and popovers use the same black as the screens behind
            // them, instead of iOS's lifted grey.
            if settings.pureBlack {
                window.traitOverrides.userInterfaceLevel = .base
            } else {
                window.traitOverrides.remove(UITraitUserInterfaceLevel.self)
            }
            if settings.pureBlack {
                window.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .black : .systemBackground }
            }
        }
        applyTabLabels(settings.showTabLabels)
    }

    /// Hides the words under the tab icons, leaving icons a little larger to tap. VoiceOver
    /// still reads each tab's name.
    static func applyTabLabels(_ show: Bool) {
        let appearance = UITabBarAppearance()
        appearance.configureWithDefaultBackground()
        if !show {
            for layout in [appearance.stackedLayoutAppearance, appearance.inlineLayoutAppearance, appearance.compactInlineLayoutAppearance] {
                layout.normal.titleTextAttributes = [.foregroundColor: UIColor.clear]
                layout.selected.titleTextAttributes = [.foregroundColor: UIColor.clear]
                layout.normal.titlePositionAdjustment = UIOffset(horizontal: 0, vertical: 12)
                layout.selected.titlePositionAdjustment = UIOffset(horizontal: 0, vertical: 12)
            }
        }
        UITabBar.appearance().standardAppearance = appearance
        UITabBar.appearance().scrollEdgeAppearance = appearance
        for window in windows {
            for bar in window.allSubviews(of: UITabBar.self) {
                bar.standardAppearance = appearance
                bar.scrollEdgeAppearance = appearance
            }
        }
    }

    private static var windows: [UIWindow] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.flatMap(\.windows)
    }
}

extension UIView {
    func allSubviews<T: UIView>(of type: T.Type) -> [T] {
        subviews.flatMap { view -> [T] in ((view as? T).map { [$0] } ?? []) + view.allSubviews(of: type) }
    }
}

/// The app's other icons, picked in Settings > Appearance.
enum AppIcon: String, CaseIterable, Identifiable {
    case standard = "AppIcon"
    case dark = "AppIcon-Dark"
    case midnight = "AppIcon-Midnight"
    case rose = "AppIcon-Rose"
    case paper = "AppIcon-Paper"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .standard: "Shelf green"
        case .dark: "Dark"
        case .midnight: "Midnight"
        case .rose: "Rose"
        case .paper: "Paper"
        }
    }

    /// The name iOS knows it by; nil for the main icon.
    var alternateName: String? { self == .standard ? nil : rawValue }

    var preview: String { rawValue + "-Preview" }

    @MainActor
    static var current: AppIcon {
        UIApplication.shared.alternateIconName.flatMap(AppIcon.init(rawValue:)) ?? .standard
    }
}

/// Face ID, Touch ID or the device passcode in front of the app.
@MainActor
enum AppLock {
    /// What unlocks the device, for labels: "Face ID", "Touch ID", "Optic ID" or "Passcode".
    static var methodName: String {
        let context = LAContext()
        _ = context.canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: nil)
        switch context.biometryType {
        case .faceID: return "Face ID"
        case .touchID: return "Touch ID"
        case .opticID: return "Optic ID"
        default: return "Passcode"
        }
    }

    static var isAvailable: Bool {
        LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: nil)
    }

    /// Asks for Face ID (falling back to the passcode). True when it passed.
    static func authenticate(reason: String = "Unlock Shelfbound") async -> Bool {
        let context = LAContext()
        context.localizedFallbackTitle = "Use Passcode"
        do {
            return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
        } catch {
            return false
        }
    }
}

/// Covers the app while it's locked. Tries Face ID when it appears; after a few failed
/// tries it waits a little longer each time before trying again by itself.
struct LockScreen: View {
    @Environment(AppModel.self) private var model
    @State private var failures = 0
    @State private var waitUntil: Date?
    @State private var authenticating = false

    var body: some View {
        // Asked once here, not each second inside the countdown below.
        let method = AppLock.methodName
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            VStack(spacing: 18) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 44, weight: .semibold))
                    .foregroundStyle(Color.shelfAccent)
                    .accessibilityHidden(true)
                Text("Shelfbound is locked")
                    .font(.title2.weight(.semibold))
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let remaining = waitUntil.map { Int(ceil($0.timeIntervalSince(context.date))) } ?? 0
                    VStack(spacing: 12) {
                        Button {
                            Task { await unlock() }
                        } label: {
                            Label("Unlock with \(method)", systemImage: Self.symbol(for: method))
                                .frame(minWidth: 220, minHeight: 44)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(remaining > 0 || authenticating)
                        if remaining > 0 {
                            Text("Too many tries. Try again in \(remaining) s.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .padding(24)
        }
        .accessibilityElement(children: .contain)
        // This sits in its own window, outside the scene's SwiftUI phases, so it goes by
        // the app's state. Face ID itself makes the app inactive, which isn't a new try.
        .task { if UIApplication.shared.applicationState == .active { await unlock() } }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            Task { await unlock() }
        }
    }

    private static func symbol(for method: String) -> String {
        switch method {
        case "Touch ID": "touchid"
        case "Optic ID": "opticid"
        case "Passcode": "lock.open"
        default: "faceid"
        }
    }

    private func unlock() async {
        guard !authenticating, model.isLocked else { return }
        if let waitUntil, waitUntil > Date() { return }
        authenticating = true
        defer { authenticating = false }
        if await AppLock.authenticate() {
            failures = 0
            waitUntil = nil
            withAnimation(.easeOut(duration: 0.2)) { model.isLocked = false }
        } else {
            failures += 1
            // After three misses: 30 s, then 1, 2, 4 minutes, up to 15.
            if failures >= 3 {
                let seconds = min(900, 30 * pow(2, Double(failures - 3)))
                waitUntil = Date().addingTimeInterval(seconds)
            }
        }
    }
}

/// A window over everything else (sheets and the reader too) for the lock screen and the
/// app switcher cover.
@MainActor
enum SecurityOverlay {
    private static var window: UIWindow?

    static func update(locked: Bool, cover: Bool, model: AppModel) {
        guard locked || cover else {
            window?.isHidden = true
            window = nil
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let content = SecurityOverlayView().environment(model)
        if let window, window.windowScene === scene, let host = window.rootViewController as? UIHostingController<AnyView> {
            host.rootView = AnyView(content)
            window.isHidden = false
            return
        }
        let host = UIHostingController(rootView: AnyView(content))
        host.view.backgroundColor = .clear
        let overlay = UIWindow(windowScene: scene)
        overlay.windowLevel = .alert + 1
        overlay.overrideUserInterfaceStyle = model.settings.appTheme.interfaceStyle
        overlay.rootViewController = host
        overlay.isHidden = false
        window = overlay
    }
}

/// The lock screen when locked, otherwise the app switcher cover.
private struct SecurityOverlayView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if model.isLocked { LockScreen() } else { PrivacyCover() }
    }
}

/// Hides what's on screen in the app switcher.
struct PrivacyCover: View {
    var body: some View {
        ZStack {
            Rectangle().fill(.background).ignoresSafeArea()
            Image(decorative: AppIcon.current.preview)
                .resizable()
                .frame(width: 88, height: 88)
                .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .accessibilityHidden(true)
    }
}
