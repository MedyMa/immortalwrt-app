import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;
import 'dart:ui' show FontFeature, ImageFilter;

import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_svg/flutter_svg.dart';

import 'models/router_models.dart';
import 'models/traffic_plot.dart';
import 'models/device_identity.dart';
import 'models/device_record.dart';
import 'services/router_api.dart';
import 'services/router_background.dart';
import 'services/router_session.dart';
import 'services/traffic_icons.dart';
import 'widgets/traffic_icon.dart';
import 'widgets/scroll_edge_glass.dart';

part 'widgets/shared.dart';
part 'widgets/traffic_chart.dart';
part 'widgets/glass.dart';
part 'widgets/compact_navigation.dart';
part 'widgets/platform_navigation.dart';
part 'widgets/platform_refresh.dart';
part 'widgets/device_detail_sheet.dart';
part 'screens/overview.dart';
part 'screens/devices.dart';
part 'screens/wifi.dart';
part 'screens/traffic.dart';

void main() => runApp(const ImmortalWrtApp());

// Native schedulers use this only if the interactive engine is gone.
@pragma('vm:entry-point')
Future<void> refreshRouter() async {
  WidgetsFlutterBinding.ensureInitialized();
  final job = RouterBackground(const FlutterSecureStorage());
  final result = await job.run();
  await RouterBackground.channel.invokeMethod<void>('done', result);
}

// ---------------------------------------------------------------------------
// Design tokens. Accents are shared by every screen; the neutral tones are
// resolved per brightness so dark mode keeps the same hierarchy.
// ---------------------------------------------------------------------------

const _blue = Color(0xFF2563EB);
const _violet = Color(0xFF8B5CF6);
const _green = Color(0xFF21A67A);

const _page = Color(0xFFF4F5F7);
const _ink = Color(0xFF111827);
const _slate = Color(0xFF64748B);
const _amber = Color(0xFFB45309);
const _red = Color(0xFFB42318);
const _pageDark = Color(0xFF0E1014);
const _cardDark = Color(0xFF191C22);
const _borderLight = Color(0xFFE8EAEE);
const _borderDark = Color(0xFF262A32);
const _inkDark = Color(0xFFF3F4F6);
const _slateDark = Color(0xFF94A3B8);

bool _isDark(BuildContext context) =>
    Theme.of(context).brightness == Brightness.dark;

Color _pageOf(BuildContext context) => _isDark(context) ? _pageDark : _page;
Color _cardOf(BuildContext context) =>
    _isDark(context) ? _cardDark : Colors.white;
Color _borderOf(BuildContext context) =>
    _isDark(context) ? _borderDark : _borderLight;
Color _inkOf(BuildContext context) => _isDark(context) ? _inkDark : _ink;
Color _mutedOf(BuildContext context) => _isDark(context) ? _slateDark : _slate;

TextStyle _titleStyle(BuildContext context) => TextStyle(
  fontSize: 16.5,
  fontWeight: FontWeight.w700,
  color: _inkOf(context),
);

TextStyle _bodyStyle(BuildContext context) =>
    TextStyle(fontSize: 13, height: 1.45, color: _mutedOf(context));

TextStyle _figureStyle(
  BuildContext context, {
  Color? color,
  double size = 30,
}) => TextStyle(
  fontSize: size,
  height: 1.05,
  fontWeight: FontWeight.w800,
  color: color ?? _inkOf(context),
);

/// Radio band as reported by the router. Unknown strings are shown verbatim
/// rather than mapped onto a guess; null means the payload carried no band.
String? _bandLabel(String? band) {
  final value = band?.trim().toLowerCase() ?? '';
  if (value.isEmpty) return null;
  if (value == '2g' || value == '2.4g' || value == '2.4ghz' || value == '11g') {
    return '2.4 GHz';
  }
  if (value == '5g' || value == '5ghz' || value == '11a') return '5 GHz';
  if (value == '6g' || value == '6ghz') return '6 GHz';
  return band;
}

class ImmortalWrtApp extends StatefulWidget {
  const ImmortalWrtApp({super.key});

  @override
  State<ImmortalWrtApp> createState() => _ImmortalWrtAppState();
}

