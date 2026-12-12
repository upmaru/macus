import MacusUI
import SwiftUI

enum Examples {
  static let inventory = [
    InstanceRow("default", "agents", "Container", "Running", "debian/12"),
    InstanceRow("default", "dev-box", "Container", "Running", "ubuntu/24.04"),
    InstanceRow("default", "test-vm", "Virtual machine", "Stopped", "ubuntu/24.04"),
    InstanceRow("ci", "build-ci", "Container", "Stopped", "alpine/3.20"),
    InstanceRow("macus-docker", "engine", "Container", "Running", "docker-engine-29.10.0-2"),
    InstanceRow("macus-containers", "myapp-web-1", "OCI container", "Running", "nginx:1.27-alpine"),
    InstanceRow("macus-containers", "myapp-db-1", "OCI container", "Running", "postgres:17"),
    InstanceRow(
      "macus-containers", "myapp-cache-1", "OCI container", "Running", "redis:7.4-alpine"),
    InstanceRow("default", "pi-1", "Container", "Running", "debian/12"),
  ]
  static let addresses = [
    "default/agents": "10.81.4.23", "default/dev-box": "10.81.4.31",
    "macus-docker/engine": "10.81.4.50", "macus-containers/myapp-web-1": "10.92.0.11",
    "macus-containers/myapp-db-1": "10.92.0.12", "macus-containers/myapp-cache-1": "10.92.0.13",
    "default/pi-1": "10.81.4.38", "agents-sandbox/web-preview": "10.81.4.51",
  ]
  static let routes = [
    "ingress": [
      "myapp.macus.internal → myapp-web-1:3000", "pr-42.dev-box.macus.internal → dev-box:5173",
    ], "default/dev-box": ["pr-42.dev-box.macus.internal → :5173"],
    "macus-containers/myapp-web-1": ["myapp.macus.internal → :3000"],
  ]
  static let targets = [
    "claude": "default/agents", "codex": "default/agents", "laptop": "default/dev-box",
    "pi": "default/pi-1",
  ]

  static func network(_ instances: [InstanceRow]) -> RelationshipMap {
    var items = [
      MapItem(
        "host", "This Mac",
        ["Gateway 127.0.0.1:8443", ":8080 → myapp-web-1", ":443 → web ingress"], column: 0),
      MapItem("vm", "exOS appliance", ["Incus 7.0.2", "eth0 192.168.64.2"], column: 1),
      MapItem("bridge", "incusbr0", ["Bridge · NAT · default", "10.81.4.1/24"], column: 2),
      MapItem(
        "ingress", "Web ingress", ["Caddy · 2 sites", "*.macus.internal"], column: 2, tone: .blue),
      MapItem("compose", "ocn-5d2e9a", ["Compose · myapp · ACL", "10.92.0.1/24"], column: 2),
    ]
    var links = [
      Relationship("host", "vm", .network, label: "NAT"), Relationship("vm", "bridge", .network),
      Relationship("vm", "compose", .network), Relationship("vm", "ingress", .route, label: ":443"),
    ]
    for item in instances.sorted(by: {
      ($0.project == "macus-containers" ? 1 : 0) < ($1.project == "macus-containers" ? 1 : 0)
    }) {
      let web = routes[item.id] != nil
      let running = item.status == "Running"
      items.append(
        MapItem(
          item.id, item.name, [(addresses[item.id] ?? "Stopped") + " · " + item.kind], column: 3,
          project: item.project, badge: web ? "Web ↗" : nil,
          tone: web ? .blue : running ? .green : .gray))
      links.append(
        Relationship(
          item.project == "macus-containers" ? "compose" : "bridge", item.id,
          running ? .network : .stopped))
      if web { links.append(Relationship("ingress", item.id, .route)) }
    }
    return RelationshipMap(items: items, links: links)
  }

  static func agents(approved: Bool?, enrolled: Bool?) -> RelationshipMap {
    let status = approved.map { $0 ? "Running" : "Declined" } ?? "Waiting for approval"
    var items = [
      MapItem(
        "claude", "Claude Code · this Mac", [status, "Mostly in agents · 46 operations"], column: 0,
        tone: approved == nil ? .orange : .blue),
      MapItem(
        "codex", "Codex · workstation", ["Idle", "In agents · 12 operations today"], column: 0),
      MapItem(
        "laptop", "Claude Code · laptop", ["Running a command", "In dev-box · 9 operations"],
        column: 0, tone: .blue),
      MapItem(
        "pi", "pi · in pi-1", ["Task from Claude · 4 min", "local-spark · qwen4-35b-a3b"],
        column: 1, tone: .purple),
      MapItem(
        "default/agents", "agents", ["default · container · running", "mix test · Claude · Mac"],
        column: 2, tone: .green),
      MapItem(
        "default/dev-box", "dev-box",
        ["default · container · running", "go test · Claude · laptop"], column: 2, tone: .green),
      MapItem(
        "agents-sandbox/web-preview", "web-preview", ["agents-sandbox · create", status], column: 2,
        tone: approved == nil ? .orange : .secondary),
      MapItem(
        "ci/build-ci", "build-ci", ["ci · container · stopped", "Delete refused by exOS"],
        column: 2, tone: .red),
      MapItem(
        "default/pi-1", "pi-1", ["default · container · running", "/work ← ~/src/app-pi-1"],
        column: 2, tone: .green),
    ]
    if enrolled != false {
      items.append(
        MapItem(
          "opencode", "opencode · this Mac",
          [enrolled == true ? "Connected" : "Wants a credential"], column: 0,
          tone: enrolled == nil ? .orange : .green))
    }
    let links = [
      Relationship("claude", "default/agents", .running),
      Relationship("claude", "default/dev-box", .idle),
      Relationship(
        "claude", "agents-sandbox/web-preview",
        approved.map { $0 ? .running : .refused } ?? .waiting),
      Relationship("claude", "ci/build-ci", .refused),
      Relationship("codex", "default/agents", .idle),
      Relationship("laptop", "default/dev-box", .running), Relationship("claude", "pi", .delegated),
      Relationship("pi", "default/pi-1", .running),
    ]
    return RelationshipMap(items: items, links: links)
  }

