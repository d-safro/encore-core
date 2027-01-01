import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../app.dart' show messengerKey, routerProvider;
import '../core/platform.dart';
import '../data/anonymous_mode.dart';
import 'screens/search.dart' show searchBoxText;

/// Turns anonymous mode on or off, and says what happened.
Future<void> setAnonymous(WidgetRef ref, bool on) async {
  final mode = ref.read(anonymousProvider.notifier);
  if (mode.busy) return;
  final router = ref.read(routerProvider);
  void say(String text) => messengerKey.currentState
    ?..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(text), behavior: SnackBarBehavior.floating));
  try {
    if (on) {
      await mode.start();
      say('Anonymous mode is on');
      return;
    }
    final gone = await mode.end();
    searchBoxText?.value = '';
    router.go('/home'); // the pages opened in it aren't behind "back"
    final n = gone.downloads;
    say(
      !gone.all
          ? "Anonymous mode is off. A file it downloaded is still in use: it's deleted when Encore starts again"
          : n == 0
          ? 'Anonymous mode is off'
          : 'Anonymous mode is off. ${n == 1 ? '1 download' : '$n downloads'} deleted',
    );
  } catch (e) {
    say("Anonymous mode couldn't be turned ${on ? 'on' : 'off'}: $e");
  }
}

/// The switch for it: in Settings, with your devices, and with your account ([inPanel]).
class AnonymousSwitch extends ConsumerWidget {
  const AnonymousSwitch({super.key, this.inPanel = false});
  final bool inPanel;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final on = ref.watch(anonymousProvider);
    return SwitchListTile(
      contentPadding: inPanel ? const EdgeInsets.symmetric(horizontal: 20) : null,
      secondary: Icon(Icons.visibility_off_outlined, color: on ? Theme.of(context).colorScheme.primary : null),
      title: const Text('Anonymous mode'),
      subtitle: Text(
        on
            ? 'Nothing is saved or shown to anyone. Turning it off deletes what you downloaded in it and brings back '
                  'your queue and settings'
            : inPanel
            ? 'Nothing you do is saved or shown to anyone'
            : "Searches, plays and changes aren't saved, nobody sees what you play (Discord, Last.fm, your other "
                  'devices), and what you download is deleted when you turn it off',
      ),
      value: on,
      onChanged: (v) => setAnonymous(ref, v),
    );
  }
}

/// On every page while it's on, with the way out.
class AnonymousStrip extends ConsumerWidget {
  const AnonymousStrip({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(anonymousProvider)) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.inverseSurface,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 4, 0),
        child: Row(
          children: [
            Icon(Icons.visibility_off_rounded, size: 18, color: cs.onInverseSurface),
            const SizedBox(width: 12),
            Expanded(
              child: Text('Anonymous mode', maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: cs.onInverseSurface)),
            ),
            TextButton(
              style: TextButton.styleFrom(
                foregroundColor: cs.inversePrimary,
                visualDensity: isDesktop ? VisualDensity.compact : null,
              ),
              onPressed: () => setAnonymous(ref, false),
              child: const Text('Turn off'),
            ),
          ],
        ),
      ),
    );
  }
}
