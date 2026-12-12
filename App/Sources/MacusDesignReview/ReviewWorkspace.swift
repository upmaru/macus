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
}

struct ReviewWorkspace: View {
  @State private var page: Destination? = .agents
  @State private var instance: InstanceRow?
  @State private var tab: InstanceTab = .summary
  @State private var panel: ReviewPanel?
  @State private var approved: Bool?
  @State private var enrolled: Bool?
  @State private var applied: Bool?
  @State private var historyPaused = false
  @State private var showAll = false
  @State private var shellOpen = true
  private let directory = "~/.tama/incus-mac"

  var body: some View {
    Workspace(
      selection: $page, directory: directory, connection: "Design review · Sample data",
      online: false, agentCount: 4
    ) {
      if approved == nil || enrolled == nil {
        VStack(alignment: .leading, spacing: 7) {
          Text("Waiting for you").font(.caption.bold()).foregroundStyle(.orange)
          if approved == nil {
            request("Approve instance create", "Claude Code · web-preview", .plan)
          }
          if enrolled == nil {
            request("Connection request", "opencode wants a credential", .request)
          }
        }.padding(9).background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
      }
    } detail: {
      content.toolbar {
        ToolbarItem {
          Menu("Design review", systemImage: "rectangle.stack") {
            ForEach(ReviewPanel.allCases) { item in Button(item.rawValue) { panel = item } }
            Divider()
            Button("Reset examples") {
              approved = nil
              enrolled = nil
              applied = nil
              instance = nil
              shellOpen = true
            }
          }.help("Design review · Onboarding and sheets")
        }
      }
    }
    .sheet(item: $panel) { item in sheet(item) }
    .onChange(of: page) { _, destination in if destination != .instances { instance = nil } }
  }

