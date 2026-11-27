import CaptureKit
import SwiftUI

/// Sends the whole scan folder to AommA, which keeps it under `scans/` for `aomma import-capture`.
public struct ScanSendView: View {
    let folder: URL
    @Environment(\.dismiss) private var dismiss
    @AppStorage(AommAClient.addressKey) private var address = AommAClient.defaultAddress
    @State private var room = ""
    @State private var state = SendState.ready

    private enum SendState {
        case ready
        case sending
        case saved(scan: String)
        case failed(String)
    }

    public init(folder: URL) {
        self.folder = folder
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Text(folder.lastPathComponent)
                    .font(.headline.monospacedDigit())

                TextField("Room name (optional), e.g. Office", text: $room)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()

                AddressField(address: $address)

                switch state {
                case .ready:
                    Button("Send to AommA") { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                case .sending:
                    ProgressView("Zipping and sending")
                case .saved(let scan):
                    Label("Saved as scans/\(scan)", systemImage: "checkmark.circle")
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                case .failed(let message):
                    Text(message).font(.footnote).foregroundStyle(.red)
                    Button("Try again") { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                }
                Spacer()
            }
            .padding()
            .navigationTitle("Scan")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled({
            if case .sending = state { true } else { false }
        }())
    }

    /// The folder's name on AommA: `Scan-<room>-<timestamp>`, the form `aomma import-capture` reads the room name from.
    private var remoteName: String {
        let room = room.trimmingCharacters(in: .whitespaces)
        guard !room.isEmpty, let timestamp = folder.lastPathComponent.split(separator: "-").last else { return "" }
        return "Scan-\(room)-\(timestamp)"
    }

    private func send() async {
        state = .sending
        do {
            state = .saved(scan: try await AommAClient(baseAddress: address).sendScan(folder: folder, name: remoteName))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// The AommA server address, shared by the send and review views.
public struct AddressField: View {
    @Binding var address: String

    public init(address: Binding<String>) {
        _address = address
    }

    public var body: some View {
        TextField("AommA address, e.g. http://192.168.1.20:8765", text: $address)
            .textFieldStyle(.roundedBorder)
            #if !os(macOS)
            .keyboardType(.URL)
            .textInputAutocapitalization(.never)
            #endif
            .autocorrectionDisabled()
    }
}
