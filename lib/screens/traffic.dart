part of '../main.dart';

// ---------------------------------------------------------------------------
// 流量
// ---------------------------------------------------------------------------

class _Traffic extends StatelessWidget {
  const _Traffic({required this.snapshot, required this.awaitingWindow});
  final RouterSnapshot snapshot;
  final bool awaitingWindow;

  @override
  Widget build(BuildContext context) {
    final summary = snapshot.trafficWindow;
    final series = snapshot.series;
    final apps = summary?.apps ?? const <TrafficApp>[];
    final down = summary?.headlineDown;
    final up = summary?.headlineUp;
    final total = down == null || up == null ? null : down + up;
    final attributedText = summary == null
        ? null
        : formatBytes(summary.attributedDown + summary.attributedUp);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _SectionHeader(
                title: summary == null
                    ? '流量总计'
                    : summary.hasWanTotals
                    ? 'WAN 总流量'
                    : '归属流量',
                trail: '最近 24 小时',
                padding: EdgeInsets.zero,
              ),
              Text(
                total == null ? '—' : formatBytes(total),
                style: _figureStyle(context, size: 28),
              ),
              const SizedBox(height: 6),
              Text(
                summary == null
                    ? (awaitingWindow ? '—' : '未获取到 Traffic App 采集数据')
                    : '来源 ${summary.headlineSource}',
                style: _bodyStyle(context),
              ),
              const SizedBox(height: 14),
              Text.rich(
                TextSpan(
                  children: [
                    const TextSpan(
                      text: '↓ 下载 ',
                      style: TextStyle(
                        color: _blue,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    TextSpan(
                      text: down == null ? '—' : formatBytes(down),
                      style: TextStyle(
                        color: _inkOf(context),
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                    const TextSpan(
                      text: '    ↑ 上传 ',
                      style: TextStyle(
                        color: _violet,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    TextSpan(
                      text: up == null ? '—' : formatBytes(up),
                      style: TextStyle(
                        color: _inkOf(context),
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ],
                ),
                style: const TextStyle(fontSize: 15),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        _Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const _SectionHeader(
                title: '流量波形',
                trail: '最近 24 小时',
                padding: EdgeInsets.zero,
              ),
              const SizedBox(height: 10),
              if (awaitingWindow && series == null)
                const SizedBox(height: 150)
              else
                _TrafficChart(series: series),
              const SizedBox(height: 10),
              const _Legend(),
            ],
          ),
        ),
        if (snapshot.windowError != null) ...[
          const SizedBox(height: 10),
          _Notice(
            '流量统计暂不可用：${snapshot.windowError}',
            Icons.info_outline_rounded,
          ),
        ],
        if (snapshot.seriesError != null) ...[
          const SizedBox(height: 10),
          _Notice(
            '流量曲线暂不可用：${snapshot.seriesError}',
            Icons.info_outline_rounded,
          ),
        ],
        const SizedBox(height: 20),
        _SectionHeader(title: '应用与站点', trail: attributedText),
        if (apps.isEmpty && !awaitingWindow)
          _Card(child: Text('暂无可识别的应用流量。', style: _bodyStyle(context))),
      ],
    );
  }
}

class _AppList extends StatefulWidget {
  const _AppList({required this.apps, required this.endpoint, this.catalog});

  final List<TrafficApp> apps;
  final String endpoint;
  final TrafficCatalogCache? catalog;

  @override
  State<_AppList> createState() => _AppListState();
}

class _AppListState extends State<_AppList> {
  late Future<TrafficIcons> _icons;
  DateTime _iconsLoadedAt = DateTime.now();

  @override
  void initState() {
    super.initState();
    _loadIcons();
  }

  @override
  void didUpdateWidget(covariant _AppList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.endpoint != widget.endpoint ||
        widget.catalog != oldWidget.catalog) {
      _loadIcons();
    } else if (DateTime.now().difference(_iconsLoadedAt).inSeconds >= 60) {
      _iconsLoadedAt = DateTime.now();
      _icons =
          widget.catalog?.load(Uri.parse(widget.endpoint)) ??
          _icons.then((catalog) => catalog.refreshWebsites());
    }
  }

  void _loadIcons() {
    final endpoint = Uri.parse(widget.endpoint);
    _icons = widget.catalog?.load(endpoint) ?? TrafficIcons.load(endpoint);
    _iconsLoadedAt = DateTime.now().subtract(
      widget.catalog?.age ?? Duration.zero,
    );
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<TrafficIcons>(
    future: _icons,
    builder: (context, state) => DecoratedSliver(
      decoration: _cardDecoration(context),
      sliver: SliverPadding(
        padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 7),
        sliver: SliverList.builder(
          itemCount: widget.apps.length,
          addAutomaticKeepAlives: false,
          itemBuilder: (context, i) {
            final app = widget.apps[i];
            return Column(
              children: [
                if (i > 0) const _Hairline(),
                _AppTile(
                  app: app,
                  icons: state.data?.iconUris(app.name) ?? const [],
                ),
              ],
            );
          },
        ),
      ),
    ),
  );
}

class _AppTile extends StatelessWidget {
  const _AppTile({required this.app, this.icons = const []});

  final TrafficApp app;
  final List<Uri> icons;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 10),
    child: Row(
      children: [
        TrafficIcon(name: app.name, alternatives: icons),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                app.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w600,
                  color: _inkOf(context),
                ),
              ),
            ],
          ),
        ),
        const SizedBox(width: 10),
        Text(
          formatBytes(app.bytes),
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w600,
            color: _inkOf(context),
          ),
        ),
      ],
    ),
  );
}
