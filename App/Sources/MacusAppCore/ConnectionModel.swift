import Foundation
import Macus
import Observation

/// The app's connection to the selected state's server (add-native-app, tasks 4.3 and 5.1).
///
/// It watches the state directory with `EndpointWatcher` and discovers again on every change, so
/// it connects when a server publishes its endpoint and never polls for one. While the endpoint
/// is published it holds one `ChannelClient` with the local CLI credential, and joins the
/// `runtime` topic only while a view that shows it is visible. A published server that refuses
/// is retried by the client with its capped backoff; a republished endpoint reconnects at once.
@MainActor
@Observable
public final class ConnectionModel {
  /// Makes the client for a published endpoint.
  public typealias Connect = @MainActor (GatewayEndpoint) -> ChannelClient

  public static let runtimeTopic = "runtime"

  public let state: StateModel
  /// The socket's state.
  public private(set) var link: ChannelClient.State = .idle
  /// The socket's last failure since it was last connected.
  public private(set) var failure: ChannelFailure?
  /// What the `runtime` topic last delivered.
  public private(set) var runtime = RuntimeFeed()

  public private(set) var access = AccessHistory()
  @ObservationIgnored private var accessVisible = false
  @ObservationIgnored private var accessFeed: Task<Void, Never>?
  @ObservationIgnored private var historyRead: Task<Void, Never>?
  @ObservationIgnored private var logReader: AccessFileReader?
  @ObservationIgnored private var readPending = false
  @ObservationIgnored private var logWatcher: LogWatcher?
  @ObservationIgnored private let connect: Connect
  @ObservationIgnored private let now: @Sendable () -> Date
  @ObservationIgnored private var watcher: EndpointWatcher?
  @ObservationIgnored private var watchedDirectory: URL?
  @ObservationIgnored private var client: ChannelClient?
  @ObservationIgnored private var endpoint: GatewayEndpoint?
  @ObservationIgnored private var states: Task<Void, Never>?
  @ObservationIgnored private var feed: Task<Void, Never>?
  // Client calls run one after another, in the order they were asked for.
  @ObservationIgnored private var queue: Task<Void, Never>?
  public enum RuntimeViewer: Sendable { case window, menu }
  @ObservationIgnored private var viewers = Set<RuntimeViewer>()
  private var runtimeVisible: Bool { !viewers.isEmpty }
  @ObservationIgnored private var kick = false
  @ObservationIgnored private var kickPending = false
  @ObservationIgnored private var started = false

  public init(
    state: StateModel,
    connect: @escaping Connect = { ChannelClient(connector: GatewaySocketConnector(endpoint: $0)) },
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.state = state
    self.connect = connect
    self.now = now
  }

  /// What the Overview shows.
  public var overview: Overview {
    Overview(
      condition: state.condition, connected: link == .connected, failure: failure, feed: runtime)
  }

  /// Starts watching the selected state directory and connects if its endpoint is published.
  public func start() {
    guard !started else { return }
    started = true
    state.onChange = { [weak self] in self?.reconcile() }
    reconcile()
  }

  /// Stops watching and disconnects.
  public func stop() {
    started = false
    state.onChange = nil
    watcher?.stop()
    watcher = nil
    watchedDirectory = nil
    drop()
    resetHistory(nil)
  }

  /// Discovers again, and connects now if the server is published and not connected, without
  /// waiting for the client's backoff.
  public func refresh() {
    kick = true
    defer { kick = false }
    state.refresh()
  }

  /// Whether a view showing the runtime is visible: the `runtime` topic is joined only then.
  public func showRuntime(_ visible: Bool, in viewer: RuntimeViewer = .window) {
    let wasVisible = runtimeVisible
    if visible { viewers.insert(viewer) } else { viewers.remove(viewer) }
    guard wasVisible != runtimeVisible else { return }
    guard let client else { return }
    if visible { join(client) } else { leave(client) }
  }

  // MARK: Following the selection and its endpoint

  private func reconcile() {
    guard started else { return }
    let directory = try? state.selection.get().directory
    if directory != watchedDirectory {
      follow(directory)
      runtime = RuntimeFeed()
      if accessVisible { resetHistory(directory) }
      drop()
    }
    guard case .published(let published) = state.condition else {
      drop()
      return
    }
    if client == nil || endpoint != published {
      replace(with: published)
    } else if kick, !kickPending, Self.waiting(link), let client {
      // One publication is several file events; only the first restarts the client.
      kickPending = true
      enqueue {
        await client.stop()
        await client.start()
      }
    }
  }

  /// Whether the client is waiting out a backoff or has stopped on a failure, so a new
  /// publication should make it connect now. A client that is connecting or connected is left
  /// alone.
  private static func waiting(_ link: ChannelClient.State) -> Bool {
    switch link {
    case .retrying, .stopped(_?): true
    case .idle, .connecting, .connected, .stopped(nil): false
    }
  }

