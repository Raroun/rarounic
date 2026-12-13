// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart' as crypto;
import 'package:libsignal_protocol_dart/libsignal_protocol_dart.dart';
import 'package:xml/xml.dart';

import '../db/local_database.dart';

/// Legacy OMEMO 0.3 namespace used by Conversations, Dino, Gajim, Monal, etc.
const String omemoNs = 'eu.siacs.conversations.axolotl';
const String omemoDeviceListNode = '$omemoNs.devicelist';
const String omemoBundleNodePrefix = '$omemoNs.bundles:';
const String omemoFallbackBody =
    "I sent you an OMEMO encrypted message but your client doesn't seem to support that.";

/// Storage abstraction so OMEMO works with SQLite in production and in-memory in unit tests.
abstract class OmemoStorageBackend {
  Future<String?> get(String bucket, String key);
  Future<void> set(String bucket, String key, String value);
  Future<void> delete(String bucket, String key);
  Future<Map<String, String>> getBucket(String bucket);
  Future<void> clearAll();
}

class SqliteOmemoStorageBackend implements OmemoStorageBackend {
  SqliteOmemoStorageBackend(this._db, String accountBareJid)
      : _accountBareJid = accountBareJid.toLowerCase();

  final LocalDatabase _db;
  final String _accountBareJid;

  @override
  Future<String?> get(String bucket, String key) =>
      _db.getOmemoEntry(_accountBareJid, bucket, key);

  @override
  Future<void> set(String bucket, String key, String value) =>
      _db.setOmemoEntry(_accountBareJid, bucket, key, value);

  @override
  Future<void> delete(String bucket, String key) =>
      _db.deleteOmemoEntry(_accountBareJid, bucket, key);

  @override
  Future<Map<String, String>> getBucket(String bucket) =>
      _db.getOmemoBucket(_accountBareJid, bucket);

  @override
  Future<void> clearAll() => _db.clearOmemoAccount(_accountBareJid);
}

class InMemoryOmemoStorageBackend implements OmemoStorageBackend {
  final Map<String, Map<String, String>> _store = {};

  @override
  Future<String?> get(String bucket, String key) async => _store[bucket]?[key];

  @override
  Future<void> set(String bucket, String key, String value) async {
    (_store[bucket] ??= {})[key] = value;
  }

  @override
  Future<void> delete(String bucket, String key) async {
    _store[bucket]?.remove(key);
  }

  @override
  Future<Map<String, String>> getBucket(String bucket) async =>
      Map<String, String>.from(_store[bucket] ?? const {});

  @override
  Future<void> clearAll() async => _store.clear();
}

/// Represents a public OMEMO X3DH PreKey Bundle (published on PEP node
/// `eu.siacs.conversations.axolotl.bundles:<deviceId>`).
class OmemoBundle {
  const OmemoBundle({
    required this.deviceId,
    required this.signedPreKeyId,
    required this.signedPreKeyPublic,
    required this.signedPreKeySignature,
    required this.identityKey,
    required this.preKeys,
  });

  final int deviceId;
  final int signedPreKeyId;
  final Uint8List signedPreKeyPublic;
  final Uint8List signedPreKeySignature;
  final Uint8List identityKey;
  final Map<int, Uint8List> preKeys;

  String toXmlString() {
    final buf = StringBuffer()
      ..write('<bundle xmlns="$omemoNs">')
      ..write(
        '<signedPreKeyPublic signedPreKeyId="$signedPreKeyId">'
        '${base64Encode(signedPreKeyPublic)}'
        '</signedPreKeyPublic>',
      )
      ..write(
        '<signedPreKeySignature>${base64Encode(signedPreKeySignature)}</signedPreKeySignature>',
      )
      ..write('<identityKey>${base64Encode(identityKey)}</identityKey>')
      ..write('<prekeys>');
    for (final entry in preKeys.entries) {
      buf.write(
        '<preKeyPublic preKeyId="${entry.key}">${base64Encode(entry.value)}</preKeyPublic>',
      );
    }
    buf.write('</prekeys></bundle>');
    return buf.toString();
  }

