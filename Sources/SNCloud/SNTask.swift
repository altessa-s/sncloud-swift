// Copyright 2026 ALTESSA SOLUTIONS INC.
// Use of this source code is governed by an MIT-style license that can be
// found in the LICENSE file.

import Foundation

/// A to-do list — what the service calls a task group.
///
/// Identifiers here are strings, not snowflakes: the service makes one as the
/// MD5 of the title and the time when the client names none, keeps whatever
/// the client names otherwise, and the default list of every account is `"1"`.
public struct SNTaskList: Sendable, Equatable, Identifiable {
    /// The list's identifier, kept as the service sends it.
    public let id: String
    /// The list's name as the tablet shows it.
    public let title: String
    /// When the list was last changed; `nil` when the service sent no time.
    public let modified: Date?
    /// When the list was created; `nil` when the service sent no time.
    public let created: Date?

    /// Creates a list value; the times default to `nil`.
    public init(id: String, title: String, modified: Date? = nil, created: Date? = nil) {
        self.id = id
        self.title = title
        self.modified = modified
        self.created = created
    }
}

/// Decoding of a list row, with times read from milliseconds.
extension SNTaskList: Decodable {
    /// The service's field names for a list row.
    private enum Keys: String, CodingKey {
        /// The fields of a list row.
        case taskListId, title, lastModified, createTime
    }

    /// Reads a list row; a missing title becomes an empty string.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: Keys.self)
        id = try container.decode(String.self, forKey: .taskListId)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        modified = container.time(.lastModified)
        created = container.time(.createTime)
    }
}

/// One task of a to-do list.
///
/// A value to change and hand back: `SNTaskClient.update(_:)` sends **all** of
/// it, because the service overwrites the title, the detail, the status, the
/// importance, the due and completion times, the links and the list on every
/// update — a field left out is a field cleared.
public struct SNTask: Sendable, Equatable, Identifiable {
    /// Empty for a task not yet created; the service names it then.
    public var id: String
    /// The list it is in. `nil` leaves it outside any — the service allows it.
    public var listID: String?
    /// What the task says, shown as its name in the to-do app.
    public var title: String
    /// The longer note under the title. `nil` is sent as an empty string.
    public var detail: String?
    /// `status` is `completed`; anything else — `needsAction`, or nothing — is
    /// not. Read from the status only: one client has seen a completion time on
    /// tasks that were not complete.
    public var isCompleted: Bool
    /// When the task is due. `nil` is sent as `0`, which the service reads as no due time.
    public var due: Date?
    /// When the task was completed, as the service recorded it.
    public var completed: Date?
    /// When it was last changed, by whoever changed it. Set by the client on
    /// each create and update, as the service expects.
    public var modified: Date?
    /// An RFC 5545 recurrence rule, as the service's own schema describes it.
    /// `nil` makes a recurring task a plain one on update.
    public var recurrence: String?
    /// Whether the tablet rings a reminder for the task; sent as `Y` or `N`.
    public var isReminderOn: Bool
    /// The service's own word for it; which values it takes is not on record.
    public var importance: String?
    /// What the task points at, as the service stores it: base64 of a JSON
    /// object naming a note — its app, file id, path, page and page id. Kept
    /// opaque, and handed back as it came.
    public var links: String?
    /// Where it sits in the lists the tablet shows. Handed back as it came.
    public var order: SNTaskOrder
    /// The occurrences of a recurring task the tablet has kept apart — one
    /// completed, say, while the rule goes on. Read only: the service's update
    /// does not write them, and its create cannot make one.
    public var occurrences: [SNTaskOccurrence]

    /// Creates a task; every field has a default except the title.
    public init(
        id: String = "",
        listID: String? = nil,
        title: String,
        detail: String? = nil,
        isCompleted: Bool = false,
        due: Date? = nil,
        completed: Date? = nil,
        modified: Date? = nil,
        recurrence: String? = nil,
        isReminderOn: Bool = false,
        importance: String? = nil,
        links: String? = nil,
        order: SNTaskOrder = SNTaskOrder(),
        occurrences: [SNTaskOccurrence] = []
    ) {
        self.id = id
        self.listID = listID
        self.title = title
        self.detail = detail
        self.isCompleted = isCompleted
        self.due = due
        self.completed = completed
        self.modified = modified
        self.recurrence = recurrence
        self.isReminderOn = isReminderOn
        self.importance = importance
        self.links = links
        self.order = order
        self.occurrences = occurrences
    }
}

