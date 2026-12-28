import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../data/account.dart';
import '../data/library.dart' show loginRefusedProvider;
import '../data/subsonic.dart' show friendlyError;
import 'actions.dart';

/// Across the bottom of every page while the server refuses the password this device has (it was changed on another
/// one, mostly): says so, and takes the new one.
class LoginRefusedBar extends ConsumerWidget {
  const LoginRefusedBar({super.key});
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    if (!ref.watch(loginRefusedProvider)) return const SizedBox.shrink();
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.errorContainer,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
        child: Row(
          children: [
            Icon(Icons.lock_outline_rounded, size: 20, color: cs.onErrorContainer),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                "Your server doesn't take your password any more. If you changed it, type the new one here too.",
                style: TextStyle(color: cs.onErrorContainer),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(onPressed: () => _ask(context), child: const Text('Type it')),
          ],
        ),
      ),
    );
  }
}

Future<void> _ask(BuildContext context) async {
  final ok = await showDialog<bool>(context: context, useRootNavigator: true, builder: (_) => const _NewPasswordDialog());
  if (ok == true && context.mounted) toast(context, "You're signed in again");
}

class _NewPasswordDialog extends ConsumerStatefulWidget {
  const _NewPasswordDialog();
  @override
  ConsumerState<_NewPasswordDialog> createState() => _NewPasswordDialogState();
}

class _NewPasswordDialogState extends ConsumerState<_NewPasswordDialog> {
  final _pass = TextEditingController();
  String? _error;
  bool _busy = false;

  @override
  void dispose() {
    _pass.dispose();
    super.dispose();
  }

  Future<void> _save() async {
    if (_busy || _pass.text.isEmpty) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await ref.read(accountProvider.notifier).newPassword(_pass.text);
      if (mounted) Navigator.pop(context, true);
    } catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _error = friendlyError(e);
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final creds = ref.watch(accountProvider).value;
    return AlertDialog(
      title: const Text('Your new password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('For ${creds?.username ?? ''} on ${Uri.tryParse(creds?.base ?? '')?.host ?? ''}'),
          const SizedBox(height: 12),
          TextField(
            controller: _pass,
            obscureText: true,
            autofocus: true,
            autofillHints: const [AutofillHints.password],
            onSubmitted: (_) => _save(),
            decoration: InputDecoration(labelText: 'Password', errorText: _error, errorMaxLines: 4),
          ),
        ],
      ),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
        FilledButton(onPressed: _busy ? null : _save, child: const Text('Sign in')),
      ],
    );
  }
}
