// The phone's bottom tabs.
//
// Encore's own bar rather than Material's NavigationBar, whose "name of the open tab only" setting lifts that one
// icon above its neighbours and which marks the open tab with a block behind its icon: here every icon sits on one
// line in every setting, the open tab's icon is simply coloured in (no block behind it), each icon's parts move
// when it's tapped (ui/tab_icons.dart draws them), and the bar is as low as its contents allow.
import 'package:flutter/services.dart' show HapticFeedback;
import 'package:material_ui/material_ui.dart';

import '../core/appearance.dart';
import '../core/settings.dart';
import 'tab_icons.dart';

/// One of the bottom tabs, as core/appearance.dart lists them (navDestinations).
typedef TabDestination = ({Icon icon, String label, TabMotion motion, String path, Icon selectedIcon});

class EncoreTabBar extends StatelessWidget {
  const EncoreTabBar({
    super.key,
    required this.tabs,
    required this.selected,
    required this.onSelected,
    required this.labels,
    this.color,
  });

  final List<TabDestination> tabs;
  final int selected;
  final ValueChanged<int> onSelected;

  /// Names under every icon, under the open tab's only, or none (Settings → Appearance → Tab names).
  final NavLabels labels;

  /// What the bar is drawn on: the page's colour unless given.
  final Color? color;

  /// The box a tab's icon sits in. Nothing is drawn in it but the icon, except the mark that shows where a
  /// keyboard or a pointer is.
  static const tile = Size(56, 30);
  static const _edge = 6.0; // above the icon's box and below the name
  static const _gap = 2.0; // between the icon's box and the name

  /// How long a tapped icon's move takes.
  static const moveTime = Duration(milliseconds: 820);
  static const _nameSize = 11.0;
  static const _nameLine = 14.0;

  /// Names follow the text size, but only so far (as Material's own bars do): a bar is not a paragraph.
  static TextScaler scalerOf(BuildContext context) => MediaQuery.textScalerOf(context).clamp(maxScaleFactor: 1.3);

  /// How tall the bar is (without the system's gesture area under it).
  static double heightOf(BuildContext context, NavLabels labels) => labels == NavLabels.never
      ? 52
      : _edge + tile.height + _gap + scalerOf(context).scale(_nameSize) * _nameLine / _nameSize + _edge;

  static TextStyle _nameStyle(ThemeData theme, {required bool selected, double size = _nameSize}) =>
      (theme.textTheme.labelSmall ?? const TextStyle()).copyWith(
        fontSize: size,
        height: _nameLine / _nameSize,
        letterSpacing: 0.1,
        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
        color: selected ? theme.colorScheme.onSurface : theme.colorScheme.onSurfaceVariant,
      );

