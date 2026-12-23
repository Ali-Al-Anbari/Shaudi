import SwiftUI
import UIKit

struct AppIconOption: Identifiable, Equatable {
    let iconName: String?

    var id: String { iconName ?? "primary" }
    var previewAssetName: String { "\(iconName ?? "AppIcon")-Preview" }

    /// What VoiceOver says instead of showing the picture.
    var spokenName: String {
        switch iconName {
        case nil: "Headphones among roses, the original"
        case "AppIcon2": "Headphones on dark roses"
        case "AppIcon3": "A single rose"
        case let name?: name
        }
    }

    func previewImage(load: (String) -> UIImage?) -> UIImage? {
        load(previewAssetName)
    }

    static func configuredNames(in infoDictionary: [String: Any]?) -> Set<String> {
        let icons = infoDictionary?["CFBundleIcons"] as? [String: Any]
        let alternates = icons?["CFBundleAlternateIcons"] as? [String: Any]
        return Set(alternates?.keys.map { $0 } ?? [])
    }

    static func options(configuredNames: Set<String>) -> [AppIconOption] {
        [AppIconOption(iconName: nil)] + configuredNames.sorted().map { AppIconOption(iconName: $0) }
    }

    static func selectedName(activeIconName: String?, configuredNames: Set<String>) -> String? {
        guard let activeIconName, configuredNames.contains(activeIconName) else { return nil }
        return activeIconName
    }

    static func canRequest(_ option: AppIconOption, configuredNames: Set<String>, supported: Bool) -> Bool {
        guard supported else { return false }
        guard let iconName = option.iconName else { return true }
        return configuredNames.contains(iconName)
    }
}

/// Every icon side by side, with a ring around the one on the Home Screen. A tap changes it.
struct AppIconChoices: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var activeIconName: String?
    @State private var isChangingIcon = false
    @State private var errorMessage: String?

    private var configuredNames: Set<String> {
        AppIconOption.configuredNames(in: Bundle.main.infoDictionary)
    }

    private var selectedIconName: String? {
        AppIconOption.selectedName(activeIconName: activeIconName, configuredNames: configuredNames)
    }

    var body: some View {
        ForEach(AppIconOption.options(configuredNames: configuredNames)) { option in
            let isChosen = option.iconName == selectedIconName
            Button { requestIcon(option) } label: {
                preview(option)
                    .padding(5)
                    .overlay {
                        RoundedRectangle(cornerRadius: 21, style: .continuous)
                            .strokeBorder(ShaudiTheme.accentText, lineWidth: isChosen ? 2 : 0)
                    }
            }
            .buttonStyle(RadioPressStyle())
            .frame(maxWidth: .infinity)
            .disabled(isChangingIcon || !UIApplication.shared.supportsAlternateIcons)
            .accessibilityLabel(option.spokenName)
            .accessibilityAddTraits(isChosen ? .isSelected : [])
        }
        .onAppear(perform: refreshSelection)
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refreshSelection() }
        }
        .alert("Couldn’t Change the Icon", isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    @ViewBuilder
    private func preview(_ option: AppIconOption) -> some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        if let image = option.previewImage(load: { UIImage(named: $0) }) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(width: 70, height: 70)
                .clipShape(shape)
        } else {
            Image(systemName: "music.note")
                .font(.system(size: 28))
                .foregroundStyle(ShaudiTheme.accentText)
                .frame(width: 70, height: 70)
                .background(ShaudiTheme.dashboardCard, in: shape)
        }
    }

    private func refreshSelection() {
        activeIconName = UIApplication.shared.alternateIconName
    }

    private func requestIcon(_ option: AppIconOption) {
        guard AppIconOption.canRequest(
            option,
            configuredNames: configuredNames,
            supported: UIApplication.shared.supportsAlternateIcons
        ) else {
            errorMessage = "This icon can’t be used on this device."
            return
        }

        refreshSelection()
        guard option.iconName != activeIconName else { return }

        isChangingIcon = true
        UIApplication.shared.setAlternateIconName(option.iconName) { error in
            Task { @MainActor in
                isChangingIcon = false
                refreshSelection()
                errorMessage = error?.localizedDescription
            }
        }
    }
}
