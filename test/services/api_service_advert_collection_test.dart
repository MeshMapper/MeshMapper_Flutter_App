import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mesh_mapper/services/api_service.dart';

/// Advert collection rides one `/auth` key, `advert_collection`. Its
/// PRESENCE is the gate (the scope discovery precedent): a server that
/// predates the ADVERT item never sends it, and must never be sent one.
void main() {
  Future<ApiService> authed(Map<String, dynamic> extra) async {
    final api = ApiService(
      client: MockClient((request) async {
        if (request.url.path.endsWith('/auth')) {
          return http.Response(
              json.encode({
                'success': true,
                'session_id': 'BWI-20261212-0001',
                'tx_allowed': true,
                'rx_allowed': true,
                'expires_at':
                    DateTime.now().millisecondsSinceEpoch ~/ 1000 + 300,
                ...extra,
              }),
              200);
        }
        return http.Response('{}', 404);
      }),
    );
    await api.requestAuth(
      reason: 'connect',
      publicKey: 'AB' * 32,
      lat: 39.40,
      lon: -76.60,
    );
    return api;
  }

  test('key absent: not offered', () async {
    expect((await authed({})).advertCollectionOffered, isFalse);
  });

  test('key present, whatever its value: offered', () async {
    expect((await authed({'advert_collection': true})).advertCollectionOffered,
        isTrue);
    expect((await authed({'advert_collection': false})).advertCollectionOffered,
        isTrue);
  });

  test('clearing the session withdraws the offer', () async {
    final api = await authed({'advert_collection': true});

    api.clearSession();

    expect(api.advertCollectionOffered, isFalse);
  });
}
