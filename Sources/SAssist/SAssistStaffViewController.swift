// The staff (answering) side's screens for UIKit apps: present it, or push it onto the app's
// navigation controller.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import SwiftUI
import UIKit

/// `StaffDeskView` (the list of help requests, which opens their conversations) or one
/// `StaffConversationView` in a view controller.
///
///     let staff = SAssist.staff(token: { try await session.accessToken() })
///     let desk = staff.desk()                       // keep it while the list is shown
///     present(SAssistStaffViewController(desk: desk), animated: true)
public final class SAssistStaffViewController: UIHostingController<AnyView> {
    /// The list of help requests.
    ///
    /// - Parameters:
    ///   - embedsNavigation: wraps the screen in a navigation view with a close button (for
    ///     presenting). False when pushing onto the app's own navigation controller: then the
    ///     app gives `onOpen` and pushes the conversation itself.
    ///   - title, filesAllowed, pickFile, onControl, openURL, onOpen: as `StaffDeskView`'s.
    public init(desk: StaffDesk, title: String? = nil, embedsNavigation: Bool = true, filesAllowed: Bool = true,
                pickFile: (() async -> HelpPickedFile?)? = nil, onControl: ((HelpJSON) async -> Void)? = nil,
                openURL: ((URL) -> Void)? = nil, onOpen: ((StaffRequest) -> Void)? = nil) {
        let view = StaffDeskView(desk: desk, title: title, filesAllowed: filesAllowed, pickFile: pickFile, onControl: onControl,
                                 openURL: openURL, onOpen: onOpen)
        let box = DismissBox()
        super.init(rootView: embedsNavigation ? AnyView(NavigationView { StaffClosable(view: view, box: box) }.navigationViewStyle(.stack))
            : AnyView(view))
        box.dismiss = { [weak self] in self?.dismiss(animated: true) }
    }

    /// One request's conversation; whoever made the conversation disposes it.
    ///
    /// - Parameters:
    ///   - embedsNavigation: wraps the screen in a navigation view with a close button (for
    ///     presenting); false when pushing onto the app's own navigation controller.
    ///   - title, filesAllowed, pickFile, onControl, openURL: as `StaffConversationView`'s.
    public init(conversation: StaffConversation, title: String? = nil, embedsNavigation: Bool = true, filesAllowed: Bool = true,
                pickFile: (() async -> HelpPickedFile?)? = nil, onControl: ((HelpJSON) async -> Void)? = nil,
                openURL: ((URL) -> Void)? = nil) {
        let view = StaffConversationView(conversation: conversation, title: title, filesAllowed: filesAllowed, pickFile: pickFile,
                                         onControl: onControl, openURL: openURL)
        let box = DismissBox()
        super.init(rootView: embedsNavigation ? AnyView(NavigationView { StaffClosable(view: view, box: box) }.navigationViewStyle(.stack))
            : AnyView(view))
        box.dismiss = { [weak self] in self?.dismiss(animated: true) }
    }

    @available(*, unavailable)
    @MainActor required dynamic init?(coder aDecoder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }
}

struct StaffClosable<Content: View>: View {
    let view: Content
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
