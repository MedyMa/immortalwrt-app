"""Preview regressions runnable on every host without Flutter or a simulator."""
import importlib.util
import json
from pathlib import Path
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zlib

TOOLS = Path(__file__).resolve().parent


def load(name):
    spec = importlib.util.spec_from_file_location(name, TOOLS / f"{name}.py")
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


prepare = load("prepare-ios-preview")
render = load("render-ios-preview")


def simctl_action(args):
    return args[2] if args[:2] == ["xcrun", "simctl"] else None


def png(path, pixel, method=0):
    width = height = 128
    rows, previous = [], bytearray(width * 3)
    for y in range(height):
        row = bytearray(value for x in range(width) for value in pixel(x, y))
        encoded = bytearray(len(row))
        for i, value in enumerate(row):
            left = row[i - 3] if i >= 3 else 0
            up = previous[i]
            upper = previous[i - 3] if i >= 3 else 0
            predictors = (0, left, up, (left + up) // 2)
            if method == 4:
                p = left + up - upper
                distances = (abs(p - left), abs(p - up), abs(p - upper))
                predictor = (left, up, upper)[distances.index(min(distances))]
            else:
                predictor = predictors[method]
            encoded[i] = (value - predictor) & 255
        rows.append(bytes([method]) + encoded)
        previous = row
    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    path.write_bytes(b"\x89PNG\r\n\x1a\n" +
                     chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)) +
                     chunk(b"IDAT", zlib.compress(b"".join(rows))) + chunk(b"IEND", b""))


