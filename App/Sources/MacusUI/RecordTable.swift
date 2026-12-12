import SwiftUI

/// One cell of a record table: its text, an optional second line and how to show them.
package struct RecordCell: Sendable {
  package var text: String
  package var detail: String?
  package var mono = false
  package var detailMono = false
  package var bold = false
  package var link = false
  package var tone: Color?
  package var dot: Color?
  package var hollow = false
  package init(
    _ text: String, detail: String? = nil, mono: Bool = false, detailMono: Bool = false,
    bold: Bool = false, link: Bool = false, tone: Color? = nil, dot: Color? = nil,
    hollow: Bool = false
  ) {
    self.text = text
    self.detail = detail
    self.mono = mono
    self.detailMono = detailMono
    self.bold = bold
    self.link = link
    self.tone = tone
    self.dot = dot
    self.hollow = hollow
  }
}

package struct RecordRow: Identifiable, Sendable {
  package let id: String
  package let category: String
  /// A row that spans the table with a remark, such as records the gateway dropped.
  package let note: String?
  private let make: @Sendable () -> [RecordCell]
  package var cells: [RecordCell] { make() }
  package var values: [String] { cells.flatMap { [$0.text] + ($0.detail.map { [$0] } ?? []) } }

  package init(_ id: String, _ values: [String], category: String = "") {
    self.id = id
    self.category = category
    note = nil
    make = { values.map { RecordCell($0) } }
  }

  // Format long histories only for visible rows or a text search.
  package init(_ id: String, category: String, cells: @escaping @Sendable () -> [String]) {
    self.id = id
    self.category = category
    note = nil
    make = { cells().map { RecordCell($0) } }
  }

  package init(_ id: String, category: String = "", rich: @escaping @Sendable () -> [RecordCell]) {
    self.id = id
    self.category = category
    note = nil
    make = rich
  }

  package init(note id: String, _ text: String, category: String = "") {
    self.id = id
    self.category = category
    note = text
    make = { [RecordCell(text)] }
  }

  package func matches(query: String, category: String) -> Bool {
    (category.isEmpty || self.category.caseInsensitiveCompare(category) == .orderedSame)
      && (query.isEmpty || self.category.localizedCaseInsensitiveContains(query)
        || values.contains { $0.localizedCaseInsensitiveContains(query) })
  }
}

/// A table in a rounded surface whose columns share the available width. `widths` are each
/// column's minimum; wider space is shared out in the same proportions.
package struct RecordTable: View {
  let columns: [String]
  let rows: [RecordRow]
  let widths: [CGFloat]
  let scrolls: Bool
  let action: ((RecordRow) -> Void)?
  @State private var available: CGFloat = 0
  @State private var height: CGFloat = 0
  package init(
    _ columns: [String], widths: [CGFloat], rows: [RecordRow], scrolls: Bool = false,
    action: ((RecordRow) -> Void)? = nil
  ) {
    self.columns = columns
    self.widths = widths
    self.rows = rows
    self.scrolls = scrolls
    self.action = action
  }

  package var body: some View {
    let padding = CGFloat(columns.count) * 16 + 8
    let content = columns.indices.reduce(0) { $0 + width($1) }
    let minimum = content + padding
    let scale = max(1, (available - padding) / max(1, content))
    let table = LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
      Section {
        ForEach(rows.enumerated(), id: \.element.id) { index, row in
          Group {
            if let note = row.note {
              Text(note).font(.caption.italic()).foregroundStyle(.orange)
                .frame(maxWidth: .infinity).padding(.vertical, 5)
                .background(Color.orange.opacity(0.06))
            } else if let action {
              Button {
                action(row)
              } label: {
                line(row.cells, scale: scale)
              }.buttonStyle(.plain)
            } else {
              line(row.cells, scale: scale).textSelection(.enabled)
            }
          }.id(row.id)
          if index < rows.count - 1 { Divider() }
        }
      } header: {
        line(columns.map { RecordCell($0) }, scale: scale, header: true)
          .background(WorkspaceStyle.card).overlay(alignment: .bottom) { Divider() }
      }
    }.frame(width: max(available, minimum), alignment: .leading)
      .frame(minHeight: scrolls ? height : nil, alignment: .top)

    Group {
      if scrolls {
        ScrollViewReader { proxy in
          ScrollView([.horizontal, .vertical]) { table }.contentMargins(0, for: .scrollContent)
            .onAppear { proxy.scrollTo(rows.last?.id, anchor: .bottom) }
            .onChange(of: rows.last?.id) { _, last in
              withAnimation { proxy.scrollTo(last, anchor: .bottom) }
            }
        }
      } else {
        ScrollView(.horizontal) { table }.scrollBounceBehavior(.basedOnSize, axes: .horizontal)
          .contentMargins(0, for: .scrollContent)
      }
    }
    .onGeometryChange(for: CGSize.self) {
      $0.size
    } action: {
      available = $0.width
      height = $0.height
    }
    .background(WorkspaceStyle.card, in: .rect(cornerRadius: WorkspaceStyle.radius))
    .clipShape(.rect(cornerRadius: WorkspaceStyle.radius))
    .overlay {
      RoundedRectangle(cornerRadius: WorkspaceStyle.radius).strokeBorder(WorkspaceStyle.border)
        .allowsHitTesting(false)
    }
  }

  private func width(_ index: Int) -> CGFloat {
    widths.indices.contains(index) ? widths[index] : 112
  }

  private func line(_ cells: [RecordCell], scale: CGFloat, header: Bool = false) -> some View {
    HStack(alignment: .center, spacing: 0) {
      ForEach(columns.indices, id: \.self) { i in
        let cell = cells.indices.contains(i) ? cells[i] : RecordCell("—")
        RecordCellView(cell: cell, header: header)
          .frame(width: width(i) * scale, alignment: .leading).padding(.horizontal, 8)
      }
    }.padding(.vertical, header ? 6 : 7).padding(.horizontal, 4)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(header ? WorkspaceStyle.band : .clear)
      .contentShape(Rectangle())
  }
}

