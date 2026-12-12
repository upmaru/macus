import SwiftUI

package struct InstanceRow: Identifiable {
  package var id: String { project + "/" + name }
  package let project, name, kind, status, image: String
  /// A second line under the name, such as an OCI container's ID.
  package let detail: String?
  package init(
    _ project: String, _ name: String, _ kind: String, _ status: String, _ image: String,
    detail: String? = nil
  ) {
    self.project = project
    self.name = name
    self.kind = kind
    self.status = status
    self.image = image
    self.detail = detail
  }
  package var running: Bool { status.lowercased() == "running" }
}

package struct Inventory: View {
  let instances: [InstanceRow]
  let descriptions: [String: String]
  let open: (InstanceRow) -> Void
  @State private var grouped = true
  package init(
    _ instances: [InstanceRow], descriptions: [String: String] = [:],
    open: @escaping (InstanceRow) -> Void
  ) {
    self.instances = instances
    self.descriptions = descriptions
    self.open = open
  }
  package var body: some View {
    let groups = Dictionary(grouping: instances, by: \.project)
    WorkspacePage {
      PageHeader(
        "Instances",
        status: {
          Text(Self.counts(instances)).font(.callout).foregroundStyle(.secondary)
        },
        actions: {
          Text("Group by").font(.callout).foregroundStyle(.secondary)
          CapsuleTabs(selection: $grouped, [(true, "Project"), (false, "None")])
        })
      if instances.isEmpty { ContentUnavailableView("No instances", systemImage: "server.rack") }
      ForEach(grouped ? ProjectOrder.sorted(groups.keys) : [""], id: \.self) { project in
        let items = grouped ? groups[project] ?? [] : instances
        VStack(alignment: .leading, spacing: 6) {
          if grouped {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
              Text(project).font(.callout.weight(.semibold))
              Text(descriptions[project] ?? Self.counts(items)).font(.caption)
                .foregroundStyle(.secondary)
            }
          }
          StackedList(items.map { Self.row($0, project: !grouped) }) { row in
            if let item = items.first(where: { $0.id == row.id }) { open(item) }
          }
        }.padding(.top, 4)
      }
      PageNote(
        "Updates live as instances change. Create, start or stop instances with a standard Incus client."
      )
    }
  }
  static func counts(_ items: [InstanceRow]) -> String {
    let running = items.filter(\.running).count
    return (items.count == 1 ? "1 instance" : "\(items.count) instances") + " · "
      + (running == 0 ? "none running" : "\(running) running")
  }
  static func row(_ item: InstanceRow, project: Bool) -> StackedRow {
    let kind = InstanceKind(item.kind)
    return StackedRow(
      item.id, symbol: kind.symbol, tint: kind.tint, badge: item.kind, title: item.name,
      subtitle: [item.detail, item.image].compactMap { $0 }.joined(separator: " · "),
      subtitleMono: item.detail != nil,
      value: project ? "\(item.kind) · \(item.project)" : item.kind, status: item.status,
      statusTone: item.running ? .green : .secondary, hollow: !item.running)
  }
}

/// How the list marks each kind of instance.
package enum InstanceKind {
  case container, virtualMachine, oci, other
  package init(_ kind: String) {
    switch kind.lowercased() {
    case "container": self = .container
    case "virtual machine", "virtual-machine": self = .virtualMachine
    case "oci container", "oci": self = .oci
    default: self = .other
    }
  }
  package var symbol: String {
    switch self {
    case .container: "shippingbox.fill"
    case .virtualMachine: "desktopcomputer"
    case .oci: "square.stack.3d.up.fill"
    case .other: "questionmark.square.dashed"
    }
  }
  package var tint: Color {
    switch self {
    case .container: .blue
    case .virtualMachine: .purple
    case .oci: .teal
    case .other: .secondary
    }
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
    VStack(alignment: .leading, spacing: 10) {
      PageHeader(
        item.name, back: back, backTitle: "Back to Instances",
        status: {
          PageStatus(item.status, tone: item.running ? .green : .secondary, hollow: !item.running)
        })
      HStack(spacing: 6) {
        ForEach([item.kind, "project \(item.project)", item.image], id: \.self) { part in
          if part != item.kind { Text("·").foregroundStyle(.tertiary) }
          Text(part).foregroundStyle(.secondary)
        }
      }.font(.callout)
      CapsuleTabs(selection: $tab, InstanceTab.allCases.map { ($0, $0.rawValue) })
        .padding(.bottom, 4)
      content.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }.padding(WorkspaceStyle.gutter)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .background(WorkspaceStyle.canvas)
  }
}