  private func request(_ title: String, _ subtitle: String, _ target: ReviewPanel) -> some View {
    Button {
      panel = target
    } label: {
      HStack(alignment: .top, spacing: 7) {
        Circle().fill(.orange).frame(width: 8, height: 8).padding(.top, 3)
        VStack(alignment: .leading, spacing: 3) {
          Text(title).fontWeight(.semibold)
          Text(subtitle).foregroundStyle(.secondary)
        }
      }.font(.callout).padding(7).frame(maxWidth: .infinity, alignment: .leading).background(
        .background.opacity(0.7), in: .rect(cornerRadius: 9))
    }.buttonStyle(.plain)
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
        Inventory(inventory) { item in open(item.id) }
      }
    case .agents:
      AgentMap(Examples.agents(approved: approved, enrolled: enrolled)) { node in
        activity(node)
      }
    case .network:
      NetworkMap(Examples.network(inventory), routes: Examples.routes) { node in open(node.id) }
    case .access:
      AccessTable(rows: Examples.access, status: "Sample history · Gateway access")
    case .policy:
      PolicyReview(
        revision: applied == true ? 8 : 7, baseline: "Macus default baseline · Enforced by exOS",
        digest: "sha256:51d0…e8a3",
        grants: Examples.grants
          + (applied == true
            ? [
              RecordRow(
                "staging", ["Operations", "incus_instance_create", "Project staging", "Allowed"])
            ] : []),
        title: "Allow instance creation in staging",
        changes: applied == nil ? Examples.changes : [], decisions: Examples.decisions
      ) { applied = $0 }
    case .models:
      ProviderRegistry(
        metrics: Examples.metrics, providers: Examples.providers, slots: Examples.slots, revision: 7
      )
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
    WorkspacePage {
      OverviewHeader(
        "Ready", detail: "Running for 3 h 12 min · Incus accepts connections", tone: .green
      ) { panel = .status }
      HStack(alignment: .top, spacing: 13) {
        Surface("Gateway") {
          KeyValue("Endpoint", "https://127.0.0.1:8443")
          KeyValue("MCP", "/mcp")
          KeyValue("Certificate SHA-256", "4F:A1:…:9C:02")
          KeyValue("App identity", "Trusted · Incus scope")
        }
        Surface("Appliance") {
          KeyValue("Memory", "3.1 of 8 GiB")
          KeyValue("Incus", "6.0.4")
          KeyValue("CPUs", "6")
          KeyValue("Disk capacity", "64 GiB")
        }
      }
      HStack(alignment: .top, spacing: 13) {
        Surface("Instances") {
          Text("\(inventory.filter{$0.status=="Running"}.count) of \(inventory.count) running")
            .font(.title2)
          let groups = Dictionary(grouping: inventory, by: \.project)
          ForEach(groups.keys.sorted(), id: \.self) { project in
            let items = groups[project] ?? []
            KeyValue(project, "\(items.filter{$0.status=="Running"}.count) / \(items.count)")
          }
          Button("Show instances ›") { page = .instances }.buttonStyle(.link)
        }
        Surface("Agents") {
          Text("3 connected over MCP").font(.title2)
          KeyValue("Claude Code · this Mac", "Working in agents")
          KeyValue("Claude Code · laptop", "Working in dev-box")
          KeyValue("Codex · workstation", "Idle")
          Button("Show agents ›") { page = .agents }.buttonStyle(.link)
        }
      }
    }
  }

  @ViewBuilder private func activity(_ node: MapItem) -> some View {
    let target = Examples.targets[node.id] ?? node.id
    if node.id == "opencode" && enrolled == nil {
      Button("Review connection…") { panel = .request }
    }
    if ["claude", "agents-sandbox/web-preview"].contains(node.id) && approved == nil {
      Button("Review plan…") { panel = .plan }.buttonStyle(.borderedProminent)
    }
    if let item = inventory.first(where: { $0.id == target }) {
      HStack {
        Button("Open \(item.name)") { open(target) }
        if item.status == "Running" {
          Button("Terminal") {
            shellOpen = true
            open(target, tab: .terminal)
          }
        }
      }
    }
    Divider()
    HStack {
      Text("Activity").font(.headline)
      Spacer()
      Button(historyPaused ? "Resume" : "Pause") { historyPaused.toggle() }.controlSize(.small)
    }
    Toggle("Show all instances", isOn: $showAll).toggleStyle(.checkbox)
    let events = Examples.activity.filter { event in showAll || event.category == target }
    if events.isEmpty { Text("No recorded activity").foregroundStyle(.secondary) }
    ForEach(events) { event in
      Divider()
      Text(event.id).font(.callout.monospaced()).textSelection(.enabled)
      Text(event.values[0]).foregroundStyle(
        event.values[0].hasPrefix("Refused") ? Color.red : .primary)
      Text(event.values[1]).font(.caption).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder private func instanceContent(_ item: InstanceRow) -> some View {
    if item.status != "Running" {
      ContentUnavailableView("Instance stopped", systemImage: "pause.circle")
    } else {
      switch tab {
      case .summary:
        Surface("Addresses") {
          KeyValue("eth0", Examples.addresses[item.id] ?? "—")
          KeyValue("CPU", "12% of 2 CPUs allowed")
          KeyValue("Memory", "640 MiB of 2 GiB limit")
        }
      case .processes:
        Surface("Processes") {
          RecordTable(
            ["Command", "PID", "Working directory", "Age", "CPU time", "Memory"],
            widths: [182, 52, 188, 80, 72, 80], rows: Examples.processes)
        }
      case .agents:
        ScrollView {
          let agents = Examples.agents(approved: approved, enrolled: enrolled).items.filter {
            Examples.targets[$0.id] == item.id
          }
          if agents.isEmpty { ContentUnavailableView("No agent activity", systemImage: "person.2") }
          ForEach(agents) { node in Surface(node.label) { activity(node) } }
        }
      case .terminal:
        if shellOpen {
          VStack(alignment: .leading) {
            HStack {
              Text("root@\(item.name) · 132×36")
              Spacer()
              Button("Close Shell") { shellOpen = false }
            }
            Text(
              "root@\(item.name):~# cd src/macus\nroot@\(item.name):~/src/macus# git log --oneline -2\n29e417f Connect the app on publication, show the runtime\n18af609 Merge pull request #81\nroot@\(item.name):~/src/macus# ▍"
            ).monospaced().textSelection(.enabled).padding().frame(
              maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading
            ).foregroundStyle(.white).background(.black, in: .rect(cornerRadius: 10))
          }
        } else {
          Button("Open sample shell") { shellOpen = true }
        }
      }
    }
  }

  @ViewBuilder private func sheet(_ item: ReviewPanel) -> some View {
    switch item {
    case .status:
      StatusPanel(
        "Sample", connected: false
      ) {
        panel = nil
        page = .overview
      } content: {
        KeyValue("Runtime", "Ready")
        KeyValue("Instances", "\(inventory.count)")
        if approved == nil { Button("Review plan…") { panel = .plan } }
      }
    case .plan:
      ReviewSheet(
        "Approve this instance create?",
        detail:
          "Claude Code · this Mac is waiting for an owner decision. This example covers a single use of the displayed plan.",
        confirm: "Approve", deny: "Deny"
      ) {
        approved = $0
        panel = nil
      } content: {
        Surface("Planned values") {
          KeyValue("Project", "agents-sandbox")
          KeyValue("Name", "web-preview")
          KeyValue("Type", "Container")
          KeyValue("Image", "debian/12 → 3f1c9a07…e2b4")
          KeyValue("Limits", "2 CPUs · 2 GiB")
          KeyValue("Devices", "root · 20 GiB, eth0 · incusbr0")
          KeyValue("Config", "security.nesting true")
          KeyValue("Start after create", "Yes")
        }
        Text("Sample plan · sha256:9b1e…4c07 · Expires 10:51").font(.caption.monospaced())
      }
    case .request:
      ReviewSheet(
        "Allow opencode to connect?",
        detail:
          "The client supplied this name. Check that both windows show the same code. This is a design example.",
        confirm: "Allow", deny: "Deny"
      ) {
        enrolled = $0
        panel = nil
      } content: {
        Text("K7Q-42F").font(.largeTitle.monospaced().bold())
        Surface("Requested scopes") {
          KeyValue("runtime.read", "See runtime status")
          KeyValue("incus.read", "List and inspect instances")
          KeyValue("incus.exec", "Run commands in instances")
        }
      }
    default: SetupReview(start: item)
    }
  }
}
