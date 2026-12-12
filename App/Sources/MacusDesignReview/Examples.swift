import MacusUI
import SwiftUI

/// Sample data for the design review, worded as the design board shows it.
enum Examples {
  static let inventory = [
    InstanceRow("default", "agents", "Container", "Running", "debian/12"),
    InstanceRow("default", "dev-box", "Container", "Running", "ubuntu/24.04"),
    InstanceRow("default", "test-vm", "Virtual machine", "Stopped", "ubuntu/24.04"),
    InstanceRow(
      "macus-containers", "myapp-web-1", "OCI container", "Running", "nginx:1.27-alpine",
      detail: "oc-3f9a1c2b7d4e"),
    InstanceRow(
      "macus-containers", "myapp-db-1", "OCI container", "Running", "postgres:17",
      detail: "oc-81e0d4c95a27"),
    InstanceRow(
      "macus-containers", "myapp-cache-1", "OCI container", "Running", "redis:7.4-alpine",
      detail: "oc-c7b2e6f01d93"),
    InstanceRow("macus-docker", "engine", "Container", "Running", "docker-engine-29.10.0-2"),
    InstanceRow("ci", "build-ci", "Container", "Stopped", "alpine/3.20"),
  ]
  static let descriptions = [
    "macus-containers": "Compose project myapp · 3 OCI containers, running natively",
    "macus-docker":
      "Nested Docker engine: image pulls and builds, and containers that can’t run natively",
  ]
  static let addresses = [
    "default/agents": "10.81.4.23", "default/dev-box": "10.81.4.31",
    "macus-docker/engine": "10.81.4.50", "macus-containers/myapp-web-1": "10.92.0.11",
    "macus-containers/myapp-db-1": "10.92.0.12", "macus-containers/myapp-cache-1": "10.92.0.13",
    "agents-sandbox/web-preview": "10.81.4.51",
  ]
  static let notes = [
    "default/agents": "2 agents working", "macus-docker/engine": "Docker engine",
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
        ["Gateway", "127.0.0.1:8443", ":8080 → myapp-web-1", ":443 → web ingress"],
        column: 0, tone: .clear
      ).with { $0.monoFrom = 1 },
      MapItem(
        "vm", "exOS appliance", ["Incus 7.0.2", "eth0 192.168.64.2"], column: 1, tone: .clear
      )
      .with { $0.monoFrom = 1 },
      MapItem(
        "ingress", "Web ingress", ["Caddy in exOS · 2 sites", "*.macus.internal"], column: 1,
        tone: .green
      ).with {
        $0.monoFrom = 1
        $0.attached = "vm"
      },
      MapItem(
        "bridge", "incusbr0", ["bridge · NAT · default", "10.81.4.1/24"], column: 2, tone: .clear
      ).with { $0.monoFrom = 1 },
      MapItem(
        "compose", "ocn-5d2e9a", ["Compose · myapp · ACL", "10.92.0.1/24"], column: 2, tone: .clear
      ).with { $0.monoFrom = 1 },
    ]
    var links = [
      Relationship("host", "vm", .network, label: "NAT"),
      Relationship("host", "ingress", .route, label: ":443"),
      Relationship("vm", "bridge", .network), Relationship("vm", "compose", .network),
    ]
    let ordered = instances.sorted {
      ($0.project == "macus-containers" ? 1 : 0) < ($1.project == "macus-containers" ? 1 : 0)
    }
    for item in ordered {
      let web = routes[item.id] != nil
      let oci = item.kind == "OCI container"
      let line =
        item.running
        ? [item.detail, addresses[item.id]].compactMap { $0 }.joined(separator: " · ")
          + (oci ? "" : " · " + (item.project == "default" ? item.kind.lowercased() : item.project))
        : "stopped · "
          + (item.project == "default" ? item.kind.lowercased() : "project \(item.project)")
      items.append(
        MapItem(
          item.id, item.name, [line], column: 3, project: item.project, badge: web ? "Web ↗" : nil,
          tone: item.running ? .green : .secondary
        ).with {
          $0.monoFrom = 0
          $0.hollow = !item.running
          $0.note = oci ? "OCI" : notes[item.id]
        })
      links.append(
        Relationship(
          item.project == "macus-containers" ? "compose" : "bridge", item.id,
          item.running ? .network : .stopped))
      if web { links.append(Relationship("ingress", item.id, .served)) }
    }
    return RelationshipMap(items: items, links: links)
  }

  static func networkDetails(_ instances: [InstanceRow]) -> [String: NodeDetails] {
    let bridged = instances.filter { $0.project != "macus-containers" }
    return [
      "bridge": NodeDetails(
        summary: "Managed bridge with NAT to the exOS appliance’s uplink",
        facts: [
          ("IPv4", "10.81.4.1/24"), ("IPv6", "fd42:9c1::1/64"),
          ("Project", "default (shared with ci and macus-docker)"),
          ("Used by", "\(bridged.count) instances"),
        ], columns: ["Instance", "IPv4", "Status"],
        rows: bridged.map { [$0.name, $0.running ? addresses[$0.id] ?? "—" : "—", $0.status] }),
      "compose": NodeDetails(
        summary: "Network for the Compose project myapp, with an ACL that keeps it to itself",
        facts: [
          ("IPv4", "10.92.0.1/24"), ("Project", "macus-containers"),
          ("Used by", "3 OCI containers"),
        ], columns: ["Instance", "IPv4", "Status"],
        rows: instances.filter { $0.project == "macus-containers" }.map {
          [$0.name, addresses[$0.id] ?? "—", $0.status]
        }),
    ]
  }

  static func agents(approved: Bool?, enrolled: Bool?) -> RelationshipMap {
    let waiting = approved == nil
    var items = [
      MapItem(
        "claude", "Claude Code · this Mac",
        [
          approved.map { $0 ? "Running a command" : "Plan declined" }
            ?? "Waiting for your approval",
          "Mostly in agents · 46 operations today",
        ], column: 0, tone: .blue),
      MapItem(
        "codex", "Codex · workstation", ["Idle", "In agents · 12 operations today"], column: 0),
      MapItem(
        "laptop", "Claude Code · laptop", ["Running a command", "In dev-box · 9 operations today"],
        column: 0, tone: .green),
    ]
    if enrolled != false {
      items.append(
        MapItem(
          "opencode", "opencode · this Mac",
          [enrolled == true ? "Connected · no operations yet" : "Wants a credential · 0:48 ago"],
          column: 0, tone: enrolled == nil ? .orange : .green
        ).with {
          $0.waiting = enrolled == nil
          $0.action = enrolled == nil ? "Review…" : nil
        })
    }
    items += [
      MapItem(
        "pi", "pi · in pi-1",
        ["Task from Claude · 4 min · steered once", "local-spark · qwen4-35b-a3b"], column: 1,
        tone: .green
      ).with { $0.monoFrom = 1 },
      MapItem(
        "default/agents", "agents", ["default · container · running"], column: 2, tone: .clear
      )
      .with { $0.status = "mix test running · Claude · Mac" },
      MapItem(
        "default/dev-box", "dev-box", ["default · container · running"], column: 2, tone: .clear
      ).with { $0.status = "go test running · Claude · laptop" },
      MapItem(
        "agents-sandbox/web-preview", "web-preview", ["agents-sandbox · create"], column: 2,
        tone: .clear
      ).with {
        $0.status =
          approved.map { $0 ? "Created · running" : "Not created · you denied it" }
          ?? "Not created · waiting for your approval"
        $0.statusTone = approved == true ? .blue : approved == false ? .secondary : .orange
        $0.waiting = waiting
        $0.action = waiting ? "Review plan…" : nil
      },
      MapItem("ci/build-ci", "build-ci", ["ci · container · stopped"], column: 2, tone: .clear)
        .with {
          $0.status = "delete refused by ExOS · 10:33"
          $0.statusTone = .red
        },
      MapItem("default/pi-1", "pi-1", ["default · container · running"], column: 2, tone: .clear)
        .with { $0.status = "/work ← ~/src/app-pi-1 · writable" },
    ]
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

  /// Agent facts for the inspector: credential line and facts.
  static let agentFacts: [String: (String, [(String, String)])] = [
    "claude": (
      "credential agent-claude · connected 09:37",
      [
        ("Scopes", "incus.read, incus.exec, incus.write"), ("Today", "46 operations · 2 refused"),
        ("Working in", "agents"), ("Policy", "baseline r3 · owner grants r7"),
      ]
    ),
    "codex": (
      "credential agent-codex · connected 08:02",
      [
        ("Scopes", "incus.read, incus.exec"), ("Today", "12 operations · 0 refused"),
        ("Working in", "agents"), ("Policy", "baseline r3 · owner grants r7"),
      ]
    ),
    "laptop": (
      "credential agent-laptop · connected 10:12",
      [
        ("Scopes", "incus.read, incus.exec"), ("Today", "9 operations · 0 refused"),
        ("Working in", "dev-box"), ("Policy", "baseline r3 · owner grants r7"),
      ]
    ),
    "pi": (
      "task from Claude Code · this Mac · started 10:38",
      [
        ("Model", "local-spark · qwen4-35b-a3b"), ("Today", "38k tokens"),
        ("Working in", "pi-1"), ("Policy", "baseline r3 · owner grants r7"),
      ]
    ),
    "opencode": (
      "no credential yet · asked 10:41",
      [("Scopes", "runtime.read, incus.read, incus.exec"), ("Today", "No operations")]
    ),
  ]

  static func events(approved: Bool?) -> [ActivityEvent] {
    var list = [ActivityEvent]()
    if approved == nil {
      list += [
        ActivityEvent(
          "e0", time: "10:41:40", caller: "Claude · Mac",
          command: "incus_instance_create web-preview",
          outcome: "Waiting for your approval · expires 10:51", place: "agents-sandbox · create",
          tone: .orange),
        ActivityEvent(
          "e1", time: "10:41:39", caller: "Claude · Mac",
          command: "incus_instance_create web-preview",
          outcome: "Plan prepared · policy requires your approval",
          place: "agents-sandbox · create", tone: .blue),
      ]
    } else {
      list.append(
        ActivityEvent(
          "e0", time: "10:42:05", caller: "Claude · Mac",
          command: "incus_instance_create web-preview",
          outcome: approved == true ? "Approved by you · created" : "Denied by you",
          place: "agents-sandbox · create", tone: approved == true ? .green : .red))
    }
    return list + [
      ActivityEvent(
        "e2", time: "10:41:31", caller: "Claude · Mac", command: "git status",
        outcome: "Succeeded · exit 0 · 1 s", place: "agents · exec"),
      ActivityEvent(
        "e3", time: "10:41:13", caller: "Claude · Mac",
        command: "mix test test/macus_web/live_traffic_test.exs", outcome: "Running · 18 s",
        place: "agents · exec", tone: .blue),
      ActivityEvent(
        "e4", time: "10:41:02", caller: "Claude · Mac", command: "cat server/.env",
        outcome: "Refused by ExOS policy · agents can’t read .env files", place: "agents · exec",
        tone: .red),
      ActivityEvent(
        "e5", time: "10:40:58", caller: "Claude · Mac", command: "mix format",
        outcome: "Succeeded · exit 0 · 3 s", place: "agents · exec"),
      ActivityEvent(
        "e6", time: "10:40:41", caller: "Claude · Mac", command: "rg exec_stdin",
        outcome: "Succeeded · exit 0 · 0 s", place: "agents · exec"),
      ActivityEvent(
        "e7", time: "10:40:12", caller: "Claude · Mac", command: "agents.tasks.send · steer",
        outcome: "Delivered before pi’s next model call", place: "pi-1 · task", tone: .purple),
      ActivityEvent(
        "e8", time: "10:38:40", caller: "Claude · Mac", command: "agents.tasks.start",
        outcome: "Running · “Make the failing live traffic tests pass”", place: "pi-1 · task",
        tone: .purple),
      ActivityEvent(
        "e9", time: "10:38:39", caller: "Claude · Mac",
        command: "agents.provision pi · local-spark",
        outcome: "Succeeded · pi-1 created", place: "pi-1 · create"),
      ActivityEvent(
        "e10", time: "10:38:34", caller: "Claude · Mac",
        command: "instance.mounts.add ~/src/app-pi-1 → pi-1:/work", outcome: "Succeeded · writable",
        place: "pi-1 · mount"),
      ActivityEvent(
        "e11", time: "10:38:31", caller: "Claude · Mac", command: "execute · 3 steps",
        outcome: "Approved by you · mount, provision pi, start task", place: "ExOS · batch",
        tone: .green),
      ActivityEvent(
        "e12", time: "10:37:02", caller: "Claude · Mac", command: "mix test",
        outcome: "Failed · exit 2 · 41 s · 1 failure", place: "agents · exec", tone: .red),
      ActivityEvent(
        "e13", time: "10:33:20", caller: "Claude · Mac", command: "incus_instance_delete build-ci",
        outcome: "Refused by ExOS policy · delete isn’t granted", place: "ci · delete", tone: .red),
      ActivityEvent(
        "e14", time: "10:30:11", caller: "Claude · Mac", command: "incus_instance_get dev-box",
        outcome: "Succeeded · read", place: "dev-box · read"),
    ]
  }

  /// What ran in each instance, as its Agents tab shows it.
  static let instanceEvents: [String: [ActivityEvent]] = [
    "default/agents": [
      ActivityEvent(
        "a1", time: "10:41:31", caller: "Claude · Mac", command: "git status",
        outcome: "Succeeded · exit 0 · 1 s"),
      ActivityEvent(
        "a2", time: "10:41:13", caller: "Claude · Mac",
        command: "mix test test/macus_web/live_traffic_test.exs", outcome: "Running · 18 s",
        tone: .blue),
      ActivityEvent(
        "a3", time: "10:41:02", caller: "Claude · Mac", command: "cat server/.env",
        outcome: "Refused by ExOS policy · agents can’t read .env files", tone: .red),
      ActivityEvent(
        "a4", time: "10:40:58", caller: "Claude · Mac", command: "mix format",
        outcome: "Succeeded · exit 0 · 3 s"),
      ActivityEvent(
        "a5", time: "10:40:41", caller: "Claude · Mac", command: "rg exec_stdin",
        outcome: "Succeeded · exit 0 · 0 s"),
      ActivityEvent(
        "a6", time: "10:37:02", caller: "Claude · Mac", command: "mix test",
        outcome: "Failed · exit 2 · 41 s · 1 failure", tone: .red),
      ActivityEvent(
        "a7", time: "10:33:40", caller: "Codex", callerTone: .purple, command: "npm run build",
        outcome: "Succeeded · exit 0 · 34 s"),
      ActivityEvent(
        "a8", time: "10:21:02", caller: "Codex", callerTone: .purple, command: "npm ci",
        outcome: "Succeeded · exit 0 · 51 s"),
    ],
    "default/dev-box": [
      ActivityEvent(
        "d1", time: "10:39:14", caller: "Claude · laptop", command: "go test ./...",
        outcome: "Running · 20 s", tone: .blue),
      ActivityEvent(
        "d2", time: "10:30:11", caller: "Claude · Mac", command: "incus_instance_get dev-box",
        outcome: "Succeeded · read"),
    ],
  ]
  static let chips: [String: [AgentChip]] = [
    "default/agents": [
      AgentChip(
        "Claude Code · this Mac", credential: "agent-claude", status: "Waiting for your approval",
        tone: .orange),
      AgentChip("Codex · workstation", credential: "agent-codex", status: "Idle", tone: .secondary),
    ],
    "default/dev-box": [
      AgentChip(
        "Claude Code · laptop", credential: "agent-laptop", status: "Running a command",
        tone: .green)
    ],
  ]

  static let rules = [
    PolicyRule("env", "Files", "**/.env, **/.env.*", "Every agent, every instance", "Can’t read"),
    PolicyRule("keys", "Files", "**/*.pem, ~/.ssh/**", "Every agent, every instance", "Can’t read"),
    PolicyRule("etc", "Files", "/etc/**", "Every agent, every instance", "Read only"),
    PolicyRule("exec", "Commands", "Commands in an instance", "Projects default, ci", "Allowed"),
    PolicyRule(
      "create", "Operations", "incus_instance_create", "Project agents-sandbox", "Needs approval"),
    PolicyRule("delete", "Operations", "incus_instance_delete", "Every project", "Denied"),
    PolicyRule("privileged", "Config", "security.privileged, raw.*", "Every project", "Denied"),
    PolicyRule("nesting", "Config", "security.nesting", "Project agents-sandbox", "Allowed"),
    PolicyRule(
      "images", "Images", "images:debian/*, images:ubuntu/*", "Every project", "Allowed"),
  ]
  static let policyFacts = [
    ("Starts from", "Macus default policy"), ("Enforced by", "ExOS in the appliance"),
    ("In effect", "r7 · provisioned yesterday 18:20"), ("Digest", "sha256:51d0…e8a3"),
  ]
  static let decisions = [
    PolicyDecision(
      "cat server/.env in agents", caller: "Claude Code · this Mac",
      outcome: "Refused · Files rule", tone: .red),
    PolicyDecision(
      "incus_instance_delete build-ci", caller: "Claude Code · this Mac",
      outcome: "Refused · not granted", tone: .red),
    PolicyDecision(
      "incus_instance_create web-preview", caller: "Claude Code · this Mac",
      outcome: "Needs approval", tone: .orange),
  ]

  static let modelFacts = [
    ("Providers", "3 API · 2 local servers"), ("Spend today", "$2.44 of $20.00"),
    ("Agents using models", "5 in 4 instances"), ("Keys kept in", "Macus, sealed to exOS"),
  ]
  static let providers: [RecordRow] = [
    ("Anthropic", "•••• 4F2A", "claude-sonnet-5-5, claude-haiku-5-5", "pi-review", "$0.62"),
    ("OpenAI", "•••• 91C0", "gpt-5-codex", "codex-1", "$1.80"),
    ("OpenRouter", "•••• 07DE", "qwen3-coder", "—", "$0.02"),
    ("Ollama · this Mac", "No key", "qwen3-coder:30b", "pi-local", "Local"),
    ("vLLM · spark.local", "No key", "qwen4-35b-a3b", "pi-1 · 1 of 2 at a time", "Local"),
  ].map { name, key, models, user, today in
    RecordRow(name) {
      [
        RecordCell(name, bold: true, dot: .green), RecordCell(key, mono: true),
        RecordCell(models, mono: true), RecordCell(user), RecordCell(today),
      ]
    }
  }
  static let slots = [
    SignInSlot(
      "Codex · slot 1", lent: "Lent to codex-1", status: "Signed in · refreshes while used",
      tone: .green),
    SignInSlot(
      "Claude Code · slot 1", lent: "Lent to claude-dev",
      status: "Signed in · token until 2 Dec 2027",
      tone: .green),
    SignInSlot(
      "Claude Code · slot 2", lent: "Free", status: "Signed in · expires in 5 days", tone: .orange),
  ]
  static let budgets = [
    Budget(
      "codex-1", program: "Codex · gpt-5-codex", limit: "$5.00 / day", today: "$1.80", used: 0.36),
    Budget(
      "pi-review", program: "pi · claude-haiku-5-5", limit: "200k tokens / day", today: "176k",
      used: 0.88, tint: .orange),
    Budget(
      "pi-local", program: "pi · qwen3-coder:30b", limit: "No limit · local", today: "41k tokens"),
    Budget(
      "pi-1", program: "pi · qwen4-35b-a3b · task from Claude", limit: "No limit · local",
      today: "38k tokens"),
    Budget(
      "claude-dev", program: "Claude Code · subscription", limit: "Plan limits",
      today: "Not metered by Macus"),
  ]

  static let processes: [RecordRow] = [
    (
      "2201", "mix test test/macus_web/live_traffic_test.exs", "/root/src/macus/server", "18 s",
      "14 s", "288 MiB"
    ),
    ("1", "systemd", "/", "3 h 12 m", "2 s", "11 MiB"),
    ("204", "sshd", "/", "3 h 12 m", "0 s", "7 MiB"),
    ("311", "postgres", "/var/lib/postgresql", "3 h 11 m", "9 s", "58 MiB"),
  ].map { pid, command, directory, age, cpu, memory in
    RecordRow(pid) {
      [
        RecordCell(command, mono: true), RecordCell(pid, mono: true),
        RecordCell(directory, mono: true), RecordCell(age), RecordCell(cpu), RecordCell(memory),
      ]
    }
  }

  static let access: [RecordRow] = {
    let records: [(String, String, String, String, String, String, String, String, String)] = [
      ("10:41:02.114", "Macus.app", "incus", "GET", "/1.0", "200", "ok", "6 ms", "0 / 1.8 KB"),
      ("10:41:02.310", "Macus.app", "live", "GET", "/live/websocket", "101", "upgraded", "—", "—"),
      (
        "10:41:05.877", "incus CLI · workstation", "incus", "GET", "/1.0/instances/agents", "200",
        "ok", "9 ms", "0 / 3.2 KB"
      ),
      (
        "10:41:06.002", "incus CLI · workstation", "incus", "POST", "/1.0/instances/agents/exec",
        "202", "ok", "31 ms", "0.3 / 0.9 KB"
      ),
      (
        "10:41:12.551", "Docker client", "docker", "GET", "/containers/json", "200", "ok", "22 ms",
        "0 / 4.4 KB"
      ),
      (
        "10:41:13.009", "Docker client", "docker", "POST", "/containers/create", "201", "ok",
        "412 ms", "1.1 / 0.1 KB"
      ),
      (
        "10:41:20.218", "macus CLI", "runtime", "GET", "/runtime", "200", "ok", "4 ms", "0 / 0.6 KB"
      ),
      ("10:41:24.990", "MCP client", "mcp", "POST", "/mcp", "200", "ok", "57 ms", "0.8 / 2.3 KB"),
      (
        "10:41:30.004", "Unknown 3f9a…c2", "incus", "GET", "/1.0", "403", "refused", "2 ms",
        "0 / 0.1 KB"
      ),
    ]
    var rows = records.enumerated().map { index, record in
      let (time, caller, scope, method, path, status, outcome, duration, bytes) = record
      let refused = status.hasPrefix("4") || status.hasPrefix("5")
      return RecordRow("\(index)", category: scope) {
        [
          RecordCell(time, mono: true), RecordCell(caller, detail: scope),
          RecordCell(method, mono: true), RecordCell(path, mono: true),
          RecordCell(status, mono: true, tone: refused ? .red : nil),
          RecordCell(outcome, tone: refused ? .red : nil), RecordCell(duration),
          RecordCell(bytes),
        ]
      }
    }
    rows.insert(RecordRow(note: "drop", "3 records dropped under load"), at: 6)
    return rows
  }()
}