  static OmemoBundle? parseFromElement(XmlElement container, int deviceId) {
    final bundleEl = container.name.local == 'bundle'
        ? container
        : container.descendants
            .whereType<XmlElement>()
            .where((e) => e.name.local == 'bundle')
            .firstOrNull;
    if (bundleEl == null) return null;

    final spkEl =
        bundleEl.childElements.where((e) => e.name.local == 'signedPreKeyPublic').firstOrNull;
    final spkSigEl =
        bundleEl.childElements.where((e) => e.name.local == 'signedPreKeySignature').firstOrNull;
    final ikEl = bundleEl.childElements.where((e) => e.name.local == 'identityKey').firstOrNull;
    final prekeysEl = bundleEl.childElements.where((e) => e.name.local == 'prekeys').firstOrNull;
    if (spkEl == null || spkSigEl == null || ikEl == null || prekeysEl == null) return null;

    final spkId = int.tryParse(spkEl.getAttribute('signedPreKeyId') ?? '');
    if (spkId == null) return null;

    try {
      final spkPub = _normalizeDjbPublicKey(_decodeB64(spkEl.innerText));
      final spkSig = _decodeB64(spkSigEl.innerText);
      final ikPub = _normalizeDjbPublicKey(_decodeB64(ikEl.innerText));
      final preKeys = <int, Uint8List>{};
      for (final pk in prekeysEl.childElements.where((e) => e.name.local == 'preKeyPublic')) {
        final pkId = int.tryParse(pk.getAttribute('preKeyId') ?? '');
        if (pkId == null) continue;
        final decoded = _normalizeDjbPublicKey(_decodeB64(pk.innerText));
        if (decoded.length == 33) {
          preKeys[pkId] = decoded;
        }
      }
      if (preKeys.isEmpty) return null;
      return OmemoBundle(
        deviceId: deviceId,
        signedPreKeyId: spkId,
        signedPreKeyPublic: spkPub,
        signedPreKeySignature: spkSig,
        identityKey: ikPub,
        preKeys: preKeys,
      );
    } catch (_) {
      return null;
    }
  }

  /// Ensures Curve25519 public keys carry the Signal 0x05 DJB type prefix (33 bytes).
  static Uint8List _normalizeDjbPublicKey(Uint8List raw) {
    if (raw.length == 32) {
      return Uint8List.fromList([0x05, ...raw]);
    }
    return raw;
  }

  static Uint8List _decodeB64(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    return Uint8List.fromList(base64Decode(cleaned));
  }
}

/// Human-readable OMEMO device fingerprint (Conversations 8x8 hex group format).
class OmemoDeviceFingerprint {
  const OmemoDeviceFingerprint({
    required this.bareJid,
    required this.deviceId,
    required this.fingerprint,
    required this.isOwnDevice,
    required this.hasSession,
  });

  final String bareJid;
  final int deviceId;
  final String fingerprint;
  final bool isOwnDevice;
  final bool hasSession;
}

class OmemoEncryptResult {
  const OmemoEncryptResult({
    this.encryptedXml,
    this.encryptedDeviceCount = 0,
    this.error,
  });

  final String? encryptedXml;
  final int encryptedDeviceCount;
  final String? error;

  bool get isSuccess => encryptedXml != null && encryptedDeviceCount > 0;
}

enum OmemoDecryptStatus {
  success,
  keyTransportOnly,
  notForThisDevice,
  duplicateOrAlreadyDecrypted,
  error,
}

class OmemoDecryptResult {
  const OmemoDecryptResult({
    required this.status,
    this.plaintext,
    this.senderDeviceId,
    this.needsBundleRepublish = false,
    this.error,
  });

  final OmemoDecryptStatus status;
  final String? plaintext;
  final int? senderDeviceId;
  final bool needsBundleRepublish;
  final String? error;
}

/// Formats a serialized 33-byte (0x05 + 32-byte key) or 32-byte Signal IdentityKey
/// in the exact 8x8 lowercase hex format displayed by Conversations, Dino & Gajim.
String formatOmemoFingerprint(Uint8List serializedKey) {
  final raw = (serializedKey.length == 33 && serializedKey[0] == 0x05)
      ? serializedKey.sublist(1)
      : serializedKey;
  final hex = raw.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final groups = <String>[];
  for (var i = 0; i < hex.length; i += 8) {
    final end = (i + 8 <= hex.length) ? i + 8 : hex.length;
    groups.add(hex.substring(i, end));
  }
  return groups.join(' ');
}

/// Persistent SignalProtocolStore backed by [OmemoStorageBackend] with in-memory
/// caching and Blind Trust Before Verification (BTBV).
class PersistentSignalProtocolStore extends SignalProtocolStore {
  PersistentSignalProtocolStore(
    this._storage, {
    required this._identityKeyPair,
    required this._localRegistrationId,
  });

