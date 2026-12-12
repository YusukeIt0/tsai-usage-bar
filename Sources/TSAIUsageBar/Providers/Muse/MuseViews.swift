import SwiftUI
import UsageCore

/// The weekly limit and any extra tokens are separate balances.
struct MusePanel: View {
    @ObservedObject var source: MuseSource
    @ObservedObject var settings: AppSettings
    let now: Date
    let openSettings: () -> Void

    private var s: Strings { settings.strings }

    var body: some View {
        if let snapshot = source.status.snapshot {
            VStack(alignment: .leading, spacing: 4) {
                StandardWindowRows(source: source, settings: settings, now: now)
                // A calendar date doesn't tell us what time the limit resets.
                if case .value(_, nil) = source.display(.sevenDay, now: now), let day = snapshot.museResetLabel {
                    Text(s.resetLine(day, remaining: nil)).font(.caption).foregroundStyle(.secondary)
                }
            }
            if let tokens = snapshot.museAdditionalTokens {
                HStack(alignment: .firstTextBaseline) {
                    Text(s.museAdditionalTokens)
                    Spacer()
                    Text(tokens).monospacedDigit().fontWeight(.semibold)
                }
                .font(.subheadline)
            }
        }
        if source.clearing {
            ProgressView().controlSize(.small)
        } else if source.signingIn {
            Text(s.signingIn).font(.caption).foregroundStyle(.secondary)
        } else if !source.connected {
            VStack(alignment: .leading, spacing: 6) {
                MuseConnectionNotice(source: source, s: s)
                Button(source.clearFailed ? s.settings : s.connectMuse, action: openSettings)
                    .controlSize(.small)
            }
        } else if let error = source.status.lastError {
            let message = error == .timedOut ? s.fetchTimedOut : s.fetchFailed
            Label(source.status.isStale ? "\(message) · \(s.showingLastValues)" : message,
                  systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange)
        }
        if let log = source.dailyLog, source.connected {
            WeeklyUsageSection(log: log, offered: true, settings: settings, now: now)
        }
    }
}

/// A failed reconnection should still explain what happens to the previous history.
private struct MuseConnectionNotice: View {
    @ObservedObject var source: MuseSource
    let s: Strings

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if source.clearFailed {
                Text(s.museClearFailed)
            } else {
                if let error = source.status.lastError, error != .notSignedIn {
                    Text(s.linkFailed)
                }
                if source.expired {
                    Text(s.museExpired)
                }
            }
        }
        .font(.caption)
        .foregroundStyle(.orange)
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct MuseSettingsRow: View {
    @ObservedObject var source: MuseSource
    let active: Bool
    @ObservedObject var settings: AppSettings
    @State private var confirmDisconnect = false

    private var s: Strings { settings.strings }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Muse")
                Spacer()
                if source.clearing {
                    ProgressView().controlSize(.small)
                } else if source.clearFailed {
                    Button(s.disconnect) { source.disconnect() }
                } else {
                    if source.signingIn {
                        Text(s.signingIn).foregroundStyle(.secondary)
                    } else if !active || source.connected {
                        Text(active ? s.connected : s.pausedHidden).foregroundStyle(.secondary)
                    } else {
                        Button(s.connectMuse) { source.connect() }
                    }
                    if source.connected || source.expired {
                        Button(s.disconnect) { confirmDisconnect = true }
                    }
                }
            }
            if !source.clearing && !source.signingIn {
                if source.clearFailed || (active && !source.connected) {
                    MuseConnectionNotice(source: source, s: s)
                }
                if active && !source.connected && !source.expired && !source.clearFailed {
                    Text(s.museConnectHelp)
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if active && source.connected && source.status.lastError != nil {
                    Text(s.fetchFailed).font(.caption).foregroundStyle(.orange)
                }
            }
        }
        .alert(s.museDisconnectTitle, isPresented: $confirmDisconnect) {
            Button(s.cancel, role: .cancel) {}
            Button(s.disconnect, role: .destructive) { source.disconnect() }
        } message: {
            Text(s.museDisconnectMessage)
        }
    }
}