/// A shell in an instance. The transcript is shown verbatim: no Markdown.
package struct TerminalPane: View {
  let title: String
  let transcript: String
  let close: () -> Void
  package init(_ title: String, transcript: String, close: @escaping () -> Void) {
    self.title = title
    self.transcript = transcript
    self.close = close
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack {
        Text(title).font(.caption).foregroundStyle(.secondary)
        Spacer()
        Button("Close Shell", action: close).controlSize(.small)
      }
      Text(verbatim: transcript).font(.system(size: 12, design: .monospaced))
        .foregroundStyle(Color(white: 0.92)).textSelection(.enabled).padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(white: 0.11), in: .rect(cornerRadius: WorkspaceStyle.radius))
    }
  }
}

/// An agent working in an instance, as a chip above the instance's activity.
package struct AgentChip: Identifiable {
  package let id: String
  package let credential: String
  package let status: String
  package let tone: Color
  package init(_ name: String, credential: String, status: String, tone: Color) {
    id = name
    self.credential = credential
    self.status = status
    self.tone = tone
  }
}

package struct AgentChips: View {
  let chips: [AgentChip]
  package init(_ chips: [AgentChip]) { self.chips = chips }
  package var body: some View {
    HStack(alignment: .top, spacing: 10) {
      ForEach(chips) { chip in
        VStack(alignment: .leading, spacing: 2) {
          HStack(spacing: 6) {
            StatusDot(chip.tone)
            Text(chip.id).font(.callout.weight(.semibold))
          }
          Text("Credential: " + chip.credential).font(.caption).foregroundStyle(.secondary)
          Text(chip.status).font(.caption).foregroundStyle(.secondary)
        }.padding(.horizontal, 12).padding(.vertical, 9)
          .background(WorkspaceStyle.card, in: .rect(cornerRadius: 9))
          .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(WorkspaceStyle.border) }
      }
    }
  }
}

/// One exOS execution event.
package struct ActivityEvent: Identifiable {
  package let id: String
  package let time: String
  package let caller: String
  package let callerTone: Color
  package let command: String
  package let outcome: String
  package let place: String
  package let tone: Color
  package init(
    _ id: String, time: String, caller: String, callerTone: Color = .blue, command: String,
    outcome: String, place: String = "", tone: Color = .secondary
  ) {
    self.id = id
    self.time = time
    self.caller = caller
    self.callerTone = callerTone
    self.command = command
    self.outcome = outcome
    self.place = place
    self.tone = tone
  }
  /// Red for refusals and failures, orange for waiting, otherwise secondary.
  var outcomeTone: Color { tone == .red || tone == .orange ? tone : .secondary }
}

/// An instance's activity as one table, as on the board's Agents tab.
package struct ActivityTable: View {
  let title: String
  let events: [ActivityEvent]
  let note: String
  @Binding var paused: Bool
  package init(_ title: String, events: [ActivityEvent], note: String, paused: Binding<Bool>) {
    self.title = title
    self.events = events
    self.note = note
    _paused = paused
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        StatusDot(paused ? .secondary : .green)
        Text(title).font(.callout.weight(.semibold))
        Spacer()
        Button(paused ? "Resume" : "Pause") { paused.toggle() }.controlSize(.small)
      }.padding(.horizontal, 12).padding(.vertical, 8)
      Divider()
      if events.isEmpty {
        Text("No recorded activity").foregroundStyle(.secondary).padding(12)
      }
      ForEach(events) { event in
        HStack(alignment: .firstTextBaseline, spacing: 10) {
          Text(event.time).font(WorkspaceStyle.mono).foregroundStyle(.secondary)
            .frame(width: 64, alignment: .leading)
          StatusDot(event.tone)
          Text(event.caller).font(.caption2.weight(.semibold)).foregroundStyle(event.callerTone)
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(event.callerTone.opacity(0.1), in: .rect(cornerRadius: 4))
            .frame(width: 92, alignment: .leading)
          Text(event.command).font(WorkspaceStyle.mono).lineLimit(2)
            .frame(maxWidth: .infinity, alignment: .leading)
          Text(event.outcome).font(.caption).foregroundStyle(event.outcomeTone)
            .multilineTextAlignment(.trailing).frame(width: 220, alignment: .trailing)
        }.padding(.horizontal, 12).padding(.vertical, 7)
        Divider().padding(.leading, 12)
      }
    }.background(WorkspaceStyle.card, in: .rect(cornerRadius: WorkspaceStyle.radius))
      .overlay {
        RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
      }
    PageNote(note).padding(.top, 6)
  }
}