class _ImmortalWrtAppState extends State<ImmortalWrtApp>
    with WidgetsBindingObserver {
  static const _appearance = MethodChannel('com.medyma.immortalwrt/appearance');
  Color? _systemSeed;
  Brightness? _nativeBrightness;
  int _appearanceRequest = 0;
  bool _usesAndroidAppearance = false;
  bool get _android =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_android) {
      _usesAndroidAppearance = true;
      _appearance.setMethodCallHandler((call) async {
        if (call.method == 'appearanceChanged' && call.arguments is Map) {
          _appearanceRequest++;
          _applyAppearance(Map<String, dynamic>.from(call.arguments as Map));
        }
      });
      _loadAppearance();
    }
  }

  void _applyAppearance(Map<String, dynamic> value) {
    if (!mounted) return;
    final dark = value['dark'];
    final accent = value['accent'];
    final brightness = dark is bool
        ? (dark ? Brightness.dark : Brightness.light)
        : null;
    final seed = accent is int ? Color(accent) : _systemSeed;
    if (brightness == _nativeBrightness && seed == _systemSeed) return;
    setState(() {
      _nativeBrightness = brightness;
      _systemSeed = seed;
    });
  }

  Future<void> _loadAppearance() async {
    final request = ++_appearanceRequest;
    try {
      final value = await _appearance.invokeMapMethod<String, dynamic>(
        'getAppearance',
      );
      if (mounted && request == _appearanceRequest && value != null) {
        _applyAppearance(value);
      }
    } on MissingPluginException {
      // A host without the Android channel keeps the application seed.
    } on PlatformException {
      // A device without a dynamic accent keeps the application seed.
    }
  }

  @override
  void didChangePlatformBrightness() {
    if (!mounted) return;
    setState(() => _nativeBrightness = null);
    if (_android) _loadAppearance();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && _android) _loadAppearance();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (_usesAndroidAppearance) _appearance.setMethodCallHandler(null);
    _appearanceRequest++;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seed = _systemSeed ?? _blue;
    return MaterialApp(
      title: 'ImmortalWrt',
      debugShowCheckedModeBanner: false,
      themeMode: _nativeBrightness == null
          ? ThemeMode.system
          : _nativeBrightness == Brightness.dark
          ? ThemeMode.dark
          : ThemeMode.light,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          surface: Colors.white,
        ),
        scaffoldBackgroundColor: _page,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFFF0F3F9),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: Color(0xFFDCE2ED)),
          ),
        ),
        navigationBarTheme: const NavigationBarThemeData(
          labelTextStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          iconTheme: WidgetStatePropertyAll(IconThemeData(size: 23)),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: _page,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          centerTitle: false,
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: Colors.white,
          surfaceTintColor: Colors.transparent,
        ),
      ),
      darkTheme: ThemeData(
        useMaterial3: true,
        brightness: Brightness.dark,
        colorScheme: ColorScheme.fromSeed(
          seedColor: seed,
          brightness: Brightness.dark,
          surface: _cardDark,
        ),
        scaffoldBackgroundColor: _pageDark,
        inputDecorationTheme: InputDecorationTheme(
          filled: true,
          fillColor: const Color(0xFF232833),
          border: OutlineInputBorder(borderRadius: BorderRadius.circular(16)),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(16),
            borderSide: const BorderSide(color: Color(0xFF3A4251)),
          ),
        ),
        navigationBarTheme: const NavigationBarThemeData(
          labelTextStyle: WidgetStatePropertyAll(
            TextStyle(fontSize: 12, fontWeight: FontWeight.w600),
          ),
          iconTheme: WidgetStatePropertyAll(IconThemeData(size: 23)),
        ),
        appBarTheme: const AppBarTheme(
          backgroundColor: _pageDark,
          surfaceTintColor: Colors.transparent,
          elevation: 0,
          scrolledUnderElevation: 0,
          centerTitle: false,
        ),
        bottomSheetTheme: const BottomSheetThemeData(
          backgroundColor: _cardDark,
          surfaceTintColor: Colors.transparent,
        ),
      ),
      home: const RouterHome(),
    );
  }
}

// Start-to-start cadence without parallel polls or bursts on a slow route.
Duration _pollDelay(Duration interval, Duration elapsed) {
  final remaining = interval - elapsed;
  const floor = Duration(milliseconds: 250);
  return remaining < floor ? floor : remaining;
}

class RouterHome extends StatefulWidget {
  const RouterHome({
    super.key,
    this.storage = const FlutterSecureStorage(),
    this.apiFactory,
  });

  final FlutterSecureStorage storage;
  final RouterApi Function(Uri)? apiFactory;

  @override
  State<RouterHome> createState() => _RouterHomeState();
}

class _RouterHomeState extends State<RouterHome> with WidgetsBindingObserver {
  final _navigationVisible = ValueNotifier(true);
  double _scrollGesture = 0;
  Key _refreshKey = UniqueKey();
  bool _pullInProgress = false;
  bool _pulledAtTop = false;
  Timer? _pullSettle;
  final _wifiPageKey = GlobalKey();

