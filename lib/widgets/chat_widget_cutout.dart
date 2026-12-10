import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import '../eventsub/decode/events.dart';
import '../l10n/l10n.dart';
import '../services/emote_manager.dart';
import 'chat_widget_cards.dart';
import 'chat_widget_metrics.dart';
import 'design_tokens.dart';
import 'seven_tv_paint_service.dart';

const double _bottomGap = 6;

/// Cutout for chat widget cards (pin, poll, prediction, hype train). Each sizes to
/// content up to [maxHeight], then scrolls; several share a pager whose height follows the swipe.
class ChatWidgetCutout extends StatefulWidget {
  const ChatWidgetCutout({
    super.key,
    required this.pages,
    required this.ids,
    required this.heights,
    required this.controller,
    required this.onMinimize,
    this.room = double.infinity,
  });

  static const double maxHeight = 220;

  /// Height left below the cards' top; they never run past it.
  final double room;

  final List<Widget> pages;

  /// Identity per page, parallel to [pages], keying [heights].
  final List<Object> ids;

  /// Each card's natural height, kept by the caller so a rebuilt cutout opens at the right size.
  final Map<Object, double> heights;
  final PageController controller;
  final VoidCallback onMinimize;

  @override
  State<ChatWidgetCutout> createState() => _ChatWidgetCutoutState();
}

class _ChatWidgetCutoutState extends State<ChatWidgetCutout> {
  Shader? _fadeShaderCache;
  double? _fadeShaderHeight;

  double get _cap => (widget.room - _bottomGap).clamp(0.0, ChatWidgetCutout.maxHeight).toDouble();

  double? _heightAt(int index) {
    final ids = widget.ids;
    return index >= 0 && index < ids.length ? widget.heights[ids[index]] : null;
  }

