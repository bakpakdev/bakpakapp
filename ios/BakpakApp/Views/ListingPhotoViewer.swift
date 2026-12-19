import SwiftUI
import UIKit

/// Full-screen listing photos: swipe between them, pinch or double-tap to zoom.
struct ListingPhotoViewer: View {
    let urls: [String]
    @State var index: Int
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()

            TabView(selection: $index) {
                ForEach(Array(urls.enumerated()), id: \.offset) { idx, url in
                    ZoomablePhoto(url: url)
                        .ignoresSafeArea()
                        .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: urls.count > 1 ? .always : .never))
            .ignoresSafeArea()

            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(Color.white.opacity(0.18)))
            }
            .buttonStyle(.plain)
            .padding(.trailing, 18)
            .padding(.top, 8)
            .accessibilityLabel("Close photos")
        }
        .statusBarHidden()
    }
}

/// One photo in a UIScrollView so pinch, pan and double-tap zoom feel native.
private struct ZoomablePhoto: UIViewRepresentable {
    let url: String

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.delegate = context.coordinator
        scroll.minimumZoomScale = 1
        scroll.maximumZoomScale = 4
        scroll.bouncesZoom = true
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.backgroundColor = .black

        let imageView = UIImageView()
        imageView.contentMode = .scaleAspectFit
        imageView.isUserInteractionEnabled = true
        scroll.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.scroll = scroll

        let doubleTap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.doubleTapped(_:)))
        doubleTap.numberOfTapsRequired = 2
        scroll.addGestureRecognizer(doubleTap)

        context.coordinator.load(url)
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.layout()
    }

    final class Coordinator: NSObject, UIScrollViewDelegate {
        weak var imageView: UIImageView?
        weak var scroll: UIScrollView?
        private var loadedURL: String?

        func load(_ url: String) {
            guard url != loadedURL else { return }
            loadedURL = url
            imageView?.image = ListingImageLoader.cached(url, pixels: ListingImageLoader.zoomPixels)
            Task { @MainActor [weak self] in
                guard let image = await ListingImageLoader.shared.image(url, pixels: ListingImageLoader.zoomPixels) else { return }
                self?.imageView?.image = image
                self?.layout()
            }
        }

        func layout() {
            guard let scroll, let imageView else { return }
            guard scroll.zoomScale == 1 else { return }
            imageView.frame = scroll.bounds
            scroll.contentSize = scroll.bounds.size
        }

        func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }

        @objc func doubleTapped(_ tap: UITapGestureRecognizer) {
            guard let scroll else { return }
            if scroll.zoomScale > 1 {
                scroll.setZoomScale(1, animated: true)
            } else {
                let point = tap.location(in: imageView)
                let size = CGSize(width: scroll.bounds.width / 2.5, height: scroll.bounds.height / 2.5)
                scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: true)
            }
        }
    }
}

/// Pinch a photo to zoom it in place; it follows both fingers and springs back on release.
/// `controls` sit over the bottom of the photo and hide while it is zoomed.
struct PinchZoomPhoto<Photo: View, Controls: View>: View {
    @ViewBuilder let photo: () -> Photo
    @ViewBuilder let controls: () -> Controls
    @State private var zoom = PinchZoom()

    var body: some View {
        photo()
            .scaleEffect(zoom.scale, anchor: zoom.anchor)
            .offset(zoom.offset)
            .overlay(PinchTracker(zoom: $zoom).allowsHitTesting(false))
            .overlay(alignment: .bottom) {
                controls()
                    .opacity(zoom.isActive ? 0 : 1)
                    .allowsHitTesting(!zoom.isActive)
                    .animation(.easeOut(duration: 0.15), value: zoom.isActive)
            }
    }
}

private struct PinchZoom: Equatable {
    var scale: CGFloat = 1
    var anchor: UnitPoint = .center
    var offset: CGSize = .zero
    var isActive = false
}

/// Puts a pinch recognizer on the page's scroll view, so taps, photo swipes and scrolling keep working.
private struct PinchTracker: UIViewRepresentable {
    @Binding var zoom: PinchZoom

    func makeUIView(context: Context) -> TrackerView {
        let view = TrackerView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: TrackerView, context: Context) {
        view.onChange = { zoom = $0 }
        view.onEnd = {
            withAnimation(.spring(response: 0.32, dampingFraction: 0.86)) {
                zoom.scale = 1
                zoom.offset = .zero
                zoom.isActive = false
            }
        }
    }

    final class TrackerView: UIView, UIGestureRecognizerDelegate {
        var onChange: ((PinchZoom) -> Void)?
        var onEnd: (() -> Void)?
        private lazy var pinch: UIPinchGestureRecognizer = {
            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:)))
            pinch.delegate = self
            return pinch
        }()
        private var start = CGPoint.zero
        private var touchCount = 0
        private var lastOffset = CGSize.zero
        private var pausedPans: [UIGestureRecognizer] = []

        override func didMoveToWindow() {
            super.didMoveToWindow()
            pinch.view?.removeGestureRecognizer(pinch)
            resumePans()
            guard window != nil else { return }
            var ancestor = superview
            while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
            ancestor?.addGestureRecognizer(pinch)
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
            bounds.contains(touch.location(in: self))
        }

        func gestureRecognizer(_ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
            true
        }

        @objc private func pinched(_ pinch: UIPinchGestureRecognizer) {
            switch pinch.state {
            case .began:
                start = pinch.location(in: self)
                touchCount = pinch.numberOfTouches
                lastOffset = .zero
                pausePans(around: pinch)
                report(pinch)
            case .changed:
                let point = pinch.location(in: self)
                if pinch.numberOfTouches != touchCount {
                    // Lifting a finger moves the midpoint; shift the start so the photo doesn't jump.
                    start = CGPoint(x: point.x - lastOffset.width, y: point.y - lastOffset.height)
                    touchCount = pinch.numberOfTouches
                }
                report(pinch)
            case .ended, .cancelled, .failed:
                resumePans()
                onEnd?()
            default:
                break
            }
        }

        private var anchor = UnitPoint.center

        private func report(_ pinch: UIPinchGestureRecognizer) {
            guard bounds.width > 0, bounds.height > 0 else { return }
            let point = pinch.location(in: self)
            if pinch.state == .began {
                anchor = UnitPoint(x: start.x / bounds.width, y: start.y / bounds.height)
            }
            lastOffset = CGSize(width: point.x - start.x, height: point.y - start.y)
            onChange?(PinchZoom(scale: min(max(pinch.scale, 1), 4), anchor: anchor, offset: lastOffset, isActive: true))
        }

        /// Stops the page and the photo pager from scrolling while two fingers hold the photo.
        private func pausePans(around pinch: UIPinchGestureRecognizer) {
            guard let root = pinch.view else { return }
            var view = root.hitTest(pinch.location(in: root), with: nil)
            while let current = view {
                if let scroll = current as? UIScrollView, scroll.panGestureRecognizer.isEnabled {
                    scroll.panGestureRecognizer.isEnabled = false
                    pausedPans.append(scroll.panGestureRecognizer)
                }
                if current === root { break }
                view = current.superview
            }
        }

        private func resumePans() {
            pausedPans.forEach { $0.isEnabled = true }
            pausedPans = []
        }
    }
}
