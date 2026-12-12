import SwiftUI

package struct RecordRow: Identifiable, Sendable {
  package let id: String
  private let cells: @Sendable () -> [String]
  package var values: [String] { cells() }
  package let category: String
  package init(_ id: String, _ values: [String], category: String = "") {
    self.id = id
    self.cells = { values }
    self.category = category
  }

  // Format long histories only for visible rows or a text search.
  package init(_ id: String, category: String, cells: @escaping @Sendable () -> [String]) {
    self.id = id
    self.category = category
    self.cells = cells
  }

  package func matches(query: String, category: String) -> Bool {
    (category.isEmpty || self.category == category)
      && (query.isEmpty || self.category.localizedCaseInsensitiveContains(query)
        || values.contains { $0.localizedCaseInsensitiveContains(query) })
  }
}

package struct RecordTable: View {
  let columns: [String]
  let rows: [RecordRow]
  let widths: [CGFloat]
  let newestLast: Bool
  let action: ((RecordRow) -> Void)?
  package init(
    _ columns: [String], widths: [CGFloat], rows: [RecordRow], newestLast: Bool = false,
    action: ((RecordRow) -> Void)? = nil
  ) {
    self.columns = columns
    self.widths = widths
    self.newestLast = newestLast
    self.rows = rows
    self.action = action
  }

  package var body: some View {
    ScrollView(newestLast ? [.horizontal, .vertical] : .horizontal) {
      LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
        Section {
          ForEach(rows.enumerated(), id: \.element.id) { index, row in
            Group {
              if let action {
                Button {
                  action(row)
                } label: {
                  line(row.values)
                }.buttonStyle(.plain)
              } else {
                line(row.values).textSelection(.enabled)
              }
            }.background(index.isMultiple(of: 2) ? Color.clear : Color.secondary.opacity(0.05))
            Divider()
          }
        } header: {
          line(columns).fontWeight(.semibold).foregroundStyle(.secondary).background(.background)
        }
      }
    }
    .defaultScrollAnchor(newestLast ? .bottomLeading : nil, for: .initialOffset)
    .defaultScrollAnchor(newestLast ? .bottomLeading : nil, for: .sizeChanges)
    .font(.system(size: 12.5))
  }

  private func line(_ cells: [String]) -> some View {
    HStack(spacing: 0) {
      ForEach(columns.indices, id: \.self) { i in
        let value = cells.indices.contains(i) ? cells[i] : "—"
        Text(value).lineLimit(1).truncationMode(.middle).frame(
          width: widths.indices.contains(i) ? widths[i] : 112, alignment: .leading
        ).padding(.horizontal, 8).help(value)
      }
    }.padding(.vertical, 7).contentShape(Rectangle())
  }
}

package struct AccessTable: View {
  let rows: [RecordRow]
  let status: String
  @State private var query = ""
  @State private var category = ""
  package init(rows: [RecordRow], status: String) {
    self.rows = rows
    self.status = status
  }
  package var body: some View {
    let protocols = Set(rows.map(\.category)).sorted()
    let filtered =
      query.isEmpty && category.isEmpty
      ? rows : rows.filter { $0.matches(query: query, category: category) }
    VStack(alignment: .leading, spacing: 14) {
      HStack {
        TextField("Filter records", text: $query).textFieldStyle(.roundedBorder)
        Picker("Protocol", selection: $category) {
          Text("All").tag("")
          ForEach(protocols, id: \.self) { Text($0).tag($0) }
        }.labelsHidden().fixedSize()
      }
      Text(status).font(.callout).foregroundStyle(.secondary)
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
          widths: [188, 220, 60, 220, 44, 110, 68, 118], rows: filtered, newestLast: true)
      }
    }.padding(WorkspaceStyle.gutter)
      .onChange(of: protocols) { _, values in if !values.contains(category) { category = "" } }
  }
}
