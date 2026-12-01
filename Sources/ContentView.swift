import SwiftUI
import AVFoundation
import CoreMotion
import Vision
import Network

@main
struct OptiMouseApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}

final class MouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var isConnected = false
    @Published var isLifted = false
    @Published var sensitivity: Double = 2.5
    @Published var computerIP: String = "10.140.93.70"
    @Published var statusText = "Starting camera..."

    private let port: UInt16 = 5005
    private var connection: NWConnection?
    private let captureSession = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "optimouse.video.queue")
    private var previousPixelBuffer: CVPixelBuffer?
    private let motionManager = CMMotionManager()

    override init() {
        super.init()
        setupUDP()
        setupMotion()
        setupCamera()
    }

    func reconnectUDP() {
        connection?.cancel()
        setupUDP()
    }

    private func setupUDP() {
        let trimmedIP = computerIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let host = NWEndpoint.Host(trimmedIP)
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        let conn = NWConnection(host: host, port: nwPort, using: .udp)
        conn.stateUpdateHandler = { [weak self] state in
            DispatchQueue.main.async {
                self?.isConnected = (state == .ready)
                if state == .ready {
                    self?.statusText = "Tracking -> \(trimmedIP):\(self?.port ?? 5005)"
                }
            }
        }
        conn.start(queue: .global(qos: .userInteractive))
        self.connection = conn
    }

    func sendPacket(_ message: String) {
        guard let data = message.data(using: .utf8) else { return }
        connection?.send(content: data, completion: .contentProcessed { _ in })
    }

    private func setupMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self = self, let m = motion else { return }
            let totalG = sqrt(
                pow(m.gravity.x + m.userAcceleration.x, 2) +
                pow(m.gravity.y + m.userAcceleration.y, 2) +
                pow(m.gravity.z + m.userAcceleration.z, 2)
            )
            let liftedNow = abs(totalG - 1.0) > 0.35 || m.gravity.z > -0.75
            if self.isLifted != liftedNow {
                self.isLifted = liftedNow
            }
        }
    }

    private func setupCamera() {
        videoQueue.async { [weak self] in
            guard let self = self else { return }
            self.captureSession.beginConfiguration()
            self.captureSession.sessionPreset = .vga640x480

            let device = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)

            guard let camera = device,
                  let input = try? AVCaptureDeviceInput(device: camera),
                  self.captureSession.canAddInput(input) else {
                DispatchQueue.main.async { self.statusText = "Camera unavailable" }
                return
            }

            self.captureSession.addInput(input)

            try? camera.lockForConfiguration()
            if camera.isFocusModeSupported(.locked) {
                camera.setFocusModeLocked(lensPosition: 0.0, completionHandler: nil)
            }
            if camera.hasTorch {
                try? camera.setTorchModeOn(level: 0.08)
            }
            camera.unlockForConfiguration()

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: self.videoQueue)
            if self.captureSession.canAddOutput(output) {
                self.captureSession.addOutput(output)
            }

            self.captureSession.commitConfiguration()
            self.captureSession.startRunning()
            DispatchQueue.main.async {
                self.statusText = "Tracking -> \(self.computerIP):\(self.port)"
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let currentBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        defer { previousPixelBuffer = currentBuffer }
        guard let prevBuffer = previousPixelBuffer, !isLifted else { return }

        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: currentBuffer)
        let handler = VNImageRequestHandler(cvPixelBuffer: prevBuffer, options: [:])
        try? handler.perform([request])

        if let observation = request.results?.first as? VNImageTranslationAlignmentObservation {
            let tx = Double(observation.alignmentTransform.tx)
            let ty = Double(observation.alignmentTransform.ty)
            if abs(tx) > 0.3 || abs(ty) > 0.3 {
                let dx = Int((-tx * sensitivity).rounded())
                let dy = Int((ty * sensitivity).rounded())
                if dx != 0 || dy != 0 {
                    sendPacket("MOVE:\(dx),\(dy)")
                }
            }
        }
    }
}

struct ContentView: View {
    @StateObject private var tracker = MouseTracker()
    @State private var lastScrollY: CGFloat? = nil
    private let haptic = UIImpactFeedbackGenerator(style: .light)

    var body: some View {
        GeometryReader { geo in
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Button(action: {
                        haptic.impactOccurred()
                        tracker.sendPacket("CLICK:LEFT")
                    }) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color.blue.opacity(0.18))
                                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.blue, lineWidth: 2))
                            Text("LEFT CLICK")
                                .font(.headline)
                                .foregroundColor(.white)
                        }
                    }

                    RoundedRectangle(cornerRadius: 14)
                        .fill(Color.purple.opacity(0.22))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.purple, lineWidth: 2))
                        .overlay(
                            VStack(spacing: 6) {
                                Image(systemName: "arrow.up.arrow.down")
                                Text("SCROLL")
                                    .font(.caption2.bold())
                            }
                            .foregroundColor(.white)
                        )
                        .frame(width: geo.size.width * 0.18)
                        .gesture(
                            DragGesture(minimumDistance: 2)
                                .onChanged { value in
                                    let currentY = value.location.y
                                    if let prevY = lastScrollY {
                                        let delta = Int((prevY - currentY) * 1.5)
                                        if abs(delta) >= 2 {
                                            haptic.impactOccurred(intensity: 0.5)
                                            tracker.sendPacket("SCROLL:\(delta)")
                                            lastScrollY = currentY
                                        }
                                    } else {
                                        lastScrollY = currentY
                                    }
                                }
                                .onEnded { _ in lastScrollY = nil }
                        )

                    Button(action: {
                        haptic.impactOccurred()
                        tracker.sendPacket("CLICK:RIGHT")
                    }) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 18)
                                .fill(Color.teal.opacity(0.18))
                                .overlay(RoundedRectangle(cornerRadius: 18).stroke(Color.teal, lineWidth: 2))
                            Text("RIGHT CLICK")
                                .font(.headline)
                                .foregroundColor(.white)
                        }
                    }
                }
                .frame(height: geo.size.height * 0.58)

                VStack(spacing: 8) {
                    HStack {
                        Text("PC IP:")
                            .font(.caption.bold())
                            .foregroundColor(.gray)
                        TextField("10.140.93.70", text: $tracker.computerIP)
                            .textFieldStyle(.roundedBorder)
                            .keyboardType(.decimalPad)
                            .font(.footnote.monospaced())
                        Button("Set") {
                            tracker.reconnectUDP()
                        }
                        .buttonStyle(.borderedProminent)
                        .font(.caption.bold())
                    }
                    .padding(.horizontal)

                    Text(tracker.isLifted ? "PAUSED (PHONE LIFTED)" : tracker.statusText)
                        .font(.footnote.monospaced())
                        .foregroundColor(tracker.isLifted ? .orange : .green)

                    HStack {
                        Text("Speed")
                            .font(.caption)
                            .foregroundColor(.gray)
                        Slider(value: $tracker.sensitivity, in: 0.5...6.0)
                    }
                    .padding(.horizontal)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Color.white.opacity(0.05))
                .cornerRadius(18)
            }
            .padding(10)
            .background(Color.black.ignoresSafeArea())
        }
    }
}
