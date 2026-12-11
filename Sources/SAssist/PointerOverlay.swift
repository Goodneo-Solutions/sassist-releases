// The staff's pointer and marks over the whole app while its screens are shared: a window of its
// own above the app's, which takes no touch, so it also lies over sheets and alerts. It is shown
// when sharing starts and hidden when it stops; the app does nothing for it.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import SwiftUI
import UIKit

/// The pointer and marks of the conversation whose screen is shared now; draws nothing otherwise.
public struct HelpPointerOverlay: View {
    @ObservedObject private var sharing = HelpSharing.shared

    public init() {}

    public var body: some View {
        if let conversation = sharing.conversation {
            HelpPointerCanvas(state: conversation.pointerState)
        }
    }
}

struct HelpPointerCanvas: View {
    @ObservedObject var state: HelpPointerState

    var body: some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                let stroke = StrokeStyle(lineWidth: 4, lineCap: .round)
                for m in state.marks {
                    let at = CGPoint(x: m.x * size.width, y: m.y * size.height)
                    var path = Path()
                    if m.kind == "arrow" {
                        path.move(to: CGPoint(x: at.x - 40, y: at.y + 40))
                        path.addLine(to: at)
                        path.move(to: at)
                        path.addLine(to: CGPoint(x: at.x - 16, y: at.y + 2))
                        path.move(to: at)
                        path.addLine(to: CGPoint(x: at.x - 2, y: at.y + 16))
                    } else {
                        path.addEllipse(in: CGRect(x: at.x - 28, y: at.y - 28, width: 56, height: 56))
                    }
                    context.stroke(path, with: .color(helpOrange), style: stroke)
                }
                if let p = state.pointer {
                    let at = CGPoint(x: p.x * size.width, y: p.y * size.height)
                    let dot = Path(ellipseIn: CGRect(x: at.x - 10, y: at.y - 10, width: 20, height: 20))
                    context.fill(dot, with: .color(helpOrange.opacity(0.85)))
                    context.stroke(dot, with: .color(.white), lineWidth: 2)
                }
            }
            GeometryReader { geo in
                if let p = state.pointer, let by = p.by, !by.isEmpty {
                    Text(by)
                        .font(.system(size: 12))
                        .foregroundColor(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 3)
                        .background(helpOrange)
                        .frame(maxWidth: 200, alignment: .leading)
                        .fixedSize()
                        .offset(x: p.x * geo.size.width + 12, y: p.y * geo.size.height + 10)
                }
            }
        }
        .allowsHitTesting(false)
        .ignoresSafeArea()
    }
}

/// The window the overlay is drawn in.
@MainActor
enum HelpPointerWindow {
    private static var window: UIWindow?

    static func show() {
        if let window {
            window.isHidden = false
            return
        }
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }
        let w = UIWindow(windowScene: scene)
        let host = UIHostingController(rootView: HelpPointerOverlay())
        host.view.backgroundColor = .clear
        w.rootViewController = host
        w.backgroundColor = .clear
        w.windowLevel = .alert + 1
        w.isUserInteractionEnabled = false
        w.isHidden = false
        window = w
    }

    static func hide() {
        window?.isHidden = true
    }
}
#endif