/// Events stacked in an inspector: a dot, the operation, its outcome and where it ran.
package struct EventList: View {
  let events: [ActivityEvent]
  package init(_ events: [ActivityEvent]) { self.events = events }
  package var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      ForEach(events) { event in
        HStack(alignment: .firstTextBaseline, spacing: 8) {
          StatusDot(event.tone)
          VStack(alignment: .leading, spacing: 2) {
            Text(event.command).font(WorkspaceStyle.mono).fixedSize(
              horizontal: false, vertical: true)
            Text(event.outcome).font(.caption).foregroundStyle(event.outcomeTone)
              .fixedSize(horizontal: false, vertical: true)
            Text(event.time + " · " + event.place).font(.system(size: 10.5, design: .monospaced))
              .foregroundStyle(.secondary)
          }
        }.padding(.vertical, 7)
        Divider()
      }
    }
  }
}

package struct PolicyRule: Identifiable, Equatable {
  package static let decisions = ["Allowed", "Needs approval", "Denied", "Can’t read", "Read only"]
  package let id: String
  package let kind, rule, scope: String
  package var decision: String
  package init(_ id: String, _ kind: String, _ rule: String, _ scope: String, _ decision: String) {
    self.id = id
    self.kind = kind
    self.rule = rule
    self.scope = scope
    self.decision = decision
  }
  static func tone(_ decision: String) -> Color {
    switch decision {
    case "Allowed": .green
    case "Needs approval": .orange
    case "Read only": .blue
    default: .red
    }
  }
}

/// A recent policy decision: the operation and who asked, and how exOS decided.
package struct PolicyDecision: Identifiable {
  package let id: String
  package let caller: String
  package let outcome: String
  package let tone: Color
  package init(_ operation: String, caller: String, outcome: String, tone: Color) {
    id = operation
    self.caller = caller
    self.outcome = outcome
    self.tone = tone
  }
}

package struct PolicyPage: View {
  let facts: [(String, String)]
  @Binding var rules: [PolicyRule]
  let decisions: [PolicyDecision]
  let revision: String
  let hasChanges: Bool
  @State private var compact = false
  let add: () -> Void
  let restore: () -> Void
  package init(
    facts: [(String, String)], rules: Binding<[PolicyRule]>, decisions: [PolicyDecision],
    revision: String, hasChanges: Bool, add: @escaping () -> Void, restore: @escaping () -> Void
  ) {
    self.facts = facts
    _rules = rules
    self.decisions = decisions
    self.revision = revision
    self.hasChanges = hasChanges
    self.add = add
    self.restore = restore
  }
  package var body: some View {
    WorkspacePage {
      PageHeader(
        "Policy",
        status: {
          PageStatus("Active · \(revision)", tone: .green)
          if hasChanges { PageStatus("Unapplied changes", tone: .orange) }
        },
        actions: {
          PageMenu(title: "More policy actions") {
            Button("Restore Defaults", action: restore)
          }
          Button("Add Rule", systemImage: "plus", action: add).buttonStyle(.glassProminent)
        })
      FactStrip(facts, monoLast: true)
      HStack(spacing: 6) {
        Text("Rules").font(.headline)
        Text("·").foregroundStyle(.tertiary)
        Text("Unlisted operations are denied.").font(.callout).foregroundStyle(.secondary)
        Spacer()
        PageHelp(
          title: "How policies work",
          explanation:
            "Macus starts with a default policy. When you apply changes, ExOS checks and stores the policy and enforces it on every file, command and Incus operation. ExOS refuses changes that weaken appliance protections."
        )
      }.padding(.top, 6)
      ruleTable
      Surface("Recent decisions") {
        ForEach(decisions) { decision in
          HStack(alignment: .firstTextBaseline) {
            Text(
              "\(Text(decision.id).font(WorkspaceStyle.mono)) \(Text("· " + decision.caller).font(.callout).foregroundStyle(.secondary))"
            )
            Spacer()
            Text(decision.outcome).font(.callout).foregroundStyle(decision.tone)
          }
          if decision.id != decisions.last?.id { Divider() }
        }
      }
    }
  }
  // The regular columns reserve 614 points for metadata, controls and padding.
  // Keep at least 200 points for the expression before stacking its metadata.
  nonisolated static func usesCompactRules(width: CGFloat) -> Bool { width < 814 }

  private var ruleTable: some View {
    VStack(spacing: 0) {
      HStack(spacing: 0) {
        if !compact { header("Kind", 110) }
        header("Rule", nil)
        if !compact { header("Applies to", 220) }
        header("Decision", 170)
        Spacer().frame(width: 34)
      }.padding(.vertical, 6).background(WorkspaceStyle.band)
      ForEach($rules) { $rule in
        Divider()
        HStack(spacing: 0) {
          if !compact {
            Text(rule.kind).font(.callout).frame(width: 110, alignment: .leading).padding(
              .horizontal, 10)
          }
          VStack(alignment: .leading, spacing: 3) {
            Text(rule.rule).font(WorkspaceStyle.mono).textSelection(.enabled)
            if compact {
              Text("\(rule.kind) · \(rule.scope)").font(.caption).foregroundStyle(.secondary)
            }
          }.frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 10)
          if !compact {
            Text(rule.scope).font(.callout).frame(width: 220, alignment: .leading).padding(
              .horizontal, 10)
          }
          Picker("Decision for \(rule.rule)", selection: $rule.decision) {
            ForEach(PolicyRule.decisions, id: \.self) { Text($0).tag($0) }
          }.labelsHidden().pickerStyle(.menu).fixedSize()
            .tint(PolicyRule.tone(rule.decision))
            .padding(.horizontal, 4)
            .background(PolicyRule.tone(rule.decision).opacity(0.12), in: .rect(cornerRadius: 6))
            .frame(width: 170, alignment: .leading).padding(.horizontal, 10)
          Button {
            rules.removeAll { $0.id == rule.id }
          } label: {
            Image(systemName: "minus").frame(width: 24, height: 24).contentShape(.rect)
          }.buttonStyle(.plain).foregroundStyle(.secondary).frame(width: 34)
            .help("Remove \(rule.rule)").accessibilityLabel("Remove \(rule.rule)")
        }.padding(.vertical, compact ? 8 : 5)
      }
    }.onGeometryChange(for: Bool.self) {
      Self.usesCompactRules(width: $0.size.width)
    } action: {
      compact = $0
    }
    .background(WorkspaceStyle.card, in: .rect(cornerRadius: WorkspaceStyle.radius))
    .clipShape(.rect(cornerRadius: WorkspaceStyle.radius))
    .overlay {
      RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
        .allowsHitTesting(false)
    }
  }

  private func header(_ title: String, _ width: CGFloat?) -> some View {
    Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
      .frame(width: width, alignment: .leading)
      .frame(maxWidth: width == nil ? .infinity : nil, alignment: .leading)
      .padding(.horizontal, 10)
  }
}

