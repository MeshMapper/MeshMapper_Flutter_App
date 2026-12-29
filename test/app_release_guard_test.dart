// Release guards for the mobile build and release tools.
//
// The shell and Python tools are exercised only as copies inside a new
// temporary directory, with a synthetic HOME, a PATH whose flutter is a stub
// that refuses to build, no release environment file, no signing material and
// no store credentials. Nothing here builds, signs, uploads or opens a
// network connection.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:hive/hive.dart';
import 'package:mesh_mapper/services/app_auth/native_storage.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/services/server_settings_store.dart';
import 'package:mesh_mapper/utils/build_flavor.dart';

final _repo = Directory.current.path;

/// Every script that starts a Flutter build for a store, a screenshot run or
/// CI. None may pass the retired shared key or the personal-signing switch.
const _buildPaths = [
  'Build.sh',
  'tool/store_screenshots/capture_android.sh',
  'tool/store_screenshots/capture_ios.sh',
  '.github/workflows/ci.yml',
];

final _sharedKeyDefine = RegExp(r'''dart-define[= ]["']?API_KEY=''');
final _personalDefine = RegExp(r'''dart-define[= ]["']?PERSONAL_CLIENT=''');
// Reading the retired variable, as opposed to unsetting it.
final _sharedKeyRead = RegExp(r'\$\{?MESHMAPPER_API_KEY');

String _python() {
  for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
    final candidate = File('$dir/python3');
    if (dir.isNotEmpty && candidate.existsSync()) return candidate.path;
  }
  return '/usr/bin/python3';
}

String _requiredFlutter() {
  final match = RegExp(r'^REQUIRED_FLUTTER_VERSION="([^"]+)"', multiLine: true)
      .firstMatch(File('$_repo/Build.sh').readAsStringSync());
  return match?.group(1) ?? 'unknown';
}

/// A new empty directory holding copies of the named repository files, a
/// synthetic HOME and a stub flutter that only answers version queries.
class _Bed {
  _Bed(List<String> files) : root = Directory.systemTemp.createTempSync('rg_') {
    for (final path in files) {
      final source = File('$_repo/$path');
      if (!source.existsSync()) continue;
      final target = File('${root.path}/$path')
        ..parent.createSync(recursive: true);
      source.copySync(target.path);
    }
    Directory('${root.path}/home').createSync();
    Directory('${root.path}/jdk').createSync();
    final bin = Directory('${root.path}/bin')..createSync();
    Link('${bin.path}/python3').createSync(_python());
    final flutter = File('${bin.path}/flutter')
      ..writeAsStringSync('#!/bin/sh\n'
          'case "\$*" in\n'
          '  "--version --machine") echo \'{"frameworkVersion": "${_requiredFlutter()}"}\' ;;\n'
          '  "--version") echo "Flutter ${_requiredFlutter()} synthetic" ;;\n'
          '  *) echo "synthetic flutter refuses: \$*" >&2; exit 97 ;;\n'
          'esac\n');
    Process.runSync('chmod', ['+x', flutter.path]);
  }

  final Directory root;

  String get path => root.path;

  Map<String, String> environment([Map<String, String> extra = const {}]) => {
        'HOME': '$path/home',
        'TMPDIR': path,
        'TMP': path,
        'TEMP': path,
        'PATH': '$path/bin:/usr/bin:/bin',
        'LANG': 'C',
        'JDK21_HOME': '$path/jdk',
        'SIGNING_STORE_PASSWORD': 'synthetic-store-password',
        ...extra,
      };

  ProcessResult run(String executable, List<String> arguments,
          {Map<String, String> extra = const {}}) =>
      Process.runSync(executable, arguments,
          workingDirectory: path,
          environment: environment(extra),
          includeParentEnvironment: false);

  ProcessResult dryRun({Map<String, String> extra = const {}}) => run(
      'bash', ['Build.sh', '--type', 'prod', '--version', '9.9.9', '--dry-run'],
      extra: extra);

  void write(String relative, String contents) => File('$path/$relative')
    ..parent.createSync(recursive: true)
    ..writeAsStringSync(contents);