  final OmemoStorageBackend _storage;
  final IdentityKeyPair _identityKeyPair;
  final int _localRegistrationId;

  final Map<int, PreKeyRecord> _preKeys = {};
  final Map<int, SignedPreKeyRecord> _signedPreKeys = {};
  final Map<String, SessionRecord> _sessions = {};
  final Map<String, IdentityKey> _identities = {};

  static String _addrKey(SignalProtocolAddress addr) =>
      '${addr.getName().toLowerCase()}:${addr.getDeviceId()}';

  Future<void> loadAllFromStorage() async {
    final pkMap = await _storage.getBucket('prekeys');
    for (final e in pkMap.entries) {
      final id = int.tryParse(e.key);
      if (id == null) continue;
      try {
        _preKeys[id] = PreKeyRecord.fromBuffer(base64Decode(e.value));
      } catch (_) {}
    }

    final spkMap = await _storage.getBucket('signed_prekeys');
    for (final e in spkMap.entries) {
      final id = int.tryParse(e.key);
      if (id == null) continue;
      try {
        _signedPreKeys[id] = SignedPreKeyRecord.fromSerialized(base64Decode(e.value));
      } catch (_) {}
    }

    final sessMap = await _storage.getBucket('sessions');
    for (final e in sessMap.entries) {
      try {
        _sessions[e.key] = SessionRecord.fromSerialized(base64Decode(e.value));
      } catch (_) {}
    }

    final idMap = await _storage.getBucket('identities');
    for (final e in idMap.entries) {
      try {
        _identities[e.key] = IdentityKey.fromBytes(base64Decode(e.value), 0);
      } catch (_) {}
    }
  }

  Map<int, PreKeyRecord> get allPreKeys => Map.unmodifiable(_preKeys);
  Map<int, SignedPreKeyRecord> get allSignedPreKeys => Map.unmodifiable(_signedPreKeys);
  Map<String, IdentityKey> get allRemoteIdentities => Map.unmodifiable(_identities);

  // ---- IdentityKeyStore ----

  @override
  Future<IdentityKeyPair> getIdentityKeyPair() async => _identityKeyPair;

  @override
  Future<int> getLocalRegistrationId() async => _localRegistrationId;

  @override
  Future<bool> saveIdentity(SignalProtocolAddress address, IdentityKey? identityKey) async {
    if (identityKey == null) return false;
    final key = _addrKey(address);
    final existing = _identities[key];
    final changed = existing != null && existing != identityKey;
    _identities[key] = identityKey;
    await _storage.set('identities', key, base64Encode(identityKey.serialize()));
    return changed;
  }

  @override
  Future<bool> isTrustedIdentity(
    SignalProtocolAddress address,
    IdentityKey? identityKey,
    Direction direction,
  ) async {
    // Blind Trust Before Verification (BTBV): automatically trust newly discovered
    // devices (matching Conversations default behavior) while recording fingerprints
    // for manual verification in the UI.
    return true;
  }

  @override
  Future<IdentityKey?> getIdentity(SignalProtocolAddress address) async =>
      _identities[_addrKey(address)];

  // ---- PreKeyStore ----

  @override
  Future<PreKeyRecord> loadPreKey(int preKeyId) async {
    final record = _preKeys[preKeyId];
    if (record == null) {
      throw InvalidKeyIdException('No such preKeyId: $preKeyId');
    }
    return record;
  }

  @override
  Future<void> storePreKey(int preKeyId, PreKeyRecord record) async {
    _preKeys[preKeyId] = record;
    await _storage.set('prekeys', '$preKeyId', base64Encode(record.serialize()));
  }

  @override
  Future<bool> containsPreKey(int preKeyId) async => _preKeys.containsKey(preKeyId);

  @override
  Future<void> removePreKey(int preKeyId) async {
    _preKeys.remove(preKeyId);
    await _storage.delete('prekeys', '$preKeyId');
  }

  // ---- SignedPreKeyStore ----

  @override
  Future<SignedPreKeyRecord> loadSignedPreKey(int signedPreKeyId) async {
    final record = _signedPreKeys[signedPreKeyId];
    if (record == null) {
      throw InvalidKeyIdException('No such signedPreKeyId: $signedPreKeyId');
    }
    return record;
  }

  @override
  Future<List<SignedPreKeyRecord>> loadSignedPreKeys() async =>
      _signedPreKeys.values.toList();

