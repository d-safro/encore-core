import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/appearance.dart';
import '../../core/platform.dart';
import '../../core/settings.dart';
import '../actions.dart';
import '../widgets.dart';
import '../sheets.dart';

const accentChoices = [
  0xFF6750A4, 0xFF4355B9, 0xFF0061A4, 0xFF006A6A, 0xFF006E1C, 0xFF386A20, //
  0xFF5D5F00, 0xFF8B5000, 0xFFA0410D, 0xFFB3261E, 0xFF984061, 0xFF7D5260,
];

/// What a screen reader calls them, in the same order.
const _accentNames = [
  'Purple', 'Indigo', 'Blue', 'Teal', 'Green', 'Moss green', //
  'Olive', 'Brown', 'Rust', 'Red', 'Raspberry', 'Mauve',
];

const homeSectionNames = {
  'yourMixes': 'Repertoire · Your mixes',
  'newest': 'Recently added',
  'frequent': 'Most played',
  'starred': 'Liked albums',
  'random': 'Something different',
  'highest': 'Top rated',
  'playlists': 'Playlists',
};

/// Settings → Appearance: a look (a bundle of options) to start from, then each option on its own.
/// Everything applies straight away.
class AppearanceScreen extends ConsumerWidget {
  const AppearanceScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final s = ref.watch(settingsProvider);
    final n = ref.read(settingsProvider.notifier);
    void set(String k, Object v) => n.update({k: v});
    final look = lookOf(s);

