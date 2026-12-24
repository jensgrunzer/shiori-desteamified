// This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
// If a copy of the MPL was not distributed with this file, You can obtain one at
// https://mozilla.org/MPL/2.0/

#if os(iOS)
import SwiftUI

struct LANScannerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var onSelect: (DiscoveredLANService) -> Void

    @State private var customPortText = ""
    @State private var subnetLabel = ""
    @State private var isScanning = false
    @State private var progressDone = 0
    @State private var progressTotal = 0
    @State private var results: [DiscoveredLANService] = []
    @State private var errorMessage: String?
    @State private var scanTask: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 10) {
                        TextField("Extra port (optional, e.g. 9090)", text: $customPortText)
                            .keyboardType(.numberPad)
                            .disabled(isScanning)
                        Button(isScanning ? "Stop" : "Rescan") {
                            if isScanning {
                                stopScan()
                            } else {
                                startScan()
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }

                    if isScanning {
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressView(value: progressTotal > 0 ? Double(progressDone) / Double(progressTotal) : 0)
                            HStack {
                                Text(subnetLabel.isEmpty ? "Scanning subnet..." : "Scanning \(subnetLabel)")
                                Spacer()
                                Text("\(progressDone)/\(progressTotal)")
                                    .monospacedDigit()
                            }
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        }
                    } else if !subnetLabel.isEmpty {
                        Text("Scanned \(subnetLabel) - \(results.count) open service(s) found.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Local Network")
                } footer: {
                    Text("Checks ports 3000 (npx serve), 8080, 8000, 8081, 5000, 8888, 80, and 443 across your local /24 subnet.")
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "wifi.exclamationmark")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }
                }

                if results.isEmpty && !isScanning && errorMessage == nil {
                    Section {
                        ContentUnavailableView(
                            "No Servers Found",
                            systemImage: "network.slash",
                            description: Text("Start C:\\Games\\serve-games.bat on your PC, allow Node.js in Windows Firewall (Private network), and tap Rescan.")
                        )
                    }
                } else if !results.isEmpty {
                    Section("Discovered Hosts") {
                        ForEach(results) { svc in
                            Button {
                                stopScan()
                                onSelect(svc)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: icon(for: svc))
                                        .font(.title3)
                                        .foregroundStyle(color(for: svc))
                                        .frame(width: 28)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(svc.displayTitle)
                                                .font(.body.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(1)
                                            Text(svc.serviceLabel)
                                                .font(.caption2.weight(.semibold))
                                                .padding(.horizontal, 5)
                                                .padding(.vertical, 1)
                                                .background(color(for: svc).opacity(0.16), in: Capsule())
                                                .foregroundStyle(color(for: svc))
                                        }
                                        Text("\(svc.urlString)  -  \(svc.latencyMs) ms")
                                            .font(.caption.monospaced())
                                            .foregroundStyle(.secondary)
                                        if let detail = svc.detail, !detail.isEmpty {
                                            Text(detail)
                                                .font(.caption2)
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Scan Local Network")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        stopScan()
                        dismiss()
                    }
                }
            }
            .onAppear {
                if results.isEmpty && !isScanning { startScan() }
            }
            .onDisappear { stopScan() }
        }
    }

    private func icon(for svc: DiscoveredLANService) -> String {
        if svc.serviceLabel == "npx serve" || svc.serviceLabel == "Python HTTP" || svc.serviceLabel == "rclone" {
            return "desktopcomputer"
        }
        if svc.serviceLabel == "WebDAV" || svc.scheme == "https" {
            return "lock.shield.fill"
        }
        return "network"
    }

    private func color(for svc: DiscoveredLANService) -> Color {
        if svc.serviceLabel == "npx serve" { return .green }
        if svc.isLikelyFileServer { return .blue }
        if svc.scheme == "https" { return .purple }
        return .secondary
    }

    private func startScan() {
        scanTask?.cancel()
        results = []
        errorMessage = nil
        progressDone = 0
        progressTotal = 0
        isScanning = true

        let parsedPort = Int(customPortText.trimmingCharacters(in: .whitespacesAndNewlines))
        let stream = LANServerScanner.scan(customPort: parsedPort)
        scanTask = Task {
            for await event in stream {
                if Task.isCancelled { break }
                switch event {
                case let .started(label, total):
                    subnetLabel = label
                    progressTotal = total
                case let .progress(done, total):
                    progressDone = done
                    progressTotal = total
                case let .found(svc):
                    if !results.contains(where: { $0.id == svc.id }) {
                        results.append(svc)
                        results.sort { a, b in
                            let rankA = sortRank(a)
                            let rankB = sortRank(b)
                            if rankA != rankB { return rankA < rankB }
                            if a.port != b.port { return a.port < b.port }
                            return a.ip < b.ip
                        }
                    }
                case let .failed(msg):
                    errorMessage = msg
                case .finished:
                    isScanning = false
                }
            }
            isScanning = false
        }
    }

    private func stopScan() {
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
    }

    private func sortRank(_ svc: DiscoveredLANService) -> Int {
        if svc.serviceLabel == "npx serve" { return 0 }
        if svc.isLikelyFileServer { return 1 }
        if svc.port == 3000 || svc.port == 8080 || svc.port == 8000 { return 2 }
        return 3
    }
}
#endif