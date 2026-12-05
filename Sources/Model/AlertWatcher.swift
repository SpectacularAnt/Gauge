import Foundation

/// Decides when something is worth interrupting you for.
///
/// Every rule here exists to stop Gauge becoming the thing you learn to
/// ignore. Two ideas do most of that work:
///
/// - **Sustained, not instantaneous.** A limit crossed for one reading is a
///   compiler starting up. The same limit held for five minutes is something
///   worth knowing about. Nothing is said until a condition has lasted.
/// - **Said once.** Having spoken about a program, it stays quiet about that
///   program for an hour, however long the condition lasts. The Apps tab is
///   there for anyone who wants the running total.
///
/// It deliberately knows nothing about how a notification is delivered — it
/// calls `deliver`. That keeps the decisions testable without putting anything
/// on screen.
final class AlertWatcher {

    struct Settings: Equatable {
        var appAlerts = false
        /// How long a program must stay over a limit before it is mentioned.
        var sustained: TimeInterval = 5 * 60
        var lowDisk = false
        var thermal = false
        /// Health alerts: worn parts rather than busy ones.
        var batteryHealth = false
        var batteryHealthLimit: Double = 80
        var driveHealth = false
        var driveHealthLimit: Double = 50
        /// Temperatures in messages follow the Settings choice.
        var fahrenheit = false

        /// Whether two settings differ in their health alerts, which are
        /// remembered separately from the rest.
        func healthDiffers(from other: Settings) -> Bool {
            batteryHealth != other.batteryHealth
                || batteryHealthLimit != other.batteryHealthLimit
                || driveHealth != other.driveHealth
                || driveHealthLimit != other.driveHealthLimit
        }
    }

    var settings = Settings()

    /// Called with a title and a body when something deserves saying.
    var deliver: (String, String) -> Void = { _, _ in }

    /// Below this much free space, the disk counts as filling up. Chosen as a
    /// round number large enough that there is still time to do something: an
    /// update needs a few gigabytes of room.
    static let lowDiskBytes: UInt64 = 10 * 1_073_741_824

    /// Having said something, it stays quiet about the same thing this long.
    static let repeatAfter: TimeInterval = 60 * 60

    /// Worn parts do not recover, so a health alert repeats far less often: a
    /// reminder a week, not one an hour.
    static let healthRepeatAfter: TimeInterval = 7 * 24 * 60 * 60

    /// When each health alert last went out, keyed `battery` or `drive:<name>`.
    ///
    /// Unlike everything else here this outlives a restart — the caller saves
    /// it — because otherwise a worn battery would be announced afresh at
    /// every login, which is nagging rather than telling.
    var healthSaid: [String: Date] = [:]
    var healthSaidChanged: ([String: Date]) -> Void = { _ in }

    // Keyed on the program's name rather than its process id, because a
    // program that relaunches gets a new id and is still the same nuisance.
    private var overSince: [String: Date] = [:]
    private var lastSaid: [String: Date] = [:]

    private var diskSaidAt: Date?
    private var thermalSaidAt: Date?

    /// Looks at one reading and says whatever that reading has earned.
    func evaluate(apps: [AppRow],
                  snapshot: Snapshot,
                  system: SystemReading,
                  drives: [DriveHealth] = [],
                  limits: AlertLimits,
                  now: Date = Date()) {
        snapshotSwap = snapshot.memory.swapUsed
        checkApps(apps, limits: limits, now: now)
        checkDisk(snapshot.storage, now: now)
        checkThermals(system, snapshot: snapshot, apps: apps, now: now)
        checkBatteryHealth(snapshot.power, now: now)
        checkDriveHealth(drives, now: now)
    }

    /// Lets a health alert speak again straight away. Used when its switch or
    /// its limit changes, so that turning it on for a part that is already
    /// worn says so at once rather than a week later.
    func forgetHealthAlerts() {
        healthSaid.removeAll()
        healthSaidChanged(healthSaid)
    }