  /// The size every name is written at: the standard one, or smaller where the longest name wouldn't fit its tab
  /// (five tabs on a narrow phone with large text). One size for all, so the row of names stays even.
  double _nameSizeFor(BuildContext context, double tabWidth) {
    if (labels == NavLabels.never) return _nameSize;
    final theme = Theme.of(context);
    var widest = 0.0;
    for (final tab in tabs) {
      final p = TextPainter(
        text: TextSpan(text: tab.label, style: _nameStyle(theme, selected: true)),
        textDirection: TextDirection.ltr,
        textScaler: scalerOf(context),
        maxLines: 1,
      )..layout();
      if (p.width > widest) widest = p.width;
      p.dispose();
    }
    final room = tabWidth - 4;
    return widest <= room || widest == 0 ? _nameSize : _nameSize * room / widest;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final height = heightOf(context, labels);
    return Material(
      color: color ?? cs.surface,
      child: SafeArea(
        top: false,
        child: SizedBox(
          height: height,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 8),
            child: LayoutBuilder(
              builder: (context, box) {
                final nameSize = _nameSizeFor(context, box.maxWidth / tabs.length);
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < tabs.length; i++)
                      Expanded(
                        child: _Tab(
                          tab: tabs[i],
                          index: i,
                          count: tabs.length,
                          selected: i == selected,
                          labels: labels,
                          height: height,
                          nameSize: nameSize,
                          onTap: () {
                            if (i != selected) HapticFeedback.selectionClick();
                            onSelected(i);
                          },
                        ),
                      ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}

class _Tab extends StatefulWidget {
  const _Tab({
    required this.tab,
    required this.index,
    required this.count,
    required this.selected,
    required this.labels,
    required this.height,
    required this.nameSize,
    required this.onTap,
  });
  final TabDestination tab;
  final int index, count;
  final bool selected;
  final NavLabels labels;
  final double height, nameSize;
  final VoidCallback onTap;

  @override
  State<_Tab> createState() => _TabState();
}

class _TabState extends State<_Tab> with SingleTickerProviderStateMixin {
  /// The icon's move, played from the start at every tap.
  late final _move = AnimationController(vsync: this, duration: EncoreTabBar.moveTime);

  /// A finger is on the tab: the icon gives a little until it lifts.
  var _down = false;

  @override
  void dispose() {
    _move.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tab = widget.tab, selected = widget.selected, labels = widget.labels, height = widget.height;
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final look = AppLook.of(context);
    final still = MediaQuery.disableAnimationsOf(context);
    final time = still ? Duration.zero : const Duration(milliseconds: 220);
    final named = labels != NavLabels.never;
    const tile = EncoreTabBar.tile;
    final top = named ? EncoreTabBar._edge : (height - tile.height) / 2;
    // the mark for a keyboard or a pointer: a rounded rectangle like every other control (never a pill), its
    // corners following Appearance → Corners (and stopping short of half its height, where the roundest
    // corners would make a pill of it)
    final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(look.r(10).clamp(0, tile.height / 2 - 3)));
    final nameStyle = EncoreTabBar._nameStyle(theme, selected: selected, size: widget.nameSize);
    return Semantics(
      container: true,
      button: true,
      selected: selected,
      label:
          '${tab.label}\n'
          '${MaterialLocalizations.of(context).tabLabel(tabIndex: widget.index + 1, tabCount: widget.count)}',
      child: Tooltip(
        message: tab.label,
        excludeFromSemantics: true,
        // above the bar, clear of the finger (and of the mini player's buttons)
        preferBelow: false,
        verticalOffset: height / 2 + 4,
        child: _TileInk(
          top: top,
          customBorder: shape,
          // a tap is answered by the icon itself (it gives, then makes its move): nothing lights up behind it.
          // Only a keyboard's or a pointer's place is marked.
          splashFactory: NoSplash.splashFactory,
          overlayColor: WidgetStateProperty.resolveWith(
            (s) => s.contains(WidgetState.pressed)
                ? Colors.transparent
                : s.contains(WidgetState.hovered) || s.contains(WidgetState.focused)
                ? cs.onSurface.withValues(alpha: 0.08)
                : null,
          ),
          onHighlightChanged: (down) {
            if (down != _down) setState(() => _down = down);
          },
          onTap: () {
            if (!still) _move.forward(from: 0);
            widget.onTap();
          },
          child: ExcludeSemantics(
            child: Column(
              children: [
                SizedBox(height: top),
                SizedBox.fromSize(
                  size: tile,
                  child: Center(
                    // a finger on it: the icon gives a little
                    child: AnimatedScale(
                      scale: _down && !still ? 0.86 : 1,
                      duration: const Duration(milliseconds: 110),
                      curve: Curves.easeOut,
                      // the open tab's icon is the same picture coloured in: the outline fills as the tab opens
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(end: selected ? 1 : 0),
                        duration: still ? Duration.zero : const Duration(milliseconds: 200),
                        curve: Curves.easeOut,
                        builder: (_, open, _) => AnimatedBuilder(
                          animation: _move,
                          builder: (_, _) => TabIcon(
                            tab: tab,
                            open: open,
                            move: _move.isAnimating ? _move.value : 0,
                            color: Color.lerp(cs.onSurfaceVariant, cs.primary, open)!,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
                if (named) ...[
                  const SizedBox(height: EncoreTabBar._gap),
                  // "open tab only": the others keep the room, so no icon moves when the tab changes
                  AnimatedOpacity(
                    opacity: labels == NavLabels.always || selected ? 1 : 0,
                    duration: time,
                    child: Text(
                      tab.label,
                      maxLines: 1,
                      softWrap: false,
                      overflow: TextOverflow.clip,
                      textScaler: EncoreTabBar.scalerOf(context),
                      style: nameStyle,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The whole tab takes the tap; the mark for a keyboard or a pointer stays inside the icon's box.
class _TileInk extends InkResponse {
  const _TileInk({
    required this.top,
    super.customBorder,
    super.overlayColor,
    super.splashFactory,
    super.onHighlightChanged,
    super.onTap,
    super.child,
  }) : super(containedInkWell: true, highlightColor: Colors.transparent);

  final double top;

  @override
  RectCallback? getRectCallback(RenderBox referenceBox) =>
      () => Rect.fromLTWH(
        (referenceBox.size.width - EncoreTabBar.tile.width) / 2,
        top,
        EncoreTabBar.tile.width,
        EncoreTabBar.tile.height,
      );
}
