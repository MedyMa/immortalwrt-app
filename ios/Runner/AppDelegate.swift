import BackgroundTasks
import Flutter
import Network
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private let routerRefresh = RouterRefresh()

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    routerRefresh.register()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    guard let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "SystemTabBar") else { return }
    routerRefresh.attach(registrar.messenger())
    registrar.register(SystemActionFactory(messenger: registrar.messenger()),
                       withId: "com.medyma.immortalwrt/action-button")
    registrar.register(SystemSymbolFactory(), withId: "com.medyma.immortalwrt/symbol")
    registrar.register(SystemActivityFactory(), withId: "com.medyma.immortalwrt/activity-indicator")
    registrar.register(SystemTabBarFactory(messenger: registrar.messenger()),
                       withId: "com.medyma.immortalwrt/system-tab-bar")
    registrar.register(SystemSettingsFactory(messenger: registrar.messenger()),
                       withId: "com.medyma.immortalwrt/settings-button")
    registrar.register(SystemGlassFactory(), withId: "com.medyma.immortalwrt/glass-surface")
    registrar.register(TrafficLinesFactory(messenger: registrar.messenger()),
                       withId: "com.medyma.immortalwrt/traffic-lines")
  }
}

private final class RouterRefresh: NSObject {
  private let identifier = (Bundle.main.bundleIdentifier ?? "") + ".router-refresh"
  private let name = "com.medyma.immortalwrt/router-refresh"
  private var interactive: FlutterMethodChannel?
  private var headless: FlutterEngine?
  private var worker: FlutterMethodChannel?
  private var running: BGTask?
  private var deadline: DispatchWorkItem?
  private var monitor: NWPathMonitor?
  private var previousPath: NWPath?

  func register() {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: identifier, using: .main) { [weak self] task in
      guard let self = self else {
        task.setTaskCompleted(success: false)
        return
      }
      self.start(task)
    }
    NotificationCenter.default.addObserver(self, selector: #selector(foreground),
      name: UIApplication.didBecomeActiveNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(background),
      name: UIApplication.didEnterBackgroundNotification, object: nil)
  }

  func attach(_ messenger: FlutterBinaryMessenger) {
    interactive = FlutterMethodChannel(name: name, binaryMessenger: messenger)
    interactive?.setMethodCallHandler { [weak self] call, reply in
      guard let self = self else { reply(FlutterMethodNotImplemented); return }
      switch call.method {
      case "schedule":
        do {
          try self.schedule()
          reply(nil)
        } catch {
          reply(FlutterError(code: "scheduler", message: "Background refresh unavailable", details: nil))
        }
      case "cancel":
        if let task = self.running { self.finish(task, nil) }
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: self.identifier)
        reply(nil)
      default: reply(FlutterMethodNotImplemented)
      }
    }
    if UIApplication.shared.applicationState == .active { foreground() }
  }

  @objc private func foreground() {
    if let task = running { finish(task, nil) }
    guard monitor == nil else { return }
    let observer = NWPathMonitor()
    monitor = observer
    observer.pathUpdateHandler = { [weak self, weak observer] path in
      guard let self = self, let observer = observer, self.monitor === observer else { return }
      defer { self.previousPath = path }
      if let previous = self.previousPath, previous != path, path.status == .satisfied {
        self.interactive?.invokeMethod("network", arguments: nil)
      }
    }
    observer.start(queue: .main)
  }

  @objc private func background() {
    monitor?.cancel()
    monitor = nil
    previousPath = nil
  }

  private func schedule() throws {
    let request = BGAppRefreshTaskRequest(identifier: identifier)
    request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
    try BGTaskScheduler.shared.submit(request)
  }

  private func start(_ task: BGTask) {
    try? schedule()
    guard running == nil, UIApplication.shared.applicationState == .background,
          UIApplication.shared.isProtectedDataAvailable else {
      task.setTaskCompleted(success: true)
      return
    }
    running = task
    task.expirationHandler = { [weak self, weak task] in
      DispatchQueue.main.async {
        if let task = task { self?.finish(task, nil) }
      }
    }
    let timeout = DispatchWorkItem { [weak self, weak task] in
      if let task = task { self?.finish(task, nil) }
    }
    deadline = timeout
    DispatchQueue.main.asyncAfter(deadline: .now() + 22, execute: timeout)
    if let channel = interactive {
      channel.invokeMethod("refresh", arguments: nil) { [weak self, weak task] value in
        if let task = task { self?.finish(task, value as? String) }
      }
      return
    }
    let engine = FlutterEngine(name: "router-refresh", project: nil, allowHeadlessExecution: true)
    headless = engine
    guard engine.run(withEntrypoint: "refreshRouter") else {
      finish(task, nil)
      return
    }
    GeneratedPluginRegistrant.register(with: engine)
    worker = FlutterMethodChannel(name: name, binaryMessenger: engine.binaryMessenger)
    worker?.setMethodCallHandler { [weak self, weak task] call, reply in
      guard call.method == "done" else { reply(FlutterMethodNotImplemented); return }
      let result = call.arguments as? String
      reply(nil)
      DispatchQueue.main.async {
        if let task = task { self?.finish(task, result) }
      }
    }
  }

  private func finish(_ task: BGTask, _ result: String?) {
    guard running === task else { return }
    running = nil
    deadline?.cancel()
    deadline = nil
    task.expirationHandler = nil
    if result == "stop" { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: identifier) }
    if headless == nil && result == nil {
      interactive?.invokeMethod("stop", arguments: nil)
    }
    worker?.setMethodCallHandler(nil)
    worker = nil
    headless?.destroyContext()
    headless = nil
    task.setTaskCompleted(success: result == "ok" || result == "skip" || result == "stop")
  }
}

