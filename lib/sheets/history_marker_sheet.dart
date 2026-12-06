import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../widgets/sheet_action_row.dart';

/// Bottom sheet for a tapped history marker or day: [title] over the actions
/// for a stream row ([stream] true) or a day. [vod] resolves the stream's
/// video on demand, null when it has none; [onWatchVod] opens it. [kept] is
/// whether the day is kept past retention; [onKeep] sets it. [onJumpToStart]
/// scrolls an ended stream back to its first row. [onOpenStreamMap] opens
/// the calendar on the stream's day, [onOpenInStreams] the streams page on
/// the stream.
Future<void> showHistoryMarkerSheet(
  BuildContext context, {
  required String title,
  required bool stream,
  Future<String?>? vod,
  ValueChanged<String>? onWatchVod,
  VoidCallback? onJumpToStart,
  VoidCallback? onOpenStreamMap,
  VoidCallback? onOpenInStreams,
  bool? kept,
  ValueChanged<bool>? onKeep,
}) {
  return showModalBottomSheet<void>(
    context: context,
    builder: (ctx) {
      final l10n = ctx.l10n;
      return SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
              child: Text(title, style: Theme.of(ctx).textTheme.titleMedium),
            ),
            if (stream) ...[
              if (onJumpToStart != null)
                SheetMenuTile(
                  icon: Icons.vertical_align_top,
                  label: l10n.historyJumpToStart,
                  onTap: onJumpToStart,
                ),
              if (vod != null && onWatchVod != null)
                FutureBuilder<String?>(
                  future: vod,
                  builder: (_, snap) {
                    final id = snap.data;
                    return SheetMenuTile(
                      icon: Icons.play_circle_outline,
                      label: l10n.historyWatchVod,
                      onTap: id == null ? null : () => onWatchVod(id),
                      subtitle:
                          snap.connectionState == ConnectionState.done &&
                              id == null
                          ? l10n.historyNoVod
                          : null,
                    );
                  },
                ),
              if (onOpenStreamMap != null)
                SheetMenuTile(
                  icon: Icons.calendar_month_outlined,
                  label: l10n.historyOpenStreamMap,
                  onTap: onOpenStreamMap,
                ),
              if (onOpenInStreams != null)
                SheetMenuTile(
                  icon: Icons.video_library_outlined,
                  label: l10n.historyShowInStreams,
                  onTap: onOpenInStreams,
                ),
            ],
            if (kept != null && onKeep != null)
              SheetMenuTile(
                icon: kept
                    ? Icons.bookmark_remove_outlined
                    : Icons.bookmark_border,
                label: kept ? l10n.historyUnkeepDay : l10n.historyKeepDay,
                onTap: () => onKeep(!kept),
              ),
          ],
        ),
      );
    },
  );
}