  @override
  Future<void> storeSignedPreKey(int signedPreKeyId, SignedPreKeyRecord record) async {
    _signedPreKeys[signedPreKeyId] = record;
    await _storage.set('signed_prekeys', '$signedPreKeyId', base64Encode(record.serialize()));
  }

  @override
  Future<bool> containsSignedPreKey(int signedPreKeyId) async =>
      _signedPreKeys.containsKey(signedPreKeyId);

  @override
  Future<void> removeSignedPreKey(int signedPreKeyId) async {
    _signedPreKeys.remove(signedPreKeyId);
    await _storage.delete('signed_prekeys', '$signedPreKeyId');
  }

  // ---- SessionStore ----

  @override
  Future<SessionRecord> loadSession(SignalProtocolAddress address) async {
    final existing = _sessions[_addrKey(address)];
    if (existing != null) {
      return SessionRecord.fromSerialized(existing.serialize());
    }
    return SessionRecord();
  }

  @override
  Future<List<int>> getSubDeviceSessions(String name) async {
    final prefix = '${name.toLowerCase()}:';
    final ids = <int>[];
    for (final k in _sessions.keys) {
      if (k.startsWith(prefix)) {
        final id = int.tryParse(k.substring(prefix.length));
        if (id != null && id != 1) ids.add(id);
      }
    }
    return ids;
  }

  @override
  Future<void> storeSession(SignalProtocolAddress address, SessionRecord record) async {
    final key = _addrKey(address);
    final bytes = record.serialize();
    _sessions[key] = SessionRecord.fromSerialized(bytes);
    await _storage.set('sessions', key, base64Encode(bytes));
  }

  @override
  Future<bool> containsSession(SignalProtocolAddress address) async {
    final s = _sessions[_addrKey(address)];
    return s != null && !s.isFresh();
  }

  @override
  Future<void> deleteSession(SignalProtocolAddress address) async {
    final key = _addrKey(address);
    _sessions.remove(key);
    await _storage.delete('sessions', key);
  }

  @override
  Future<void> deleteAllSessions(String name) async {
    final prefix = '${name.toLowerCase()}:';
    final keys = _sessions.keys.where((k) => k.startsWith(prefix)).toList();
    for (final k in keys) {
      _sessions.remove(k);
      await _storage.delete('sessions', k);
    }
  }
}

/// High-level XEP-0384 Legacy OMEMO (`eu.siacs.conversations.axolotl`) engine.
/// Handles key generation, PEP XML serialization/parsing, X3DH session establishment,
/// Signal Double Ratchet encryption/decryption, and AES-128-GCM message payloads.
class OmemoManager {
  OmemoManager({
    required String ownBareJid,
    required this._storage,
  }) : ownBareJid = ownBareJid.toLowerCase();

  final String ownBareJid;
  final OmemoStorageBackend _storage;
  final Random _rng = Random.secure();

  late int _ownDeviceId;
  late int _signedPreKeyId;
  late int _nextPreKeyId;
  late PersistentSignalProtocolStore _store;
  bool _initialized = false;

  /// Cached PEP devicelists: bareJid -> list of active device IDs.
  final Map<String, List<int>> _deviceLists = {};

  /// Per-chat OMEMO toggle persisted locally.
  final Set<String> _enabledChats = {};

  bool get isInitialized => _initialized;
  int get ownDeviceId => _ownDeviceId;
  Set<String> get enabledChats => Set.unmodifiable(_enabledChats);

  Future<String> getOwnFingerprint() async {
    final kp = await _store.getIdentityKeyPair();
    return formatOmemoFingerprint(kp.getPublicKey().serialize());
  }

