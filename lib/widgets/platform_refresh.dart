part of '../main.dart';

/// UIKit owns the animation on iPhone. Non-iOS widget hosts have no UIKit
/// platform views, so they render the equivalent Cupertino indicator.
class _IosActivityIndicator extends StatelessWidget {
  const _IosActivityIndicator({this.diameter = 20});

  final double diameter;

  @override
  Widget build(BuildContext context) {
    if (kIsWeb || !Platform.isIOS) {
      return CupertinoActivityIndicator(radius: diameter / 2);
    }
    return IgnorePointer(
      child: SizedBox.square(
        dimension: diameter,
        child: UiKitView(
          viewType: 'com.medyma.immortalwrt/activity-indicator',
          creationParams: {'diameter': diameter},
          creationParamsCodec: const StandardMessageCodec(),
        ),
      ),
    );
  }
}

Widget _iosPullIndicator(
  BuildContext context,
  RefreshIndicatorMode state,
  double pulledExtent,
  double triggerDistance,
  double indicatorExtent,
) {
  if (state == RefreshIndicatorMode.inactive ||
      (state == RefreshIndicatorMode.drag && pulledExtent <= 16)) {
    return const SizedBox.shrink();
  }
  final progress = switch (state) {
    RefreshIndicatorMode.drag =>
      (pulledExtent / triggerDistance).clamp(0.0, 1.0).toDouble(),
    RefreshIndicatorMode.done =>
      (pulledExtent / indicatorExtent).clamp(0.0, 1.0).toDouble(),
    _ => 1.0,
  };
  // The pull sliver changes height on each drag event. Keep the native
  // view at a fixed size and move it below the status bar.
  return Stack(
    clipBehavior: Clip.none,
    children: [
      Positioned(
        top: MediaQuery.viewPaddingOf(context).top + 16,
        left: 0,
        right: 0,
        child: Center(
          child: Opacity(
            opacity: Curves.easeOut.transform(progress),
            child: const _IosActivityIndicator(),
          ),
        ),
      ),
    ],
  );
}

/// Refresh follows each platform's scroll interaction and indicator style.
class _PlatformRefreshable extends StatelessWidget {
  const _PlatformRefreshable({
    super.key,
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
            builder: _iosPullIndicator,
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
