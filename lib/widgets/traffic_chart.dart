part of '../main.dart';

class _TrafficChart extends StatefulWidget {
  const _TrafficChart({required this.series});

  final TrafficSeries? series;

  @override
  State<_TrafficChart> createState() => _TrafficChartState();
}

class _TrafficChartState extends State<_TrafficChart> {
  late TrafficPlot? _plot = TrafficPlot.fromSeries(widget.series);

  @override
  void didUpdateWidget(_TrafficChart oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.series != oldWidget.series) {
      _plot = TrafficPlot.fromSeries(widget.series);
    }
  }

  @override
  Widget build(BuildContext context) {
    final plot = _plot;
    if (plot == null) {
      return SizedBox(
        height: 150,
        child: Center(child: Text('暂无趋势数据', style: _bodyStyle(context))),
      );
    }
    return _HistoryChart(plot);
  }
}

// Keep one grid, time axis and native drawing surface for all three charts.
class _HistoryChart extends StatelessWidget {
  const _HistoryChart(this.plot);
  final TrafficPlot plot;

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(
      fontSize: 10.5,
      height: 1.2,
      color: _mutedOf(context),
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final scale = MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.4);
    final line = scale.scale(13);
    final grid = _mutedOf(
      context,
    ).withValues(alpha: _isDark(context) ? 0.32 : 0.21);
    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        final digits = plot.ticks.fold<int>(0, (n, s) => math.max(n, s.length));
        final left = math.min(
          width * 0.28,
          scale.scale(math.max(24.0, digits * 6.6 + 6)),
        );
        final w = math.max(1.0, width - left - 2);
        const h = 112.0;
        final top = line * 1.6;
        final bottom = top + h;
        final minutes = plot.end.difference(plot.start).inMinutes;
        final single = plot.end == plot.start;
        final labelWidth = math.min(w, scale.scale(40));
        final parts = minutes < 2 || w < 2 * scale.scale(54)
            ? 1
            : minutes < 4 || w < 4 * scale.scale(54)
            ? 2
            : 4;
        Widget label(String text, {Alignment align = Alignment.centerLeft}) =>
            Align(
              alignment: align,
              child: Text(
                text,
                maxLines: 1,
                softWrap: false,
                style: style,
                textScaler: scale,
              ),
            );
        return SizedBox(
          height: bottom + line + 6,
          child: Stack(
            children: [
              Positioned(
                left: 0,
                top: 0,
                height: line,
                child: label(plot.isQuality ? '%' : 'Mbps'),
              ),
              for (var i = 0; i <= 4; i++)
                Positioned(
                  left: 0,
                  width: math.max(0.0, left - 2),
                  top: top + h * i / 4 - line / 2,
                  height: line,
                  child: FittedBox(
                    alignment: Alignment.centerLeft,
                    fit: BoxFit.scaleDown,
                    child: Text(plot.ticks[i], style: style, textScaler: scale),
                  ),
                ),
              Positioned(
                left: left,
                top: top,
                width: w,
                height: h,
                child: RepaintBoundary(
                  child: CustomPaint(
                    painter: _TrafficGrid(grid, parts),
                    child: !kIsWeb && Platform.isIOS
                        ? _IosTrafficLines(plot: plot)
                        : CustomPaint(painter: _TrafficLines(plot)),
                  ),
                ),
              ),
              if (single)
                Positioned(
                  left: left,
                  width: w,
                  top: bottom + 6,
                  height: line,
                  child: label(plot.timeLabel(0, 1), align: Alignment.center),
                )
              else
                for (var i = 0; i <= parts; i++)
                  Positioned(
                    left:
                        left +
                        (w * i / parts - labelWidth / 2).clamp(
                          0.0,
                          w - labelWidth,
                        ),
                    width: labelWidth,
                    top: bottom + 6,
                    height: line,
                    child: label(
                      plot.timeLabel(i, parts),
                      align: i == 0
                          ? Alignment.centerLeft
                          : i == parts
                          ? Alignment.centerRight
                          : Alignment.center,
                    ),
                  ),
            ],
          ),
        );
      },
    );
  }
}

class _TrafficGrid extends CustomPainter {
  const _TrafficGrid(this.color, this.parts);
  final Color color;
  final int parts;

