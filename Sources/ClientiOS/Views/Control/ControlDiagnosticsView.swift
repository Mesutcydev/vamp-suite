import CoreTransferable
import SharedModels
import SwiftUI

/// Settings → Connection diagnostics: is each Mac reachable, what happened lately, and one
/// report to share. The checks run as the screen opens, so a report always carries them.
struct ControlDiagnosticsView: View {
    @StateObject private var diagnostics: ClientDiagnostics
    @State private var confirmsClear = false

    init(environment: ClientAppEnvironment) {
        _diagnostics = StateObject(wrappedValue: ClientDiagnostics(environment: environment))
    }

    var body: some View {
        ControlPage {
            ControlConfigSection(command: "vamp check", label: "Check my Macs",
                                 note: "Tries the ports a connection uses, then hangs up. No session starts.") {
                Button {
                    AppHaptics.selection()
                    Task { await diagnostics.checkMacs() }
                } label: {
                    ControlValueRow(key: "Check Again", value: diagnostics.isChecking ? "…" : "↻")
                }
                .buttonStyle(ControlRowPressStyle())
                .disabled(diagnostics.isChecking)
                .accessibilityIdentifier("control.diagnostics.check")
                if diagnostics.checks.isEmpty, !diagnostics.isChecking {
                    ControlRule()
                    Text("No saved Macs yet. A Mac is saved after its first connection.")
                        .font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .frame(maxWidth: .infinity, minHeight: ControlDesign.lineHeight, alignment: .leading)
                }
                ForEach(diagnostics.checks) { check in
                    ControlRule()
                    row(check)
                }
            }

            ControlConfigSection(command: "vamp report", label: "Report",
                                 note: "Includes the names and addresses of your Macs, app versions, recent steps and errors. Never passwords, keys, clipboard or anything you type.") {
                ShareLink(item: DiagnosticsReport(diagnostics: diagnostics), preview: SharePreview("Vamp diagnostics report")) {
                    ControlValueRow(key: "Share Report", value: "↗")
                }
                .buttonStyle(ControlRowPressStyle())
                .disabled(diagnostics.isChecking)
                .accessibilityIdentifier("control.diagnostics.share")
                ControlRule()
                Button { confirmsClear = true } label: { ControlValueRow(key: "Clear History", value: "×") }
                    .buttonStyle(ControlRowPressStyle())
                    .confirmationDialog("Clear the diagnostics history?", isPresented: $confirmsClear, titleVisibility: .visible) {
                        Button("Clear History", role: .destructive) { Task { await diagnostics.clear() } }
                    }
            }

            ControlConfigSection(command: "vamp log", label: "Recent steps") {
                if diagnostics.events.isEmpty {
                    Text("Nothing yet. Connect to a Mac, then come back.")
                        .font(.footnote).foregroundStyle(ControlDesign.secondary)
                        .frame(maxWidth: .infinity, minHeight: ControlDesign.lineHeight, alignment: .leading)
                }
                LazyVStack(alignment: .leading, spacing: 10) {
                    // The report has 500; the screen shows what fits a glance.
                    ForEach(diagnostics.events.prefix(60)) { step($0) }
                }
                .padding(.vertical, diagnostics.events.isEmpty ? 0 : ControlDesign.stack)
            }
        }
        .navigationTitle("Connection diagnostics")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await diagnostics.reload()
            await diagnostics.checkMacs()
        }
    }

    private func row(_ check: ClientDiagnostics.Check) -> some View {
        HStack(alignment: .top, spacing: ControlDesign.stack) {
            Image(systemName: check.result.isGood ? "checkmark.circle" : "exclamationmark.triangle")
                .foregroundStyle(check.result.isGood ? .green : .orange)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: check.name).foregroundStyle(ControlDesign.ink)
                Text(verbatim: check.address)
                    .font(.system(.caption, design: .monospaced)).foregroundStyle(ControlDesign.secondary)
                Text(verbatim: check.result.title).font(.subheadline.weight(.semibold)).foregroundStyle(ControlDesign.ink)
                Text(verbatim: check.result.advice).font(.footnote).foregroundStyle(ControlDesign.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .padding(.vertical, ControlDesign.stack)
        .accessibilityElement(children: .combine)
    }

    private func step(_ item: EventLogItem) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: ControlDesign.gap) {
            Text(item.timestamp, format: .dateTime.hour().minute().second())
                .foregroundStyle(ControlDesign.secondary)
            Text(verbatim: (item.severity == .error || item.severity == .warning ? "! " : "") + item.message)
                .foregroundStyle(item.severity == .debug ? ControlDesign.secondary : ControlDesign.ink)
                .fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(.caption, design: .monospaced))
        .accessibilityElement(children: .combine)
    }
}

/// Written only when the share sheet asks for it, so it holds everything up to that moment.
private struct DiagnosticsReport: Transferable {
    let diagnostics: ClientDiagnostics

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .json) { SentTransferredFile(try await $0.diagnostics.report()) }
    }
}
