//
//  LCJITLogsView.swift
//  LiveContainerSwiftUI
//
//  Built-in StikJIT logs: one file per JIT attempt (by default only failed
//  ones), saved in Documents/JIT Logs.
//

import SwiftUI

struct LCJITLogsView: View {
    @State private var files: [URL] = []
    @State private var confirmDeleteAll = false

    private static var directory: URL {
        URL(fileURLWithPath: LCSharedUtils.jitLogsDirectory(), isDirectory: true)
    }

    var body: some View {
        List {
            if files.isEmpty {
                Text("No JIT logs yet. A log is saved here when JIT can't be turned on (change this with \"Save JIT logs\").")
                    .foregroundColor(.secondary)
            } else {
                ForEach(files, id: \.self) { file in
                    NavigationLink {
                        LCJITLogDetailView(file: file)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(file.lastPathComponent.hasSuffix("_failed.log") ? "Failed" : "Enabled")
                                .foregroundColor(file.lastPathComponent.hasSuffix("_failed.log") ? .red : .green)
                            Text(file.lastPathComponent)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets {
                        try? FileManager.default.removeItem(at: files[index])
                    }
                    reload()
                }
            }
        }
        .navigationTitle("JIT Logs")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(role: .destructive) {
                    confirmDeleteAll = true
                } label: {
                    Image(systemName: "trash")
                }
                .disabled(files.isEmpty)
            }
        }
        .alert("Delete all JIT logs?", isPresented: $confirmDeleteAll) {
            Button("Delete All", role: .destructive) {
                for file in files { try? FileManager.default.removeItem(at: file) }
                reload()
            }
            Button("lc.common.cancel".loc, role: .cancel) { }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Self.directory.path)) ?? []
        files = names
            .filter { $0.hasPrefix("jit_") && $0.hasSuffix(".log") }
            .sorted(by: >)
            .map { Self.directory.appendingPathComponent($0) }
    }
}

struct LCJITLogDetailView: View {
    let file: URL
    @State private var text = ""

    var body: some View {
        ScrollView {
            Text(text)
                .font(.system(size: 12).monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(file.lastPathComponent)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                if #available(iOS 16.0, *) {
                    ShareLink(item: file)
                } else {
                    Button("lc.common.copy".loc) { UIPasteboard.general.string = text }
                }
            }
        }
        .onAppear {
            text = (try? String(contentsOf: file, encoding: .utf8)) ?? "Couldn't read this log."
        }
    }
}
