// The visitor's shared picture at the staff member's device: dragged and zoomed with the Move
// tool; a touch points or marks with the others. The pictures are drawn by the system's decoder
// (`SystemStaffScreenView`) on its layer.
// Licensed under the Superroute SDK License (LICENSE at the repository root).

#if os(iOS)
import AVFoundation
import SwiftUI
import UIKit

/// The shared picture of a conversation with this person's marks over it.
public struct StaffScreenPicture: View {
    @ObservedObject var conversation: StaffConversation
    @ObservedObject var screen: StaffScreenState

    /// "move", "point", "circle" or "arrow".
    let tool: String
    @Environment(\.locale) private var locale

    public init(conversation: StaffConversation, tool: String) {
        self.conversation = conversation
        screen = conversation.screen
        self.tool = tool
    }

    public var body: some View {
        if conversation.screenCannotShow {
            Text(HelpStrings(locale: locale).t("staff.screen_cannot_show"))
                .foregroundColor(.white).multilineTextAlignment(.center).padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let surface = screen.surface, let size = screen.size,
                  let layer = (conversation.view as? SystemStaffScreenView)?.layer(for: surface) {
            StaffPictureSurface(layer: layer, size: size, marks: screen.marks, tool: tool,
                                onPoint: { x, y in conversation.point(x, y) },
                                onMark: { kind, x, y in conversation.mark(kind, x, y) })
                .accessibilityIdentifier("staff-screen-picture")
        } else {
            ProgressView().tint(.white).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct StaffPictureSurface: UIViewRepresentable {
    let layer: AVSampleBufferDisplayLayer
    let size: StaffScreenSize
    let marks: [HelpMark]
    let tool: String
    let onPoint: (Double, Double) -> Void
    let onMark: (String, Double, Double) -> Void

    func makeUIView(context: Context) -> StaffPictureScroll {
        StaffPictureScroll()
    }

    func updateUIView(_ view: StaffPictureScroll, context: Context) {
        view.content.onPoint = onPoint
        view.content.onMark = onMark
        view.show(layer: layer, size: size, marks: marks, tool: tool)
    }
}

/// The picture in a scroll view: zoomed from 1 to 6 and dragged while the tool is Move.
final class StaffPictureScroll: UIScrollView, UIScrollViewDelegate {
    private let holder = UIView()
    let content = StaffPictureContent()
    private var pictureSize = CGSize(width: 1, height: 1)
    private var laidOut = CGSize.zero

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        minimumZoomScale = 1
        maximumZoomScale = 6
        bouncesZoom = false
        showsVerticalScrollIndicator = false
        showsHorizontalScrollIndicator = false
        delaysContentTouches = false
        contentInsetAdjustmentBehavior = .never
        backgroundColor = .clear
        addSubview(holder)
        holder.addSubview(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    func show(layer: AVSampleBufferDisplayLayer, size: StaffScreenSize, marks: [HelpMark], tool: String) {
        let next = CGSize(width: max(size.width, 1), height: max(size.height, 1))
        if next != pictureSize {
            pictureSize = next
            laidOut = .zero
            setNeedsLayout()
        }
        let moving = tool == "move"
        isScrollEnabled = moving
        pinchGestureRecognizer?.isEnabled = moving
        content.isUserInteractionEnabled = !moving
        content.tool = tool
        content.show(layer)
        content.marks = marks
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { holder }

    override func layoutSubviews() {
        super.layoutSubviews()
        if bounds.size == laidOut || bounds.width <= 0 || bounds.height <= 0 { return }
        laidOut = bounds.size
        // A new size of the view or the picture starts from the whole picture again.
        zoomScale = 1
        holder.frame = CGRect(origin: .zero, size: bounds.size)
        contentSize = bounds.size
        contentOffset = .zero
        let scale = min(bounds.width / pictureSize.width, bounds.height / pictureSize.height)
        let w = pictureSize.width * scale
        let h = pictureSize.height * scale
        content.frame = CGRect(x: (bounds.width - w) / 2, y: (bounds.height - h) / 2, width: w, height: h)
    }
}

/// The picture's own area: the decoder's layer, the marks over it, and the touches on it.
final class StaffPictureContent: UIView {
    var onPoint: ((Double, Double) -> Void)?
    var onMark: ((String, Double, Double) -> Void)?
    var tool = "point"
    private weak var shown: AVSampleBufferDisplayLayer?
    private let drawn = CAShapeLayer()

    var marks: [HelpMark] = [] {
        didSet { if marks != oldValue { draw() } }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        isMultipleTouchEnabled = false
        drawn.fillColor = nil
        drawn.strokeColor = UIColor(red: 0xFD / 255, green: 0x7E / 255, blue: 0x14 / 255, alpha: 1).cgColor
        drawn.lineWidth = 3
        drawn.lineCap = .round
        layer.addSublayer(drawn)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// Puts the decoder's layer under the marks (it may have been shown elsewhere before).
    func show(_ picture: AVSampleBufferDisplayLayer) {
        if shown === picture && picture.superlayer === layer { return }
        shown?.removeFromSuperlayer()
        shown = picture
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        picture.videoGravity = .resize
        picture.frame = bounds
        layer.insertSublayer(picture, below: drawn)
        CATransaction.commit()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shown?.frame = bounds
        drawn.frame = bounds
        CATransaction.commit()
        draw()
    }

    private func draw() {
        let path = UIBezierPath()
        for m in marks {
            let at = CGPoint(x: m.x * bounds.width, y: m.y * bounds.height)
            if m.kind == "arrow" {
                path.move(to: CGPoint(x: at.x - 36, y: at.y + 36))
                path.addLine(to: at)
                path.addLine(to: CGPoint(x: at.x - 14, y: at.y + 2))
                path.move(to: at)
                path.addLine(to: CGPoint(x: at.x - 2, y: at.y + 14))
            } else {
                path.append(UIBezierPath(arcCenter: at, radius: 22, startAngle: 0, endAngle: 2 * .pi, clockwise: true))
            }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        drawn.path = path.cgPath
        CATransaction.commit()
    }

    private func touch(_ touches: Set<UITouch>, down: Bool) {
        guard let t = touches.first, bounds.width > 0, bounds.height > 0 else { return }
        let at = t.location(in: self)
        let x = Double(min(max(at.x / bounds.width, 0), 1))
        let y = Double(min(max(at.y / bounds.height, 0), 1))
        switch tool {
        case "point": onPoint?(x, y)
        case "circle", "arrow": if down { onMark?(tool, x, y) }
        default: break
        }
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        touch(touches, down: true)
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        touch(touches, down: false)
    }
}
#endif
