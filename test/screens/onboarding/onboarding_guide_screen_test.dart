import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mesh_mapper/models/repeater.dart';
import 'package:mesh_mapper/models/user_preferences.dart';
import 'package:mesh_mapper/providers/app_state_provider.dart';
import 'package:mesh_mapper/screens/onboarding/onboarding_guide_pages.dart';
import 'package:mesh_mapper/screens/onboarding/onboarding_guide_screen.dart';
import 'package:mesh_mapper/utils/ping_colors.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget host({TargetPlatform platform = TargetPlatform.android}) {
  return MaterialApp(
    theme: ThemeData(platform: platform, useMaterial3: true),
    home: const OnboardingGuideScreen(),
  );
}

Future<void> goToPage(WidgetTester tester, int page) async {
  final controller = tester.widget<PageView>(find.byType(PageView)).controller!;
  controller.jumpToPage(page - 1);
  await tester.pumpAndSettle();
}

Future<void> openDetails(WidgetTester tester, String title) async {
  final toggle = find.text(title);
  await tester.ensureVisible(toggle);
  await tester.tap(toggle);
  await tester.pumpAndSettle();
}

void main() {
  const alpha = String.fromEnvironment('MESH_MAPPER_BUILD') == 'alpha';
  testWidgets('page 6 locks setup and swiping during completion',
      (tester) async {
    // Location disclosure already agreed, so setup opens the background
    // dialog straight away.
    SharedPreferences.setMockInitialValues({'location_disclosure_shown': true});
    final persistence = Completer<bool>();
    final appState = _UnusedAppState();
    addTearDown(appState.dispose);
    OnboardingGuideResult? result;
    await tester.pumpWidget(
      ChangeNotifierProvider<AppStateProvider>.value(
        value: appState,
        child: MaterialApp(
          theme: ThemeData(platform: TargetPlatform.iOS),
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result =
                      await Navigator.of(context).push<OnboardingGuideResult>(
                    MaterialPageRoute(
                      builder: (_) => OnboardingGuideScreen(
                        complete: () => persistence.future,
                      ),
                    ),
                  );
                },
                child: const Text('Open Guide'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open Guide'));
    await tester.pumpAndSettle();
    await goToPage(tester, 6);
    final setup = find.text('Set Up Background Location');
    await tester.ensureVisible(setup);
    await tester.tap(setup);
    await tester.pumpAndSettle();
    expect(find.text('Background Location'), findsOneWidget);
    await tester.tap(find.text('Not Now'));
    await tester.pumpAndSettle();

    await tester.drag(find.byType(PageView), const Offset(-600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Page 7 of 12'), findsOneWidget);
    await tester.drag(find.byType(PageView), const Offset(600, 0));
    await tester.pumpAndSettle();
    expect(find.text('Page 6 of 12'), findsOneWidget);
    await tester.ensureVisible(setup);
    await tester.tap(find.text('Skip Guide'));
    await tester.pump();

    // Use coordinates because the locked page intentionally fails hit testing.
    await tester.tapAt(tester.getCenter(setup));
    await tester.pumpAndSettle();
    expect(find.text('Background Location'), findsNothing);
    await tester.dragFrom(
      tester.getCenter(find.byType(PageView)),
      const Offset(-600, 0),
    );
    await tester.pumpAndSettle();
    expect(find.text('Page 6 of 12'), findsOneWidget);
    expect(result, isNull);

    persistence.complete(true);
    await tester.pumpAndSettle();
    expect(result, OnboardingGuideResult.skipped);
    expect(find.byType(OnboardingGuideScreen), findsNothing);
    expect(find.text('Open Guide'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('shows the approved first page and progress', (tester) async {
    await tester.pumpWidget(host());

    expect(find.text('Connect Your MeshCore Radio'), findsOneWidget);
    expect(find.text('Page 1 of 12'), findsOneWidget);
    expect(find.text('Skip Guide'), findsOneWidget);
    expect(find.text('Back'), findsNothing);
    expect(find.text('Next'), findsOneWidget);
  });

  testWidgets('plain paragraphs are only used as page introductions',
      (tester) async {
    late List<Widget> pages;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) {
            pages = buildOnboardingGuidePages(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );

    for (final page in pages.cast<OnboardingGuidePage>()) {
      final paragraphIndexes = <int>[
        for (var index = 0; index < page.children.length; index++)
          if (page.children[index] is GuideParagraph) index,
      ];
      expect(
        paragraphIndexes.every((index) => index == 0),
        isTrue,
        reason:
            '${page.title} should not return to loose paragraphs after structured content.',
      );
    }
  });

  testWidgets('connection steps precede the first-time preview',
      (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(host());
    final lastStep = find.text('3. Wait for Connected');
    expect(tester.getBottomLeft(lastStep).dy,
        lessThan(tester.getTopLeft(find.text('Next')).dy));
    expect(find.text('Last Connected Device'), findsNothing);
    expect(find.text('Reconnect'), findsNothing);
    expect(find.byKey(const ValueKey('guide-first-connection-preview')),
        findsOneWidget);
  });

  testWidgets('Next and Back move through the guide', (tester) async {
    await tester.pumpWidget(host());

    await tester.tap(find.text('Next'));
    await tester.pumpAndSettle();
    expect(find.text('Choose Where Your Data Goes'), findsOneWidget);
    expect(find.text('Page 2 of 12'), findsOneWidget);
    expect(find.text('Back'), findsOneWidget);

    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(find.text('Connect Your MeshCore Radio'), findsOneWidget);
    expect(find.text('Page 1 of 12'), findsOneWidget);
  });

  testWidgets('Skip Guide returns the skipped result', (tester) async {
    OnboardingGuideResult? result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () async {
              result = await Navigator.of(context).push<OnboardingGuideResult>(
                MaterialPageRoute(
                  builder: (_) => const OnboardingGuideScreen(),
                ),
              );
            },
            child: const Text('Open Guide'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Guide'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Skip Guide'));
    await tester.pumpAndSettle();

    expect(result, OnboardingGuideResult.skipped);
  });

  testWidgets('Finish Guide returns the finished result', (tester) async {
    OnboardingGuideResult? result;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => FilledButton(
            onPressed: () async {
              result = await Navigator.of(context).push<OnboardingGuideResult>(
                MaterialPageRoute(
                  builder: (_) => const OnboardingGuideScreen(),
                ),
              );
            },
            child: const Text('Open Guide'),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open Guide'));
    await tester.pumpAndSettle();
    await goToPage(tester, 12);
    await tester.tap(find.text('Finish Guide'));
    await tester.pumpAndSettle();

    expect(result, OnboardingGuideResult.finished);
  });

  testWidgets('Android needs no extra background permission', (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 6);

    expect(
      find.textContaining(
        'No additional background location permission is required',
      ),
      findsOneWidget,
    );
    expect(find.text('Set Up Background Location'), findsNothing);
    expect(
      find.textContaining(
        'Some Android phones may pause wardriving when the screen is off',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('select Unrestricted'),
      findsOneWidget,
    );
  });

  testWidgets('iPhone explains Always permission and offers setup',
      (tester) async {
    await tester.pumpWidget(host(platform: TargetPlatform.iOS));
    await goToPage(tester, 6);

    expect(
      find.textContaining('allow location access Always'),
      findsOneWidget,
    );
    expect(find.text('Set Up Background Location'), findsOneWidget);
  });

  testWidgets('keeps the required regional and accuracy claims',
      (tester) async {
    await tester.pumpWidget(host());

    await goToPage(tester, 7);
    expect(
      find.textContaining(alpha ? 'Floods need regional permission' : 'Active Mode is disabled by default in MeshMapper'),
      findsOneWidget,
    );

    await goToPage(tester, 8);
    expect(
      find.textContaining(alpha ? 'last 7 days' : 'Regional administrators may require Smart Pinging'),
      findsOneWidget,
    );

    await goToPage(tester, 5);
    expect(
      find.textContaining(alpha
          ? 'All saved radios are filtered online and offline'
          : 'Coverage involving an unreported CARpeater'),
      findsOneWidget,
    );

    await goToPage(tester, 11);
    await openDetails(tester, 'How linking protects your radio');
    expect(
      find.textContaining('cryptographically sign a challenge'),
      findsOneWidget,
    );
  });

  if (alpha) {
    testWidgets('Alpha teaches the available drive actions and privacy limits',
        (tester) async {
      await tester.pumpWidget(host());
      await goToPage(tester, 3);
      expect(find.textContaining('leaves GPS coordinates out'), findsOneWidget);
      expect(find.textContaining('Profile Visibility is unavailable'), findsOneWidget);
      expect(find.text('Broadcast My Coordinates'), findsNothing);
      await goToPage(tester, 7);
      for (final label in ['Start Wardriving', 'Discovery', 'Include Scoped Floods',
        'Send Ping', 'Stop Wardriving', 'Trace Mode']) {
        expect(find.text(label), findsOneWidget);
      }
      expect(find.textContaining('Settings > Wardriving > Advanced'), findsOneWidget);
      expect(find.textContaining('at least 15 seconds'), findsOneWidget);
      for (final page in [2, 3, 4, 7, 8, 10, 12]) {
        await goToPage(tester, page);
        expect(find.textContaining(RegExp('Active Mode|Hybrid|Discovery Mode|Smart Pinging|Anonymous Mode')), findsNothing);
      }
      await openDetails(tester, 'Including debug logs');
      expect(find.textContaining('About & Support > Debug Logs'), findsOneWidget);
    });
  } else {
    testWidgets(
        'page 7 explains the recommended mode and airtime tradeoffs with map icons',
        (tester) async {
      await tester.pumpWidget(host());
      await goToPage(tester, 7);

      const modes = <(String, IconData)>[
        ('Discovery Mode', Icons.radar),
        ('Trace Mode', Icons.gps_fixed),
        ('Hybrid Mode', Icons.compare_arrows),
        ('Active Mode', Icons.sensors),
      ];
      final positions = <Offset>[];
      for (final (title, icon) in modes) {
        final row = find.widgetWithText(GuideIconRow, title);
        expect(row, findsOneWidget);
        expect(
          find.descendant(of: row, matching: find.byIcon(icon)),
          findsOneWidget,
          reason: '$title should use the same icon as the Map controls.',
        );
        positions.add(tester.getCenter(row));
      }
      for (var index = 1; index < positions.length; index++) {
        expect(
          positions[index - 1].dy,
          lessThan(positions[index].dy),
          reason:
              'Introduce the recommended mode before specialist and higher-airtime modes.',
        );
      }

      for (final claim in <String>[
        'Start with Discovery Mode for general mapping',
        'nearby repeaters directly, without forwarding',
        'which reply directly',
        'best balance of broad mesh coverage and low airtime use',
        'Only that repeater responds',
        'uses the least airtime',
        'Alternates between discovery requests and mapping pings',
        'Mapping pings use more airtime',
        'uses the most airtime',
        'Only sends mapping pings through the mesh',
        'disabled by default in MeshMapper',
        'most aggressive mapping mode',
      ]) {
        expect(find.textContaining(claim), findsOneWidget);
      }

      expect(find.textContaining('Like Active Mode'), findsNothing);
      expect(find.textContaining('or a regional rule'), findsNothing);
    });

    testWidgets('page 7 shows each mode icon only beside its explanation',
        (tester) async {
      await tester.pumpWidget(host());
      await goToPage(tester, 7);

      for (final icon in <IconData>[
        Icons.radar,
        Icons.gps_fixed,
        Icons.compare_arrows,
        Icons.sensors,
      ]) {
        expect(find.byIcon(icon), findsOneWidget);
      }
    });

    testWidgets('page 7 centralizes regional flood policy in one callout',
        (tester) async {
      await tester.pumpWidget(host());
      await goToPage(tester, 7);

      expect(
        find.textContaining('Regional administrators may disable flood traffic'),
        findsOneWidget,
      );
      expect(
        find.textContaining('hides Send Ping, Hybrid and Active'),
        findsOneWidget,
      );
      expect(find.textContaining('preserve airtime'), findsOneWidget);
      expect(
        find.textContaining('reduce the load MeshMapper places on the mesh'),
        findsOneWidget,
      );

      for (final title in <String>[
        'Discovery Mode',
        'Trace Mode',
        'Hybrid Mode',
        'Active Mode',
      ]) {
        final row = find.widgetWithText(GuideIconRow, title);
        expect(
          find.descendant(
            of: row,
            matching:
                find.textContaining(RegExp('regional', caseSensitive: false)),
          ),
          findsNothing,
          reason: '$title should explain the mode, not repeat regional policy.',
        );
      }
    });

  }

  testWidgets('page 7 owns the single 25 metre explanation', (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 7);

    expect(
      find.textContaining('at least 25 metres of movement'),
      findsOneWidget,
    );

    await goToPage(tester, 8);
    expect(
      find.textContaining('at least 25 metres of movement'),
      findsNothing,
    );
  });

  testWidgets('controls help note appears with modes instead of map controls',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 7);

    expect(
      find.textContaining(alpha ? 'Settings > Wardriving > Advanced' : 'Use the ? button on the wardriving control panel'),
      findsOneWidget,
    );

    await goToPage(tester, 9);
    expect(
      find.textContaining(alpha ? 'Settings > Wardriving > Advanced' : 'Use the ? button on the wardriving control panel'),
      findsNothing,
    );
  });

  testWidgets('page 9 identifies Map tab controls without an icon gallery',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 9);

    expect(find.text('Map Controls'), findsOneWidget);
    expect(
      find.textContaining(
        'These buttons are on the Map tab. They control what appears on the map',
      ),
      findsOneWidget,
    );
    expect(
      find.bySemanticsLabel('Map toolbar controls in app order'),
      findsNothing,
    );
  });

  testWidgets('page 8 explains the current skip policy once',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 8);

    expect(
      find.textContaining(alpha ? 'last 7 days' : 'Regional administrators may require Smart Pinging'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        RegExp(alpha ? 'your map grid' : 'regional administrator', caseSensitive: false),
      ),
      findsOneWidget,
    );
  });

  testWidgets('CARpeater setup returns to page 5 of the guide', (tester) async {
    final appState = _CarpeaterAppState();
    addTearDown(appState.dispose);
    await tester.pumpWidget(
      ChangeNotifierProvider<AppStateProvider>.value(
        value: appState,
        child: MaterialApp(
          theme: ThemeData(useMaterial3: true),
          home: const OnboardingGuideScreen(),
        ),
      ),
    );
    await goToPage(tester, 5);

    final configureButton = find.text('Configure CARpeater');
    await tester.ensureVisible(configureButton);
    await tester.pumpAndSettle();
    await tester.tap(configureButton);
    await tester.pumpAndSettle();
    expect(find.text(alpha ? 'Add CARpeater' : 'My CARpeater'), findsOneWidget);

    const publicKey =
        'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    await tester.enterText(find.byType(TextField).first, publicKey);
    await tester.tap(find.text('Save'));
    await tester.pumpAndSettle();

    expect(find.text(alpha ? 'Add CARpeater' : 'My CARpeater'), findsNothing);
    expect(find.text('Page 5 of 12'), findsOneWidget);
    if (alpha) {
      expect(appState.preferences.savedCarpeaters, {publicKey: ''});
    } else {
      expect(appState.preferences.carpeaterPublicKey, publicKey);
      expect(appState.preferences.ignoreCarpeater, isTrue);
    }
  });

  testWidgets('page 5 presents CARpeater outcomes as compact rows',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 5);

    await openDetails(tester, 'How CARpeater filtering works');
    const outcomes = <(String, String)>[
      ('Direct CARpeater signal', 'Dropped'),
      ('Fixed repeater behind it', 'Coverage counted'),
      ('Other reported CARpeaters', 'Filtered from your results'),
    ];
    for (final (title, result) in outcomes) {
      final row = find.widgetWithText(GuideIconRow, title);
      expect(row, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.text(result)),
        findsOneWidget,
      );
    }
  });

  testWidgets('page 10 distinguishes marker dots from coverage tiles',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 10);

    final markerSwatch = find.byKey(
      const ValueKey('guide-wardriving-marker-swatch'),
    );
    final tileSwatch = find.byKey(
      const ValueKey('guide-coverage-tile-swatch'),
    );
    expect(markerSwatch, findsOneWidget);
    expect(tileSwatch, findsOneWidget);

    final markerDecoration =
        tester.widget<Container>(markerSwatch).decoration! as BoxDecoration;
    final tileDecoration =
        tester.widget<Container>(tileSwatch).decoration! as BoxDecoration;
    expect(markerDecoration.shape, BoxShape.circle);
    expect(tileDecoration.shape, BoxShape.rectangle);

    final destinations = find.byKey(
      const ValueKey('guide-results-destinations'),
    );
    expect(destinations, findsOneWidget);
    expect(
      find.descendant(of: destinations, matching: find.text('Log')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: destinations, matching: find.text('History')),
      findsOneWidget,
    );
  });

  testWidgets('page 10 uses a square coverage tile legend', (tester) async {
    PingColors.setColorVisionType(ColorVisionType.none);
    await tester.pumpWidget(host());
    await goToPage(tester, 10);

    expect(
      find.bySemanticsLabel(
        'MeshMapper result colors for BIDIR, DISC, TX, RX, DEAD, and DROP',
      ),
      findsNothing,
    );

    const expectedColors = ServerConfig.dynamicCoverage ? <String, Color>{
      'Connected': Color(0xFF7EE094),
      'Direct contact': Color(0xFF51D4E9),
      'Uplink only': Color(0xFFFD8928),
      'Receive only': Color(0xFF7D54C7),
      'No reply': Color(0xFFE04F5D),
    } : <String, Color>{
      'BIDIR': Color(0xFF7EE094),
      'DISC': Color(0xFF51D4E9),
      'TX': Color(0xFFFD8928),
      'RX': Color(0xFF7D54C7),
      'DEAD': Color(0xFF9E9689),
      'DROP': Color(0xFFE04F5D),
    };
    if (ServerConfig.dynamicCoverage) {
      expect(find.byKey(const ValueKey('guide-coverage-result-DEAD')), findsNothing);
    }
    for (final entry in expectedColors.entries) {
      final row = find.byKey(ValueKey('guide-coverage-result-${entry.key}'));
      final swatch = find.descendant(
        of: row,
        matching: find.byKey(
          ValueKey('guide-coverage-swatch-${entry.key}'),
        ),
      );
      expect(row, findsOneWidget);
      expect(swatch, findsOneWidget);

      final decoration = tester.widget<Container>(swatch).decoration;
      expect(decoration, isA<BoxDecoration>());
      final box = decoration! as BoxDecoration;
      expect(box.color, entry.value);
      expect(box.shape, BoxShape.rectangle);
      expect(box.borderRadius, BorderRadius.circular(2));
    }
  });

  testWidgets('page 2 explains online and offline mode availability',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 2);

    if (alpha) {
      expect(find.textContaining('Direct checks work without a flood slot'), findsOneWidget);
      expect(find.textContaining('Direct Discovery and Trace are available offline'), findsOneWidget);
      await openDetails(tester, 'Why modes differ offline');
      expect(find.textContaining('before granting a flood slot'), findsOneWidget);
      return;
    }
    final onlineMode = find.widgetWithText(GuideIconRow, 'Online Mode');
    expect(
      find.descendant(
        of: onlineMode,
        matching: find.textContaining(
          'enables Hybrid and Active modes where allowed by your region',
        ),
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: onlineMode,
        matching: find.textContaining('Smart Pinging is enabled by default'),
      ),
      findsOneWidget,
    );

    final offlineMode = find.widgetWithText(GuideIconRow, 'Offline Mode');
    expect(
      find.descendant(
        of: offlineMode,
        matching: find.textContaining(
          'Only Discovery and Trace modes are available',
        ),
      ),
      findsOneWidget,
    );
    await openDetails(tester, 'Why modes differ offline');
    expect(
      find.textContaining('Eligible sessions get a TX slot'),
      findsWidgets,
    );
    expect(find.textContaining('Discovery and Trace work without a slot.'),
        findsOneWidget);
    expect(
        find.textContaining('Manual pings, Active and Hybrid share that slot'),
        findsOneWidget);
    expect(
      find.textContaining(
        'Smart Pinging is also unavailable because the app cannot check recent server coverage',
      ),
      findsOneWidget,
    );
  });

  testWidgets('page 3 explains coverage access and public privacy',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 3);

    expect(find.textContaining('Alpha drives never update the live map'),
        alpha ? findsOneWidget : findsNothing);
    expect(
      find.textContaining(
        'Coverage collected in Online Mode contributes automatically',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Offline Mode contributes only after you manually upload',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Regional administrators can review detailed GPS coordinates',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('in regions they administer'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'Global administrators can review this information across MeshMapper',
      ),
      findsOneWidget,
    );
    expect(
      find.textContaining('investigate and remove inaccurate mapping data'),
      findsOneWidget,
    );
    expect(
      find.textContaining(
        'do not expose your individual coverage points, precise GPS coordinates, or companion public key',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('Do not operate the app while driving'),
        findsNothing);
  });

  testWidgets('keeps the approved setup, results, data, and privacy claims',
      (tester) async {
    await tester.pumpWidget(host());

    await openDetails(tester, 'Connection details');
    expect(
      find.textContaining("It never changes the radio's actual transmit power"),
      findsOneWidget,
    );

    await goToPage(tester, 4);
    expect(find.textContaining(alpha ? 'Set Antenna Position' : 'Antenna: Internal / External'), findsOneWidget);

    await goToPage(tester, 9);
    expect(find.text('Legend & Info'), findsOneWidget);

    await goToPage(tester, 10);
    expect(
      find.textContaining(ServerConfig.dynamicCoverage
          ? 'Two-way traffic was confirmed here'
          : 'your mapping ping routed through the mesh'),
      findsWidgets,
    );

    await goToPage(tester, 2);
    expect(
      find.textContaining('Offline sessions are not uploaded automatically'),
      findsOneWidget,
    );

    await goToPage(tester, 3);
    expect(
      find.textContaining(alpha ? 'It does not make your profile private' : 'It does not make the device anonymous'),
      findsOneWidget,
    );
  });

  testWidgets('page 11 introduces account benefits without repeating claims',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 11);

    expect(find.text('MyMeshMapper allows you to:'), findsOneWidget);
    expect(find.textContaining('Live accounts are separate'),
        alpha ? findsOneWidget : findsNothing);
    expect(find.textContaining('Claim repeaters the user administers'),
        findsNothing);
    expect(find.text('Claim and manage repeaters you administer.'),
        findsOneWidget);

    await openDetails(tester, 'How to claim a repeater');
    expect(
      find.textContaining('Once claimed, your MyMeshMapper identity'),
      findsOneWidget,
    );
    expect(
      find.textContaining('add build and deployment information'),
      findsOneWidget,
    );
  });

  testWidgets('final page explains bug reports and driving safety',
      (tester) async {
    await tester.pumpWidget(host());
    await goToPage(tester, 12);

    expect(find.text('Ready to Map'), findsOneWidget);
    expect(find.textContaining('Settings > About & Support > Quick Guide'),
        findsOneWidget);
    await openDetails(tester, 'Including debug logs');
    expect(
      find.textContaining(
        'Settings > About & Support > Submit Feedback',
      ),
      alpha ? findsNothing : findsOneWidget,
    );
    expect(find.textContaining('Settings > About & Support > Discord'),
        alpha ? findsOneWidget : findsNothing);
    expect(find.textContaining('same channel as the Alpha announcements'),
        alpha ? findsOneWidget : findsNothing);
    expect(find.textContaining('attach them to the report'),
        alpha ? findsNothing : findsOneWidget);
    expect(
      find.textContaining('steps needed to reproduce it'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Uploading debug logs does not upload your coverage'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Only include debug logs when you experienced'),
      findsOneWidget,
    );
    expect(
      find.textContaining('Do not operate the app while driving'),
      findsOneWidget,
    );
    expect(find.text('Finish Guide'), findsOneWidget);
  });

  for (final size in <Size>[
    const Size(320, 568),
    const Size(390, 844),
    const Size(844, 390)
  ]) {
    testWidgets('all pages fit at ${size.width.toInt()}x${size.height.toInt()}',
        (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(host());
      expect(tester.takeException(), isNull);

      for (var page = 1; page < 12; page++) {
        await tester.tap(find.text('Next'));
        await tester.pumpAndSettle();
        expect(find.text('Page ${page + 1} of 12'), findsOneWidget);
        expect(
          tester.takeException(),
          isNull,
          reason: 'page ${page + 1} overflowed at $size',
        );
      }
    });
  }
}

// The disclosure can be declined without accessing any platform services.
class _UnusedAppState extends ChangeNotifier implements AppStateProvider {
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _CarpeaterAppState extends ChangeNotifier implements AppStateProvider {
  UserPreferences _preferences = const UserPreferences();

  @override
  UserPreferences get preferences => _preferences;

  @override
  bool get autoPingEnabled => false;

  @override
  List<Repeater> get repeaters => const [];

  @override
  bool saveCarpeater(String raw, String name) {
    final next = preferences.withCarpeater(raw, name);
    if (next == null) return false;
    updatePreferences(next);
    return true;
  }

  @override
  void updatePreferences(UserPreferences preferences) {
    _preferences = preferences;
    notifyListeners();
  }

  @override
  String? repeaterNameForKey(String key) => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