  void writeBytes(String relative, List<int> contents) =>
      File('$path/$relative')
        ..parent.createSync(recursive: true)
        ..writeAsBytesSync(contents);

  void dispose() => root.deleteSync(recursive: true);
}

const _buildFiles = [
  'Build.sh',
  'tool/check_app_artifacts.py',
  'ios/Runner.xcodeproj/project.pbxproj',
  'ios/Runner/Info.plist',
  'ios/Runner/Runner.entitlements',
];

/// A retired key left in an old release environment must be ignored.
const _retiredKey = {
  'MESHMAPPER_API_KEY': 'synthetic-retired-key-not-a-secret'
};

String _out(ProcessResult result) => '${result.stdout}\n${result.stderr}';

/// The main app's Info.plist of an official iOS build.
const _officialPlist = '<?xml version="1.0"?>\n<plist version="1.0"><dict>'
    '<key>CFBundleIdentifier</key><string>net.meshmapper.app</string>'
    '<key>InstallationAccessGroup</key><string>ABCDE12345.net.meshmapper.app</string>'
    '<key>AppAttestEnvironment</key><string>production</string>'
    '</dict></plist>\n';

/// A minimal arm64 Mach-O executable. A signed one carries a code signature
/// load command and a signature blob holding the App Attest environment
/// entitlement when one is given.
List<int> _macho({bool signed = false, String? entitlement}) {
  final blob = <int>[
    if (signed) ...[0xfa, 0xde, 0x0c, 0xc0],
    if (signed)
      ...utf8.encode(
          '<key>application-identifier</key><string>ABCDE12345.net.meshmapper.app</string>'),
    if (entitlement != null)
      ...utf8.encode(
          '<key>com.apple.developer.devicecheck.appattest-environment</key>'
          '<string>$entitlement</string>'),
  ];
  final size = signed ? 40 : 24;
  final commands = ByteData(size)
    ..setUint32(0, 0x1b, Endian.little) // LC_UUID
    ..setUint32(4, 24, Endian.little);
  if (signed) {
    commands
      ..setUint32(24, 0x1d, Endian.little) // LC_CODE_SIGNATURE
      ..setUint32(28, 16, Endian.little)
      ..setUint32(32, 32 + size, Endian.little)
      ..setUint32(36, blob.length, Endian.little);
  }
  final header = ByteData(32)
    ..setUint32(0, 0xfeedfacf, Endian.little)
    ..setUint32(4, 0x0100000c, Endian.little)
    ..setUint32(12, 2, Endian.little)
    ..setUint32(16, signed ? 2 : 1, Endian.little)
    ..setUint32(20, size, Endian.little);
  return [
    ...header.buffer.asUint8List(),
    ...commands.buffer.asUint8List(),
    ...blob,
  ];
}

/// The flutter build commands the dry run says the release would run.
List<String> _plannedBuilds(String output) => output
    .split('\n')
    .map((line) => line.trim())
    .where((line) => line.startsWith('flutter build '))
    .toList();

class _RetiredKey implements ServerKeyStore {
  int reads = 0;
  String? value;

  @override
  Future<RetiredKeyPresence> readRetiredDevKey() async {
    reads++;
    return value == null
        ? RetiredKeyPresence.absent
        : value!.trim().isEmpty
            ? RetiredKeyPresence.blank
            : RetiredKeyPresence.nonblank;
  }

  @override
  Future<void> deleteRetiredDevKey() async => value = null;
}

Map<String, Object?> _record({
  required String channel,
  required int nativeBuild,
  required String sha,
  String version = '1.5.0',
}) =>
    {
      'format': 'meshmapper.app-release.v1',
      'synthetic': false,
      'environment': 'live',
      'channel': channel,
      'version': version,
      'epoch': nativeBuild,
      'app_version': channel == 'stable' ? 'APP-$version' : 'APP-$nativeBuild',
      'artifacts': [
        {
          'kind': 'apk',
          'platform': 'android',
          'file': 'MeshMapper-$nativeBuild.apk',
          'sha256': sha,
          'publisher': 'net.meshmapper.app',
          'native_build': '$nativeBuild',
          'signer': 'a' * 64,
          'signer_source': 'apk_signature',
          'scan': 'pass',
        },
      ],
    };