private struct RecordCellView: View {
  let cell: RecordCell
  let header: Bool
  var body: some View {
    if header {
      Text(cell.text).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
    } else {
      HStack(spacing: 6) {
        if let dot = cell.dot { StatusDot(dot, hollow: cell.hollow) }
        VStack(alignment: .leading, spacing: 1) {
          Text(cell.text)
            .font(cell.mono ? WorkspaceStyle.mono : .system(size: 12.5))
            .fontWeight(cell.bold ? .semibold : nil)
            .foregroundStyle(cell.link ? Color.accentColor : cell.tone ?? .primary)
            .lineLimit(cell.mono ? 2 : 1).truncationMode(.middle)
          if let detail = cell.detail {
            Text(detail).font(cell.detailMono ? .system(size: 10.5, design: .monospaced) : .caption)
              .foregroundStyle(.secondary).lineLimit(1)
          }
        }
      }.help(([cell.text] + (cell.detail.map { [$0] } ?? [])).joined(separator: "\n"))
    }
  }
}

/// A capsule showing whether records arrive live.
package struct LiveBadge: View {
  let live: Bool
  package init(live: Bool) { self.live = live }
  package var body: some View {
    HStack(spacing: 6) {
      StatusDot(live ? .green : .secondary)
      Text(live ? "Live" : "Saved history").font(.callout.weight(.medium))
    }.padding(.horizontal, 10).padding(.vertical, 4)
      .background(WorkspaceStyle.card, in: .capsule)
      .overlay { Capsule().strokeBorder(WorkspaceStyle.border) }
  }
}

package struct AccessTable: View {
  /// The board's protocol filters, in order. A protocol the app does not know is added after them
  /// as recorded.
  static let known = ["incus": "Incus", "docker": "Docker", "runtime": "Runtime", "mcp": "MCP"]
  static let order = ["incus", "docker", "runtime", "mcp", "live"]
  let rows: [RecordRow]
  let status: String
  let live: Bool
  @State private var query = ""
  @State private var category = ""
  package init(rows: [RecordRow], status: String, live: Bool) {
    self.rows = rows
    self.status = status
    self.live = live
  }
  package var body: some View {
    let present = Set(rows.map { $0.category.lowercased() }).subtracting([""])
    let protocols = Self.order + present.subtracting(Self.order).sorted()
    let filtered =
      query.isEmpty && category.isEmpty
      ? rows : rows.filter { $0.note == nil && $0.matches(query: query, category: category) }
    VStack(alignment: .leading, spacing: 12) {
      HStack(spacing: 10) {
        HStack(spacing: 6) {
          Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
          TextField("Filter path, caller, outcome", text: $query).textFieldStyle(.plain)
        }.padding(.horizontal, 10).frame(height: 28).frame(maxWidth: 300)
          .background(Color.secondary.opacity(0.1), in: .capsule)
        CapsuleTabs(
          selection: $category,
          [("", "All")] + protocols.map { ($0, Self.known[$0] ?? ($0 == "live" ? "Live" : $0)) })
        Spacer(minLength: 0)
        Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(1)
      }
      if filtered.isEmpty {
        ContentUnavailableView(
          rows.isEmpty ? "No gateway records" : "No matching records",
          systemImage: "list.bullet.rectangle",
          description: Text(
            rows.isEmpty
              ? "Records appear when a client uses the gateway."
              : "Change the search text or protocol.")
        ).frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        RecordTable(
          ["Time", "Caller", "Method", "Path", "Status", "Outcome", "Duration", "In / out"],
          widths: [96, 150, 50, 200, 44, 74, 60, 84], rows: filtered, scrolls: true)
      }
    }.padding(WorkspaceStyle.gutter)
      .background(WorkspaceStyle.canvas)
      .toolbar { ToolbarItem(placement: .primaryAction) { LiveBadge(live: live) } }
  }
}
