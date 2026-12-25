import Foundation

/// Persisted container for quick command button bar groups (used in M3).
struct ButtonBarLibrary: Codable, Equatable, Sendable {
    var version: Int = 1
    var groups: [ButtonBarGroup]

    init(version: Int = 1, groups: [ButtonBarGroup] = ButtonBarLibrary.defaultGroups) {
        self.version = version
        self.groups = groups
    }

    static let defaultGroups: [ButtonBarGroup] = [
        ButtonBarGroup(
            name: "默认运维",
            buttons: [
                QuickCommandButton(label: "ll -la", command: "ls -la\n"),
                QuickCommandButton(label: "磁盘 df -h", command: "df -h\n"),
                QuickCommandButton(label: "内存 free -h", command: "free -h\n"),
                QuickCommandButton(label: "端口 ss -tlnp", command: "ss -tlnp\n"),
                QuickCommandButton(label: "系统负载", command: "uptime && top -bn1 | head -n 5\n"),
                QuickCommandButton(label: "清屏", command: "clear\n"),
            ]
        ),
        ButtonBarGroup(
            name: "TAF / 服务",
            buttons: [
                QuickCommandButton(label: "查看 TAF 进程", command: "ps -ef | grep taf\n"),
                QuickCommandButton(label: "实时日志", command: "tail -f /usr/local/app/tars/app_log/*.log\n"),
                QuickCommandButton(label: "重启服务", command: "./util/start.sh\n"),
                QuickCommandButton(label: "检查配置", command: "ls -lh /usr/local/app/tars/tarsnode/data\n"),
            ]
        ),
        ButtonBarGroup(
            name: "Docker",
            buttons: [
                QuickCommandButton(
                    label: "docker ps",
                    command: "docker ps --format \"table {{.Names}}\\t{{.Status}}\\t{{.Ports}}\"\n"
                ),
                QuickCommandButton(label: "镜像列表", command: "docker images\n"),
                QuickCommandButton(label: "资源占用", command: "docker stats --no-stream\n"),
            ]
        ),
    ]
}

struct ButtonBarGroup: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var name: String
    var buttons: [QuickCommandButton]

    init(id: UUID = UUID(), name: String, buttons: [QuickCommandButton] = []) {
        self.id = id
        self.name = name
        self.buttons = buttons
    }
}

struct QuickCommandButton: Identifiable, Codable, Equatable, Sendable {
    var id: UUID
    var label: String
    var command: String
    var sendToAllTabs: Bool
    var colorTag: String?

    init(
        id: UUID = UUID(),
        label: String,
        command: String,
        sendToAllTabs: Bool = false,
        colorTag: String? = nil
    ) {
        self.id = id
        self.label = label
        self.command = command
        self.sendToAllTabs = sendToAllTabs
        self.colorTag = colorTag
    }
}
