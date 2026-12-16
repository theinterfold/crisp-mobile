import BackgroundTasks
import Flutter
import UIKit
import WebKit

/// Keeps the app working while an action (a vote, a mask, a registration) runs and the user switches apps or locks the screen.
///
/// - iOS 26 and later: a `BGContinuedProcessingTask`. The system shows its title and progress to the user, lets the app keep running in the
///   background and may stop it (expiration, or the user ending it from the Live Activity). The Dart side saves each step of the action, so a
///   stopped action resumes from the last one.
/// - Every iOS version: also a plain background task (`beginBackgroundTask`), which covers the moment before the continued task starts and
///   gives the usual grace period where continued processing is not available.
///
/// The Dart side is `app/lib/src/aztec/background_work.dart`.
final class BackgroundWork: NSObject {
  static let shared = BackgroundWork()

  /// The wildcard of `BGTaskSchedulerPermittedIdentifiers` in Info.plist. Each task is submitted as this prefix plus a UUID.
  private static let taskPrefix = "com.theinterfold.crisp.action."
  /// The exact identifier, also in Info.plist, for systems that refuse to register the wildcard (iOS 27.0.1 does: `register` returns
  /// false for `taskPrefix + "*"`). Only one action runs at a time, so one fixed identifier is enough there.
  private static let exactIdentifier = "com.theinterfold.crisp.action.run"

  /// How continued processing tasks are named here, or nil when no launch handler could be registered. Submitting a request without one
  /// is not an error the caller can catch: `BGTaskScheduler` raises an Objective-C exception and the app terminates.
  private enum Naming { case wildcard, exact }
  private var naming: Naming?

  private var channel: FlutterMethodChannel?
  private var title = ""
  private var text = ""
  private var percent: Int64 = 0
  private var active = false
  private var continuedTask: AnyObject?  // BGContinuedProcessingTask, iOS 26+
  private var pendingRequestIdentifier: String?
  private var legacyTask: UIBackgroundTaskIdentifier = .invalid

  // MARK: Setup

