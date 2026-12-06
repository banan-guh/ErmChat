import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:cached_network_image/cached_network_image.dart';
import '../color_utils.dart';
import '../l10n/l10n.dart';
import '../models/twitch_message.dart';
import 'seven_tv_paint_service.dart';
import '../util/constants.dart';
import '../util/log.dart';
import '../util/timestamp_formatter.dart';
import 'design_tokens.dart';
import 'emote_text.dart';
import 'image_embed_preview.dart';
import 'painted_username_text.dart';
import 'row_gate.dart';

class ChatMessageTile extends StatefulWidget {
  final TwitchMessage message;
  final String channel;
  final Color surface;
  final double textScale;
  final FontWeight fontWeight;
  final List<WidgetSpan> Function(
    String channel,
    TwitchMessage msg, {
    double badgeScale,
  })
  buildBadgeSpans;
  final List<InlineSpan> Function(
    TwitchMessage msg,
    String channel,
    Color surface, {
    bool colored,
    double textScale,
    void Function(String url)? onImageTap,
  })
  buildMessageSpans;

  /// Whether [buildMessageSpans] returned the shared cached list, so the tile
  /// does not own (or dispose) it.
  final bool Function(TwitchMessage msg, List<InlineSpan> spans) bodyIsCached;
  final List<InlineSpan> Function(TwitchMessage msg, double textScale)?
  systemBodyBuilder;

  /// Given the tile's own context, which stays alive after a cached tile is
  /// remounted under a new page.
  final void Function(BuildContext context, String login, String? userId)?
  onTapUser;

  /// Double tap on the name zone, given the tile's own context. Null keeps
  /// single taps instant.
  final void Function(BuildContext context)? onDoubleTapUser;

  /// Long press on the name zone, given the tile's own context. Null leaves
  /// the row's long press to the menu.
  final void Function(BuildContext context)? onLongPressUser;

  /// Given the tile's own context, for the same reason as [onTapUser].
  final void Function(BuildContext context)? onLongPress;

  /// Double tap anywhere on the row, given the tile's own context.
  final void Function(BuildContext context)? onDoubleTap;

  /// Single tap anywhere on the row, with the row's ripple.
  final VoidCallback? onTap;
  final Widget? replyIndicator;
  final bool showTimestamp;
  final String timestampFormat;
  final bool checkeredMessages;

  /// Highlight opacity from settings slider (0-1). 1.0 = fully opaque.
  final double highlightOpacity;
  final bool lineSeparator;
  final bool isAlternateBackground;
  final String sharedChatMode;

  /// Prefixes each row with its source channel (mentions inbox).
  final bool showChannel;

  /// Off in the mentions tab so deleted rows stay readable.
  final bool fadeDeleted;

  /// 7TV name paints for usernames when non-null and toggle is on.
  final SevenTvPaintService? paintService;

  /// Image embeds (off by default). Icon taps toggle previews below the text.
  final bool showImages;

  /// Preview max height at textScale 1.0. Loads only when expanded.
  final double imageHeight;

  /// Whitelist entries for image-link detection. Same input the span path
  /// uses, so icons and the preview column agree on fractured links.
  final List<String>? linkWhitelist;

  /// Hosts that serve raw images without an extension.
  final List<String>? imageHosts;

  /// Rows folded under this one; 1 is a normal row.
  final int repeatCount;

  /// A summary of several rows, so it carries no sender identity.
  final bool isSummary;

  const ChatMessageTile({
    super.key,
    required this.message,
    required this.channel,
    required this.surface,
    required this.textScale,
    this.fontWeight = FontWeight.w400,
    required this.buildBadgeSpans,
    required this.buildMessageSpans,
    required this.bodyIsCached,
    this.systemBodyBuilder,
    this.onTapUser,
    this.onDoubleTapUser,
    this.onLongPressUser,
    this.onLongPress,
    this.onDoubleTap,
    this.onTap,
    this.replyIndicator,
    this.showTimestamp = true,
    this.timestampFormat = kDefaultTimestampFormat,
    this.checkeredMessages = false,
    this.highlightOpacity = 0.6,
    this.lineSeparator = false,
    this.isAlternateBackground = false,
    this.fadeDeleted = true,
    this.sharedChatMode = 'spotlight',
    this.showChannel = false,
    this.paintService,
    this.showImages = kImageEmbedEnabledDefault,
    this.imageHeight = kImageEmbedHeightDefault,
    this.linkWhitelist,
    this.imageHosts,
    this.repeatCount = 1,
    this.isSummary = false,
  });