    /// Forgets everything it has seen. Used when the settings change, so that
    /// turning a notification on does not immediately fire for a condition
    /// that was already running while it was off.
    func reset() {
        overSince.removeAll()
        lastSaid.removeAll()
        diskSaidAt = nil
        thermalSaidAt = nil
    }

    // MARK: - Programs over a limit

    private func checkApps(_ apps: [AppRow], limits: AlertLimits, now: Date) {
        guard settings.appAlerts else {
            overSince.removeAll()
            return
        }
        // An app can appear more than once — Chrome's helpers share a name —
        // so the worst offender under each name stands for it.
        var alerting: [String: AppRow] = [:]
        for app in apps where app.isAlerting {
            if let existing = alerting[app.name], existing.cpuPercent >= app.cpuPercent { continue }
            alerting[app.name] = app
        }

        // Anything that has stopped is no longer building up time.
        for name in overSince.keys where alerting[name] == nil {
            overSince.removeValue(forKey: name)
        }

        for (name, app) in alerting {
            let since = overSince[name] ?? now
            overSince[name] = since
            guard now.timeIntervalSince(since) >= settings.sustained else { continue }
            if let said = lastSaid[name], now.timeIntervalSince(said) < Self.repeatAfter { continue }
            lastSaid[name] = now

            let message = Self.appMessage(app, limits: limits, minutes: Int((settings.sustained / 60).rounded()),
                                          owner: ProcessOwner.find(pid: app.pid,
                                                                   details: ProcessInspector.details(for: app.pid)))
            deliver(message.title, message.body)
        }
    }

    /// What a busy program is doing, in numbers against your limits, and what
    /// it belongs to, since a name like "mds_stores" says nothing by itself.
    static func appMessage(_ app: AppRow, limits: AlertLimits, minutes: Int,
                           owner: ProcessOwner?) -> (title: String, body: String) {
        // The worst figure leads the title; every limit crossed is listed.
        let order: [AppAlert] = [.cpu, .gpu, .memory, .power].filter { app.alerts.contains($0) }
        func reading(_ alert: AppAlert) -> String {
            switch alert {
            case .cpu:    return "\(Int(app.cpuPercent.rounded()))% CPU"
            case .gpu:    return "\(Int(app.gpuPercent.rounded()))% of the GPU"
            case .memory: return "\(Format.memory(app.memoryBytes)) of memory"
            case .power:  return "an energy impact of \(Int(app.energyImpact.rounded()))"
            }
        }
        func limit(_ alert: AppAlert) -> String {
            switch alert {
            case .cpu:    return "\(Int(limits.cpu))%"
            case .gpu:    return "\(Int(limits.gpu))%"
            case .memory: return AlertLimits.describe(limits.memory)
            case .power:  return "\(Int(limits.power))"
            }
        }
        let title = "\(app.name) is using \(order.first.map(reading) ?? "a lot")"
        let crossed = order.map { "\(reading($0)) (your limit is \(limit($0)))" }
        var body = "It has been using \(Self.list(crossed)) for the last \(minutes) "
            + "minute\(minutes == 1 ? "" : "s")."
        if let owner, owner.relation != .itself {
            body += " It is \(owner.description)."
        }
        body += " Gauge's Apps tab can show it or quit it."
        return (title, body)
    }

    /// "a", "a and b", "a, b and c".
    static func list(_ items: [String]) -> String {
        guard items.count > 1 else { return items.first ?? "" }
        return items.dropLast().joined(separator: ", ") + " and " + (items.last ?? "")
    }

    // MARK: - The disk filling up

    private func checkDisk(_ storage: StorageReading, now: Date) {
        guard settings.lowDisk, storage.total > 0 else { return }
        guard storage.free < Self.lowDiskBytes else {
            // Back above the line: ready to speak again if it drops below.
            diskSaidAt = nil
            return
        }
        if let said = diskSaidAt, now.timeIntervalSince(said) < Self.repeatAfter { return }
        diskSaidAt = now
        let message = Self.diskMessage(storage, swapUsed: snapshotSwap, clearable: Self.clearableSpace())
        deliver(message.title, message.body)
    }

