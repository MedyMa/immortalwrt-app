part of '../main.dart';

class _Wifi extends StatefulWidget {
  const _Wifi({
    required super.key,
    required this.snapshot,
    required this.awaitingHistory,
    required this.current,
  });
  final RouterSnapshot snapshot;
  final bool awaitingHistory;
  final bool current;
  @override
  State<_Wifi> createState() => _WifiState();
}

class _WifiState extends State<_Wifi> {
  String? _selected;
  WifiHistory? _history;
  String? _chartRadio;
  WifiPoint? _lastPoint;
  TrafficPlot? _quality, _activity;

  void _updateCharts(String? radio) {
    final history = widget.snapshot.wifiHistory;
    // Status polls are more frequent than history reads. Reuse the paths
    // until the actual history changes or the user selects another band.
    if (history == _history && radio == _chartRadio) return;
    _history = history;
    _chartRadio = radio;
    if (history == null || radio == null) {
      _lastPoint = null;
      _quality = _activity = null;
      return;
    }
    final points = history.forRadio(
      radio,
      widget.snapshot.wifiHistoryFetchedAt ?? DateTime.now(),
    );
    _lastPoint = points.lastOrNull;
    _quality = TrafficPlot.fromWifi(history, points, quality: true);
    _activity = TrafficPlot.fromWifi(history, points, quality: false);
  }

  @override
  Widget build(BuildContext context) {
    final radios = widget.snapshot.radios;
    final radio =
        radios.where((r) => r.name == _selected).firstOrNull ??
        radios.where((r) => r.band == '5g').firstOrNull ??
        radios.firstOrNull;
    final active = radios.where((r) => r.up).length;
    // The history collector reads interface-wide counters. A shared MLO
    // interface cannot be attributed to one band.
    final ifname = radio?.ifname;
    final shared =
        ifname != null &&
        ifname.isNotEmpty &&
        radios.any((r) => r != radio && r.up && r.ifname == ifname);
    _updateCharts(shared ? null : radio?.name);
    final lastPoint = _lastPoint;
    final latest =
        widget.current &&
            radio?.up == true &&
            widget.snapshot.wifiHistoryError == null &&
            lastPoint != null &&
            lastPoint.isRecent(DateTime.now())
        ? lastPoint
        : null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Card(
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('BE14 无线', style: _titleStyle(context)),
                    const SizedBox(height: 5),
                    Text(
                      radios.isEmpty
                          ? '无线状态暂不可用'
                          : '$active/${radios.length} 个射频运行中',
                      style: _bodyStyle(context),
                    ),
                  ],
                ),
              ),
              _Pill(
                active > 0 ? '运行中' : '不可用',
                active > 0 ? _green : _mutedOf(context),
              ),
            ],
          ),
        ),
        if (widget.snapshot.wifiError != null) ...[
          const SizedBox(height: 10),
          _Notice(
            '无线状态暂不可用：${widget.snapshot.wifiError}',
            Icons.info_outline_rounded,
          ),
        ],
        if (radio != null) ...[
          const SizedBox(height: 18),
          _Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    for (final option in radios)
                      Expanded(
                        child: Padding(
                          padding: const EdgeInsets.only(right: 5),
                          child: _BandButton(
                            label: _bandLabel(option.band) ?? option.name,
                            selected: option.name == radio.name,
                            onTap: () =>
                                setState(() => _selected = option.name),
                          ),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 22),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        _bandLabel(radio.band) ?? radio.name,
                        style: _figureStyle(context, size: 27),
                      ),
                    ),
                    Text(
                      radio.channel == null
                          ? '信道 —'
                          : '信道 ${radio.channel} · ${radio.widthMHz == null ? '频宽未提供' : '${radio.widthMHz} MHz'}',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: _mutedOf(context),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 9),
                Row(
                  children: [
                    _Pill(
                      radio.up ? '已启用' : '已停用',
                      radio.up ? _green : _mutedOf(context),
                    ),
                    const SizedBox(width: 8),
                    if (radio.bssid?.isNotEmpty == true)
                      Flexible(
                        child: Text(
                          'BSSID ${radio.bssid}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _bodyStyle(context),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 20),
                _Hairline(),
                const SizedBox(height: 17),
                Row(
                  children: [
                    Expanded(
                      child: _WifiFigure(
                        'TX FAL',
                        latest?.txFailurePercent,
                        _blue,
                      ),
                    ),
                    Expanded(
                      child: _WifiFigure(
                        'RX CRC',
                        latest?.rxCrcPercent,
                        _amber,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 20),
                _SectionHeader(
                  title: '链路质量',
                  trail: '最近 24 小时',
                  padding: EdgeInsets.zero,
                ),
                if (_quality != null)
                  _HistoryChart(_quality!)
                else
                  _ChartEmpty(widget.awaitingHistory ? '—' : '暂无质量历史'),
                const SizedBox(height: 9),
                const _WifiLegend('TX FAL', 'RX CRC', _blue, _amber),
              ],
            ),
          ),
          const SizedBox(height: 12),
          _Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _SectionHeader(
                  title: '无线活动',
                  trail: '最近 24 小时',
                  padding: EdgeInsets.zero,
                ),
                if (_activity != null)
                  _HistoryChart(_activity!)
                else
                  _ChartEmpty(widget.awaitingHistory ? '—' : '暂无活动历史'),
                const SizedBox(height: 9),
                const _WifiLegend('下载', '上传', _blue, _violet),
              ],
            ),
          ),
        ],
      ],
    );
  }
}

