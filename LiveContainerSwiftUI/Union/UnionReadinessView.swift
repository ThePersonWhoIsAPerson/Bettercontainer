//
//  UnionReadinessView.swift
//  LiveContainerSwiftUI
//
//  UI for the ~10-minute device & jailbreak-readiness assessment. Shows live
//  progress, the current stage, per-stage findings as they come in, an honest
//  verdict, and a saved report that can be shared or copied.
//

import SwiftUI
import UIKit

struct UnionReadinessView: View {
    @StateObject private var model = UnionReadinessModel()
    @State private var depth: UnionReadinessDepth = .thorough
    @State private var showShare = false

    var body: some View {
        Form {
            Section { header }

            if !model.running && !model.finished {
                Section {
                    Picker("Duration", selection: $depth) {
                        ForEach(UnionReadinessDepth.allCases) { d in
                            Text("\(d.rawValue) · \(d.subtitle)").tag(d)
                        }
                    }
                    Button {
                        model.depth = depth
                        model.start()
                    } label: {
                        Label("Start readiness assessment", systemImage: "play.circle.fill")
                    }
                } footer: {
                    Text("Read-only diagnostics only. Union never attempts an exploit, never fakes root, and records the real result of every probe. Most of the time is spent re-sampling the privilege boundary to confirm it stays stable.")
                }
            }

            if model.running {
                Section {
                    Button(role: .destructive) { model.cancel() } label: {
                        Label("Cancel", systemImage: "stop.circle.fill")
                    }
                }
            }

            Section("Stages") {
                ForEach(model.stages) { stage in stageRow(stage) }
            }

            if model.finished && !model.verdictHeadline.isEmpty {
                Section("Verdict") {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: model.verdictStatus.symbol)
                            .foregroundColor(model.verdictStatus.color)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(model.verdictHeadline).font(.subheadline.weight(.semibold))
                            Text(model.verdictDetail).font(.footnote).foregroundColor(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                if model.savedURL != nil {
                    Section {
                        Button { showShare = true } label: {
                            Label("Share report", systemImage: "square.and.arrow.up")
                        }
                        Button { UIPasteboard.general.string = model.reportText } label: {
                            Label("Copy report", systemImage: "doc.on.doc")
                        }
                    } footer: {
                        Text(model.savedURL.map { "Saved in Union: \($0.lastPathComponent)" } ?? "")
                    }
                }
            }
        }
        .navigationTitle("Readiness")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShare) {
            if let u = model.savedURL { UnionShareSheet(items: [u]) }
        }
    }

    // MARK: - Pieces

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(statusTitle).font(.headline)
                Spacer()
                Text(timeString(model.elapsed))
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            ProgressView(value: model.overallProgress)
            if let i = model.currentIndex, model.running, model.stages.indices.contains(i) {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(model.stages[i].title).font(.footnote).foregroundColor(.secondary)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private var statusTitle: String {
        if model.running { return "Assessing…" }
        if model.finished { return "Assessment complete" }
        return "Device & jailbreak readiness"
    }

    private func stageRow(_ stage: UnionReadinessStage) -> some View {
        DisclosureGroup {
            if stage.lines.isEmpty {
                Text("—").foregroundColor(.secondary).font(.footnote)
            } else {
                ForEach(Array(stage.lines.enumerated()), id: \.offset) { _, l in
                    Text(l)
                        .font(.caption.monospaced())
                        .foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                }
            }
        } label: {
            HStack(spacing: 10) {
                icon(stage)
                VStack(alignment: .leading, spacing: 2) {
                    Text(stage.title).font(.subheadline)
                    if let d = stage.duration {
                        Text(String(format: "%.1fs", d)).font(.caption2).foregroundColor(.secondary)
                    }
                }
            }
        }
    }

    @ViewBuilder private func icon(_ stage: UnionReadinessStage) -> some View {
        switch stage.phase {
        case .pending:
            Image(systemName: "circle").foregroundColor(.secondary)
        case .running:
            ProgressView().controlSize(.small)
        case .done:
            Image(systemName: stage.status?.symbol ?? "checkmark.circle.fill")
                .foregroundColor(stage.status?.color ?? .green)
        case .cancelled:
            Image(systemName: "minus.circle").foregroundColor(.secondary)
        }
    }

    private func timeString(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%02d:%02d", s / 60, s % 60)
    }
}
