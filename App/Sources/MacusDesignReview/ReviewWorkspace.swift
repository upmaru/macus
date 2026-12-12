import MacusUI
import SwiftUI

enum ReviewPanel: String, CaseIterable, Identifiable {
  case welcome = "Welcome"
  case setup = "Setting up"
  case failed = "Setup failed"
  case connect = "Connect"
  case ready = "Ready"
  case plan = "Plan approval"
  case request = "Connection request"
  case status = "Menu bar"
  var id: Self { self }
  var onboarding: Bool { [.welcome, .setup, .failed, .connect, .ready].contains(self) }
}

struct ReviewWorkspace: View {
  @State private var page: Destination? = .overview
  @State private var instance: InstanceRow?
  @State private var tab: InstanceTab = .summary
  @State private var panel: ReviewPanel?
  @State private var onboarding: ReviewPanel?
  @State private var approved: Bool?
  @State private var enrolled: Bool?
  @State private var paused = false
  @State private var shellOpen = true
  @State private var rules = Examples.rules
  private let directory = "~/.tama/incus-mac"

  var body: some View {
    Workspace(
      selection: $page, directory: directory, connection: "Connected", online: true,
      agentCount: 4, waiting: waiting
    ) {
      content.toolbar {
        if page == .overview {
          ToolbarItem { Button("Check Again", systemImage: "arrow.clockwise") {} }
        }
        ToolbarItem {
          Menu("Design review", systemImage: "rectangle.stack") {
            ForEach(ReviewPanel.allCases) { item in Button(item.rawValue) { show(item) } }
            Divider()
            Button("Reset examples") {
              approved = nil
              enrolled = nil
              instance = nil
              shellOpen = true
              rules = Examples.rules
            }
          }.help("Design review · Onboarding and sheets")
        }
      }
    }
    .overlay {
      if let onboarding {
        SetupReview(start: onboarding) { self.onboarding = nil }
      }
    }
    .sheet(item: $panel) { item in sheet(item) }
    .onChange(of: page) { _, destination in if destination != .instances { instance = nil } }
    .onAppear(perform: review)
  }

  private var waiting: [WaitingItem] {
    (approved == nil
      ? [
        WaitingItem(
          "Approve instance create", "Claude Code · web-preview",
          line: "Approve instance create · web-preview"
        ) { panel = .plan }
      ]
      : [])
      + (enrolled == nil
        ? [
          WaitingItem(
            "Connection request", "opencode wants a credential",
            line: "Connection request · opencode"
          ) { panel = .request }
        ]
        : [])
  }

  private func show(_ item: ReviewPanel) {
    if item.onboarding { onboarding = item } else { panel = item }
  }

  @ViewBuilder private var content: some View {
    switch page ?? .overview {
    case .overview: overview
    case .instances:
      if let instance {
        InstanceDetail(instance, tab: $tab) {
          self.instance = nil
        } content: {
          instanceContent(instance)
        }
      } else {
        Inventory(inventory, descriptions: Examples.descriptions) { item in open(item.id) }
      }
    case .agents:
      AgentMap(
        Examples.agents(approved: approved, enrolled: enrolled),
        note: "Every call goes through Macus /mcp, and ExOS policy r7 decides it"
      ) { node in
        panel = node.id == "opencode" ? .request : .plan
      } inspector: { node in
        inspector(node)
      }
    case .network:
      NetworkMap(
        Examples.network(inventory), routes: Examples.routes,
        details: Examples.networkDetails(inventory), selected: "bridge"
      ) { node in open(node.id) }
    case .access:
      AccessTable(
        rows: Examples.access, status: "5,000 most recent · history from files", live: true)
    case .policy:
      PolicyPage(
        facts: Examples.policyFacts, rules: $rules, decisions: Examples.decisions,
        status: rules.map(\.decision) == Examples.rules.map(\.decision)
          && rules.count == Examples.rules.count ? "In effect" : "Not provisioned · draft",
        add: {
          rules.append(
            PolicyRule(
              UUID().uuidString, "Operations", "incus_instance_start", "Every project",
              "Needs approval"))
        }, restore: { rules = Examples.rules })
    case .models:
      ProviderRegistry(
        facts: Examples.modelFacts, providers: Examples.providers,
        sealed: "Sealed to the agent gateway · revision 7",
        attention: (
          "Codex · slot 2 needs signing in · lent to codex-2",
          "Opens the terminal on Codex’s own sign-in. Follow its link in your browser."
        ), slots: Examples.slots, budgets: Examples.budgets, openTerminal: {})
    }
  }