class _BandButton extends StatelessWidget {
  const _BandButton({
    required this.label,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final bool selected;
  final VoidCallback onTap;
  @override
  Widget build(BuildContext context) =>
      Theme.of(context).platform == TargetPlatform.iOS
      ? CupertinoButton(
          padding: const EdgeInsets.symmetric(vertical: 12),
          color: selected ? _blue.withValues(alpha: 0.11) : _pageOf(context),
          borderRadius: BorderRadius.circular(12),
          onPressed: onTap,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 13,
              fontWeight: FontWeight.w700,
              color: selected ? _blue : _mutedOf(context),
            ),
          ),
        )
      : Material(
          color: selected ? _blue.withValues(alpha: 0.11) : _pageOf(context),
          borderRadius: BorderRadius.circular(12),
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(12),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: selected ? _blue : _mutedOf(context),
                ),
              ),
            ),
          ),
        );
}

class _WifiFigure extends StatelessWidget {
  const _WifiFigure(this.label, this.value, this.color);
  final String label;
  final double? value;
  final Color color;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: _bodyStyle(context)),
      const SizedBox(height: 5),
      Text(
        value == null
            ? '—'
            : '${value!.toStringAsFixed(value! >= 10 ? 0 : 1)}%',
        style: _figureStyle(context, size: 24, color: color),
      ),
    ],
  );
}

class _ChartEmpty extends StatelessWidget {
  const _ChartEmpty(this.label);
  final String label;
  @override
  Widget build(BuildContext context) => SizedBox(
    height: 128,
    child: Center(child: Text(label, style: _bodyStyle(context))),
  );
}

class _WifiLegend extends StatelessWidget {
  const _WifiLegend(this.first, this.second, this.firstColor, this.secondColor);
  final String first;
  final String second;
  final Color firstColor;
  final Color secondColor;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      _item(first, firstColor),
      const SizedBox(width: 18),
      _item(second, secondColor),
    ],
  );
  Widget _item(String label, Color color) => Row(
    mainAxisSize: MainAxisSize.min,
    children: [
      Container(
        width: 7,
        height: 7,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      const SizedBox(width: 6),
      Text(label, style: const TextStyle(fontSize: 12)),
    ],
  );
}
