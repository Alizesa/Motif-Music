import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../online/application/online_playback_controller.dart';

/// A single removable playback notice, independent of the shared SnackBar
/// queue (which may already contain unrelated feedback from the current page).
final class PlaybackErrorNotice {
  OverlayEntry? _entry;
  Timer? _timeout;
  String? _lastError;
  int _revision = 0;

  void sync(BuildContext context, OnlinePlaybackController playback) {
    final error = playback.isLoading ? null : playback.error;
    if (_lastError == error) return;
    _lastError = error;
    final revision = ++_revision;
    _remove();
    if (error == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      bool current() =>
          context.mounted && revision == _revision && playback.error == error;
      if (!current()) return;
      final overlay = Overlay.maybeOf(context, rootOverlay: true);
      if (overlay == null) return;
      final entry = OverlayEntry(
        builder: (context) {
          final colors = Theme.of(context).colorScheme;
          return Positioned(
            top: 0,
            left: 0,
            right: 0,
            child: SafeArea(
              bottom: false,
              minimum: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Align(
                alignment: Alignment.topCenter,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 560),
                  child: Semantics(
                    container: true,
                    liveRegion: true,
                    child: Material(
                      color: colors.errorContainer,
                      borderRadius: BorderRadius.circular(16),
                      elevation: 4,
                      child: Padding(
                        padding: const EdgeInsetsDirectional.only(
                          start: 16,
                          end: 4,
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                error,
                                style: TextStyle(
                                  color: colors.onErrorContainer,
                                ),
                              ),
                            ),
                            if (playback.canRetry)
                              TextButton(
                                onPressed: () {
                                  if (current() &&
                                      _entry != null &&
                                      playback.canRetry) {
                                    unawaited(playback.retry());
                                  }
                                },
                                child: const Text('重试'),
                              ),
                            IconButton(
                              tooltip: '关闭提示',
                              onPressed: () {
                                if (current()) _remove();
                              },
                              icon: const Icon(Icons.close_rounded),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          );
        },
      );
      overlay.insert(entry);
      _entry = entry;
      _timeout = Timer(const Duration(seconds: 6), _remove);
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void _remove() {
    _timeout?.cancel();
    _timeout = null;
    _entry?.remove();
    _entry?.dispose();
    _entry = null;
  }

  void dispose() {
    _revision++;
    _remove();
  }
}
