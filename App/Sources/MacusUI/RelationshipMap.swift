import AppKit
import SwiftUI

package struct MapItem: Identifiable, Hashable {
  package let id: String
  package let label: String
  package let lines: [String]
  package let column: Int
  package let project: String?
  package let badge: String?
  /// The status dot's color; `.clear` shows no dot.
  package let tone: Color
  /// A short annotation after the label, such as "Docker engine".
  package var note: String?
  /// Lines from this index on are set in monospace.
  package var monoFrom = Int.max
  /// A colored line under the others, such as what an agent is doing there.
  package var status: String?
  package var statusTone: Color = .blue
  /// Shows the node as waiting for the owner: dashed orange.
  package var waiting = false
  /// A hollow dot, for something stopped.
  package var hollow = false
  /// Draws this node joined under another node in the same column.
  package var attached: String?
  /// The title of a button on the node, such as "Review…".
  package var action: String?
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
  package func with(_ change: (inout Self) -> Void) -> Self {
    var copy = self
    change(&copy)
    return copy
  }
  var rows: Int { lines.count + (status == nil ? 0 : 1) }
}

package struct Relationship {
  package enum Kind {
    case running, idle, waiting, refused, delegated, stopped, route, network
    /// A web route from the ingress to an instance that serves it.
    case served
  }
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
    case .running, .route, .served: .blue
    case .waiting: .orange
    case .refused: .red
    case .delegated: .purple
    default: .secondary
    }
  }
  var dash: [CGFloat] {
    switch kind {
    case .delegated, .waiting, .stopped: [6, 5]
    case .idle, .served: [2, 4]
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
  var columns: [Int: CGRect] = [:]
  init(_ map: RelationshipMap, agents: Bool, top: CGFloat) {
    let byColumn = Dictionary(grouping: map.items, by: \.column)
    let gap: CGFloat = agents ? 22 : 12
    let margin: CGFloat = agents ? 130 : 56
    var x: CGFloat = 0
    var height: CGFloat = 0
    var groups = [Int: [[MapItem]]]()
    for index in byColumn.keys.sorted() {
      var stacks = [[MapItem]]()
      for node in byColumn[index] ?? [] {
        if node.attached != nil, !stacks.isEmpty {
          stacks[stacks.count - 1].append(node)
        } else {
          stacks.append([node])
        }
      }
      let width: CGFloat = agents ? 250 : index == 3 ? 236 : 186
      var y = top
      for stack in stacks {
        for node in stack {
          let h = max(
            agents ? 70.0 : 48.0,
            CGFloat(node.rows) * 15 + 30 + (node.action == nil ? 0 : 26))
          frames[node.id] = CGRect(x: x, y: y, width: width, height: h)
          y += h
        }
        y += gap
      }
      groups[index] = stacks
      height = max(height, y - gap)
      columns[index] = CGRect(x: x, y: 0, width: width, height: 0)
      x += width + margin
    }
    for (index, stacks) in groups {
      guard let last = stacks.last?.last, let frame = frames[last.id] else { continue }
      let available = height - frame.maxY
      for (i, stack) in stacks.enumerated() {
        let offset =
          stacks.count == 1
          ? (agents && index == 1 ? available : available / 2)
          : agents && index == 0 ? 0 : available * CGFloat(i) / CGFloat(stacks.count - 1)
        for node in stack { frames[node.id]?.origin.y += offset }
      }
    }
    size = CGSize(width: max(1, x - margin), height: max(1, height))
  }
}

package struct RelationshipCanvas: View {
  let map: RelationshipMap
  let agents: Bool
  let headings: [Int: String]
  let act: ((MapItem) -> Void)?
  @Binding var selection: String?
  @State private var zoom: CGFloat = 1
  @State private var offset: CGSize = .zero
  @GestureState private var drag: CGSize = .zero
  @GestureState private var pinch: CGFloat = 1
  /// The canvas's frame in its window, and the window, for placing scroll events.
  @State private var frame: CGRect = .zero
  @State private var window = WindowBox()
  @State private var scrollMonitor: Any?

  package init(
    _ map: RelationshipMap, agents: Bool, headings: [Int: String] = [:],
    selection: Binding<String?>, act: ((MapItem) -> Void)? = nil
  ) {
    self.map = map
    self.agents = agents
    self.headings = headings
    self.act = act
    _selection = selection
  }
  package var body: some View {
    GeometryReader { area in
      let layout = Layout(map, agents: agents, top: headings.isEmpty ? 0 : 34)
      let fit = max(
        0.1,
        min(
          (area.size.width - 60) / layout.size.width, (area.size.height - 150) / layout.size.height,
          1.1))
      let scale = fit * bounded(zoom * pinch)
      ZStack {
        DotGrid().ignoresSafeArea()
        ZStack(alignment: .topLeading) {
          // The graph is laid out at the zoomed size rather than scaled as a picture, so text and
          // lines are drawn at full resolution at every zoom level.
          Canvas { context, _ in
            context.scaleBy(x: scale, y: scale)
            for edge in map.links {
              guard let a = layout.frames[edge.source], let b = layout.frames[edge.target] else {
                continue
              }
              let touches = edge.source == selection || edge.target == selection
              let focused = selection == nil || touches
              let start = CGPoint(x: a.maxX, y: a.midY)
              let end = CGPoint(x: b.minX, y: b.midY)
              let middle = (start.x + end.x) / 2
              var line = Path()
              line.move(to: start)
              line.addCurve(
                to: end, control1: CGPoint(x: middle, y: start.y),
                control2: CGPoint(x: middle, y: end.y))
              let color: Color =
                !agents && touches && edge.kind == .network ? .accentColor : edge.color
              context.stroke(
                line, with: .color(color.opacity(!agents || focused ? 1 : 0.3)),
                style: StrokeStyle(
                  lineWidth: (agents && focused && selection != nil) || (!agents && touches)
                    ? 2.6
                    : 1.7, lineCap: .round, dash: edge.dash))
              if let label = edge.label {
                context.draw(
                  Text(label).font(.caption).foregroundStyle(.secondary),
                  at: CGPoint(x: start.x + 18, y: end.y + (end.y > start.y ? 14 : -10)))
              }
            }
          }.allowsHitTesting(false)
          ForEach(headings.sorted(by: { $0.key < $1.key }), id: \.key) { column, title in
            if let rect = layout.columns[column] {
              Text(title).font(.system(size: 10 * scale, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: (rect.width + 120) * scale, alignment: .leading)
                .position(x: (rect.minX + (rect.width + 120) / 2) * scale, y: 8 * scale)
            }
          }
          ForEach(map.items) { node in
            if let rect = layout.frames[node.id] {
              nodeView(node, rect: rect, scale: scale)
                .position(x: rect.midX * scale, y: rect.midY * scale)
            }
          }
        }.frame(width: layout.size.width * scale, height: layout.size.height * scale)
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
      .overlay(alignment: .bottomTrailing) { controls.padding(16) }
      .onGeometryChange(for: CGRect.self) {
        $0.frame(in: .global)
      } action: {
        frame = $0
      }
      .background { WindowReader(box: window) }
    }
    .onAppear {
      // SwiftUI has no scroll-wheel event on macOS, so the canvas watches its window's scrolls
      // and uses those made while the pointer is over it.
      scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
        MainActor.assumeIsolated { scroll(event) } ? nil : event
      }
    }
    .onDisappear {
      if let scrollMonitor { NSEvent.removeMonitor(scrollMonitor) }
      scrollMonitor = nil
    }
  }

  private func nodeView(_ node: MapItem, rect: CGRect, scale s: CGFloat) -> some View {
    let active = selection == node.id
    let joined = map.items.contains { $0.attached == node.id }
    let top: CGFloat = node.attached == nil ? 10 * s : 0
    let bottom: CGFloat = joined ? 0 : 10 * s
    let shape = UnevenRoundedRectangle(
      topLeadingRadius: top, bottomLeadingRadius: bottom, bottomTrailingRadius: bottom,
      topTrailingRadius: top)
    let border: Color =
      active ? .accentColor : node.waiting ? .orange.opacity(0.8) : WorkspaceStyle.border
    let stroke = StrokeStyle(
      lineWidth: (active ? 2 : 1) * s, dash: node.waiting ? [4 * s, 3 * s] : [])
    let tint: Color = node.waiting ? .orange.opacity(0.07) : .clear
    let traits: AccessibilityTraits = active ? [.isButton, .isSelected] : .isButton
    let help = ([node.label] + node.lines + (node.status.map { [$0] } ?? [])).joined(
      separator: "\n")
    return nodeBody(node, scale: s)
      .frame(width: rect.width * s, height: rect.height * s, alignment: .leading)
      .background(tint, in: shape)
      .background(WorkspaceStyle.card, in: shape)
      .overlay { shape.strokeBorder(border, style: stroke) }
      .shadow(color: .black.opacity(0.05), radius: 2 * s, y: s)
      .contentShape(shape)
      .onTapGesture { selection = node.id }
      .accessibilityElement(children: .contain)
      .accessibilityAddTraits(traits)
      .accessibilityLabel(node.label)
      .accessibilityAction { selection = node.id }
      .help(help)
  }

  /// A node's contents, with every size multiplied by the zoom so text renders sharply.
  private func nodeBody(_ node: MapItem, scale s: CGFloat) -> some View {
    VStack(alignment: .leading, spacing: 2 * s) {
      HStack(spacing: 6 * s) {
        if node.tone != .clear { StatusDot(node.tone, hollow: node.hollow, size: 7 * s) }
        Text(node.label).font(.system(size: 13 * s, weight: .semibold)).layoutPriority(1)
        if let note = node.note {
          Text(note).font(.system(size: 10 * s)).foregroundStyle(.secondary)
        }
        Spacer(minLength: 0)
        if let badge = node.badge {
          Text(badge).font(.system(size: 10 * s, weight: .semibold)).foregroundStyle(.blue)
            .padding(.horizontal, 6 * s).padding(.vertical, 2 * s)
            .background(.blue.opacity(0.1), in: .capsule)
        }
      }
      ForEach(node.lines.indices, id: \.self) { index in
        let mono = index >= node.monoFrom
        Text(node.lines[index])
          .font(
            mono ? .system(size: 11 * s, design: .monospaced) : .system(size: 11 * s)
          )
          .foregroundStyle(mono ? .primary : .secondary)
      }
      if let status = node.status {
        Text(status).font(.system(size: 11 * s)).foregroundStyle(node.statusTone)
      }
      if let action = node.action, let act {
        // A system button can't grow with the zoom, so the action is drawn to match one.
        Button {
          act(node)
        } label: {
          Text(action).font(.system(size: 11 * s, weight: .medium)).foregroundStyle(.white)
            .padding(.horizontal, 8 * s).frame(height: 20 * s)
            .background(Color.accentColor, in: .rect(cornerRadius: 5 * s))
        }.buttonStyle(.plain).padding(.top, 3 * s)
      }
    }.lineLimit(1).truncationMode(.middle).padding(.horizontal, 11 * s)
  }

  private var controls: some View {
    HStack(spacing: 0) {
      Button {
        setZoom(zoom / 1.2)
      } label: {
        // A plain button only takes clicks on its drawn content, so each label claims its frame.
        Image(systemName: "minus").frame(width: 30, height: 26).contentShape(.rect)
      }.accessibilityLabel("Zoom out")
      Button {
        zoom = 1
        offset = .zero
      } label: {
        Text("\(Int((bounded(zoom*pinch)*100).rounded()))%").monospacedDigit().frame(
          width: 48, height: 26
        ).contentShape(.rect)
      }.help("Fit graph")
      Button {
        setZoom(zoom * 1.2)
      } label: {
        Image(systemName: "plus").frame(width: 30, height: 26).contentShape(.rect)
      }.accessibilityLabel("Zoom in")
    }.buttonStyle(.plain).font(.callout).padding(3).glassEffect(.regular, in: .capsule)
  }
  private func bounded(_ value: CGFloat) -> CGFloat { min(6, max(0.5, value)) }
  /// Zooms so the graph point under `focus` (relative to the canvas centre) stays put.
  private func setZoom(_ value: CGFloat, around focus: CGPoint = .zero) {
    let next = bounded(value)
    let ratio = next / zoom
    offset = CGSize(
      width: focus.x - (focus.x - offset.width) * ratio,
      height: focus.y - (focus.y - offset.height) * ratio)
    zoom = next
  }

  /// Scrolling over the canvas: a mouse wheel or Command-scroll zooms toward the pointer, and a
  /// trackpad's two-finger scroll moves the graph. Returns whether the event was used.
  private func scroll(_ event: NSEvent) -> Bool {
    guard let host = window.window, event.window === host, let content = host.contentView else {
      return false
    }
    let point = content.convert(event.locationInWindow, from: nil)
    let local = CGPoint(
      x: point.x, y: content.isFlipped ? point.y : content.bounds.height - point.y)
    guard frame.contains(local) else { return false }
    let pointer = CGPoint(x: local.x - frame.midX, y: local.y - frame.midY)
    if !event.hasPreciseScrollingDeltas {
      setZoom(zoom * exp(event.scrollingDeltaY * 0.1), around: pointer)
    } else if event.modifierFlags.contains(.command) {
      setZoom(zoom * exp(event.scrollingDeltaY * 0.01), around: pointer)
    } else {
      offset.width += event.scrollingDeltaX
      offset.height += event.scrollingDeltaY
    }
    return true
  }
}

/// The dotted canvas the graphs sit on.
private struct DotGrid: View {
  var body: some View {
    Canvas { context, size in
      let dot = Path(ellipseIn: CGRect(x: 0, y: 0, width: 1.4, height: 1.4))
      var y: CGFloat = 0
      while y < size.height {
        var x: CGFloat = 0
        while x < size.width {
          context.fill(dot.offsetBy(dx: x, dy: y), with: .color(.secondary.opacity(0.22)))
          x += 18
        }
        y += 18
      }
    }.background(Color(nsColor: .windowBackgroundColor))
  }
}

/// Holds the window a canvas is in, so its scroll monitor ignores other windows.
@MainActor private final class WindowBox {
  weak var window: NSWindow?
}

/// Reports the window it is placed in.
private struct WindowReader: NSViewRepresentable {
  let box: WindowBox
  func makeNSView(context: Context) -> NSView { Reader(box: box) }
  func updateNSView(_ view: NSView, context: Context) {}

  private final class Reader: NSView {
    let box: WindowBox
    init(box: WindowBox) {
      self.box = box
      super.init(frame: .zero)
    }
    required init?(coder: NSCoder) { nil }
    override func viewDidMoveToWindow() { box.window = window }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  }
}