/// A sign-in slot for a subscription client.
package struct SignInSlot: Identifiable {
  package let id: String
  package let lent: String
  package let status: String
  package let tone: Color
  package init(_ name: String, lent: String, status: String, tone: Color) {
    id = name
    self.lent = lent
    self.status = status
    self.tone = tone
  }
}

/// An agent's model budget and today's use.
package struct Budget: Identifiable {
  package let id: String
  package let program, limit, today: String
  package let used: Double?
  package let tint: Color
  package init(
    _ agent: String, program: String, limit: String, today: String, used: Double? = nil,
    tint: Color = .accentColor
  ) {
    id = agent
    self.program = program
    self.limit = limit
    self.today = today
    self.used = used
    self.tint = tint
  }
}

package struct ProviderRegistry: View {
  let facts: [(String, String)]
  let providers: [RecordRow]
  let sealed: String
  let attention: (title: String, detail: String)?
  let slots: [SignInSlot]
  let budgets: [Budget]
  let openTerminal: (() -> Void)?
  let addProvider: (() -> Void)?
  let addLocalServer: (() -> Void)?
  let newSlot: (() -> Void)?
  /// Actions the caller leaves out stay visible but disabled.
  package init(
    facts: [(String, String)], providers: [RecordRow], sealed: String,
    attention: (title: String, detail: String)?, slots: [SignInSlot], budgets: [Budget],
    openTerminal: (() -> Void)?, addProvider: (() -> Void)? = nil,
    addLocalServer: (() -> Void)? = nil, newSlot: (() -> Void)? = nil
  ) {
    self.facts = facts
    self.providers = providers
    self.sealed = sealed
    self.attention = attention
    self.slots = slots
    self.budgets = budgets
    self.openTerminal = openTerminal
    self.addProvider = addProvider
    self.addLocalServer = addLocalServer
    self.newSlot = newSlot
  }
  package var body: some View {
    WorkspacePage {
      PageHeader(
        "Models",
        status: {
          Text(sealed).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        },
        actions: {
          PageMenu(title: "More model actions") {
            Button("Add Local Server") { addLocalServer?() }.disabled(addLocalServer == nil)
            Button("New Slot") { newSlot?() }.disabled(newSlot == nil)
          }
          Button("Add Provider", systemImage: "plus") { addProvider?() }
            .buttonStyle(.glassProminent).disabled(addProvider == nil)
            .help("Add a model provider")
        })
      FactStrip(facts)
      HStack {
        Text("Providers").font(.headline)
        Spacer()
        PageHelp(
          title: "How model access works",
          explanation:
            "Agents inside instances reach models through `127.0.0.1:7300/llm`. The exOS agent gateway adds the key, enforces each agent’s budget and records tokens and cost. Prompts and replies stay out of the log. No API key enters an instance."
        )
      }.padding(.top, 6)
      RecordTable(
        ["Provider", "Key", "Enabled models", "Used by", "Today"],
        widths: [150, 90, 250, 160, 60], rows: providers)
      Surface {
        HStack(alignment: .firstTextBaseline) {
          Text("Sign-in slots").font(.subheadline.weight(.semibold))
          Text("For Codex and Claude Code on your own subscription").font(.caption)
            .foregroundStyle(.secondary)
          Spacer()
        }
        if let attention {
          HStack {
            VStack(alignment: .leading, spacing: 2) {
              Text(attention.title).font(.callout.weight(.semibold))
              Text(attention.detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Open Terminal") { openTerminal?() }.buttonStyle(.borderedProminent)
              .disabled(openTerminal == nil)
          }.padding(10).background(.orange.opacity(0.1), in: .rect(cornerRadius: 8))
            .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(.orange.opacity(0.35)) }
        }
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
          ForEach(slots) { slot in
            GridRow {
              Text(slot.id).font(.callout.weight(.semibold))
              Text(slot.lent).font(.callout).foregroundStyle(.secondary)
              HStack(spacing: 6) {
                StatusDot(slot.tone)
                Text(slot.status).font(.callout)
              }
            }
          }
        }
        PageNote(
          "Sign in once per slot and new agents borrow it, one container at a time. You sign in with the program’s own login on OpenAI’s or Anthropic’s site. Macus and exOS never see the link, code or token, and slots are never in snapshots, copies or images. Use API keys for unattended or parallel work."
        )
      }
      Surface("Budgets") {
        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 8) {
          GridRow {
            ForEach(["Agent", "Program · model", "Limit", "Today"], id: \.self) {
              Text($0).font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
          }
          ForEach(budgets) { budget in
            GridRow {
              Text(budget.id).font(.callout.weight(.semibold))
              Text(budget.program).font(.callout)
              Text(budget.limit).font(.callout).foregroundStyle(.secondary)
              HStack(spacing: 10) {
                if let used = budget.used { Meter(used, tint: budget.tint).frame(width: 160) }
                Text(budget.today).font(.callout).monospacedDigit()
              }
            }
          }
        }
      }
    }
  }
}