  Future<void> initialize() async {
    if (_initialized) return;

    final savedDeviceId = int.tryParse(await _storage.get('meta', 'device_id') ?? '');
    final savedRegId = int.tryParse(await _storage.get('meta', 'registration_id') ?? '');
    final savedIk = await _storage.get('meta', 'identity_key_pair');
    _signedPreKeyId = int.tryParse(await _storage.get('meta', 'signed_prekey_id') ?? '') ?? 1;
    _nextPreKeyId = int.tryParse(await _storage.get('meta', 'next_prekey_id') ?? '') ?? 1;

    IdentityKeyPair identityKeyPair;
    int registrationId;

    if (savedDeviceId != null && savedIk != null && savedIk.isNotEmpty) {
      _ownDeviceId = savedDeviceId;
      registrationId = savedRegId ?? savedDeviceId;
      identityKeyPair = IdentityKeyPair.fromSerialized(base64Decode(savedIk));
    } else {
      // Generate fresh 31-bit positive OMEMO device ID (1 .. 2^31 - 1)
      _ownDeviceId = 1 + _rng.nextInt(0x7fffffff - 1);
      registrationId = generateRegistrationId(false);
      identityKeyPair = generateIdentityKeyPair();
      await _storage.set('meta', 'device_id', '$_ownDeviceId');
      await _storage.set('meta', 'registration_id', '$registrationId');
      await _storage.set('meta', 'identity_key_pair', base64Encode(identityKeyPair.serialize()));
    }

    _store = PersistentSignalProtocolStore(
      _storage,
      identityKeyPair: identityKeyPair,
      localRegistrationId: registrationId,
    );
    await _store.loadAllFromStorage();

    // Ensure active Signed PreKey exists
    if (!await _store.containsSignedPreKey(_signedPreKeyId)) {
      final spk = generateSignedPreKey(identityKeyPair, _signedPreKeyId);
      await _store.storeSignedPreKey(_signedPreKeyId, spk);
      await _storage.set('meta', 'signed_prekey_id', '$_signedPreKeyId');
    }

    // Ensure 100 One-Time PreKeys are available
    await _replenishPreKeysIfNeeded(minCount: 50, targetCount: 100);

    // Load cached devicelists
    final dlMap = await _storage.getBucket('devicelists');
    for (final e in dlMap.entries) {
      try {
        final decoded = jsonDecode(e.value);
        if (decoded is List) {
          _deviceLists[e.key.toLowerCase()] =
              decoded.map((x) => (x as num).toInt()).where((id) => id > 0).toSet().toList();
        }
      } catch (_) {}
    }

    // Load per-chat OMEMO toggles
    final toggleMap = await _storage.getBucket('chat_enabled');
    for (final e in toggleMap.entries) {
      if (e.value == '1' || e.value == 'true') {
        _enabledChats.add(e.key.toLowerCase());
      }
    }

    _initialized = true;
  }

  Future<bool> _replenishPreKeysIfNeeded({int minCount = 50, int targetCount = 100}) async {
    final current = _store.allPreKeys.length;
    if (current >= minCount) return false;
    final needed = targetCount - current;
    final generated = generatePreKeys(_nextPreKeyId, needed);
    for (final pk in generated) {
      await _store.storePreKey(pk.id, pk);
    }
    _nextPreKeyId = ((_nextPreKeyId - 1 + needed) % 0xFFFFFE) + 1;
    await _storage.set('meta', 'next_prekey_id', '$_nextPreKeyId');
    return true;
  }

  Future<void> setChatEnabled(String chatJid, bool enabled) async {
    final clean = chatJid.toLowerCase();
    if (enabled) {
      _enabledChats.add(clean);
      await _storage.set('chat_enabled', clean, '1');
    } else {
      _enabledChats.remove(clean);
      await _storage.delete('chat_enabled', clean);
    }
  }

  bool isChatEnabled(String chatJid) => _enabledChats.contains(chatJid.toLowerCase());

  Future<void> updateDeviceList(String bareJid, List<int> deviceIds) async {
    final clean = bareJid.toLowerCase();
    final unique = deviceIds.where((id) => id > 0).toSet().toList()..sort();
    _deviceLists[clean] = unique;
    await _storage.set('devicelists', clean, jsonEncode(unique));
  }

  List<int> getDeviceIds(String bareJid) =>
      List.unmodifiable(_deviceLists[bareJid.toLowerCase()] ?? const []);

  /// Merges our own device ID into an existing server device list without removing
  /// the user's other clients (e.g. Conversations on Android).
  List<int> buildMergedOwnDeviceList(List<int> serverOwnDeviceIds) {
    final set = <int>{...serverOwnDeviceIds.where((id) => id > 0), _ownDeviceId};
    return set.toList()..sort();
  }

  static String buildDeviceListXml(List<int> deviceIds) {
    final buf = StringBuffer()..write('<list xmlns="$omemoNs">');
    for (final id in deviceIds.where((d) => d > 0).toSet()) {
      buf.write('<device id="$id"/>');
    }
    buf.write('</list>');
    return buf.toString();
  }

  static List<int> parseDeviceListFromElement(XmlElement container) {
    final ids = <int>{};
    for (final el in container.descendants.whereType<XmlElement>()) {
      if (el.name.local == 'device') {
        final id = int.tryParse(el.getAttribute('id') ?? '');
        if (id != null && id > 0) ids.add(id);
      }
    }
    return ids.toList()..sort();
  }