private final class TrafficLinesFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    TrafficLinesView(frame: frame, id: viewId, messenger: messenger, args: args)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

// Only the normalized curves cross the platform channel. The axis, units,
// router timestamps and legend use the same layout on both platforms.
private final class TrafficLinesView: NSObject, FlutterPlatformView {
  private let plot: TrafficCanvas
  private let channel: FlutterMethodChannel

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, args: Any?) {
    plot = TrafficCanvas(frame: frame)
    channel = FlutterMethodChannel(name: "com.medyma.immortalwrt/traffic-lines/\(id)",
                                   binaryMessenger: messenger)
    super.init()
    plot.isOpaque = false
    plot.backgroundColor = .clear
    plot.contentMode = .redraw
    plot.isUserInteractionEnabled = false
    plot.isAccessibilityElement = false
    _ = plot.update(args)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "setSeries" else {
        result(FlutterMethodNotImplemented)
        return
      }
      guard self?.plot.update(call.arguments) == true else {
        result(FlutterError(code: "traffic_data", message: "Invalid chart data", details: nil))
        return
      }
      result(nil)
    }
  }

  func view() -> UIView { plot }

  deinit { channel.setMethodCallHandler(nil) }
}

private final class TrafficCanvas: UIView {
  private var lines: [(UIColor, [[Double]])] = []
  private var lineWidth: CGFloat = 0.65

  private func color(_ number: NSNumber) -> UIColor {
    let value = number.uint32Value
    return UIColor(red: CGFloat((value >> 16) & 255) / 255,
                   green: CGFloat((value >> 8) & 255) / 255,
                   blue: CGFloat(value & 255) / 255, alpha: CGFloat(value >> 24) / 255)
  }

  private func curves(_ raw: Any?) -> [[Double]]? {
    guard let buffers = raw as? [FlutterStandardTypedData] else { return nil }
    var runs: [[Double]] = []
    for buffer in buffers {
      let data = buffer.data
      let count = Int(buffer.elementCount)
      guard Int(buffer.elementSize) == MemoryLayout<Double>.stride,
            count >= 2, (count - 2) % 6 == 0 else { return nil }
      // The message buffer need not be aligned for direct Double access.
      var points = [Double](repeating: 0, count: count)
      _ = points.withUnsafeMutableBytes { data.copyBytes(to: $0) }
      runs.append(points)
    }
    return runs
  }