  void _report(int index, double height) {
    if (_heightAt(index) == height) return;
    final id = widget.ids[index];
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.heights[id] != height) {
        setState(() => widget.heights[id] = height);
      }
    });
  }

  /// The pager's position; its initial page until one view is attached.
  double get _page {
    final c = widget.controller;
    if (c.positions.length != 1) return c.initialPage.toDouble();
    return c.page ?? c.initialPage.toDouble();
  }

  // Blends the two visible pages' heights by swipe progress; unmeasured pages borrow a neighbor's.
  double? _pagerHeight() {
    final page = _page;
    final i = page.floor();
    final a = _heightAt(i) ?? _heightAt(i + 1);
    final b = _heightAt(i + 1) ?? a;
    if (a == null || b == null) return null;
    final h = a + (b - a) * (page - i);
    return h.clamp(0, _cap).toDouble();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final pages = widget.pages;
    final minimize = Positioned(
      top: chatWidgetInset,
      right: chatWidgetControlRight,
      child: IconButton(
        icon: const Icon(Icons.keyboard_arrow_down, size: 20),
        tooltip: context.l10n.minimize,
        style: chatWidgetControlStyle,
        onPressed: widget.onMinimize,
      ),
    );
    if (pages.length == 1) {
      return Stack(
        children: [
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: _cap),
            child: _fadeIfClipped(
              (_heightAt(0) ?? 0) > _cap,
              SingleChildScrollView(
                child: _MeasureSize(onSize: (size) => _report(0, size.height), child: pages.single),
              ),
            ),
          ),
          minimize,
        ],
      );
    }
    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, child) {
        final height = _pagerHeight();
        // Keep the same box while measuring, so the pager keeps position when height arrives.
        return SizedBox(
          height: height ?? _cap,
          child: Visibility(
            visible: height != null,
            maintainState: true,
            maintainAnimation: true,
            maintainSize: true,
            maintainInteractivity: true,
            maintainFocusability: true,
            child: child!,
          ),
        );
      },
      child: Stack(
        children: [
          PageView.builder(
            controller: widget.controller,
            itemCount: pages.length,
            itemBuilder: (context, index) => RepaintBoundary(
              child: _fadeIfClipped(
                (_heightAt(index) ?? 0) > _cap,
                SingleChildScrollView(
                  child: _MeasureSize(onSize: (size) => _report(index, size.height), child: pages[index]),
                ),
              ),
            ),
          ),
          minimize,
          Positioned(
            left: 0,
            right: 0,
            bottom: 4,
            child: AnimatedBuilder(
              animation: widget.controller,
              builder: (context, _) {
                final current = _page.round();
                return Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    for (var i = 0; i < pages.length; i++)
                      AnimatedContainer(
                        duration: Motion.fast,
                        width: i == current ? 14 : 6,
                        height: 6,
                        margin: const EdgeInsets.symmetric(horizontal: 2),
                        decoration: BoxDecoration(
                          color: i == current ? theme.colorScheme.primary : theme.colorScheme.outlineVariant,
                          borderRadius: BorderRadius.circular(Radii.small),
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  // The fade shader only depends on the card's capped height, so one entry covers the visible pages.
  Shader _fadeShader(Rect rect) {
    final height = rect.height;
    final cached = _fadeShaderCache;
    if (cached != null && _fadeShaderHeight == height) return cached;
    final shader = LinearGradient(
      begin: Alignment.topCenter,
      end: Alignment.bottomCenter,
      colors: const [Colors.black, Colors.black, Colors.transparent],
      stops: [0, 1 - 28 / height.clamp(28, double.infinity), 1],
    ).createShader(rect);
    _fadeShaderCache = shader;
    _fadeShaderHeight = height;
    return shader;
  }

  /// Fades the bottom of a capped card, so content past it reads as scrollable, not missing padding.
  Widget _fadeIfClipped(bool clipped, Widget child) {
    if (!clipped) return child;
    return ShaderMask(blendMode: BlendMode.dstIn, shaderCallback: _fadeShader, child: child);
  }
}

/// Reports its child's laid-out size.
class _MeasureSize extends SingleChildRenderObjectWidget {
  const _MeasureSize({required this.onSize, required super.child});

  final ValueChanged<Size> onSize;

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderMeasureSize(onSize);

  @override
  void updateRenderObject(BuildContext context, _RenderMeasureSize render) => render.onSize = onSize;
}

class _RenderMeasureSize extends RenderProxyBox {
  _RenderMeasureSize(this.onSize);

  ValueChanged<Size> onSize;

  @override
  void performLayout() {
    super.performLayout();
    onSize(size);
  }
}

/// The cards' opaque rounded backing in the chrome's tone, without the island's outline;
/// one InkWell owns the whole press.
Widget _cardSurface(BuildContext context, {required VoidCallback onTap, required Widget child}) {
  final theme = Theme.of(context);
  return Material(
    // The top bar's color, so the cards read as part of the chrome.
    color: theme.colorScheme.surfaceContainer,
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(Radii.medium)),
    clipBehavior: Clip.antiAlias,
    child: InkWell(onTap: onTap, child: child),
  );
}

/// The one press target for expanded cards and the minimized bar; staying mounted keeps
/// a tap's ripple across the swap.
class ChatWidgetSurface extends StatelessWidget {
  const ChatWidgetSurface({
    super.key,
    required this.minimized,
    required this.onTap,
    required this.bar,
    required this.cards,
  });

  final bool minimized;
  final VoidCallback onTap;
  final Widget bar;
  final Widget cards;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: _bottomGap),
    child: _cardSurface(context, onTap: onTap, child: minimized ? bar : cards),
  );
}

/// Collapsed cutout: one row previewing the showing card (pin message, or [icon] and [label])
/// plus a restore button; any tap restores.
class ChatWidgetMinimizedBar extends StatelessWidget {
  const ChatWidgetMinimizedBar({
    super.key,
    required this.label,
    required this.icon,
    required this.onRestore,
    this.pin,
    this.emotes,
    this.paints,
  });

  /// Paints the pin sender's name; null leaves it plain.
  final SevenTvPaintService? paints;

  /// The trigger plus its inset above and below, so it sits centered.
  static const double height = chatWidgetInset + chatWidgetControlSize + chatWidgetInset;

  final String Function(AppLocalizations) label;
  final IconData icon;
  final VoidCallback onRestore;
  final PinnedMessageEvent? pin;
  final EmoteLookupSource? emotes;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SizedBox(
      height: height,
      child: Row(
        children: [
          const SizedBox(width: 12),
          Icon(
            pin == null ? icon : Icons.push_pin_outlined,
            size: 16,
            color: pin == null ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: switch (pin) {
              final pin? => PinnedMessageText(
                event: pin,
                emotes: emotes,
                paints: paints,
                style: theme.textTheme.bodyMedium,
                maxLines: 1,
              ),
              null => Text(
                label(context.l10n),
                style: theme.textTheme.labelMedium,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            },
          ),
          IconButton(
            icon: const Icon(Icons.keyboard_arrow_up, size: 20),
            tooltip: context.l10n.restore,
            style: chatWidgetControlStyle,
            onPressed: onRestore,
          ),
          const SizedBox(width: chatWidgetControlRight),
        ],
      ),
    );
  }
}
