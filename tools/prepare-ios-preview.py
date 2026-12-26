"""Inject fixtures and a rendered-page handshake in the disposable CI checkout."""
from pathlib import Path
import subprocess
import sys
import time


BUILD_SECONDS = 18 * 60


def build_preview(root):
    """Keep Xcode discovery failures observable and retry that phase once.

    Flutter's build-settings query has a one-minute timeout with one internal
    retry. Both Flutter attempts share one deadline, leaving time for simulator
    boot and rendering. Compilation and signing failures stop immediately.
    """
    logs = root / "ios-preview-diagnostics"
    logs.mkdir(exist_ok=True)
    command = ["flutter", "build", "ios", "--simulator", "--debug", "--no-pub", "--verbose"]
    deadline = time.monotonic() + BUILD_SECONDS
    for attempt in (1, 2):
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("iOS preview build deadline exceeded")
        output = logs / f"flutter-build-{attempt}.log"
        print(f"Building iOS preview, attempt {attempt}; log: {output}", flush=True)
        with output.open("w", encoding="utf-8") as stream:
            try:
                result = subprocess.run(command, cwd=root, stdout=stream,
                                        stderr=subprocess.STDOUT, timeout=remaining)
            except subprocess.TimeoutExpired:
                print("iOS preview build deadline exceeded", flush=True)
                raise
        text = output.read_text(encoding="utf-8", errors="replace")
        print("\n".join(text.splitlines()[-100:]), flush=True)
        if result.returncode == 0:
            return
        if (attempt == 1 and "No Xcode build settings have been found" in text
                and "failure to get Xcode build settings: ProcessException: Process timed out" in text):
            print("Xcode discovery timed out; retrying once with warm caches", flush=True)
            continue
        raise subprocess.CalledProcessError(result.returncode, command)


def prepare_cocoapods():
    if sys.platform != "darwin":
        return
    # CocoaPods probes CDN metadata to guess the source type. A transient
    # probe failure otherwise makes it try to git-clone this HTTP-only CDN.
    # Use our own named CDN source, leaving the runner's other repos intact.
    subprocess.run(["pod", "repo", "add-cdn", "immortalwrt-preview",
                    "https://cdn.cocoapods.org/"], check=True, timeout=120)


def replace_once(source, anchor, replacement, label):
    count = source.count(anchor)
    if count != 1:
        raise ValueError(f"{label}: expected one anchor, found {count}")
    return source.replace(anchor, replacement, 1)


def inject(source, anchor, body, label, trailing=""):
    if source.count(anchor) != 1:
        raise ValueError(f"{label}: expected one anchor, found {source.count(anchor)}")
    start, end = f"// IOS_PREVIEW_BEGIN {label}", f"// IOS_PREVIEW_END {label}"
    block = f"{start}\n{body}\n{end}\n{trailing}"
    if start in source or end in source:
        if source.count(block) != 1 or source.count(start) != 1 or source.count(end) != 1:
            raise ValueError(f"{label}: partial or outdated preview injection")
        return source
    return replace_once(source, anchor, block + anchor, label)


DART_LOADER = """  Future<void>? _previewTask;
  Future<void> _restore() => _previewTask ??= _loadPreview();

  Future<void> _loadPreview() async {
    const channel = MethodChannel('com.medyma.immortalwrt/preview');
    final config = (await channel.invokeMapMethod<String, dynamic>('configuration'))!;
    final tab = config['tab'] as int;
    final appearance = config['appearance'] as String;
    if (tab < 0 || tab > 6) throw StateError('Invalid preview tab');
    if (!mounted) return;
    final request = {'nonce': config['nonce'], 'tab': tab, 'appearance': appearance};
    try {
      await _paintPreview(tab, appearance);
      if (!mounted) return;
      if (Theme.of(context).brightness.name != appearance) {
        throw StateError('Preview appearance changed while painting');
      }
    } catch (_) {
      if (mounted) await channel.invokeMethod<void>('failed', request);
      return;
    }
    await channel.invokeMethod<void>('ready', request);

    // A new request replaces the whole app, including navigation and sheets.
    while (mounted) {
      await Future<void>.delayed(const Duration(milliseconds: 250));
      if (!mounted) return;
      final next = await channel.invokeMapMethod<String, dynamic>('configuration');
      if (mounted && next?['nonce'] != config['nonce']) {
        runApp(ImmortalWrtApp(key: UniqueKey()));
        return;
      }
    }
  }

  Future<void> _paintPreview(int tab, String appearance) async {
    final snapshot = previewSnapshot();
    _liveSnapshot.value = snapshot;
    setState(() {
      _snapshot = snapshot;
      _tab = tab == 4 ? 1 : tab >= 5 ? 0 : tab;
    });
    // Wait for the fixture page to be painted, including its native views.
    await WidgetsBinding.instance.endOfFrame;
    await Future<void>.delayed(const Duration(milliseconds: 500));
    WidgetsBinding.instance.scheduleFrame();
    await WidgetsBinding.instance.endOfFrame;
    // The simulator's UI command can finish before Flutter receives its
    // appearance change. Wait for the rendered theme before opening a sheet.
    final wait = Stopwatch()..start();
    while (mounted && Theme.of(context).brightness.name != appearance) {
      if (wait.elapsed >= const Duration(seconds: 5)) {
        throw StateError('Preview appearance did not settle');
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await WidgetsBinding.instance.endOfFrame;
    }
    if (!mounted) return;
    if (tab == 5) {
      ScrollableState? scroll;
      void visit(Element element) {
        if (scroll != null) return;
        if (element is StatefulElement && element.state is ScrollableState) {
          scroll = element.state as ScrollableState;
          return;
        }
        element.visitChildren(visit);
      }
      (context as Element).visitChildren(visit);
      if (scroll == null || !scroll!.position.hasContentDimensions) {
        throw StateError('Preview scrollable is unavailable');
      }
      scroll!.position.jumpTo(300.0.clamp(0.0, scroll!.position.maxScrollExtent));
      await WidgetsBinding.instance.endOfFrame;
    } else if (tab == 4) {
      final row = _DeviceIndex.of(snapshot).rows.first;
      final identity = DeviceIdentity.fromName(row.name);
      _showDeviceDetails(context, row, identity);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await WidgetsBinding.instance.endOfFrame;
    } else if (tab == 6) {
      _showConnection();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await WidgetsBinding.instance.endOfFrame;
    }
  }
"""

