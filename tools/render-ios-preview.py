"""Prepare an isolated display and capture only acknowledged preview pages."""
import argparse
import json
from itertools import accumulate
import os
from pathlib import Path
import struct
import subprocess
import time
import uuid
import zlib

BUNDLE = "com.medyma.immortalwrtApp"
SETUP_SECONDS = 540
# Seven pages share one bounded window per appearance.
RENDER_SECONDS = 540
READY_SECONDS = 120
CAPTURE_SECONDS = 120
RECOVERY_SECONDS = 90
SESSION_NAME = ".ios-preview-device.json"


def run(args, timeout=60, deadline=None, **kwargs):
    if deadline is not None:
        timeout = min(timeout, deadline - time.monotonic())
    if timeout <= 0:
        raise TimeoutError("iOS preview render deadline exceeded")
    print(f"Running (limit {timeout:.1f}s):", " ".join(map(str, args)), flush=True)
    started = time.monotonic()
    try:
        return subprocess.run(args, check=True, timeout=timeout, **kwargs)
    finally:
        print(f"Command elapsed: {time.monotonic() - started:.1f}s", flush=True)


class PreviewCaptureError(ValueError):
    """The simulator returned an invalid image for an acknowledged page."""


class PreviewFrameError(RuntimeError):
    """The active preview could not paint the requested page and theme."""


def wait_ready(marker, expected, deadline):
    while time.monotonic() < deadline:
        try:
            value = json.loads(marker.read_text(encoding="utf-8"))
            # JSON true and 1 compare equal in Python. Only accept a numeric
            # tab and a matching request, including on the failure path.
            if isinstance(value, dict) and type(value.get("tab")) is int:
                if value == expected:
                    return
                if value.get("failed") is True and value == dict(expected, failed=True):
                    raise PreviewFrameError(f"Preview could not paint the requested frame: {expected}")
        except (FileNotFoundError, json.JSONDecodeError):
            pass
        time.sleep(min(0.25, max(0, deadline - time.monotonic())))
    raise TimeoutError(f"Preview page did not acknowledge readiness: {expected}")