    Widget choice<T>(IconData icon, String title, Map<T, String> options, T selected, void Function(T) onChanged) =>
        ListTile(
          leading: Icon(icon),
          title: Text(title),
          subtitle: Padding(
            padding: const EdgeInsets.only(top: 6),
            child: DesktopWidth(
              child: SegmentedButton<T>(
                showSelectedIcon: false,
                style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.padded), // 48 dp to touch (compact was 40)
                segments: [for (final e in options.entries) ButtonSegment(value: e.key, label: OneLine(e.value))],
                selected: {selected},
                onSelectionChanged: (v) => onChanged(v.first),
              ),
            ),
          ),
        );

    Future<void> reset() async {
      if (await confirm(
        context,
        'Reset to default?',
        'Colours, text, shapes, Home, the player and the tabs go back to how Encore comes.',
        ok: 'Reset',
      )) {
        n.update(appearanceDefaults());
      }
    }

    return Scaffold(
      appBar: AppBar(
        title: const Text('Appearance'),
        actions: [
          // a narrow phone, or large text: the words left the page's title as "Ap…", so there it's an icon
          if (MediaQuery.sizeOf(context).width / MediaQuery.textScalerOf(context).scale(1) < 330)
            IconButton(tooltip: 'Reset to default', icon: const Icon(Icons.restart_alt_rounded), onPressed: reset)
          else
            TextButton(onPressed: reset, child: const Text('Reset to default')),
        ],
      ),
      body: OptionsList(
        bottom: 24,
        children: [
          SectionTitle(
            'Look',
            subtitle: look == null
                ? 'Custom: you changed options below'
                : (isDesktop ? look.desktopDescription : look.description),
          ),
          SizedBox(
            // the drawing, its frame, and the name under it at the phone's text size
            height: isDesktop
                ? LookPreview.deskHeight + 52
                : LookPreview.height + 32 + MediaQuery.textScalerOf(context).scale(20),
            child: ListView(
              scrollDirection: Axis.horizontal,
              // the first drawing's frame starts at the page's margin; on a phone the fourth look peeks in from the
              // right, so it's clear there are more to scroll to (three filled the width exactly)
              padding: EdgeInsets.symmetric(horizontal: isDesktop ? 12 : 10),
              children: [
                for (final l in Look.values)
                  _LookCard(look: l, settings: s, selected: look == l, onTap: () => n.update(l.changes)),
              ],
            ),
          ),

          const SectionTitle('Colours'),
          choice(
            Icons.dark_mode_outlined,
            'Theme',
            const {AppTheme.dark: 'Dark', AppTheme.light: 'Light', AppTheme.system: 'System'},
            s.appTheme,
            (v) => set('appTheme', v.name),
          ),
          ListTile(
            leading: const Icon(Icons.palette_outlined),
            title: const Text('Colours from'),
            subtitle: Padding(
              padding: const EdgeInsets.only(top: 6),
              child: DesktopWidth(
                child: SegmentedButton<ThemeSource>(
                  showSelectedIcon: false,
                  style: const ButtonStyle(tapTargetSize: MaterialTapTargetSize.padded), // 48 dp to touch (compact was 40)
                  segments: const [
                    ButtonSegment(value: ThemeSource.wallpaper, label: Text('Wallpaper')),
                    ButtonSegment(value: ThemeSource.albumArt, label: Text('Album art')),
                    ButtonSegment(value: ThemeSource.fixed, label: Text('Pick')),
                  ],
                  selected: {s.themeSource},
                  onSelectionChanged: (v) => set('themeSource', v.first.name),
                ),
              ),
            ),
          ),
          if (s.themeSource == ThemeSource.fixed)
            Padding(
              // the circles 10 apart, with the room between them theirs to touch
              padding: const EdgeInsets.fromLTRB(67, 0, 11, 3),
              child: Wrap(
                children: [
                  for (final (i, c) in accentChoices.indexed)
                    Semantics(
                      button: true,
                      selected: s.accentColor == c,
                      label: _accentNames[i],
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () => set('accentColor', c),
                        child: Padding(
                          padding: const EdgeInsets.all(5),
                          child: CircleAvatar(
                            radius: 18,
                            backgroundColor: Color(c),
                            child: s.accentColor == c ? const Icon(Icons.check, color: Colors.white) : null,
                          ),
                        ),
                      ),
                    ),
                ],
              ),
            ),
          SwitchListTile(
            secondary: const Icon(Icons.brightness_2_outlined),
            title: const Text('Pure black'),
            subtitle: Text(s.appTheme == AppTheme.light
                ? 'For the dark theme'
                : 'Black backgrounds in the dark theme${isDesktop ? '' : ' (saves battery on OLED screens)'}'),
            value: s.pureBlack,
            onChanged: s.appTheme == AppTheme.light ? null : (v) => set('pureBlack', v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.contrast),
            title: const Text('High contrast'),
            subtitle: const Text('Brighter grey text and clearer edges'),
            value: s.highContrast,
            onChanged: (v) => set('highContrast', v),
          ),

          const SectionTitle('Text'),
          choice(
            Icons.font_download_outlined,
            'Typeface',
            {'inter': 'Inter', 'system': isDesktop ? 'System' : 'Phone\'s'},
            s.fontFamily,
            (v) => set('fontFamily', v),
          ),
          ListTile(
            leading: const Icon(Icons.format_size_rounded),
            title: Text('Text size: ${(s.textScale * 100).round()}%'),
            subtitle: Slider(
              value: s.textScale,
              min: 0.85,
              max: 1.3,
              divisions: 9,
              label: '${(s.textScale * 100).round()}%',
              onChanged: (v) => set('textScale', double.parse(v.toStringAsFixed(2))),
            ),
          ),

          const SectionTitle('Shapes and spacing'),
          choice(
            Icons.rounded_corner_rounded,
            'Corners',
            const {Corners.square: 'Square', Corners.small: 'Small', Corners.soft: 'Soft', Corners.round: 'Round'},
            s.corners,
            (v) => set('corners', v.name),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.density_medium_rounded),
            title: const Text('Compact'),
            subtitle: const Text('Tighter rows and buttons, more on screen'),
            value: s.compact,
            onChanged: (v) => set('compact', v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.motion_photos_off_outlined),
            title: const Text('Reduce animations'),
            subtitle: Text(isDesktop
                ? 'No sliding pages, colour fades or smooth scrolling. On by itself when the computer\'s '
                    'animations are turned off'
                : 'No sliding pages, colour fades or smooth scrolling. On by itself when the phone\'s '
                    '"Remove animations" is on'),
            value: s.reduceMotion,
            onChanged: (v) => set('reduceMotion', v),
          ),

          const SectionTitle('Albums'),
          choice(
            Icons.grid_view_rounded,
            'Library albums as',
            const {true: 'Grid', false: 'List'},
            s.albumGrid,
            (v) => set('albumGrid', v),
          ),
          choice(
            Icons.photo_size_select_large_rounded,
            'Card size',
            const {CardSize.small: 'Small', CardSize.medium: 'Medium', CardSize.large: 'Large'},
            s.cardSize,
            (v) => set('cardSize', v.name),
          ),

          const SectionTitle('Home'),
          ListTile(
            leading: const Icon(Icons.dashboard_customize_outlined),
            title: const Text('Sections'),
            subtitle: Text(s.homeSections.map((k) => homeSectionNames[k] ?? k).join(', ')),
            onTap: () => _editHome(context, ref, s),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.waving_hand_outlined),
            title: const Text('Greeting'),
            subtitle: const Text('"Good morning" at the top'),
            value: s.showGreeting,
            onChanged: (v) => set('showGreeting', v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.smart_button_rounded),
            title: const Text('Shortcut buttons'),
            subtitle: const Text('Shuffle all, Liked songs, Made for you…'),
            value: s.showQuickPills,
            onChanged: (v) => set('showQuickPills', v),
          ),
          SwitchListTile(
            secondary: const Icon(Icons.history_rounded),
            title: const Text('Jump back in'),
            subtitle: const Text('Albums you played lately, as small tiles'),
            value: s.showJumpBackIn,
            onChanged: (v) => set('showJumpBackIn', v),
          ),

          const SectionTitle('Player'),
          choice(
            Icons.album_outlined,
            'Layout',
            const {
              PlayerLayout.bigCover: 'Big cover',
              PlayerLayout.coverLyrics: 'With lyrics',
              PlayerLayout.minimal: 'Minimal',
            },
            s.playerLayout,
            (v) => set('playerLayout', v.name),
          ),
          choice(
            Icons.blur_on_rounded,
            'Blurred artwork behind',
            const {PlayerBlur.off: 'Off', PlayerBlur.soft: 'Soft', PlayerBlur.strong: 'Strong'},
            s.playerBlur,
            (v) => set('playerBlur', v.name),
          ),
          // the phone's player bar and tabs: the desktop window has its own bar and sidebar, which these don't change
          if (!isDesktop) ...[
            choice(
              Icons.picture_in_picture_alt_outlined,
              'Player bar',
              const {MiniPlayerStyle.floating: 'Floating', MiniPlayerStyle.flat: 'Flat', MiniPlayerStyle.slim: 'Slim'},
              s.miniPlayer,
              (v) => set('miniPlayer', v.name),
            ),

            const SectionTitle('Tabs'),
            ListTile(
              leading: const Icon(Icons.tab_rounded),
              title: const Text('Tabs and their order'),
              subtitle: Text(s.navTabs.map((k) => navDestinations[k]!.label).join(', ')),
              onTap: () => _editTabs(context, ref, s),
            ),
            choice(
              Icons.label_outline_rounded,
              'Tab names',
              const {NavLabels.always: 'Always', NavLabels.selected: 'Open tab', NavLabels.never: 'Never'},
              s.navLabels,
              (v) => set('navLabels', v.name),
            ),
          ],
        ],
      ),
    );
  }

  /// Tick and drag a list of keys (Home sections, tabs). [locked] can't be unticked; at least [min] stay ticked.
  static Future<List<String>> _pickAndOrder(
    BuildContext context, {
    required String title,
    required List<String> all,
    required List<String> chosen,
    required String Function(String) name,
    String? locked,
    int min = 0,
  }) async {
    var picked = [...chosen.where(all.contains)];
    await showAppSheet(
      useRootNavigator: true,
      context: context,
      showDragHandle: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) {
          final order = [...picked, ...all.where((x) => !picked.contains(x))];
          return SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                ListTile(title: Text(title), subtitle: const Text('Drag to reorder')),
                Flexible(
                  child: ReorderableListView(
                    shrinkWrap: true,
                    onReorder: (a, b) => setState(() {
                      if (b > a) b--;
                      order.insert(b, order.removeAt(a));
                      picked = order.where(picked.contains).toList();
                    }),
                    children: [
                      for (final k in order)
                        CheckboxListTile(
                          key: ValueKey(k),
                          value: picked.contains(k),
                          title: Text(name(k)),
                          subtitle: k == locked ? const Text('Settings are reached from here, so it stays') : null,
                          secondary: const Icon(Icons.drag_handle),
                          onChanged: k == locked || (picked.contains(k) && picked.length <= min)
                              ? null
                              : (v) => setState(() {
                                  v! ? picked.add(k) : picked.remove(k);
                                  picked = order.where(picked.contains).toList();
                                }),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          );
        },
      ),
    );
    return picked;
  }

  Future<void> _editHome(BuildContext context, WidgetRef ref, Settings s) async {
    final picked = await _pickAndOrder(
      context,
      title: 'Home screen sections',
      all: homeSectionNames.keys.toList(),
      chosen: s.homeSections,
      name: (k) => homeSectionNames[k]!,
    );
    ref.read(settingsProvider.notifier).update({'homeSections': picked});
  }

  Future<void> _editTabs(BuildContext context, WidgetRef ref, Settings s) async {
    final picked = await _pickAndOrder(
      context,
      title: 'Tabs',
      all: Settings.defaultNavTabs,
      chosen: s.navTabs,
      name: (k) => navDestinations[k]!.label,
      locked: 'home',
      min: 2,
    );
    ref.read(settingsProvider.notifier).update({'navTabs': picked});
  }
}

