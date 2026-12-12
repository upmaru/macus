import SwiftUI

/// One row of a stacked list: a badge, a title over a subtitle, and a value over a status.
package struct StackedRow: Identifiable {
  package let id: String
  package let symbol: String
  package let tint: Color
  package let badge: String
  package let title: String
  package let subtitle: String
  package let subtitleMono: Bool
  package let value: String
  package let status: String
  package let statusTone: Color
  package let hollow: Bool
  package init(
    _ id: String, symbol: String, tint: Color, badge: String, title: String, subtitle: String,
    subtitleMono: Bool = false, value: String, status: String, statusTone: Color,
    hollow: Bool = false
  ) {
    self.id = id
    self.symbol = symbol
    self.tint = tint
    self.badge = badge
    self.title = title
    self.subtitle = subtitle
    self.subtitleMono = subtitleMono
    self.value = value
    self.status = status
    self.statusTone = statusTone
    self.hollow = hollow
  }
}

/// A list of rows in one rounded group, as macOS 26 groups content: a solid surface, since Liquid
/// Glass is for the controls that float above content. Each row opens something.
package struct StackedList: View {
  let rows: [StackedRow]
  let open: (StackedRow) -> Void
  package init(_ rows: [StackedRow], open: @escaping (StackedRow) -> Void) {
    self.rows = rows
    self.open = open
  }
  package var body: some View {
    VStack(spacing: 0) {
      ForEach(rows.indices, id: \.self) { index in
        StackedRowView(row: rows[index]) { open(rows[index]) }
        if index < rows.count - 1 { Divider().padding(.leading, 70) }
      }
    }
    .background(WorkspaceStyle.card, in: .rect(cornerRadius: 14))
    .clipShape(.rect(cornerRadius: 14))
    .overlay {
      RoundedRectangle(cornerRadius: 14).strokeBorder(WorkspaceStyle.border).allowsHitTesting(
        false)
    }
  }
}

private struct StackedRowView: View {
  let row: StackedRow
  let action: () -> Void
  @State private var hovered = false
  var body: some View {
    Button(action: action) {
      HStack(spacing: 14) {
        Image(systemName: row.symbol).font(.system(size: 16, weight: .medium))
          .foregroundStyle(row.tint)
          .frame(width: 40, height: 40)
          .background(row.tint.opacity(0.14), in: .circle)
          .overlay { Circle().strokeBorder(row.tint.opacity(0.25)) }
          .help(row.badge)
          .accessibilityLabel(row.badge)
        VStack(alignment: .leading, spacing: 3) {
          Text(row.title).font(.body.weight(.semibold))
          Text(row.subtitle)
            .font(row.subtitleMono ? .system(size: 11.5, design: .monospaced) : .callout)
            .foregroundStyle(.secondary)
        }.lineLimit(1)
        Spacer(minLength: 16)
        VStack(alignment: .trailing, spacing: 3) {
          Text(row.value).font(.callout)
          HStack(spacing: 6) {
            StatusDot(row.statusTone, hollow: row.hollow)
            Text(row.status).font(.callout).foregroundStyle(.secondary)
          }
        }.lineLimit(1)
        Image(systemName: "chevron.right").font(.caption.weight(.semibold))
          .foregroundStyle(.tertiary)
      }
      .padding(.horizontal, 16).padding(.vertical, 12)
      .background(hovered ? Color.primary.opacity(0.045) : .clear)
      .contentShape(.rect)
    }
    .buttonStyle(.plain)
    .onHover { hovered = $0 }
    .accessibilityElement(children: .combine)
    .accessibilityHint("Opens the instance")
  }
}
