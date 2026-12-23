//
//  DebugLogView.swift
//  Relay
//
//  Settings → About → Debug Log: look at the on-device debug log and share it
//  for a bug report. Nothing leaves the device unless the user shares it.
//

import SecureStorage
import StoreKit
import SwiftUI
import UniformTypeIdentifiers

/// Whether this iPhone keeps a debug log. Off unless the user turns it on,
/// except in TestFlight (and debug) builds, where testers get one ready for
/// their bug reports. Kept per device; sign-out resets it to the default.
@MainActor enum DebugLogSetting {
    private static let key = "relay.debugLog.enabled"
    private static var enabledByDefault = false

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: key) as? Bool) ?? enabledByDefault
    }

    /// At launch. Doesn't wait for StoreKit, which can be slow offline: lines
    /// stay in memory until it answers, unless the user has already chosen.
    static func configure() {
        if UserDefaults.standard.object(forKey: key) != nil { apply() }
        Task {
            enabledByDefault = await isTestBuild()
            apply()
        }
    }

    /// Also called after sign-out clears the persisted choice.
    static func apply() {
        DebugLog.shared.setEnabled(isEnabled)
    }

    static func set(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: key)
        apply()
    }

    private static func isTestBuild() async -> Bool {
        #if DEBUG
        return true
        #else
        // TestFlight installs are signed for the sandbox environment.
        switch try? await AppTransaction.shared {
        case .verified(let transaction), .unverified(let transaction, _):
            return transaction.environment == .sandbox
        case nil:
            return false
        }
        #endif
    }
}

struct DebugLogView: View {
    let appVersion: String

    @State private var entries: [DebugLogEntry] = []
    @State private var confirmClear = false
    @State private var isOn = false

    private var lineCount: Int { entries.count }

    var body: some View {
        List {
            Section {
                SettingsHero(systemName: "ladybug.fill", color: .gray, title: "Debug Log",
                             message: "A record of what went wrong on this iPhone, to send to Relay's developers with a bug report.")
                    .settingsBareRow()
            }
            Section {
                Toggle(isOn: Binding(get: { isOn }, set: { on in
                    isOn = on
                    DebugLogSetting.set(on)
                    if !on { entries = [] }
                })) {
                    HStack(spacing: 14) {
                        SettingsIcon(systemName: "record.circle", color: .gray)
                        Text("Keep Debug Log")
                    }
                }
            } footer: {
                Text("Off unless you turn it on (on by default in TestFlight builds). Turning it off deletes the log.")
            }
            if isOn {
                Section {
                    ShareLink(item: DebugLogFile(header: Self.header(appVersion: appVersion), entries: entries),
                              preview: SharePreview("Relay debug log")) {
                        SettingsNavRow(systemName: "square.and.arrow.up", color: .blue, title: "Share Debug Log")
                    }
                    .tint(.primary)
                    .disabled(lineCount == 0)
                    NavigationLink {
                        DebugLogPreview(entries: entries)
                    } label: {
                        SettingsNavRow(systemName: "doc.text.magnifyingglass", color: .gray, title: "View Log")
                    }
                    .disabled(lineCount == 0)
                } footer: {
                    Text(lineCount == 0
                         ? "Nothing logged yet."
                         : "\(lineCount) \(lineCount == 1 ? "line" : "lines") from the last 7 days.")
                }
                Section {
                    Button("Clear Debug Log", role: .destructive) { confirmClear = true }
                        .disabled(lineCount == 0)
                } footer: {
                    Text("The log never includes messages, names, usernames, account IDs, file names or addresses. Contacts and keys show up only as short codes that mean nothing outside this log. It's kept in Relay's encrypted database for 7 days, is locked away with your messages while Relay is locked, and is erased when you sign out.")
                }
            }
        }
        .modifier(ThemedPageBackground())
        .navigationTitle("Debug Log")
        .navigationBarTitleDisplayMode(.inline)
        .task { await reload() }
        .confirmationDialog("Clear the debug log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear Debug Log", role: .destructive) {
                DebugLog.shared.clear()
                entries = []
            }
        }
    }

    /// Off the main thread: it waits on the database.
    private func reload() async {
        isOn = DebugLogSetting.isEnabled
        entries = await Task.detached { DebugLog.shared.entries() }.value
    }

    private static func header(appVersion: String) -> [String] {
        let device = UIDevice.current
        return [
            "Relay debug log",
            "Relay \(appVersion) · \(device.systemName) \(device.systemVersion) · \(DeviceModel.hardwareIdentifier)",
            "Exported \(Date().formatted(.iso8601))",
        ]
    }
}

/// The log as a .txt file, built and written only when the user shares it.
nonisolated struct DebugLogFile: Transferable, Sendable {
    let header: [String]
    let entries: [DebugLogEntry]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { file in
            Data(DebugLog.exportText(header: file.header, entries: file.entries).utf8)
        }
        .suggestedFileName("Relay debug log.txt")
    }
}

private struct DebugLogPreview: View {
    let entries: [DebugLogEntry]

    var body: some View {
        List(entries.indices, id: \.self) { index in
            Text(DebugLog.line(entries[index]))
                .font(.caption2.monospaced())
                .textSelection(.enabled)
        }
        .listStyle(.plain)
        .navigationTitle("Log")
        .navigationBarTitleDisplayMode(.inline)
    }
}
