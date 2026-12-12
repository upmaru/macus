import SwiftUI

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
          .stroke(edge.color, style: StrokeStyle(lineWidth: 2.5, dash: edge.dash)).frame(
            width: 18, height: 4)
          Text(items[index].0).font(.callout)
        }
      }
    }.fixedSize().padding(.horizontal, 14).padding(.vertical, 9).glassEffect(.regular, in: .capsule)
  }
}

package struct NetworkMap: View {
  let map: RelationshipMap
  let routes: [String: [String]]
  @State private var project: String?
  @State private var selection: String?
  let inspect: ((MapItem) -> Void)?
  package init(
    _ map: RelationshipMap, routes: [String: [String]] = [:], inspect: ((MapItem) -> Void)? = nil
  ) {
    self.map = map
    self.routes = routes
    _selection = State(initialValue: map.items.first { routes[$0.id] != nil }?.id)
    self.inspect = inspect
  }
  package var body: some View {
    let projects = Set(map.items.compactMap(\.project)).sorted()
    let visible = map.filtered(project: project)
    RelationshipCanvas(visible, agents: false, selection: $selection).id(project)
      .overlay(alignment: .topLeading) {
        HStack {
          if !projects.isEmpty {
            ViewThatFits(in: .horizontal) {
              HStack(spacing: 2) {
                ForEach([nil] + projects.map(Optional.some), id: \.self) { item in
                  Button {
                    project = item
                  } label: {
                    Text(item ?? "All projects").font(
                      .callout.weight(project == item ? .semibold : .regular)
                    )
                    .padding(.horizontal, 12).frame(height: 28)
                    .background(project == item ? Color.primary.opacity(0.1) : .clear, in: .capsule)
                  }.buttonStyle(.plain).accessibilityAddTraits(project == item ? .isSelected : [])
                }
              }.fixedSize()
              Picker("Project", selection: $project) {
                Text("All projects").tag(nil as String?)
                ForEach(projects, id: \.self) { Text($0).tag(Optional($0)) }
              }.labelsHidden().pickerStyle(.menu).fixedSize()
            }.padding(5).glassEffect(
              .regular, in: .capsule)
          }
          Spacer()
          Legend(items: [("Running", .network), ("Stopped", .stopped), ("Web route", .route)])
        }.padding(16)
      }
      .overlay(alignment: .bottomLeading) {
        if let node = visible.items.first(where: { $0.id == selection }) {
          VStack(alignment: .leading, spacing: 8) {
            HStack {
              Text(node.label).font(.headline)
              Spacer()
              Button {
                selection = nil
              } label: {
                Image(systemName: "xmark")
              }.buttonStyle(.plain).accessibilityLabel("Close details")
            }
            ForEach(node.lines.indices, id: \.self) {
              Text(node.lines[$0]).foregroundStyle(.secondary)
            }
            if let rows = routes[node.id] {
              ForEach(rows.indices, id: \.self) {
                Text(rows[$0]).font(.callout.monospaced()).textSelection(.enabled)
              }
            }
            if node.project != nil, let inspect { Button("Open instance") { inspect(node) } }
          }.padding(16).frame(width: 340, alignment: .leading).glassEffect(
            .regular, in: .rect(cornerRadius: 18)
          ).padding(16)
        }
      }
      .onChange(of: project) { _, _ in selection = nil }
      .onChange(of: projects) { _, list in
        if let project, !list.contains(project) { self.project = nil }
      }
      .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
  }
}

package struct AgentMap<Inspector: View>: View {
  let map: RelationshipMap
  let inspector: (MapItem) -> Inspector
  @State private var selection: String?
  package init(_ map: RelationshipMap, @ViewBuilder inspector: @escaping (MapItem) -> Inspector) {
    self.map = map
    self.inspector = inspector
    _selection = State(initialValue: map.items.first?.id)
  }

  package var body: some View {
    GeometryReader { viewport in
      let narrow = viewport.size.width < 900
      let layout =
        narrow ? AnyLayout(VStackLayout(spacing: 0)) : AnyLayout(HStackLayout(spacing: 0))
      layout {
        RelationshipCanvas(map, agents: true, selection: $selection)
          .overlay(alignment: .topLeading) {
            ViewThatFits {
              Legend(items: [
                ("Running", .running), ("Waiting for you", .waiting), ("Refused by ExOS", .refused),
                ("Idle or read", .idle), ("Delegated task", .delegated),
              ])
              Legend(items: [
                ("Running", .running), ("Waiting", .waiting), ("Refused", .refused),
                ("Delegated", .delegated),
              ])
            }.padding(16)
          }
        if let item = map.items.first(where: { $0.id == selection }) {
          VStack(alignment: .leading, spacing: 0) {
            HStack {
              Circle().fill(item.tone).frame(width: 8, height: 8)
              Text("Activity").font(.headline)
              Spacer()
              Button {
                selection = nil
              } label: {
                Image(systemName: "xmark")
              }.buttonStyle(.plain).accessibilityLabel("Close activity")
            }.padding(14)
            Divider()
            ScrollView {
              VStack(alignment: .leading, spacing: 10) {
                Text(item.label).font(.headline)
                ForEach(item.lines.indices, id: \.self) {
                  Text(item.lines[$0]).foregroundStyle(.secondary)
                }
                inspector(item)
              }.frame(maxWidth: .infinity, alignment: .leading).padding(14)
            }.id(item.id)
          }.frame(width: narrow ? nil : 300, height: narrow ? 175 : nil).glassEffect(
            .regular, in: .rect(cornerRadius: 18)
          ).padding(8)
        }
      }
    }.toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
  }
}
