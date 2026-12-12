// SPDX-License-Identifier: Apache-2.0
//
// Reading the Mac's memory: the budget's inputs and the figures check 2 can
// use for what the Mac can spare.
//
// Two candidates for "what the Mac can spare" (plan §5, O5):
//   - strict: free + purgeable pages. On this Mac it's almost always about
//     0.1 GB, because macOS fills spare memory with file cache.
//   - available: the kernel's own estimate, `kern.memorystatus_level`, the
//     percentage of memory it could make available, file cache included.
// M3 measures which one predicts trouble when a model loads.

import Darwin
import Foundation
import Metal

public struct MemorySample: Sendable, Equatable {
    public var physical: Int64
    public var gpuWorkingSetLimit: Int64
    public var freeBytes: Int64
    public var purgeableBytes: Int64
    /// File-backed pages macOS could drop. Shown, not counted, until the
    /// measurement says it's safe.
    public var fileCacheBytes: Int64
    public var compressedBytes: Int64
    /// `kern.memorystatus_level`, 0–100.
    public var availablePercent: Int
    public var pressure: MemoryPressure
    public var swapUsed: Int64

    public var strictSpare: Int64 { freeBytes + purgeableBytes }
    public var kernelAvailable: Int64 { physical * Int64(availablePercent) / 100 }
}

public enum SystemMemory {
    public static func physical() -> Int64 {
        Int64(ProcessInfo.processInfo.physicalMemory)
    }

    /// Metal's recommended working-set size: the GPU's limit.
    public static func gpuWorkingSetLimit() -> Int64 {
        guard let device = MTLCreateSystemDefaultDevice() else { return physical() * 2 / 3 }
        return Int64(device.recommendedMaxWorkingSetSize)
    }

    public static func budget(reserveGB: Double) -> MemoryBudget {
        MemoryBudget(
            gpuWorkingSetLimit: gpuWorkingSetLimit(),
            physicalMemory: physical(),
            reserve: Int64(reserveGB * Double(MemoryUnits.gb))
        )
    }

    static func sysctlInt(_ name: String) -> Int? {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
        return Int(value)
    }

    public static func pressure() -> MemoryPressure {
        MemoryPressure(rawValue: sysctlInt("kern.memorystatus_vm_pressure_level") ?? 1) ?? .normal
    }

    public static func sample() -> MemorySample {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var pageSize: vm_size_t = 0
        host_page_size(mach_host_self(), &pageSize)
        let page = Int64(pageSize)
        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)

        let ok = result == KERN_SUCCESS
        return MemorySample(
            physical: physical(),
            gpuWorkingSetLimit: gpuWorkingSetLimit(),
            freeBytes: ok ? Int64(stats.free_count) * page : 0,
            purgeableBytes: ok ? Int64(stats.purgeable_count) * page : 0,
            fileCacheBytes: ok ? Int64(stats.external_page_count) * page : 0,
            compressedBytes: ok ? Int64(stats.compressor_page_count) * page : 0,
            availablePercent: sysctlInt("kern.memorystatus_level") ?? 0,
            pressure: pressure(),
            swapUsed: Int64(swap.xsu_used)
        )
    }

    /// A process's physical footprint, which on Apple silicon includes its
    /// GPU buffers (research §7).
    public static func footprint(pid: pid_t) -> Int64? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return rc == 0 ? Int64(info.ri_phys_footprint) : nil
    }

    /// The most a process's footprint has been over its life: the kernel's
    /// own record, which catches transient peaks a later sample misses.
    public static func lifetimePeakFootprint(pid: pid_t) -> Int64? {
        var info = rusage_info_v4()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return rc == 0 ? Int64(info.ri_lifetime_max_phys_footprint) : nil
    }
}
