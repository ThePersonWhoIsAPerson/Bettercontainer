//
//  UnionSystemInfo.swift
//  LiveContainerSwiftUI
//
//  A proof of concept for the ceiling of what a normally signed, sandboxed app
//  can read about the device through SUPPORTED iOS APIs only. Every value here
//  comes from the real device via a public interface:
//
//  - Device model / build:   uname(2), sysctl(3) (kern.osversion, hw.*)
//  - iOS version:            UIDevice / ProcessInfo
//  - Memory:                 ProcessInfo.physicalMemory, host_statistics64,
//                            task_info(TASK_VM_INFO) for this app's footprint
//  - Thermal / power:        ProcessInfo.thermalState, isLowPowerModeEnabled
//  - Uptime:                 ProcessInfo.systemUptime, sysctl kern.boottime
//
//  No kernel access, no private frameworks, no bypasses. Readings that an API
//  declines are shown as "unavailable", never faked, and the reason is logged.
//

import SwiftUI
import Foundation
import UIKit
import Darwin

struct UnionSystemInfoRow: Identifiable {
    let id = UUID()
    let label: String
    let value: String
}

enum UnionSystemInfo {

    /// A sysctl that returns a C string (e.g. "kern.osversion", "hw.model").
    static func sysctlString(_ name: String, log: (String) -> Void) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else {
            log("sysctl \(name): unavailable (errno \(errno))")
            return nil
        }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buffer, &size, nil, 0) == 0 else {
            log("sysctl \(name): read failed (errno \(errno))")
            return nil
        }
        return String(cString: buffer)
    }

    /// The hardware model identifier, e.g. "iPhone16,2", via uname(2).
    static func machine(log: (String) -> Void) -> String? {
        var info = utsname()
        guard uname(&info) == 0 else {
            log("uname: failed (errno \(errno))")
            return nil
        }
        let name = withUnsafeBytes(of: &info.machine) { raw -> String in
            let bytes = raw.bindMemory(to: CChar.self)
            return String(cString: bytes.baseAddress!)
        }
        return name.isEmpty ? nil : name
    }

    /// System-wide free and used memory via host_statistics64(HOST_VM_INFO64).
    static func vmStatistics(log: (String) -> Void) -> (free: UInt64, used: UInt64)? {
        var stats = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        let result = withUnsafeMutablePointer(to: &stats) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            log("host_statistics64: failed (kern \(result))")
            return nil
        }
        let page = UInt64(vm_kernel_page_size)
        let free = (UInt64(stats.free_count) + UInt64(stats.inactive_count)) * page
        let used = (UInt64(stats.active_count) + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)) * page
        return (free, used)
    }

    /// This app's physical memory footprint via task_info(TASK_VM_INFO).
    static func appFootprint(log: (String) -> Void) -> UInt64? {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else {
            log("task_info(TASK_VM_INFO): failed (kern \(result))")
            return nil
        }
        return UInt64(info.phys_footprint)
    }

    /// Seconds since boot from sysctl kern.boottime, as a cross-check on uptime.
    static func bootDate(log: (String) -> Void) -> Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        guard sysctlbyname("kern.boottime", &tv, &size, nil, 0) == 0, tv.tv_sec != 0 else {
            log("sysctl kern.boottime: unavailable (errno \(errno))")
            return nil
        }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
    }

    static func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: return "Nominal"
        case .fair: return "Fair"
        case .serious: return "Serious"
        case .critical: return "Critical"
        @unknown default: return "Unknown"
        }
    }

    /// Gathers every reading. Returns the rows and a diagnostic log.
    static func gather() -> (rows: [UnionSystemInfoRow], diagnostics: [String]) {
        var diagnostics: [String] = []
        let log: (String) -> Void = { line in
            diagnostics.append(line)
            NSLog("[Union SystemInfo] %@", line)
        }
        var rows: [UnionSystemInfoRow] = []
        func add(_ label: String, _ value: String?) {
            rows.append(UnionSystemInfoRow(label: label, value: value ?? "unavailable"))
        }

        let process = ProcessInfo.processInfo
        let device = UIDevice.current
        let bytes = ByteCountFormatter()
        bytes.countStyle = .memory

        add("Model identifier", machine(log: log))
        add("Marketing name", device.model)
        add("System", "\(device.systemName) \(device.systemVersion)")
        if let build = sysctlString("kern.osversion", log: log) { add("Build", build) }
        add("Kernel", sysctlString("kern.version", log: log).map { String($0.prefix(60)) })
        add("CPU cores", "\(process.processorCount) (\(process.activeProcessorCount) active)")

        add("Physical memory", bytes.string(fromByteCount: Int64(process.physicalMemory)))
        if let vm = vmStatistics(log: log) {
            add("Memory free (system)", bytes.string(fromByteCount: Int64(vm.free)))
            add("Memory in use (system)", bytes.string(fromByteCount: Int64(vm.used)))
        } else {
            add("Memory free (system)", nil)
        }
        add("This app's footprint", appFootprint(log: log).map { bytes.string(fromByteCount: Int64($0)) })

        add("Thermal state", thermalText(process.thermalState))
        add("Low power mode", process.isLowPowerModeEnabled ? "On" : "Off")

        let uptime = process.systemUptime
        let fmt = DateComponentsFormatter()
        fmt.allowedUnits = [.day, .hour, .minute, .second]
        fmt.unitsStyle = .abbreviated
        add("Uptime", fmt.string(from: uptime))
        if let boot = bootDate(log: log) {
            add("Booted", DateFormatter.localizedString(from: boot, dateStyle: .medium, timeStyle: .short))
        }

        if diagnostics.isEmpty { diagnostics.append("All readings returned real values from supported APIs.") }
        return (rows, diagnostics)
    }
}

struct UnionSystemInfoView: View {
    @State private var rows: [UnionSystemInfoRow] = []
    @State private var diagnostics: [String] = []

    var body: some View {
        List {
            Section {
                ForEach(rows) { row in
                    HStack {
                        Text(row.label)
                        Spacer()
                        Text(row.value)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.trailing)
                    }
                }
            } header: {
                Text("Live readings")
            } footer: {
                Text("Every value is read from this device through supported iOS APIs (uname, sysctl, host_statistics64, task_info, ProcessInfo). No kernel access and nothing simulated — a reading an API declines shows as “unavailable”.")
            }

            Section("Diagnostics") {
                ForEach(diagnostics, id: \.self) { line in
                    Text(line)
                        .font(.system(size: 12).monospaced())
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("System Info")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            Button("Refresh") { reload() }
        }
        .onAppear(perform: reload)
    }

    private func reload() {
        let result = UnionSystemInfo.gather()
        rows = result.rows
        diagnostics = result.diagnostics
    }
}