/// The positions a task holds in the tablet's views: in its list, in the
/// planner and in "all", each for the open and the completed tasks, and when
/// each was last moved. Opaque to this package, and kept so that an update does
/// not lose them.
public struct SNTaskOrder: Sendable, Equatable {
    /// Position among the open tasks of the task's list.
    public var sort: Int?
    /// Position among the completed tasks of the task's list.
    public var sortCompleted: Int?
    /// Position among the tasks of the planner view.
    public var plannerSort: Int?
    /// Position among the open tasks of the "all" view.
    public var allSort: Int?
    /// Position among the completed tasks of the "all" view.
    public var allSortCompleted: Int?
    /// When `sort` was last moved, in milliseconds.
    public var sortTime: Int64?
    /// When `plannerSort` was last moved, in milliseconds.
    public var plannerSortTime: Int64?
    /// When `allSort` was last moved, in milliseconds.
    public var allSortTime: Int64?

    /// Creates an order from the eight positions and times; all default to `nil`.
    public init(
        sort: Int? = nil,
        sortCompleted: Int? = nil,
        plannerSort: Int? = nil,
        allSort: Int? = nil,
        allSortCompleted: Int? = nil,
        sortTime: Int64? = nil,
        plannerSortTime: Int64? = nil,
        allSortTime: Int64? = nil
    ) {
        self.sort = sort
        self.sortCompleted = sortCompleted
        self.plannerSort = plannerSort
        self.allSort = allSort
        self.allSortCompleted = allSortCompleted
        self.sortTime = sortTime
        self.plannerSortTime = plannerSortTime
        self.allSortTime = allSortTime
    }
}

/// The task's fields under the service's names. `planerSort` is its spelling.
enum TaskKeys: String, CodingKey {
    /// The identifiers, text, status, times and flags of a task.
    case taskId, taskListId, title, detail, status, dueTime, completedTime, lastModified
    /// The recurrence rule, the reminder flag, the importance, the links and the deletion mark.
    case recurrence, isReminderOn, importance, links, isDeleted
    /// The order fields; the planner ones use the service's `planer` spelling.
    case sort, sortCompleted, planerSort, allSort, allSortCompleted, sortTime, planerSortTime, allSortTime
    /// The id of a recurring task and the list of its occurrences.
    case recurrenceId, scheduleRecurTask
}

/// Decoding of a task row; unknown or malformed fields fall back to empty values.
extension SNTask: Decodable {
    /// Reads a task row, dropping occurrences the service marks as deleted.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: TaskKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        listID = container.text(.taskListId)
        title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        detail = container.text(.detail)
        isCompleted = container.text(.status) == SNTask.completedStatus
        due = container.time(.dueTime)
        completed = container.time(.completedTime)
        modified = container.time(.lastModified)
        recurrence = container.text(.recurrence)
        isReminderOn = container.flag(.isReminderOn) ?? false
        importance = container.text(.importance)
        links = container.text(.links)
        order = SNTaskOrder(container)
        let rows = try? container.decodeIfPresent([Marked<SNTaskOccurrence>].self, forKey: .scheduleRecurTask)
        occurrences = (rows ?? []).filter { !$0.deleted }.map(\.value)
    }

    /// The `status` value of a completed task.
    static let completedStatus = "completed"
    /// The `status` value of a task that is still open.
    static let openStatus = "needsAction"
}

/// Reading the order fields from a task or occurrence row.
extension SNTaskOrder {
    /// The order fields, from a task's row or an occurrence's.
    init(_ container: KeyedDecodingContainer<TaskKeys>) {
        func position(_ key: TaskKeys) -> Int? { container.integer(key).map(Int.init) }
        self.init(
            sort: position(.sort),
            sortCompleted: position(.sortCompleted),
            plannerSort: position(.planerSort),
            allSort: position(.allSort),
            allSortCompleted: position(.allSortCompleted),
            sortTime: container.integer(.sortTime),
            plannerSortTime: container.integer(.planerSortTime),
            allSortTime: container.integer(.allSortTime)
        )
    }
}