  void _resetPull() {
    _pullSettle?.cancel();
    _refreshKey = UniqueKey();
    _pulledAtTop = false;
    _pullInProgress = false;
  }

  // Material can still be snapping (150 ms) or dismissing (200 ms) after
  // ScrollEnd or the request completes. Do not mark a settled page as pulling
  // indefinitely just because the user stayed at the top.
  void _settlePull() {
    _pullSettle?.cancel();
    _pullSettle = Timer(const Duration(milliseconds: 250), () {
      _pulledAtTop = false;
    });
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth != 0 || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    if (notification.metrics.pixels > notification.metrics.minScrollExtent) {
      _pulledAtTop = false;
    }
    if (notification is ScrollStartNotification) {
      _scrollGesture = 0;
    } else if (notification is ScrollEndNotification) {
      if (_pulledAtTop && !_pullInProgress) _settlePull();
    } else {
      final double delta;
      final bool userDrag;
      if (notification is ScrollUpdateNotification) {
        delta = notification.scrollDelta ?? 0;
        userDrag = notification.dragDetails != null;
      } else if (notification is OverscrollNotification) {
        delta = notification.overscroll;
        userDrag = notification.dragDetails != null;
      } else {
        return false;
      }
      if (userDrag && delta != 0) {
        if (delta < 0 &&
            (notification is OverscrollNotification ||
                notification.metrics.pixels <
                    notification.metrics.minScrollExtent)) {
          _pullSettle?.cancel();
          _pulledAtTop = true;
        }
        if (delta.sign != _scrollGesture.sign) _scrollGesture = 0;
        _scrollGesture += delta;
        if (_scrollGesture > _NavigationGeometry.dragThreshold) {
          _navigationVisible.value = false;
        } else if (_scrollGesture < -_NavigationGeometry.dragThreshold) {
          _navigationVisible.value = true;
        }
      }
    }
    return false;
  }