  Future<OmemoBundle> buildLocalBundle() async {
    final ik = await _store.getIdentityKeyPair();
    final spk = await _store.loadSignedPreKey(_signedPreKeyId);
    final preKeys = <int, Uint8List>{
      for (final entry in _store.allPreKeys.entries)
        entry.key: entry.value.getKeyPair().publicKey.serialize(),
    };
    return OmemoBundle(
      deviceId: _ownDeviceId,
      signedPreKeyId: spk.id,
      signedPreKeyPublic: spk.getKeyPair().publicKey.serialize(),
      signedPreKeySignature: spk.signature,
      identityKey: ik.getPublicKey().serialize(),
      preKeys: preKeys,
    );
  }

  Future<String> buildLocalBundleXml() async => (await buildLocalBundle()).toXmlString();

  Future<bool> hasSession(String bareJid, int deviceId) =>
      _store.containsSession(SignalProtocolAddress(bareJid.toLowerCase(), deviceId));

  /// Returns all known `(bareJid, deviceId)` pairs for [recipientBareJids] (plus our own
  /// secondary devices) that do not yet have a Signal session established.
  Future<List<({String bareJid, int deviceId})>> findMissingSessions(
    Iterable<String> recipientBareJids,
  ) async {
    final targets = <String>{
      ownBareJid,
      ...recipientBareJids.map((j) => j.toLowerCase()).where((j) => j.contains('@')),
    };
    final missing = <({String bareJid, int deviceId})>[];
    for (final jid in targets) {
      for (final devId in getDeviceIds(jid)) {
        if (jid == ownBareJid && devId == _ownDeviceId) continue;
        if (!await hasSession(jid, devId)) {
          missing.add((bareJid: jid, deviceId: devId));
        }
      }
    }
    return missing;
  }

  /// Processes a remote device's PEP bundle and creates a Signal X3DH session.
  Future<bool> processRemoteBundle(String bareJid, int deviceId, OmemoBundle bundle) async {
    final clean = bareJid.toLowerCase();
    if (clean == ownBareJid && deviceId == _ownDeviceId) return false;
    if (bundle.preKeys.isEmpty) return false;

    final entries = bundle.preKeys.entries.toList();
    final picked = entries[_rng.nextInt(entries.length)];

    try {
      final preKeyPub = Curve.decodePoint(picked.value, 0);
      final signedPreKeyPub = Curve.decodePoint(bundle.signedPreKeyPublic, 0);
      final identityKey = IdentityKey.fromBytes(bundle.identityKey, 0);

      final preKeyBundle = PreKeyBundle(
        deviceId,
        deviceId,
        picked.key,
        preKeyPub,
        bundle.signedPreKeyId,
        signedPreKeyPub,
        bundle.signedPreKeySignature,
        identityKey,
      );

      final addr = SignalProtocolAddress(clean, deviceId);
      final builder = SessionBuilder.fromSignalStore(_store, addr);
      await builder.processPreKeyBundle(preKeyBundle);
      await _store.saveIdentity(addr, identityKey);
      return true;
    } catch (_) {
      return false;
    }
  }

