import 'dart:async';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../artwork_tint.dart';

/// Displays and samples the same frame. The builder borrows the image.
class ArtworkTintBuilder extends StatefulWidget {
  const ArtworkTintBuilder({
    super.key,
    required this.cover,
    required this.builder,
  });

  final Uri? cover;
  final Widget Function(BuildContext context, ui.Image? image, Color tint)
  builder;

  @override
  State<ArtworkTintBuilder> createState() => _ArtworkTintBuilderState();
}

class _ArtworkTintBuilderState extends State<ArtworkTintBuilder> {
  ImageStream? _stream;
  ImageStreamListener? _listener;
  int _generation = 0;
  ImageInfo? _cover;
  Color _tint = artworkMint;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(ArtworkTintBuilder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.cover == oldWidget.cover) return;
    _generation++;
    _detach();
    _cover?.dispose();
    _cover = null;
    _tint = artworkMint;
    _load();
  }

  void _load() {
    final uri = widget.cover;
    if (uri == null) return;
    _stream = ResizeImage(
      NetworkImage(uri.toString()),
      width: 300,
    ).resolve(ImageConfiguration.empty);
    final generation = _generation;
    final listener = ImageStreamListener(
      (info, _) {
        _detach();
        unawaited(_show(info, generation));
      },
      onError: (_, _) => _detach(),
      reportErrors: false,
    );
    _listener = listener;
    _stream!.addListener(listener);
  }

  void _detach() {
    final stream = _stream;
    final listener = _listener;
    if (stream != null && listener != null) stream.removeListener(listener);
    _stream = null;
    _listener = null;
  }

  Future<void> _show(ImageInfo info, int generation) async {
    Color tint;
    try {
      tint = await sampleArtworkTint(info.image);
    } catch (_) {
      // The cover can still be painted when pixel readback fails.
      tint = artworkMint;
    }
    if (!mounted || generation != _generation) {
      info.dispose();
      return;
    }
    setState(() {
      _cover?.dispose();
      _cover = info;
      _tint = tint;
    });
  }

  @override
  void dispose() {
    _detach();
    _cover?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      widget.builder(context, _cover?.image, _tint);
}
