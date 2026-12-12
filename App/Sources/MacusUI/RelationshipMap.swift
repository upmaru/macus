import SwiftUI

package struct MapItem: Identifiable, Hashable {
  package let id: String
  package let label: String
  package let lines: [String]
  package let column: Int
  package let project: String?
  package let badge: String?
  package let tone: Color
  package init(
    _ id: String, _ label: String, _ lines: [String], column: Int, project: String? = nil,
    badge: String? = nil, tone: Color = .secondary
  ) {
    self.id = id
    self.label = label
    self.lines = lines
    self.column = column
    self.project = project
    self.badge = badge
    self.tone = tone
  }
}

package struct Relationship {
  package enum Kind { case running, idle, waiting, refused, delegated, stopped, route, network }
  package let source: String
  package let target: String
  let kind: Kind
  let label: String?
  package init(_ from: String, _ to: String, _ kind: Kind, label: String? = nil) {
    source = from
    target = to
    self.kind = kind
    self.label = label
  }
  var color: Color {
    switch kind {
    case .running, .route: .blue
    case .waiting: .orange
    case .refused: .red
    case .delegated: .purple
    default: .secondary
    }
  }
  var dash: [CGFloat] {
    switch kind {
    case .delegated, .waiting, .stopped: [6, 5]
    case .idle: [2, 4]
    default: []
    }
  }
}

package struct RelationshipMap {
  package let items: [MapItem]
  package let links: [Relationship]
  package init(items: [MapItem], links: [Relationship]) {
    var ids = Set<String>()
    self.items = items.filter { ids.insert($0.id).inserted }
    self.links = links.filter { ids.contains($0.source) && ids.contains($0.target) }
  }
  package func filtered(project: String?) -> Self {
    guard let project else { return self }
    var visible = Set(items.filter { $0.project == project }.map(\.id))
    var parents = [String: [String]]()
    for link in links { parents[link.target, default: []].append(link.source) }
    var pending = Array(visible)
    while let current = pending.popLast() {
      for parent in parents[current] ?? [] where visible.insert(parent).inserted {
        pending.append(parent)
      }
    }
    return Self(items: items.filter { visible.contains($0.id) }, links: links)
  }
}

private struct Layout {
  var frames: [String: CGRect] = [:]
  var size: CGSize
  init(_ map: RelationshipMap, agents: Bool) {
    let columns = Dictionary(grouping: map.items, by: \.column)
    let gap: CGFloat = agents ? 22 : 10
    let margin: CGFloat = agents ? 78 : 60
    var x: CGFloat = 0
    var height: CGFloat = 0
    for index in columns.keys.sorted() {
      let nodes = columns[index] ?? []
      let width: CGFloat = agents ? 204 : index == 3 ? 250 : 178
      var y: CGFloat = 0
      for node in nodes {
        let h = max(agents ? 82.0 : 50.0, CGFloat(node.lines.count) * 16 + 36)
        frames[node.id] = CGRect(x: x, y: y, width: width, height: h)
        y += h + gap
      }
      height = max(height, y - gap)
      x += width + margin
    }
    for (index, nodes) in columns {
      guard let last = nodes.last, let frame = frames[last.id] else { continue }
      let available = height - frame.maxY
      for (i, node) in nodes.enumerated() {
        let offset =
          nodes.count == 1
          ? (agents && index == 1 ? available : available / 2)
          : available * CGFloat(i) / CGFloat(nodes.count - 1)
        frames[node.id]?.origin.y += offset
      }
    }
    size = CGSize(width: max(1, x - margin), height: max(1, height))
  }
}

