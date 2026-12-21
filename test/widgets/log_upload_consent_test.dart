import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/widgets/log_upload_consent.dart';

void main() {
  testWidgets('only an explicit choice allows sending location logs',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(home: Scaffold()));
    final context = tester.element(find.byType(Scaffold));
    for (final choice in ['Cancel', 'dismiss', 'Share logs']) {
      final result = confirmLogUpload(context);
      await tester.pumpAndSettle();
      expect(find.textContaining('precise GPS'), findsOneWidget);
      if (choice == 'dismiss') {
        await tester.tapAt(const Offset(1, 1));
      } else {
        await tester.tap(find.text(choice));
      }
      await tester.pumpAndSettle();
      expect(await result, choice == 'Share logs');
    }
  });
}
