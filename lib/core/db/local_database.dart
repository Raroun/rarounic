// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

import '../auth/master_password_service.dart';
import '../auth/secure_token_store.dart';
import '../models/friendica_models.dart';
import '../storage/app_data_dir.dart';
import '../xmpp/xmpp_models.dart';

/// Cross-platform offline-first SQLite database with FTS5 full-text search,
/// persistent drafts, Friendica 4-way ACL privacy presets, and local filters.
class LocalDatabase {
  Database? _db;
  bool _fts5Available = true;

  Future<Database> get db async {
    if (_db != null) return _db!;
    _db = await _open();
    return _db!;
  }

  Future<Database> _open() async {
    if (Platform.isWindows || Platform.isLinux) {
      sqfliteFfiInit();
      databaseFactory = databaseFactoryFfi;
    }

    final dir = await resolveAppDataDirectory();
    await dir.create(recursive: true);
    final dbPath = p.join(dir.path, 'rarounic_v1.db');
    final dbFile = File(dbPath);
    if (!await dbFile.exists()) {
      for (final legacyPath in [
        p.join(dir.path, 'friendiverse_v1.db'),
        p.join(dir.parent.path, 'friendiverse', 'friendiverse_v1.db'),
      ]) {
        final legacy = File(legacyPath);
        if (await legacy.exists()) {
          await legacy.copy(dbPath);
          break;
        }
      }
    }

    return openDatabase(
      dbPath,
      version: 5,
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await _createXmppTable(db);
        }
        if (oldVersion < 3) {
          await _upgradeToV3Omemo(db);
        }
        if (oldVersion < 4) {
          await _upgradeToV4XmppExtensions(db);
        }
        if (oldVersion < 5) {
          await _createDirectMessagesTable(db);
        }
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE accounts (
            id TEXT PRIMARY KEY,
            instance_url TEXT NOT NULL,
            auth_type TEXT NOT NULL,
            username TEXT NOT NULL,
            display_name TEXT NOT NULL,
            acct TEXT NOT NULL,
            account_id TEXT NOT NULL,
            avatar_url TEXT NOT NULL,
            instance_title TEXT NOT NULL,
            friendica_version TEXT NOT NULL,
            friendica_codename TEXT NOT NULL,
            max_characters INTEGER NOT NULL,
            is_active INTEGER NOT NULL DEFAULT 0
          )
        ''');

        await db.execute('''
          CREATE TABLE cached_statuses (
            account_id TEXT NOT NULL,
            stream_key TEXT NOT NULL,
            status_id TEXT NOT NULL,
            sort_ts INTEGER NOT NULL,
            author_name TEXT NOT NULL,
            plain_text TEXT NOT NULL,
            json_payload TEXT NOT NULL,
            updated_at INTEGER NOT NULL,
            PRIMARY KEY (account_id, stream_key, status_id)
          )
        ''');

        await db.execute('''
          CREATE INDEX idx_cached_statuses_stream
          ON cached_statuses (account_id, stream_key, sort_ts DESC)
        ''');

        await db.execute('''
          CREATE TABLE drafts (
            id TEXT PRIMARY KEY,
            account_id TEXT NOT NULL,
            title TEXT NOT NULL,
            spoiler_text TEXT NOT NULL,
            body TEXT NOT NULL,
            visibility TEXT NOT NULL,
            in_reply_to_id TEXT,
            quote_id TEXT,
            allow_gids TEXT NOT NULL,
            allow_cids TEXT NOT NULL,
            deny_gids TEXT NOT NULL,
            deny_cids TEXT NOT NULL,
            updated_at INTEGER NOT NULL
          )
        ''');

        await db.execute('''
          CREATE TABLE privacy_presets (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            allow_gids TEXT NOT NULL,
            allow_cids TEXT NOT NULL,
            deny_gids TEXT NOT NULL,
            deny_cids TEXT NOT NULL
          )
        ''');

        await db.execute('''
          CREATE TABLE local_filters (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            pattern TEXT NOT NULL,
            is_regex INTEGER NOT NULL DEFAULT 0,
            target TEXT NOT NULL DEFAULT 'content',
            enabled INTEGER NOT NULL DEFAULT 1
          )
        ''');

        await db.execute('''
          CREATE TABLE app_prefs (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
          )
        ''');

        try {
          await db.execute('''
            CREATE VIRTUAL TABLE statuses_fts USING fts5(
              account_id UNINDEXED,
              status_id UNINDEXED,
              author_name,
              plain_text
            )
          ''');
        } catch (_) {
          _fts5Available = false;
        }

        await _createXmppTable(db);
        await _createOmemoTable(db);
        await _createXmppV4Tables(db);
        await _createDirectMessagesTable(db);
      },
    );
  }

  Future<void> _createDirectMessagesTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS cached_direct_messages (
        account_id TEXT NOT NULL,
        msg_id INTEGER NOT NULL,
        thread_uri TEXT NOT NULL,
        created_at_ms INTEGER NOT NULL,
        seen INTEGER NOT NULL DEFAULT 1,
        json_payload TEXT NOT NULL,
        PRIMARY KEY (account_id, msg_id)
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_cached_dm_account_id
      ON cached_direct_messages (account_id, msg_id DESC)
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_cached_dm_thread
      ON cached_direct_messages (account_id, thread_uri, msg_id DESC)
    ''');
  }

  Future<void> _createXmppTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS xmpp_messages (
        id TEXT PRIMARY KEY,
        account_jid TEXT NOT NULL,
        chat_jid TEXT NOT NULL,
        sender_jid TEXT NOT NULL,
        sender_name TEXT NOT NULL,
        body TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        is_outgoing INTEGER NOT NULL,
        is_groupchat INTEGER NOT NULL DEFAULT 0,
        delivered INTEGER NOT NULL DEFAULT 0,
        is_encrypted INTEGER NOT NULL DEFAULT 0,
        edited INTEGER NOT NULL DEFAULT 0,
        stanza_id TEXT,
        reply_to_id TEXT,
        reply_to_jid TEXT,
        retracted INTEGER NOT NULL DEFAULT 0
      )
    ''');
    await db.execute('''
      CREATE INDEX IF NOT EXISTS idx_xmpp_messages_chat
      ON xmpp_messages (account_jid, chat_jid, timestamp ASC)
    ''');
  }

  Future<void> _createXmppV4Tables(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS xmpp_read_markers (
        account_jid TEXT NOT NULL,
        chat_jid TEXT NOT NULL,
        reader_id TEXT NOT NULL,
        reader_name TEXT NOT NULL,
        message_id TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        PRIMARY KEY (account_jid, chat_jid, reader_id)
      )
    ''');
    await db.execute('''
      CREATE TABLE IF NOT EXISTS xmpp_reactions (
        account_jid TEXT NOT NULL,
        chat_jid TEXT NOT NULL,
        message_id TEXT NOT NULL,
        sender_id TEXT NOT NULL,
        sender_name TEXT NOT NULL,
        emojis_json TEXT NOT NULL,
        timestamp INTEGER NOT NULL,
        PRIMARY KEY (account_jid, chat_jid, message_id, sender_id)
      )
    ''');
  }

  Future<void> _upgradeToV4XmppExtensions(Database db) async {
    for (final sql in const [
      'ALTER TABLE xmpp_messages ADD COLUMN stanza_id TEXT',
      'ALTER TABLE xmpp_messages ADD COLUMN reply_to_id TEXT',
      'ALTER TABLE xmpp_messages ADD COLUMN reply_to_jid TEXT',
      'ALTER TABLE xmpp_messages ADD COLUMN retracted INTEGER NOT NULL DEFAULT 0',
    ]) {
      try {
        await db.execute(sql);
      } catch (_) {}
    }
    await _createXmppV4Tables(db);
  }

  Future<void> _createOmemoTable(Database db) async {
    await db.execute('''
      CREATE TABLE IF NOT EXISTS xmpp_omemo_kv (
        account_jid TEXT NOT NULL,
        bucket TEXT NOT NULL,
        k TEXT NOT NULL,
        v TEXT NOT NULL,
        PRIMARY KEY (account_jid, bucket, k)
      )
    ''');
  }

  Future<void> _upgradeToV3Omemo(Database db) async {
    try {
      await db.execute('ALTER TABLE xmpp_messages ADD COLUMN is_encrypted INTEGER NOT NULL DEFAULT 0');
    } catch (_) {}
    try {
      await db.execute('ALTER TABLE xmpp_messages ADD COLUMN edited INTEGER NOT NULL DEFAULT 0');
    } catch (_) {}
    await _createOmemoTable(db);
  }

  // ---------------------------------------------------------------------------
  // Accounts
  // ---------------------------------------------------------------------------

  Future<List<AccountSession>> getAccounts() async {
    final database = await db;
    final rows = await database.query('accounts', orderBy: 'is_active DESC, id ASC');
    return rows.map(AccountSession.fromDbMap).toList();
  }

  Future<AccountSession?> getActiveAccount() async {
    final database = await db;
    final rows = await database.query('accounts', where: 'is_active = 1', limit: 1);
    if (rows.isEmpty) {
      final all = await getAccounts();
      return all.isEmpty ? null : all.first;
    }
    return AccountSession.fromDbMap(rows.first);
  }

  Future<void> upsertAccount(AccountSession session, {bool setActive = true}) async {
    final database = await db;
    await database.transaction((txn) async {
      if (setActive) {
        await txn.update('accounts', {'is_active': 0});
      }
      final map = session.toDbMap()..['is_active'] = setActive ? 1 : 0;
      await txn.insert('accounts', map, conflictAlgorithm: ConflictAlgorithm.replace);
    });
  }

  Future<void> setActiveAccount(String accountId) async {
    final database = await db;
    await database.transaction((txn) async {
      await txn.update('accounts', {'is_active': 0});
      await txn.update('accounts', {'is_active': 1}, where: 'id = ?', whereArgs: [accountId]);
    });
  }

  Future<void> removeAccount(String accountId) async {
    final database = await db;
    await database.delete('accounts', where: 'id = ?', whereArgs: [accountId]);
    await database.delete('cached_statuses', where: 'account_id = ?', whereArgs: [accountId]);
    await database.delete('cached_direct_messages', where: 'account_id = ?', whereArgs: [accountId]);
    await database.delete('drafts', where: 'account_id = ?', whereArgs: [accountId]);
  }

  // ---------------------------------------------------------------------------
  // Offline Timeline Cache + FTS5 Search
  // ---------------------------------------------------------------------------

  Future<void> cacheStatuses({
    required String accountId,
    required String streamKey,
    required List<FriendicaStatus> statuses,
    bool replaceStream = false,
  }) async {
    final database = await db;
    final now = DateTime.now().millisecondsSinceEpoch;
    await database.transaction((txn) async {
      if (replaceStream) {
        await txn.delete(
          'cached_statuses',
          where: 'account_id = ? AND stream_key = ?',
          whereArgs: [accountId, streamKey],
        );
      }
      for (final status in statuses) {
        final display = status.displayStatus;
        final plain = display.plainText;
        final sortTs = display.lastActivityAt.millisecondsSinceEpoch;
        await txn.insert(
          'cached_statuses',
          {
            'account_id': accountId,
            'stream_key': streamKey,
            'status_id': status.id,
            'sort_ts': sortTs,
            'author_name': '${display.account.effectiveName} ${display.account.acct}',
            'plain_text': plain,
            'json_payload': jsonEncode(status.toJson()),
            'updated_at': now,
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );

        if (_fts5Available) {
          try {
            await txn.delete(
              'statuses_fts',
              where: 'account_id = ? AND status_id = ?',
              whereArgs: [accountId, status.id],
            );
            await txn.insert('statuses_fts', {
              'account_id': accountId,
              'status_id': status.id,
              'author_name': '${display.account.effectiveName} ${display.account.acct}',
              'plain_text': plain,
            });
          } catch (_) {
            _fts5Available = false;
          }
        }
      }
    });
  }

  Future<List<FriendicaStatus>> loadCachedStatuses({
    required String accountId,
    required String streamKey,
    int limit = 60,
  }) async {
    final database = await db;
    final rows = await database.query(
      'cached_statuses',
      where: 'account_id = ? AND stream_key = ?',
      whereArgs: [accountId, streamKey],
      orderBy: 'sort_ts DESC',
      limit: limit,
    );
    return rows
        .map((r) => FriendicaStatus.fromJson(
              jsonDecode(r['json_payload'] as String) as Map<String, dynamic>,
            ))
        .toList();
  }

  /// Instant offline full-text search across all cached posts (uses SQLite FTS5
  /// with automatic LIKE fallback).
  Future<List<FriendicaStatus>> searchCachedStatuses(String accountId, String query) async {
    final trimmed = query.trim();
    if (trimmed.isEmpty) return const [];
    final database = await db;

    List<Map<String, Object?>> rows = const [];
    if (_fts5Available) {
      try {
        final ftsQuery = trimmed
            .split(RegExp(r'\s+'))
            .where((t) => t.isNotEmpty)
            .map((t) => '"${t.replaceAll('"', '""')}"*')
            .join(' AND ');
        rows = await database.rawQuery(
          '''
          SELECT c.json_payload
          FROM statuses_fts f
          JOIN cached_statuses c
            ON c.account_id = f.account_id AND c.status_id = f.status_id
          WHERE f.account_id = ? AND statuses_fts MATCH ?
          GROUP BY c.status_id
          ORDER BY c.sort_ts DESC
          LIMIT 50
          ''',
          [accountId, ftsQuery],
        );
      } catch (_) {
        rows = const [];
      }
    }

    if (rows.isEmpty) {
      final like = '%$trimmed%';
      rows = await database.rawQuery(
        '''
        SELECT json_payload FROM cached_statuses
        WHERE account_id = ? AND (plain_text LIKE ? OR author_name LIKE ?)
        GROUP BY status_id
        ORDER BY sort_ts DESC
        LIMIT 50
        ''',
        [accountId, like, like],
      );
    }

    return rows
        .map((r) => FriendicaStatus.fromJson(
              jsonDecode(r['json_payload'] as String) as Map<String, dynamic>,
            ))
        .toList();
  }

  // ---------------------------------------------------------------------------
  // Drafts
  // ---------------------------------------------------------------------------

  Future<List<PostDraft>> getDrafts(String accountId) async {
    final database = await db;
    final rows = await database.query(
      'drafts',
      where: 'account_id = ?',
      whereArgs: [accountId],
      orderBy: 'updated_at DESC',
    );
    return rows.map((r) {
      return PostDraft(
        id: r['id'] as String,
        accountId: r['account_id'] as String,
        title: r['title'] as String,
        spoilerText: r['spoiler_text'] as String,
        body: r['body'] as String,
        visibility: r['visibility'] as String,
        inReplyToId: r['in_reply_to_id'] as String?,
        quoteId: r['quote_id'] as String?,
        allowGids: _decodeIntList(r['allow_gids'] as String),
        allowCids: _decodeIntList(r['allow_cids'] as String),
        denyGids: _decodeIntList(r['deny_gids'] as String),
        denyCids: _decodeIntList(r['deny_cids'] as String),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(r['updated_at'] as int),
      );
    }).toList();
  }

  Future<void> saveDraft(PostDraft draft) async {
    final database = await db;
    await database.insert(
      'drafts',
      {
        'id': draft.id,
        'account_id': draft.accountId,
        'title': draft.title,
        'spoiler_text': draft.spoilerText,
        'body': draft.body,
        'visibility': draft.visibility,
        'in_reply_to_id': draft.inReplyToId,
        'quote_id': draft.quoteId,
        'allow_gids': jsonEncode(draft.allowGids),
        'allow_cids': jsonEncode(draft.allowCids),
        'deny_gids': jsonEncode(draft.denyGids),
        'deny_cids': jsonEncode(draft.denyCids),
        'updated_at': draft.updatedAt.millisecondsSinceEpoch,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteDraft(String id) async {
    final database = await db;
    await database.delete('drafts', where: 'id = ?', whereArgs: [id]);
  }

  // ---------------------------------------------------------------------------
  // Privacy Presets (Friendica 4-Way ACL Templates)
  // ---------------------------------------------------------------------------

  Future<List<PrivacyPreset>> getPrivacyPresets() async {
    final database = await db;
    final rows = await database.query('privacy_presets', orderBy: 'name ASC');
    return rows
        .map(
          (r) => PrivacyPreset(
            id: r['id'] as String,
            name: r['name'] as String,
            allowGids: _decodeIntList(r['allow_gids'] as String),
            allowCids: _decodeIntList(r['allow_cids'] as String),
            denyGids: _decodeIntList(r['deny_gids'] as String),
            denyCids: _decodeIntList(r['deny_cids'] as String),
          ),
        )
        .toList();
  }

  Future<void> savePrivacyPreset(PrivacyPreset preset) async {
    final database = await db;
    await database.insert(
      'privacy_presets',
      {
        'id': preset.id,
        'name': preset.name,
        'allow_gids': jsonEncode(preset.allowGids),
        'allow_cids': jsonEncode(preset.allowCids),
        'deny_gids': jsonEncode(preset.denyGids),
        'deny_cids': jsonEncode(preset.denyCids),
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deletePrivacyPreset(String id) async {
    final database = await db;
    await database.delete('privacy_presets', where: 'id = ?', whereArgs: [id]);
  }

  // ---------------------------------------------------------------------------
  // Local Client-Side Filters
  // ---------------------------------------------------------------------------

  Future<List<LocalFilterRule>> getLocalFilters() async {
    final database = await db;
    final rows = await database.query('local_filters', orderBy: 'name ASC');
    return rows
        .map(
          (r) => LocalFilterRule(
            id: r['id'] as String,
            name: r['name'] as String,
            pattern: r['pattern'] as String,
            isRegex: (r['is_regex'] as int) == 1,
            target: r['target'] as String,
            enabled: (r['enabled'] as int) == 1,
          ),
        )
        .toList();
  }

  Future<void> saveLocalFilter(LocalFilterRule rule) async {
    final database = await db;
    await database.insert(
      'local_filters',
      {
        'id': rule.id,
        'name': rule.name,
        'pattern': rule.pattern,
        'is_regex': rule.isRegex ? 1 : 0,
        'target': rule.target,
        'enabled': rule.enabled ? 1 : 0,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteLocalFilter(String id) async {
    final database = await db;
    await database.delete('local_filters', where: 'id = ?', whereArgs: [id]);
  }

  // ---------------------------------------------------------------------------
  // Key-Value Preferences
  // ---------------------------------------------------------------------------

  Future<String?> getPref(String key) async {
    final database = await db;
    final rows = await database.query('app_prefs', where: 'key = ?', whereArgs: [key], limit: 1);
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  Future<void> setPref(String key, String value) async {
    final database = await db;
    await database.insert(
      'app_prefs',
      {'key': key, 'value': value},
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  // ---------------------------------------------------------------------------
  // XMPP Chat History
  // ---------------------------------------------------------------------------

  Future<void> saveXmppMessage(String accountJid, XmppChatMessage msg) async {
    final database = await db;
    await database.insert(
      'xmpp_messages',
      msg.toDbMap(accountJid),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> markXmppMessageDelivered(String messageId) async {
    final database = await db;
    await database.update(
      'xmpp_messages',
      {'delivered': 1},
      where: 'id = ?',
      whereArgs: [messageId],
    );
  }

  Future<List<XmppChatMessage>> loadXmppMessages(
    String accountJid,
    String chatJid, {
    int limit = 200,
  }) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_messages',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [accountJid, chatJid],
      orderBy: 'timestamp ASC',
      limit: limit,
    );
    return rows.map(XmppChatMessage.fromDbMap).toList();
  }

  Future<List<String>> loadXmppRecentChats(String accountJid) async {
    final database = await db;
    final rows = await database.rawQuery(
      '''
      SELECT chat_jid, MAX(timestamp) AS last_ts
      FROM xmpp_messages
      WHERE account_jid = ?
      GROUP BY chat_jid
      ORDER BY last_ts DESC
      ''',
      [accountJid],
    );
    return rows.map((r) => r['chat_jid'] as String).toList();
  }

  Future<void> deleteXmppChat(String accountJid, String chatJid) async {
    final database = await db;
    final acc = accountJid.toLowerCase();
    final chat = chatJid.toLowerCase();
    await database.delete(
      'xmpp_messages',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [accountJid, chatJid],
    );
    await database.delete(
      'xmpp_read_markers',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [acc, chat],
    );
    await database.delete(
      'xmpp_reactions',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [acc, chat],
    );
  }

  Future<void> saveXmppReadMarker(String accountJid, XmppReadMarker marker) async {
    final database = await db;
    await database.insert(
      'xmpp_read_markers',
      marker.toDbMap(accountJid),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<XmppReadMarker>> loadXmppReadMarkers(String accountJid, String chatJid) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_read_markers',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [accountJid.toLowerCase(), chatJid.toLowerCase()],
    );
    return rows.map(XmppReadMarker.fromDbMap).toList();
  }

  Future<void> saveXmppReaction(String accountJid, XmppReactionEntry entry) async {
    final database = await db;
    if (entry.emojis.isEmpty) {
      await database.delete(
        'xmpp_reactions',
        where: 'account_jid = ? AND chat_jid = ? AND message_id = ? AND sender_id = ?',
        whereArgs: [
          accountJid.toLowerCase(),
          entry.chatJid.toLowerCase(),
          entry.messageId,
          entry.senderId.toLowerCase(),
        ],
      );
      return;
    }
    await database.insert(
      'xmpp_reactions',
      entry.toDbMap(accountJid),
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<List<XmppReactionEntry>> loadXmppReactions(String accountJid, String chatJid) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_reactions',
      where: 'account_jid = ? AND chat_jid = ?',
      whereArgs: [accountJid.toLowerCase(), chatJid.toLowerCase()],
    );
    return rows.map(XmppReactionEntry.fromDbMap).toList();
  }

  Future<XmppChatMessage?> getXmppMessageById(String accountJid, String messageId) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_messages',
      where: 'account_jid = ? AND id = ?',
      whereArgs: [accountJid, messageId],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return XmppChatMessage.fromDbMap(rows.first);
  }

  // ---------------------------------------------------------------------------
  // XMPP OMEMO Key / Session Persistence (XEP-0384)
  // Automatically AES-256-GCM encrypted at rest when Master Password is active!
  // ---------------------------------------------------------------------------

  Future<String?> getOmemoEntry(String accountJid, String bucket, String key) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_omemo_kv',
      columns: ['v'],
      where: 'account_jid = ? AND bucket = ? AND k = ?',
      whereArgs: [accountJid.toLowerCase(), bucket, key],
      limit: 1,
    );
    if (rows.isEmpty) return null;
    return _decodeOmemoValue(rows.first['v'] as String);
  }

  Future<void> setOmemoEntry(String accountJid, String bucket, String key, String value) async {
    final database = await db;
    final stored = await _encodeOmemoValue(value);
    await database.insert(
      'xmpp_omemo_kv',
      {
        'account_jid': accountJid.toLowerCase(),
        'bucket': bucket,
        'k': key,
        'v': stored,
      },
      conflictAlgorithm: ConflictAlgorithm.replace,
    );
  }

  Future<void> deleteOmemoEntry(String accountJid, String bucket, String key) async {
    final database = await db;
    await database.delete(
      'xmpp_omemo_kv',
      where: 'account_jid = ? AND bucket = ? AND k = ?',
      whereArgs: [accountJid.toLowerCase(), bucket, key],
    );
  }

  Future<Map<String, String>> getOmemoBucket(String accountJid, String bucket) async {
    final database = await db;
    final rows = await database.query(
      'xmpp_omemo_kv',
      columns: ['k', 'v'],
      where: 'account_jid = ? AND bucket = ?',
      whereArgs: [accountJid.toLowerCase(), bucket],
    );
    final result = <String, String>{};
    for (final r in rows) {
      final decoded = await _decodeOmemoValue(r['v'] as String);
      if (decoded != null) {
        result[r['k'] as String] = decoded;
      }
    }
    return result;
  }

  Future<void> clearOmemoAccount(String accountJid) async {
    final database = await db;
    await database.delete(
      'xmpp_omemo_kv',
      where: 'account_jid = ?',
      whereArgs: [accountJid.toLowerCase()],
    );
  }

  /// Re-encrypts all OMEMO key/session rows under [newKey] (used when enabling
  /// or rotating the Master Password).
  Future<void> reencryptAllOmemoEntries({
    required Uint8List newKey,
    Uint8List? oldKey,
  }) async {
    final database = await db;
    final rows = await database.query('xmpp_omemo_kv');
    if (rows.isEmpty) return;
    await database.transaction((txn) async {
      for (final r in rows) {
        final raw = r['v'] as String;
        String? plain = raw;
        if (SecureTokenStore.isEncryptedPayload(raw)) {
          if (oldKey == null) continue;
          try {
            plain = await SecureTokenStore.decryptVaultValue(raw, oldKey);
          } catch (_) {
            continue;
          }
        }
        final encrypted = await SecureTokenStore.encryptVaultValue(plain, newKey);
        await txn.update(
          'xmpp_omemo_kv',
          {'v': encrypted},
          where: 'account_jid = ? AND bucket = ? AND k = ?',
          whereArgs: [r['account_jid'], r['bucket'], r['k']],
        );
      }
    });
  }

  Future<String> _encodeOmemoValue(String plain) async {
    final mk = MasterPasswordService.activeKey;
    if (mk == null) return plain;
    return SecureTokenStore.encryptVaultValue(plain, mk);
  }

  Future<String?> _decodeOmemoValue(String stored) async {
    if (!SecureTokenStore.isEncryptedPayload(stored)) return stored;
    final mk = MasterPasswordService.activeKey;
    if (mk == null) return null;
    try {
      return await SecureTokenStore.decryptVaultValue(stored, mk);
    } catch (_) {
      return null;
    }
  }

  Future<({int cachedPosts, int drafts, int filters, int presets})> getCacheStats(
    String accountId,
  ) async {
    final database = await db;
    final postsRes = await database.rawQuery(
      'SELECT COUNT(*) AS c FROM cached_statuses WHERE account_id = ?',
      [accountId],
    );
    final draftsRes = await database.rawQuery(
      'SELECT COUNT(*) AS c FROM drafts WHERE account_id = ?',
      [accountId],
    );
    final filtersRes = await database.rawQuery(
      'SELECT COUNT(*) AS c FROM local_filters WHERE account_id = ?',
      [accountId],
    );
    final presetsRes = await database.rawQuery(
      'SELECT COUNT(*) AS c FROM privacy_presets WHERE account_id = ?',
      [accountId],
    );
    int countOf(List<Map<String, Object?>> r) =>
        r.isEmpty ? 0 : ((r.first['c'] as num?)?.toInt() ?? 0);
    return (
      cachedPosts: countOf(postsRes),
      drafts: countOf(draftsRes),
      filters: countOf(filtersRes),
      presets: countOf(presetsRes),
    );
  }

  Future<void> clearCachedStatuses(String accountId) async {
    final database = await db;
    await database.delete(
      'cached_statuses',
      where: 'account_id = ?',
      whereArgs: [accountId],
    );
    if (_fts5Available) {
      try {
        await database.delete(
          'statuses_fts',
          where: 'account_id = ?',
          whereArgs: [accountId],
        );
      } catch (_) {}
    }
  }

  Future<List<FriendicaStatus>> loadAllCachedStatusesForAccount(
    String accountId, {
    int limit = 400,
  }) async {
    final database = await db;
    final rows = await database.rawQuery(
      '''
      SELECT json_payload
      FROM cached_statuses
      WHERE account_id = ?
      GROUP BY status_id
      ORDER BY sort_ts DESC
      LIMIT ?
      ''',
      [accountId, limit],
    );
    return rows
        .map((r) => FriendicaStatus.fromJson(
              jsonDecode(r['json_payload'] as String) as Map<String, dynamic>,
            ))
        .toList();
  }

  Future<List<String>> loadLocalEmptyAlbums(String accountId) async {
    final raw = await getPref('local_empty_albums_$accountId');
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is List) {
        return decoded.map((e) => e.toString()).where((s) => s.trim().isNotEmpty).toList();
      }
    } catch (_) {}
    return const [];
  }

  Future<void> saveLocalEmptyAlbums(String accountId, List<String> names) async {
    final unique = <String>{...names.map((e) => e.trim()).where((e) => e.isNotEmpty)}.toList();
    await setPref('local_empty_albums_$accountId', jsonEncode(unique));
  }

  // ---------------------------------------------------------------------------
  // Offline Direct Messages Cache
  // ---------------------------------------------------------------------------

  Future<List<FriendicaDirectMessage>> loadCachedDirectMessages(
    String accountId, {
    int limit = 500,
  }) async {
    if (accountId.isEmpty) return const [];
    final database = await db;
    final rows = await database.query(
      'cached_direct_messages',
      columns: ['json_payload'],
      where: 'account_id = ?',
      whereArgs: [accountId],
      orderBy: 'msg_id DESC',
      limit: limit,
    );
    final out = <FriendicaDirectMessage>[];
    for (final r in rows) {
      try {
        final map = jsonDecode(r['json_payload'] as String);
        if (map is Map<String, dynamic>) {
          out.add(FriendicaDirectMessage.fromJson(map));
        }
      } catch (_) {}
    }
    return out;
  }

  Future<void> upsertDirectMessages(
    String accountId,
    Iterable<FriendicaDirectMessage> messages,
  ) async {
    if (accountId.isEmpty) return;
    final list = messages.toList();
    if (list.isEmpty) return;
    final database = await db;
    await database.transaction((txn) async {
      final batch = txn.batch();
      for (final m in list) {
        if (m.id <= 0) continue;
        batch.insert(
          'cached_direct_messages',
          {
            'account_id': accountId,
            'msg_id': m.id,
            'thread_uri': m.threadUri,
            'created_at_ms': m.createdAt.millisecondsSinceEpoch,
            'seen': m.seen ? 1 : 0,
            'json_payload': jsonEncode(m.toJson()),
          },
          conflictAlgorithm: ConflictAlgorithm.replace,
        );
      }
      await batch.commit(noResult: true);
    });
  }

  Future<void> deleteCachedDirectMessages(
    String accountId,
    Iterable<int> msgIds,
  ) async {
    if (accountId.isEmpty) return;
    final ids = msgIds.where((id) => id > 0).toList();
    if (ids.isEmpty) return;
    final database = await db;
    await database.transaction((txn) async {
      final batch = txn.batch();
      for (final id in ids) {
        batch.delete(
          'cached_direct_messages',
          where: 'account_id = ? AND msg_id = ?',
          whereArgs: [accountId, id],
        );
      }
      await batch.commit(noResult: true);
    });
  }

  /// Reconciles the latest ID window on manual refresh so messages deleted on
  /// another device inside `[minId..maxId]` are pruned cleanly from SQLite.
  Future<void> pruneMissingDirectMessagesInRange(
    String accountId, {
    required int minId,
    required int maxId,
    required Set<int> keepIds,
  }) async {
    if (accountId.isEmpty || minId <= 0 || maxId < minId) return;
    final database = await db;
    final rows = await database.query(
      'cached_direct_messages',
      columns: ['msg_id'],
      where: 'account_id = ? AND msg_id >= ? AND msg_id <= ?',
      whereArgs: [accountId, minId, maxId],
    );
    final stale = <int>[];
    for (final r in rows) {
      final id = (r['msg_id'] as num?)?.toInt() ?? 0;
      if (id > 0 && !keepIds.contains(id)) {
        stale.add(id);
      }
    }
    if (stale.isNotEmpty) {
      await deleteCachedDirectMessages(accountId, stale);
    }
  }

  List<int> _decodeIntList(String raw) {
    final decoded = jsonDecode(raw) as List<dynamic>;
    return decoded.map((e) => (e as num).toInt()).toList();
  }
}
