import SwiftUI

/// "How it works and FAQ" for My Mac Server. Plain words, no Terminal.
struct ServerGuideView: View {
    var onDone: () -> Void

    struct Entry: Identifiable {
        let id: Int
        let question: String
        let answer: String
    }

    static let steps = [
        "On the Mac that will do the work (a Mac mini is ideal), install Murmur, then open Settings → My Mac Server → Share this Mac and turn it on. It shows a 6-digit code.",
        "On the Mac you dictate on, open Settings → My Mac Server → Use another Mac. Your server Mac appears in the list: press Pair and type the code.",
        "Dictate as usual. If the server Mac is off or asleep, this Mac does the work instead and the pill says so.",
    ]

    static let faq: [Entry] = [
        Entry(id: 0, question: "Why use another Mac?",
              answer: "The larger Cohere model is the most accurate, but it needs memory. Running it on a Mac that's always on keeps your laptop light and fast."),
        Entry(id: 1, question: "Which Macs can share?",
              answer: "Any Apple Silicon Mac with Murmur and a downloaded Cohere model. 16 GB of memory is plenty; the model loads only while it transcribes and is freed seconds later."),
        Entry(id: 2, question: "Does the server Mac need to stay on?",
              answer: "Yes, and awake. Leave \u{201C}Keep this Mac awake while sharing\u{201D} on; the display can still sleep. Murmur also turns on Launch at login so sharing comes back after a restart."),
        Entry(id: 3, question: "My server Mac isn't in the list.",
              answer: "Check Share this Mac is on there and both Macs are on the same network. If macOS asked about Local Network access on either Mac, allow it (System Settings → Privacy & Security → Local Network). You can also press \u{201C}Not listed?\u{201D} and type its name, like mac-mini.local."),
        Entry(id: 4, question: "Can I use it away from home?",
              answer: "Yes, with Tailscale on both Macs. Press \u{201C}Not listed?\u{201D}, type the server's Tailscale name or 100.x address, then the code."),
        Entry(id: 5, question: "Why a code?",
              answer: "So only your Macs can use it. The code works once, for 10 minutes, and closes after 5 tries. It never travels over the network, so another device on your Wi-Fi can\u{2019}t learn it, even by pretending to be your server Mac. Pairing gives each Mac its own encryption key, kept in the Keychain; you never see or copy it."),
        Entry(id: 6, question: "Is my audio private?",
              answer: "Audio goes only from your paired Macs to your server Mac, encrypted with a key unique to each Mac, so others on the same Wi-Fi can't read it. It isn't kept after transcribing, and the server Mac sends nothing to the internet."),
        Entry(id: 7, question: "How do I remove a Mac?",
              answer: "On the server Mac, press Remove next to it under Paired Macs. On the other Mac, Unpair forgets the server."),
        Entry(id: 8, question: "It stopped working.",
              answer: "On the Mac you dictate on, press Check connection. It tests each step and offers the fix for the one that failed: Pair again, Find it again, or Local Network settings. On the server Mac, Restart sharing fixes most other problems."),
        Entry(id: 10, question: "It says Re-pair needed.",
              answer: "This Mac couldn't read its pairing key from the Keychain, so it stopped sending audio to the server Mac rather than send it unprotected. Dictation uses this Mac meanwhile if that's turned on. On the server Mac press Pair a new Mac, then press Pair again here and enter the code."),
        Entry(id: 11, question: "Pairing says to update Murmur.",
              answer: "Both Macs need an up-to-date Murmur to pair; older versions sent the code in a way that could be intercepted. On the Mac it names, choose Check for Updates in its Murmur menu-bar menu, then pair again. Macs that were already paired keep working."),
        Entry(id: 9, question: "I set up the Terminal server before.",
              answer: "It still works under Advanced: address and token, but it isn't encrypted, so use it only over Tailscale. Sharing from the Murmur app encrypts everything, updates itself and needs no token."),
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("Dictate with another Mac's model")
                        .font(Theme.serifTitle(20))
                        .foregroundColor(Theme.textPrimary)
                    VStack(alignment: .leading, spacing: 10) {
                        ForEach(Self.steps.indices, id: \.self) { i in
                            HStack(alignment: .top, spacing: 10) {
                                Text("\(i + 1)")
                                    .font(Theme.body(11, weight: .bold))
                                    .foregroundColor(Theme.primary)
                                    .frame(width: 20, height: 20)
                                    .background(Circle().fill(Theme.primary.opacity(0.18)))
                                Text(Self.steps[i])
                                    .font(Theme.body(12))
                                    .foregroundColor(Theme.textPrimary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Text("Questions")
                        .font(Theme.body(12, weight: .semibold))
                        .foregroundColor(Theme.textSecondary)
                        .padding(.top, 4)
                    ForEach(Self.faq) { entry in
                        DisclosureGroup {
                            Text(entry.answer)
                                .font(Theme.body(11.5))
                                .foregroundColor(Theme.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 4)
                        } label: {
                            Text(entry.question)
                                .font(Theme.body(12, weight: .semibold))
                                .foregroundColor(Theme.textPrimary)
                        }
                    }
                }
                .padding(20)
            }
            Divider()
            HStack {
                Spacer()
                Button("Done", action: onDone).keyboardShortcut(.defaultAction)
            }
            .padding(12)
        }
        .frame(width: 480, height: 560)
        .background(Theme.bg)
    }
}