/// One occurrence of a recurring task that has a state of its own: its due
/// time, whether it is done, and where it sits.
public struct SNTaskOccurrence: Sendable, Equatable, Identifiable {
    /// The occurrence's own identifier, not the recurring task's.
    public let id: String
    /// The recurring task it is an occurrence of.
    public let taskID: String
    /// The list the occurrence belongs to, when the row names one.
    public let listID: String?
    /// Whether this occurrence is done while the recurring rule goes on.
    public let isCompleted: Bool
    /// When this occurrence is due.
    public let due: Date?
    /// When this occurrence was completed.
    public let completed: Date?
    /// When this occurrence was last changed.
    public let modified: Date?
    /// The occurrence's positions in the tablet's views.
    public let order: SNTaskOrder

    /// Creates an occurrence from the recurring task's identifier and its own state.
    public init(
        id: String,
        taskID: String,
        listID: String? = nil,
        isCompleted: Bool = false,
        due: Date? = nil,
        completed: Date? = nil,
        modified: Date? = nil,
        order: SNTaskOrder = SNTaskOrder()
    ) {
        self.id = id
        self.taskID = taskID
        self.listID = listID
        self.isCompleted = isCompleted
        self.due = due
        self.completed = completed
        self.modified = modified
        self.order = order
    }
}

/// Decoding of an occurrence row.
extension SNTaskOccurrence: Decodable {
    /// `ScheduleRecurTaskDO`: the occurrence's own `taskId`, and the recurring
    /// task's as `recurrenceId`.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: TaskKeys.self)
        id = try container.decodeIfPresent(String.self, forKey: .taskId) ?? ""
        taskID = container.text(.recurrenceId) ?? ""
        listID = container.text(.taskListId)
        isCompleted = container.text(.status) == SNTask.completedStatus
        due = container.time(.dueTime)
        completed = container.time(.completedTime)
        modified = container.time(.lastModified)
        order = SNTaskOrder(container)
    }
}

/// A task as the service takes it, whole: every field the update overwrites is
/// sent, and the times go as milliseconds.
struct TaskBody: Encodable {
    /// The task to send.
    let task: SNTask
    /// The change time stamped on the request, in milliseconds.
    let lastModified: Int64

    /// Writes every field of the task, dropping `taskId` while the id is empty.
    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: TaskKeys.self)

        if !task.id.isEmpty { try container.encode(task.id, forKey: .taskId) }

        try container.encodeIfPresent(task.listID, forKey: .taskListId)
        try container.encode(task.title, forKey: .title)
        try container.encode(task.detail ?? "", forKey: .detail)
        try container.encode(task.isCompleted ? SNTask.completedStatus : SNTask.openStatus, forKey: .status)
        try container.encode(task.due?.milliseconds ?? 0, forKey: .dueTime)
        try container.encodeIfPresent(task.completed?.milliseconds, forKey: .completedTime)
        try container.encode(lastModified, forKey: .lastModified)
        // Sent empty rather than left out: the service keeps the old rule when
        // the field is missing, and there would be no way to drop one.
        try container.encode(task.recurrence ?? "", forKey: .recurrence)
        try container.encode(task.isReminderOn ? "Y" : "N", forKey: .isReminderOn)
        try container.encodeIfPresent(task.importance, forKey: .importance)
        try container.encodeIfPresent(task.links, forKey: .links)
        try container.encodeIfPresent(task.order.sort, forKey: .sort)
        try container.encodeIfPresent(task.order.sortCompleted, forKey: .sortCompleted)
        try container.encodeIfPresent(task.order.plannerSort, forKey: .planerSort)
        try container.encodeIfPresent(task.order.allSort, forKey: .allSort)
        try container.encodeIfPresent(task.order.allSortCompleted, forKey: .allSortCompleted)
        try container.encodeIfPresent(task.order.sortTime, forKey: .sortTime)
        try container.encodeIfPresent(task.order.plannerSortTime, forKey: .planerSortTime)
        try container.encodeIfPresent(task.order.allSortTime, forKey: .allSortTime)
    }
}
