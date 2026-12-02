import SwiftUI
import AVFoundation
import CoreVideo
import Vision
import Network
import CoreMotion

struct ContentView: View {
    @StateObject private var tracker = MouseTracker()
    @State private var ipAddress: String = "172.20.10.2"
    @State private var sensitivity: Double = 1.5
    @State private var flashlightEnabled: Bool = true

    var body: some View {
        VStack(spacing: 16) {
            Text("OptiMouse")
                .font(.title2.bold())

            // Target IP Input, Flashlight Toggle & Speed Slider
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    TextField("PC IPv4 Address", text: $ipAddress)
                        .textFieldStyle(.roundedBorder)
                        .keyboardType(.decimalPad)

                    Button("Use IP") {
                        tracker.connect(host: ipAddress, port: 5005)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.blue)
                }

                Toggle("Rear Flashlight", isOn: $flashlightEnabled)
                    .onChange(of: flashlightEnabled) {
                        tracker.setTorchEnabled(flashlightEnabled)
                    }

                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("Speed")
                        Spacer()
                        Text(String(format: "%.2fx", sensitivity))
                            .monospacedDigit()
                    }
                    .font(.subheadline)

                    Slider(value: $sensitivity, in: 0.5...4.0, step: 0.05)
                        .onChange(of: sensitivity) {
                            tracker.sensitivity = sensitivity
                        }
                }
            }
            .padding(.horizontal)

            // Mouse Click Buttons
            HStack(spacing: 14) {
                Button(action: { tracker.sendPacket("CLICK:LEFT") }) {
                    Text("LEFT CLICK")
                        .font(.headline)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.blue.opacity(0.2))
                        .cornerRadius(14)
                }

                Button(action: { tracker.sendPacket("CLICK:RIGHT") }) {
                    Text("RIGHT CLICK")
                        .font(.headline)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.orange.opacity(0.2))
                        .cornerRadius(14)
                }
            }
            .padding(.horizontal)

            // Status Bar
            Text(tracker.statusText)
                .font(.footnote.bold())
                .foregroundColor(tracker.statusColor)
                .padding(.bottom, 8)
        }
        .padding(.top, 12)
        .onAppear {
            tracker.sensitivity = sensitivity
            tracker.setTorchEnabled(flashlightEnabled)
            tracker.start(host: ipAddress, port: 5005)
        }
        .onDisappear {
            tracker.stop()
        }
    }
}

