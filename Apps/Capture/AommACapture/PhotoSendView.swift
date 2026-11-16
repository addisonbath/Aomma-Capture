import SwiftUI

/// Shows a photo that was just taken and sends it to AommA to start a run.
struct PhotoSendView: View {
    let photo: UIImage
    @Environment(\.dismiss) private var dismiss
    @AppStorage("aommaAddress") private var address = "http://addisons-macbook-pro.tail02f787.ts.net:8765"
    @State private var name = ""
    @State private var state = SendState.ready

    private enum SendState {
        case ready
        case sending
        case started(run: String)
        case failed(String)
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 16) {
                Image(uiImage: photo)
                    .resizable()
                    .scaledToFit()
                    .clipShape(.rect(cornerRadius: 12))

                TextField("Name (optional)", text: $name)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()

                TextField("AommA address, e.g. http://192.168.1.20:8765", text: $address)
                    .textFieldStyle(.roundedBorder)
                    .keyboardType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()

                switch state {
                case .ready:
                    Button("Send to AommA") { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                case .sending:
                    ProgressView("Sending")
                case .started(let run):
                    Label("Run started: \(run)", systemImage: "checkmark.circle")
                    Button("Done") { dismiss() }
                        .buttonStyle(.borderedProminent)
                case .failed(let message):
                    Text(message).font(.footnote).foregroundStyle(.red)
                    Button("Try again") { Task { await send() } }
                        .buttonStyle(.borderedProminent)
                }
            }
            .padding()
            .navigationTitle("Photo")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Discard") { dismiss() }
                }
            }
        }
        .interactiveDismissDisabled({
            if case .sending = state { true } else { false }
        }())
    }

    private func send() async {
        guard let jpeg = photo.uprightJPEG() else {
            state = .failed("The photo could not be encoded.")
            return
        }
        state = .sending
        do {
            state = .started(run: try await AommAClient(baseAddress: address).startRun(jpeg: jpeg, name: name.trimmingCharacters(in: .whitespaces)))
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

extension UIImage: @retroactive Identifiable {
    public var id: ObjectIdentifier { ObjectIdentifier(self) }
}
