import AppKit
import SwiftUI

package enum Destination: String, Identifiable, CaseIterable {
  case overview = "Overview"
  case instances = "Instances"
  case agents = "Agents"
  case network = "Network"
  case policy = "Policy"
  case models = "Models"
  case access = "Access Log"
  package var id: Self { self }
  package var symbol: String {
    switch self {
    case .overview: "gauge.with.dots.needle.33percent"
    case .instances: "list.bullet.rectangle"
    case .agents: "person.crop.rectangle.stack"
    case .network: "point.3.connected.trianglepath.dotted"
    case .policy: "shield"
    case .models: "sparkles"
    case .access: "list.bullet"
    }
  }
}

package enum WorkspaceStyle {
  package static let gutter: CGFloat = 22
  package static let spacing: CGFloat = 12
  package static let radius: CGFloat = 11
  package static let canvas = Color(nsColor: .underPageBackgroundColor)
  /// Cards sit above the canvas: white in light mode, slightly lighter than the canvas in dark.
  package static let card = Color(
    nsColor: NSColor(name: "MacusCard") { appearance in
      appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        ? NSColor(white: 0.19, alpha: 1) : .textBackgroundColor
    })
  package static let border = Color(nsColor: .separatorColor).opacity(0.6)
  package static let band = Color.secondary.opacity(0.07)
  package static let mono = Font.system(size: 12, design: .monospaced)
}

/// Orders projects as the board does: `default` first, then the projects Macus manages, then the
/// rest by name.
package enum ProjectOrder {
  package static func sorted(_ projects: some Sequence<String>) -> [String] {
    Set(projects).sorted { rank($0) == rank($1) ? $0 < $1 : rank($0) < rank($1) }
  }
  private static func rank(_ project: String) -> Int {
    project == "default" ? 0 : project.hasPrefix("macus-") ? 1 : 2
  }
}

/// A request that waits for the owner, shown in the sidebar.
package struct WaitingItem: Identifiable {
  package let id: String
  package let title: String
  package let subtitle: String
  /// The one-line form the menu bar shows.
  package let line: String
  package let action: () -> Void
  package init(
    _ title: String, _ subtitle: String, line: String? = nil, action: @escaping () -> Void
  ) {
    id = title + "\n" + subtitle
    self.title = title
    self.subtitle = subtitle
    self.line = line ?? title
    self.action = action
  }
}