void main() {
  group('release guards', () {
    test('api_key_environment_absent: buildConfigurationValid == true', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      final result = bed.dryRun();
      final buildConfigurationValid = result.exitCode == 0;
      expect(buildConfigurationValid, isTrue, reason: _out(result));
      expect(File('${bed.path}/.build_version').existsSync(), isFalse);
      expect(File('${bed.path}/.last_build').existsSync(), isFalse);
    });

    test('all_build_paths: sharedAppKeyDefines == 0', () {
      var sharedAppKeyDefines = 0;
      var personalDefines = 0;
      for (final path in _buildPaths) {
        final text = File('$_repo/$path').readAsStringSync();
        sharedAppKeyDefines += _sharedKeyDefine.allMatches(text).length;
        sharedAppKeyDefines += _sharedKeyRead.allMatches(text).length;
        personalDefines += _personalDefine.allMatches(text).length;
      }

      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      final result = bed.dryRun(extra: _retiredKey);
      final planned = _plannedBuilds(_out(result));
      for (final command in planned) {
        sharedAppKeyDefines += _sharedKeyDefine.allMatches(command).length;
        personalDefines += _personalDefine.allMatches(command).length;
        final names = RegExp(r'--dart-define="?([A-Z_]+)=')
            .allMatches(command)
            .map((m) => m.group(1))
            .toSet();
        expect(names, {'APP_VERSION', 'MESH_MAPPER_BUILD'}, reason: command);
      }

      expect(sharedAppKeyDefines, 0);
      expect(personalDefines, 0);
      expect(result.exitCode, 0, reason: _out(result));
      expect(_out(result), isNot(contains('synthetic-retired-key')));
      expect(planned.map((c) => c.split(' ')[2]).toList(),
          ['apk', 'appbundle', 'ipa']);
    });

    test('saved_dev_key_upgrade: effectiveServer == dev', () async {
      ServerConfig.resetForTest();
      addTearDown(ServerConfig.resetForTest);
      final directory = await Directory.systemTemp.createTemp('rg_hive');
      Hive.init(directory.path);
      addTearDown(() async {
        await Hive.close();
        await directory.delete(recursive: true);
      });
      final preferences =
          await Hive.openBox(ServerSettingsStore.preferencesBoxName);
      await preferences.put('preferences', {'developerModeEnabled': true});
      await preferences.put(ServerSettingsStore.settingsKey, {'dev': true});
      final keys = _RetiredKey()..value = 'synthetic-retired-dev-key';

      final settings = await ServerSettingsStore(keys: keys).applyAtStartup();
      final effectiveServer = ServerConfig.environment;

      expect(effectiveServer, ServerEnvironment.dev);
      expect(settings.dev, isTrue);
      if (ServerConfig.isAlpha) {
        // Alpha pins Dev without opening or migrating developer settings.
        expect(keys.reads, 0);
        expect(keys.value, 'synthetic-retired-dev-key');
        ServerConfig.useLive();
        expect(ServerConfig.environment, ServerEnvironment.dev);
      } else {
        expect(keys.value, isNull, reason: 'the saved key is retired');
      }
      expect(ServerConfig.apiKey, isEmpty);
    });

    test('delivered_beta_and_stable: uniqueReleaseMapping == true', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      bed.write(
          'beta.json',
          jsonEncode(_record(
              channel: 'beta', nativeBuild: 1797000001, sha: '1' * 64)));
      bed.write(
          'stable.json',
          jsonEncode(_record(
              channel: 'stable', nativeBuild: 1797000002, sha: '2' * 64)));
      // The beta artifact delivered again as the stable release.
      bed.write(
          'promoted.json',
          jsonEncode(_record(
              channel: 'stable', nativeBuild: 1797000001, sha: '1' * 64)));

      final separate = bed.run('python3', [
        'tool/check_app_artifacts.py',
        'manifest',
        '--environment',
        'live',
        '--confirm',
        'apk',
        'beta.json',
        'stable.json',
      ]);
      expect(separate.exitCode, 0, reason: _out(separate));
      final manifest = jsonDecode(separate.stdout as String) as Map;
      final releases = (manifest['releases'] as List).cast<Map>();
      final identities = {
        for (final r in releases)
          '${r['platform']}|${r['publisher']}|${r['signer']}|${r['native_build']}':
              r['channel'],
      };
      final uniqueReleaseMapping = identities.length == releases.length;
      expect(uniqueReleaseMapping, isTrue);
      expect(identities.values.toSet(), {'beta', 'stable'});
      expect(manifest['environment'], 'live');

      final ambiguous = bed.run('python3', [
        'tool/check_app_artifacts.py',
        'manifest',
        '--environment',
        'live',
        '--confirm',
        'apk',
        'beta.json',
        'promoted.json',
      ]);
      expect(ambiguous.exitCode, isNot(0), reason: _out(ambiguous));
      expect(ambiguous.stdout, isNot(contains('"releases"')));
    });
  });

  group('official build guards', () {
    test('an official iOS release carries the App Attest environment', () {
      final project = File('$_repo/ios/Runner.xcodeproj/project.pbxproj')
          .readAsStringSync();
      expect(
          RegExp(r'APP_ATTEST_ENVIRONMENT = production;')
              .allMatches(project)
              .length,
          2,
          reason: 'Release and Profile of the Runner');

      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      final stripped = project.replaceAll(
          RegExp(r'^\s*APP_ATTEST_ENVIRONMENT = production;\n',
              multiLine: true),
          '');
      bed.write('ios/Runner.xcodeproj/project.pbxproj', stripped);
      final refused = bed.dryRun(extra: _retiredKey);
      expect(refused.exitCode, isNot(0), reason: _out(refused));
      expect(_out(refused), contains('APP_ATTEST_ENVIRONMENT'));

      bed.write(
          'Runner.app/Info.plist',
          '<?xml version="1.0"?>\n'
              '<plist version="1.0"><dict>'
              '<key>CFBundleIdentifier</key><string>net.meshmapper.app</string>'
              '</dict></plist>\n');
      final scanned = bed.run('python3', [
        'tool/check_app_artifacts.py',
        'scan',
        '--official',
        'Runner.app',
      ]);
      expect(scanned.exitCode, isNot(0), reason: _out(scanned));
      expect(_out(scanned), contains('app-attest'));
    });

    test('an iOS release or upload needs the signed App Attest entitlement',
        () {
      final bed = _Bed([..._buildFiles, 'upload_ios.sh']);
      addTearDown(bed.dispose);
      void app(String dir, List<int> runner, {bool codeResources = false}) {
        bed.write('$dir/Info.plist', _officialPlist);
        bed.write(
            '$dir/Frameworks/App.framework/App', 'ELF $buildFlavorMarker');
        bed.writeBytes('$dir/Runner', runner);
        if (codeResources) {
          bed.write('$dir/_CodeSignature/CodeResources', '<plist/>');
        }
      }

      ProcessResult scan(String dir, {bool marked = false}) =>
          bed.run('python3', [
            'tool/check_app_artifacts.py',
            'scan',
            '--official',
            if (marked) '--unsigned-test-build',
            dir,
          ]);

      app('release/Runner.app',
          _macho(signed: true, entitlement: 'production'));
      final release = scan('release/Runner.app');
      expect(release.exitCode, 0, reason: _out(release));

      // Signed without the entitlement: refused, marked unsigned or not.
      app('signed/Runner.app', _macho(signed: true), codeResources: true);
      for (final marked in [false, true]) {
        final refused = scan('signed/Runner.app', marked: marked);
        expect(refused.exitCode, isNot(0), reason: _out(refused));
        expect(_out(refused), contains('app-attest'));
      }

      // An unsigned local test build passes only when marked, and says so.
      app('local/Runner.app', _macho());
      final unmarked = scan('local/Runner.app');
      expect(unmarked.exitCode, isNot(0), reason: _out(unmarked));
      expect(_out(unmarked), contains('app-attest'));
      final marked = scan('local/Runner.app', marked: true);
      expect(marked.exitCode, 0, reason: _out(marked));
      expect(marked.stdout as String, startsWith('PASS-UNSIGNED Runner.app'));
      expect(_out(marked), contains('never release or upload'));

      // The upload takes no mark: the same unsigned build is refused before
      // any credential is read. Build.sh scans its IPA without the mark too.
      app('Runner.xcarchive/Products/Applications/Runner.app', _macho());
      final upload = bed.run('bash', ['upload_ios.sh', 'Runner.xcarchive']);
      expect(upload.exitCode, isNot(0));
      expect(_out(upload), contains('app-attest'));
      expect(_out(upload), isNot(contains('ASC_KEY_ID')));
      for (final script in ['Build.sh', 'upload_ios.sh']) {
        expect(File('$_repo/$script').readAsStringSync(),
            isNot(contains('--unsigned')),
            reason: script);
      }
    });

    test('a store build never carries the personal signing switch', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      for (final extra in [
        {'PERSONAL_CLIENT': 'true'},
        {'DART_DEFINES': base64.encode(utf8.encode('PERSONAL_CLIENT=true'))},
      ]) {
        final refused = bed.dryRun(extra: {..._retiredKey, ...extra});
        expect(refused.exitCode, isNot(0), reason: _out(refused));
      }

      bed.write('fixture/config.txt',
          'DART_DEFINES=${base64.encode(utf8.encode('PERSONAL_CLIENT=true'))}');
      final scanned = bed.run('python3', [
        'tool/check_app_artifacts.py',
        'scan',
        'fixture',
      ]);
      expect(scanned.exitCode, isNot(0), reason: _out(scanned));
      expect(_out(scanned), contains('personal-define'));
    });

    test('a personal build is visible in the compiled app', () {
      // The define name is folded away by the compiler, so the flavour is
      // compiled in as text the scanner can read in the built artifact.
      expect(personalClientBuild, isFalse);
      expect(buildFlavorMarker, 'MM-BUILD-FLAVOR:official');
      expect(File('$_repo/lib/main.dart').readAsStringSync(),
          contains(r'$buildFlavorMarker'),
          reason: 'logged at startup, so every build compiles it in');
      expect(
          File('$_repo/lib/services/app_auth/grant_coordinator.dart')
              .readAsStringSync(),
          contains('this.personalBuild = personalClientBuild'));

      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      ProcessResult scan(String dir, String code, {bool official = true}) {
        bed.write('$dir/lib/arm64-v8a/libapp.so', code);
        return bed.run('python3', [
          'tool/check_app_artifacts.py',
          'scan',
          if (official) '--official',
          dir,
        ]);
      }

      final official = scan('official', 'ELF $buildFlavorMarker');
      expect(official.exitCode, 0, reason: _out(official));
      final personal = scan('personal',
          'ELF ${buildFlavorMarker.replaceFirst('official', 'personal')}',
          official: false);
      expect(personal.exitCode, isNot(0), reason: _out(personal));
      expect(_out(personal), contains('personal-build'));
      final unmarked = scan('unmarked', 'ELF snapshot');
      expect(unmarked.exitCode, isNot(0), reason: _out(unmarked));
      expect(_out(unmarked), contains('build-flavor'));
    });

    test('the artifact scanner passes its own self-test', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      final result =
          bed.run('python3', ['tool/check_app_artifacts.py', '--self-test']);
      expect(result.exitCode, 0, reason: _out(result));
    });
  });

  group('release tools follow the build record', () {
    test('TestFlight notes default to the native build, not the API epoch', () {
      final bed = _Bed(['set_whats_new.sh']);
      addTearDown(bed.dispose);
      bed.write('.last_build',
          'EPOCH=1797000000\nNATIVE_BUILD=1797000123\nCHANNEL=beta\n');
      bed.write('notes.txt', 'Synthetic notes.\n');
      final result =
          bed.run('bash', ['set_whats_new.sh', '--notes-file', 'notes.txt']);
      expect(result.exitCode, isNot(0), reason: 'no store credentials');
      expect(_out(result), contains('Build number: 1797000123'));
      expect(_out(result), contains('ASC_KEY_ID'));
    });

    test('the iOS upload refuses an archive without App Attest first', () {
      final bed = _Bed(['upload_ios.sh', 'tool/check_app_artifacts.py']);
      addTearDown(bed.dispose);
      bed.write(
          'Runner.xcarchive/Products/Applications/Runner.app/Info.plist',
          '<?xml version="1.0"?>\n<plist version="1.0"><dict>'
              '<key>CFBundleIdentifier</key><string>net.meshmapper.app</string>'
              '</dict></plist>\n');
      final result = bed.run('bash', ['upload_ios.sh', 'Runner.xcarchive']);
      expect(result.exitCode, isNot(0));
      expect(_out(result), contains('app-attest'));
      expect(_out(result), isNot(contains('ASC_KEY_ID')),
          reason: 'the archive is refused before credentials are read');
    });

    test('the iOS upload checks the values named in the release environment',
        () {
      final bed = _Bed(['upload_ios.sh', 'tool/check_app_artifacts.py']);
      addTearDown(bed.dispose);
      const value = 'MM-GUARD-FIXTURE-NOT-A-SECRET';
      const app = 'Runner.xcarchive/Products/Applications/Runner.app';
      bed.write('values.txt', '$value\n');
      bed.write('$app/Info.plist', _officialPlist);
      bed.write('$app/Frameworks/App.framework/App', 'ELF $buildFlavorMarker');
      bed.writeBytes(
          '$app/Runner', _macho(signed: true, entitlement: 'production'));

      final unchecked = bed.run('bash', ['upload_ios.sh', 'Runner.xcarchive']);
      expect(unchecked.exitCode, isNot(0), reason: 'no store credentials');
      expect(_out(unchecked), contains('no secret values were checked'));
      expect(_out(unchecked), contains('ASC_KEY_ID'));

      bed.write(
          '$app/Frameworks/App.framework/App', 'ELF $buildFlavorMarker $value');
      bed.write('home/.meshmapper_release.env',
          'MESHMAPPER_SCAN_SECRETS_FILE=${bed.path}/values.txt\n');
      final leaked = bed.run('bash', ['upload_ios.sh', 'Runner.xcarchive']);
      expect(leaked.exitCode, isNot(0));
      expect(_out(leaked), contains('secret-value'));
      expect(_out(leaked), isNot(contains(value)));
      expect(_out(leaked), isNot(contains('ASC_KEY_ID')),
          reason: 'the archive is refused before credentials are read');
    });

    test('version preflight matches the release record format', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      for (final version in ['2.00.1', '1000000000.1.2']) {
        final result = bed.run('bash',
            ['Build.sh', '--type', 'prod', '--version', version, '--dry-run']);
        expect(result.exitCode, isNot(0), reason: version);
        expect(_out(result), contains('X.Y.Z'));
      }
    });

    test('dry runs show the registration targets without running a hook', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      const hook = 'home/.config/meshmapper/register-release';
      bed.write(hook, '#!/bin/sh\ntouch called\n');
      bed.run('chmod', ['+x', hook]);
      for (final type in ['dev', 'alpha', 'beta', 'prod', 'stable']) {
        final result = bed.run('bash',
            ['Build.sh', '--type', type, '--version', '1.5.0', '--dry-run'],
            extra: _retiredKey);
        expect(result.exitCode, 0, reason: _out(result));
        final target = type == 'dev' || type == 'alpha' ? 'dev' : 'live';
        final lane = type == 'stable' ? 'prod' : type;
        final output = _out(result);
        expect(output, contains('Registration targets: $target\n'));
        expect(output, contains('Release type: $lane\n'));
        expect(output, isNot(contains('dev live')));
        expect(output, isNot(contains('synthetic-store-password')));
        expect(output, isNot(contains('synthetic-retired-key')));
        expect(File('${bed.path}/.last_build').existsSync(), isFalse);
        expect(File('${bed.path}/.build_version').existsSync(), isFalse);
        expect(Directory('${bed.path}/home/Documents').existsSync(), isFalse);
        final planned = _plannedBuilds(output);
        expect(planned, hasLength(3));
        for (final command in planned) {
          expect(command, contains('--dart-define=MESH_MAPPER_BUILD=$lane'));
        }
        expect(File('${bed.path}/called').existsSync(), isFalse);
      }
    });

    test('only a complete rebuild replaces the released files', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      const release = 'home/Documents/MeshMapper_Apps/Andriod/MeshMapper-1.5.0';
      for (final kind in ['apk', 'aab']) {
        bed.write('$release.$kind', 'original');
      }
      bed.write('android/key.properties', '');
      bed.write('build/app/outputs/flutter-apk/app-release.apk', 'replacement');
      bed.write(
          'build/app/outputs/bundle/release/app-release.aab', 'replacement');
      bed.write('tool/check_app_artifacts.py', '''
import pathlib, sys
if sys.argv[1] == 'record':
    for arg in ['--apk', '--aab', '--ipa']:
        assert pathlib.Path(sys.argv[sys.argv.index(arg) + 1]).read_text() == 'replacement'
    pathlib.Path(sys.argv[sys.argv.index('--out') + 1]).write_text('new record')
    assert '--dev-out' not in sys.argv
    assert sys.argv[sys.argv.index('--environment') + 1] == 'live'
''');
      final fake = File('${bed.path}/bin/flutter');
      fake.writeAsStringSync(fake.readAsStringSync().replaceFirst(
          '  *) echo', '  "pub "*|"build "*) exit 0 ;;\n  *) echo'));
      bed.write(
          'bin/pod', '#!/bin/sh\necho "synthetic pod failure" >&2\nexit 1\n');
      bed.run('chmod', ['+x', 'bin/pod']);
      final result =
          bed.run('bash', ['Build.sh', '--type', 'prod', '--version', '1.5.0']);
      expect(result.exitCode, isNot(0));
      expect(_out(result), contains('synthetic pod failure'));
      for (final kind in ['apk', 'aab']) {
        expect(
            File('${bed.path}/$release.$kind').readAsStringSync(), 'original');
      }
      bed.write('bin/pod', '#!/bin/sh\nexit 0\n');
      bed.write('build/ios/ipa/mesh_mapper.ipa', 'replacement');
      final success =
          bed.run('bash', ['Build.sh', '--type', 'prod', '--version', '1.5.0']);
      expect(success.exitCode, 0, reason: _out(success));
      final metadata = File('${bed.path}/.last_build').readAsLinesSync();
      for (final key in [
        'APK_PATH',
        'AAB_PATH',
        'IPA_PATH',
        'RELEASE_RECORD'
      ]) {
        final path = metadata
            .singleWhere((line) => line.startsWith('$key='))
            .substring(key.length + 1);
        expect(File(path).readAsStringSync(),
            key == 'RELEASE_RECORD' ? 'new record' : 'replacement');
      }
      expect(File('${bed.path}/.build_version').readAsStringSync(), '1.5.0\n');
      expect(_out(success), contains('Registration skipped'));

      const hook = 'home/.config/meshmapper/register-release';
      bed.write(hook, r'''#!/bin/sh
set -eu
test "$#" = 1
test -z "${SIGNING_STORE_PASSWORD:-}${ASC_KEY_ID:-}${MESHMAPPER_API_KEY:-}"
test -s "$1"
test -s .last_build
grep -q '^RELEASE_TYPE=beta$' .last_build
grep -q '^REGISTRATION_ENVIRONMENT=live$' .last_build
test ! -e "$(dirname "$1")/dev/$(basename "$1")"
echo "$1" >> calls
exit 9
''');
      bed.run('chmod', ['+x', hook]);
      final pending = bed.run(
          'bash', ['Build.sh', '--type', 'beta', '--version', '1.5.0'],
          extra: {'ASC_KEY_ID': 'private-test-value'});
      expect(pending.exitCode, isNot(0));
      expect(_out(pending), contains('--register-only'));
      final calls = File('${bed.path}/calls');
      final record = calls.readAsLinesSync().single;
      bed.write(hook, '#!/bin/sh\necho "\$1" >> calls\n');
      final retry = bed.run('bash', ['Build.sh', '--register-only', record],
          extra: {'SIGNING_STORE_PASSWORD': '', 'JDK21_HOME': '/missing'});
      expect(retry.exitCode, 0, reason: _out(retry));
      expect(calls.readAsLinesSync(), [record, record]);
      expect(
          bed.run('bash',
              ['Build.sh', '--register-only', record, '--dry-run']).exitCode,
          isNot(0));
      expect(calls.readAsLinesSync(), hasLength(2));
    });

    test('failed releases preserve the last successful version and metadata',
        () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      bed.write('.build_version', '1.4.3\n');
      bed.write('.last_build', 'VERSION_NUMBER=1.4.3\n');
      for (final type in ['dev', 'alpha', 'beta', 'prod']) {
        final result = bed.run('bash', [
          'Build.sh',
          '--type',
          type,
          '--version',
          '1.5.0'
        ], extra: {
          'SIGNING_STORE_FILE': '${bed.path}/unused',
          'SIGNING_KEY_ALIAS': 'sample'
        });
        expect(_out(result), contains('synthetic flutter refuses'));
        expect(result.exitCode, isNot(0));
        expect(
            File('${bed.path}/.build_version').readAsStringSync(), '1.4.3\n');
        expect(File('${bed.path}/.last_build').readAsStringSync(),
            'VERSION_NUMBER=1.4.3\n');
      }
    });

    test('missing Android signing configuration stops before compiling', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      final result =
          bed.run('bash', ['Build.sh', '--type', 'dev', '--version', '1.4.3']);
      expect(result.exitCode, isNot(0));
      expect(_out(result), isNot(contains('synthetic flutter refuses')));
      expect(_out(result), contains('SIGNING_STORE_FILE'));
      expect(_out(result), isNot(contains('synthetic-store-password')));
    });

    test('Build.sh keeps .build_version and .last_build beside itself', () {
      final bed = _Bed(_buildFiles);
      addTearDown(bed.dispose);
      bed.write('.build_version', '1.2.3\n');
      // Started by a relative path from another folder.
      final result = Process.runSync('bash',
          ['../Build.sh', '--type', 'prod', '--version', '9.9.9', '--dry-run'],
          workingDirectory: '${bed.path}/home',
          environment: bed.environment(_retiredKey),
          includeParentEnvironment: false);
      expect(result.exitCode, 0, reason: _out(result));
      expect(_out(result), contains('Current version: 1.2.3'));

      // The build record is written after a real build, so the path it is
      // written to is checked in the script: once the script has changed into
      // its own folder, "$0" no longer names a path from there.
      final lines = File('$_repo/Build.sh').readAsLinesSync();
      final cd = lines.indexWhere((line) => line.startsWith('cd '));
      expect(cd, greaterThan(0));
      final after = lines.skip(cd + 1).join('\n');
      expect(after, isNot(contains(r'$0')));
      for (final name in ['.build_version', '.last_build']) {
        expect(
            RegExp('^[A-Z_]+="\\\$SCRIPT_DIR/${RegExp.escape(name)}"\$',
                    multiLine: true)
                .hasMatch(after),
            isTrue,
            reason: name);
      }
      expect(lines.take(cd + 1).join('\n'),
          contains(r'SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"'));
    });

    test('Build.sh releases an artifact only after it passes the scan', () {
      final script = File('$_repo/Build.sh').readAsStringSync();
      for (final output in [
        'build/app/outputs/flutter-apk/app-release.apk',
        'build/app/outputs/bundle/release/app-release.aab',
        'build/ios/ipa/mesh_mapper.ipa',
      ]) {
        final scanned = script
            .indexOf(RegExp('scan --official "?${RegExp.escape(output)}'));
        final copied = script.indexOf('cp $output');
        expect(scanned, greaterThan(0), reason: output);
        expect(copied, greaterThan(scanned), reason: output);
      }
    });
  });
}