  /// Encrypts [plaintext] for all known devices with active Signal sessions across
  /// [recipientBareJids] plus our own secondary devices (e.g. Conversations on phone).
  Future<OmemoEncryptResult> encryptMessage({
    required Iterable<String> recipientBareJids,
    required String plaintext,
  }) async {
    final aesKey = _randomBytes(16);
    final iv = _randomBytes(12);
    final aesGcm = crypto.AesGcm.with128bits(nonceLength: 12);
    final secretBox = await aesGcm.encrypt(
      utf8.encode(plaintext),
      secretKey: crypto.SecretKey(aesKey),
      nonce: iv,
    );

    // Legacy OMEMO 0.3 packs AES-128 key (16 bytes) + GCM auth tag (16 bytes) = 32 bytes
    // into the Signal-encrypted <key> element, and raw ciphertext into <payload>.
    final keyAndTag = Uint8List.fromList([...aesKey, ...secretBox.mac.bytes]);

    final targetJids = <String>{
      ownBareJid,
      ...recipientBareJids.map((j) => j.toLowerCase()).where((j) => j.contains('@')),
    };

    final keyElements = <String>[];
    final seenDeviceIds = <int>{};

    for (final jid in targetJids) {
      for (final devId in getDeviceIds(jid)) {
        if (jid == ownBareJid && devId == _ownDeviceId) continue;
        if (!seenDeviceIds.add(devId)) continue;
        final addr = SignalProtocolAddress(jid, devId);
        if (!await _store.containsSession(addr)) continue;
        try {
          final cipher = SessionCipher.fromStore(_store, addr);
          final encryptedKey = await cipher.encrypt(keyAndTag);
          final isPreKey = encryptedKey.getType() == CiphertextMessage.prekeyType;
          final preKeyAttr = isPreKey ? ' prekey="true"' : '';
          keyElements.add(
            '<key rid="$devId"$preKeyAttr>${base64Encode(encryptedKey.serialize())}</key>',
          );
        } catch (_) {
          // Skip broken device session rather than failing the whole message
        }
      }
    }

    if (keyElements.isEmpty) {
      return const OmemoEncryptResult(
        error: 'Keine OMEMO-Schlüssel/Sitzungen für die Empfänger-Geräte gefunden.',
      );
    }

    final encryptedXml =
        '<encrypted xmlns="$omemoNs">'
        '<header sid="$_ownDeviceId">'
        '${keyElements.join()}'
        '<iv>${base64Encode(iv)}</iv>'
        '</header>'
        '<payload>${base64Encode(secretBox.cipherText)}</payload>'
        '</encrypted>';

    return OmemoEncryptResult(
      encryptedXml: encryptedXml,
      encryptedDeviceCount: keyElements.length,
    );
  }

  /// Decrypts an incoming `<encrypted xmlns="eu.siacs.conversations.axolotl">` element.
  /// Supports both 12-byte and legacy 16-byte GCM IVs, as well as both 32-byte (`key+tag`)
  /// and legacy 16-byte (`key`, tag appended to `<payload>`) key layouts.
  Future<OmemoDecryptResult> decryptEncryptedElement({
    required XmlElement encryptedEl,
    required String senderBareJid,
  }) async {
    final headerEl =
        encryptedEl.childElements.where((e) => e.name.local == 'header').firstOrNull;
    if (headerEl == null) {
      return const OmemoDecryptResult(
        status: OmemoDecryptStatus.error,
        error: 'Fehlender OMEMO-Header',
      );
    }

    final sid = int.tryParse(headerEl.getAttribute('sid') ?? '');
    if (sid == null || sid <= 0) {
      return const OmemoDecryptResult(
        status: OmemoDecryptStatus.error,
        error: 'Ungültige Absender-Geräte-ID',
      );
    }

    final ourKeyEl = headerEl.childElements
        .where((e) => e.name.local == 'key' && e.getAttribute('rid') == '$_ownDeviceId')
        .firstOrNull;
    if (ourKeyEl == null) {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.notForThisDevice,
        senderDeviceId: sid,
      );
    }

    final ivEl = headerEl.childElements.where((e) => e.name.local == 'iv').firstOrNull;
    final payloadEl =
        encryptedEl.childElements.where((e) => e.name.local == 'payload').firstOrNull;

    final keyBytes = _decodeB64(ourKeyEl.innerText);
    final prekeyAttr = (ourKeyEl.getAttribute('prekey') ?? '').toLowerCase();
    final isPreKeyHint = prekeyAttr == 'true' || prekeyAttr == '1';

    final addr = SignalProtocolAddress(senderBareJid.toLowerCase(), sid);
    final cipher = SessionCipher.fromStore(_store, addr);

