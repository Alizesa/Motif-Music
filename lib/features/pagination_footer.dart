import 'package:material_ui/material_ui.dart';

/// Use as the last row of a lazy list. It enters the viewport's cache just
/// before the end is visible, including when a short page leaves space.
class PaginationFooter extends StatelessWidget {
  const PaginationFooter({
    super.key,
    required this.hasMore,
    required this.loading,
    required this.onLoad,
    this.error,
    this.retryLabel = '重试',
    this.endLabel = '已经到底了',
  });

  final bool hasMore, loading;
  final VoidCallback? onLoad;
  final String? error;
  final String retryLabel, endLabel;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    if (hasMore &&
        !loading &&
        error == null &&
        onLoad != null &&
        ModalRoute.isCurrentOf(context) != false) {
      // Updating the list during layout is unsafe. Drop callbacks from rows
      // that were replaced (e.g. a new search) or scrolled out of the cache.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted && identical(context.widget, this)) onLoad!();
      });
    }
    final Widget child;
    if (error case final message?) {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            message,
            textAlign: TextAlign.center,
            style: TextStyle(color: theme.colorScheme.error),
          ),
          TextButton(
            onPressed: loading ? null : onLoad,
            child: Text(retryLabel),
          ),
        ],
      );
    } else if (loading || hasMore) {
      child = const SizedBox.square(
        dimension: 20,
        child: CircularProgressIndicator(
          strokeWidth: 2,
          semanticsLabel: '正在加载',
        ),
      );
    } else {
      child = Text(endLabel, style: theme.textTheme.bodySmall);
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Center(child: child),
    );
  }
}