  func update(_ args: Any?) -> Bool {
    guard let data = args as? [String: Any],
          let down = curves(data["down"]),
          let up = curves(data["up"]),
          let firstColor = data["firstColor"] as? NSNumber,
          let secondColor = data["secondColor"] as? NSNumber,
          let width = data["width"] as? NSNumber, width.doubleValue > 0 else { return false }
    lines = [(color(firstColor), down), (color(secondColor), up)]
    lineWidth = CGFloat(width.doubleValue)
    setNeedsDisplay()
    return true
  }

  override func draw(_ rect: CGRect) {
    guard !bounds.isEmpty, let context = UIGraphicsGetCurrentContext() else { return }
    context.clear(rect)
    // Inset the stroke so UIKit does not clip the zero baseline in half.
    let area = bounds.insetBy(dx: lineWidth / 2, dy: lineWidth / 2)
    for (tint, runs) in lines {
      let path = UIBezierPath()
      path.lineWidth = lineWidth
      path.lineCapStyle = .round
      path.lineJoinStyle = .round
      tint.set()
      for run in runs {
        func point(_ i: Int) -> CGPoint {
          CGPoint(x: area.minX + CGFloat(run[i]) * area.width,
                  y: area.minY + CGFloat(run[i + 1]) * area.height)
        }
        let first = point(0)
        if run.count == 2 {
          context.fillEllipse(in: CGRect(x: first.x - 1.1, y: first.y - 1.1, width: 2.2, height: 2.2))
          continue
        }
        path.move(to: first)
        for i in stride(from: 2, to: run.count, by: 6) {
          path.addCurve(to: point(i + 4), controlPoint1: point(i), controlPoint2: point(i + 2))
        }
      }
      path.stroke()
    }
  }
}

private final class SystemActivityFactory: NSObject, FlutterPlatformViewFactory {
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    let params = args as? [String: Any]
    let diameter = (params?["diameter"] as? NSNumber)?.doubleValue ?? 20
    return SystemActivityView(frame: frame, diameter: CGFloat(diameter))
  }
}

private final class SystemActivityView: NSObject, FlutterPlatformView {
  private let host: UIView

  init(frame: CGRect, diameter: CGFloat) {
    host = UIView(frame: frame)
    super.init()
    host.isUserInteractionEnabled = false
    let indicator = UIActivityIndicatorView(style: diameter > 20 ? .large : .medium)
    indicator.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(indicator)
    NSLayoutConstraint.activate([
      indicator.centerXAnchor.constraint(equalTo: host.centerXAnchor),
      indicator.centerYAnchor.constraint(equalTo: host.centerYAnchor)
    ])
    let width = indicator.intrinsicContentSize.width
    if width > 0 {
      let scale = diameter / width
      indicator.transform = CGAffineTransform(scaleX: scale, y: scale)
    }
    indicator.startAnimating()
  }

  func view() -> UIView { host }
}

private class SystemSettingsFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    SystemSettingsView(frame: frame, viewId: viewId, messenger: messenger)
  }
}

private final class SettingsHitAreaButton: UIButton {
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool {
    bounds.insetBy(dx: -4, dy: -4).contains(point)
  }
}

private class SystemSettingsView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let button: UIButton
  private let channel: FlutterMethodChannel
  init(frame: CGRect, viewId: Int64, messenger: FlutterBinaryMessenger) {
    container = UIView(frame: frame)
    button = SettingsHitAreaButton(type: .system)
    channel = FlutterMethodChannel(name: "com.medyma.immortalwrt/settings/\(viewId)",
                                   binaryMessenger: messenger)
    super.init()
    button.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(button)
    NSLayoutConstraint.activate([
      button.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      button.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      button.widthAnchor.constraint(equalToConstant: 36),
      button.heightAnchor.constraint(equalToConstant: 36)
    ])
    var configuration: UIButton.Configuration
    if #available(iOS 26.0, *) {
      configuration = .glass()
    } else {
      configuration = .plain()
    }
    configuration.image = UIImage(systemName: "gearshape")
    configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 20)
    configuration.baseForegroundColor = .label
    configuration.cornerStyle = .capsule
    configuration.contentInsets = .zero
    button.configuration = configuration
    button.accessibilityLabel = "连接设置"
    button.addTarget(self, action: #selector(openSettings), for: .touchUpInside)
  }
  func view() -> UIView { container }
  @objc private func openSettings() {
    channel.invokeMethod("openSettings", arguments: nil)
  }
}

