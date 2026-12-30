import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show SystemUiOverlayStyle;
import 'package:material_ui/material_ui.dart';

import '../artwork_tint_builder.dart';

/// Shared collapsing cover header for search and catalog detail pages.
class CatalogDetailScaffold extends StatelessWidget {
  const CatalogDetailScaffold({
    super.key,
    required this.title,
    required this.cover,
    required this.coverIcon,
    required this.slivers,
    this.subtitle,
    this.description,
    this.metadata = const [],
    this.actions = const [],
    this.circularCover = false,
    this.appBar,
    this.top,
    this.scrollKey,
    this.scrollController,
    this.showHero = true,
    this.showBackButton = true,
    this.tabController,
    this.tabs = const [],
  });

  final String title;
  final Uri? cover;
  final IconData coverIcon;
  final List<Widget> slivers;
  final String? subtitle;
  final String? description;
  final List<String> metadata;
  final List<Widget> actions;
  final bool circularCover;
  final PreferredSizeWidget? appBar;
  final Widget? top;
  final Key? scrollKey;
  final ScrollController? scrollController;
  final bool showHero;
  final bool showBackButton;
  final TabController? tabController;
  final List<CatalogDetailTab> tabs;

  @override
  Widget build(BuildContext context) {
    final hasAppBar = appBar != null;
    final collapseToTitleBar = !hasAppBar;
    final topPadding = hasAppBar ? 0.0 : MediaQuery.paddingOf(context).top;
    final canPop = Navigator.of(context).canPop();
    final heroHeight = _heroHeight(context, collapseToTitleBar);
    final headerSlivers = <Widget>[
      if (showHero)
        SliverPersistentHeader(
          pinned: collapseToTitleBar,
          delegate: _CatalogHeroDelegate(
            title: title,
            cover: cover,
            coverIcon: coverIcon,
            subtitle: subtitle,
            metadata: metadata,
            actions: actions,
            circularCover: circularCover,
            collapseToTitleBar: collapseToTitleBar,
            showBackButton: showBackButton && canPop,
            heroHeight: heroHeight,
            topPadding: topPadding,
          ),
        ),
      if (showHero && description?.trim().isNotEmpty == true)
        SliverToBoxAdapter(
          child: _CatalogIntroduction(
            key: ValueKey(description!.trim()),
            description: description!.trim(),
          ),
        ),
    ];
    final Widget scrollView;
    if (tabs.isNotEmpty) {
      assert(showHero && tabController?.length == tabs.length);
      scrollView = _CatalogTabbedScrollView(
        key: scrollKey,
        headerSlivers: headerSlivers,
        controller: tabController!,
        tabs: tabs,
        scrollController: scrollController,
      );
    } else {
      scrollView = CustomScrollView(
        key: scrollKey,
        controller: scrollController,
        slivers: [...headerSlivers, ...slivers],
      );
    }
    final content = Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 900),
        child: hasAppBar && top != null
            ? Column(
                children: [
                  top!,
                  Expanded(child: scrollView),
                ],
              )
            : scrollView,
      ),
    );
    if (hasAppBar) {
      return Scaffold(
        appBar: appBar,
        body: SafeArea(child: content),
      );
    }
    final theme = Theme.of(context);
    final dark = theme.brightness == Brightness.dark;
    final overlay =
        (dark ? SystemUiOverlayStyle.light : SystemUiOverlayStyle.dark)
            .copyWith(
              statusBarColor: Colors.transparent,
              systemNavigationBarColor: theme.colorScheme.surface,
              systemNavigationBarIconBrightness: dark
                  ? Brightness.light
                  : Brightness.dark,
            );
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: overlay,
      child: Scaffold(body: SafeArea(top: false, child: content)),
    );
  }

  double _heroHeight(BuildContext context, bool collapseToTitleBar) {
    final scale = MediaQuery.textScalerOf(context)
        .scale(1)
        .clamp(1.0, 2.5)
        .toDouble();
    final titleSize = Theme.of(context).textTheme.titleLarge?.fontSize ?? 22;
    if (collapseToTitleBar) {
      final titleLines = _expandedTitleLines(collapseToTitleBar, scale);
      final titleBand = (titleSize * scale * 1.35 * titleLines + 16)
          .clamp(48.0, 140.0)
          .toDouble();
      final contentHeight = 204 + (scale - 1) * 100;
      return kToolbarHeight + contentHeight + titleBand;
    }
    final titleBand = (titleSize * scale * 1.35 + 16)
        .clamp(40.0, 100.0)
        .toDouble();
    final contentHeight = 104 + (scale - 1) * 40;
    return contentHeight + titleBand;
  }
}