  FlutterSecureStorage get _storage => widget.storage;
  RouterApi? _api;
  RouterSnapshot? _snapshot;
  final _liveSnapshot = ValueNotifier<RouterSnapshot?>(null);
  Timer? _timer;
  Timer? _networkChange;
  String? _error;
  bool _loading = false;
  bool _foreground = true;
  bool _requiresLogin = false;
  int? _activeRefresh;
  int _failures = 0;
  RouterApi? _connecting;
  RouterBackground? _background;
  RouterSnapshot? _brief;
  Future<void> _storageChanges = Future.value();
  bool _disconnecting = false;
  DateTime? _lastFullRefresh;
  // Android can revisit a page during its normal polling interval. Track
  // freshness without keeping offscreen widget trees alive.
  final _pollClock = Stopwatch()..start();
  final _nextRead = <RouterSection, Duration>{};
  final _tabIcons = TrafficCatalogCache();
  // Android traffic reads have their own previous result. The overview's
  // live notifier must never keep an offscreen 24-hour archive alive.
  RouterSnapshot? _trafficPage;
  bool _androidTabs = false;
  int _requestVersion = 0;
  int _tab = 0;
  String _url = 'https://bananapi.x.ddnsto.com';
  String _username = '';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final android = Theme.of(context).platform == TargetPlatform.android;
    if (_androidTabs != android) _clearRecentReads();
    _androidTabs = android;
  }

  void _clearRecentReads({bool keepVisible = false}) {
    _nextRead.clear();
    if (!keepVisible || _tab != 3) _trafficPage = null;
    _tabIcons.clear();
  }

  void _releaseInactiveTraffic({bool switching = false}) {
    if (_trafficPage == null || (!switching && _tab == 3)) return;
    final due = _nextRead[RouterSection.traffic];
    if (due == null || due <= _pollClock.elapsed) {
      _nextRead.remove(RouterSection.traffic);
      _trafficPage = null;
    }
  }

  void _rememberRead(
    RouterSection read,
    RouterSnapshot data, {
    Duration spent = Duration.zero,
  }) {
    if (!_androidTabs) return;
    // Reuse the same start-to-start deadline on a tab revisit, including
    // the time already spent waiting for a slow network response.
    final now = _pollClock.elapsed;
    final due = now + _pollDelay(_intervalFor(read, data), spent);
    if (read == RouterSection.traffic) {
      _trafficPage = data;
      final window = data.trafficWindow;
      final series = data.series;
      if (data.windowError == null &&
          data.seriesError == null &&
          window != null &&
          series != null &&
          window.apps.length <= 512 &&
          window.clients.length <= 512 &&
          series.points.length <= 1440) {
        _nextRead[read] = due;
      } else {
        // A large or partially failed response is for the visible page only.
        _nextRead.remove(read);
      }
      _releaseInactiveTraffic();
      return;
    }
    _releaseInactiveTraffic();
    final section = read == RouterSection.wifiRefresh
        ? RouterSection.wifi
        : read;
    // The overview also reads the device and radio status. Never reuse a
    // timestamp when a later partial read failed for that data.
    if (data.wifiError != null || data.wifiHistoryError != null) {
      _nextRead.remove(RouterSection.wifi);
    }
    final devicesReady =
        data.devicesError == null &&
        data.hostHintsError == null &&
        data.localAddressesError == null &&
        data.trafficError == null &&
        data.summary != null;
    if (!devicesReady) {
      _nextRead.remove(RouterSection.devices);
    } else if (section == RouterSection.overview) {
      _nextRead[RouterSection.devices] =
          now + _pollDelay(_intervalFor(RouterSection.devices, data), spent);
    }
    if (section == RouterSection.live) {
      if (data.live?.ready != true || data.liveError != null) {
        _nextRead.remove(RouterSection.overview);
      } else if (_nextRead.containsKey(RouterSection.overview)) {
        _nextRead[RouterSection.overview] = due;
      }
      return;
    }
    final healthy = switch (section) {
      RouterSection.overview =>
        (data.liveUnavailable ||
                (data.live?.ready == true && data.liveError == null)) &&
            data.systemError == null &&
            data.trafficError == null,
      RouterSection.devices => devicesReady,
      RouterSection.wifi =>
        data.wifiError == null && data.wifiHistoryError == null,
      _ => false,
    };
    if (healthy) {
      _nextRead[section] = due;
    } else {
      _nextRead.remove(section);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground =
        state != AppLifecycleState.paused &&
        state != AppLifecycleState.hidden &&
        (state != AppLifecycleState.detached ||
            widget.apiFactory != null ||
            !(Platform.isIOS || Platform.isAndroid));
    if (widget.apiFactory == null && (Platform.isIOS || Platform.isAndroid)) {
      final background = RouterBackground(_storage);
      _background = background;
      RouterBackground.channel.setMethodCallHandler((call) async {
        if (call.method == 'network' || call.method == 'networkReady') {
          if (call.method == 'network' || _failures > 0 || _error != null) {
            _networkChanged();
          }
          return null;
        }
        if (call.method == 'stop') {
          background.cancel();
          return null;
        }
        if (call.method != 'refresh') throw MissingPluginException();
        if (_foreground || _requiresLogin || _disconnecting) return 'skip';
        final generation = background.generation;
        await _storageChanges;
        if (!mounted ||
            _foreground ||
            _requiresLogin ||
            _disconnecting ||
            generation != background.generation) {
          return 'skip';
        }
        return background.run();
      });
    }
    if (_foreground) _restore();
  }

  RouterSection get _section => switch (_tab) {
    1 => RouterSection.devices,
    2 => RouterSection.wifi,
    3 => RouterSection.traffic,
    _ => RouterSection.overview,
  };

  bool _current(int version) =>
      mounted && _foreground && !_disconnecting && version == _requestVersion;

  void _invalidate({bool resetNetwork = false}) {
    _requestVersion++;
    _timer?.cancel();
    // A manual refresh or tab switch can supersede a debounced route change.
    // Drop the old sockets even if the debounce callback never gets to run.
    final routeChanged = _networkChange?.isActive == true;
    if (resetNetwork || routeChanged) _clearRecentReads(keepVisible: true);
    _networkChange?.cancel();
    _activeRefresh = null;
    _connecting?.close();
    _connecting = null;
    _api?.cancelPending(resetNetwork: resetNetwork || routeChanged);
  }

  void _networkChanged() {
    if (!mounted ||
        !_foreground ||
        _disconnecting ||
        _requiresLogin ||
        _loading ||
        (_api == null && _failures == 0)) {
      return;
    }
    _networkChange?.cancel();
    _networkChange = Timer(const Duration(milliseconds: 500), () {
      if (!mounted ||
          !_foreground ||
          _disconnecting ||
          _requiresLogin ||
          _loading) {
        return;
      }
      _invalidate(resetNetwork: true);
      _failures = 0;
      if (_api == null) {
        _restore();
      } else {
        _refresh();
      }
    });
  }

  // Serialize credential changes with revocation. A rapid resume must never
  // read a new URL paired with the previous connection's password.
  Future<void> _serialize(Future<void> Function() change) {
    final result = _storageChanges.then((_) => change());
    _storageChanges = result.catchError((Object _) {});
    return result;
  }

  Duration _backoff() {
    final seconds = 1 << _failures;
    if (_failures < 5) _failures++;
    return Duration(seconds: seconds);
  }

  Duration _intervalFor(RouterSection section, RouterSnapshot? data) =>
      switch (section) {
        RouterSection.overview || RouterSection.live
            when data?.liveUnavailable != true =>
          const Duration(seconds: 1),
        RouterSection.wifi ||
        RouterSection.wifiRefresh => const Duration(seconds: 5),
        _ => const Duration(seconds: 15),
      };

  bool get _canPollLive {
    final last = _lastFullRefresh;
    if (_tab != 0 || _snapshot?.liveUnavailable == true || last == null) {
      return false;
    }
    final elapsed = DateTime.now().difference(last);
    return !elapsed.isNegative && elapsed < const Duration(seconds: 15);
  }

  void _startPolling({Duration spent = Duration.zero, Duration? remaining}) {
    _timer?.cancel();
    if (!_foreground || _api == null || _requiresLogin || _disconnecting) {
      return;
    }
    final delay =
        remaining ?? _pollDelay(_intervalFor(_section, _snapshot), spent);
    _timer = Timer(delay, () {
      _refresh(liveOnly: _canPollLive);
    });
  }

  @override
  void didHaveMemoryPressure() {
    _clearRecentReads(keepVisible: true);
    TrafficIcon.clearCache();
    _DeviceIndex.releaseCache();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) return;
    final resumed = state == AppLifecycleState.resumed;
    if (resumed == _foreground) return;
    _foreground = resumed;
    if (!resumed) {
      // Capture the pull before cancellation can complete its Future. Even a
      // delayed callback from the old animation must not restart on resume.
      if (_pullInProgress || _pulledAtTop) setState(_resetPull);
      _invalidate(resetNetwork: true);
      TrafficIcon.suspendLoads();
      if (_loading) setState(() => _loading = false);
      return;
    }
    _background?.cancel();
    _failures = 0;
    if (_requiresLogin || _disconnecting) return;
    if (_api == null) {
      _restore();
    } else {
      // No preliminary page rebuild or background summary on a warm return.
      _refresh();
    }
  }

  void _selectTab(int tab) {
    _navigationVisible.value = true;
    if (_tab == tab) return;
    _releaseInactiveTraffic(switching: true);
    setState(() {
      _resetPull();
      _scrollGesture = 0;
      _tab = tab;
    });
    if (_loading ||
        _api == null ||
        _requiresLogin ||
        !_foreground ||
        _disconnecting) {
      return;
    }
    if (tab != 3) TrafficIcon.suspendLoads();
    _invalidate();
    _failures = 0;
    final due = _nextRead[_section];
    if (_androidTabs && _error == null && due != null) {
      final remaining = due - _pollClock.elapsed;
      if (remaining > Duration.zero) {
        _startPolling(remaining: remaining);
        return;
      }
      if (_canPollLive) {
        _refresh(liveOnly: true);
        return;
      }
    }
    _refresh();
  }

  Future<void> _readBrief(int version) async {
    final background = _background;
    if (background == null || _tab != 0 || _snapshot != null) return;
    final brief = await background.read();
    if (brief == null ||
        !_current(version) ||
        !_loading ||
        _tab != 0 ||
        _snapshot != null) {
      return;
    }
    setState(() => _brief = brief);
  }

  Future<void> _restore() async {
    final version = ++_requestVersion;
    try {
      await _storageChanges;
      if (!_current(version)) return;
      final values = await Future.wait([
        _storage.read(key: 'router_url'),
        _storage.read(key: 'router_username'),
        _storage.read(key: 'router_password'),
      ]);
      if (!_current(version)) return;
      _url = values[0] ?? _url;
      _username = values[1] ?? _username;
      if (values[0] != null && values[1] != null && values[2] != null) {
        await _connect(_url, _username, values[2]!, save: false);
      }
    } catch (_) {
      if (_current(version)) setState(() => _error = '无法读取保存的连接设置');
    }
  }

  Future<void> _connect(
    String url,
    String username,
    String password, {
    bool save = true,
  }) async {
    _clearRecentReads(keepVisible: true);
    _invalidate();
    final version = _requestVersion;
    if (!_current(version)) return;
    if (save) TrafficIcon.suspendLoads();
    setState(() {
      _loading = true;
      _error = null;
      if (save) _brief = null;
    });
    if (!save) _readBrief(version);
    RouterApi? next;
    try {
      final uri = RouterApi.validateUrl(url);
      next = widget.apiFactory?.call(uri) ?? RouterApi(uri);
      _connecting = next;
      await next.login(username, password);
      if (!_current(version)) return;
      final firstSection = _section;
      final first = await next.fetch(section: firstSection);
      if (!_current(version)) return;
      if (save) {
        final storage = _storage;
        final background = _background;
        // A successful switch invalidates the previous in-memory account
        // even if the OS suspends us midway through the secure writes.
        _api?.close();
        _api = null;
        _clearRecentReads();
        _liveSnapshot.value = null;
        setState(() {
          _resetPull();
          _snapshot = null;
        });
        await _serialize(() async {
          await background?.disable();
          await storage.delete(key: 'router_password');
          await storage.write(key: 'router_url', value: url);
          await storage.write(key: 'router_username', value: username);
          await storage.write(key: 'router_password', value: password);
        });
      }
      if (!_current(version)) return;
      _api?.close();
      _api = next;
      _connecting = null;
      _url = url;
      _username = username;
      _requiresLogin = false;
      _failures = 0;
      _lastFullRefresh = !_androidTabs || firstSection == RouterSection.overview
          ? DateTime.now()
          : null;
      _rememberRead(firstSection, first);
      final initial = _androidTabs && firstSection == RouterSection.traffic
          ? RouterSnapshot(fetchedAt: first.fetchedAt)
          : first;
      _liveSnapshot.value = initial;
      setState(() {
        _snapshot = initial;
        _brief = null;
        _loading = false;
        _error = null;
      });
      final background = _background;
      if (background != null) {
        unawaited(
          _serialize(() => background.enable(uri)).catchError((Object _) {}),
        );
      }
      if (firstSection != _section) {
        _refresh();
      } else {
        _startPolling();
      }
    } catch (error) {
      if (!_current(version)) return;
      setState(() {
        _loading = false;
        _error = '$error';
      });
      if (!save && error is RouterNetworkException) {
        _timer = Timer(_backoff(), _restore);
      } else if (!save && _authError(error)) {
        _stopAuth();
      } else if (_api != null) {
        _startPolling();
      }
    } finally {
      if (version == _requestVersion && identical(_connecting, next)) {
        _connecting?.close();
        _connecting = null;
      }
    }
  }

  bool _authError(Object error) =>
      error is RouterLoginException ||
      error is RouterPermissionException ||
      error is RouterAccessDeniedException ||
      error is RouterSessionExpiredException ||
      '$error'.contains('重新输入账号密码');

  void _stopAuth() {
    _clearRecentReads();
    _requiresLogin = true;
    _timer?.cancel();
    _networkChange?.cancel();
    _brief = null;
    final background = _background;
    if (background != null) {
      unawaited(_serialize(background.disable).catchError((Object _) {}));
    }
  }

  Future<void> _pullToRefresh(Key key) async {
    if (!mounted || !_foreground || key != _refreshKey) return;
    // A pull must not disappear into a pending status-only poll.
    if (!_loading &&
        (_activeRefresh != null || _networkChange?.isActive == true)) {
      _invalidate();
    }
    _pullSettle?.cancel();
    _pulledAtTop = true;
    _pullInProgress = true;
    try {
      await _refresh(manual: true);
    } finally {
      if (mounted && key == _refreshKey) {
        _pullInProgress = false;
        if (_pulledAtTop) _settlePull();
      }
    }
  }

  Future<void> _refresh({bool liveOnly = false, bool manual = false}) async {
    final api = _api;
    if (api == null ||
        _loading ||
        !_foreground ||
        _requiresLogin ||
        _activeRefresh != null ||
        _disconnecting) {
      return;
    }
    _timer?.cancel();
    final version = ++_requestVersion;
    _activeRefresh = version;
    final started = Stopwatch()..start();
    final section = liveOnly
        ? RouterSection.live
        : manual && _tab == 2
        ? RouterSection.wifiRefresh
        : _section;
    try {
      final session = RouterSession(api, () async {
        if (!_current(version)) return null;
        final values = await Future.wait([
          _storage.read(key: 'router_url'),
          _storage.read(key: 'router_username'),
          _storage.read(key: 'router_password'),
        ]);
        if (!_current(version) ||
            values[0] != _url ||
            values[1] != _username ||
            values[2] == null) {
          return null;
        }
        return RouterCredentials(_username, values[2]!);
      });
      final separateTraffic = _androidTabs && section == RouterSection.traffic;
      final data = await session.fetch(
        section,
        previous: separateTraffic ? _trafficPage : _snapshot,
      );
      if (!_current(version)) return;
      _rememberRead(section, data, spent: started.elapsed);
      _failures = 0;
      final rebuildPage = !liveOnly || _error != null;
      if (!separateTraffic) {
        final previous = _liveSnapshot.value;
        _snapshot = data;
        if (rebuildPage ||
            previous == null ||
            !_OverviewConnection.sameDisplay(previous, data)) {
          _liveSnapshot.value = data;
        }
      }
      if (rebuildPage) {
        setState(() {
          _brief = null;
          _error = null;
          if (!liveOnly &&
              (!_androidTabs || section == RouterSection.overview)) {
            _lastFullRefresh = DateTime.now();
          }
        });
      }
      _startPolling(spent: started.elapsed);
    } catch (error) {
      if (!_current(version)) return;
      if (_authError(error)) {
        _stopAuth();
      } else {
        _clearRecentReads(keepVisible: true);
        api.cancelPending(resetNetwork: true);
        _timer = Timer(
          _backoff(),
          () => _refresh(liveOnly: liveOnly && _failures == 1),
        );
      }
      if (_error != '$error') {
        setState(() => _error = '$error');
      }
    } finally {
      if (_activeRefresh == version) _activeRefresh = null;
    }
  }

  Future<void> _disconnect() async {
    _disconnecting = true;
    _resetPull();
    _clearRecentReads();
    _invalidate();
    TrafficIcon.suspendLoads();
    TrafficIcon.clearCache();
    _background?.cancel();
    _api?.close();
    _api = null;
    final background = _background;
    final storage = _storage;
    String? storageError;
    try {
      await _serialize(
        () => Future.wait<void>([
          if (background != null) background.disable(),
          storage.delete(key: 'router_url'),
          storage.delete(key: 'router_username'),
          storage.delete(key: 'router_password'),
        ]).then((_) {}),
      );
    } catch (_) {
      storageError = '连接已断开，但无法清除本机保存的凭据，请检查系统安全存储';
    }
    if (mounted) {
      _liveSnapshot.value = null;
      setState(() {
        _snapshot = null;
        _brief = null;
        _error = storageError;
        _loading = false;
        _requiresLogin = storageError != null;
        _disconnecting = false;
      });
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _pullSettle?.cancel();
    if (_background != null) {
      RouterBackground.channel.setMethodCallHandler(null);
    }
    _background?.cancel();
    _invalidate();
    _clearRecentReads();
    _navigationVisible.dispose();
    _liveSnapshot.dispose();
    _api?.close();
    super.dispose();
  }

  Future<void> _showConnection() async {
    _navigationVisible.value = true;
    final request = await showModalBottomSheet<(String, String, String)>(
      context: context,
      sheetAnimationStyle: _sheetAnimationStyle(context),
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      barrierColor: Theme.of(context).platform == TargetPlatform.iOS
          ? Colors.transparent
          : null,
      showDragHandle: false,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      builder: (_) => _IosGlassSurface(
        pageGlassOnAndroid: true,
        radius: const BorderRadius.vertical(top: Radius.circular(28)),
        child: _ConnectionSheet(
          url: _url,
          username: _username,
          connected: _snapshot != null || _brief != null,
          onDisconnect: _disconnect,
        ),
      ),
    );
    if (request != null) await _connect(request.$1, request.$2, request.$3);
  }

  @override
  Widget build(BuildContext context) {
    const names = ['总览', '设备', 'Wi-Fi', '流量'];
    final cached = _brief;
    final brief =
        _tab == 0 &&
            cached != null &&
            RouterBackground.isRecent(cached.fetchedAt, DateTime.now())
        ? cached
        : null;
    final snapshot = _androidTabs && _tab == 3 && _trafficPage != null
        ? _trafficPage
        : _snapshot ?? brief;
    final apps = _tab == 3 ? snapshot?.trafficWindow?.apps : null;
    final silentRead = _activeRefresh != null && _error == null;
    final current =
        _foreground &&
        !_loading &&
        !_requiresLogin &&
        !_disconnecting &&
        _error == null;
    final refreshKey = _refreshKey;
    final isIos = Theme.of(context).platform == TargetPlatform.iOS;
    final wide =
        !isIos &&
        MediaQuery.sizeOf(context).width >= _NavigationGeometry.railBreakpoint;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle(
        statusBarColor: Colors.transparent,
        statusBarIconBrightness: _isDark(context)
            ? Brightness.light
            : Brightness.dark,
        statusBarBrightness: _isDark(context)
            ? Brightness.dark
            : Brightness.light,
        systemStatusBarContrastEnforced: false,
      ),
      child: Scaffold(
        backgroundColor: _pageOf(context),
        extendBody: !wide,
        body: Stack(
          children: [
            SafeArea(
              top: false,
              bottom: wide,
              child: Row(
                children: [
                  if (wide)
                    Padding(
                      padding: EdgeInsets.only(
                        top: MediaQuery.viewPaddingOf(context).top,
                      ),
                      child: NavigationRail(
                        selectedIndex: _tab,
                        onDestinationSelected: _selectTab,
                        labelType: NavigationRailLabelType.all,
                        backgroundColor: _cardOf(context),
                        indicatorColor: Theme.of(
                          context,
                        ).colorScheme.primary.withValues(alpha: 0.12),
                        destinations: const [
                          NavigationRailDestination(
                            icon: Icon(Icons.home_outlined),
                            selectedIcon: Icon(Icons.home_rounded),
                            label: Text('总览'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.devices_outlined),
                            selectedIcon: Icon(Icons.devices_rounded),
                            label: Text('设备'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.router_outlined),
                            selectedIcon: Icon(Icons.router_rounded),
                            label: Text('Wi-Fi'),
                          ),
                          NavigationRailDestination(
                            icon: Icon(Icons.bar_chart_outlined),
                            selectedIcon: Icon(Icons.bar_chart_rounded),
                            label: Text('流量'),
                          ),
                        ],
                      ),
                    ),
                  Expanded(
                    child: snapshot == null
                        ? Padding(
                            padding: EdgeInsets.only(
                              top: MediaQuery.viewPaddingOf(context).top,
                            ),
                            child: Column(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 16,
                                  ),
                                  child: _ScrollingToolbar(
                                    title: names[_tab],
                                    onSettings: _showConnection,
                                  ),
                                ),
                                Expanded(
                                  child: _EmptyConnection(
                                    loading: _loading,
                                    error: _error,
                                    onConnect: _showConnection,
                                  ),
                                ),
                              ],
                            ),
                          )
                        : NotificationListener<ScrollNotification>(
                            onNotification: _onScroll,
                            child: _PlatformRefreshable(
                              key: refreshKey,
                              onRefresh: () => _pullToRefresh(refreshKey),
                              trailingSliver: apps == null || apps.isEmpty
                                  ? null
                                  : _AppList(
                                      key: ValueKey(_url),
                                      apps: apps,
                                      endpoint: _url,
                                      catalog: _tabIcons,
                                      allowLoad: current && _api != null,
                                    ),
                              padding: EdgeInsets.fromLTRB(
                                16,
                                MediaQuery.viewPaddingOf(context).top + 4,
                                16,
                                !wide
                                    ? _NavigationGeometry.bottomClearance(
                                            MediaQuery.textScalerOf(context),
                                          ) +
                                          MediaQuery.viewPaddingOf(
                                            context,
                                          ).bottom
                                    : 32,
                              ),
                              children: [
                                _ScrollingToolbar(
                                  title: names[_tab],
                                  onSettings: _showConnection,
                                ),
                                const SizedBox(height: 12),
                                if (_error != null)
                                  _Notice(
                                    '连接中断 · 显示上次成功读取的数据\n$_error',
                                    Icons.wifi_off_rounded,
                                    tone: _red,
                                  ),
                                if (_tab == 0)
                                  _Overview(
                                    snapshot: snapshot,
                                    brief: brief,
                                    liveSnapshot: _liveSnapshot,
                                    endpoint: _url,
                                    error: _error,
                                    onOpen: _selectTab,
                                  ),
                                if (_tab == 1) _Devices(snapshot: snapshot),
                                if (_tab == 2)
                                  _Wifi(
                                    key: _wifiPageKey,
                                    snapshot: snapshot,
                                    awaitingHistory:
                                        silentRead &&
                                        snapshot.wifiHistoryFetchedAt == null,
                                    current:
                                        current && snapshot.wifiError == null,
                                  ),
                                if (_tab == 3)
                                  _Traffic(
                                    snapshot: snapshot,
                                    awaitingWindow:
                                        silentRead &&
                                        snapshot.trafficWindow == null &&
                                        snapshot.windowError == null,
                                  ),
                              ],
                            ),
                          ),
                  ),
                ],
              ),
            ),
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: MediaQuery.viewPaddingOf(context).top,
              child: IgnorePointer(
                child: _TopScrollEdgeGlass(
                  key: const ValueKey('system-status-glass'),
                ),
              ),
            ),
          ],
        ),
        bottomNavigationBar: wide
            ? null
            : isIos
            ? _IosTabBar(
                selectedIndex: _tab,
                onSelected: _selectTab,
                visible: _navigationVisible,
              )
            : _CompactNavigation(
                selectedIndex: _tab,
                onSelected: _selectTab,
                visible: _navigationVisible,
              ),
      ),
    );
  }
}