  static let activity = [
    RecordRow(
      "git status", ["Succeeded · exit 0 · 1 s", "10:41:31 · agents · exec"],
      category: "default/agents"),
    RecordRow(
      "mix test test/macus_web/live_traffic_test.exs",
      ["Running · 18 s", "10:41:13 · agents · exec"], category: "default/agents"),
    RecordRow(
      "cat server/.env", ["Refused by exOS policy", "10:41:02 · agents · exec"],
      category: "default/agents"),
    RecordRow(
      "mix format", ["Succeeded · exit 0 · 3 s", "10:40:58 · agents · exec"],
      category: "default/agents"),
    RecordRow(
      "go test", ["Running · 20 s", "10:39:14 · dev-box · exec"], category: "default/dev-box"),
    RecordRow(
      "Summarize test results", ["Delegated · Claude Code", "10:37:02 · pi-1"],
      category: "default/pi-1"),
  ]
  static let grants = [
    RecordRow(
      "file", ["Files", "**/.env, **/.env.*", "Every agent, every instance", "Can’t read"]),
    RecordRow(
      "keys", ["Files", "**/*.pem, ~/.ssh/**", "Every agent, every instance", "Can’t read"]),
    RecordRow("etc", ["Files", "/etc/**", "Every agent, every instance", "Read only"]),
    RecordRow("exec", ["Commands", "Commands in an instance", "Projects default, ci", "Allowed"]),
    RecordRow(
      "create", ["Operations", "incus_instance_create", "Project agents-sandbox", "Needs approval"]),
    RecordRow("delete", ["Operations", "incus_instance_delete", "Every project", "Denied"]),
    RecordRow("config", ["Config", "security.privileged, raw.*", "Every project", "Denied"]),
  ]
  static let changes = [
    RecordRow("Proposed by", ["Macus assistant · Draft 2 · Based on revision 7"]),
    RecordRow("Current grant", ["Build agent has no create grant in staging."]),
    RecordRow("Proposed addition", ["Allow incus_instance_create in staging for the build agent."]),
    RecordRow("exOS finding", ["One operation added in one project."]),
    RecordRow(
      "Assistant explanation", ["The owner asked for staging containers for integration tests."]),
  ]
  static let decisions = [
    RecordRow("Read server/.env in agents", ["Refused · File rule"]),
    RecordRow("Delete build-ci", ["Refused · Missing grant"]),
    RecordRow("Create web-preview", ["Needs approval"]),
  ]
  static let metrics = [
    RecordRow("Providers", ["3 API · 2 local servers"]),
    RecordRow("Spend today", ["$2.44 of $20.00"]),
    RecordRow("Agents using models", ["5 in 4 instances"]),
  ]
  static let providers = [
    RecordRow("1", ["Anthropic", "•••• 4F2A", "claude-sonnet-5-5", "pi-review", "$0.62"]),
    RecordRow("2", ["OpenAI", "•••• 91C0", "gpt-5-codex", "codex-1", "$1.80"]),
    RecordRow("3", ["OpenRouter", "•••• 07DE", "qwen3-coder", "—", "$0.02"]),
    RecordRow("4", ["Ollama · this Mac", "No key", "qwen3-coder:30b", "pi-local", "Local"]),
    RecordRow("5", ["vLLM · spark.local", "No key", "qwen4-35b-a3b", "pi-1", "Local"]),
  ]
  static let slots = [
    RecordRow("Codex · slot 2", ["Needs sign-in · lent to codex-2"]),
    RecordRow("Claude Code · slot 1", ["Available"]),
  ]
  static let processes = [
    RecordRow("2201", ["mix test", "2201", "/root/src/macus/server", "18 s", "14 s", "288 MiB"]),
    RecordRow("1", ["systemd", "1", "/", "3 h 12 m", "2 s", "11 MiB"]),
    RecordRow("204", ["sshd", "204", "/", "3 h 11 m", "0 s", "7 MiB"]),
    RecordRow("311", ["postgres", "311", "/var/lib/postgresql", "3 h 11 m", "9 s", "58 MiB"]),
  ]
  static let access = [
    RecordRow(
      "1", ["10:41:02.114", "Macus.app", "GET", "/1.0", "200", "ok", "6 ms", "0 / 1.8 KB"],
      category: "Incus"),
    RecordRow(
      "2", ["10:41:02.310", "Macus.app", "GET", "/live/websocket", "101", "upgraded", "—", "—"],
      category: "Live"),
    RecordRow(
      "3",
      [
        "10:41:05.877", "incus CLI · workstation", "GET", "/1.0/instances/agents", "200", "ok",
        "9 ms", "0 / 3.2 KB",
      ], category: "Incus"),
    RecordRow(
      "4",
      [
        "10:41:12.551", "Docker client", "GET", "/containers/json", "200", "ok", "8 ms", "0 / 1 KB",
      ], category: "Docker"),
  ]
}
