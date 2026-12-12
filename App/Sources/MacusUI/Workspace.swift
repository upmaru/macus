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
    case .overview: "square.grid.2x2"
    case .instances: "server.rack"
    case .agents: "person.2"
    case .network: "network"
    case .policy: "lock.shield"
    case .models: "cpu"
    case .access: "list.bullet.rectangle"
    }
  }
}

package enum WorkspaceStyle {
  package static let gutter: CGFloat = 24
  package static let spacing: CGFloat = 13
  package static let canvas = Color(nsColor: .underPageBackgroundColor)
  package static let border = Color(nsColor: .separatorColor).opacity(0.6)
}

package struct Workspace<Detail: View, Requests: View>: View {
  @Binding var selection: Destination?
  let directory: String
  let connection: String
  let online: Bool
  let count: Int?
  let requests: Requests
  let detail: Detail

  package init(
    selection: Binding<Destination?>, directory: String, connection: String, online: Bool,
    agentCount: Int? = nil,
    @ViewBuilder requests: () -> Requests, @ViewBuilder detail: () -> Detail
  ) {
    _selection = selection
    self.directory = directory
    self.connection = connection
    self.online = online
    count = agentCount
    self.requests = requests()
    self.detail = detail()
  }
  package var body: some View {
    NavigationSplitView {
      List(Destination.allCases, selection: $selection) { item in
        Label(item.rawValue, systemImage: item.symbol)
          .badge(item == .agents ? count ?? 0 : 0).tag(item)
      }.listStyle(.sidebar)
        .navigationTitle("Macus")
        .navigationSplitViewColumnWidth(min: 185, ideal: 216, max: 270)
        .safeAreaInset(edge: .bottom) {
          VStack(alignment: .leading, spacing: 10) {
            requests
            Divider()
            HStack(spacing: 6) {
              Circle().fill(online ? Color.green : .secondary).frame(width: 8, height: 8)
              Text(connection).foregroundStyle(.secondary)
            }
            Text(directory).font(.caption.monospaced()).lineLimit(1).truncationMode(.middle).help(
              directory)
          }.font(.callout).padding(14).frame(maxWidth: .infinity, alignment: .leading)
        }
    } detail: {
      detail.frame(maxWidth: .infinity, maxHeight: .infinity).navigationTitle(
        selection?.rawValue ?? "Macus")
    }.frame(minWidth: 920, minHeight: 580)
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
    VStack(alignment: .leading, spacing: 10) {
      if !title.isEmpty { Text(title).font(.system(size: 16, weight: .semibold)) }
      content
    }.padding(.horizontal, 19).padding(.vertical, 17)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background(.background, in: .rect(cornerRadius: 13))
      .overlay {
        RoundedRectangle(cornerRadius: 13).strokeBorder(WorkspaceStyle.border).allowsHitTesting(
          false)
      }
  }
}

package struct WorkspacePage<Content: View>: View {
  let content: Content
  package init(@ViewBuilder content: () -> Content) { self.content = content() }
  package var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: WorkspaceStyle.spacing) { content }
        .frame(maxWidth: 1050, alignment: .leading).padding(WorkspaceStyle.gutter)
        .frame(maxWidth: .infinity)
    }.background(WorkspaceStyle.canvas)
  }
}

package struct KeyValue: View {
  let key: String
  let value: String
  package init(_ key: String, _ value: String) {
    self.key = key
    self.value = value
  }
  package var body: some View {
    VStack(spacing: 7) {
      Divider()
      HStack(alignment: .firstTextBaseline, spacing: 12) {
        Text(key).foregroundStyle(.secondary)
        Spacer(minLength: 0)
        Text(value).textSelection(.enabled).multilineTextAlignment(.trailing)
      }
    }.font(.body)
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
      Circle().fill(tone).frame(width: 7, height: 7)
      Text(title).font(.callout.weight(.medium))
    }.padding(.horizontal, 10).padding(.vertical, 5).background(tone.opacity(0.12), in: .capsule)
  }
}

package struct OverviewHeader: View {
  let headline: String
  let detail: String
  let tone: Color
  let refresh: () -> Void
  package init(_ headline: String, detail: String, tone: Color, refresh: @escaping () -> Void) {
    self.headline = headline
    self.detail = detail
    self.tone = tone
    self.refresh = refresh
  }
  package var body: some View {
    Surface {
      HStack(spacing: 14) {
        VStack(alignment: .leading, spacing: 5) {
          Text("Runtime overview").font(.title.bold())
          Text(detail).foregroundStyle(.secondary)
        }
        Spacer()
        StateBadge(headline, tone: tone)
        Button("Check again", action: refresh).buttonStyle(.glass)
      }
    }
  }
}

package struct StatusPanel<Content: View>: View {
  let title: String
  let connected: Bool
  let content: Content
  let show: () -> Void
  package init(
    _ title: String, connected: Bool, show: @escaping () -> Void,
    @ViewBuilder content: () -> Content
  ) {
    self.title = title
    self.connected = connected
    self.content = content()
    self.show = show
  }
  package var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      HStack {
        Label("Macus", systemImage: "shippingbox.fill").font(.headline)
        Spacer()
        StateBadge(title, tone: connected ? .green : .secondary)
      }
      content
      Divider()
      HStack {
        Button("Open Macus", action: show).buttonStyle(.glassProminent)
        Spacer()
        Button("Quit Macus") { NSApplication.shared.terminate(nil) }
      }
    }.padding(16).frame(width: 328)
  }
}