SWIFT_CHANNEL = """    previewChannel = FlutterMethodChannel(name: "com.medyma.immortalwrt/preview",
                                          binaryMessenger: registrar.messenger())
    previewChannel?.setMethodCallHandler { call, result in
      let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
      let request = directory.appendingPathComponent("ios-preview-request.json")
      guard let session = ProcessInfo.processInfo.environment["IOS_PREVIEW_SESSION"],
            let data = try? Data(contentsOf: request),
            let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            config["session"] as? String == session,
            let nonce = config["nonce"] as? String, !nonce.isEmpty,
            let tab = config["tab"] as? Int, (0...6).contains(tab),
            let appearance = config["appearance"] as? String, ["light", "dark"].contains(appearance) else {
        result(FlutterError(code: "preview_request", message: "Invalid preview request", details: nil))
        return
      }
      switch call.method {
      case "configuration":
        result(["tab": tab, "nonce": nonce, "appearance": appearance])
      case "ready", "failed":
        guard var payload = call.arguments as? [String: Any],
              payload["nonce"] as? String == nonce,
              payload["tab"] as? Int == tab,
              payload["appearance"] as? String == appearance else {
          result(FlutterError(code: "preview_mismatch", message: "Unexpected preview page", details: nil))
          return
        }
        do {
          if call.method == "failed" { payload["failed"] = true }
          let data = try JSONSerialization.data(withJSONObject: payload)
          try data.write(to: directory.appendingPathComponent("ios-preview-ready.json"), options: .atomic)
          result(nil)
        } catch {
          result(FlutterError(code: "preview_write", message: error.localizedDescription, details: nil))
        }
      default: result(FlutterMethodNotImplemented)
      }
    }
"""


def prepare(root):
    dart_path = root / "lib/main.dart"
    swift_path = root / "ios/Runner/AppDelegate.swift"
    dart = dart_path.read_text(encoding="utf-8")
    swift = swift_path.read_text(encoding="utf-8")
    fixture = (root / "tools/ios_preview_fixture.dart").read_text(encoding="utf-8")
    dart = inject(dart, "import 'models/router_models.dart';",
                  "import 'ios_preview_fixture.dart';", "fixture-import")
    # Startup, network changes and resume all use the same restore entry.
    # Route them to one fixture task per State, including a detached iOS launch.
    original = "  Future<void> _restore() async {"
    saved = "  Future<void> _restoreSavedSession() async {"
    if saved not in dart:
        dart = replace_once(dart, original, saved, "preview init")
    elif original in dart or "// IOS_PREVIEW_BEGIN loader" not in dart:
        raise ValueError("preview init: partial or ambiguous injection")
    dart = inject(dart, saved, DART_LOADER, "loader",
                  trailing="  // ignore: unused_element\n")
    swift = inject(swift, "  func didInitializeImplicitFlutterEngine",
                   "  private var previewChannel: FlutterMethodChannel?", "channel-property")
    swift = inject(swift, "    registrar.register(SystemTabBarFactory",
                   SWIFT_CHANNEL, "channel-handler")
    # Validate both files and the fixture before making any writes.
    (root / "lib/ios_preview_fixture.dart").write_text(fixture, encoding="utf-8")
    dart_path.write_text(dart, encoding="utf-8")
    swift_path.write_text(swift, encoding="utf-8")


if __name__ == "__main__":
    root = Path(__file__).resolve().parents[1]
    if sys.argv[1:] == ["--build"]:
        build_preview(root)
    else:
        prepare(root)
        prepare_cocoapods()