  @override
  State<ChatMessageTile> createState() => _ChatMessageTileState();
}

class _ChatMessageTileState extends State<ChatMessageTile> {
  DateTime? _lastTap;

  // The name zone is hit-tested on the row, not a span recognizer, so it can
  // reach past the glyphs: everything left of the name (timestamp, badges),
  // the name, and a margin around it. The paragraph is looked up only on a
  // tap, through the context of the Builder around it.
  BuildContext? _paragraphContext;
  // Plain-text offset where the name (and its separator) ends; null for
  // system rows, which have no name.
  int? _nameEnd;
  // Holds a name tap for the double-tap window when double tap is wired.
  // Shared by every tile: a tap on another name replaces the pending one,
  // so two quick taps on different names open one panel, not two.
  static Timer? _nameTapTimer;
  static _ChatMessageTileState? _nameTapTile;

  static const _nameSlopX = 12.0;
  static const _nameSlopY = 6.0;

  /// Fresh link/email span lists built for this tile only. Cached span lists
  /// are shared across tiles and hold no recognizers, so only tracked lists
  /// are disposed here (on replace and on tile dispose).
  List<InlineSpan>? _ownedBodySpans;

  void _disposeSpans(List<InlineSpan>? spans) {
    if (spans == null) return;
    for (final span in spans) {
      if (span is TextSpan) {
        span.recognizer?.dispose();
        if (span.children != null) _disposeSpans(span.children!);
      }
    }
  }

  void _trackBodySpans(List<InlineSpan> spans, bool shared) {
    if (identical(spans, _ownedBodySpans)) return;
    _disposeSpans(_ownedBodySpans);
    _ownedBodySpans = shared ? null : spans;
  }