/// Each tab retains its own inner scroll position beneath one shared header.
class CatalogDetailTab {
  const CatalogDetailTab({
    required this.label,
    required this.scrollKey,
    required this.slivers,
  });
  final String label;
  final Key scrollKey;
  final List<Widget> slivers;
}

class _CatalogTabbedScrollView extends StatefulWidget {
  const _CatalogTabbedScrollView({
    super.key,
    required this.headerSlivers,
    required this.controller,
    required this.tabs,
    this.scrollController,
  });
  final List<Widget> headerSlivers;
  final TabController controller;
  final List<CatalogDetailTab> tabs;
  final ScrollController? scrollController;

  @override
  State<_CatalogTabbedScrollView> createState() =>
      _CatalogTabbedScrollViewState();
}

class _CatalogTabbedScrollViewState extends State<_CatalogTabbedScrollView> {
  // The hero and tab strip are separately pinned slivers. Each obstruction
  // needs its own injector so neither can cover the first inner list row.
  final _heroOverlap = SliverOverlapAbsorberHandle();
  final _tabsOverlap = SliverOverlapAbsorberHandle();

  @override
  void dispose() {
    _heroOverlap.dispose();
    _tabsOverlap.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tabBar = TabBar(
      controller: widget.controller,
      tabs: [for (final tab in widget.tabs) Tab(text: tab.label)],
    );
    return NestedScrollView(
      controller: widget.scrollController,
      headerSliverBuilder: (context, innerBoxIsScrolled) => [
        SliverOverlapAbsorber(
          handle: _heroOverlap,
          sliver: widget.headerSlivers.first,
        ),
        ...widget.headerSlivers.skip(1),
        SliverOverlapAbsorber(
          handle: _tabsOverlap,
          sliver: SliverPersistentHeader(
            pinned: true,
            delegate: _CatalogTabBarDelegate(tabBar),
          ),
        ),
      ],
      body: TabBarView(
        controller: widget.controller,
        children: [
          for (final tab in widget.tabs)
            _CatalogTabPage(
              key: ValueKey(tab.label),
              tab: tab,
              heroOverlap: _heroOverlap,
              tabsOverlap: _tabsOverlap,
            ),
        ],
      ),
    );
  }
}

class _CatalogTabPage extends StatelessWidget {
  const _CatalogTabPage({
    super.key,
    required this.tab,
    required this.heroOverlap,
    required this.tabsOverlap,
  });
  final CatalogDetailTab tab;
  final SliverOverlapAbsorberHandle heroOverlap, tabsOverlap;

  @override
  Widget build(BuildContext context) {
    // PageStorage restores the selected page. Keeping hidden inner scrollables
    // alive would attach them to the same NestedScrollView coordinator, which
    // also scrolls hidden lists whenever the visible list moves.
    return CustomScrollView(
      key: tab.scrollKey,
      slivers: [
        SliverOverlapInjector(handle: heroOverlap),
        SliverOverlapInjector(handle: tabsOverlap),
        ...tab.slivers,
      ],
    );
  }
}

class _CatalogTabBarDelegate extends SliverPersistentHeaderDelegate {
  const _CatalogTabBarDelegate(this.tabBar);
  final TabBar tabBar;
  @override
  double get minExtent => tabBar.preferredSize.height;
  @override
  double get maxExtent => minExtent;
  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) => Material(color: Theme.of(context).colorScheme.surface, child: tabBar);
  @override
  bool shouldRebuild(covariant _CatalogTabBarDelegate oldDelegate) =>
      tabBar != oldDelegate.tabBar;
}

/// Expands in normal scroll flow so prose cannot change the pinned hero's
/// extents. The content shares the scaffold's 900px desktop width constraint.
class _CatalogIntroduction extends StatefulWidget {
  const _CatalogIntroduction({super.key, required this.description});
  final String description;

  @override
  State<_CatalogIntroduction> createState() => _CatalogIntroductionState();
}