def validate_screenshot(path, deadline=None):
    """Decode RGB/RGBA PNGs and reject black/blank content within the capture budget."""
    def check_deadline():
        if deadline is not None and time.monotonic() >= deadline:
            raise TimeoutError(f"Screenshot validation timed out: {path}")

    check_deadline()
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise ValueError("Screenshot is not a PNG")
    offset, compressed, header, ended = 8, bytearray(), None, False
    while offset < len(data):
        check_deadline()
        if offset + 12 > len(data):
            raise ValueError("Truncated PNG")
        length = struct.unpack_from(">I", data, offset)[0]
        kind = data[offset + 4:offset + 8]
        payload = data[offset + 8:offset + 8 + length]
        if len(payload) != length or offset + 12 + length > len(data):
            raise ValueError("Truncated PNG")
        crc = struct.unpack_from(">I", data, offset + 8 + length)[0]
        if zlib.crc32(kind + payload) & 0xffffffff != crc:
            raise ValueError("Invalid PNG checksum")
        if kind == b"IHDR":
            if header is not None or length != 13:
                raise ValueError("Invalid PNG header")
            header = struct.unpack(">IIBBBBB", payload)
        elif kind == b"IDAT":
            compressed.extend(payload)
        offset += 12 + length
        if kind == b"IEND":
            if length or offset != len(data):
                raise ValueError("Invalid PNG end")
            ended = True
            break
    if header is None or not ended:
        raise ValueError("Missing PNG header or end")
    width, height, depth, color, compression, filtering, interlace = header
    if depth != 8 or color not in (2, 6) or compression or filtering or interlace:
        raise ValueError(f"Unsupported simulator PNG format: {header}")
    if width < 100 or height < 100:
        raise ValueError("Screenshot dimensions are too small")
    if width * height > 32_000_000:
        raise ValueError("Screenshot dimensions exceed preview limit")
    channels = 3 if color == 2 else 4
    stride = width * channels
    expected_size = (stride + 1) * height
    decoder = zlib.decompressobj()
    raw = decoder.decompress(compressed, expected_size + 1)
    if len(raw) != expected_size or not decoder.eof or decoder.unused_data or decoder.unconsumed_tail:
        raise ValueError("Invalid PNG pixel data")
    check_deadline()
    # All filter bytes are checked, even outside the center-content sample or
    # after enough bright pixels have proved that the screenshot is nonblank.
    if any(method > 4 for method in raw[::stride + 1]):
        raise ValueError("Invalid PNG filter")
    first_y, end_y = height // 8, height * 7 // 8
    xs = range(width // 10, width * 9 // 10, 4)
    count = len(xs) * (end_y - first_y)
    minimum, maximum, bright = 255, 0, 0
    previous = bytearray(stride)
    for y in range(end_y):
        check_deadline()
        start = y * (stride + 1)
        method = raw[start]
        row = bytearray(raw[start + 1:start + 1 + stride])
        if method == 1:
            # Each color channel has an independent running sum.
            for channel in range(channels):
                row[channel::channels] = bytes(value & 255 for value in accumulate(row[channel::channels]))
        elif method == 2:
            row = bytearray((value + up) & 255 for value, up in zip(row, previous))
        elif method == 3:
            for i in range(stride):
                left = row[i - channels] if i >= channels else 0
                row[i] = (row[i] + (left + previous[i]) // 2) & 255
        elif method == 4:
            # Paeth predictor, preserving the PNG-specified tie order.
            for i in range(stride):
                left = row[i - channels] if i >= channels else 0
                up = previous[i]
                corner = previous[i - channels] if i >= channels else 0
                pa, pb, pc = abs(up - corner), abs(left - corner), abs(left + up - 2 * corner)
                predictor = left if pa <= pb and pa <= pc else up if pb <= pc else corner
                row[i] = (row[i] + predictor) & 255
        # Method 0 is already decoded; do not walk every byte for it.
        if y >= first_y:
            for x in xs:
                i = x * channels
                value = max(row[i], row[i + 1], row[i + 2])
                minimum = min(minimum, value)
                maximum = max(maximum, value)
                bright += value > 35
            # The final denominator is fixed; both criteria are monotonic.
            if count and bright / count >= 0.005 and maximum - minimum >= 12:
                check_deadline()
                return
        previous = row
    raise ValueError(f"Screenshot has black or blank page content: {path}")


def install_preview(device, deadline):
    """Allow cold simulator installation to settle, with one bounded retry.

    bootstatus alone does not prove the installation service will answer. A
    timed-out install may finish server-side; installing the same preview again
    is safe. Persistent simulator hangs still fail before any capture.
    """
    install_deadline = min(deadline, time.monotonic() + 300)
    for attempt in range(2):
        try:
            run(["xcrun", "simctl", "install", device,
                 "build/ios/iphonesimulator/Runner.app"],
                timeout=120, deadline=install_deadline)
            return
        except subprocess.TimeoutExpired:
            if attempt == 1 or time.monotonic() >= install_deadline:
                raise
            print("Simulator installation timed out; rechecking boot readiness before one retry",
                  flush=True)
            run(["xcrun", "simctl", "bootstatus", device, "-b"],
                timeout=60, deadline=install_deadline)


def acquire_device(session, deadline):
    listing = json.loads(run(["xcrun", "simctl", "list", "devices", "available", "--json"],
                             capture_output=True, deadline=deadline).stdout)["devices"]
    if session.exists():
        if session.stat().st_size > 4096:
            raise RuntimeError("Invalid prepared simulator session")
        identity = json.loads(session.read_text(encoding="utf-8"))
        if not isinstance(identity, dict) or identity.get("schema") != 1 or \
                identity.get("run_id") != os.environ.get("GITHUB_RUN_ID") or \
                identity.get("attempt") != os.environ.get("GITHUB_RUN_ATTEMPT") or \
                not isinstance(identity.get("runtime"), str) or \
                not isinstance(identity.get("device"), str) or \
                not isinstance(identity.get("name"), str) or \
                not identity["name"].startswith("ImmortalWrt preview "):
            raise RuntimeError("Prepared simulator does not belong to this preview run")
        # Match an actual named device; never accept simctl aliases such as all.
        runtime = identity.get("runtime", "")
        found = next((item for item in listing.get(runtime, [])
                      if item["udid"] == identity.get("device") and
                      item["name"] == identity.get("name")), None)
        if "iOS-27" not in runtime or not found or found.get("state") != "Booted":
            raise RuntimeError("Prepared preview simulator is not available and booted")
        return identity["device"], identity, False
    candidates = [(runtime, item) for runtime, devices in listing.items()
                  if "iOS-27" in runtime for item in devices if "iPhone" in item["name"]]
    if not candidates:
        raise RuntimeError("No available iOS 27 iPhone simulator")
    runtime, template = candidates[0]
    device_type = template.get("deviceTypeIdentifier")
    if not device_type:
        types = json.loads(run(["xcrun", "simctl", "list", "devicetypes", "--json"],
                               capture_output=True, deadline=deadline).stdout)["devicetypes"]
        device_type = next((item["identifier"] for item in types
                            if item["name"] == template["name"]), None)
    if not device_type:
        raise RuntimeError("Cannot resolve the iOS 27 iPhone simulator device type")
    name = "ImmortalWrt preview " + uuid.uuid4().hex
    device = run(["xcrun", "simctl", "create", name, device_type, runtime],
                 capture_output=True, deadline=deadline).stdout.decode().strip()
    identity = dict(schema=1, device=device, name=name, runtime=runtime,
                    run_id=os.environ.get("GITHUB_RUN_ID"), attempt=os.environ.get("GITHUB_RUN_ATTEMPT"))
    return device, identity, True


def boot_device(device, deadline):
    developer = Path(run(["xcode-select", "--print-path"], capture_output=True,
                         deadline=deadline).stdout.decode().strip())
    run(["xcrun", "simctl", "boot", device], timeout=60, deadline=deadline)
    simulator = developer / "Applications/Simulator.app"
    if simulator.is_dir():
        try:
            run(["open", "-a", str(simulator), "--args", "-CurrentDeviceUDID", device],
                timeout=30, deadline=deadline)
        except (subprocess.SubprocessError, OSError) as error:
            print(f"Simulator desktop unavailable; using simctl headless display: {error}", flush=True)
    else:
        print("Simulator.app is not installed; using simctl headless display", flush=True)
    # On a cold Xcode 27 host the boot can outlive the simctl client.
    # Reconnect to the same boot, never create a second device or assume readiness.
    for attempt in range(2):
        try:
            run(["xcrun", "simctl", "bootstatus", device, "-b"], timeout=180, deadline=deadline)
            return
        except subprocess.TimeoutExpired:
            if attempt or time.monotonic() >= deadline:
                raise
            print("Cold simulator still starting, rechecking boot status once", flush=True)


def cleanup_device(device):
    for action in ("shutdown", "delete"):
        try:
            run(["xcrun", "simctl", action, device], timeout=20)
        except (subprocess.SubprocessError, OSError) as error:
            print(f"Simulator cleanup {action} failed: {error}", flush=True)


def prepare_device(session=Path(SESSION_NAME)):
    """Warm native display services after Xcode has built the preview.

    The SpringBoard warmup is discarded; it never counts as an app page.
    The render phase cleans up its specifically recorded device on all exits.
    """
    # Cold boot and the first display capture share a single bounded window.
    deadline = time.monotonic() + 540
    device = None
    prepared = False
    warmup = session.parent / ".ios-preview-warmup.png"
    pending = session.with_suffix(".tmp")
    try:
        device, identity, created = acquire_device(session, deadline)
        if created:
            boot_device(device, deadline)
        run(["xcrun", "simctl", "io", device, "screenshot", str(warmup)],
            timeout=180, deadline=deadline)
        pending.write_text(json.dumps(identity), encoding="utf-8")
        pending.replace(session)
        prepared = True
        print("Isolated simulator and native display ready for rendering", flush=True)
    finally:
        warmup.unlink(missing_ok=True)
        pending.unlink(missing_ok=True)
        if device and not prepared:
            cleanup_device(device)
            session.unlink(missing_ok=True)


def request_page(marker, session, tab, appearance):
    expected = dict(nonce=uuid.uuid4().hex, tab=tab, appearance=appearance)
    request = marker.with_name("ios-preview-request.json")
    pending = request.with_suffix(".tmp")
    marker.unlink(missing_ok=True)
    pending.write_text(json.dumps(dict(expected, session=session)), encoding="utf-8")
    pending.replace(request)
    print(f"Requested {appearance} page {tab}", flush=True)
    return expected


def launch_preview(device, marker, tab, appearance, deadline):
    """Launch a fresh gallery session for one appearance or recovery."""
    for attempt in range(2):
        session = uuid.uuid4().hex
        expected = request_page(marker, session, tab, appearance)
        env = dict(os.environ, SIMCTL_CHILD_IOS_PREVIEW_SESSION=session)
        try:
            run(["xcrun", "simctl", "launch", "--terminate-running-process", device, BUNDLE],
                timeout=60, deadline=deadline, env=env)
        except subprocess.TimeoutExpired:
            if attempt or time.monotonic() >= deadline:
                raise
            print("simctl launch timed out, retrying with a fresh session", flush=True)
            continue
        wait_ready(marker, expected, deadline)
        return session


def capture_page(device, marker, gallery, tab, appearance, out, page_deadline, cold_start):
    """Retry one timed-out capture, with a fresh page acknowledgement and file."""
    for attempt in range(2):
        # A timed-out simctl client may still finish server-side. Never reuse
        # its output path or publish it as the result of a later capture.
        pending = out / f"pending-{appearance}-{tab}-{uuid.uuid4().hex}.png"
        try:
            if attempt:
                expected = request_page(marker, gallery, tab, appearance)
                wait_ready(marker, expected, page_deadline)
            run(["xcrun", "simctl", "io", device, "screenshot", str(pending)],
                timeout=60 if (cold_start or attempt) else 45, deadline=page_deadline)
            validation_started = time.monotonic()
            print(f"Validating {appearance} page {tab} PNG", flush=True)
            try:
                validate_screenshot(pending, deadline=page_deadline)
            except (ValueError, zlib.error, FileNotFoundError) as error:
                raise PreviewCaptureError(str(error)) from error
            if time.monotonic() >= page_deadline:
                raise TimeoutError(f"Screenshot validation exceeded capture deadline: {appearance} page {tab}")
            pending.replace(out / f"ios-{appearance}-{tab}.png")
            print(f"Captured {appearance} page {tab}; validation "
                  f"{time.monotonic() - validation_started:.1f}s", flush=True)
            return
        except subprocess.TimeoutExpired:
            if attempt or time.monotonic() >= page_deadline:
                raise
            print(f"Screenshot timed out for {appearance} page {tab}; requesting fresh acknowledgement",
                  flush=True)
        finally:
            pending.unlink(missing_ok=True)


def render(out=Path("ios-native-pages"), *, recover=False):
    # Only files validated and atomically published in this invocation survive
    # a simulator restart. Never reuse an earlier workflow's screenshots.
    out.mkdir(exist_ok=True)
    for path in out.glob("ios-*.png"):
        path.unlink()
    stop = time.monotonic() + 38 * 60
    try:
        render_device(out, stop)
    except (TimeoutError, PreviewFrameError, PreviewCaptureError,
            subprocess.TimeoutExpired, subprocess.CalledProcessError) as error:
        if not recover or time.monotonic() >= stop:
            raise
        print(f"Simulator interrupted ({error}); resuming on one fresh device", flush=True)
        render_device(out, stop)


def render_device(out, stop):
    deadline = min(stop, time.monotonic() + SETUP_SECONDS)
    session = out.parent / SESSION_NAME
    device = None
    phase = "simulator setup"
    try:
        device, identity, created = acquire_device(session, deadline)
        if created:
            boot_device(device, deadline)
        phase = "install and locate preview"
        install_preview(device, deadline)
        container = run(["xcrun", "simctl", "get_app_container", device, BUNDLE, "data"],
                        timeout=120, capture_output=True, deadline=deadline).stdout.decode().strip()
        marker = Path(container) / "Documents/ios-preview-ready.json"
        run(["xcrun", "simctl", "status_bar", device, "override", "--time", "9:41",
             "--batteryState", "charged", "--batteryLevel", "100"], deadline=deadline)
        running = False
        for appearance in ("light", "dark"):
            missing = [tab for tab in range(7) if not (out / f"ios-{appearance}-{tab}.png").exists()]
            if not missing:
                continue
            # Installation and a slow light gallery must not starve later
            # captures. Never extend this deadline during retries.
            deadline = min(stop, time.monotonic() + RENDER_SECONDS)
            phase = f"{appearance} appearance"
            if running:
                # The light gallery ends with a native/modal sheet. Do not
                # deliver a native appearance change into the old hierarchy.
                # Start a fresh process only after the requested style is set.
                run(["xcrun", "simctl", "terminate", device, BUNDLE],
                    timeout=30, deadline=deadline)
            run(["xcrun", "simctl", "ui", device, "appearance", appearance], deadline=deadline)
            for tab in missing:
                phase = f"{appearance} page {tab} readiness"
                cold_start = tab == missing[0]
                # A slow frame acknowledgement must not consume the screenshot
                # budget. The appearance deadline still caps both phases.
                ready_started = time.monotonic()
                ready_deadline = min(deadline, ready_started + READY_SECONDS)
                try:
                    if cold_start:
                        gallery = launch_preview(device, marker, tab, appearance, ready_deadline)
                    else:
                        expected = request_page(marker, gallery, tab, appearance)
                        wait_ready(marker, expected, ready_deadline)
                except (TimeoutError, PreviewFrameError) as error:
                    if time.monotonic() >= deadline:
                        raise
                    # A successful launch does not guarantee a first frame.
                    # A fresh session and nonce also isolate a late first ack.
                    print(f"Readiness failed for {appearance} page {tab} ({error}); "
                          "relaunching gallery once", flush=True)
                    recovery_deadline = min(deadline, time.monotonic() + RECOVERY_SECONDS)
                    gallery = launch_preview(device, marker, tab, appearance, recovery_deadline)
                    cold_start = True
                running = True
                ready_elapsed = time.monotonic() - ready_started
                phase = f"{appearance} page {tab} capture and validation"
                capture_deadline = min(deadline, time.monotonic() + CAPTURE_SECONDS)
                remaining = capture_deadline - time.monotonic()
                print(f"Ready {appearance} page {tab} after {ready_elapsed:.1f}s; "
                      f"capture budget {remaining:.1f}s", flush=True)
                capture_page(device, marker, gallery, tab, appearance, out,
                             capture_deadline, cold_start)
    except Exception as error:
        if __name__ == "__main__":
            print(f"iOS preview failed during {phase} ({type(error).__name__}), "
                  f"{max(0, deadline - time.monotonic()):.1f}s remaining in phase budget", flush=True)
        raise
    finally:
        if device:
            cleanup_device(device)
            session.unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--prepare-device", action="store_true")
    args = parser.parse_args()
    if args.prepare_device:
        prepare_device()
    else:
        try:
            render(recover=True)
        except Exception as error:
            print(f"::error::Native preview failed: {type(error).__name__}: {error}", flush=True)
            raise