  private var inventory: [InstanceRow] {
    Examples.inventory
      + (approved == true
        ? [InstanceRow("agents-sandbox", "web-preview", "Container", "Running", "debian/12")] : [])
  }

  private func open(_ id: String, tab: InstanceTab = .summary) {
    guard let match = inventory.first(where: { $0.id == id }) else { return }
    instance = match
    self.tab = tab
    page = .instances
  }

  private var overview: some View {
    let groups = Dictionary(grouping: inventory, by: \.project)
    let running = inventory.filter(\.running).count
    return WorkspacePage {
      OverviewHeader(
        "Ready", detail: "Running for 3 h 12 min · Incus open to clients", tone: .green)
      Grid(horizontalSpacing: WorkspaceStyle.spacing, verticalSpacing: WorkspaceStyle.spacing) {
        GridRow {
          Surface("Gateway") {
            Field("Endpoint", "https://127.0.0.1:8443", mono: true)
            Field(
              "MCP", "https://127.0.0.1:8443/mcp", mono: true,
              note: "Tools: search, execute · needs a bearer credential"
            ) {
              Button("Copy") {}.controlSize(.small).accessibilityLabel("Copy MCP endpoint")
            }
            Field("Certificate", "SHA-256 4F:A1:…:9C:02", mono: true)
            Field("App identity", "Trusted (incus scope)")
          }.frame(maxHeight: .infinity, alignment: .top)
          Surface("Incus") {
            Field("Version", "6.0.4")
            Field("CPUs", "6")
            VStack(alignment: .leading, spacing: 4) {
              HStack {
                Text("Memory").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Text("3.1 of 8 GiB").font(.callout)
              }
              Meter(3.1 / 8)
            }
            Field("Disk", "64 GiB")
          }.frame(maxHeight: .infinity, alignment: .top)
        }
        GridRow {
          Surface("Instances") {
            figure("\(running)", "running of \(inventory.count)")
            ForEach(ProjectOrder.sorted(groups.keys), id: \.self) { project in
              let items = groups[project] ?? []
              let up = items.filter(\.running).count
              KeyValue(
                project + (Self.purpose[project].map { " · " + $0 } ?? ""),
                up == 0 ? "Stopped" : "\(up) of \(items.count) running",
                tone: nil)
            }
            Button("Show instances") { page = .instances }.buttonStyle(.link)
          }.frame(maxHeight: .infinity, alignment: .top)
          Surface("Agents") {
            figure("4", "connected over MCP")
            KeyValue("Claude Code · this Mac", "Working in agents")
            KeyValue("Claude Code · laptop", "Working in dev-box")
            KeyValue("Codex · workstation", "Idle")
            if !waiting.isEmpty {
              KeyValue(
                "Waiting for you",
                [
                  approved == nil ? "an instance create" : nil,
                  enrolled == nil ? "a connection" : nil,
                ]
                .compactMap { $0 }.joined(separator: " and "), tone: .orange)
            }
            Button("Show agents") { page = .agents }.buttonStyle(.link)
          }.frame(maxHeight: .infinity, alignment: .top)
        }
      }
      PageNote(
        "Start, stop and upgrade the runtime with `macus` in Terminal. Quitting Macus.app changes nothing."
      )
    }
  }

  static let purpose = ["macus-containers": "Compose myapp", "macus-docker": "Docker engine"]