    Uint8List decryptedKeyMaterial;
    try {
      decryptedKeyMaterial = await _decryptSignalKey(cipher, keyBytes, isPreKeyHint);
    } on DuplicateMessageException {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.duplicateOrAlreadyDecrypted,
        senderDeviceId: sid,
      );
    } catch (e) {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.error,
        senderDeviceId: sid,
        error: 'Signal-Entschlüsselung fehlgeschlagen: $e',
      );
    }

    final needsRepublish = await _replenishPreKeysIfNeeded(minCount: 50, targetCount: 100);

    // KeyTransportElement (no <payload>): advances Signal ratchet silently without a visible message
    final payloadText = payloadEl?.innerText.trim() ?? '';
    if (payloadEl == null || payloadText.isEmpty) {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.keyTransportOnly,
        senderDeviceId: sid,
        needsBundleRepublish: needsRepublish,
      );
    }

    if (ivEl == null || ivEl.innerText.trim().isEmpty) {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.error,
        senderDeviceId: sid,
        needsBundleRepublish: needsRepublish,
        error: 'Fehlender AES-GCM IV',
      );
    }

    try {
      final ivBytes = _decodeB64(ivEl.innerText);
      final payloadBytes = _decodeB64(payloadText);

      Uint8List aesKey;
      Uint8List cipherBytes;
      Uint8List tagBytes;

      if (decryptedKeyMaterial.length == 32) {
        aesKey = decryptedKeyMaterial.sublist(0, 16);
        tagBytes = decryptedKeyMaterial.sublist(16, 32);
        cipherBytes = payloadBytes;
      } else if (decryptedKeyMaterial.length == 16 && payloadBytes.length >= 16) {
        aesKey = decryptedKeyMaterial;
        cipherBytes = payloadBytes.sublist(0, payloadBytes.length - 16);
        tagBytes = payloadBytes.sublist(payloadBytes.length - 16);
      } else {
        return OmemoDecryptResult(
          status: OmemoDecryptStatus.error,
          senderDeviceId: sid,
          needsBundleRepublish: needsRepublish,
          error: 'Unerwartete AES-Schlüssellänge (${decryptedKeyMaterial.length} Bytes)',
        );
      }

      final aesGcm = crypto.AesGcm.with128bits(nonceLength: ivBytes.length);
      final plainBytes = await aesGcm.decrypt(
        crypto.SecretBox(cipherBytes, nonce: ivBytes, mac: crypto.Mac(tagBytes)),
        secretKey: crypto.SecretKey(aesKey),
      );
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.success,
        plaintext: utf8.decode(plainBytes, allowMalformed: true),
        senderDeviceId: sid,
        needsBundleRepublish: needsRepublish,
      );
    } catch (e) {
      return OmemoDecryptResult(
        status: OmemoDecryptStatus.error,
        senderDeviceId: sid,
        needsBundleRepublish: needsRepublish,
        error: 'AES-GCM Entschlüsselung fehlgeschlagen: $e',
      );
    }
  }

  Future<Uint8List> _decryptSignalKey(
    SessionCipher cipher,
    Uint8List keyBytes,
    bool isPreKeyHint,
  ) async {
    if (isPreKeyHint) {
      try {
        return await cipher.decrypt(PreKeySignalMessage(keyBytes));
      } catch (e) {
        if (e is DuplicateMessageException) rethrow;
        return await cipher.decryptFromSignal(SignalMessage.fromSerialized(keyBytes));
      }
    } else {
      try {
        return await cipher.decryptFromSignal(SignalMessage.fromSerialized(keyBytes));
      } catch (e) {
        if (e is DuplicateMessageException) rethrow;
        // Fallback: some clients omit prekey="true" on PreKeySignalMessages
        return await cipher.decrypt(PreKeySignalMessage(keyBytes));
      }
    }
  }

  /// Collects device fingerprints for UI inspection (own device + peer/MUC devices).
  Future<List<OmemoDeviceFingerprint>> getFingerprintsForJids(Iterable<String> bareJids) async {
    final result = <OmemoDeviceFingerprint>[];
    final ownFp = await getOwnFingerprint();
    result.add(
      OmemoDeviceFingerprint(
        bareJid: ownBareJid,
        deviceId: _ownDeviceId,
        fingerprint: ownFp,
        isOwnDevice: true,
        hasSession: true,
      ),
    );

    final targets = <String>{
      ownBareJid,
      ...bareJids.map((j) => j.toLowerCase()).where((j) => j.contains('@')),
    };

    for (final jid in targets) {
      final devIds = getDeviceIds(jid);
      for (final devId in devIds) {
        if (jid == ownBareJid && devId == _ownDeviceId) continue;
        final addr = SignalProtocolAddress(jid, devId);
        final idKey = await _store.getIdentity(addr);
        final hasSess = await _store.containsSession(addr);
        result.add(
          OmemoDeviceFingerprint(
            bareJid: jid,
            deviceId: devId,
            fingerprint: idKey != null
                ? formatOmemoFingerprint(idKey.serialize())
                : '(Schlüssel noch nicht geladen)',
            isOwnDevice: jid == ownBareJid,
            hasSession: hasSess,
          ),
        );
      }
    }
    return result;
  }

  Uint8List _randomBytes(int length) =>
      Uint8List.fromList(List<int>.generate(length, (_) => _rng.nextInt(256)));

  static Uint8List _decodeB64(String raw) {
    final cleaned = raw.replaceAll(RegExp(r'\s+'), '');
    return Uint8List.fromList(base64Decode(cleaned));
  }
}
