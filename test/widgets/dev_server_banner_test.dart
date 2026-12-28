import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/screens/settings/server_settings_card.dart';

void main() {
  const alpha = String.fromEnvironment('MESH_MAPPER_BUILD') == 'alpha';
  const warning =
      alpha ? 'ALPHA · DEV SERVER ONLY' : 'DEV SERVER  dev.meshmapper.net';
  Future<void> pump(WidgetTester tester,
      {double width = 390,
      double height = 800,
      Brightness brightness = Brightness.light,
      VoidCallback? onUpdate}) async {
    tester.view.physicalSize = Size(width, height);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(brightness: brightness),
      home: Scaffold(
        body: Column(children: [
          DevServerBanner(serverName: 'dev.meshmapper.net', onUpdate: onUpdate),
        ]),
      ),
    ));
  }

  testWidgets('names the server', (tester) async {
    await pump(tester);
    expect(find.text(warning), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('live map')), findsOneWidget);
  });

  for (final brightness in Brightness.values) {
    for (final size in [const Size(280, 600), const Size(844, 390)]) {
      testWidgets('only Alpha adds a trailing action at $size in $brightness',
          (tester) async {
        var taps = 0;
        await pump(tester,
            width: size.width,
            height: size.height,
            brightness: brightness,
            onUpdate: () => taps++);
        expect(find.text(warning), findsOneWidget);
        final action = find.text('Update ↑');
        expect(action, alpha ? findsOneWidget : findsNothing);
        if (!alpha) return;
        expect(find.bySemanticsLabel('Download the latest MeshMapper Alpha'),
            findsOneWidget);
        expect(find.bySemanticsLabel(RegExp('Development server only')),
            findsOneWidget);
        expect(tester.getSize(find.byType(DevServerBanner)), Size(size.width, 28));
        expect(tester.getRect(action).left,
            greaterThan(tester.getRect(find.text(warning)).right));
        await tester.tap(action);
        expect(taps, 1);
        expect(find.text(warning), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  if (alpha) {
    testWidgets('landscape warning clears system bars and the notch',
        (tester) async {
      tester.view.padding = const FakeViewPadding(top: 24, left: 44, right: 44);
      await pump(tester, width: 844, height: 390);
      final strip = find.byType(DevServerBanner);
      final label = tester.getRect(find.text(warning));
      expect(label.top, greaterThanOrEqualTo(24));
      expect(label.bottom, lessThanOrEqualTo(24 + 28));
      expect(label.left, greaterThanOrEqualTo(44));
      expect(label.right, lessThanOrEqualTo(844 - 44));
      expect(tester.getSize(strip).height,
          DevServerBanner.reservedHeight(tester.element(strip)));
    });

    for (final size in [const Size(280, 600), const Size(844, 390)]) {
      testWidgets('red Alpha warning keeps the full map width at $size',
          (tester) async {
        await pump(tester, width: size.width, height: size.height);
        final banner = find.byType(DevServerBanner);
        expect(tester.getSize(banner), Size(size.width, 28));
        final strip = tester.widget<Container>(
            find.descendant(of: banner, matching: find.byType(Container)));
        expect(strip.color, const Color(0xFFC62828));
        expect(
            tester.widget<Text>(find.text(warning)).style?.color, Colors.white);
        expect(find.bySemanticsLabel(RegExp('Development server only')),
            findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }
  }

  testWidgets('spans the full width so it cannot be missed', (tester) async {
    await pump(tester);
    expect(tester.getSize(find.byType(DevServerBanner)).width, 390);
  });

  testWidgets(
      'cannot be dismissed: nothing in it responds to a tap, a swipe '
      'or a long press', (tester) async {
    await pump(tester);
    final banner = find.byType(DevServerBanner);
    for (final type in [
      GestureDetector,
      InkWell,
      IconButton,
      TextButton,
      Dismissible,
    ]) {
      expect(find.descendant(of: banner, matching: find.byType(type)),
          findsNothing,
          reason: '$type');
    }
    await tester.tap(banner);
    await tester.longPress(banner);
    await tester.drag(banner, const Offset(400, 0));
    await tester.drag(banner, const Offset(0, -200));
    await tester.pumpAndSettle();
    expect(find.text(warning), findsOneWidget);
  });

  testWidgets('a long server name does not overflow a narrow screen',
      (tester) async {
    tester.view.physicalSize = const Size(280, 600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(
        body: Column(children: [
          DevServerBanner(
              serverName: 'a-very-long-test-server-name.dev.meshmapper.net'),
        ]),
      ),
    ));
    expect(tester.takeException(), isNull);
  });
}
