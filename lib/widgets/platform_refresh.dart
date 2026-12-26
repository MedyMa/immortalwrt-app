part of '../main.dart';

/// Refresh follows each platform's scroll interaction and indicator style.
class _PlatformRefreshable extends StatelessWidget {
  const _PlatformRefreshable({
    required this.onRefresh,
    required this.padding,
    required this.children,
    this.trailingSliver,
  });

  final Future<void> Function() onRefresh;
  final EdgeInsets padding;
  final List<Widget> children;
  final Widget? trailingSliver;

  @override
  Widget build(BuildContext context) {
    final content = [
      SliverPadding(
        padding: trailingSliver == null ? padding : padding.copyWith(bottom: 0),
        sliver: SliverList.list(children: children),
      ),
      if (trailingSliver != null)
        SliverPadding(
          padding: padding.copyWith(top: 0),
          sliver: trailingSliver!,
        ),
    ];
    if (Theme.of(context).platform == TargetPlatform.iOS) {
      return CustomScrollView(
        key: const ValueKey('router-page-scroll'),
        physics: const BouncingScrollPhysics(
          parent: AlwaysScrollableScrollPhysics(),
        ),
        slivers: [
          CupertinoSliverRefreshControl(
            onRefresh: onRefresh,
            builder:
                (
                  context,
                  state,
                  pulledExtent,
                  triggerDistance,
                  indicatorExtent,
                ) => Transform.translate(
                  offset: Offset(0, MediaQuery.viewPaddingOf(context).top),
                  child: CupertinoSliverRefreshControl.buildRefreshIndicator(
                    context,
                    state,
                    pulledExtent,
                    triggerDistance,
                    indicatorExtent,
                  ),
                ),
          ),
          ...content,
        ],
      );
    }
    return RefreshIndicator(
      edgeOffset: MediaQuery.viewPaddingOf(context).top,
      onRefresh: onRefresh,
      color: _blue,
      child: CustomScrollView(
        key: const ValueKey('router-page-scroll'),
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: content,
      ),
    );
  }
}