private class SystemTabBarFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
    super.init()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    return SystemTabBarView(frame: frame, viewId: viewId, args: args, messenger: messenger)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
}

private class TabBarHost: UIView {
  let controller: UITabBarController

  init(frame: CGRect, controller: UITabBarController) {
    self.controller = controller
    super.init(frame: frame)
    backgroundColor = .clear
    controller.view.backgroundColor = .clear
    addSubview(controller.view)
  }

  required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

  override func layoutSubviews() {
    super.layoutSubviews()
    controller.view.bounds = CGRect(origin: .zero, size: bounds.size)
    controller.view.center = CGPoint(x: bounds.midX, y: bounds.midY)
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    if window == nil {
      controller.willMove(toParent: nil)
      controller.view.removeFromSuperview()
      controller.removeFromParent()
      return
    }
    if controller.view.superview == nil { addSubview(controller.view) }
    guard controller.parent == nil else { return }
    var responder: UIResponder? = superview
    while let current = responder {
      if let parent = current as? UIViewController {
        parent.addChild(controller)
        controller.didMove(toParent: parent)
        break
      }
      responder = current.next
    }
  }
}

private class SystemTabBarView: NSObject, FlutterPlatformView, UITabBarControllerDelegate {
  private let controller: UITabBarController
  private let host: TabBarHost
  private let channel: FlutterMethodChannel
  private var visible = true

  init(frame: CGRect, viewId: Int64, args: Any?, messenger: FlutterBinaryMessenger) {
    controller = UITabBarController()
    host = TabBarHost(frame: frame, controller: controller)
    channel = FlutterMethodChannel(
      name: "com.medyma.immortalwrt/navigation/\(viewId)",
      binaryMessenger: messenger)
    super.init()

    let titles = ["总览", "设备", "Wi-Fi", "流量"]
    let symbols = ["house", "desktopcomputer", "wifi", "chart.bar"]
    let pages = (0..<titles.count).map { index in
      let page = UIViewController()
      page.view.backgroundColor = .clear
      page.tabBarItem = UITabBarItem(title: titles[index],
                                    image: UIImage(systemName: symbols[index]), tag: index)
      return page
    }
    controller.setViewControllers(pages, animated: false)
    controller.delegate = self
    controller.tabBar.isTranslucent = true
    // Flutter supplies the scroll direction. Native minimization observes
    // UIScrollView, so leave it off and animate the actual system view instead.
    if #available(iOS 26.0, *) { controller.tabBarMinimizeBehavior = .never }
    let selected = (args as? [String: Any])?["selectedIndex"] as? Int ?? 0
    if pages.indices.contains(selected) { controller.selectedIndex = selected }
    visible = (args as? [String: Any])?["visible"] as? Bool ?? true
    host.isHidden = !visible
    host.isUserInteractionEnabled = visible
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { result(nil); return }
      if call.method == "setVisible", let show = call.arguments as? Bool {
        self.setVisible(show)
        result(nil)
        return
      }
      guard call.method == "setTab", let index = call.arguments as? Int,
            self.controller.viewControllers?.indices.contains(index) == true else {
        result(FlutterMethodNotImplemented)
        return
      }
      self.controller.selectedIndex = index
      result(nil)
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  func view() -> UIView { host }

  private func setVisible(_ show: Bool) {
    guard visible != show else { return }
    visible = show
    host.isHidden = false
    host.isUserInteractionEnabled = show
    host.accessibilityElementsHidden = !show
    UIView.animate(withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.22,
                   delay: 0, options: [.beginFromCurrentState, .curveEaseInOut]) {
      self.controller.view.transform = show ? .identity :
        CGAffineTransform(translationX: 0, y: self.host.bounds.height + 24)
    } completion: { [weak self] _ in
      guard let self else { return }
      self.host.isHidden = !self.visible
    }
  }

  func tabBarController(_ tabBarController: UITabBarController,
                        didSelect viewController: UIViewController) {
    channel.invokeMethod("selectTab", arguments: tabBarController.selectedIndex)
  }
}

private class SystemGlassFactory: NSObject, FlutterPlatformViewFactory {
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64,
              arguments args: Any?) -> FlutterPlatformView {
    SystemGlassView(frame: frame, args: args)
  }
}

