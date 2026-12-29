import 'package:encore_core/core/platform.dart';
import 'package:encore_core/ui/actions.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// A link to another site that can't be opened says so (W1-10; the phone's way, a pretend Android refusing).
void main() {
  testWidgets('a page that can\'t be opened is told', skip: isDesktop, (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('encore/system'),
      (call) async => throw PlatformException(code: 'no browser'),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) =>
                TextButton(onPressed: () => openLink(c, 'https://tickets.example/1'), child: const Text('Tickets')),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Tickets'));
    await tester.pumpAndSettle();
    expect(find.text('Couldn\'t open the page'), findsOneWidget);
  });
}
