import Darwin
import Foundation

/// How busy the Studio is right now, for `HousekeepingSchedule.Conditions` (replaced in tests).
struct LoadProbe: Sendable {
    /// The 1-minute load average divided by the number of cores.
    var loadPerCore: @Sendable () -> Double
    /// Thermal state nominal or fair.
    var thermalIsCalm: @Sendable () -> Bool

    static let system = LoadProbe(
        loadPerCore: { perCore(load: loadAverage(), cores: ProcessInfo.processInfo.activeProcessorCount) },
        thermalIsCalm: { isCalm(ProcessInfo.processInfo.thermalState) })

    /// The 1-minute load average, nil when the system does not give it.
    static func loadAverage(_ read: (UnsafeMutablePointer<Double>?, Int32) -> Int32 = getloadavg) -> Double? {
        var loads = [Double](repeating: 0, count: 1)
        return read(&loads, 1) == 1 ? loads[0] : nil
    }

    /// A load that is unknown, or a core count that makes no sense, reads as busy.
    static func perCore(load: Double?, cores: Int) -> Double {
        guard let load, cores > 0 else { return .infinity }
        return load / Double(cores)
    }

    static func isCalm(_ state: ProcessInfo.ThermalState) -> Bool {
        state == .nominal || state == .fair
    }
}
