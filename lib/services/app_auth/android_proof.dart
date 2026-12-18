import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'auth_store.dart';
import 'models.dart';
import 'native_keys.dart';

/// The caller persists the operation and aliases before requesting a proof.
/// Keep the same checkpoint through HTTP retries and lost-result recovery.
class AndroidProof {
  const AndroidProof({NativeKeys keys = const NativeKeys()}) : _keys = keys;

  final NativeKeys _keys;

  static bool needsRotation({
    required DateTime now,
    required DateTime? evidenceDue,
    required bool updated,
  }) =>
      updated || evidenceDue == null || !now.isBefore(evidenceDue);

  /// Reserve a distinct alias on update or expiry. The current private key
  /// is still required for rotation. A pending result must be resolved first.
  Future<AuthOperation> stageRotation(AuthStore store,
      {required String opId}) async {
    const denied = NativeKeyException(NativeKeyFailure.denied);
    final state = store.state;
    if (state == null ||
        state.installId == null ||
        state.pendingOperation != null ||
        state.provider == AuthProvider.apple) {
      throw denied;
    }
    final current =
        await _keys.readRequestKey(store.audience, state.requestKeyAlias);
    if (!store.isOpen || store.state != state) throw denied;
    final operation = AuthOperation.fromJson({
      'action': 'rotate',
      'environment': store.server.name,
      'platform': 'android',
      'op_id': opId,
      'old_key_thumbprint': current.jwk.thumbprint,
    });
    await store.replace(
        InstallationState(
          requestKeyAlias: state.requestKeyAlias,
          proposedRequestKeyAlias:
              NativeKeyAlias.reserve(store.audience, NativeKeyKind.request),
          provider: state.provider,
          installId: state.installId,
          generation: state.generation,
          approvalId: state.approvalId,
          requestId: state.requestId,
          pendingOperation: operation,
        ),
        basedOn: state);
    return operation;
  }

  /// A local platform error carries no permission to change methods. The
  /// platform's own "cannot attest here" is not an error and is handled by
  /// the coordinator, before anything is sent.
  static bool offerPortal(AuthStatusReply? decision) =>
      decision?.status == AuthStatus.verificationUnsupported;

  /// For denial-only recovery of a lost unsupported verdict, sign a fresh
  /// recovery challenge with the retained previous key. Never use a grant
  /// from this path. Ordinary recovery uses the proposed key alone.
  Future<Map<String, Object>> prepare({
    required AuthStore store,
    required AuthChallenge challenge,
    required DateTime Function() now,
    bool recoverUnsupported = false,
  }) async {
    const denied = NativeKeyException(NativeKeyFailure.denied);
    final state = store.state;
    final original = state?.pendingOperation;
    final op = state?.recoveryOperation ?? original;
    if (state == null ||
        original == null ||
        op == null ||
        challenge.provider != AuthProvider.android ||
        challenge.audience != store.audience ||
        challenge.installIdOrEmpty != (state.installId ?? '') ||
        challenge.generation < state.generation ||
        op.platform != AuthPlatform.android ||
        op.purpose != challenge.purpose ||
        !const {AuthPurpose.enroll, AuthPurpose.rotate, AuthPurpose.renew}
            .contains(original.purpose) ||
        original.toJson().containsKey('approval_id')) {
      throw denied;
    }
    final rotate = original.purpose == AuthPurpose.rotate;
    final recover = op.purpose == AuthPurpose.recover;
    final fresh = !recover && (rotate || op.purpose == AuthPurpose.enroll);
    final alias = rotate && !recoverUnsupported
        ? state.proposedRequestKeyAlias
        : state.requestKeyAlias;
    if (alias == null ||
        recoverUnsupported &&
            (!recover || !rotate || state.provider != AuthProvider.android)) {
      throw denied;
    }
    void check() {
      if (!store.isOpen ||
          store.state != state ||
          now().millisecondsSinceEpoch ~/ 1000 >= challenge.expiresAt) {
        throw denied;
      }
    }

    check();
    final c = challenge.challengeBytes(op);
    final key = fresh
        ? await _keys.createRequestKey(
            store.audience, Uint8List.fromList(sha256.convert(c).bytes),
            alias: alias, challengeContext: c)
        : await _keys.readRequestKey(store.audience, alias);
    check();
    final chain = key.certificateChain;
    if (fresh &&
            (chain == null ||
                chain.length < 4 ||
                chain.length > 5 ||
                chain.any((cert) => cert.length > 16384)) ||
        !fresh && chain != null ||
        rotate &&
            (key.jwk.thumbprint == original.toJson()['old_key_thumbprint']) !=
                recoverUnsupported) {
      throw denied;
    }
    final bytes = challenge.evidenceBytes(op, key.jwk);
    final fields = <String, Object>{
      'jwk': key.jwk.toJson(),
      if (chain != null) 'evidence': chain.map(authBase64Url).toList(),
      'signature': authBase64Url(
          await _keys.sign(alias, bytes, purpose: SignaturePurpose.enrollment)),
    };
    check();
    if (rotate && !recover) {
      fields['old_signature'] = authBase64Url(await _keys.sign(
          state.requestKeyAlias, bytes,
          purpose: SignaturePurpose.rotationPrevious));
      check();
    }
    return fields;
  }
}