class PreparationTests(unittest.TestCase):
    def test_macos_registers_the_official_source_as_cdn(self):
        with patch.object(prepare.sys, "platform", "darwin"), patch.object(prepare.subprocess, "run") as call:
            prepare.prepare_cocoapods()
        call.assert_called_once_with(["pod", "repo", "add-cdn", "immortalwrt-preview",
                                      "https://cdn.cocoapods.org/"], check=True, timeout=120)

    def test_non_macos_preparation_does_not_run_cocoapods(self):
        with patch.object(prepare.sys, "platform", "linux"), patch.object(prepare.subprocess, "run") as call:
            prepare.prepare_cocoapods()
        call.assert_not_called()

    def test_cdn_setup_failure_is_propagated(self):
        with patch.object(prepare.sys, "platform", "darwin"), patch.object(
                prepare.subprocess, "run", side_effect=subprocess.CalledProcessError(1, ["pod"])):
            with self.assertRaises(subprocess.CalledProcessError):
                prepare.prepare_cocoapods()

    def test_workflow_builds_before_boot_and_only_publishes_successful_pages(self):
        source = (TOOLS.parent / ".github/workflows/ios-preview.yml").read_text(encoding="utf-8")
        steps = source.split("      - ")
        def step(command):
            matches = [i for i, body in enumerate(steps) if command + "\n" in body]
            self.assertEqual(len(matches), 1, command)
            return matches[0]
        order = [step(command) for command in (
            "run: flutter pub get", "run: python3 tools/prepare-ios-preview.py",
            "run: flutter analyze --no-pub --fatal-infos",
            "run: python3 tools/prepare-ios-preview.py --build", "name: ios-preview-build-logs",
            "run: flutter test --no-pub tools/ios_preview_gallery_test.dart",
            "tee ios-preview-diagnostics/setup.log", "tee ios-preview-diagnostics/render.log", "name: ios-native-pages",
        )]
        self.assertEqual(order, sorted(order))
        self.assertNotIn("if: always()", steps[order[-1]])
        self.assertIn("if-no-files-found: error", steps[order[-1]])

    def test_discovery_timeout_retries_with_only_remaining_budget(self):
        def build(args, **kwargs):
            if call.call_count == 1:
                kwargs["stdout"].write(
                    "Unexpected failure to get Xcode build settings: ProcessException: Process timed out:\n"
                    "No Xcode build settings have been found. Please check possible errors above.\n")
                return subprocess.CompletedProcess(args, 1)
            return subprocess.CompletedProcess(args, 0)
        with tempfile.TemporaryDirectory() as directory, patch.object(
                prepare.subprocess, "run", side_effect=build) as call, patch.object(
                prepare.time, "monotonic", side_effect=[100, 100, 900]):
            prepare.build_preview(Path(directory))
            self.assertEqual([c.kwargs["timeout"] for c in call.call_args_list],
                             [prepare.BUILD_SECONDS, prepare.BUILD_SECONDS - 800])
            self.assertEqual(len(list(Path(directory).glob("ios-preview-diagnostics/*.log"))), 2)

    def test_configuration_and_compile_errors_are_not_retried(self):
        for error in ("No Xcode build settings have been found", "Swift compilation failed"):
            def failed(args, **kwargs):
                kwargs["stdout"].write(error)
                return subprocess.CompletedProcess(args, 1)
            with self.subTest(error=error), tempfile.TemporaryDirectory() as directory, patch.object(
                    prepare.subprocess, "run", side_effect=failed) as call:
                with self.assertRaises(subprocess.CalledProcessError):
                    prepare.build_preview(Path(directory))
                call.assert_called_once()

    def test_build_timeout_leaves_diagnostics_and_stops(self):
        with tempfile.TemporaryDirectory() as directory, patch.object(
                prepare.subprocess, "run", side_effect=subprocess.TimeoutExpired("flutter", 1)) as call:
            with self.assertRaises(subprocess.TimeoutExpired):
                prepare.build_preview(Path(directory))
            call.assert_called_once()
            self.assertTrue((Path(directory) / "ios-preview-diagnostics/flutter-build-1.log").is_file())

    def fixture(self, directory):
        root = Path(directory)
        for relative in ("lib/main.dart", "ios/Runner/AppDelegate.swift", "tools/ios_preview_fixture.dart"):
            target = root / relative
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text((TOOLS.parent / relative).read_text(encoding="utf-8"), encoding="utf-8")
        return root

    def test_current_sources_prepare_twice_identically(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.fixture(directory)
            source = (root / "lib/main.dart").read_text(encoding="utf-8")
            prepare.prepare(root)
            paths = list(root.rglob("*.*"))
            first = {p: p.read_bytes() for p in paths}
            prepare.prepare(root)
            self.assertEqual(first, {p: p.read_bytes() for p in paths})
            dart = (root / "lib/main.dart").read_text(encoding="utf-8")
            self.assertEqual(dart.count("Future<void> _loadPreview()"), 1)
            self.assertEqual(dart.count("_restore();"), source.count("_restore();"))
            self.assertIn("if (_foreground) _restore();", dart)
            self.assertEqual(dart.count("Future<void> _restore()"), 1)
            self.assertIn("_restore() => _previewTask ??= _loadPreview();", dart)
            self.assertEqual(dart.count("_restoreSavedSession"), 1)
            self.assertIn("await WidgetsBinding.instance.endOfFrame", dart)
            self.assertIn("'nonce': config['nonce']", dart)
            self.assertIn("Theme.of(context).brightness.name != appearance", dart)
            self.assertIn("invokeMethod<void>('failed'", dart)
            self.assertIn("if (tab == 4)", dart)
            self.assertIn("_liveSnapshot.value = snapshot;", dart)
            # Compare the injected call with the current tile's actual tap handler.
            # The regular Flutter tests compile the app before preview injection.
            devices = (TOOLS.parent / "lib/screens/devices.dart").read_text(encoding="utf-8")
            call = "_showDeviceDetails(context, row, identity)"
            self.assertIn(f"onTap: () => {call},", devices)
            self.assertIn(f"{call};", dart)
            self.assertIn("if (tab == 5)", dart)
            self.assertIn("scroll!.position.jumpTo", dart)
            self.assertIn("if (tab == 6)", dart)
            self.assertIn("_showConnection();", dart)
            self.assertIn("runApp(ImmortalWrtApp(key: UniqueKey()))", dart)
            swift = (root / "ios/Runner/AppDelegate.swift").read_text()
            self.assertIn('config["session"] as? String == session', swift)
            self.assertIn('payload["nonce"] as? String == nonce', swift)
            self.assertIn('result(["tab": tab, "nonce": nonce, "appearance": appearance])', swift)
            self.assertIn('case "ready", "failed":', swift)

    def test_ambiguous_restore_or_partial_rename_rejected_before_writes(self):
        for extra in ("", "SavedSession"):
            with self.subTest(extra=extra), tempfile.TemporaryDirectory() as directory:
                root = self.fixture(directory)
                path = root / "lib/main.dart"
                source = path.read_text(encoding="utf-8")
                source += "\n  Future<void> _restore" + extra + "() async {}\n"
                path.write_text(source, encoding="utf-8")
                with self.assertRaisesRegex(ValueError, "preview init"):
                    prepare.prepare(root)
                self.assertEqual(path.read_text(encoding="utf-8"), source)
                self.assertFalse((root / "lib/ios_preview_fixture.dart").exists())

    def test_missing_swift_anchor_fails_before_any_writes(self):
        with tempfile.TemporaryDirectory() as directory:
            root = self.fixture(directory)
            swift = root / "ios/Runner/AppDelegate.swift"
            swift.write_text("unexpected structure", encoding="utf-8")
            first = (root / "lib/main.dart").read_bytes()
            with self.assertRaisesRegex(ValueError, "channel-property"):
                prepare.prepare(root)
            self.assertEqual(first, (root / "lib/main.dart").read_bytes())
            self.assertFalse((root / "lib/ios_preview_fixture.dart").exists())

    def test_duplicate_anchor_rejected(self):
        with self.assertRaises(ValueError):
            prepare.replace_once("anchor anchor", "anchor", "new", "sample")

    def test_anchor_drift_after_injection_rejected(self):
        source = prepare.inject("anchor", "anchor", "body", "test")
        with self.assertRaisesRegex(ValueError, "anchor"):
            prepare.inject(source.replace("anchor", "renamed"), "anchor", "body", "test")

    def test_partial_or_modified_injection_rejected(self):
        source = prepare.inject("anchor", "anchor", "body", "test")
        for broken in (source.replace("body", "edited"), source.replace("// IOS_PREVIEW_END test", "")):
            with self.assertRaises(ValueError):
                prepare.inject(broken, "anchor", "body", "test")


class ReadinessTests(unittest.TestCase):
    def test_ready_requires_matching_nonce_tab_and_appearance(self):
        expected = dict(nonce="fresh", tab=2, appearance="dark")
        marker = unittest.mock.Mock()
        marker.read_text.side_effect = [FileNotFoundError(), "{", json.dumps(dict(expected, nonce="stale")),
                                       json.dumps(dict(expected, tab=1)), json.dumps(dict(expected, appearance="light")),
                                       json.dumps(expected)]
        with patch.object(render.time, "monotonic", return_value=0), patch.object(render.time, "sleep"):
            render.wait_ready(marker, expected, 1)
        self.assertEqual(marker.read_text.call_count, 6)

    def test_only_current_render_failure_interrupts_wait(self):
        expected = dict(nonce="fresh", tab=1, appearance="dark")
        marker = unittest.mock.Mock()
        marker.read_text.side_effect = [
            json.dumps(dict(expected, failed=True, nonce="old")),
            json.dumps(dict(expected, failed=True, appearance="light")),
            json.dumps(dict(expected, tab=True)),
            json.dumps(dict(expected, failed=True)),
        ]
        with patch.object(render.time, "monotonic", return_value=0), patch.object(render.time, "sleep"):
            with self.assertRaises(render.PreviewFrameError):
                render.wait_ready(marker, expected, 1)
        self.assertEqual(marker.read_text.call_count, 4)

    def test_missing_readiness_times_out(self):
        marker = unittest.mock.Mock()
        marker.read_text.side_effect = FileNotFoundError()
        with patch.object(render.time, "monotonic", side_effect=[0, 0, 2]), patch.object(render.time, "sleep"):
            with self.assertRaisesRegex(TimeoutError, "acknowledge"):
                render.wait_ready(marker, {}, 1)

    def test_command_timeout_capped_to_remaining_deadline(self):
        with patch.object(render.time, "monotonic", return_value=95), patch.object(render.subprocess, "run") as call:
            render.run(["launch"], timeout=120, deadline=100)
        self.assertEqual(call.call_args.kwargs["timeout"], 5)

    def test_expired_budget_prevents_command(self):
        with patch.object(render.time, "monotonic", return_value=100), patch.object(render.subprocess, "run") as call:
            with self.assertRaises(TimeoutError):
                render.run(["launch"], deadline=100)
            call.assert_not_called()


class ScreenshotTests(unittest.TestCase):
    def test_black_blank_and_status_bar_only_rejected(self):
        for pixel in (lambda x, y: (0, 0, 0), lambda x, y: (255, 255, 255),
                      lambda x, y: (255, 255, 255) if y < 10 else (0, 0, 0)):
            with self.subTest(pixel=pixel), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "image.png"
                png(path, pixel)
                with self.assertRaisesRegex(ValueError, "black or blank"):
                    render.validate_screenshot(path)

    def test_real_content_accepted_for_each_png_filter(self):
        for method in range(5):
            with self.subTest(filter=method), tempfile.TemporaryDirectory() as directory:
                path = Path(directory) / "image.png"
                png(path, lambda x, y: (20, 20, 20) if x < 64 else (180, 180, 180), method)
                render.validate_screenshot(path)

    def test_truncated_png_and_bad_filter_after_sample_are_rejected(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "image.png"
            png(path, lambda x, y: (20, 20, 20) if x < 64 else (180, 180, 180))
            data = path.read_bytes()
            path.write_bytes(data[:-12])
            with self.assertRaises(ValueError):
                render.validate_screenshot(path)
            offset = 8
            rebuilt = bytearray(data[:8])
            while offset < len(data):
                length = struct.unpack_from(">I", data, offset)[0]
                kind = data[offset+4:offset+8]
                payload = data[offset+8:offset+8+length]
                if kind == b"IDAT":
                    pixels = bytearray(zlib.decompress(payload))
                    pixels[-385] = 5
                    payload = zlib.compress(pixels)
                rebuilt.extend(struct.pack(">I", len(payload)) + kind + payload +
                               struct.pack(">I", zlib.crc32(kind + payload)))
                offset += 12 + length
            path.write_bytes(rebuilt)
            with self.assertRaisesRegex(ValueError, "filter"):
                render.validate_screenshot(path)

    def test_validation_respects_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "image.png"
            png(path, lambda x, y: (20, 20, 20) if x < 64 else (180, 180, 180))
            with patch.object(render.time, "monotonic", side_effect=[0, 0, 0, 0, 0, 2]):
                with self.assertRaisesRegex(TimeoutError, "validation"):
                    render.validate_screenshot(path, deadline=1)

    def test_invalid_png_fails(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "image.png"
            path.write_bytes(b"bad image")
            with self.assertRaises(ValueError):
                render.validate_screenshot(path)


class RenderTests(unittest.TestCase):
    def setUp(self):
        # Simulate the app acknowledging only the on-disk request. The host
        # still has to publish a new page before every screenshot.
        original = render.request_page
        self.requests = []

        def acknowledge(marker, session, tab, appearance):
            expected = original(marker, session, tab, appearance)
            self.assertFalse(marker.exists())
            payload = json.loads(marker.with_name("ios-preview-request.json").read_text())
            self.requests.append(dict(payload))
            self.assertEqual(payload.pop("session"), session)
            marker.write_text(json.dumps(payload), encoding="utf-8")
            return expected

        pages = patch.object(render, "request_page", side_effect=acknowledge)
        pages.start()
        self.addCleanup(pages.stop)

    def simulated(self, directory, failure=None):
        calls = []
        device_state = {}
        container = Path(directory) / "container"
        (container / "Documents").mkdir(parents=True)
        developer = Path(directory) / "Xcode.app/Contents/Developer"
        (developer / "Applications/Simulator.app").mkdir(parents=True)
        def fake(args, **kwargs):
            calls.append(args)
            if args[0] == "xcode-select":
                return subprocess.CompletedProcess(args, 0, str(developer).encode() + b"\n")
            if args[0] == "open":
                return subprocess.CompletedProcess(args, 0)
            action = simctl_action(args)
            if action == "list":
                items = [{"name": "iPhone 17", "udid": "template",
                          "deviceTypeIdentifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]
                if "created_name" in device_state:
                    items.append({"name": device_state["created_name"], "udid": "isolated-device",
                                  "state": "Booted" if device_state.get("booted") else "Shutdown"})
                data = {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0": items}}
                return subprocess.CompletedProcess(args, 0, json.dumps(data).encode())
            if action == "create":
                device_state["created_name"] = args[3]
                return subprocess.CompletedProcess(args, 0, b"isolated-device\n")
            if action == "boot" and failure == "startup":
                raise subprocess.TimeoutExpired(args, 60)
            if action == "boot":
                device_state["booted"] = True
            if action == "get_app_container":
                return subprocess.CompletedProcess(args, 0, str(container).encode())
            if action == "launch":
                if failure == "launch":
                    raise subprocess.TimeoutExpired(args, 20)
                env = kwargs["env"]
                request = container / "Documents/ios-preview-request.json"
                self.assertEqual(json.loads(request.read_text())["session"],
                                 env["SIMCTL_CHILD_IOS_PREVIEW_SESSION"])
            if action == "io":
                png(Path(args[-1]), lambda x, y: (0, 0, 0) if failure == "black" else
                    ((20, 20, 20) if x < 64 else (180, 180, 180)))
            return subprocess.CompletedProcess(args, 0)
        return fake, calls

    def test_pages_and_device_sheet_acknowledged_captured_and_cleaned(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake):
                render.render(out)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "launch"]), 2)
            self.assertEqual([(r["tab"], r["appearance"]) for r in self.requests],
                             [(t, a) for a in ("light", "dark") for t in range(7)])
            light_sessions = {r["session"] for r in self.requests if r["appearance"] == "light"}
            dark_sessions = {r["session"] for r in self.requests if r["appearance"] == "dark"}
            self.assertEqual(len(light_sessions), 1)
            self.assertEqual(len(dark_sessions), 1)
            self.assertTrue(light_sessions.isdisjoint(dark_sessions))
            terminate = next(i for i, c in enumerate(calls) if simctl_action(c) == "terminate")
            dark = next(i for i, c in enumerate(calls) if simctl_action(c) == "ui" and c[-1] == "dark")
            launches = [i for i, c in enumerate(calls) if simctl_action(c) == "launch"]
            last_light = next(i for i, c in enumerate(calls) if simctl_action(c) == "io" and "light-6-" in c[-1])
            self.assertLess(last_light, terminate)
            self.assertLess(terminate, dark)
            self.assertLess(dark, launches[1])
            self.assertEqual(len({r["nonce"] for r in self.requests}), 14)
            self.assertTrue((out / "ios-light-5.png").exists())
            self.assertTrue((out / "ios-dark-5.png").exists())
            self.assertTrue((out / "ios-light-6.png").exists())
            self.assertTrue((out / "ios-dark-6.png").exists())
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])
            created = next(c for c in calls if len(c) > 2 and c[2] == "create")
            self.assertEqual(created[-2:], ["com.apple.CoreSimulator.SimDeviceType.iPhone-17",
                                          "com.apple.CoreSimulator.SimRuntime.iOS-27-0"])
            self.assertFalse(any(len(c) > 2 and c[2] == "clone" for c in calls))
            opened = next(c for c in calls if c[0] == "open")
            self.assertEqual(opened, ["open", "-a",
                                     str(Path(directory) / "Xcode.app/Contents/Developer/Applications/Simulator.app"),
                                     "--args", "-CurrentDeviceUDID", "isolated-device"])

    def test_prepared_display_is_reused_and_warmup_is_not_an_app_artifact(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            session = Path(directory) / render.SESSION_NAME
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake):
                render.prepare_device(session)
                self.assertTrue(session.exists())
                self.assertFalse((Path(directory) / ".ios-preview-warmup.png").exists())
                render.render(out)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "create"]), 1)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "boot"]), 1)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "io"]), 15)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)
            self.assertFalse(session.exists())
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_cold_boot_status_reconnects_to_the_same_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            session = Path(directory) / render.SESSION_NAME
            checks = []

            def slow_boot(args, **kwargs):
                if simctl_action(args) == "bootstatus":
                    checks.append((args, kwargs["deadline"]))
                    if len(checks) == 1:
                        raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=slow_boot):
                render.prepare_device(session)
            self.assertTrue(session.exists())
            self.assertEqual(len(checks), 2)
            self.assertEqual(checks[0], checks[1])
            self.assertEqual(sum(simctl_action(c) == "boot" for c in calls), 1)
            self.assertEqual(sum(simctl_action(c) == "io" for c in calls), 1)

    def test_boot_status_stall_fails_closed_before_warmup(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            session = Path(directory) / render.SESSION_NAME

            def stuck(args, **kwargs):
                if simctl_action(args) == "bootstatus":
                    calls.append(args)
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=stuck):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.prepare_device(session)
            self.assertFalse(session.exists())
            self.assertEqual(sum(simctl_action(c) == "bootstatus" for c in calls), 2)
            self.assertFalse(any(simctl_action(c) in ("io", "install", "launch") for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_display_warmup_timeout_cleans_device_without_a_prepared_session(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            session = Path(directory) / render.SESSION_NAME
            def no_display(args, **kwargs):
                if simctl_action(args) == "io":
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)
            with patch.object(render, "run", side_effect=no_display):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.prepare_device(session)
            self.assertFalse(session.exists())
            self.assertFalse(any(simctl_action(c) in ("install", "launch") for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_foreign_session_never_launches_or_deletes_its_device(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            session = Path(directory) / render.SESSION_NAME
            with patch.object(render, "run", side_effect=fake):
                render.prepare_device(session)
                identity = json.loads(session.read_text())
                identity["run_id"] = "another-preview-run"
                session.write_text(json.dumps(identity))
                before = len(calls)
                with self.assertRaisesRegex(RuntimeError, "belong"):
                    render.render(Path(directory) / "out")
            self.assertFalse(any(simctl_action(c) in ("launch", "shutdown", "delete") for c in calls[before:]))

    def test_cli_only_xcode_captures_native_headless_pages(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            (Path(directory) / "Xcode.app/Contents/Developer/Applications/Simulator.app").rmdir()
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake):
                render.render(out)
            self.assertFalse(any(c[0] == "open" for c in calls))
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_desktop_failure_keeps_native_capture_and_validation(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            def no_desktop(args, **kwargs):
                if args[0] == "open":
                    raise subprocess.CalledProcessError(1, args)
                return fake(args, **kwargs)
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=no_desktop):
                render.render(out)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_launch_timeout_never_captures_and_cleans_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory, "launch")
            with patch.object(render, "run", side_effect=fake), patch.object(render, "wait_ready") as ready:
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(Path(directory) / "out")
            ready.assert_not_called()
            self.assertEqual(sum(simctl_action(c) == 'launch' for c in calls), 2)
            self.assertFalse(any(simctl_action(c) == "io" for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_slow_screenshot_has_budget_but_keeps_page_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            screenshots = []
            def slow_capture(args, **kwargs):
                if simctl_action(args) == "io":
                    screenshots.append(kwargs)
                    if kwargs['timeout'] < 30:
                        raise subprocess.TimeoutExpired(args, kwargs['timeout'])
                return fake(args, **kwargs)
            with patch.object(render, "run", side_effect=slow_capture):
                render.render(Path(directory) / "out")
            self.assertEqual(len(screenshots), 14)
            self.assertTrue(all('deadline' in s for s in screenshots))
            self.assertEqual([s['timeout'] for s in screenshots], ([60] + [45] * 6) * 2)
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_slow_page_acknowledgement_does_not_starve_capture(self):
        # Reproduce Run #60: page 3 acknowledged at +115s, after which
        # the old shared 120s deadline allowed only 5s for screenshot.
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            now = [1000.0]
            original_wait = render.wait_ready
            effective_timeouts = []
            delayed = []

            def slow_ready(marker, expected, deadline):
                if expected["tab"] == 3 and expected["appearance"] == "light" and not delayed:
                    delayed.append(True)
                    now[0] += 115
                return original_wait(marker, expected, deadline)

            def capture(args, **kwargs):
                if simctl_action(args) == "io" and "light-3-" in args[-1]:
                    budget = min(kwargs["timeout"], kwargs["deadline"] - now[0])
                    effective_timeouts.append(budget)
                    if budget < 12:
                        now[0] += budget
                        raise subprocess.TimeoutExpired(args, budget)
                    now[0] += 12
                return fake(args, **kwargs)

            with patch.object(render.time, "monotonic", side_effect=lambda: now[0]), patch.object(
                    render, "wait_ready", side_effect=slow_ready), patch.object(render, "run", side_effect=capture):
                out = Path(directory) / "out"
                render.render(out)
            self.assertEqual(effective_timeouts, [45])
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_install_and_each_appearance_have_independent_bounded_budgets(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            now = [1000.0]
            budgets = []

            def slow_host(args, **kwargs):
                action = simctl_action(args)
                if action == "install":
                    now[0] += 110
                if action == "ui":
                    budgets.append(kwargs["deadline"] - now[0])
                if action == "io":
                    # Each capture succeeds within the individual timeout,
                    # but both galleries plus installation take over 540s.
                    now[0] += 35
                return fake(args, **kwargs)

            with patch.object(render.time, "monotonic", side_effect=lambda: now[0]), patch.object(
                    render, "run", side_effect=slow_host):
                out = Path(directory) / "out"
                render.render(out)
            self.assertEqual(budgets, [render.RENDER_SECONDS] * 2)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_appearance_deadline_still_caps_capture_after_slow_readiness(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            now = [1000.0]
            original_wait = render.wait_ready
            seen = []

            def slow_ready(marker, expected, deadline):
                if expected["tab"] == 3 and expected["appearance"] == "light":
                    now[0] += 115
                return original_wait(marker, expected, deadline)

            def capture(args, **kwargs):
                if simctl_action(args) == "io" and "light-3-" in args[-1]:
                    budget = min(kwargs["timeout"], kwargs["deadline"] - now[0])
                    seen.append(budget)
                    now[0] += budget
                    raise subprocess.TimeoutExpired(args, budget)
                return fake(args, **kwargs)

            original_replace = Path.replace
            def publish(path, target):
                result = original_replace(path, target)
                if Path(target).name == "ios-light-2.png":
                    now[0] = 1000.0 + render.RENDER_SECONDS - 120
                return result

            with patch.object(Path, "replace", new=publish), patch.object(
                    render.time, "monotonic", side_effect=lambda: now[0]), patch.object(
                    render, "wait_ready", side_effect=slow_ready), patch.object(render, "run", side_effect=capture):
                out = Path(directory) / "out"
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(out)
            self.assertEqual(seen, [5])
            self.assertFalse((out / "ios-light-3.png").exists())
            self.assertEqual(self.requests[-1]["tab"], 3)
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_capture_timeout_retries_with_new_ack_and_output_in_same_budget(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            captures = []

            def slow_capture(args, **kwargs):
                if simctl_action(args) == "io" and "light-3-" in args[-1]:
                    captures.append((args[-1], kwargs))
                    if len(captures) == 1:
                        # Even an apparently valid file from a timed-out call
                        # must not be used for the successful retry.
                        fake(args, **kwargs)
                        raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=slow_capture):
                render.render(out)
            self.assertEqual(len(captures), 2)
            self.assertNotEqual(captures[0][0], captures[1][0])
            self.assertEqual(captures[0][1]["deadline"], captures[1][1]["deadline"])
            self.assertEqual([c[1]["timeout"] for c in captures], [45, 60])
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)
            self.assertEqual(list(out.glob("pending-*.png")), [])
            self.assertEqual(sum(simctl_action(c) == "launch" for c in calls), 2)
            requests = [r for r in self.requests if r["tab"] == 3 and r["appearance"] == "light"]
            self.assertEqual(len(requests), 2)
            self.assertEqual(requests[0]["session"], requests[1]["session"])
            self.assertNotEqual(requests[0]["nonce"], requests[1]["nonce"])

    def test_recover_dark_capture_without_reusing_old_files_or_repeating_light(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            out.mkdir()
            (out / "ios-dark-6.png").write_bytes(b"stale")
            def stalled(args, **kwargs):
                if (simctl_action(args) == "io" and "dark-3-" in args[-1]
                        and sum(simctl_action(c) == "create" for c in calls) == 1):
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)
            with patch.object(render, "run", side_effect=stalled):
                render.render(out, recover=True)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)
            self.assertNotEqual((out / "ios-dark-6.png").read_bytes(), b"stale")
            self.assertEqual(sum(simctl_action(c) == "delete" for c in calls), 2)
            self.assertEqual(sum(simctl_action(c) == "terminate" for c in calls), 1)
            self.assertEqual(sum(r["appearance"] == "light" for r in self.requests), 7)
            self.assertEqual([r["tab"] for r in self.requests[-4:]], [3, 4, 5, 6])
            self.assertNotEqual(self.requests[-5]["session"], self.requests[-4]["session"])

    def test_recovery_stops_after_second_blank_image(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory, failure="black")
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake):
                with self.assertRaisesRegex(render.PreviewCaptureError, "black or blank"):
                    render.render(out, recover=True)
            self.assertEqual(sum(simctl_action(c) == "create" for c in calls), 2)
            self.assertEqual(sum(simctl_action(c) == "delete" for c in calls), 2)
            self.assertEqual(list(out.glob("*.png")), [])

    def test_persistent_capture_timeout_does_not_publish_or_advance(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            deadlines = []

            def stalled(args, **kwargs):
                if simctl_action(args) == "io" and "light-3-" in args[-1]:
                    deadlines.append(kwargs["deadline"])
                    fake(args, **kwargs)
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=stalled):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(out)
            self.assertEqual(len(deadlines), 2)
            self.assertEqual(deadlines[0], deadlines[1])
            self.assertEqual(sorted(p.name for p in out.glob("ios-*.png")),
                             ["ios-light-0.png", "ios-light-1.png", "ios-light-2.png"])
            self.assertEqual(list(out.glob("pending-*.png")), [])
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])
            self.assertEqual(self.requests[-1]["tab"], 3)

    def test_capture_retry_requires_fresh_page_acknowledgement(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"

            def stalled(args, **kwargs):
                if simctl_action(args) == "io":
                    calls.append(args)
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=stalled), patch.object(
                    render, "wait_ready", side_effect=[None, TimeoutError()]):
                with self.assertRaises(TimeoutError):
                    render.render(out)
            self.assertEqual(sum(simctl_action(c) == "io" for c in calls), 1)
            self.assertEqual(list(out.glob("*.png")), [])
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_startup_timeout_stops_before_install_and_cleans_simulator(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory, "startup")
            with patch.object(render, "run", side_effect=fake):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(Path(directory) / "out")
            self.assertFalse(any(simctl_action(c) in ("install", "launch", "io") for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_install_timeout_rechecks_readiness_and_retries_once(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            installs = []
            def slow_install(args, **kwargs):
                if simctl_action(args) == "install":
                    installs.append(kwargs)
                    if len(installs) == 1:
                        calls.append(args)
                        raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=slow_install):
                render.render(out)
            self.assertEqual(len(installs), 2)
            self.assertEqual(installs[0]["timeout"], 120)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "bootstatus"]), 2)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_cold_container_lookup_has_startup_budget(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            timeouts = []
            def cold_container(args, **kwargs):
                if simctl_action(args) == "get_app_container":
                    timeouts.append(kwargs.get("timeout", 60))
                    if timeouts[-1] < 90:
                        raise subprocess.TimeoutExpired(args, timeouts[-1])
                return fake(args, **kwargs)
            with patch.object(render, "run", side_effect=cold_container):
                render.render(Path(directory) / "out")
            self.assertEqual(timeouts, [120])

    def test_launch_retry_changes_session_and_page_nonce_within_same_deadline(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            launches = []

            def slow_launch(args, **kwargs):
                if simctl_action(args) == "launch":
                    launches.append(kwargs)
                    if len(launches) == 1:
                        raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=slow_launch):
                render.render(Path(directory) / "out")
            self.assertEqual(len(launches), 3)
            self.assertEqual(sum(simctl_action(c) == "io" for c in calls), 14)
            self.assertEqual(launches[0]["deadline"], launches[1]["deadline"])
            self.assertEqual(launches[0]["timeout"], 60)
            first, retry = self.requests[:2]
            for key in ("session", "nonce"):
                self.assertNotEqual(first[key], retry[key])
            for key in ("tab", "appearance"):
                self.assertEqual(first[key], retry[key])

    def test_repeated_frame_error_never_publishes_a_wrong_appearance(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "wait_ready", side_effect=render.PreviewFrameError("theme")):
                with self.assertRaises(render.PreviewFrameError):
                    render.render(out)
            self.assertEqual(sum(simctl_action(c) == "launch" for c in calls), 2)
            self.assertNotEqual(self.requests[0]["nonce"], self.requests[1]["nonce"])
            self.assertEqual(list(out.glob("*.png")), [])

    def test_unacknowledged_next_page_does_not_repeat_last_screenshot(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "wait_ready", side_effect=[None, TimeoutError(), TimeoutError()]):
                with self.assertRaises(TimeoutError):
                    render.render(Path(directory) / "out")
            self.assertEqual(sum(simctl_action(c) == "io" for c in calls), 1)
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_persistent_install_timeout_stops_before_capture(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            installs = []
            def failing_install(args, **kwargs):
                if simctl_action(args) == "install":
                    installs.append(kwargs); calls.append(args)
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)
            with patch.object(render, "run", side_effect=failing_install):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(Path(directory) / "out")
            self.assertEqual(len(installs), 2)
            self.assertEqual(installs[0]["deadline"], installs[1]["deadline"])
            self.assertFalse(any(simctl_action(c) in ("launch", "io") for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_validation_timeout_does_not_publish_or_advance(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "validate_screenshot", side_effect=TimeoutError("validation deadline")):
                with self.assertRaises(TimeoutError):
                    render.render(out)
            self.assertEqual(list(out.glob("*.png")), [])
            self.assertEqual(len(self.requests), 1)
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_black_capture_not_published(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory, "black")
            out = Path(directory) / "out"
            with patch.object(render, "run", side_effect=fake):
                with self.assertRaisesRegex(ValueError, "black or blank"):
                    render.render(out)
            self.assertEqual(list(out.glob("*.png")), [])
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_stalled_warm_page_relaunches_with_fresh_session_and_nonce(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            original_wait = render.wait_ready
            failures = []

            def stalled(marker, expected, deadline):
                if expected["appearance"] == "light" and expected["tab"] == 3 and not failures:
                    failures.append(expected)
                    raise TimeoutError("unresponsive gallery")
                return original_wait(marker, expected, deadline)

            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "wait_ready", side_effect=stalled):
                render.render(out)
            requests = [r for r in self.requests if r["appearance"] == "light" and r["tab"] == 3]
            self.assertEqual(len(requests), 2)
            self.assertNotEqual(requests[0]["session"], requests[1]["session"])
            self.assertNotEqual(requests[0]["nonce"], requests[1]["nonce"])
            self.assertEqual(self.requests[5]["session"], requests[1]["session"])
            self.assertEqual(len([c for c in calls if simctl_action(c) == "launch"]), 3)
            self.assertEqual(len([c for c in calls if simctl_action(c) == "io"]), 14)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_appearance_change_never_reaches_live_light_process(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            running = False

            def native_lifecycle(args, **kwargs):
                nonlocal running
                action = simctl_action(args)
                if action == "launch":
                    running = True
                elif action == "terminate":
                    running = False
                elif action == "ui" and args[-1] == "dark":
                    if running:
                        raise subprocess.TimeoutExpired(args, kwargs.get("timeout", 60))
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=native_lifecycle):
                render.render(out)
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_failed_light_termination_does_not_switch_appearance(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"

            def stalled_terminate(args, **kwargs):
                if simctl_action(args) == "terminate":
                    calls.append(args)
                    raise subprocess.TimeoutExpired(args, kwargs["timeout"])
                return fake(args, **kwargs)

            with patch.object(render, "run", side_effect=stalled_terminate):
                with self.assertRaises(subprocess.TimeoutExpired):
                    render.render(out)
            self.assertFalse(any(simctl_action(c) == "ui" and c[-1] == "dark" for c in calls))
            self.assertEqual(len(list(out.glob("ios-light-*.png"))), 7)
            self.assertEqual(list(out.glob("ios-dark-*.png")), [])
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_cold_gallery_ack_timeout_relaunches_once_before_capture(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"
            original = render.wait_ready

            def stall_first(marker, expected, deadline):
                if len(self.requests) == 1:
                    raise TimeoutError("cold launch did not paint")
                return original(marker, expected, deadline)

            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "wait_ready", side_effect=stall_first):
                render.render(out)
            first, retry = self.requests[:2]
            self.assertEqual([first["tab"], retry["tab"]], [0, 0])
            self.assertNotEqual(first["nonce"], retry["nonce"])
            self.assertNotEqual(first["session"], retry["session"])
            self.assertEqual(len([c for c in calls if simctl_action(c) == "io"]), 14)

    def test_failed_dark_launch_does_not_publish_light_as_dark(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            out = Path(directory) / "out"

            def dark_never_ready(marker, expected, deadline):
                if expected["appearance"] == "dark":
                    raise TimeoutError("dark gallery not ready")

            with patch.object(render, "run", side_effect=fake), patch.object(
                    render, "wait_ready", side_effect=dark_never_ready):
                with self.assertRaises(TimeoutError):
                    render.render(out)
            self.assertEqual(len(list(out.glob("ios-light-*.png"))), 7)
            self.assertEqual(list(out.glob("ios-dark-*.png")), [])
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_readiness_timeout_never_captures(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            with patch.object(render, "run", side_effect=fake), patch.object(render, "wait_ready", side_effect=TimeoutError()):
                with self.assertRaises(TimeoutError):
                    render.render(Path(directory) / "out")
            self.assertFalse(any(simctl_action(c) == "io" for c in calls))
            self.assertEqual([c[2] for c in calls[-2:]], ["shutdown", "delete"])

    def test_no_compatible_simulator_reports_failure(self):
        result = subprocess.CompletedProcess([], 0, b'{"devices": {}}')
        with tempfile.TemporaryDirectory() as directory, patch.object(render, "run", return_value=result):
            with self.assertRaisesRegex(RuntimeError, "No available"):
                render.render(Path(directory) / "out")

    def test_device_type_falls_back_to_matching_runtime_template_name(self):
        with tempfile.TemporaryDirectory() as directory:
            fake, calls = self.simulated(directory)
            def without_type(args, **kwargs):
                if args[:4] == ["xcrun", "simctl", "list", "devicetypes"]:
                    calls.append(args)
                    data = {"devicetypes": [{"name": "iPhone 17",
                            "identifier": "com.apple.CoreSimulator.SimDeviceType.iPhone-17"}]}
                    return subprocess.CompletedProcess(args, 0, json.dumps(data).encode())
                result = fake(args, **kwargs)
                if args[:4] == ["xcrun", "simctl", "list", "devices"]:
                    data = json.loads(result.stdout)
                    for devices in data["devices"].values():
                        for item in devices:
                            item.pop("deviceTypeIdentifier", None)
                    result.stdout = json.dumps(data).encode()
                return result
            with patch.object(render, "run", side_effect=without_type):
                out = Path(directory) / "out"
                render.render(out)
            created = next(c for c in calls if simctl_action(c) == "create")
            self.assertEqual(created[-2], "com.apple.CoreSimulator.SimDeviceType.iPhone-17")
            self.assertEqual(len(list(out.glob("ios-*.png"))), 14)

    def test_missing_device_type_stops_before_creating_simulator(self):
        devices = {"devices": {"com.apple.CoreSimulator.SimRuntime.iOS-27-0":
                              [{"name": "iPhone 17", "udid": "template"}]}}
        results = [subprocess.CompletedProcess([], 0, json.dumps(devices).encode()),
                   subprocess.CompletedProcess([], 0, b'{"devicetypes": []}')]
        with tempfile.TemporaryDirectory() as directory, patch.object(render, "run", side_effect=results) as call:
            with self.assertRaisesRegex(RuntimeError, "device type"):
                render.render(Path(directory) / "out")
            self.assertEqual(call.call_count, 2)


if __name__ == "__main__":
    unittest.main(verbosity=2)