  private func figure(_ value: String, _ caption: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 6) {
      Text(value).font(.largeTitle.bold())
      Text(caption).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func inspector(_ node: MapItem) -> some View {
    let target = Examples.targets[node.id] ?? node.id
    if let (credential, facts) = Examples.agentFacts[node.id] {
      VStack(alignment: .leading, spacing: 2) {
        Text(node.label).font(.headline)
        Text(credential).font(.caption).foregroundStyle(.secondary)
      }
      FactGrid(facts)
    } else {
      VStack(alignment: .leading, spacing: 2) {
        Text(node.label).font(.headline)
        ForEach(node.lines, id: \.self) { Text($0).font(.caption).foregroundStyle(.secondary) }
      }
    }
    if node.waiting {
      Button(node.id == "opencode" ? "Review Connection…" : "Review Plan…") {
        panel = node.id == "opencode" ? .request : .plan
      }.buttonStyle(.borderedProminent)
    }
    if let item = inventory.first(where: { $0.id == target }) {
      HStack {
        Button("Open Instance") { open(target) }
        if item.running {
          Button("Terminal") {
            shellOpen = true
            open(target, tab: .terminal)
          }
        }
      }
    }
    Divider()
    EventList(
      node.id == "claude"
        ? Examples.events(approved: approved)
        : Examples.events(approved: approved).filter {
          $0.place.hasPrefix(target.split(separator: "/").last.map(String.init) ?? target)
        })
    PageNote(
      "ExOS execution events, pushed live through the gateway: what the agent asked for, ExOS’s decision and the result. ExOS records every one."
    )
  }

  @ViewBuilder private func instanceContent(_ item: InstanceRow) -> some View {
    if !item.running && tab != .summary {
      ContentUnavailableView(
        "Instance stopped", systemImage: "pause.circle",
        description: Text("Start it with a standard Incus client."))
    } else {
      switch tab {
      case .summary:
        let address = Examples.addresses[item.id]
        HStack(alignment: .top, spacing: WorkspaceStyle.spacing) {
          Tile("Addresses") {
            if let address, item.running {
              Text("eth0 " + address).font(WorkspaceStyle.mono)
              Text("eth0 fd42:9c1::" + (address.split(separator: ".").last ?? ""))
                .font(WorkspaceStyle.mono)
            } else {
              Text("None while stopped").foregroundStyle(.secondary)
            }
          }
          Tile(
            "CPU", figure: item.running ? "12%" : "0%", caption: "of 2 CPUs allowed")
          Tile(
            "Memory", figure: item.running ? "640 MiB" : "0 MiB", caption: "of 2 GiB limit")
        }.fixedSize(horizontal: false, vertical: true)
      case .agents:
        ScrollView {
          VStack(alignment: .leading, spacing: 12) {
            let chips = Examples.chips[item.id] ?? []
            if chips.isEmpty {
              ContentUnavailableView("No agents in \(item.name)", systemImage: "person.2")
            } else {
              AgentChips(chips)
            }
            ActivityTable(
              "Activity in \(item.name)", events: Examples.instanceEvents[item.id] ?? [],
              note:
                "ExOS execution events for operations that targeted \(item.name), pushed live through the gateway. ExOS decides and records every one.",
              paused: $paused)
          }
        }
      case .processes:
        VStack(alignment: .leading, spacing: 8) {
          HStack(spacing: 6) {
            StatusDot(.green)
            Text("Live · 39 processes").font(.caption).foregroundStyle(.secondary)
          }
          Text("Processes").font(.headline)
          RecordTable(
            ["Command", "PID", "Working directory", "Age", "CPU time", "Memory"],
            widths: [300, 50, 170, 70, 64, 70], rows: Examples.processes)
        }
      case .terminal:
        if shellOpen {
          TerminalPane(
            "root@\(item.name) · 132×36",
            transcript:
              "root@\(item.name):~# cd src/macus\nroot@\(item.name):~/src/macus# git log --oneline -2\n29e417f Connect the app on publication, show the runtime\n18af609 Merge pull request #81\nroot@\(item.name):~/src/macus# ▍"
          ) { shellOpen = false }
        } else {
          Button("Open Shell") { shellOpen = true }
        }
      }
    }
  }

  @ViewBuilder private func sheet(_ item: ReviewPanel) -> some View {
    switch item {
    case .plan:
      ReviewSheet(
        "Approve this instance create?",
        detail:
          "ExOS needs your approval before it sends this to Incus. **Claude Code · this Mac** is waiting; it can’t continue until you decide.",
        confirm: "Approve", deny: "Deny"
      ) {
        approved = $0
        panel = nil
      } content: {
        PlanReview()
      }
    case .request:
      ReviewSheet(
        "Allow “opencode” to connect?", symbol: "person.badge.key",
        detail:
          "An MCP client on this Mac is asking Macus for a credential for `https://127.0.0.1:8443/mcp`. The name is what the client says it is; Macus can’t verify it. What it can actually do is decided by ExOS policy on every call.",
        confirm: "Approve 3 scopes", deny: "Reject"
      ) {
        enrolled = $0
        panel = nil
      } content: {
        ConnectionReview()
      }
    default:
      StatusMenu(
        headline: "Macus Ready", detail: "Running for 3 h 12 min · 6 instances running",
        tone: .green, waiting: waiting,
        agents: [
          .init("Claude Code · this Mac", in: "agents"),
          .init("Claude Code · laptop", in: "dev-box"),
        ],
        open: {
          panel = nil
          page = .overview
        }, copy: {}, quit: { panel = nil }
      )
    }
  }

  /// Opens a screen for review from the environment, so a screenshot can be taken without
  /// clicking.
  private func review() {
    let environment = ProcessInfo.processInfo.environment
    if let name = environment["REVIEW_PAGE"], let target = Destination(rawValue: name) {
      page = target
    }
    if let id = environment["REVIEW_INSTANCE"] {
      open(id, tab: environment["REVIEW_TAB"].flatMap(InstanceTab.init(rawValue:)) ?? .summary)
    }
    if let name = environment["REVIEW_PANEL"], let target = ReviewPanel(rawValue: name) {
      show(target)
    }
  }
}

private struct PlanReview: View {
  var body: some View {
    VStack(alignment: .leading, spacing: 4) {
      Text("Execution ex_7f3k…q2 · step 1 of 1").font(WorkspaceStyle.mono)
      Text("Why: your owner grants require approval for security.nesting").font(.callout)
      Text("Expires 10:51").font(.callout).foregroundStyle(.secondary)
    }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
      .background(WorkspaceStyle.band, in: .rect(cornerRadius: 8))
    Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 0) {
      GridRow {
        Text("Planned value")
        Text("What ExOS will send")
      }.font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.vertical, 6)
      ForEach(Self.values, id: \.0) { key, value in
        Divider().gridCellUnsizedAxes(.horizontal)
        GridRow {
          Text(key).font(.callout).foregroundStyle(.secondary)
          HStack(spacing: 8) {
            Text(value).font(key == "Profiles" ? .callout : WorkspaceStyle.mono)
            if key == "Config" {
              Text("needs approval").font(.caption2.weight(.semibold)).foregroundStyle(.orange)
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.orange.opacity(0.12), in: .capsule)
            }
          }
        }.padding(.vertical, 5)
      }
    }.padding(.horizontal, 12).frame(maxWidth: .infinity, alignment: .leading)
      .background(.background, in: .rect(cornerRadius: 8))
      .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(WorkspaceStyle.border) }
    Text(
      "Your approval applies to exactly this plan (sha256:9b1e…4c07) and can be used once. If the image, profiles or anything else changes, ExOS asks again. Decided under baseline r3 · owner grants r7."
    ).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
  }
  static let values = [
    ("Project", "agents-sandbox"), ("Name", "web-preview"), ("Type", "Container"),
    ("Image", "debian/12 → 3f1c9a07…e2b4"),
    ("Profiles", "none: default expanded into the values below"),
    ("Limits", "limits.cpu 2 · limits.memory 2GiB"),
    ("Devices", "root: pool default, 20GiB · eth0: incusbr0"), ("Config", "security.nesting true"),
    ("Start after create", "Yes"),
  ]
}

