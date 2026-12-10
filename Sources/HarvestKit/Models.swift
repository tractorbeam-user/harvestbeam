import Foundation

/// A `{ "id": …, "name": … }` reference as Harvest embeds it in most objects.
public struct NamedRef: Codable, Hashable, Sendable {
    public let id: Int
    public let name: String

    public init(id: Int, name: String) {
        self.id = id
        self.name = name
    }
}

/// Identifies something you can track time against: a task within a project.
public struct TaskKey: Hashable, Codable, Sendable, CustomStringConvertible {
    public let projectID: Int
    public let taskID: Int

    public init(projectID: Int, taskID: Int) {
        self.projectID = projectID
        self.taskID = taskID
    }

    public init?(_ string: String) {
        let parts = string.split(separator: ":")
        guard parts.count == 2, let p = Int(parts[0]), let t = Int(parts[1]) else { return nil }
        self.init(projectID: p, taskID: t)
    }

    public var description: String { "\(projectID):\(taskID)" }
}

/// A project + task pair the signed-in user is assigned to.
public struct TrackableTask: Identifiable, Hashable, Sendable {
    public let project: NamedRef
    public let projectCode: String?
    public let client: NamedRef?
    public let task: NamedRef

    public init(project: NamedRef, projectCode: String? = nil, client: NamedRef?, task: NamedRef) {
        self.project = project
        self.projectCode = projectCode
        self.client = client
        self.task = task
    }

    public var key: TaskKey { TaskKey(projectID: project.id, taskID: task.id) }
    public var id: TaskKey { key }

    /// "[LP-DP-01] LP Analyst" → ("LP-DP-01", "LP Analyst"), for showing the
    /// code apart from the name. Names without a leading code come back whole.
    public var projectNameParts: (code: String?, name: String) {
        let full = project.name
        guard full.hasPrefix("["), let close = full.firstIndex(of: "]") else { return (nil, full) }
        let code = full[full.index(after: full.startIndex)..<close]
        let rest = full[full.index(after: close)...].trimmingCharacters(in: .whitespaces)
        guard !code.isEmpty, !rest.isEmpty else { return (nil, full) }
        return (String(code), rest)
    }

    /// The project code, from Harvest's code field or the name's "[CODE]".
    public var code: String? {
        if let projectCode, !projectCode.isEmpty { return projectCode }
        return projectNameParts.code
    }

    /// A to Z by project code (TB-DP-01 before TB-DP-02, numbers in order),
    /// then project name and task. Tasks without a code go after those with one.
    public static func byCode(_ tasks: [TrackableTask]) -> [TrackableTask] {
        tasks.sorted { a, b in
            switch (a.code, b.code) {
            case let (x?, y?) where x.localizedStandardCompare(y) != .orderedSame:
                return x.localizedStandardCompare(y) == .orderedAscending
            case (.some, nil): return true
            case (nil, .some): return false
            default: break
            }
            let pa = a.projectNameParts.name, pb = b.projectNameParts.name
            if pa.localizedStandardCompare(pb) != .orderedSame { return pa.localizedStandardCompare(pb) == .orderedAscending }
            return a.task.name.localizedStandardCompare(b.task.name) == .orderedAscending
        }
    }

    /// "Website Redesign · Acme Co"
    public var subtitle: String {
        [project.name, client?.name].compactMap { $0 }.joined(separator: " · ")
    }
}

public struct HarvestUser: Codable, Sendable, Equatable {
    public let id: Int
    public let firstName: String
    public let lastName: String
    public let email: String
    /// Hours a week you're expected to track, in seconds (Harvest's default is 35h).
    public let weeklyCapacity: Int?

    public init(id: Int, firstName: String, lastName: String, email: String, weeklyCapacity: Int? = nil) {
        self.id = id
        self.firstName = firstName
        self.lastName = lastName
        self.email = email
        self.weeklyCapacity = weeklyCapacity
    }
}

