import LChatCore
import SwiftUI

// 🤖 "Sign in a new device" (HomeLink / home/devicelink.go): mints a one-time
// link that signs another device — typically a Mac whose usual sign-in can't
// run — into this Eleven account, every saved space included. The link works
// once and expires after 15 minutes; its secret rides the #fragment and never
// reaches any server. Minting starts on appear: the member already chose
// this from the account menu, so the sheet is a result, not a second decision.
struct DeviceLinkSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var link: URL?
    @State private var failed = false
    @State private var copied = false

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("This link signs a new device into your account — every saved space comes with it. It works once and expires in 15 minutes, so share it only with yourself.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let link {
                    Text(link.absoluteString)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5),
                                    in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    HStack(spacing: 10) {
                        Button {
                            UIPasteboard.general.string = link.absoluteString
                            copied = true
                        } label: {
                            Label(copied ? "Copied" : "Copy Link",
                                  systemImage: copied ? "checkmark" : "doc.on.doc")
                        }
                        .buttonStyle(.borderedProminent)
                        ShareLink(item: link) {
                            Label("Share…", systemImage: "square.and.arrow.up")
                        }
                        .buttonStyle(.bordered)
                    }
                    Text("On the new device, open Eleven and choose “Sign in from another device”, then paste this link.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if failed {
                    Label("Couldn't make a sign-in link — check your connection and try again.",
                          systemImage: "exclamationmark.triangle")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Button("Try Again") { Task { await mint() } }
                        .buttonStyle(.bordered)
                } else {
                    HStack(spacing: 10) {
                        ProgressView()
                        Text("Making your sign-in link…").foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(20)
            .navigationTitle("Sign in a new device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task { await mint() }
        }
        .presentationDetents([.medium])
    }

    private func mint() async {
        failed = false
        guard let session = HomeSessionStore.load() else {
            failed = true
            return
        }
        do {
            link = try await HomeLink.mint(session: session)
        } catch {
            failed = true
        }
    }
}
