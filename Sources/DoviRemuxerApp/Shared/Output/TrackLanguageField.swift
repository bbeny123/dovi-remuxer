import SwiftUI
import DoviRemuxerCore

struct TrackLanguageField: View {
    @Binding var track: Track

    var body: some View {
        DraftTextField(localized("Language"), text: $track.languageOverride, prompt: Text(Language.canonical(track.language)))
            .help(track.isExternal
                ? localized("Leave empty to use the detected language. Unknown language (und) adds no override. Enter a code, e.g. pol, eng or pl, to override it.")
                : localized("Leave empty to preserve the input language. Enter a code, e.g. pol, eng or pl, to override it."))
    }
}
