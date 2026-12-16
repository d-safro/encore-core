import 'package:material_ui/material_ui.dart';

import '../core/platform.dart';

/// How a menu or a panel opens. The phone uses a bottom sheet; the desktop app puts its own in [sheetOpener]
/// (a menu at the pointer, a dialog in the middle), so this shared code knows nothing about the desktop.
typedef SheetOpener = Future<Object?> Function(
  BuildContext context,
  WidgetBuilder builder, {
  required bool menu,
  required bool dismissible,
});

/// Set by the desktop app (lib/desktop/sheets.dart); null on the phone.
SheetOpener? sheetOpener;

/// showModalBottomSheet on the phone (same arguments). [menu]: a list of actions on something (a song, an
/// album), which the desktop shows as a context menu where the mouse is; otherwise a panel (choices,
/// settings), which the desktop shows as a dialog.
Future<T?> showAppSheet<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  bool menu = false,
  bool useRootNavigator = false,
  bool isScrollControlled = false,
  bool showDragHandle = false,
  bool isDismissible = true,
  bool enableDrag = true,
  BoxConstraints? constraints,
}) async {
  final open = sheetOpener;
  if (open != null) return await open(context, builder, menu: menu, dismissible: isDismissible) as T?;
  return showModalBottomSheet<T>(
    context: context,
    builder: builder,
    // a long menu stops under the status bar (it ran up behind the clock, its handle among the icons there)
    useSafeArea: true,
    useRootNavigator: useRootNavigator,
    isScrollControlled: isScrollControlled,
    showDragHandle: showDragHandle,
    isDismissible: isDismissible,
    enableDrag: enableDrag,
    constraints: constraints,
  );
}

/// One action in a menu. The phone: a row with its line of explanation under the name. The desktop's menu at the
/// pointer: one short line each, as menus there are, with the explanation shown when the mouse rests on it.
class MenuTile extends StatelessWidget {
  const MenuTile({super.key, this.leading, required this.title, this.subtitle, this.trailing, this.onTap});
  final Widget? leading, subtitle, trailing;
  final Widget title;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    if (!isDesktop) return ListTile(leading: leading, title: title, subtitle: subtitle, trailing: trailing, onTap: onTap);
    final row = ListTile(leading: leading, title: title, trailing: trailing, onTap: onTap);
    final hint = switch (subtitle) {
      final Text t => t.data,
      _ => null,
    };
    if (hint == null || hint.isEmpty) return row;
    return Tooltip(message: hint, waitDuration: const Duration(milliseconds: 600), child: row);
  }
}

/// Desktop: a line between the groups of a menu (play, keep, go to, …). The phone's sheet has none.
class MenuDivider extends StatelessWidget {
  const MenuDivider({super.key});
  @override
  Widget build(BuildContext context) => isDesktop ? const Divider(height: 9) : const SizedBox.shrink();
}

/// Desktop: a right click anywhere on [child] opens its menu ([onMenu]). Something inside with a menu of its own
/// keeps it. The phone, or no menu: just [child].
class MenuArea extends StatelessWidget {
  const MenuArea({super.key, required this.onMenu, required this.child});
  final VoidCallback? onMenu;
  final Widget child;
  @override
  Widget build(BuildContext context) => !isDesktop || onMenu == null
      ? child
      : GestureDetector(behavior: HitTestBehavior.translucent, onSecondaryTap: onMenu, child: child);
}
