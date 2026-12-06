import SwiftUI
import DoviRemuxerCore

struct CheckSettingsView: View {
    @Binding var options: CheckOptions
    @State private var languageText = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(localized("Error, Warning and Review levels are fixed. Rule changes apply to the next check. Save settings to keep them after restart."))
                .foregroundStyle(.secondary)
            SettingsLayout {
                SettingsCard(localized("Requirements")) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(localized("Required subtitle languages")).accessibilityHidden(true)
                        TextField(localized("e.g. pl, en"), text: $languageText)
                            .accessibilityLabel(localized("Required subtitle languages"))
                            .onChange(of: languageText) { options.subtitleLanguages = languages }
                    }
                    Text(localized("Independent of Remux filters. Leave blank to skip the language requirement. Other enabled subtitle checks still apply to matching SRT files.")).foregroundStyle(.secondary)
                    SettingsToggle(localized("Require title for movies"), isOn: $options.requireMovieTitle)
                    SettingsToggle(localized("Require title for episodes"), isOn: $options.requireEpisodeTitle)
                }
                ForEach(CheckGroup.allCases, id: \.self) { group in
                    SettingsCard(group.title) {
                        ForEach(CheckRule.allCases.filter { $0.group == group }, id: \.self) { rule in
                            SettingsToggle(rule.title, isOn: Binding(get: { options.enabled(rule) }, set: { options.setEnabled(rule, $0) }))
                        }
                    }
                }
            }
        }
        .onAppear { languageText = options.subtitleLanguages.joined(separator: ", ") }
        .onChange(of: options.subtitleLanguages) { _, value in
            if value != languages { languageText = value.joined(separator: ", ") }
        }
    }
    private var languages: [String] { languageText.split { $0 == "," || $0.isWhitespace }.map { Language.canonical(String($0)) } }
}
