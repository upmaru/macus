import SwiftUI

/// What the graph's line styles mean, in a glass capsule as tall as the zoom controls.
private struct Legend: View {
  let items: [(String, Relationship.Kind)]
  var body: some View {
    HStack(spacing: 14) {
      ForEach(items.indices, id: \.self) { index in
        let edge = Relationship("", "", items[index].1)
        HStack(spacing: 5) {
          Path { path in
            path.move(to: CGPoint(x: 0, y: 2))
            path.addLine(to: CGPoint(x: 18, y: 2))
          }
          .stroke(edge.color, style: StrokeStyle(lineWidth: 2.2, dash: edge.dash)).frame(
            width: 18, height: 4)
          Text(items[index].0).font(.caption)
        }
      }
    }.fixedSize().padding(.horizontal, 12).frame(height: 32).glassEffect(.regular, in: .capsule)
  }
}

/// How far graph controls sit from the window's edges: the zoom controls' inset. They float in
/// the toolbar's row rather than being toolbar items, which the row would centre 8pt from the top.
private let graphInset: CGFloat = 16

/// What the Network page shows about a selected node.
package struct NodeDetails {
  package let summary: String
  package let facts: [(String, String)]
  package let columns: [String]
  package let rows: [[String]]
  package init(
    summary: String, facts: [(String, String)], columns: [String] = [], rows: [[String]] = []
  ) {
    self.summary = summary
    self.facts = facts
    self.columns = columns
    self.rows = rows
  }
}

package struct NetworkMap: View {
  let map: RelationshipMap
  let routes: [String: [String]]
  let details: [String: NodeDetails]
  @State private var project: String?
  @State private var selection: String?
  let inspect: ((MapItem) -> Void)?
  package init(
    _ map: RelationshipMap, routes: [String: [String]] = [:],
    details: [String: NodeDetails] = [:],
    inspect: ((MapItem) -> Void)? = nil
  ) {
    self.map = map
    self.routes = routes
    self.details = details
    self.inspect = inspect
  }
  package var body: some View {
    let projects = ProjectOrder.sorted(map.items.compactMap(\.project))
    let visible = map.filtered(project: project)
    // The canvas runs to the top of the window.
    Color.clear.background {
      RelationshipCanvas(visible, agents: false, selection: $selection).id(project)
        .ignoresSafeArea(.container, edges: .top)
    }
    // The project filter and the legend float at the top, inset like the zoom controls.
    .overlay(alignment: .top) {
      HStack(alignment: .top) {
        if !projects.isEmpty { filter(projects) }
        Spacer(minLength: 12)
        Legend(items: [("Running", .network), ("Stopped", .stopped), ("Web route", .route)])
      }.padding(graphInset).ignoresSafeArea(.container, edges: .top)
    }
    .overlay(alignment: .bottomLeading) {
      if let node = visible.items.first(where: { $0.id == selection }) {
        panel(node).padding(16)
      }
    }
    .onChange(of: project) { _, _ in selection = nil }
    .onChange(of: projects) { _, list in
      if let project, !list.contains(project) { self.project = nil }
    }
  }

  private func filter(_ projects: [String]) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 0) {
        ForEach([nil] + projects.map(Optional.some), id: \.self) { item in
          Button {
            project = item
          } label: {
            Text(item ?? "All projects").font(
              .callout.weight(project == item ? .semibold : .regular)
            )
            .padding(.horizontal, 11).frame(height: 26)
            .background {
              if project == item { Capsule().fill(.primary.opacity(0.12)) }
            }.contentShape(.capsule)
          }.buttonStyle(.plain).accessibilityAddTraits(project == item ? .isSelected : [])
        }
      }.fixedSize()
      Picker("Project", selection: $project) {
        Text("All projects").tag(nil as String?)
        ForEach(projects, id: \.self) { Text($0).tag(Optional($0)) }
      }.labelsHidden().pickerStyle(.menu).fixedSize()
    }.padding(3).glassEffect(.regular, in: .capsule)
  }

  private func panel(_ node: MapItem) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      HStack {
        Text(node.label).font(.headline)
        Spacer()
        Button {
          selection = nil
        } label: {
          Image(systemName: "xmark").foregroundStyle(.secondary).frame(width: 24, height: 24)
            .contentShape(.rect)
        }.buttonStyle(.plain).accessibilityLabel("Close details")
      }
      if let detail = details[node.id] {
        Text(detail.summary).font(.callout).foregroundStyle(.secondary)
        FactGrid(detail.facts)
        if !detail.rows.isEmpty {
          Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 0) {
            GridRow {
              ForEach(detail.columns, id: \.self) {
                Text($0).font(.caption.weight(.medium)).foregroundStyle(.secondary)
              }
            }.padding(.vertical, 6)
            ForEach(detail.rows.indices, id: \.self) { row in
              Divider().gridCellUnsizedAxes(.horizontal)
              GridRow {
                ForEach(detail.rows[row].indices, id: \.self) { column in
                  Text(detail.rows[row][column])
                    .font(column == 1 ? WorkspaceStyle.mono : .callout)
                }
              }.padding(.vertical, 5)
            }
          }.padding(.horizontal, 10).background(
            .background.opacity(0.6), in: .rect(cornerRadius: 8))
        }
      } else {
        ForEach(node.lines.indices, id: \.self) {
          Text(node.lines[$0]).font($0 >= node.monoFrom ? WorkspaceStyle.mono : .callout)
            .foregroundStyle(.secondary)
        }
      }
      if let rows = routes[node.id] {
        ForEach(rows.indices, id: \.self) {
          Text(rows[$0]).font(WorkspaceStyle.mono).textSelection(.enabled)
        }
      }
      if node.project != nil, let inspect { Button("Open Instance") { inspect(node) } }
    }.padding(16).frame(width: 360, alignment: .leading).glassEffect(
      .regular, in: .rect(cornerRadius: 16))
  }
}