package struct Workspace<Detail: View>: View {
  @Binding var selection: Destination?
  let directory: String
  let connection: String
  let online: Bool
  let count: Int?
  let waiting: [WaitingItem]
  let detail: Detail

  package init(
    selection: Binding<Destination?>, directory: String, connection: String, online: Bool,
    agentCount: Int? = nil, waiting: [WaitingItem] = [], @ViewBuilder detail: () -> Detail
  ) {
    _selection = selection
    self.directory = directory
    self.connection = connection
    self.online = online
    count = agentCount
    self.waiting = waiting
    self.detail = detail()
  }
  /// The sidebar panel's width and its inset from the window's edges.
  static var sidebarWidth: CGFloat { 220 }
  static var sidebarInset: CGFloat { 8 }
  /// The height of the window's toolbar row, which page titles share.
  static var toolbarHeight: CGFloat { 52 }

  package var body: some View {
    let leading = Self.sidebarWidth + 2 * Self.sidebarInset
    // The sidebar floats as a glass panel on the page instead of being a split view column:
    // pages lay out beside it and their backgrounds run underneath it.
    ZStack(alignment: .topLeading) {
      detail.frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaPadding(.leading, leading)
        .environment(\.workspaceLeadingInset, leading)
      sidebar
        .frame(width: Self.sidebarWidth)
        .frame(maxHeight: .infinity)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .padding(Self.sidebarInset)
        .ignoresSafeArea(.container, edges: .vertical)
    }
    .overlayPreferenceValue(WorkspaceTitleHidden.self, alignment: .topLeading) { hidden in
      // Without a split view the system would put the title behind the sidebar, so the page
      // title is drawn in the toolbar's row beside it.
      if !hidden {
        Text(selection?.rawValue ?? "Macus").font(.system(size: 15, weight: .semibold))
          .lineLimit(1)
          .frame(height: Self.toolbarHeight)
          .padding(.leading, leading + WorkspaceStyle.gutter)
          .allowsHitTesting(false)
          .accessibilityAddTraits(.isHeader)
          .ignoresSafeArea(.container, edges: .top)
      }
    }
    .background(WorkspaceStyle.canvas)
    .navigationTitle(selection?.rawValue ?? "Macus")
    .toolbar(removing: .title)
    // Pages run under the Liquid Glass toolbar on every page: no solid band above them.
    .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
    // Every page keeps a toolbar, so the title bar is the same height whether or not the page
    // adds buttons. Without one the window falls back to a shorter title bar.
    .toolbar { ToolbarSpacer(.flexible) }
    .frame(minWidth: 920, minHeight: 580)
  }

  private var sidebar: some View {
    List(selection: $selection) {
      Section("Macus") {
        ForEach(Destination.allCases) { item in
          Label(item.rawValue, systemImage: item.symbol)
            .badge(item == .agents ? count ?? 0 : 0).tag(item)
        }
      }
    }
    .listStyle(.sidebar)
    .scrollContentBackground(.hidden)
    // The window's buttons sit in the top of the panel.
    .safeAreaPadding(.top, Self.toolbarHeight - Self.sidebarInset)
    .safeAreaInset(edge: .bottom) {
      VStack(alignment: .leading, spacing: 10) {
        if !waiting.isEmpty { WaitingForYou(waiting) }
        Divider()
        HStack(spacing: 6) {
          StatusDot(online ? .green : .secondary)
          Text(connection).foregroundStyle(.secondary)
        }.font(.caption)
        Text(directory).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(
          directory)
      }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

extension EnvironmentValues {
  /// How far the floating sidebar reaches into the page. A page that wraps itself in its own split
  /// view, such as one with an inspector, loses the safe area that keeps it clear of the sidebar
  /// and applies this inset itself.
  @Entry package var workspaceLeadingInset: CGFloat = 0
}

/// Set by pages that put their own controls in the toolbar's row instead of the page title.
private struct WorkspaceTitleHidden: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) { value = value || nextValue() }
}

extension View {
  /// Hides the workspace's page title, for pages whose own controls fill the toolbar's row.
  package func workspaceTitleHidden() -> some View {
    preference(key: WorkspaceTitleHidden.self, value: true)
  }
}

package struct WaitingForYou: View {
  let items: [WaitingItem]
  package init(_ items: [WaitingItem]) { self.items = items }
  package var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text("Waiting for you").font(.caption.weight(.semibold)).foregroundStyle(.orange)
      ForEach(items) { item in
        Button(action: item.action) {
          HStack(alignment: .firstTextBaseline, spacing: 7) {
            StatusDot(.orange)
            VStack(alignment: .leading, spacing: 1) {
              Text(item.title).fontWeight(.semibold)
              Text(item.subtitle).foregroundStyle(.secondary)
            }
          }.font(.caption).padding(7).frame(maxWidth: .infinity, alignment: .leading)
            .background(.background.opacity(0.75), in: .rect(cornerRadius: 7))
            .contentShape(.rect(cornerRadius: 7))
        }.buttonStyle(.plain)
      }
    }.padding(8).background(.orange.opacity(0.1), in: .rect(cornerRadius: 10))
      .overlay {
        RoundedRectangle(cornerRadius: 10).strokeBorder(.orange.opacity(0.3)).allowsHitTesting(
          false)
      }
  }
}

package struct StatusDot: View {
  let color: Color
  let hollow: Bool
  let size: CGFloat
  package init(_ color: Color, hollow: Bool = false, size: CGFloat = 7) {
    self.color = color
    self.hollow = hollow
    self.size = size
  }
  package var body: some View {
    Group {
      if hollow {
        Circle().strokeBorder(color, lineWidth: 1.2)
      } else {
        Circle().fill(color)
      }
    }.frame(width: size, height: size).accessibilityHidden(true)
  }
}

package struct Surface<Content: View>: View {
  let title: String
  let content: Content
  package init(_ title: String = "", @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 9) {
      if !title.isEmpty { Text(title).font(.subheadline.weight(.semibold)) }
      content
    }.padding(14)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(WorkspaceStyle.card, in: .rect(cornerRadius: WorkspaceStyle.radius))
      .overlay {
        RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
          .allowsHitTesting(false)
      }
  }
}

package struct WorkspacePage<Content: View>: View {
  let content: Content
  package init(@ViewBuilder content: () -> Content) { self.content = content() }
  package var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: WorkspaceStyle.spacing) { content }
        .padding(WorkspaceStyle.gutter)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
    // Content that scrolls under the toolbar blurs softly, so the title stays readable.
    .scrollEdgeEffectStyle(.soft, for: .top)
    .background(WorkspaceStyle.canvas)
  }
}

/// A row with the label on the left and the value on the right.
package struct KeyValue: View {
  let key: String
  let value: String
  let tone: Color?
  package init(_ key: String, _ value: String, tone: Color? = nil) {
    self.key = key
    self.value = value
    self.tone = tone
  }
  package var body: some View {
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(key).foregroundStyle(tone ?? .primary)
      Spacer(minLength: 0)
      Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
        .foregroundStyle(tone ?? .primary)
    }.font(.callout)
  }
}

