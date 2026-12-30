// ABOUTME: Small window content offering to install an update that has been downloaded.
// ABOUTME: Offers Install and Relaunch, or Later, which leaves it to install when the app quits.

import SwiftUI

struct UpdatePromptView: View {
    let version: String
    let onInstall: () -> Void
    let onLater: () -> Void

    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 48, height: 48)

            VStack(alignment: .leading, spacing: 6) {
                Text("Countdown \(version) is ready to install")
                    .font(.system(size: 13, weight: .semibold))
                Text("If you choose Later, it installs the next time Countdown quits.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Spacer()
                    Button("Later", action: onLater)
                        .keyboardShortcut(.cancelAction)
                    Button("Install and Relaunch", action: onInstall)
                        .keyboardShortcut(.defaultAction)
                }
                .padding(.top, 10)
            }
        }
        .padding(18)
        .frame(width: 400)
    }
}
