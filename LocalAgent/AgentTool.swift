import Foundation
import UIKit
import EventKit

enum ToolError: LocalizedError {
    case badArgument(String)
    case noPermission(String)
    case notSupported(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .badArgument(let name):
            return "参数不对：" + name
        case .noPermission(let what):
            return "没有" + what + "权限，去系统设置里打开"
        case .notSupported(let what):
            return what
        case .failed(let why):
            return why
        }
    }
}

struct AgentToolSpec {
    let name: String
    let title: String
    let usage: String
    let requiresConfirmation: Bool
    let argKeys: [String]
}

protocol AgentTool {
    var spec: AgentToolSpec { get }
    func run(args: [String: String], completion: @escaping (Result<String, Error>) -> Void)
}

// MARK: - 打开链接

struct OpenURLTool: AgentTool {
    let spec = AgentToolSpec(name: "open.url",
                             title: "打开链接",
                             usage: "打开网页或唤起别的 App。参数 url 必须是完整地址，支持 https://、maps://、tel://、sms:// 等。",
                             requiresConfirmation: true,
                             argKeys: ["url"])

    func run(args: [String: String], completion: @escaping (Result<String, Error>) -> Void) {
        guard let raw = args["url"], !raw.isEmpty else {
            completion(.failure(ToolError.badArgument("url 为空")))
            return
        }
        guard let url = URL(string: raw) else {
            completion(.failure(ToolError.badArgument("url 不是合法地址")))
            return
        }
        if !UIApplication.shared.canOpenURL(url) {
            completion(.failure(ToolError.notSupported("这台设备打不开这个地址：" + raw)))
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if ok {
                completion(.success("已打开 " + raw))
            } else {
                completion(.failure(ToolError.failed("系统拒绝打开 " + raw)))
            }
        }
    }
}

// MARK: - 运行快捷指令

struct ShortcutRunTool: AgentTool {
    let spec = AgentToolSpec(name: "shortcut.run",
                             title: "运行快捷指令",
                             usage: "运行用户手机里已经建好的快捷指令，用来做 App 自己做不到的系统动作。参数 name 是快捷指令名称。",
                             requiresConfirmation: true,
                             argKeys: ["name"])

    func run(args: [String: String], completion: @escaping (Result<String, Error>) -> Void) {
        guard let name = args["name"], !name.isEmpty else {
            completion(.failure(ToolError.badArgument("name 为空")))
            return
        }
        let encoded = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? name
        guard let url = URL(string: "shortcuts://run-shortcut?name=" + encoded) else {
            completion(.failure(ToolError.badArgument("快捷指令名无法编码")))
            return
        }
        UIApplication.shared.open(url, options: [:]) { ok in
            if ok {
                completion(.success("已请求运行快捷指令「" + name + "」"))
            } else {
                completion(.failure(ToolError.failed("没有找到快捷指令「" + name + "」")))
            }
        }
    }
}

// MARK: - 新建日程

final class CalendarCreateTool: AgentTool {
    let spec = AgentToolSpec(name: "calendar.create",
                             title: "新建日程",
                             usage: "在默认日历里建一个日程。参数 title 标题、start 开始时间（ISO8601，如 2026-12-20T09:00:00+08:00）、note 备注可空。默认时长一小时。",
                             requiresConfirmation: true,
                             argKeys: ["title", "start", "note"])

    private let store = EKEventStore()

    func run(args: [String: String], completion: @escaping (Result<String, Error>) -> Void) {
        guard let title = args["title"], !title.isEmpty else {
            completion(.failure(ToolError.badArgument("title 为空")))
            return
        }
        guard let startText = args["start"], let start = CalendarCreateTool.parseDate(startText) else {
            completion(.failure(ToolError.badArgument("start 不是 ISO8601 时间")))
            return
        }

        store.requestAccess(to: .event) { granted, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard granted else {
                completion(.failure(ToolError.noPermission("日历")))
                return
            }
            let event = EKEvent(eventStore: self.store)
            event.title = title
            event.startDate = start
            event.endDate = start.addingTimeInterval(3600)
            if let note = args["note"], !note.isEmpty {
                event.notes = note
            }
            event.calendar = self.store.defaultCalendarForNewEvents
            guard event.calendar != nil else {
                completion(.failure(ToolError.failed("没有可写的默认日历")))
                return
            }
            do {
                try self.store.save(event, span: .thisEvent)
                completion(.success("已创建日程「" + title + "」，开始于 " + startText))
            } catch {
                completion(.failure(error))
            }
        }
    }

    static func parseDate(_ text: String) -> Date? {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }

        // 模型经常只给「2026-12-20 09:00」，补几种常见写法。
        let formats = ["yyyy-MM-dd HH:mm", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss"]
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.timeZone = TimeZone.current
        for format in formats {
            df.dateFormat = format
            if let date = df.date(from: text) { return date }
        }
        return nil
    }
}

// MARK: - 新建提醒

final class ReminderCreateTool: AgentTool {
    let spec = AgentToolSpec(name: "reminder.create",
                             title: "新建提醒",
                             usage: "在提醒事项里加一条待办。参数 title 标题、start 提醒时间（ISO8601，可空）、note 备注可空。",
                             requiresConfirmation: true,
                             argKeys: ["title", "start", "note"])

    private let store = EKEventStore()

    func run(args: [String: String], completion: @escaping (Result<String, Error>) -> Void) {
        guard let title = args["title"], !title.isEmpty else {
            completion(.failure(ToolError.badArgument("title 为空")))
            return
        }

        store.requestAccess(to: .reminder) { granted, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard granted else {
                completion(.failure(ToolError.noPermission("提醒事项")))
                return
            }
            let reminder = EKReminder(eventStore: self.store)
            reminder.title = title
            if let note = args["note"], !note.isEmpty {
                reminder.notes = note
            }
            if let startText = args["start"], let date = CalendarCreateTool.parseDate(startText) {
                reminder.dueDateComponents = Calendar.current.dateComponents(
                    [.year, .month, .day, .hour, .minute], from: date)
                reminder.addAlarm(EKAlarm(absoluteDate: date))
            }
            guard let calendar = self.store.defaultCalendarForNewReminders() else {
                completion(.failure(ToolError.failed("没有默认提醒列表")))
                return
            }
            reminder.calendar = calendar
            do {
                try self.store.save(reminder, commit: true)
                completion(.success("已创建提醒「" + title + "」"))
            } catch {
                completion(.failure(error))
            }
        }
    }
}

// MARK: - 注册表

enum AgentToolbox {
    static let tools: [AgentTool] = [
        OpenURLTool(),
        ShortcutRunTool(),
        CalendarCreateTool(),
        ReminderCreateTool()
    ]

    static func tool(named name: String) -> AgentTool? {
        tools.first { $0.spec.name == name }
    }

    /// 拼进系统提示的工具清单。
    static var promptDescription: String {
        var lines: [String] = []
        for tool in tools {
            lines.append("- " + tool.spec.name + "：" + tool.spec.usage)
        }
        lines.append("- final_answer：回答用户。参数 text（纯文本，不要加引号、不要换行）")
        return lines.joined(separator: "\n")
    }
}