final class MouseTracker: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var statusText: String = "Starting..."
    @Published var statusColor: Color = .yellow

    var sensitivity: Double = 1.5

    private let captureSession = AVCaptureSession()
    private let videoQueue = DispatchQueue(label: "optimouse.video.queue")
    private let networkQueue = DispatchQueue(label: "optimouse.network.queue")
    private let motionManager = CMMotionManager()
    private let sequenceHandler = VNSequenceRequestHandler()

    private var connection: NWConnection?
    private var previousPixelBuffer: CVPixelBuffer?
    private var isLifted: Bool = false
    private var isConnected: Bool = false
    private var isTorchEnabled: Bool = true
    private var activeTarget: String = ""

    // Smoothing & sub-pixel accumulators for fluid CAD motion
    private var smoothX: Double = 0
    private var smoothY: Double = 0
    private var accumX: Double = 0
    private var accumY: Double = 0

    func start(host: String, port: UInt16) {
        setupMotion()
        setupCamera()
        connect(host: host, port: port)
    }

    func stop() {
        motionManager.stopDeviceMotionUpdates()
        if captureSession.isRunning {
            captureSession.stopRunning()
        }
        applyTorch(on: false)
        connection?.cancel()
    }

    func setTorchEnabled(_ enabled: Bool) {
        isTorchEnabled = enabled
        applyTorch(on: enabled && captureSession.isRunning)
    }

    func connect(host: String, port: UInt16) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, let nwPort = NWEndpoint.Port(rawValue: port) else {
            updateStatus("Invalid IP or Port", color: .red)
            return
        }

        connection?.cancel()
        isConnected = false
        activeTarget = "\(trimmedHost):\(port) (IP-UDP)"
        updateStatus("Waiting (\(activeTarget))", color: .yellow)

        let nwHost = NWEndpoint.Host(trimmedHost)
        let newConnection = NWConnection(host: nwHost, port: nwPort, using: .udp)

        newConnection.stateUpdateHandler = { [weak self] state in
            guard let self = self else { return }
            switch state {
            case .ready:
                self.isConnected = true
                if !self.isLifted {
                    self.updateStatus("Connected (\(self.activeTarget))", color: .green)
                }
            case .waiting(let error):
                self.isConnected = false
                self.updateStatus("Waiting: \(error.localizedDescription)", color: .yellow)
            case .failed(let error):
                self.isConnected = false
                self.updateStatus("Failed: \(error.localizedDescription)", color: .red)
            default:
                break
            }
        }

        connection = newConnection
        newConnection.start(queue: networkQueue)
    }

    func sendPacket(_ message: String) {
        guard let connection = connection, isConnected else { return }
        let payload = (message + "\n").data(using: .utf8) ?? Data()
        connection.send(content: payload, completion: .contentProcessed { _ in })
    }

    private func setupMotion() {
        guard motionManager.isDeviceMotionAvailable else { return }
        motionManager.deviceMotionUpdateInterval = 1.0 / 60.0
        motionManager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self = self, let m = motion else { return }
            let g = m.gravity
            let totalG = sqrt(g.x * g.x + g.y * g.y + g.z * g.z)

            // Tuned so sliding at 1/4"-1/2" clearance doesn't false-trigger lift pause
            let liftedNow = abs(totalG - 1.0) > 0.50 || g.z > -0.65

            if liftedNow != self.isLifted {
                self.isLifted = liftedNow
                if liftedNow {
                    self.smoothX = 0
                    self.smoothY = 0
                    self.accumX = 0
                    self.accumY = 0
                    self.previousPixelBuffer = nil
                    self.updateStatus("PAUSED (PHONE LIFTED)", color: .orange)
                } else if self.isConnected {
                    self.updateStatus("Connected (\(self.activeTarget))", color: .green)
                }
            }
        }
    }

    private func setupCamera() {
        guard captureSession.inputs.isEmpty else {
            if !captureSession.isRunning {
                videoQueue.async {
                    self.captureSession.startRunning()
                    DispatchQueue.main.async {
                        self.applyTorch(on: self.isTorchEnabled)
                    }
                }
            }
            return
        }

        captureSession.beginConfiguration()
        captureSession.sessionPreset = .vga640x480

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              let input = try? AVCaptureDeviceInput(device: camera),
              captureSession.canAddInput(input) else {
            captureSession.commitConfiguration()
            updateStatus("Camera Unavailable", color: .red)
            return
        }

        captureSession.addInput(input)

        if (try? camera.lockForConfiguration()) != nil {
            if camera.isFocusModeSupported(.continuousAutoFocus) {
                camera.focusMode = .continuousAutoFocus
            }
            if camera.isExposureModeSupported(.continuousAutoExposure) {
                camera.exposureMode = .continuousAutoExposure
            }
            camera.unlockForConfiguration()
        }

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelBufferPixelFormatType_32BGRA
        ]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: videoQueue)

        if captureSession.canAddOutput(output) {
            captureSession.addOutput(output)
        }

        captureSession.commitConfiguration()

        videoQueue.async {
            self.captureSession.startRunning()
            DispatchQueue.main.async {
                self.applyTorch(on: self.isTorchEnabled)
            }
        }
    }

    private func applyTorch(on: Bool) {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
              device.hasTorch else { return }
        if (try? device.lockForConfiguration()) != nil {
            if on {
                try? device.setTorchModeOn(level: 0.15)
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard isConnected, !isLifted,
              let currentBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            previousPixelBuffer = nil
            return
        }

        guard let prevBuffer = previousPixelBuffer else {
            previousPixelBuffer = currentBuffer
            return
        }

        let request = VNTranslationalImageRegistrationRequest(targetedCVPixelBuffer: currentBuffer)
        do {
            try sequenceHandler.perform([request], on: prevBuffer)
            previousPixelBuffer = currentBuffer

            guard let observation = request.results?.first as? VNImageTranslationAlignmentObservation else {
                return
            }

            let rawX = -Double(observation.alignmentTransform.ty)
            let rawY = -Double(observation.alignmentTransform.tx)

            let alpha = 0.35
            smoothX = alpha * rawX + (1.0 - alpha) * smoothX
            smoothY = alpha * rawY + (1.0 - alpha) * smoothY

            let deadzone = 0.15
            let filteredX = abs(smoothX) < deadzone ? 0 : smoothX
            let filteredY = abs(smoothY) < deadzone ? 0 : smoothY

            accumX += filteredX * sensitivity
            accumY += filteredY * sensitivity

            let dx = Int(accumX.rounded(.towardZero))
            let dy = Int(accumY.rounded(.towardZero))

            if dx != 0 || dy != 0 {
                accumX -= Double(dx)
                accumY -= Double(dy)
                sendPacket("MOVE:\(dx),\(dy)")
            }
        } catch {
            previousPixelBuffer = currentBuffer
        }
    }

    private func updateStatus(_ text: String, color: Color) {
        DispatchQueue.main.async {
            self.statusText = text
            self.statusColor = color
        }
    }
}
