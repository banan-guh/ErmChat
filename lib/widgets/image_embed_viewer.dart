import 'dart:typed_data';

import 'package:flutter/material.dart';
import '../l10n/l10n.dart';
import 'design_tokens.dart';

/// The physical pixel size of [logical], or null when the box cannot decode
/// to a size. Embeds pass this to `cacheWidth`/`cacheHeight` so a photo lands
/// in the image cache at the size it is drawn, not its native resolution.
int? embedDecodePixels(BuildContext context, double logical) {
  final px = (logical * MediaQuery.devicePixelRatioOf(context)).round();
  return px > 0 && px.isFinite ? px : null;
}

/// Full-screen viewer for an expanded chat image embed. Pass the preview's
/// [bytes] to open without a second fetch.
Future<void> showImageEmbedViewer(
  BuildContext context,
  String url, {
  Uint8List? bytes,
}) {
  return showGeneralDialog(
    context: context,
    barrierDismissible: true,
    barrierLabel: context.l10n.dismissImage,
    barrierColor: Colors.black.withValues(alpha: 0.8),
    transitionDuration: Motion.fast,
    pageBuilder: (_, _, _) => _ImageEmbedViewer(url: url, bytes: bytes),
    transitionBuilder: (_, animation, _, child) =>
        FadeTransition(opacity: animation, child: child),
  );
}

class _ImageEmbedViewer extends StatefulWidget {
  const _ImageEmbedViewer({required this.url, this.bytes});

  final String url;
  final Uint8List? bytes;

  @override
  State<_ImageEmbedViewer> createState() => _ImageEmbedViewerState();
}

class _ImageEmbedViewerState extends State<_ImageEmbedViewer>
    with SingleTickerProviderStateMixin {
  /// Pixels dragged down. Resets on release unless past the dismiss line.
  double _drag = 0;

  /// Snap-back driver for under-threshold releases.
  late final AnimationController _snapBack = AnimationController(
    vsync: this,
    duration: Motion.fast,
  );
  late final CurvedAnimation _snapCurve = CurvedAnimation(
    parent: _snapBack,
    curve: Motion.enter,
  );
  double _snapFrom = 0;

  @override
  void initState() {
    super.initState();
    _snapBack.addListener(() {
      if (!mounted) return;
      setState(() => _drag = _snapFrom * (1 - _snapCurve.value));
    });
  }

  @override
  void dispose() {
    _snapCurve.dispose();
    _snapBack.dispose();
    super.dispose();
  }

  void _onDragUpdate(DragUpdateDetails details) {
    _snapBack.stop();
    setState(() {
      _drag = (_drag + details.delta.dy).clamp(0.0, double.infinity);
    });
  }

  void _onDragEnd(DragEndDetails details) {
    // Pop at once: the route fade covers the exit, so the scrim never lingers.
    if (_drag > 120 || (details.primaryVelocity ?? 0) > 500) {
      Navigator.of(context).pop();
      return;
    }
    _snapFrom = _drag;
    _snapBack.forward(from: 0);
  }

  @override
  Widget build(BuildContext context) {
    final height = MediaQuery.sizeOf(context).height;
    final opacity = (1 - _drag / (height * 0.6)).clamp(0.0, 1.0);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      // The opaque detector covers the route barrier, so a scrim tap pops here.
      onTap: () => Navigator.of(context).pop(),
      onVerticalDragUpdate: _onDragUpdate,
      onVerticalDragEnd: _onDragEnd,
      child: Opacity(
        opacity: opacity,
        child: Transform.translate(
          offset: Offset(0, _drag),
          child: Stack(
            children: [
              const SizedBox.expand(),
              Center(
                child: Padding(
                  padding: const EdgeInsets.all(24),
                  child: LayoutBuilder(
                    builder: (context, constraints) {
                      // Decode to the screen box: the full-size photo would
                      // otherwise hold its native resolution in the cache.
                      final bytes = widget.bytes;
                      final width = embedDecodePixels(
                        context,
                        constraints.maxWidth,
                      );
                      final height = embedDecodePixels(
                        context,
                        constraints.maxHeight,
                      );
                      return bytes == null
                          ? Image.network(
                              widget.url,
                              fit: BoxFit.contain,
                              cacheWidth: width,
                              cacheHeight: height,
                              errorBuilder: (_, _, _) => const Icon(
                                Icons.broken_image,
                                size: 48,
                                color: Colors.white70,
                              ),
                            )
                          : Image.memory(
                              bytes,
                              fit: BoxFit.contain,
                              cacheWidth: width,
                              cacheHeight: height,
                              errorBuilder: (_, _, _) => const Icon(
                                Icons.broken_image,
                                size: 48,
                                color: Colors.white70,
                              ),
                            );
                    },
                  ),
                ),
              ),
              SafeArea(
                child: Align(
                  alignment: Alignment.topRight,
                  child: Padding(
                    padding: const EdgeInsets.all(8),
                    child: Container(
                      decoration: const BoxDecoration(
                        color: Colors.black45,
                        shape: BoxShape.circle,
                      ),
                      child: IconButton(
                        icon: const Icon(Icons.close, color: Colors.white),
                        tooltip: context.l10n.close,
                        onPressed: () => Navigator.of(context).pop(),
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