private struct ConnectionReview: View {
  @State private var scopes: Set<String> = ["runtime.read", "incus.read", "incus.exec"]
  @State private var days = 7
  var body: some View {
    HStack {
      VStack(alignment: .leading, spacing: 2) {
        Text("Approve only if the client shows the same code").font(.callout.weight(.medium))
        Text("Requested 10:41 from 127.0.0.1 · expires in 4 min").font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer()
      Text("K7Q-42F").font(.system(size: 26, weight: .bold, design: .monospaced))
    }.padding(12).background(WorkspaceStyle.band, in: .rect(cornerRadius: 8))
    Text("Credential scopes · ExOS policy can narrow these further or require approval")
      .font(.caption).foregroundStyle(.secondary)
    VStack(alignment: .leading, spacing: 8) {
      ForEach(Self.scopes, id: \.scope) { item in
        Toggle(
          isOn: Binding(
            get: { scopes.contains(item.scope) },
            set: { on in
              if on { scopes.insert(item.scope) } else { scopes.remove(item.scope) }
            })
        ) {
          VStack(alignment: .leading, spacing: 1) {
            Text(
              "\(item.title) \(Text(item.scope).font(WorkspaceStyle.mono).foregroundStyle(.secondary))"
            )
            Text(item.note).font(.caption).foregroundStyle(item.tone)
          }
        }.toggleStyle(.checkbox)
      }
    }
    HStack {
      Text("Token expires after").font(.callout)
      Picker("Token expires after", selection: $days) {
        Text("1 day").tag(1)
        Text("7 days").tag(7)
        Text("30 days").tag(30)
      }.labelsHidden().pickerStyle(.segmented).fixedSize()
    }
  }
  static let scopes: [(title: String, scope: String, note: String, tone: Color)] = [
    ("See runtime status", "runtime.read", "Read-only.", .secondary),
    ("List and inspect instances", "incus.read", "Read-only, across all projects.", .secondary),
    (
      "Run commands inside instances", "incus.exec", "Full control inside every running instance.",
      .orange
    ),
    (
      "Create, start, stop and change instances", "incus.write",
      "Requested but off by default. Turn on only if you need it.", .red
    ),
  ]
}