public struct Company: Codable, Sendable, Equatable {
    /// e.g. https://acme.harvestapp.com
    public let baseUri: String
    public let name: String
    public let wantsTimestampTimers: Bool?
    /// "Monday", "Sunday" or "Saturday".
    public let weekStartDay: String?

    public init(baseUri: String, name: String, wantsTimestampTimers: Bool? = false, weekStartDay: String? = "Monday") {
        self.baseUri = baseUri
        self.name = name
        self.wantsTimestampTimers = wantsTimestampTimers
        self.weekStartDay = weekStartDay
    }

    /// `Calendar`-style weekday the account's weeks start on (2 = Monday).
    public var firstWeekday: Int {
        switch weekStartDay?.lowercased() {
        case "sunday": return 1
        case "saturday": return 7
        default: return 2
        }
    }
}

public struct HarvestAccount: Codable, Sendable, Identifiable, Hashable {
    public let id: Int
    public let name: String
    public let product: String

    public init(id: Int, name: String, product: String = "harvest") {
        self.id = id
        self.name = name
        self.product = product
    }
}

public struct ProjectAssignment: Codable, Sendable {
    public struct Project: Codable, Sendable {
        public let id: Int
        public let name: String
        public let code: String?

        public init(id: Int, name: String, code: String? = nil) {
            self.id = id
            self.name = name
            self.code = code
        }
    }

    public struct TaskAssignment: Codable, Sendable {
        public let id: Int
        public let isActive: Bool
        public let task: NamedRef

        public init(id: Int, isActive: Bool = true, task: NamedRef) {
            self.id = id
            self.isActive = isActive
            self.task = task
        }
    }

    public let id: Int
    public let isActive: Bool
    public let project: Project
    public let client: NamedRef?
    public let taskAssignments: [TaskAssignment]

    public init(id: Int, isActive: Bool = true, project: Project, client: NamedRef?, taskAssignments: [TaskAssignment]) {
        self.id = id
        self.isActive = isActive
        self.project = project
        self.client = client
        self.taskAssignments = taskAssignments
    }

    /// Flattens assignments into one row per active project/task pair.
    public static func trackableTasks(from assignments: [ProjectAssignment]) -> [TrackableTask] {
        assignments
            .filter(\.isActive)
            .flatMap { a in
                a.taskAssignments.filter(\.isActive).map { ta in
                    TrackableTask(
                        project: NamedRef(id: a.project.id, name: a.project.name),
                        projectCode: a.project.code.flatMap { $0.isEmpty ? nil : $0 },
                        client: a.client,
                        task: ta.task
                    )
                }
            }
    }
}

public struct TimeEntry: Codable, Identifiable, Hashable, Sendable {
    public let id: Int
    public let spentDate: LocalDate
    public let project: NamedRef
    public let task: NamedRef
    public let client: NamedRef?
    public let hours: Double
    public let hoursWithoutTimer: Double?
    public let notes: String?
    public let isRunning: Bool
    public let timerStartedAt: Date?
    /// "9:00am", on accounts that track start and end times.
    public let startedTime: String?
    public let endedTime: String?
    public let createdAt: Date
    public let updatedAt: Date
    /// Harvest won't let a locked entry change: it's approved, invoiced, or
    /// in a period an admin has closed.
    public let isLocked: Bool?
    /// Harvest's own wording for why, e.g. "Item Invoiced and Approved".
    public let lockedReason: String?
    /// Approved through timesheet approval.
    public let isClosed: Bool?
    /// On an invoice.
    public let isBilled: Bool?
    public let invoice: InvoiceRef?
    /// Harvest's billable flag for the entry; nil from older data or demo
    /// entries that don't say.
    public let billable: Bool?

    public struct InvoiceRef: Codable, Hashable, Sendable {
        public let id: Int
        public let number: String?

        public init(id: Int, number: String?) {
            self.id = id
            self.number = number
        }
    }