package struct RelationshipCanvas: View {
  let map: RelationshipMap
  let agents: Bool
  @Binding var selection: String?
  @State private var zoom: CGFloat = 1
  @State private var offset: CGSize = .zero
  @GestureState private var drag: CGSize = .zero
  @GestureState private var pinch: CGFloat = 1

  package init(_ map: RelationshipMap, agents: Bool, selection: Binding<String?>) {
    self.map = map
    self.agents = agents
    _selection = selection
  }
  package var body: some View {
    GeometryReader { area in
      let layout = Layout(map, agents: agents)
      let fit = max(
        0.1,
        min(
          (area.size.width - 42) / layout.size.width, (area.size.height - 158) / layout.size.height,
          1.18))
      let scale = fit * bounded(zoom * pinch)
      ZStack {
        Color(nsColor: .windowBackgroundColor).ignoresSafeArea()
        ZStack(alignment: .topLeading) {
          Canvas { context, _ in
            for edge in map.links {
              guard let a = layout.frames[edge.source], let b = layout.frames[edge.target] else {
                continue
              }
              let focused = selection == nil || edge.source == selection || edge.target == selection
              let middle = (a.maxX + b.minX) / 2
              let start = CGPoint(x: a.maxX, y: a.midY)
              let end = CGPoint(x: b.minX, y: b.midY)
              var line = Path()
              line.move(to: start)
              line.addCurve(
                to: end, control1: CGPoint(x: middle, y: start.y),
                control2: CGPoint(x: middle, y: end.y))
              context.stroke(
                line, with: .color(edge.color.opacity(!agents || focused ? 1 : 0.32)),
                style: StrokeStyle(
                  lineWidth: focused && agents || edge.kind == .route ? 3 : 1.7, dash: edge.dash))
              if let label = edge.label {
                context.draw(
                  Text(label).font(.caption).foregroundStyle(.secondary),
                  at: CGPoint(x: middle, y: (start.y + end.y) / 2 + 16))
              }
            }
          }.allowsHitTesting(false)
          ForEach(map.items) { node in
            if let rect = layout.frames[node.id] {
              nodeButton(node, rect: rect).position(x: rect.midX, y: rect.midY)
            }
          }
        }.frame(width: layout.size.width, height: layout.size.height)
          .scaleEffect(scale)
          .offset(x: offset.width + drag.width, y: offset.height + drag.height)
      }
      .frame(width: area.size.width, height: area.size.height)
      .contentShape(Rectangle()).clipped()
      .simultaneousGesture(
        DragGesture(minimumDistance: 5).updating($drag) { value, state, _ in
          state = value.translation
        }.onEnded { value in
          offset.width += value.translation.width
          offset.height += value.translation.height
        }
      )
      .simultaneousGesture(
        MagnifyGesture().updating($pinch) { value, state, _ in state = value.magnification }.onEnded
        { setZoom(zoom * $0.magnification) }
      )
      .overlay(alignment: agents ? .bottomLeading : .bottomTrailing) { controls.padding(16) }
    }
  }

  private func nodeButton(_ node: MapItem, rect: CGRect) -> some View {
    let active = selection == node.id
    return Button {
      selection = node.id
    } label: {
      VStack(alignment: .leading, spacing: 3) {
        HStack(spacing: 6) {
          Circle().fill(node.tone).frame(width: 8, height: 8)
          Text(node.label).font(.system(size: 13, weight: .semibold)).truncationMode(.middle)
          Spacer(minLength: 0)
          if let badge = node.badge {
            Text(badge).font(.caption2.weight(.semibold)).foregroundStyle(node.tone)
              .padding(.horizontal, 5).padding(.vertical, 2).background(
                node.tone.opacity(0.12), in: .capsule)
          }
        }
        ForEach(node.lines.indices, id: \.self) { index in
          Text(node.lines[index]).font(.system(size: 12)).foregroundStyle(.secondary)
        }
      }.lineLimit(1).padding(.horizontal, 11).frame(
        width: rect.width, height: rect.height, alignment: .leading
      )
      .background(.background, in: .rect(cornerRadius: 10))
      .background(Color(nsColor: .controlBackgroundColor), in: .rect(cornerRadius: 10))
      .overlay {
        RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(active ? 0.07 : 0))
          .strokeBorder(
            active ? Color.accentColor : WorkspaceStyle.border, lineWidth: active ? 2 : 1)
      }
      .shadow(color: .accentColor.opacity(active ? 0.14 : 0), radius: 8, y: 4)
      .contentShape(.rect(cornerRadius: 10))
    }.buttonStyle(.plain).accessibilityAddTraits(active ? .isSelected : [])
      .help(([node.label] + node.lines).joined(separator: "\n"))
  }

  private var controls: some View {
    HStack(spacing: 0) {
      Button {
        setZoom(zoom / 1.2)
      } label: {
        Image(systemName: "minus").frame(width: 32, height: 28)
      }.accessibilityLabel("Zoom out")
      Button {
        zoom = 1
        offset = .zero
      } label: {
        Text("\(Int((bounded(zoom*pinch)*100).rounded()))%").monospacedDigit().frame(
          width: 52, height: 28)
      }.help("Fit graph")
      Button {
        setZoom(zoom * 1.2)
      } label: {
        Image(systemName: "plus").frame(width: 32, height: 28)
      }.accessibilityLabel("Zoom in")
    }.buttonStyle(.plain).padding(4).glassEffect(.regular, in: .capsule)
  }
  private func bounded(_ value: CGFloat) -> CGFloat { min(6, max(0.5, value)) }
  private func setZoom(_ value: CGFloat) {
    let next = bounded(value)
    offset = CGSize(width: offset.width * next / zoom, height: offset.height * next / zoom)
    zoom = next
  }
}