/// A label with its value underneath, as on the board's Overview.
package struct Field<Accessory: View>: View {
  let label: String
  let value: String
  let mono: Bool
  let note: String?
  let accessory: Accessory
  package init(
    _ label: String, _ value: String, mono: Bool = false, note: String? = nil,
    @ViewBuilder accessory: () -> Accessory = { EmptyView() }
  ) {
    self.label = label
    self.value = value
    self.mono = mono
    self.note = note
    self.accessory = accessory()
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(label).font(.caption).foregroundStyle(.secondary)
      HStack(spacing: 8) {
        Text(value).font(mono ? WorkspaceStyle.mono : .callout).textSelection(.enabled)
        accessory
      }
      if let note { Text(note).font(.caption).foregroundStyle(.secondary) }
    }
  }
}

/// A horizontal bar for a share of a limit.
package struct Meter: View {
  let value: Double
  let tint: Color
  package init(_ value: Double, tint: Color = .accentColor) {
    self.value = value
    self.tint = tint
  }
  package var body: some View {
    GeometryReader { area in
      ZStack(alignment: .leading) {
        Capsule().fill(Color.secondary.opacity(0.15))
        Capsule().fill(tint).frame(width: area.size.width * min(1, max(0, value)))
      }
    }.frame(height: 6).accessibilityValue(Text("\(Int((value * 100).rounded())) percent"))
  }
}

/// Labelled facts side by side in one surface, as at the top of Policy and Models.
package struct FactStrip: View {
  let facts: [(String, String)]
  let monoLast: Bool
  package init(_ facts: [(String, String)], monoLast: Bool = false) {
    self.facts = facts
    self.monoLast = monoLast
  }
  package var body: some View {
    HStack(alignment: .top, spacing: 0) {
      ForEach(facts.indices, id: \.self) { index in
        VStack(alignment: .leading, spacing: 3) {
          Text(facts[index].0).font(.caption).foregroundStyle(.secondary)
          Text(facts[index].1)
            .font(monoLast && index == facts.count - 1 ? WorkspaceStyle.mono : .callout)
            .textSelection(.enabled)
        }.frame(maxWidth: .infinity, alignment: .leading)
      }
    }.padding(14).background(WorkspaceStyle.card, in: .rect(cornerRadius: WorkspaceStyle.radius))
      .overlay {
        RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
          .allowsHitTesting(false)
      }
  }
}

/// Facts in a two-column grid, as in the inspectors.
package struct FactGrid: View {
  let facts: [(String, String)]
  package init(_ facts: [(String, String)]) { self.facts = facts }
  package var body: some View {
    Grid(alignment: .topLeading, horizontalSpacing: 16, verticalSpacing: 8) {
      ForEach(Array(stride(from: 0, to: facts.count, by: 2)), id: \.self) { index in
        GridRow {
          fact(facts[index])
          if index + 1 < facts.count { fact(facts[index + 1]) }
        }
      }
    }
  }
  private func fact(_ fact: (String, String)) -> some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(fact.0).font(.caption).foregroundStyle(.secondary)
      Text(fact.1).font(.callout).textSelection(.enabled).fixedSize(
        horizontal: false, vertical: true)
    }.frame(maxWidth: .infinity, alignment: .leading)
  }
}

/// A large figure with its context, as on an instance's Summary.
package struct Tile<Content: View>: View {
  let title: String
  let content: Content
  package init(_ title: String, @ViewBuilder content: () -> Content) {
    self.title = title
    self.content = content()
  }
  package init(_ title: String, figure: String, caption: String) where Content == AnyView {
    self.title = title
    content = AnyView(
      VStack(alignment: .leading, spacing: 3) {
        Text(figure).font(.title.weight(.semibold))
        Text(caption).font(.caption).foregroundStyle(.secondary)
      })
  }
  package var body: some View {
    Surface {
      Text(title).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
      content
    }.frame(maxHeight: .infinity, alignment: .top)
  }
}

/// A capsule segmented control, as the board uses for tabs and filters.
package struct CapsuleTabs<Value: Hashable>: View {
  @Binding var selection: Value
  let items: [(Value, String)]
  package init(selection: Binding<Value>, _ items: [(Value, String)]) {
    _selection = selection
    self.items = items
  }
  package var body: some View {
    HStack(spacing: 2) {
      ForEach(items.indices, id: \.self) { index in
        let (value, title) = items[index]
        let active = selection == value
        Button {
          selection = value
        } label: {
          Text(title).font(.callout.weight(active ? .semibold : .regular))
            .padding(.horizontal, 11).frame(height: 24)
            .background {
              if active {
                Capsule().fill(.background).shadow(color: .black.opacity(0.12), radius: 1.5, y: 1)
              }
            }
            .contentShape(.capsule)
        }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
      }
    }.padding(2).background(Color.secondary.opacity(0.12), in: .capsule).fixedSize()
  }
}