  private func follow(_ directory: URL?) {
    guard directory != watchedDirectory else { return }
    watcher?.stop()
    watcher = nil
    watchedDirectory = directory
    guard let directory else { return }
    watcher = EndpointWatcher(stateDirectory: directory) { [weak self] in
      Task { @MainActor in
        self?.refresh()
        // Trust files are published by replacing entries in the server directory.
        if let reader = self?.logReader {
          let names = await reader.trustNames()
          if self?.logReader === reader { self?.access.updateNames(names) }
        }
      }
    }
  }

  private func replace(with published: GatewayEndpoint) {
    drop()
    let next = connect(published)
    client = next
    endpoint = published
    link = .idle
    failure = nil
    kickPending = false
    states = Task { [weak self] in
      for await state in next.states {
        guard let self, self.client === next else { return }
        self.linkChanged(state)
      }
    }
    enqueue { await next.start() }
    if runtimeVisible { join(next) }
    if accessVisible { joinAccess(next) }
  }

  private func drop() {
    accessFeed?.cancel()
    accessFeed = nil
    access.interrupt()
    if accessVisible { followLog() }
    states?.cancel()
    states = nil
    feed?.cancel()
    feed = nil
    if let old = client { enqueue { await old.stop() } }
    client = nil
    endpoint = nil
    link = .idle
    failure = nil
    runtime.interrupt()
  }

  private func linkChanged(_ state: ChannelClient.State) {
    link = state
    if state == .connecting || state == .connected { kickPending = false }
    switch state {
    case .connected: failure = nil
    case .retrying(_, let reason): failure = reason
    case .stopped(let reason?): failure = reason
    case .idle, .connecting, .stopped(nil): break
    }
    if state != .connected {
      runtime.interrupt()
      access.interrupt()
      if accessVisible { followLog() }
    }
  }

  // MARK: Owner access history

  public func showAccess(_ visible: Bool) {
    guard accessVisible != visible else { return }
    accessVisible = visible
    if visible {
      resetHistory(try? state.selection.get().directory)
      if let client { joinAccess(client) }
    } else {
      accessFeed?.cancel()
      accessFeed = nil
      if let client { enqueue { await client.leave("access") } }
      resetHistory(nil)
    }
  }

  private func resetHistory(_ directory: URL?) {
    historyRead?.cancel()
    historyRead = nil
    readPending = false
    logWatcher = nil
    logReader = directory.map(AccessFileReader.init)
    access = AccessHistory()
    followLog()
  }

  private func followLog() {
    guard logWatcher == nil, let reader = logReader else { return }
    logWatcher = LogWatcher(directory: reader.directory) { [weak self] in
      self?.readHistory()
    }
    readHistory()
  }

  // Coalesce notifications, never cancel a read that has already advanced the cursor.
  private func readHistory() {
    guard let reader = logReader, access.following else { return }
    if historyRead != nil {
      readPending = true
      return
    }
    historyRead = Task { [weak self] in
      let batch = await reader.read()
      guard let self, !Task.isCancelled, self.logReader === reader else { return }
      self.historyRead = nil
      self.access.merge(batch)
      if !self.access.following { self.logWatcher = nil }
      if self.readPending {
        self.readPending = false
        self.readHistory()
      }
    }
  }

  private func joinAccess(_ client: ChannelClient) {
    enqueue { [weak self] in
      let events = await client.join("access")
      guard let self, self.client === client, self.accessVisible else { return }
      self.accessFeed?.cancel()
      self.accessFeed = Task { [weak self] in
        await self?.historyRead?.value
        for await event in events {
          guard !Task.isCancelled, let self, self.client === client, self.accessVisible else {
            return
          }
          self.access.apply(event)
          if self.access.following {
            self.followLog()
          } else {
            self.logWatcher = nil
          }
        }
      }
    }
  }

  // MARK: The runtime topic

  private func join(_ client: ChannelClient) {
    enqueue { [weak self] in
      let events = await client.join(Self.runtimeTopic)
      guard let self, self.client === client, self.runtimeVisible else { return }
      self.feed?.cancel()
      self.feed = Task { [weak self] in
        for await event in events {
          guard let self, self.client === client else { return }
          self.runtime.apply(event, at: self.now())
        }
      }
    }
  }

  private func leave(_ client: ChannelClient) {
    feed?.cancel()
    feed = nil
    runtime.interrupt()
    enqueue { await client.leave(Self.runtimeTopic) }
  }

  private func enqueue(_ work: @escaping @MainActor () async -> Void) {
    let previous = queue
    queue = Task {
      await previous?.value
      await work()
    }
  }
}
