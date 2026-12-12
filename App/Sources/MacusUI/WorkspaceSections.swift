import SwiftUI

package struct InstanceRow: Identifiable {
  package var id: String { project + "/" + name }
  package let project, name, kind, status, image: String
  package init(_ project: String, _ name: String, _ kind: String, _ status: String, _ image: String)
  {
    self.project = project
    self.name = name
    self.kind = kind
    self.status = status
    self.image = image
  }
}

package struct Inventory: View {
  let instances: [InstanceRow]
  let open: (InstanceRow) -> Void
  @State private var grouped = true
  package init(_ instances: [InstanceRow], open: @escaping (InstanceRow) -> Void) {
    self.instances = instances
    self.open = open
  }
  package var body: some View {
    let groups = Dictionary(grouping: instances, by: \.project)
    WorkspacePage {
      HStack {
        VStack(alignment: .leading) {
          Text("Instances").font(.title.bold())
          Text(
            "\(instances.count) instances across \(groups.count) projects · \(running(instances)) running"
          ).foregroundStyle(.secondary)
        }
        Spacer()
        Picker("Group by", selection: $grouped) {
          Text("Project").tag(true)
          Text("None").tag(false)
        }.pickerStyle(.segmented).fixedSize()
      }
      if instances.isEmpty { ContentUnavailableView("No instances", systemImage: "server.rack") }
      ForEach(grouped ? groups.keys.sorted() : [""], id: \.self) { project in
        let items = grouped ? groups[project] ?? [] : instances
        Surface {
          if grouped {
            HStack {
              Text(project).font(.headline)
              Spacer()
              Text("\(running(items)) of \(items.count) running").foregroundStyle(.secondary)
            }
          }
          RecordTable(
            ["Name", "Type", "Status", "Image"], widths: [240, 132, 100, 212],
            rows: items.map {
              RecordRow($0.id, [$0.name + " · " + $0.project, $0.kind, $0.status, $0.image])
            }
          ) { row in if let item = items.first(where: { $0.id == row.id }) { open(item) } }
        }
      }
    }
  }
  private func running(_ items: [InstanceRow]) -> Int {
    items.filter { $0.status.lowercased() == "running" }.count
  }
}

package enum InstanceTab: String, CaseIterable {
  case summary = "Summary"
  case agents = "Agents"
  case processes = "Processes"
  case terminal = "Terminal"
}

package struct InstanceDetail<Content: View>: View {
  let item: InstanceRow
  @Binding var tab: InstanceTab
  let back: () -> Void
  let content: Content
  package init(
    _ item: InstanceRow, tab: Binding<InstanceTab>, back: @escaping () -> Void,
    @ViewBuilder content: () -> Content
  ) {
    self.item = item
    _tab = tab
    self.back = back
    self.content = content()
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Button("Instances", systemImage: "chevron.left", action: back).buttonStyle(.link)
      Text(item.name).font(.title.bold())
      HStack {
        StateBadge(item.status, tone: item.status.lowercased() == "running" ? .green : .secondary)
        Text("\(item.kind) · project \(item.project) · \(item.image)").foregroundStyle(.secondary)
      }
      Picker("Details", selection: $tab) {
        ForEach(InstanceTab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
      }.pickerStyle(.segmented).labelsHidden()
      content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }.padding(WorkspaceStyle.gutter)
  }
}

