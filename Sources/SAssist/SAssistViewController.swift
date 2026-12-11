// The help screen for UIKit apps: present it, or push it onto the app's navigation controller.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import SwiftUI
import UIKit

/// `HelpView` in a view controller.
///
///     let help = SAssist.partnerFor(sappClient)
///     let conversation = help.conversation(store: KeychainHelpStore())   // keep it while the app runs
///     present(SAssistViewController(conversation: conversation), animated: true)
public final class SAssistViewController: UIHostingController<AnyView> {
    /// - Parameters:
    ///   - embedsNavigation: wraps the screen in a navigation view with a close button (for
    ///     presenting); false when pushing onto the app's own navigation controller.
    ///   - title, filesAllowed, pickFile, openURL: as `HelpView`'s.
    public init(conversation: HelpConversation, title: String? = nil, embedsNavigation: Bool = true, filesAllowed: Bool = true,
                pickFile: (() async -> HelpPickedFile?)? = nil, openURL: ((URL) -> Void)? = nil) {
        let view = HelpView(conversation: conversation, title: title, filesAllowed: filesAllowed, pickFile: pickFile, openURL: openURL)
        let box = DismissBox()
        if embedsNavigation {
            super.init(rootView: AnyView(NavigationView { HelpClosable(view: view, box: box) }.navigationViewStyle(.stack)))
        } else {
            super.init(rootView: AnyView(view))
        }
        box.dismiss = { [weak self] in self?.dismiss(animated: true) }
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

final class DismissBox {
    var dismiss: (() -> Void)?
}

struct HelpClosable: View {
    let view: HelpView
    let box: DismissBox
    @Environment(\.locale) private var locale

    var body: some View {
        view.toolbar {
            ToolbarItem(placement: .navigationBarLeading) {
                Button { box.dismiss?() } label: {
                    Image(systemName: "xmark").accessibilityLabel(HelpStrings(locale: locale).t("help.close_panel"))
                }
            }
        }
    }
}
#endif
