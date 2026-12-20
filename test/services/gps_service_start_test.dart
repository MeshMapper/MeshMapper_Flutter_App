import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:mesh_mapper/services/gps_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Locations extends GeolocatorPlatform {
  final stream = StreamController<Position>.broadcast();
  final reading = Completer<void>();
  final initial = Completer<Position>();

  @override
  Future<bool> isLocationServiceEnabled() async => true;
  @override
  Future<LocationPermission> checkPermission() async =>
      LocationPermission.whileInUse;
  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) =>
      stream.stream;
  @override
  Future<Position> getCurrentPosition({LocationSettings? locationSettings}) {
    reading.complete();
    return initial.future;
  }
}

Position _fix(double latitude) => Position(
      latitude: latitude,
      longitude: 0,
      timestamp: DateTime.utc(2026),
      accuracy: 5,
      altitude: 0,
      altitudeAccuracy: 0,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final platform = GeolocatorPlatform.instance;
  late _Locations locations;
  late GpsService gps;
  late List<Position> received;
  late Future<void> started;

  setUp(() async {
    SharedPreferences.setMockInitialValues({'location_disclosure_shown': true});
    locations = _Locations();
    GeolocatorPlatform.instance = locations;
    gps = GpsService();
    received = [];
    final sub = gps.positionStream.listen(received.add);
    addTearDown(() async {
      await sub.cancel();
      gps.dispose();
      await locations.stream.close();
      GeolocatorPlatform.instance = platform;
    });
    started = gps.startWatching();
    await locations.reading.future.timeout(const Duration(seconds: 3));
  });

  Future<void> finish(Position fix) async {
    locations.initial.complete(fix);
    await started;
    await Future<void>.delayed(Duration.zero);
  }

  test('stationary startup delivers the one-off fix before any movement',
      () async {
    final fix = _fix(45);
    await finish(fix);
    expect(received, [fix]);
    locations.stream.add(_fix(45));
    locations.stream.add(_fix(46));
    await Future<void>.delayed(Duration.zero);
    expect(received, [fix, _fix(46)]);
  });

  test('a late one-off read cannot replace a live stream fix', () async {
    final fix = _fix(46);
    locations.stream.add(fix);
    await Future<void>.delayed(Duration.zero);
    await finish(_fix(45));
    expect(received, [fix]);
    expect(gps.lastPosition, fix);
  });

  test('invalid fixes cannot start a zone check or block a valid fix',
      () async {
    await finish(_fix(double.nan));
    expect(gps.lastPosition, isNull);
    locations.stream.add(_fix(45));
    await Future<void>.delayed(Duration.zero);
    expect(received, [_fix(45)]);
  });

  test('stopping the watcher before the first read suppresses delivery',
      () async {
    gps.stopWatching();
    await finish(_fix(45));
    expect(received, isEmpty);
  });
}