  @override
  void paint(Canvas canvas, Size size) {
    final grid = Path();
    for (var i = 0; i <= 4; i++) {
      final y = size.height * i / 4;
      for (var x = 0.0; x < size.width; x += 4) {
        grid.moveTo(x, y);
        grid.lineTo(math.min(x + 2.2, size.width), y);
      }
    }
    for (var i = 1; i <= parts; i++) {
      final x = size.width * i / parts;
      for (var y = 0.0; y < size.height; y += 4) {
        grid.moveTo(x, y);
        grid.lineTo(x, math.min(y + 2.2, size.height));
      }
    }
    canvas.drawPath(
      grid,
      Paint()
        ..style = PaintingStyle.stroke
        ..color = color
        ..strokeWidth = 0.55,
    );
  }

  @override
  bool shouldRepaint(_TrafficGrid oldDelegate) =>
      color != oldDelegate.color || parts != oldDelegate.parts;
}

const _trafficLineWidth = 0.65;

class _TrafficLines extends CustomPainter {
  const _TrafficLines(this.plot);
  final TrafficPlot plot;

  @override
  void paint(Canvas canvas, Size size) {
    final area = (Offset.zero & size).deflate(_trafficLineWidth / 2);
    if (area.isEmpty) return;
    canvas.save();
    canvas.translate(area.left, area.top);
    void draw(List<List<double>> runs, Color color) {
      final path = Path();
      for (final run in runs) {
        final x = run[0] * area.width;
        final y = run[1] * area.height;
        if (run.length == 2) {
          canvas.drawCircle(Offset(x, y), 1.1, Paint()..color = color);
          continue;
        }
        path.moveTo(x, y);
        for (var i = 2; i < run.length; i += 6) {
          path.cubicTo(
            run[i] * area.width,
            run[i + 1] * area.height,
            run[i + 2] * area.width,
            run[i + 3] * area.height,
            run[i + 4] * area.width,
            run[i + 5] * area.height,
          );
        }
      }
      canvas.drawPath(
        path,
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = _trafficLineWidth
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round,
      );
    }

    draw(plot.download, _blue);
    draw(plot.upload, plot.isQuality ? _amber : _violet);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_TrafficLines oldDelegate) => oldDelegate.plot != plot;
}

class _IosTrafficLines extends StatefulWidget {
  const _IosTrafficLines({required this.plot});
  final TrafficPlot plot;

  @override
  State<_IosTrafficLines> createState() => _IosTrafficLinesState();
}

class _IosTrafficLinesState extends State<_IosTrafficLines> {
  MethodChannel? _channel;
  bool _fallback = false;
  TrafficPlot? _creating;

  Map<String, Object> _data(TrafficPlot plot) => {
    'down': plot.download,
    'up': plot.upload,
    'firstColor': _blue.toARGB32(),
    'secondColor': (plot.isQuality ? _amber : _violet).toARGB32(),
    'width': _trafficLineWidth,
  };

  Future<void> _sync() async {
    final channel = _channel;
    if (channel == null || _fallback) return;
    try {
      await channel.invokeMethod<void>('setSeries', _data(widget.plot));
    } on MissingPluginException {
      if (mounted && channel == _channel) setState(() => _fallback = true);
    } on PlatformException {
      if (mounted && channel == _channel) setState(() => _fallback = true);
    }
  }

  @override
  void didUpdateWidget(_IosTrafficLines oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.plot != oldWidget.plot) unawaited(_sync());
  }

  @override
  Widget build(BuildContext context) {
    if (_fallback) return CustomPaint(painter: _TrafficLines(widget.plot));
    if (_channel == null) _creating ??= widget.plot;
    return IgnorePointer(
      child: UiKitView(
        viewType: 'com.medyma.immortalwrt/traffic-lines',
        creationParamsCodec: const StandardMessageCodec(),
        creationParams: _data(_creating ?? widget.plot),
        onPlatformViewCreated: (id) {
          if (!mounted) return;
          _channel = MethodChannel('com.medyma.immortalwrt/traffic-lines/$id');
          // A refresh can finish while the native view is being created.
          if (widget.plot != _creating) unawaited(_sync());
          _creating = null;
        },
      ),
    );
  }
}