  /// The folded-row count. The summary row owns the tap, so this stays plain.
  WidgetSpan _repeatChip(BuildContext context, double s) {
    final scheme = Theme.of(context).colorScheme;
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Padding(
        padding: EdgeInsets.only(left: 6 * s),
        child: Container(
          constraints: BoxConstraints(minWidth: 30 * s),
          padding: EdgeInsets.symmetric(horizontal: 5 * s, vertical: 1 * s),
          decoration: BoxDecoration(
            color: scheme.secondaryContainer,
            borderRadius: BorderRadius.circular(Radii.small),
          ),
          child: Text(
            'x${widget.repeatCount}',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: 11 * s,
              fontWeight: FontWeight.w600,
              color: scheme.onSecondaryContainer,
            ),
          ),
        ),
      ),
    );
  }

  /// Expanded image previews by message and URL, newest last. Outside the
  /// tile, so a row rebuilt by new chat keeps its preview open. Capped,
  /// never persisted. A row that leaves the viewport drops its own entries.
  static final _expandedEmbeds = <String>{};
  static const _maxExpandedEmbeds = 200;

  String _embedKey(String url) =>
      '${widget.message.messageId ?? identityHashCode(widget.message)}\n$url';

  /// Image links this row offered on its last build, so a row parked outside
  /// the viewport knows which embeds to drop.
  List<String> _embedUrls = const [];

  /// The gate's visibility signals, when the tile sits in a list.
  ValueListenable<bool>? _rowVisible;
  ValueListenable<bool>? _rowRetained;

  static const _doubleTapThreshold = Duration(milliseconds: 200);

  bool _hitsName(Offset globalPosition) {
    final end = _nameEnd;
    if (end == null || end == 0) return false;
    final ctx = _paragraphContext;
    final paragraph = ctx != null && ctx.mounted
        ? ctx.findRenderObject()
        : null;
    if (paragraph is! RenderParagraph || !paragraph.hasSize) return false;
    final boxes = paragraph.getBoxesForSelection(
      TextSelection(baseOffset: 0, extentOffset: end),
    );
    if (boxes.isEmpty) return false;
    var zone = boxes.first.toRect();
    for (final box in boxes.skip(1)) {
      zone = zone.expandToInclude(box.toRect());
    }
    zone = Rect.fromLTRB(
      double.negativeInfinity,
      zone.top - _nameSlopY,
      zone.right + _nameSlopX,
      zone.bottom + _nameSlopY,
    );
    return zone.contains(paragraph.globalToLocal(globalPosition));
  }

  /// Set when a tap landed on the name, so the row's `onTap` that follows the
  /// same gesture is skipped.
  bool _nameTapped = false;

  /// Where the current pointer went down. A long press has no position of
  /// its own, so this is what the name zone is checked against.
  Offset? _lastPointerDown;

  void _handleTapUp(TapUpDetails details) {
    final onTapUser = widget.onTapUser;
    _nameTapped = false;
    if (onTapUser != null && _hitsName(details.globalPosition)) {
      _nameTapped = true;
      final msg = widget.message;
      void open() => onTapUser(context, msg.login, msg.userId);
      final onDoubleTapUser = widget.onDoubleTapUser;
      if (onDoubleTapUser == null) {
        open();
      } else if (_nameTapTile == this && (_nameTapTimer?.isActive ?? false)) {
        _nameTapTimer!.cancel();
        onDoubleTapUser(context);
      } else {
        _nameTapTimer?.cancel();
        _nameTapTile = this;
        _nameTapTimer = Timer(_doubleTapThreshold, open);
      }
      return;
    }
    _handleTap();
  }

  void _handleTap() {
    if (widget.onDoubleTap == null) return;
    final now = DateTime.now();
    if (_lastTap != null && now.difference(_lastTap!) < _doubleTapThreshold) {
      _lastTap = null;
      widget.onDoubleTap!(context);
    } else {
      _lastTap = now;
    }
  }

  /// The sender's paint notifier while paints are on. The tile rebuilds when
  /// a paint lands late, so unpainted names stay plain TextSpans.
  ValueNotifier<SevenTvPaint?>? _paintNotifier;

  @override
  void initState() {
    super.initState();
    _updatePaintNotifier();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final gate = RowVisibility.maybeOf(context);
    final retained = gate?.retained;
    if (identical(retained, _rowRetained)) return;
    _rowRetained?.removeListener(_onRowRetention);
    _rowRetained = retained?..addListener(_onRowRetention);
    _rowVisible = gate?.visible;
  }

  @override
  void didUpdateWidget(ChatMessageTile oldWidget) {
    super.didUpdateWidget(oldWidget);
    _updatePaintNotifier();
  }

  void _updatePaintNotifier() {
    final service = widget.paintService;
    final userId = widget.message.userId;
    final next = service == null || userId == null || widget.message.isSystem
        ? null
        : service.lookupNotifier(userId);
    if (identical(next, _paintNotifier)) return;
    _paintNotifier?.removeListener(_onPaintChanged);
    _paintNotifier = next?..addListener(_onPaintChanged);
  }

  void _onPaintChanged() {
    setState(() {});
  }

  /// The sender's resolved paint, or null when paints are off or it has
  /// nothing to draw. A paint with no layers still casts its shadows.
  SevenTvPaint? _currentPaint() {
    final notifier = _paintNotifier;
    if (notifier == null) return null;
    final paint =
        notifier.value ?? widget.paintService!.lookup(widget.message.userId);
    if (paint == null || (paint.layers.isEmpty && paint.shadows.isEmpty)) {
      return null;
    }
    return paint;
  }

  void _toggleEmbed(String url) {
    setState(() {
      final key = _embedKey(url);
      if (_expandedEmbeds.remove(key)) return;
      _expandedEmbeds.add(key);
      if (_expandedEmbeds.length > _maxExpandedEmbeds) {
        _expandedEmbeds.remove(_expandedEmbeds.first);
      }
    });
  }

  /// Drops this row's open embeds once it is far enough outside the viewport,
  /// so their bytes and decoded pixels do not stay alive behind the screen.
  void _onRowRetention() {
    if (_rowRetained?.value ?? true) return;
    _dropEmbeds();
  }

  /// Drops this row's open embeds. [notify] is false from dispose, where a
  /// rebuild cannot run and `setState` would assert on a defunct element.
  void _dropEmbeds({bool notify = true}) {
    var dropped = false;
    for (final url in _embedUrls) {
      dropped = _expandedEmbeds.remove(_embedKey(url)) || dropped;
      ImageEmbedPreview.forget(url);
    }
    if (dropped && notify && mounted) setState(() {});
  }

  /// One collapsed-by-default preview. Built only when expanded, so no
  /// bytes load until the user taps the icon next to the link. Direct load
  /// on purpose: arbitrary hosts cannot go through the emote disk cap, and
  /// GIFs here animate regardless of the animate_gifs freeze.
  Widget _embedPreview(String url, double s) {
    return Padding(
      padding: const EdgeInsets.only(left: 8, right: 8, top: 2, bottom: 4),
      child: Align(
        alignment: Alignment.centerLeft,
        child: ImageEmbedPreview(
          // A different URL needs fresh state, not the old bytes.
          key: ValueKey(url),
          url: url,
          maxWidth: 300 * s,
          maxHeight: widget.imageHeight * s,
        ),
      ),
    );
  }

  @override
  void dispose() {
    _paintNotifier?.removeListener(_onPaintChanged);
    _paintNotifier = null;
    _rowRetained?.removeListener(_onRowRetention);
    _rowRetained = null;
    // Disposed while the gate still reported the row visible means a rebuild,
    // which keeps its preview open. Offscreen, it drops its embeds.
    if (!(_rowVisible?.value ?? true)) _dropEmbeds(notify: false);
    _rowVisible = null;
    _disposeSpans(_ownedBodySpans);
    _ownedBodySpans = null;
    if (_nameTapTile == this) {
      _nameTapTimer?.cancel();
      _nameTapTile = null;
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final msg = widget.message;
    final s = widget.textScale;
    final ts = widget.showTimestamp
        ? formatTimestamp(msg.timestamp, widget.timestampFormat)
        : '';

    final List<InlineSpan> children;
    final String semanticsLabel;
    final int? nameEnd;
    final bool deleted;
    // Image preview URLs for the embed column below the text.
    List<String> embedUrls = const [];

    if (msg.isSystem) {
      (children, semanticsLabel, nameEnd, deleted) = _systemBody(context, s);
    } else {
      (children, semanticsLabel, nameEnd, deleted, embedUrls) = _chatBody(
        theme,
        s,
        ts,
      );
    }
    _embedUrls = embedUrls;

    final tsStyle = TextStyle(
      fontSize: 14 * s,
      color: theme.colorScheme.onSurfaceVariant,
      decoration: TextDecoration.none,
      // Tabular digits make a padded timestamp column an exact width.
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    final bodyTextStyle = TextStyle(
      fontSize: 14 * s,
      fontWeight: widget.fontWeight,
      color: msg.isSystem
          ? theme.colorScheme.onSurfaceVariant
          : theme.colorScheme.onSurface,
      decoration: TextDecoration.none,
    );

    // Timestamp as one span: padded to the format's longest output plus a
    // trailing gap, so usernames start at the same pixel and the timestamp
    // never crowds them. Avoids a nested Text and its own paragraph.
    final tsSpan = ts.isEmpty
        ? null
        : TextSpan(
            text: '${ts.padLeft(timestampMaxLength(widget.timestampFormat))} ',
            style: tsStyle,
          );

    // Hit-testing side effect: publishes where the name ends in the row's
    // plain text, for [_hitsName]. Called before the row is built, so a tap
    // that lands during the same frame reads this frame's zone.
    _publishNameEnd(nameEnd, tsSpan);

    Widget child = Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
      child: Builder(
        builder: (context) {
          _paragraphContext = context;
          return Text.rich(
            TextSpan(children: [?tsSpan, ...children], style: bodyTextStyle),
          );
        },
      ),
    );

    final expanded = [
      for (final url in embedUrls)
        if (_expandedEmbeds.contains(_embedKey(url))) url,
    ];
    if (expanded.isNotEmpty) {
      child = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [child, for (final url in expanded) _embedPreview(url, s)],
      );
    }

    final rowColor = _rowColor(theme);
    final fade = _rowFade(deleted);
    if (widget.replyIndicator != null) {
      child = Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [widget.replyIndicator!, child],
      );
    }
    // Fades the reply header with its row, so the tap ripple underneath shows
    // at one strength across both.
    if (fade < 1) child = fadeOver(child, rowColor, fade);

    if (widget.lineSeparator) {
      child = Container(
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: theme.colorScheme.outlineVariant,
              width: 1,
            ),
          ),
        ),
        child: child,
      );
    }

    VoidCallback? rowLongPress;
    if (widget.onLongPressUser == null) {
      rowLongPress = widget.onLongPress == null
          ? null
          : () => widget.onLongPress!(context);
    } else {
      rowLongPress = () {
        final down = _lastPointerDown;
        if (down != null && _hitsName(down)) {
          widget.onLongPressUser!(context);
          return;
        }
        widget.onLongPress?.call(context);
      };
    }

    if (widget.onLongPress != null ||
        widget.onLongPressUser != null ||
        widget.onDoubleTap != null ||
        widget.onTap != null ||
        widget.onTapUser != null) {
      child = InkWell(
        onTapUp: _handleTapUp,
        onTap: () {
          if (_nameTapped) {
            _nameTapped = false;
            return;
          }
          widget.onTap?.call();
        },
        onLongPress: rowLongPress,
        // The menu it opens fires Haptics, which owns the buzz.
        enableFeedback: false,
        child: child,
      );
      if (widget.onLongPressUser != null) {
        child = Listener(
          onPointerDown: (event) => _lastPointerDown = event.position,
          child: child,
        );
      }
    }

    // Transparency skips the canvas Material's implicit animations; the
    // ColoredBox paints the row and ripples still draw above it.
    child = ColoredBox(
      color: rowColor,
      child: Material(type: MaterialType.transparency, child: child),
    );

    // Semantics are only built when a screen reader is active: the per-row
    // node is pure cost otherwise, and the label is still there when needed.
    if (SemanticsBinding.instance.semanticsEnabled) {
      child = Semantics(
        label: semanticsLabel,
        excludeSemantics: true,
        child: child,
      );
    }

    return child;
  }

  /// A system row's body: the host's system builder (or plain text at the same
  /// size and weight), plus a PubSub redemption header's reward image, cost and
  /// bolder text. System rows have no name zone, so the offset is null, and
  /// they never carry the deleted flag.
  (List<InlineSpan>, String, int?, bool) _systemBody(
    BuildContext context,
    double s,
  ) {
    final msg = widget.message;
    final base = widget.systemBodyBuilder != null
        ? widget.systemBodyBuilder!(msg, s)
        // Fallback: plain text at the same size/weight as the real path.
        : <InlineSpan>[
            TextSpan(
              text: msg.text,
              style: TextStyle(
                fontSize: 14 * s,
                fontStyle: FontStyle.normal,
                decoration: TextDecoration.none,
              ),
            ),
          ];
    _trackBodySpans(base, false);
    // PubSub redemption headers: the reward image, then the cost, like
    // DankChat. A missing or broken image falls back to a points glyph.
    final redemptionImage = msg.redemptionImageUrl;
    final points = msg.redemptionPoints;
    final size = 18.0 * s;
    final glyph = Icon(Icons.toll_outlined, size: 14 * s);
    final image = redemptionImage != null && redemptionImage.isNotEmpty
        ? CachedNetworkImage(
            imageUrl: redemptionImage,
            width: size,
            height: size,
            fit: BoxFit.contain,
            fadeInDuration: Duration.zero,
            placeholder: (_, _) => SizedBox(width: size, height: size),
            errorWidget: (_, failedUrl, error) {
              logDebug('Redemption image load failed: $failedUrl - $error');
              return points != null ? glyph : SizedBox(width: size);
            },
          )
        : null;
    final body = <InlineSpan>[
      ...base,
      if (image != null || points != null)
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Padding(
            padding: const EdgeInsets.only(left: 4, right: 2),
            child: image ?? glyph,
          ),
        ),
      if (points != null)
        TextSpan(
          text: '$points',
          style: TextStyle(fontSize: 14 * s),
        ),
    ];
    // Redemption headers read a touch bolder than other system rows.
    final children = (msg.messageId?.startsWith('redemp:') ?? false)
        ? <InlineSpan>[
            TextSpan(
              style: const TextStyle(fontWeight: FontWeight.w500),
              children: body,
            ),
          ]
        : body;
    final label = points == null
        ? msg.text
        : '${msg.text} ${context.l10n.pointsValue(points)}';
    return (children, label, null, false);
  }

  /// A chat row's body: the source-channel prefix (mentions), badges, the
  /// username span (painted, solid or plain) and the message spans, plus the
  /// image links the embed column may open. Also returns the plain-text offset
  /// where the name ends, for [_hitsName].
  (List<InlineSpan>, String, int?, bool, List<String>) _chatBody(
    ThemeData theme,
    double s,
    String ts,
  ) {
    final msg = widget.message;
    final summary = widget.isSummary;
    final badges = summary
        ? const <WidgetSpan>[]
        : widget.buildBadgeSpans(widget.channel, msg, badgeScale: s);
    final InlineSpan? channelSpan = !summary && widget.showChannel
        ? TextSpan(
            text: '#${widget.channel} ',
            style: TextStyle(
              fontSize: 14 * s,
              fontWeight: FontWeight.w500,
              color: theme.colorScheme.onSurfaceVariant,
              decoration: TextDecoration.none,
            ),
          )
        : null;
    InlineSpan? usernameSpan;
    if (!summary) {
      final name = msg.formattedUsername;
      final suffix = msg.isAction ? ' ' : ': ';
      final nameStyle = TextStyle(
        fontSize: 14 * s,
        fontWeight: widget.fontWeight.value > 500
            ? widget.fontWeight
            : FontWeight.w500,
        decoration: TextDecoration.none,
      );
      final usernameColor = parseColor(msg.color, background: widget.surface);
      final paint = _currentPaint();
      final solid = paint?.solidColor;
      final painted = paint != null && solid == null;
      // The suffix rides the name span, so the colon takes the paint. The
      // name color shows through unfilled fill pixels.
      final baseColor = usernameColor ?? theme.colorScheme.onSurface;
      final nameColor = solid == null
          ? usernameColor
          : Color.alphaBlend(solid, baseColor);
      final shadows = paint == null
          ? const <Shadow>[]
          : paintTextShadows(paint);
      usernameSpan = !painted
          // Unpainted and solid names stay in the row's own paragraph.
          ? TextSpan(
              text: '$name$suffix',
              style: nameStyle.copyWith(
                color: nameColor,
                shadows: shadows.isEmpty ? null : shadows,
              ),
            )
          : WidgetSpan(
              alignment: PlaceholderAlignment.middle,
              child: PaintedUsernameText(
                service: widget.paintService!,
                paint: paint,
                text: '$name$suffix',
                baseStyle: nameStyle,
                fallbackColor:
                    paint.fallbackColor ??
                    usernameColor ??
                    const Color(0xFF808080),
                baseColor: baseColor,
              ),
            );
    }

    var embedUrls = const <String>[];
    if (widget.showImages) {
      embedUrls = collectImageEmbedUrls(
        msg.text,
        linkWhitelist: widget.linkWhitelist,
        imageHosts: widget.imageHosts,
      );
    }
    // Only rows with an image link take the tile-bound tap, which skips
    // the shared span cache; every other row stays cached.
    final bodySpans = widget.buildMessageSpans(
      msg,
      widget.channel,
      widget.surface,
      colored: !summary && msg.isAction,
      textScale: s,
      onImageTap: embedUrls.isEmpty ? null : _toggleEmbed,
    );
    _trackBodySpans(bodySpans, widget.bodyIsCached(msg, bodySpans));
    final children = <InlineSpan>[
      ?channelSpan,
      ...badges,
      ?usernameSpan,
      ...bodySpans,
    ];
    if (widget.repeatCount > 1) {
      children.add(_repeatChip(context, s));
    }
    final nameEnd = summary
        ? null
        : [
            ?channelSpan,
            ...badges,
            ?usernameSpan,
          ].fold<int>(0, (n, span) => n + span.toPlainText().length);
    final channelLabel = !summary && widget.showChannel
        ? '#${widget.channel} '
        : '';
    final label = summary
        ? '$ts ${msg.text} ${context.l10n.repeatedMessages(widget.repeatCount)}'
        : msg.isHighlighted
        ? 'Mention: $ts $channelLabel${msg.formattedUsername}: ${msg.text}'
        : '$ts $channelLabel${msg.formattedUsername}: ${msg.text}';
    return (children, label, nameEnd, msg.deleted, embedUrls);
  }

  /// Publishes the plain-text offset where the name (and its separator) ends,
  /// which [_hitsName] uses to map a tap to the name zone. The timestamp span
  /// comes first in the row's paragraph, so its padded length shifts the
  /// offset. Null for system rows, which have no name.
  void _publishNameEnd(int? nameEnd, InlineSpan? tsSpan) {
    _nameEnd = nameEnd == null
        ? null
        : nameEnd + (tsSpan?.toPlainText().length ?? 0);
  }

  /// One tint per row, never a blend of several: a highlight rule's color,
  /// else an announcement's accent, else the first-message green. A checkered
  /// alternate row then gets its stripe. Ripples draw above it.
  Color _rowColor(ThemeData theme) {
    final msg = widget.message;
    var rowColor = widget.surface;
    final highlight = msg.highlight;
    if (highlight != null && highlight.tinted) {
      rowColor = highlightRowColor(
        highlight,
        rowColor,
        opacity: widget.highlightOpacity,
      );
    } else if (msg.systemAccent != null) {
      rowColor = accentRowColor(
        msg.systemAccent!,
        rowColor,
        widget.highlightOpacity,
      );
    } else if (msg.isFirstMessage) {
      final tint = matchTintContrast(
        Colors.green,
        rowColor,
        highlightAnchor(widget.surface),
      );
      rowColor = Color.alphaBlend(
        tint.withValues(alpha: widget.highlightOpacity),
        rowColor,
      );
    }
    if (widget.checkeredMessages && widget.isAlternateBackground) {
      // Alternating row: inverseSurface at ~12% alpha (dankchat style).
      rowColor = Color.alphaBlend(
        theme.colorScheme.inverseSurface.withValues(alpha: 0.12),
        rowColor,
      );
    }
    return rowColor;
  }

  /// The row's opacity: deleted rows fade, backfill stays lighter so catch-up
  /// messages stay distinct, and shared-chat fade mode dims foreign messages on
  /// top of either.
  double _rowFade(bool deleted) {
    final msg = widget.message;
    var fade = 1.0;
    if (deleted) {
      if (widget.fadeDeleted) fade = 0.35;
    } else if (msg.isBackfill) {
      // Backfill: less faded than deletion so catch-up messages stay distinct.
      fade = 0.5;
    }
    // Shared-chat fade mode: dim foreign messages.
    if (widget.sharedChatMode == 'fade' &&
        msg.sourceBroadcasterId != null &&
        !msg.isSystem) {
      fade *= 0.55;
    }
    return fade;
  }
}

/// Fades [child] toward the opaque [background] beneath it. Over an opaque
/// backdrop this matches `Opacity(opacity: opacity)` pixel for pixel, but
/// draws one rect instead of an offscreen layer per frame (text blocks the
/// engine's opacity peephole).
Widget fadeOver(Widget child, Color background, double opacity) {
  return DecoratedBox(
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(color: background.withValues(alpha: 1 - opacity)),
    child: child,
  );
}
