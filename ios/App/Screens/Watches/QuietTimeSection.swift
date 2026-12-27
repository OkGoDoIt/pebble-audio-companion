import SwiftUI

/// Quiet Time: the watch follows the phone's Focus. A section on the Watch screen with one watch,
/// a page of its own from Settings with two, since it is the phone's and covers both.
struct QuietTimeSection: View {
    /// Off on a page that already has the name as its title.
    var showsHeader = true

    @State private var showFocusHelp = false
    private var focus: FocusQuietTimeController { .shared }

    var body: some View {
        Group {
            if showsHeader { SettingsSectionHeader(title: Copy.Focus.title) }
            ListCard {
                Toggle(Copy.Focus.toggle, isOn: Binding(
                    get: { focus.enabled }, set: { focus.setEnabled($0) }
                ))
                .font(AppFont.callout)
                .tint(Tokens.tint)
                if focus.enabled || focus.status == .syncing || focus.status == .retry {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(Copy.Focus.status(focus.status))
                            .font(AppFont.callout)
                            .foregroundStyle(Tokens.secondaryBody)
                        if let detail = Copy.Focus.detail(focus.status) {
                            Text(detail).font(AppFont.footnote).foregroundStyle(Tokens.meta)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                DisclosureGroup(Copy.Focus.setup, isExpanded: $showFocusHelp) {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(Array(Copy.Focus.steps.enumerated()), id: \.offset) { index, step in
                            Text("\(index + 1). \(step)")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text(Copy.Focus.recording).foregroundStyle(Tokens.meta)
                    }
                    .font(AppFont.subBody)
                    .foregroundStyle(Tokens.secondaryBody)
                    .padding(.top, 12)
                }
                .font(AppFont.callout)
                .tint(Tokens.tint)
            }
            SettingsFooter(text: Copy.Focus.footer)
        }
    }
}
