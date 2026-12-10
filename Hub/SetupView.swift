import SwiftUI
import UIKit

/// First launch (or after the link stops working): paste the Hub link once.
struct SetupView: View {
    @EnvironmentObject var store: LinkStore
    @State private var text = ""
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Spacer()
            Image(uiImage: UIImage(named: "Logo") ?? UIImage())
                .resizable()
                .frame(width: 72, height: 72)
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            Text("Hub")
                .font(.system(size: 34, weight: .bold))
            Text(store.problem ?? "Paste your Hub link once. Ask Claude for it (the hub_link tool) if you don't have it.")
                .font(.body)
                .foregroundStyle(store.problem == nil ? .secondary : Color.orange)
            TextField("https://…/hub/…", text: $text)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .focused($focused)
                .padding(14)
                .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if let error {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
            HStack(spacing: 12) {
                Button {
                    if let s = UIPasteboard.general.string { text = s; save() }
                } label: {
                    Label("Paste", systemImage: "doc.on.clipboard")
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                Button(action: save) {
                    Text("Open")
                        .fontWeight(.semibold)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(Color("Amber"), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .foregroundStyle(Color(red: 0.106, green: 0.102, blue: 0.094))
                }
            }
            .buttonStyle(.plain)
            Spacer()
            Spacer()
        }
        .padding(24)
    }

    private func save() {
        guard let link = HubLink.parse(text) else {
            error = "That isn't a Hub link. It looks like https://xavier-calendar-mcp.fly.dev/hub/…/"
            return
        }
        error = nil
        store.problem = nil
        store.link = link
    }
}
