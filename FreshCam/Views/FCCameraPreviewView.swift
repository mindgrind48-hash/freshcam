import SwiftUI
import AVFoundation

public struct FCCameraPreviewView: UIViewRepresentable {
    public let camera: FCCameraEngine
    public let onTapFocus: (CGPoint, CGPoint) -> Void

    public init(camera: FCCameraEngine, onTapFocus: @escaping (CGPoint, CGPoint) -> Void) {
        self.camera = camera
        self.onTapFocus = onTapFocus
    }

    public func makeUIView(context: Context) -> FCPreviewContainerView {
        let view = FCPreviewContainerView()
        view.previewLayer.session = camera.session
        view.previewLayer.videoGravity = .resizeAspectFill
        camera.attachedPreviewLayer = view.previewLayer

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap(_:)))
        view.addGestureRecognizer(tap)
        return view
    }

    public func updateUIView(_ uiView: FCPreviewContainerView, context: Context) {
        if uiView.previewLayer.session !== camera.session {
            uiView.previewLayer.session = camera.session
        }
        if camera.attachedPreviewLayer !== uiView.previewLayer {
            camera.attachedPreviewLayer = uiView.previewLayer
        }
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(onTapFocus: onTapFocus)
    }

    public final class Coordinator: NSObject {
        private let onTapFocus: (CGPoint, CGPoint) -> Void
        init(onTapFocus: @escaping (CGPoint, CGPoint) -> Void) {
            self.onTapFocus = onTapFocus
        }

        @MainActor @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view as? FCPreviewContainerView else { return }
            let pt = gesture.location(in: view)
            let devPt = view.previewLayer.captureDevicePointConverted(fromLayerPoint: pt)
            onTapFocus(pt, devPt)
        }
    }
}

public final class FCPreviewContainerView: UIView {
    public override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    public var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
}