package struct AgentMap<Inspector: View>: View {
  @Environment(\.workspaceLeadingInset) private var leadingInset
  let map: RelationshipMap
  let note: String?
  let act: ((MapItem) -> Void)?
  let inspector: (MapItem) -> Inspector
  @State private var selection: String?
  @State private var shown = false
  @State private var paused = false
  package init(
    _ map: RelationshipMap, note: String? = nil, selected: String? = nil,
    act: ((MapItem) -> Void)? = nil, @ViewBuilder inspector: @escaping (MapItem) -> Inspector
  ) {
    self.map = map
    self.note = note
    self.act = act
    self.inspector = inspector
    _selection = State(initialValue: selected ?? map.items.first?.id)
  }

  package var body: some View {
    // The canvas runs to the top of the window.
    Color.clear.background {
      RelationshipCanvas(
        map, agents: true,
        headings: [0: "Agents connected over MCP", 2: "Instances they work in"],
        selection: Binding(
          get: { selection },
          set: { value in
            selection = value
            if value != nil { shown = true }
          }), act: act
      )
      .ignoresSafeArea(.container, edges: .top)
    }
    // The legend floats at the top, inset like the zoom controls.
    .overlay(alignment: .top) {
      HStack(alignment: .top) {
        ViewThatFits(in: .horizontal) {
          Legend(items: [
            ("Running", .running), ("Waiting for you", .waiting), ("Refused by ExOS", .refused),
            ("Idle or read", .idle), ("Delegated task", .delegated),
          ])
          Legend(items: [
            ("Running", .running), ("Waiting", .waiting), ("Refused", .refused),
            ("Delegated", .delegated),
          ])
        }
        Spacer(minLength: 12)
        if !shown {
          Button {
            shown = true
          } label: {
            Image(systemName: "sidebar.trailing").frame(width: 32, height: 32)
              .contentShape(.circle)
          }.buttonStyle(.plain).glassEffect(.regular.interactive(), in: .circle)
            .help("Show activity").accessibilityLabel("Show Activity")
        }
      }.padding(graphInset).ignoresSafeArea(.container, edges: .top)
    }
    .overlay(alignment: .bottomLeading) {
      if let note {
        ViewThatFits(in: .horizontal) {
          Text(note).font(.caption).fixedSize().padding(.horizontal, 12).frame(height: 32)
            .glassEffect(.regular, in: .capsule)
          PageHelp(title: "About agent calls", explanation: note)
            .frame(width: 32, height: 32).glassEffect(.regular, in: .circle)
        }.padding(.trailing, 140).padding(graphInset)
      }
    }
    // The inspector's split view drops the workspace's safe area, so the sidebar inset is
    // restored inside it.
    .safeAreaPadding(.leading, leadingInset)
    // A native inspector runs the full height of the window, beside the canvas.
    .inspector(isPresented: $shown) {
      panel.inspectorColumnWidth(min: 290, ideal: 340, max: 460)
    }
  }

  @ViewBuilder private var panel: some View {
    if let item = map.items.first(where: { $0.id == selection }) {
      VStack(alignment: .leading, spacing: 0) {
        // The header shares the toolbar's row, so the panel runs to the top of the window.
        HStack(spacing: 8) {
          StatusDot(paused ? .secondary : .green)
          Text("Activity").font(.headline)
          Spacer()
          Button(paused ? "Resume" : "Pause") { paused.toggle() }.controlSize(.small)
          Button("Hide Activity", systemImage: "sidebar.trailing") { shown = false }
            .labelStyle(.iconOnly).buttonStyle(.borderless).help("Hide activity")
        }.padding(.horizontal, 14).frame(height: 52)
        Divider()
        ScrollView {
          VStack(alignment: .leading, spacing: 12) { inspector(item) }
            .frame(maxWidth: .infinity, alignment: .leading).padding(14)
        }.id(item.id)
      }.ignoresSafeArea(.container, edges: .top)
    } else {
      ContentUnavailableView(
        "No agent selected", systemImage: "person.crop.rectangle.stack",
        description: Text("Select an agent or instance to see its activity."))
    }
  }
}
