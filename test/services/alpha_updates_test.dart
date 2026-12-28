import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/alpha_updates.dart';
import 'package:mesh_mapper/services/server_config.dart';
import 'package:mesh_mapper/utils/store_links.dart';

const android = TargetPlatform.android;
const ios = TargetPlatform.iOS;
const apk = 'https://dev.meshmapper.net/alpha/latest.apk';
const testflight = 'https://testflight.apple.com/join/A12b3C45';
const current = 'APP-1798000000';

Map<String, Object> release(String url, [Object build = 1798000001]) =>
    {'version': '1.6.0', 'build_epoch': build, 'url': url};

void main() {
  StoreLink? update(TargetPlatform platform, Object body,
          {String version = current, String? requiredBuild}) =>
      alphaUpdateLink(
        body,
        platform,
        version,
        requiredBuild: requiredBuild,
      );

  for (final (platform, key, url) in [
    (android, 'android', apk),
    (ios, 'ios', testflight),
  ]) {
    final published = {key: release(url)};
    test('$key compares build epoch even at the same release version', () {
      expect(update(platform, published)?.uri.toString(), url);
      expect(update(platform, published, version: 'APP-1798000001'), isNull);
      expect(update(platform, published, version: 'APP-1798000002'), isNull);
      expect(update(platform, published, version: 'APP-1.6.0'), isNull);
      expect(
          update(platform, published, requiredBuild: '1798000001')
              ?.uri
              .toString(),
          url);
      expect(update(platform, published, requiredBuild: '1798000002'), isNull);
    });

    test('$key ignores missing, withdrawn and malformed metadata', () {
      for (final body in [
        {},
        [],
        {key: null},
        {key: 'hidden'},
        {key: release(url, '1798000001')},
        {key: release(url)..remove('version')},
        {key: release(url)..remove('url')},
        {
          key: {...release(url), 'withdrawn': true}
        },
        {
          key: {...release(url), 'published': false}
        },
        {
          key: {...release(url), 'channel': 'internal'}
        },
      ]) {
        expect(update(platform, body), isNull);
      }
      expect(update(platform == android ? ios : android, published), isNull);
      expect(update(TargetPlatform.linux, published), isNull);
    });

    test('$key never offers the other platform, Beta or off-site links', () {
      for (final bad in [
        platform == ios ? apk : testflight,
        'https://testflight.apple.com/join/PXxfr5Jr',
        'https://testflight.apple.com.evil.example/join/A12b3C45',
        'https://meshmapper.net/alpha/latest.apk',
        'https://dev.meshmapper.net@untrusted.example/alpha/latest.apk',
        'http://dev.meshmapper.net/alpha/latest.apk',
        StoreLinks.playStore.uri.toString(),
        StoreLinks.appStore.uri.toString(),
        StoreLinks.githubPrerelease.uri.toString(),
        StoreLinks.testFlight.uri.toString(),
        '$url?redirect',
        '$url#fragment',
        '$url/extra',
        '',
      ]) {
        expect(update(platform, {key: release(bad)}), isNull, reason: bad);
      }
    });
  }

  test(
      'only Alpha contacts the fixed Dev URL, without credentials or redirects',
      () async {
    var calls = 0;
    final client = MockClient((request) async {
      calls++;
      expect(request.method, 'GET');
      expect(request.url.toString(),
          'https://dev.meshmapper.net/alpha/latest.json');
      expect(request.followRedirects, isFalse);
      expect(
          request.headers.keys.map((k) => k.toLowerCase()),
          isNot(
              contains(anyOf('authorization', 'cookie', 'x-api-key', 'dpop'))));
      return http.Response(jsonEncode({'android': release(apk)}), 200);
    });
    final result = await fetchAlphaUpdate(client, android, current);
    expect(calls, ServerConfig.isAlpha ? 1 : 0);
    expect(result?.uri.toString(), ServerConfig.isAlpha ? apk : null);
  });

  if (ServerConfig.isAlpha) {
    for (final platform in [android, ios]) {
      final key = platform.name.toLowerCase();
      final url = platform == android ? apk : testflight;
      final body = jsonEncode({key: release(url)});
      test('$key refresh stays optional across reconnect until Dev refuses',
          () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        var requests = 0;
        final updates = AlphaUpdates(
            createClient: () => MockClient((_) async {
                  requests++;
                  return http.Response(body, 200);
                }));
        expect(await updates.refresh(current), isTrue);
        expect(updates.optional?.uri.toString(), url);
        expect(await updates.refresh(current), isFalse);
        expect(requests, 1);
        expect(await updates.afterRefusal(current, '1798000002'), isNull);
        expect(updates.optional, isNull);
        expect(await updates.refresh(current), isFalse);
        expect(requests, 2);
      });
      test('$key a delayed optional check cannot override a refusal', () async {
        debugDefaultTargetPlatformOverride = platform;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        final lateResponse = Completer<http.Response>();
        var requests = 0;
        final updates = AlphaUpdates(
            createClient: () => MockClient((_) async => ++requests == 1
                ? await lateResponse.future
                : http.Response(body, 200)));
        final optional = updates.refresh(current);
        final required = await updates.afterRefusal(current, '1798000001');
        expect(required?.uri.toString(), url);
        lateResponse.complete(http.Response(body, 200));
        expect(await optional, isFalse);
        expect(updates.optional, isNull);
      });
    }

    test(
        'redirects, missing publication, malformed data and timeouts are optional',
        () async {
      for (final response in [
        http.Response(jsonEncode({'android': release(apk)}), 302),
        http.Response('{}', 404),
        http.Response('null', 200),
        http.Response('bad json', 200),
        http.Response('a' * 17000, 200),
      ]) {
        expect(
            await fetchAlphaUpdate(
                MockClient((_) async => response), android, current),
            isNull);
      }
      expect(
          await fetchAlphaUpdate(
              MockClient((_) async => throw http.ClientException('offline')),
              android,
              current),
          isNull);
      expect(
          await fetchAlphaUpdate(
              MockClient((_) => Completer<http.Response>().future),
              android,
              current,
              timeout: const Duration(milliseconds: 5)),
          isNull);
    });
  }
}