/// An owner decision in a sheet: an icon and title, the content, and Decide later, deny and
/// confirm actions.
package struct ReviewSheet<Content: View>: View {
  let symbol: String
  let title, detail, confirm: String
  let deny: String?
  let enabled: Bool
  let content: Content
  let decision: (Bool) -> Void
  @Environment(\.dismiss) private var dismiss
  package init(
    _ title: String, symbol: String = "shield.lefthalf.filled", detail: String, confirm: String,
    deny: String? = nil, enabled: Bool = true, decision: @escaping (Bool) -> Void,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.symbol = symbol
    self.detail = detail
    self.confirm = confirm
    self.deny = deny
    self.enabled = enabled
    self.decision = decision
    self.content = content()
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      HStack(alignment: .top, spacing: 12) {
        Image(systemName: symbol).font(.title2).foregroundStyle(.orange).frame(width: 28)
        VStack(alignment: .leading, spacing: 4) {
          Text(title).font(.title3.bold())
          Text(LocalizedStringKey(detail)).font(.callout).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
      content
      HStack {
        Button("Decide later") { dismiss() }.buttonStyle(.link).keyboardShortcut(.cancelAction)
        Spacer()
        if let deny { Button(deny) { decision(false) } }
        Button(confirm) { decision(true) }.buttonStyle(.borderedProminent)
          .keyboardShortcut(.defaultAction).disabled(!enabled)
      }.padding(.top, 4)
    }.padding(22).frame(width: 600).fixedSize(horizontal: false, vertical: true)
  }
}