  /// Registers the launch handler. Must run before the app finishes launching (`didFinishLaunchingWithOptions`).
  func registerLaunchHandler() {
    guard #available(iOS 26.0, *) else { return }
    let handler: (BGTask) -> Void = { [weak self] task in
      guard let task = task as? BGContinuedProcessingTask else { return }
      DispatchQueue.main.async { self?.continuedTaskStarted(task) }
    }
    if BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskPrefix + "*", using: nil, launchHandler: handler) {
      naming = .wildcard
    } else if BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.exactIdentifier, using: nil, launchHandler: handler) {
      naming = .exact
    }
    let state: String
    switch naming {
    case .wildcard: state = "yes (wildcard)"
    case .exact: state = "yes (exact identifier; the wildcard was refused)"
    case nil: state = "no: continued processing is off, the plain background task still runs"
    }
    NSLog("[bg] continued processing launch handler registered: %@", state)
  }

  func attach(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "com.theinterfold.crisp/background_work", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(false) }
      let arguments = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "begin":
        self.begin(title: arguments["title"] as? String ?? "", text: arguments["text"] as? String ?? "", percent: arguments["progress"] as? Int ?? 0)
        result(true)
      case "progress":
        self.update(title: arguments["title"] as? String ?? self.title, text: arguments["text"] as? String ?? self.text, percent: arguments["progress"] as? Int ?? 0)
        result(true)
      case "end":
        self.end(success: arguments["success"] as? Bool ?? true)
        result(true)
      case "applyEnginePolicy":
        result(WebViewScheduling.apply())
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.channel = channel
  }

  private func log(_ line: String) {
    NSLog("[bg] %@", line)
    channel?.invokeMethod("log", arguments: line)
  }

  // MARK: Actions

  private func begin(title: String, text: String, percent: Int) {
    self.title = title
    self.text = text
    self.percent = Int64(percent)
    if active {
      update(title: title, text: text, percent: percent)
      return
    }
    active = true

    var handle = UIBackgroundTaskIdentifier.invalid
    handle = UIApplication.shared.beginBackgroundTask(withName: "crisp-action") { [weak self] in
      guard let self else { return }
      self.log("the background task expired (\(UIApplication.shared.backgroundTimeRemaining) s left)")
      // With a continued processing task running, only the plain task's grace period is over. Only this
      // handle is released: a later action may already hold a different one.
      if self.legacyTask == handle, self.continuedTask == nil {
        self.expired("background task")
      } else {
        self.endLegacyTask(handle)
      }
    }
    legacyTask = handle
    log("background task \(legacyTask == .invalid ? "refused" : "started"), app state \(UIApplication.shared.applicationState.rawValue)")

    if #available(iOS 26.0, *) {
      guard let naming else {
        log("continued processing is off (no launch handler registered); the plain background task is all there is")
        return
      }
      let identifier = naming == .wildcard ? Self.taskPrefix + UUID().uuidString : Self.exactIdentifier
      let request = BGContinuedProcessingTaskRequest(identifier: identifier, title: title, subtitle: text)
      request.strategy = .queue
      do {
        try BGTaskScheduler.shared.submit(request)
        pendingRequestIdentifier = identifier
        log("continued processing task submitted (\(identifier))")
      } catch {
        log("continued processing task refused: \(error)")
      }
    } else {
      log("continued processing needs iOS 26; the plain background task is all there is")
    }
  }

  @available(iOS 26.0, *)
  private func continuedTaskStarted(_ task: BGContinuedProcessingTask) {
    guard active, task.identifier == pendingRequestIdentifier else {
      // The action ended, or a later one began, before the system started this task: it is not the current request's.
      task.setTaskCompleted(success: true)
      return
    }
    continuedTask = task
    pendingRequestIdentifier = nil
    task.progress.totalUnitCount = 100
    task.progress.completedUnitCount = percent
    task.updateTitle(title, subtitle: text)
    task.expirationHandler = { [weak self] in
      DispatchQueue.main.async {
        guard let self, self.continuedTask === task else { return }
        self.expired("continued processing task")
      }
    }
    log("continued processing task started, app state \(UIApplication.shared.applicationState.rawValue), \(UIApplication.shared.backgroundTimeRemaining) s of background time")
  }

  private func update(title: String, text: String, percent: Int) {
    guard active else { return }
    let titleChanged = title != self.title || text != self.text
    self.title = title
    self.text = text
    self.percent = Int64(percent)
    if #available(iOS 26.0, *), let task = continuedTask as? BGContinuedProcessingTask {
      // Progress that never moves reads as a stalled task, which the system may expire.
      if percent > Int(task.progress.completedUnitCount) { task.progress.completedUnitCount = Int64(percent) }
      if titleChanged { task.updateTitle(title, subtitle: text) }
    }
  }

  private func end(success: Bool) {
    guard active else { return }
    active = false
    if #available(iOS 26.0, *) {
      if let task = continuedTask as? BGContinuedProcessingTask {
        task.progress.completedUnitCount = 100
        task.setTaskCompleted(success: success)
      } else if let identifier = pendingRequestIdentifier {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
      }
    }
    continuedTask = nil
    pendingRequestIdentifier = nil
    endLegacyTask(legacyTask)
    log("ended (\(success ? "done" : "stopped"))")
  }

  private func endLegacyTask(_ handle: UIBackgroundTaskIdentifier) {
    guard handle != .invalid else { return }
    UIApplication.shared.endBackgroundTask(handle)
    if legacyTask == handle { legacyTask = .invalid }
  }

  /// The system takes the background time back. The action's steps are saved as they complete, so the Dart side only has to know.
  private func expired(_ source: String) {
    guard active else { return }
    log("expired: \(source)")
    channel?.invokeMethod("expired", arguments: source)
    active = false
    // Detach this action's handles now; a later `begin` during the grace period below owns its own.
    let expiring = continuedTask
    let legacy = legacyTask
    if let identifier = pendingRequestIdentifier, #available(iOS 26.0, *) {
      BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier)
    }
    continuedTask = nil
    pendingRequestIdentifier = nil
    legacyTask = .invalid
    // A moment for the Dart side to write down where it was, then give the task back.
    DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
      if #available(iOS 26.0, *), let task = expiring as? BGContinuedProcessingTask {
        task.setTaskCompleted(success: false)
      }
      self?.endLegacyTask(legacy)
    }
  }
}

/// WebKit suspends a web view that is idle and detached from a window (`WKPreferences.inactiveSchedulingPolicy`, iOS 17+). The engine's
/// web view is in the window, but the policy that keeps it running whatever its state is set on it as well, so the engine's WebContent
/// process is not the one thing that stops while the app works in the background.
///
/// webview_flutter_wkwebview does not expose the preference, and a `WKWebView` takes its configuration at creation, so this is applied to the
/// web view found in the view hierarchy and read back; the Dart side logs what it returns.
enum WebViewScheduling {
  static func apply() -> String {
    guard #available(iOS 17.0, *) else { return "iOS 17 needed" }
    var found: [WKWebView] = []
    for scene in UIApplication.shared.connectedScenes {
      guard let windowScene = scene as? UIWindowScene else { continue }
      for window in windowScene.windows { collect(window, into: &found) }
    }
    if found.isEmpty { return "no web view in the window yet" }
    var states: [String] = []
    for webView in found {
      let preferences = webView.configuration.preferences
      let before = preferences.inactiveSchedulingPolicy
      preferences.inactiveSchedulingPolicy = .none
      states.append("\(name(before)) -> \(name(preferences.inactiveSchedulingPolicy))")
    }
    return "\(found.count) web view(s): \(states.joined(separator: ", "))"
  }

  private static func collect(_ view: UIView, into found: inout [WKWebView]) {
    if let webView = view as? WKWebView { found.append(webView) }
    for subview in view.subviews { collect(subview, into: &found) }
  }

  @available(iOS 17.0, *)
  private static func name(_ policy: WKPreferences.InactiveSchedulingPolicy) -> String {
    switch policy {
    case .suspend: return "suspend"
    case .throttle: return "throttle"
    case .none: return "none"
    @unknown default: return "unknown"
    }
  }
}