    public init(
        id: Int, spentDate: LocalDate, project: NamedRef, task: NamedRef, client: NamedRef?,
        hours: Double, hoursWithoutTimer: Double? = nil, notes: String? = nil, isRunning: Bool = false,
        timerStartedAt: Date? = nil, startedTime: String? = nil, endedTime: String? = nil,
        createdAt: Date = .now, updatedAt: Date = .now,
        isLocked: Bool? = nil, lockedReason: String? = nil, isClosed: Bool? = nil, isBilled: Bool? = nil,
        invoice: InvoiceRef? = nil, billable: Bool? = nil
    ) {
        self.id = id
        self.spentDate = spentDate
        self.project = project
        self.task = task
        self.client = client
        self.hours = hours
        self.hoursWithoutTimer = hoursWithoutTimer
        self.notes = notes
        self.isRunning = isRunning
        self.timerStartedAt = timerStartedAt
        self.startedTime = startedTime
        self.endedTime = endedTime
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.isLocked = isLocked
        self.lockedReason = lockedReason
        self.isClosed = isClosed
        self.isBilled = isBilled
        self.invoice = invoice
        self.billable = billable
    }

    public var key: TaskKey { TaskKey(projectID: project.id, taskID: task.id) }

    /// This entry as it'll be once its timer stops at `now`.
    func locallyStopped(at now: Date) -> TimeEntry {
        copy(hours: elapsed(at: now) / 3600, hoursWithoutTimer: nil, isRunning: false, timerStartedAt: nil, updatedAt: now)
    }

    /// This entry as it'll be once its timer restarts at `now`.
    func locallyRestarted(at now: Date) -> TimeEntry {
        copy(hours: hours, hoursWithoutTimer: hours, isRunning: true, timerStartedAt: now, updatedAt: now)
    }

    private func copy(hours: Double, hoursWithoutTimer: Double?, isRunning: Bool, timerStartedAt: Date?, updatedAt: Date) -> TimeEntry {
        TimeEntry(id: id, spentDate: spentDate, project: project, task: task, client: client, hours: hours,
                  hoursWithoutTimer: hoursWithoutTimer, notes: notes, isRunning: isRunning, timerStartedAt: timerStartedAt,
                  startedTime: startedTime, endedTime: endedTime, createdAt: createdAt, updatedAt: updatedAt,
                  isLocked: isLocked, lockedReason: lockedReason, isClosed: isClosed, isBilled: isBilled,
                  invoice: invoice, billable: billable)
    }

    /// Seconds tracked, counting a running timer up to `now`.
    public func elapsed(at now: Date = .now) -> TimeInterval {
        guard isRunning, let started = timerStartedAt else { return hours * 3600 }
        return (hoursWithoutTimer ?? 0) * 3600 + max(0, now.timeIntervalSince(started))
    }
}

extension TimeEntry {
    /// Why Harvest won't let this entry change, in words for the person
    /// looking at it; nil when it can be edited.
    public var lock: EntryLock? {
        guard isLocked == true || isBilled == true || isClosed == true else { return nil }
        if isBilled == true {
            let number = invoice?.number.map { "invoice #\($0)" } ?? "an invoice"
            return EntryLock(
                kind: .invoiced, title: "Invoiced",
                detail: "This time is on \(number), so Harvest won't let it change. To edit it, ask an admin to take it off the invoice."
            )
        }
        if isClosed == true {
            return EntryLock(
                kind: .approved, title: "Approved",
                detail: "This timesheet has been approved, so Harvest won't let it change. To edit it, ask whoever approved it to unapprove it."
            )
        }
        return EntryLock(
            kind: .locked, title: "Locked",
            detail: (lockedReason.map { "Harvest says: \($0)." } ?? "An admin has locked this time period.")
                + " To edit it, ask an admin to unlock it."
        )
    }
}

public struct EntryLock: Hashable, Sendable {
    public enum Kind: Sendable { case invoiced, approved, locked }
    public let kind: Kind
    public let title: String
    public let detail: String
}