private class SystemGlassView: NSObject, FlutterPlatformView {
  private let glass: UIVisualEffectView
  init(frame: CGRect, args: Any?) {
    let sheet = (args as? [String: Any])?["sheet"] as? Bool ?? false
    let effect: UIVisualEffect
    if #available(iOS 26.0, *), sheet {
      effect = UIGlassEffect(style: .regular)
    } else {
      effect = UIBlurEffect(style: .systemMaterial)
    }
    glass = UIVisualEffectView(effect: effect)
    super.init()
    glass.frame = frame
    if sheet {
      glass.layer.cornerRadius = 28
      glass.layer.cornerCurve = .continuous
      glass.layer.maskedCorners = [.layerMinXMinYCorner, .layerMaxXMinYCorner]
      glass.clipsToBounds = true
    }
    glass.isUserInteractionEnabled = false
    glass.accessibilityElementsHidden = true
  }
  func view() -> UIView { glass }
}

private class SystemActionFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger
  init(messenger: FlutterBinaryMessenger) { self.messenger = messenger; super.init() }
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    SystemActionView(frame: frame, viewId: viewId, args: args, messenger: messenger)
  }
}

private class SystemActionView: NSObject, FlutterPlatformView {
  private let button: UIButton
  private let channel: FlutterMethodChannel
  init(frame: CGRect, viewId: Int64, args: Any?, messenger: FlutterBinaryMessenger) {
    button = UIButton(frame: frame)
    channel = FlutterMethodChannel(name: "com.medyma.immortalwrt/action/\(viewId)", binaryMessenger: messenger)
    super.init()
    let data = args as? [String: Any] ?? [:]
    let prominent = data["prominent"] as? Bool ?? true
    var config: UIButton.Configuration
    if #available(iOS 26.0, *) { config = prominent ? .prominentGlass() : .glass() }
    else { config = prominent ? .filled() : .plain() }
    config.title = data["title"] as? String
    if let symbol = data["symbol"] as? String { config.image = UIImage(systemName: symbol) }
    config.imagePadding = 8
    config.cornerStyle = .capsule
    config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 18, weight: .medium)
    config.baseForegroundColor = prominent ? .white : .systemRed
    config.baseBackgroundColor = prominent ? .systemBlue : nil
    button.configuration = config
    button.titleLabel?.adjustsFontForContentSizeCategory = true
    button.accessibilityLabel = config.title
    button.addTarget(self, action: #selector(activate), for: .touchUpInside)
  }
  func view() -> UIView { button }
  @objc private func activate() { channel.invokeMethod("activate", arguments: nil) }
}

private class SystemSymbolFactory: NSObject, FlutterPlatformViewFactory {
  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol { FlutterStandardMessageCodec.sharedInstance() }
  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    SystemSymbolView(frame: frame, args: args)
  }
}

private class SystemSymbolView: NSObject, FlutterPlatformView {
  private let imageView: UIImageView
  init(frame: CGRect, args: Any?) {
    imageView = UIImageView(frame: frame)
    super.init()
    let data = args as? [String: Any] ?? [:]
    let size = data["size"] as? Double ?? 18
    imageView.image = UIImage(systemName: data["name"] as? String ?? "chevron.right",
                              withConfiguration: UIImage.SymbolConfiguration(pointSize: size, weight: .medium))
    imageView.contentMode = .scaleAspectFit
    if let argb = data["color"] as? NSNumber {
      let n = argb.uint32Value
      imageView.tintColor = UIColor(red: CGFloat((n >> 16) & 255) / 255,
                                    green: CGFloat((n >> 8) & 255) / 255,
                                    blue: CGFloat(n & 255) / 255, alpha: CGFloat(n >> 24) / 255)
    } else { imageView.tintColor = .label }
    imageView.isAccessibilityElement = false
  }
  func view() -> UIView { imageView }
}