class _CatalogIntroductionState extends State<_CatalogIntroduction> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final style = (theme.textTheme.bodyMedium ?? const TextStyle()).copyWith(
      color: theme.colorScheme.onSurfaceVariant,
      height: 1.5,
    );
    return Padding(
      key: const ValueKey('catalog-introduction'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final preview = TextPainter(
            text: TextSpan(text: widget.description, style: style),
            textDirection: Directionality.of(context),
            textScaler: MediaQuery.textScalerOf(context),
            maxLines: 2,
          )..layout(maxWidth: constraints.maxWidth);
          final overflows = preview.didExceedMaxLines;
          preview.dispose();
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                widget.description,
                key: const ValueKey('catalog-introduction-text'),
                style: style,
                maxLines: _expanded ? null : 2,
                overflow: _expanded ? TextOverflow.clip : TextOverflow.ellipsis,
              ),
              if (overflows)
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  child: TextButton(
                    key: const ValueKey('catalog-introduction-toggle'),
                    onPressed: () => setState(() => _expanded = !_expanded),
                    child: Text(_expanded ? '收起' : '展开'),
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

class _CatalogHeroDelegate extends SliverPersistentHeaderDelegate {
  const _CatalogHeroDelegate({
    required this.title,
    required this.cover,
    required this.coverIcon,
    required this.subtitle,
    required this.metadata,
    required this.actions,
    required this.circularCover,
    required this.collapseToTitleBar,
    required this.showBackButton,
    required this.heroHeight,
    required this.topPadding,
  });

  final String title;
  final Uri? cover;
  final IconData coverIcon;
  final String? subtitle;
  final List<String> metadata;
  final List<Widget> actions;
  final bool circularCover;
  final bool collapseToTitleBar;
  final bool showBackButton;
  final double heroHeight;
  final double topPadding;

  @override
  double get minExtent =>
      collapseToTitleBar ? topPadding + kToolbarHeight : 0.0;

  @override
  double get maxExtent =>
      collapseToTitleBar ? topPadding + heroHeight : heroHeight;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    final range = math.max(1.0, maxExtent - minExtent);
    final collapse = (shrinkOffset / range).clamp(0.0, 1.0).toDouble();
    final currentExtent = math.max(minExtent, maxExtent - shrinkOffset);
    return _CatalogHeroHeader(
      title: title,
      cover: cover,
      coverIcon: coverIcon,
      subtitle: subtitle,
      metadata: metadata,
      actions: actions,
      circularCover: circularCover,
      collapseToTitleBar: collapseToTitleBar,
      showBackButton: showBackButton,
      topPadding: topPadding,
      maxExtent: maxExtent,
      currentExtent: currentExtent,
      collapse: collapse,
      shrinkOffset: shrinkOffset,
    );
  }

  @override
  bool shouldRebuild(covariant _CatalogHeroDelegate oldDelegate) =>
      oldDelegate.title != title ||
      oldDelegate.cover != cover ||
      oldDelegate.coverIcon != coverIcon ||
      oldDelegate.subtitle != subtitle ||
      !listEquals(oldDelegate.metadata, metadata) ||
      !listEquals(oldDelegate.actions, actions) ||
      oldDelegate.circularCover != circularCover ||
      oldDelegate.collapseToTitleBar != collapseToTitleBar ||
      oldDelegate.showBackButton != showBackButton ||
      oldDelegate.heroHeight != heroHeight ||
      oldDelegate.topPadding != topPadding;
}

class _CatalogHeroHeader extends StatelessWidget {
  const _CatalogHeroHeader({
    required this.title,
    required this.cover,
    required this.coverIcon,
    required this.subtitle,
    required this.metadata,
    required this.actions,
    required this.circularCover,
    required this.collapseToTitleBar,
    required this.showBackButton,
    required this.topPadding,
    required this.maxExtent,
    required this.currentExtent,
    required this.collapse,
    required this.shrinkOffset,
  });

  final String title;
  final Uri? cover;
  final IconData coverIcon;
  final String? subtitle;
  final List<String> metadata;
  final List<Widget> actions;
  final bool circularCover;
  final bool collapseToTitleBar;
  final bool showBackButton;
  final double topPadding;
  final double maxExtent;
  final double currentExtent;
  final double collapse;
  final double shrinkOffset;

  @override
  Widget build(BuildContext context) => ArtworkTintBuilder(
    cover: cover,
    builder: (context, image, tint) => _build(context, image, tint),
  );

  Widget _build(BuildContext context, ui.Image? image, Color tint) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final surface = theme.scaffoldBackgroundColor;
    final dark = theme.brightness == Brightness.dark;
    final scale = MediaQuery.textScalerOf(context)
        .scale(1)
        .clamp(1.0, 2.5)
        .toDouble();
    final expandedTitleStyle = (theme.textTheme.titleLarge ?? const TextStyle())
        .copyWith(fontWeight: FontWeight.w700, color: colors.onSurface);
    final collapsedTitleStyle =
        (theme.textTheme.titleMedium ?? const TextStyle()).copyWith(
          fontWeight: FontWeight.w600,
          color: colors.onSurface,
        );
    final titleStyle = TextStyle.lerp(
      expandedTitleStyle,
      collapsedTitleStyle,
      collapse,
    )!;
    final expandedTitleLines = _expandedTitleLines(collapseToTitleBar, scale);
    final collapsedTitleLines = scale > 1.15 ? 1 : 2;
    final titleLines = collapseToTitleBar && collapse > .65
        ? collapsedTitleLines
        : expandedTitleLines;
    final titleSize = expandedTitleStyle.fontSize ?? 22;
    final titleBand = collapseToTitleBar
        ? (titleSize * scale * 1.35 * expandedTitleLines + 16)
              .clamp(48.0, 140.0)
              .toDouble()
        : (titleSize * scale * 1.35 + 16).clamp(40.0, 100.0).toDouble();
    final toolbarBottom = topPadding + kToolbarHeight;
    final contentTop = collapseToTitleBar ? toolbarBottom : 0.0;
    final contentHeight = math.max(0.0, maxExtent - contentTop - titleBand);
    final contentOpacity = (1 - collapse * 1.25).clamp(0.0, 1.0).toDouble();
    final topGradient = Color.lerp(surface, tint, dark ? .34 : .30)!;
    final midGradient = Color.lerp(surface, tint, dark ? .18 : .14)!;

    Widget coverWidget(double size) {
      final radius = circularCover
          ? BorderRadius.circular(size / 2)
          : BorderRadius.circular(20);
      final placeholder = ColoredBox(
        color: Color.lerp(surface, tint, dark ? .42 : .28)!,
        child: Center(
          child: Icon(
            coverIcon,
            size: size * .42,
            color: dark ? surface : colors.primary,
          ),
        ),
      );
      return Semantics(
        image: true,
        label: '$title 封面',
        child: Container(
          width: size,
          height: size,
          decoration: BoxDecoration(
            borderRadius: radius,
            border: Border.all(
              color: colors.outlineVariant.withValues(alpha: .55),
            ),
            boxShadow: [
              BoxShadow(
                color: colors.shadow.withValues(alpha: dark ? .36 : .16),
                blurRadius: 18,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          clipBehavior: Clip.antiAlias,
          child: image == null
              ? placeholder
              : RawImage(
                  image: image,
                  fit: BoxFit.cover,
                  filterQuality: FilterQuality.medium,
                ),
        ),
      );
    }

    final titleWidget = CustomSingleChildLayout(
      delegate: _CollapsingTitleLayout(
        collapse: collapse,
        collapseToTitleBar: collapseToTitleBar,
        expandedLeft: 16,
        expandedBottom: 12,
        collapsedLeft: showBackButton ? 56 : 16,
        topPadding: topPadding,
        toolbarHeight: kToolbarHeight,
      ),
      child: Text(
        title,
        maxLines: titleLines,
        overflow: TextOverflow.ellipsis,
        style: titleStyle,
      ),
    );

    return SizedBox(
      height: currentExtent,
      child: ClipRect(
        child: OverflowBox(
          alignment: Alignment.topCenter,
          minHeight: maxExtent,
          maxHeight: maxExtent,
          child: SizedBox(
            height: maxExtent,
            child: Stack(
              fit: StackFit.expand,
              children: [
                DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [topGradient, midGradient, surface],
                      stops: const [0, .58, 1],
                    ),
                  ),
                ),
                if (contentHeight > 0)
                  Positioned(
                    top: contentTop,
                    left: 0,
                    right: 0,
                    height: contentHeight,
                    child: Transform.translate(
                      offset: Offset(0, -shrinkOffset),
                      child: IgnorePointer(
                        ignoring: contentOpacity == 0,
                        child: ExcludeSemantics(
                          excluding: contentOpacity == 0,
                          child: Opacity(
                            opacity: contentOpacity,
                            child: _CatalogHeroContent(
                              cover: coverWidget,
                              subtitle: subtitle,
                              metadata: metadata,
                              actions: actions,
                              theme: theme,
                              colors: colors,
                              contentHeight: contentHeight,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                Positioned.fill(
                  child: IgnorePointer(
                    child: ColoredBox(
                      color: surface.withValues(alpha: collapse),
                    ),
                  ),
                ),
                if (collapseToTitleBar)
                  Positioned(
                    top: topPadding,
                    left: 0,
                    height: kToolbarHeight,
                    child: SizedBox(
                      width: 56,
                      child: showBackButton
                          ? const Center(child: BackButton())
                          : null,
                    ),
                  ),
                if (collapseToTitleBar)
                  Positioned(
                    top: currentExtent - 1,
                    left: 0,
                    right: 0,
                    height: 1,
                    child: ColoredBox(
                      color: colors.outlineVariant.withValues(
                        alpha: collapse * .7,
                      ),
                    ),
                  ),
                Positioned.fill(child: titleWidget),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _CatalogHeroContent extends StatelessWidget {
  const _CatalogHeroContent({
    required this.cover,
    required this.subtitle,
    required this.metadata,
    required this.actions,
    required this.theme,
    required this.colors,
    required this.contentHeight,
  });

  final Widget Function(double size) cover;
  final String? subtitle;
  final List<String> metadata;
  final List<Widget> actions;
  final ThemeData theme;
  final ColorScheme colors;
  final double contentHeight;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: OverflowBox(
      alignment: Alignment.center,
      minHeight: 0,
      maxHeight: double.infinity,
      child: LayoutBuilder(
        builder: (context, constraints) {
          final coverSize = math
              .min(contentHeight * .76, constraints.maxWidth * .30)
              .clamp(56.0, 132.0)
              .toDouble();
          final meta = metadata.where((value) => value.isNotEmpty).join(' · ');
          final hasSubtitle = subtitle != null && subtitle!.trim().isNotEmpty;
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 16, 6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    cover(coverSize),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (meta.isNotEmpty)
                            Text(
                              meta,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.labelMedium?.copyWith(
                                color: colors.onSurfaceVariant,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          if (meta.isNotEmpty && hasSubtitle)
                            const SizedBox(height: 4),
                          if (hasSubtitle)
                            Text(
                              subtitle!,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: theme.textTheme.bodyMedium?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
                if (actions.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Wrap(spacing: 8, runSpacing: 6, children: actions),
                ],
              ],
            ),
          );
        },
      ),
    ),
  );
}

int _expandedTitleLines(bool collapseToTitleBar, double scale) =>
    collapseToTitleBar && scale <= 1.5 ? 2 : 1;

class _CollapsingTitleLayout extends SingleChildLayoutDelegate {
  const _CollapsingTitleLayout({
    required this.collapse,
    required this.collapseToTitleBar,
    required this.expandedLeft,
    required this.expandedBottom,
    required this.collapsedLeft,
    required this.topPadding,
    required this.toolbarHeight,
  });

  final double collapse;
  final bool collapseToTitleBar;
  final double expandedLeft;
  final double expandedBottom;
  final double collapsedLeft;
  final double topPadding;
  final double toolbarHeight;

  double _lerp(double start, double end, double t) => start + (end - start) * t;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final left = collapseToTitleBar
        ? _lerp(expandedLeft, collapsedLeft, collapse)
        : expandedLeft;
    return BoxConstraints(
      maxWidth: math.max(0.0, constraints.maxWidth - left - 16),
    );
  }

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    if (!collapseToTitleBar) {
      final expandedTop = math.max(
        0.0,
        size.height - expandedBottom - childSize.height,
      );
      return Offset(
        expandedLeft,
        _lerp(expandedTop, -childSize.height, collapse),
      );
    }
    final left = _lerp(expandedLeft, collapsedLeft, collapse);
    final expandedTop = math.max(
      0.0,
      size.height - expandedBottom - childSize.height,
    );
    final collapsedTop = topPadding + (toolbarHeight - childSize.height) / 2;
    return Offset(left, _lerp(expandedTop, collapsedTop, collapse));
  }

  @override
  bool shouldRelayout(covariant _CollapsingTitleLayout oldDelegate) =>
      oldDelegate.collapse != collapse ||
      oldDelegate.collapseToTitleBar != collapseToTitleBar ||
      oldDelegate.expandedLeft != expandedLeft ||
      oldDelegate.expandedBottom != expandedBottom ||
      oldDelegate.collapsedLeft != collapsedLeft ||
      oldDelegate.topPadding != topPadding ||
      oldDelegate.toolbarHeight != toolbarHeight;
}
