import 'package:material_ui/material_ui.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../l10n/l10n.dart';
import '../models/twitch_badge.dart';
import '../widgets/badge_image.dart';

/// Bottom sheet for a long-pressed badge: the art, its name, how it is
/// earned, and the type when Twitch ships no description. Full width and one
/// fixed height keep the sheet the same shape for every badge.
Future<void> showBadgeSheet(
  BuildContext context, {
  required String url,
  required String title,
  String? description,
  CardBadgeKind kind = CardBadgeKind.twitch,
  bool circular = false,
}) {
  return showModalBottomSheet<void>(
    context: context,
    useSafeArea: true,
    // The default sheet constraints wrap the panel in an Align, which loosens
    // the width and lets a short title shrink the panel. A tight full width
    // keeps every badge's sheet the same shape.
    constraints: const BoxConstraints(minWidth: double.infinity),
    builder: (ctx) {
      final theme = Theme.of(ctx);
      final l10n = ctx.l10n;
      final body = description?.trim();
      final bodyLower = body?.toLowerCase();
      final titleLower = title.trim().toLowerCase();
      final kindLabel = switch (kind) {
        CardBadgeKind.thirdParty => l10n.badgeThirdParty,
        CardBadgeKind.sharedChat => l10n.badgeSharedChat,
        CardBadgeKind.twitch => null,
      };
      final kindLower = kindLabel?.toLowerCase();
      // A line that repeats the title or the body says nothing new.
      final showKind = kindLower != null && kindLower != titleLower && kindLower != bodyLower;
      final showBody = bodyLower != null && bodyLower.isNotEmpty && bodyLower != titleLower;
      return SizedBox(
        height: _sheetHeight,
        child: Padding(
          padding: const EdgeInsets.fromLTRB(24, 24, 24, 24),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _art(url, circular: circular),
              const SizedBox(height: 16),
              Text(title, style: theme.textTheme.titleMedium, textAlign: TextAlign.center),
              if (showKind) ...[
                const SizedBox(height: 4),
                Text(
                  kindLabel!,
                  style: theme.textTheme.labelMedium?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  textAlign: TextAlign.center,
                ),
              ],
              if (showBody) ...[
                const SizedBox(height: 12),
                Flexible(
                  child: SingleChildScrollView(
                    child: Text(body!, style: theme.textTheme.bodyMedium, textAlign: TextAlign.center),
                  ),
                ),
              ],
            ],
          ),
        ),
      );
    },
  );
}

Widget _art(String url, {required bool circular}) {
  final isSvg = Uri.tryParse(url)?.path.endsWith('.svg') ?? false;
  final Widget image = isSvg
      ? SvgPicture.network(
          url,
          width: _artSize,
          height: _artSize,
          placeholderBuilder: (_) => const SizedBox(width: _artSize, height: _artSize),
        )
      : BadgeImage(url: url, size: _artSize, circular: false);
  return circular ? ClipOval(child: image) : image;
}

/// The largest art Twitch publishes: 4x the 18px chip badge.
const _artSize = 72.0;

/// Every badge sheet is this tall, so the panel never jumps between badges.
const _sheetHeight = 300.0;