package struct PolicyReview: View {
  let revision: Int
  let baseline: String
  let digest: String
  let grants: [RecordRow]
  let title: String
  let changes: [RecordRow]
  let decisions: [RecordRow]
  let decide: (Bool) -> Void
  package init(
    revision: Int, baseline: String, digest: String, grants: [RecordRow], title: String,
    changes: [RecordRow], decisions: [RecordRow], decide: @escaping (Bool) -> Void
  ) {
    self.revision = revision
    self.baseline = baseline
    self.digest = digest
    self.grants = grants
    self.title = title
    self.changes = changes
    self.decisions = decisions
    self.decide = decide
  }
  package var body: some View {
    WorkspacePage {
      HStack {
        VStack(alignment: .leading, spacing: 5) {
          Text("Policy").font(.title.bold())
          Text("Active owner grants · Revision \(revision)").foregroundStyle(.secondary)
        }
        Spacer()
        StateBadge("In effect", tone: .green)
      }
      Surface("Active policy") {
        HStack {
          Text(baseline).font(.headline)
          Spacer()
          Text(digest).monospaced().textSelection(.enabled)
        }
        DisclosureGroup("View current grants") {
          RecordTable(
            ["Kind", "Rule", "Applies to", "Decision"], widths: [88, 230, 210, 130], rows: grants)
        }
      }
      if !changes.isEmpty {
        Surface("Review policy draft") {
          HStack {
            Text(title).font(.title3.weight(.semibold))
            Spacer()
            StateBadge("Widens access", tone: .orange)
          }
          ForEach(changes) { row in KeyValue(row.id, row.values.first ?? "—") }
          Divider()
          HStack {
            Text("Applying a widening requires owner authentication.").font(.callout)
              .foregroundStyle(.secondary)
            Spacer()
            Button("Reject…") { decide(false) }
            Button("Authenticate and apply…") { decide(true) }.buttonStyle(.borderedProminent)
          }
        }
      }
      Surface("Recent decisions") {
        ForEach(decisions) { row in KeyValue(row.id, row.values.first ?? "—") }
      }
    }
  }
}

package struct ProviderRegistry: View {
  let metrics: [RecordRow]
  let providers: [RecordRow]
  let slots: [RecordRow]
  let revision: Int
  package init(metrics: [RecordRow], providers: [RecordRow], slots: [RecordRow], revision: Int) {
    self.metrics = metrics
    self.providers = providers
    self.slots = slots
    self.revision = revision
  }
  package var body: some View {
    WorkspacePage {
      HStack(spacing: 13) {
        ForEach(metrics) { metric in
          Surface {
            Text(metric.id).foregroundStyle(.secondary)
            Text(metric.values.first ?? "—").font(.title3.bold())
          }
        }
      }
      Surface("Keys kept in Macus, sealed to exOS") {
        Text(
          "The agent gateway adds the provider key and enforces the agent’s budget. Usage includes tokens and cost."
        ).foregroundStyle(.secondary)
        Text("Sealed to the agent gateway · Revision \(revision)").font(.callout)
        RecordTable(
          ["Provider", "Key", "Enabled models", "Used by", "Today"],
          widths: [138, 92, 235, 130, 80], rows: providers)
      }
      Surface("Sign-in slots") {
        ForEach(slots) { row in KeyValue(row.id, row.values.first ?? "—") }
      }
    }
  }
}

package struct ReviewSheet<Content: View>: View {
  let title, detail, confirm: String
  let deny: String?
  let content: Content
  let decision: (Bool) -> Void
  @Environment(\.dismiss) private var dismiss
  package init(
    _ title: String, detail: String, confirm: String, deny: String? = nil,
    decision: @escaping (Bool) -> Void, @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.detail = detail
    self.confirm = confirm
    self.deny = deny
    self.decision = decision
    self.content = content()
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 16) {
      Text(title).font(.title.bold())
      Text(detail).fixedSize(horizontal: false, vertical: true).foregroundStyle(.secondary)
      ScrollView {
        VStack(alignment: .leading, spacing: 12) { content }.frame(
          maxWidth: .infinity, alignment: .leading)
      }
      Divider()
      HStack {
        Button(deny == nil ? "Close" : "Decide later") { dismiss() }.keyboardShortcut(.cancelAction)
        Spacer()
        if let deny { Button(deny) { decision(false) } }
        Button(confirm) { decision(true) }.buttonStyle(.borderedProminent)
      }
    }.padding(24).frame(width: 580, height: 520)
  }
}