/// One look: a small drawing of Home in that look, its name, and a tick when it's the current one.
class _LookCard extends StatelessWidget {
  const _LookCard({required this.look, required this.settings, required this.selected, required this.onTap});
  final Look look;
  final Settings settings;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final t = Theme.of(context).textTheme;
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: isDesktop ? 4 : 2),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: EdgeInsets.symmetric(horizontal: isDesktop ? 6 : 4, vertical: 6),
          child: Column(
            children: [
              AnimatedContainer(
                duration: const Duration(milliseconds: 200),
                padding: const EdgeInsets.all(3),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(isDesktop ? 14 : 18),
                  border: Border.all(
                    color: selected ? cs.primary : cs.outlineVariant.withValues(alpha: 0.4),
                    width: 2.5,
                  ),
                ),
                child: LookPreview(settings: look.applyTo(settings)),
              ),
              const SizedBox(height: 8),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (selected) Icon(Icons.check_circle_rounded, size: 16, color: cs.primary),
                  if (selected) const SizedBox(width: 4),
                  Text(look.label, style: t.labelLarge?.copyWith(fontWeight: FontWeight.w600)),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A drawing of the Home screen as these settings would show it: shelves, rows, the player bar and the tabs.
/// Desktop: a drawing of the window instead (the sidebar, Home, the player bar along the bottom).
class LookPreview extends StatelessWidget {
  const LookPreview({super.key, required this.settings});
  final Settings settings;

  static const width = 104.0, height = 184.0;
  static const deskWidth = 176.0, deskHeight = 116.0; // the desktop's drawing: the shape of a window

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final cs = Theme.of(context).colorScheme;
    final r = AppLook.cornerScale(s.corners);
    final light = Theme.of(context).brightness == Brightness.light;
    final bg = light ? cs.surfaceContainerLow : (s.pureBlack ? Colors.black : const Color(0xFF16171C));
    final ink = cs.onSurface.withValues(alpha: s.highContrast ? 0.5 : 0.3);
    final tile = cs.onSurface.withValues(alpha: 0.14);
    final accent = cs.primary;
    Widget bar(double w, double h, Color c, [double radius = 2]) => Container(
      width: w,
      height: h,
      decoration: BoxDecoration(color: c, borderRadius: BorderRadius.circular(radius)),
    );
    final (cards, side) = switch (s.cardSize) {
      CardSize.small => (4, 19.0),
      CardSize.medium => (3, 26.0),
      CardSize.large => (2, 38.0),
    };
    final shelf = Row(
      children: [
        for (var i = 0; i < cards; i++)
          Padding(padding: const EdgeInsets.only(right: 4), child: bar(side, side, tile, 4 * r)),
      ],
    );
    final rows = s.albumGrid
        ? Wrap(spacing: 4, runSpacing: 4, children: [for (var i = 0; i < 4; i++) bar(42, 22, tile, 4 * r)])
        : Column(
            children: [
              for (var i = 0; i < (s.compact ? 4 : 3); i++)
                Padding(
                  padding: EdgeInsets.only(bottom: s.compact ? 3 : 6),
                  child: Row(
                    children: [
                      bar(s.compact ? 10 : 14, s.compact ? 10 : 14, tile, 2 * r),
                      const SizedBox(width: 4),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [bar(46, 3, ink), const SizedBox(height: 2), bar(30, 3, ink.withValues(alpha: 0.15))],
                      ),
                    ],
                  ),
                ),
            ],
          );
    if (isDesktop) {
      // the window instead of a phone: the sidebar, Home beside it, the player bar along the bottom
      final strong = cs.onSurface.withValues(alpha: 0.7);
      final (deskCards, deskSide) = switch (s.cardSize) {
        CardSize.small => (6, 15.0),
        CardSize.medium => (5, 20.0),
        CardSize.large => (4, 27.0),
      };
      final gap = s.compact ? 3.0 : 5.0;
      final covers = Row(
        children: [
          for (var i = 0; i < deskCards; i++)
            Padding(padding: const EdgeInsets.only(right: 4), child: bar(deskSide, deskSide, tile, 4 * r)),
        ],
      );
      final sidebar = Container(
        width: 36,
        color: cs.onSurface.withValues(alpha: 0.05),
        padding: const EdgeInsets.fromLTRB(5, 8, 5, 0),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [bar(6, 6, accent, 3), const SizedBox(width: 3), bar(14, 4, strong)]),
            const SizedBox(height: 7),
            for (var i = 0; i < 6; i++)
              Padding(
                padding: EdgeInsets.only(bottom: gap),
                child: i == 0 ? bar(26, 5, accent.withValues(alpha: 0.45), 2 * r) : bar(i.isEven ? 20 : 16, 3, ink),
              ),
          ],
        ),
      );
      final home = Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 0, 0),
        // like the real window, what doesn't fit is cut off at the bottom
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.topLeft,
            maxHeight: double.infinity,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (s.showGreeting) ...[bar(46, 5, strong), const SizedBox(height: 6)],
                if (s.showQuickPills) ...[
                  // the shortcut tiles, one row across the window
                  Row(
                    children: [
                      for (var i = 0; i < 4; i++)
                        Padding(padding: const EdgeInsets.only(right: 3), child: bar(27, 7, tile, 2 * r)),
                    ],
                  ),
                  const SizedBox(height: 7),
                ],
                bar(30, 3, ink),
                const SizedBox(height: 4),
                covers,
                const SizedBox(height: 7),
                bar(24, 3, ink),
                const SizedBox(height: 4),
                if (s.albumGrid)
                  covers
                else
                  for (var i = 0; i < 4; i++)
                    Padding(
                      padding: EdgeInsets.only(bottom: gap),
                      child: Row(
                        children: [
                          bar(7, 7, tile, 2 * r),
                          const SizedBox(width: 4),
                          bar(50, 3, ink),
                          const SizedBox(width: 14),
                          bar(30, 3, ink.withValues(alpha: 0.15)),
                        ],
                      ),
                    ),
              ],
            ),
          ),
        ),
      );
      final playerBar = Container(
        height: 17,
        color: cs.onSurface.withValues(alpha: 0.09),
        padding: const EdgeInsets.symmetric(horizontal: 5),
        child: Row(
          children: [
            bar(10, 10, accent.withValues(alpha: 0.6), 2 * r),
            const SizedBox(width: 3),
            bar(20, 3, ink),
            const Spacer(),
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [bar(6, 6, strong, 3), const SizedBox(height: 2), bar(48, 1.5, ink, 1)],
            ),
            const Spacer(),
            bar(22, 3, ink),
          ],
        ),
      );
      return ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Container(
          width: deskWidth,
          height: deskHeight,
          color: bg,
          child: Column(
            children: [
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [sidebar, Expanded(child: home)],
                ),
              ),
              playerBar,
            ],
          ),
        ),
      );
    }
    final mini = switch (s.miniPlayer) {
      MiniPlayerStyle.flat => Container(
        height: 16,
        color: cs.onSurface.withValues(alpha: 0.08),
        child: Align(alignment: Alignment.topLeft, child: bar(40, 1.5, accent, 0)),
      ),
      MiniPlayerStyle.slim => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Container(
          height: 12,
          decoration: BoxDecoration(color: tile, borderRadius: BorderRadius.circular(3 * r)),
        ),
      ),
      MiniPlayerStyle.floating => Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4),
        child: Container(
          height: 18,
          padding: const EdgeInsets.all(3),
          decoration: BoxDecoration(color: tile, borderRadius: BorderRadius.circular(5 * r)),
          child: Row(children: [bar(12, 12, accent.withValues(alpha: 0.6), 2 * r)]),
        ),
      ),
    };
    final nav = SizedBox(
      height: s.navLabels == NavLabels.never ? 14 : 20,
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceEvenly,
        children: [
          for (var i = 0; i < s.navTabs.length; i++)
            Column(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                bar(8, 8, i == 0 ? accent : ink, 4),
                if (s.navLabels == NavLabels.always || (s.navLabels == NavLabels.selected && i == 0)) ...[
                  const SizedBox(height: 2),
                  bar(10, 2, i == 0 ? accent : ink),
                ],
              ],
            ),
        ],
      ),
    );
    return ClipRRect(
      borderRadius: BorderRadius.circular(14),
      child: Container(
        width: width,
        height: height,
        color: bg,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(7, 10, 0, 0),
                // like a real screen, what doesn't fit is cut off at the bottom
                child: ClipRect(
                  child: OverflowBox(
                    alignment: Alignment.topLeft,
                    maxHeight: double.infinity,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (s.showGreeting) ...[
                          bar(52, 6, cs.onSurface.withValues(alpha: 0.7)),
                          const SizedBox(height: 6),
                        ],
                        if (s.showQuickPills) ...[
                          // the shortcut tiles, two across
                          for (var row = 0; row < 2; row++) ...[
                            Row(children: [bar(38, 8, tile, 2 * r), const SizedBox(width: 3), bar(38, 8, tile, 2 * r)]),
                            const SizedBox(height: 3),
                          ],
                          const SizedBox(height: 4),
                        ],
                        bar(34, 4, ink),
                        const SizedBox(height: 4),
                        shelf,
                        const SizedBox(height: 8),
                        bar(28, 4, ink),
                        const SizedBox(height: 4),
                        rows,
                      ],
                    ),
                  ),
                ),
              ),
            ),
            mini,
            if (s.miniPlayer != MiniPlayerStyle.flat) const SizedBox(height: 3),
            nav,
          ],
        ),
      ),
    );
  }
}