/// A short line of secondary text under a page, with `code` set in monospace.
package struct PageNote: View {
  let text: String
  package init(_ text: String) { self.text = text }
  package var body: some View {
    Text(LocalizedStringKey(text)).font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
  }
}

package struct StateBadge: View {
  let title: String
  let tone: Color
  package init(_ title: String, tone: Color) {
    self.title = title
    self.tone = tone
  }
  package var body: some View {
    HStack(spacing: 6) {
      StatusDot(tone)
      Text(title).font(.callout.weight(.medium))
    }.padding(.horizontal, 10).padding(.vertical, 4).background(tone.opacity(0.12), in: .capsule)
  }
}

/// The runtime's state at the top of Overview: a dot and the headline, with its detail below.
package struct OverviewHeader: View {
  let headline: String
  let detail: String
  let tone: Color
  package init(_ headline: String, detail: String, tone: Color) {
    self.headline = headline
    self.detail = detail
    self.tone = tone
  }
  package var body: some View {
    Surface {
      HStack(spacing: 10) {
        StatusDot(tone, size: 12)
        Text(headline).font(.largeTitle.bold())
      }
      Text(detail).font(.callout).foregroundStyle(.secondary)
    }
  }
}

/// The menu bar item's contents, laid out as a menu.
package struct StatusMenu: View {
  package struct Agent: Identifiable {
    package let id: String
    package let place: String
    package init(_ name: String, in place: String) {
      id = name
      self.place = place
    }
  }
  let headline: String
  let detail: String
  let tone: Color
  let waiting: [WaitingItem]
  let agents: [Agent]
  let open: () -> Void
  let copy: (() -> Void)?
  let settings: (() -> Void)?
  let quit: () -> Void
  package init(
    headline: String, detail: String, tone: Color, waiting: [WaitingItem] = [],
    agents: [Agent] = [], open: @escaping () -> Void, copy: (() -> Void)? = nil,
    settings: (() -> Void)? = nil, quit: @escaping () -> Void = { NSApp.terminate(nil) }
  ) {
    self.headline = headline
    self.detail = detail
    self.tone = tone
    self.waiting = waiting
    self.agents = agents
    self.open = open
    self.copy = copy
    self.settings = settings
    self.quit = quit
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 2) {
        HStack(spacing: 7) {
          StatusDot(tone, size: 8)
          Text(headline).fontWeight(.semibold)
        }
        Text(detail).font(.caption).foregroundStyle(.secondary).padding(.leading, 15)
      }.padding(.horizontal, 10).padding(.vertical, 6)
      if !waiting.isEmpty {
        Divider().padding(.vertical, 4)
        heading("Waiting for you", tone: .orange)
        ForEach(waiting) { item in
          MenuRow(item.line, action: item.action)
        }
      }
      if !agents.isEmpty {
        Divider().padding(.vertical, 4)
        heading("Agents", tone: .secondary)
        ForEach(agents) { agent in MenuRow(agent.id, trailing: agent.place, action: open) }
      }
      Divider().padding(.vertical, 4)
      MenuRow("Open Macus", action: open)
      if let copy { MenuRow("Copy MCP Endpoint", action: copy) }
      if let settings { MenuRow("Settings…", action: settings) }
      Divider().padding(.vertical, 4)
      MenuRow("Quit Macus.app", action: quit)
      Text("Quitting the app leaves the runtime running.").font(.caption)
        .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.bottom, 4)
    }.padding(5).frame(width: 300, alignment: .leading)
  }
  private func heading(_ title: String, tone: Color) -> some View {
    Text(title).font(.caption.weight(.semibold)).foregroundStyle(tone)
      .padding(.horizontal, 10).padding(.vertical, 3)
  }
}

private struct MenuRow: View {
  let title: String
  let trailing: String?
  let action: () -> Void
  @State private var hovered = false
  init(_ title: String, trailing: String? = nil, action: @escaping () -> Void) {
    self.title = title
    self.trailing = trailing
    self.action = action
  }
  var body: some View {
    Button(action: action) {
      HStack {
        Text(title).lineLimit(1)
        Spacer(minLength: 12)
        if let trailing {
          Text(trailing).foregroundStyle(hovered ? Color.white.opacity(0.85) : .secondary)
        }
      }.padding(.horizontal, 10).padding(.vertical, 4)
        .foregroundStyle(hovered ? Color.white : .primary)
        .background(hovered ? Color.accentColor : .clear, in: .rect(cornerRadius: 5))
        .contentShape(.rect)
    }.buttonStyle(.plain).onHover { hovered = $0 }
  }
}
