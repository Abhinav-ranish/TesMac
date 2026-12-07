import SwiftUI
import AppKit
import CoreGraphics

@main
struct TesMacApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        MenuBarExtra {
            MenuView(model: model)
        } label: {
            Image(systemName: model.viewers > 0 ? "car.fill" : "car")
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppModel: ObservableObject {
    @Published var status = "Starting"
    @Published var viewers = 0
    @Published var port: UInt16 = 0
    @Published var pin: String
    @Published var addresses: [LANAddress] = []
    @Published var quality: Quality = .motion
    @Published var textSize: TextSize = .normal
    @Published var screenRecordingOK = CGPreflightScreenCaptureAccess()
    @Published var inputOK = InputInjector.hasPermission
    @Published var carAddressOK = NetworkInfo.carAddressInstalled
    @Published var message: String?

    let engine: Engine
    private var refresh: Timer?

    init() {
        let saved = UserDefaults.standard.string(forKey: "pin")
        let pin = saved ?? String(format: "%04d", Int.random(in: 0...9999))
        UserDefaults.standard.set(pin, forKey: "pin")
        self.pin = pin
        engine = Engine(webRoot: AppModel.webRoot(), pin: pin)
        engine.onStatus = { [weak self] s in self?.status = s }
        engine.onViewers = { [weak self] n in self?.viewers = n }
        engine.onPort = { [weak self] p in self?.port = p; self?.status = "Waiting for the car" }
        engine.onQuality = { [weak self] q in self?.quality = q }
        engine.onTextSize = { [weak self] t in self?.textSize = t }
        engine.start()

        if !screenRecordingOK { _ = CGRequestScreenCaptureAccess() }
        if !inputOK { InputInjector.requestPermission() }
        refreshNetwork()
        refresh = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshNetwork() }
        }
    }

    /// web/ is copied into Contents/Resources by build.sh; `swift run` falls back to the repo folder.
    static func webRoot() -> URL {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("web"),
           FileManager.default.fileExists(atPath: res.appendingPathComponent("index.html").path) {
            return res
        }
        var dir = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().deletingLastPathComponent()
        for _ in 0..<6 {
            let candidate = dir.appendingPathComponent("web")
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent("index.html").path) {
                return candidate
            }
            dir = dir.deletingLastPathComponent()
        }
        return URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("web")
    }

    func refreshNetwork() {
        addresses = NetworkInfo.ipv4Addresses()
        screenRecordingOK = CGPreflightScreenCaptureAccess()
        inputOK = InputInjector.hasPermission
        carAddressOK = NetworkInfo.carAddressInstalled
    }

    /// Addresses to type in the car, best first.
    var carURLs: [CarURL] {
        guard port != 0 else { return [] }
        var out: [CarURL] = []
        if carAddressOK { out.append(CarURL(label: "Mac Wi-Fi mode", url: NetworkInfo.url(NetworkInfo.carAddress, port: port))) }
        for a in addresses where a.ip != NetworkInfo.carAddress {
            out.append(CarURL(label: "\(a.interface) direct", url: NetworkInfo.url(a.ip, port: port)))
            out.append(CarURL(label: "\(a.interface) via DNS", url: NetworkInfo.url(NetworkInfo.sslipHost(a.ip), port: port)))
        }
        return out
    }

    func newPIN() {
        pin = String(format: "%04d", Int.random(in: 0...9999))
        UserDefaults.standard.set(pin, forKey: "pin")
        let p = pin
        let server = engine.server
        server.queue.async { server.pin = p }
    }

    func installCarAddress() {
        message = NetworkInfo.installCarAddress()
        refreshNetwork()
    }
}

struct CarURL: Identifiable {
    let label: String
    let url: String
    var id: String { url }
}

struct MenuView: View {
    @ObservedObject var model: AppModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("TesMac").font(.headline)
                Spacer()
                Text(model.viewers > 0 ? "\(model.viewers) car connected" : "No car")
                    .foregroundStyle(.secondary)
            }
            Text(model.status).font(.callout).foregroundStyle(.secondary)

            GroupBox("In the car, open one of these") {
                VStack(alignment: .leading, spacing: 6) {
                    if model.carURLs.isEmpty {
                        Text("Join the same hotspot or Wi-Fi as the car.").foregroundStyle(.secondary)
                    }
                    ForEach(model.carURLs) { item in
                        HStack {
                            Text(item.url).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                            Spacer()
                            Text(item.label).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    HStack {
                        Text("PIN").foregroundStyle(.secondary)
                        Text(model.pin).font(.system(.title2, design: .monospaced)).bold()
                        Spacer()
                        Button("New PIN") { model.newPIN() }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            GroupBox("Stream") {
                VStack(alignment: .leading) {
                    Picker("Mode", selection: Binding(get: { model.quality },
                                                      set: { model.engine.setQuality($0) })) {
                        ForEach(Quality.allCases) { Text($0.label).tag($0) }
                    }
                    Picker("Text size", selection: Binding(get: { model.textSize },
                                                           set: { model.engine.setTextSize($0) })) {
                        ForEach(TextSize.allCases) { Text($0.label).tag($0) }
                    }
                }
            }

            GroupBox("Mac Wi-Fi mode (if the car refuses the addresses above)") {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Share the Mac's connection over Wi-Fi (System Settings > General > Sharing > Internet Sharing), join the car to that network, then add the car address.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button(model.carAddressOK ? "Car address added" : "Add car address") { model.installCarAddress() }
                            .disabled(model.carAddressOK)
                        if let m = model.message { Text(m).font(.caption).foregroundStyle(.red) }
                    }
                }
            }

            if !model.screenRecordingOK || !model.inputOK {
                GroupBox("Permissions") {
                    VStack(alignment: .leading, spacing: 6) {
                        if !model.screenRecordingOK {
                            Button("Allow Screen & System Audio Recording") {
                                _ = CGRequestScreenCaptureAccess()
                                openSettings("Privacy_ScreenCapture")
                            }
                        }
                        if !model.inputOK {
                            Button("Allow Accessibility (touch control)") {
                                InputInjector.requestPermission()
                                openSettings("Privacy_Accessibility")
                            }
                        }
                        Text("After granting, quit and reopen TesMac.").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }

            HStack {
                Text("Parked use only.").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(14)
        .frame(width: 420)
    }

    private func openSettings(_ pane: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
            NSWorkspace.shared.open(url)
        }
    }
}