    /// Swap in use, from the reading being looked at. Set by `evaluate`.
    private var snapshotSwap: UInt64 = 0

    /// What macOS could free by itself, such as caches it is keeping only
    /// because there was room: the gap between the free space it reports to
    /// someone saving something important and the plain free space.
    static func clearableSpace() -> UInt64 {
        let values = try? URL(fileURLWithPath: "/").resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
        ])
        guard let important = values?.volumeAvailableCapacityForImportantUsage,
              let plain = values?.volumeAvailableCapacity, important > Int64(plain)
        else { return 0 }
        return UInt64(important - Int64(plain))
    }

    /// Why little free space matters, and what is known about where it went,
    /// without looking through your folders: that would set off macOS's
    /// "Gauge would like to access your Documents" prompts.
    static func diskMessage(_ storage: StorageReading, swapUsed: UInt64,
                            clearable: UInt64) -> (title: String, body: String) {
        let title = "Only \(Format.bytes(storage.free)) free on your Mac"
        var body = "Your disk is \(Int((storage.usedFraction * 100).rounded()))% full, leaving less "
            + "than the \(Format.bytes(lowDiskBytes, decimals: 0)) macOS needs for updates and for "
            + "moving memory onto the disk when it runs short."
        if swapUsed >= 1_073_741_824 {
            body += " Memory moved onto the disk is taking \(Format.bytes(swapUsed)) of it right now."
        }
        if clearable >= 1_073_741_824 {
            body += " macOS can clear about \(Format.bytes(clearable)) of caches by itself when it needs to."
        }
        body += " System Settings > General > Storage shows what is using the space."
        return (title, body)
    }

    // MARK: - Worn parts

    private func checkBatteryHealth(_ power: PowerReading, now: Date) {
        guard settings.batteryHealth, let health = power.healthPercentage else { return }
        let limit = settings.batteryHealthLimit
        if health < limit {
            let message = Self.batteryMessage(health: health, limit: limit, cycles: power.cycleCount)
            sayHealth(key: "battery", now: now, title: message.title, body: message.body)
        } else if health >= limit + 1 {
            // A battery's estimate wobbles by a point or so after a full
            // charge, so it has to be clearly back above the line before the
            // alert is ready to fire again.
            forgetHealth("battery")
        }
    }

    static func batteryMessage(health: Double, limit: Double, cycles: Int?) -> (title: String, body: String) {
        let percent = Int(health.rounded())
        var body = "It now holds \(percent)% of the charge it held when new, below your limit "
            + "of \(Int(limit))%."
        if let cycles {
            body += " Batteries wear with use, and this one has been through \(Format.count(cycles)) "
                + "charge cycles."
        }
        body += " A worn battery runs down sooner. Apple considers one worn below 80%, and can "
            + "replace it."
        return ("Battery health is down to \(percent)%", body)
    }

    private func checkDriveHealth(_ drives: [DriveHealth], now: Date) {
        guard settings.driveHealth else { return }
        let limit = settings.driveHealthLimit
        for drive in drives {
            let key = "drive:\(drive.name)"

            // The drive's own alarm comes first and ignores the limit: a
            // drive that says it has gone read-only is in trouble at 99%.
            if !drive.warnings.isEmpty {
                let message = Self.driveFaultMessage(drive)
                sayHealth(key: key + ":fault", now: now, title: message.title, body: message.body)
            } else {
                forgetHealth(key + ":fault")
            }

            if Double(drive.healthPercent) < limit {
                let message = Self.driveWearMessage(drive, limit: limit)
                sayHealth(key: key, now: now, title: message.title, body: message.body)
            } else {
                forgetHealth(key)
            }
        }
    }

    static func driveFaultMessage(_ drive: DriveHealth) -> (title: String, body: String) {
        let what = drive.isInternal ? "Your Mac's SSD" : drive.name
        return ("\(what) is reporting a problem",
                drive.warnings.map { $0 + "." }.joined(separator: " ")
                + " The drive raised this alarm itself, which is serious "
                + "whatever its health percentage. Back up anything important now.")
    }

    static func driveWearMessage(_ drive: DriveHealth, limit: Double) -> (title: String, body: String) {
        let what = drive.isInternal ? "Your Mac's SSD" : drive.name
        return ("\(what) is down to \(drive.healthPercent)% health",
                "It has used \(drive.percentUsed)% of the writing it is rated for, past your limit "
                + "of \(Int(limit))% health. SSDs wear out from being written to, and this one has "
                + "written \(Format.decimalBytes(drive.dataWritten)) over \(Format.count(drive.powerOnHours)) "
                + "hours. Keep your backups current and plan for a replacement.")
    }

    private func sayHealth(key: String, now: Date, title: String, body: String) {
        if let said = healthSaid[key], now.timeIntervalSince(said) < Self.healthRepeatAfter { return }
        healthSaid[key] = now
        healthSaidChanged(healthSaid)
        deliver(title, body)
    }

    private func forgetHealth(_ key: String) {
        guard healthSaid[key] != nil else { return }
        healthSaid.removeValue(forKey: key)
        healthSaidChanged(healthSaid)
    }

    // MARK: - Running hot

    private func checkThermals(_ system: SystemReading, snapshot: Snapshot, apps: [AppRow], now: Date) {
        guard settings.thermal else { return }
        // Only the two states that mean the Mac is slowing itself down. "Warm"
        // is ordinary under any real load and would fire every day.
        let isHot = system.thermalState == .serious || system.thermalState == .critical
        guard isHot else {
            thermalSaidAt = nil
            return
        }
        if let said = thermalSaidAt, now.timeIntervalSince(said) < Self.repeatAfter { return }
        thermalSaidAt = now
        let message = Self.thermalMessage(critical: system.thermalState == .critical,
                                          snapshot: snapshot, apps: apps,
                                          fahrenheit: settings.fahrenheit)
        deliver(message.title, message.body)
    }

    /// How hot, and the programs doing the most work, which are what is
    /// heating it. Without the program list (only read while something needs
    /// it), the overall CPU and GPU load stand in.
    static func thermalMessage(critical: Bool, snapshot: Snapshot, apps: [AppRow],
                               fahrenheit: Bool) -> (title: String, body: String) {
        let title = critical ? "Your Mac is hot and slowing itself down" : "Your Mac is running hot"
        var body = critical
            ? "macOS is slowing the Mac down to cool it off."
            : "macOS says the Mac is hot and may start slowing down."
        if let chip = snapshot.temperatures.hottestDie {
            body += " The chip is at \(Format.temperature(chip, fahrenheit: fahrenheit))."
        }
        let busiest = apps
            .sorted { $0.cpuPercent + $0.gpuPercent > $1.cpuPercent + $1.gpuPercent }
            .filter { $0.cpuPercent >= 10 || $0.gpuPercent >= 10 }
            .prefix(3)
        if !busiest.isEmpty {
            let named = busiest.map { app -> String in
                var parts = ["\(Int(app.cpuPercent.rounded()))% CPU"]
                if app.gpuPercent >= 10 { parts.append("\(Int(app.gpuPercent.rounded()))% GPU") }
                return "\(app.name) (\(parts.joined(separator: ", ")))"
            }
            body += " Working hardest: \(list(named)). Quitting or pausing the busiest will let it cool."
        } else {
            var load = ["the CPU is \(Int((snapshot.cpu.total * 100).rounded()))% busy"]
            if let gpu = snapshot.gpu.utilization { load.append("the GPU \(Int((gpu * 100).rounded()))%") }
            body += " Right now \(list(load)). Gauge's Apps tab shows which programs are doing the work."
        }
        return (title, body)
    }
}
