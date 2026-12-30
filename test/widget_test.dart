// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xml/xml.dart';
import 'package:rarounic/core/api/friendica_api_client.dart';
import 'package:rarounic/core/api/link_header_parser.dart';
import 'package:rarounic/core/auth/master_password_service.dart';
import 'package:rarounic/core/auth/secure_token_store.dart';
import 'package:rarounic/core/l10n/app_l10n.dart';
import 'package:rarounic/core/media/exif_utils.dart';
import 'package:rarounic/core/models/friendica_models.dart';
import 'package:rarounic/core/push/unified_push_service.dart';
import 'package:rarounic/core/spellcheck/rarounic_spell_check.dart';
import 'package:rarounic/core/state/app_providers.dart';
import 'package:rarounic/core/storage/linux_renderer_pref.dart';
import 'package:rarounic/core/xmpp/xmpp_aesgcm_media.dart';
import 'package:rarounic/core/xmpp/xmpp_client.dart';
import 'package:rarounic/core/xmpp/xmpp_models.dart';
import 'package:rarounic/core/xmpp/xmpp_omemo.dart';
import 'package:rarounic/core/xmpp/xmpp_styling.dart';
import 'package:rarounic/shared/mention_autocomplete.dart';
import 'package:rarounic/shared/native_video_player.dart';
import 'package:rarounic/features/composer/bbcode_preview.dart';
import 'package:rarounic/features/modules/events_view.dart';
import 'package:rarounic/features/profile/account_profile_dialog.dart';
import 'package:rarounic/features/profile/profile_view.dart';
import 'package:rarounic/features/settings/embedded_settings_webview.dart';
import 'package:rarounic/features/settings/settings_center_view.dart';
import 'package:rarounic/features/thread/thread_view.dart';
import 'package:rarounic/features/timeline/timeline_view.dart';
import 'package:rarounic/features/timeline/widgets/status_card.dart';
import 'package:rarounic/shared/platform_logo.dart';
import 'package:rarounic/core/xmpp/xmpp_scram.dart';

void main() {
  group('LinkHeaderPagination', () {
    test('parses Friendica ISO-8601 UTC timestamp pagination headers', () {
      const header =
          '<https://friendica.opensocial.space/api/v1/timelines/home?friendica_order=commented&limit=20&max_id=2026-12-10T21%3A49%3A46.000Z>; rel="next", '
          '<https://friendica.opensocial.space/api/v1/timelines/home?friendica_order=commented&limit=20&min_id=2026-12-10T22%3A10%3A00.000Z>; rel="prev"';
      final parsed = LinkHeaderPagination.parse(header);
      expect(parsed.nextMaxId, '2026-12-10T21:49:46.000Z');
      expect(parsed.prevMinId, '2026-12-10T22:10:00.000Z');
    });

    test('parses integer ID pagination headers', () {
      const header =
          '<https://example.org/api/v1/timelines/home?max_id=181897841>; rel="next", '
          '<https://example.org/api/v1/timelines/home?min_id=181899999>; rel="prev"';
      final parsed = LinkHeaderPagination.parse(header);
      expect(parsed.nextMaxId, '181897841');
      expect(parsed.prevMinId, '181899999');
    });
  });

  group('FriendicaStatus Title vs Content Warning separation', () {
    test('does not treat Friendica title copied to spoiler_text as a CW', () {
      final status = FriendicaStatus.fromJson({
        'id': '100',
        'created_at': '2026-12-10T20:00:00.000Z',
        'spoiler_text': 'Mein Artikel-Titel',
        'content': '<p>Stripped</p>',
        'account': {'id': '1', 'username': 'alice', 'acct': 'alice', 'display_name': 'Alice'},
        'friendica': {
          'title': 'Mein Artikel-Titel',
          'content': '<h2>Vollständiges BBCode HTML</h2><p>Inhalt</p>',
          'dislikes_count': 2,
          'disliked': true,
          'platform': 'Friendica',
        },
      });

      expect(status.effectiveTitle, 'Mein Artikel-Titel');
      expect(status.effectiveContentWarning, '');
      expect(status.richHtml, contains('<h2>Vollständiges BBCode HTML</h2>'));
      expect(status.friendica?.dislikesCount, 2);
      expect(status.friendica?.disliked, true);
    });

    test('preserves genuine Content Warning when distinct from title', () {
      final status = FriendicaStatus.fromJson({
        'id': '101',
        'created_at': '2026-12-10T20:00:00.000Z',
        'spoiler_text': 'Spoiler: Film-Ende',
        'content': '<p>Body</p>',
        'account': {'id': '1', 'username': 'alice', 'acct': 'alice', 'display_name': 'Alice'},
        'friendica': {
          'title': 'Filmkritik',
          'dislikes_count': 0,
        },
      });

      expect(status.effectiveTitle, 'Filmkritik');
      expect(status.effectiveContentWarning, 'Spoiler: Film-Ende');
    });
  });

  group('FriendicaList classification', () {
    test('separates Circles, Channels, and Forums cleanly', () {
      final circle = FriendicaList.fromJson({'id': '310', 'title': 'Friendica'});
      final channel = FriendicaList.fromJson({'id': 'channel:foryou', 'title': 'Für Dich'});
      final forum = FriendicaList.fromJson({'id': 'group:42', 'title': 'Linux Forum'});

      expect(circle.kind, FriendicaListKind.circle);
      expect(circle.numericCircleId, 310);
      expect(channel.kind, FriendicaListKind.channel);
      expect(forum.kind, FriendicaListKind.group);
    });
  });

  group('ThreadContext tree builder', () {
    test('nests replies under their parent comment', () {
      FriendicaStatus mk(String id, String? parent) => FriendicaStatus.fromJson({
            'id': id,
            'in_reply_to_id': parent,
            'created_at': '2026-12-10T20:00:00.000Z',
            'content': '<p>$id</p>',
            'account': {'id': '1', 'username': 'u', 'acct': 'u', 'display_name': 'U'},
          });

      final ctx = ThreadContext(
        ancestors: const [],
        descendants: [mk('2', '1'), mk('3', '2'), mk('4', '1')],
      );
      final tree = ctx.buildDescendantTree('1');
      expect(tree.length, 2);
      expect(tree.first.status.id, '2');
      expect(tree.first.children.length, 1);
      expect(tree.first.children.first.status.id, '3');
      expect(tree.first.children.first.depth, 1);
    });
  });

  group('FriendicaEvent integer/bool compatibility', () {
    test('parses 0/1 flags from live Friendica 2026.08-rc JSON', () {
      final ev = FriendicaEvent.fromJson({
        'id': 355,
        'name': 'Geburtstag',
        'start_time': '2026-10-01 00:00:00',
        'end_time': '0001-01-01 00:00:00',
        'type': 'birthday',
        'nofinish': 1,
        'ignore': 0,
      });
      expect(ev.isBirthday, true);
      expect(ev.noFinish, true);
      expect(ev.ignored, false);
      expect(ev.endTime, isNull);
    });
  });

  group('SecureTokenStore (Win32 DPAPI on Windows)', () {
    test('encrypts, persists, decrypts, and deletes secrets', () async {
      final tmpDir = await Directory.systemTemp.createTemp('rarounic_vault_test_');
      try {
        final store = SecureTokenStore(directoryProvider: () async => tmpDir);
        const secret = 'Bearer super_secret_friendica_oauth_token_2026';
        await store.write(key: 'k1', value: secret);
        final rawFile = await File('${tmpDir.path}/rarounic_vault.json').readAsString();
        expect(rawFile.contains(secret), isFalse);
        if (Platform.isWindows) {
          expect(rawFile.contains('dpapi:'), isTrue);
        }
        expect(await store.read(key: 'k1'), secret);
        await store.delete(key: 'k1');
        expect(await store.read(key: 'k1'), isNull);
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });
  });

  group('FriendicaDirectMessage grouping fields', () {
    test('parses friendica_parent_uri and resolves peerFor correctly', () {
      final dm = FriendicaDirectMessage.fromJson({
        'id': 42,
        'title': 'Treffen am Wochenende',
        'text': 'Hallo!',
        'created_at': 'Thu Dec 10 20:00:00 +0000 2026',
        'sender_id': 3,
        'sender_screen_name': 'raroun',
        'recipient_id': 99,
        'recipient_screen_name': 'alice',
        'sender': {'id': 3, 'name': 'Raroun', 'screen_name': 'raroun'},
        'recipient': {'id': 99, 'name': 'Alice', 'screen_name': 'alice'},
        'friendica_seen': true,
        'friendica_parent_uri': 'urn:uuid:conv-1234',
      });

      expect(dm.parentUri, 'urn:uuid:conv-1234');
      final peer = dm.peerFor('raroun');
      expect(peer.id, 99);
      expect(peer.name, 'Alice');
      expect(peer.screenName, 'alice');
    });
  });

  group('XMPP Engine (RFC 6120/5802)', () {
    test('XmlStanzaFramer reassembles chunked XML stanzas across stream header', () {
      final framer = XmlStanzaFramer();
      final s1 = framer.feed(
        '<?xml version="1.0"?><stream:stream from="example.org" id="1"><stream:fea',
      );
      expect(s1, isEmpty);

      final s2 = framer.feed(
        'tures><starttls xmlns="urn:ietf:params:xml:ns:xmpp-tls"/></stream:features>'
        '<proceed xmlns="urn:ietf:params:xml:ns:xmpp-tls"/>',
      );
      expect(s2.length, 2);
      expect(s2[0], contains('<stream:features>'));
      expect(s2[1], contains('<proceed'));
    });

    test('SCRAM-SHA-1 matches RFC 5802 test vector', () {
      // Official RFC 5802 Section 5 test vector
      final scram = XmppScramAuthenticator(
        username: 'user',
        password: 'pencil',
        mechanism: 'SCRAM-SHA-1',
        clientNonce: 'fyko+d2lbbFgONRv9qkxdawL',
      );
      final cFirst = scram.buildClientFirstBase64();
      expect(cFirst, 'biwsbj11c2VyLHI9ZnlrbytkMmxiYkZnT05Sdjlxa3hkYXdM');

      // server-first: r=fyko+d2lbbFgONRv9qkxdawL3rfcNHYJY1ZVvWVs7j,s=QSXCR+Q6sek8bf92,i=4096
      const sFirstB64 =
          'cj1meWtvK2QybGJiRmdPTlJ2OXFreGRhd0wzcmZjTkhZSlkxWlZ2V1ZzN2oscz1RU1hDUitRNnNlazhiZjkyLGk9NDA5Ng==';
      final cFinal = scram.handleServerFirstBase64(sFirstB64);
      expect(
        cFinal,
        'Yz1iaXdzLHI9ZnlrbytkMmxiYkZnT05Sdjlxa3hkYXdMM3JmY05IWUpZMVpWdldWczdqLHA9djBYOHYzQnoyVDBDSkdiSlF5RjBYK0hJNFRzPQ==',
      );
      // server-final: v=rmF9pqV8S7suAoZWja4dJRkFsKQ=
      const sFinalB64 = 'dj1ybUY5cHFWOFM3c3VBb1pXamE0ZEpSa0ZzS1E9';
      expect(scram.verifyServerFinalBase64(sFinalB64), isTrue);
    });

    test('XEP-0402 and XEP-0048 Bookmark parser extracts Conversations rooms', () {
      final xep402Doc = XmlDocument.parse('''
        <iq type="result" id="bm2_5">
          <pubsub xmlns="http://jabber.org/protocol/pubsub">
            <items node="urn:xmpp:bookmarks:1">
              <item id="privat@conference.example.org">
                <conference xmlns="urn:xmpp:bookmarks:1" name="Privater Chat" autojoin="true">
                  <nick>alice</nick>
                </conference>
              </item>
            </items>
          </pubsub>
        </iq>
      ''');
      final b402 = XmppClient.parseBookmarksFromElement(xep402Doc.rootElement);
      expect(b402, hasLength(1));
      expect(b402.first.roomJid, 'privat@conference.example.org');
      expect(b402.first.name, 'Privater Chat');
      expect(b402.first.nick, 'alice');
      expect(b402.first.autojoin, isTrue);

      final xep48Doc = XmlDocument.parse('''
        <iq type="result" id="bm1_pep_6">
          <pubsub xmlns="http://jabber.org/protocol/pubsub">
            <items node="storage:bookmarks">
              <item id="current">
                <storage xmlns="storage:bookmarks">
                  <conference jid="team@conference.example.org" name="Team" autojoin="1">
                    <nick>alice</nick>
                  </conference>
                </storage>
              </item>
            </items>
          </pubsub>
        </iq>
      ''');
      final b48 = XmppClient.parseBookmarksFromElement(xep48Doc.rootElement);
      expect(b48, hasLength(1));
      expect(b48.first.roomJid, 'team@conference.example.org');
      expect(b48.first.autojoin, isTrue);
    });
  });

  test('TimelineSpec JSON round-trip preserves Deck column configuration', () {
    const spec = TimelineSpec(kind: 'list', title: 'Kreis: Friendica', param: '42');
    final restored = TimelineSpec.fromJson(spec.toJson());
    expect(restored.kind, 'list');
    expect(restored.title, 'Kreis: Friendica');
    expect(restored.param, '42');
    expect(restored, equals(spec));
  });

  test('FriendicaBbcodePreview converts BBCode, inline [img], spoilers, and extracts hashtags', () {
    const raw = 'Hallo [b]Welt[/b]!\n'
        '[img]https://example.org/photo/123-0.png[/img]\n'
        '[spoiler=Geheim]Versteckt[/spoiler]\n'
        '[code][b]nicht fett[/b][/code]\n'
        '#friendica #Rarounic';
    final html = FriendicaBbcodePreview.toHtml(raw);
    expect(html, contains('<strong>Welt</strong>'));
    expect(html, contains('<img src="https://example.org/photo/123-0.png" />'));
    expect(html, contains('<blockquote class="spoiler">'));
    expect(html, contains('<pre><code>[b]nicht fett[/b]</code></pre>'));
    expect(FriendicaBbcodePreview.extractHashtags(raw), ['friendica', 'Rarounic']);
  });

  test('PlatformLogo resolves official Friendica, Mastodon, Bluesky & Diaspora SVGs', () {
    final friendica = PlatformLogo.resolve(network: 'dfrn');
    expect(friendica.assetPath, 'assets/platforms/color/friendica.svg');
    expect(friendica.isColor, isTrue);

    final mastodon = PlatformLogo.resolve(platform: 'Mastodon', network: 'apub');
    expect(mastodon.assetPath, 'assets/platforms/color/mastodon.svg');
    expect(mastodon.isColor, isTrue);

    final bluesky = PlatformLogo.resolve(platform: 'Bluesky', network: 'at');
    expect(bluesky.assetPath, 'assets/platforms/color/bluesky.svg');

    final diaspora = PlatformLogo.resolve(network: 'diaspora');
    expect(diaspora.assetPath, 'assets/platforms/mono/diaspora.svg');
    expect(diaspora.isColor, isFalse);

    final sharkey = PlatformLogo.resolve(platform: 'Sharkey', network: 'apub');
    expect(sharkey.assetPath, 'assets/platforms/color/sharky.svg');
  });

  test('Clickable Friendica image BBCode matches Fancybox lightbox format & renders cleanly in preview', () {
    const media = MediaAttachment(
      id: '99',
      type: 'image',
      url: 'https://friendica.opensocial.space/photo/abc123-0.png',
      previewUrl: 'https://friendica.opensocial.space/photo/abc123-1.png',
      description: 'Desktop Screenshot',
    );
    expect(
      media.bbcode,
      '[url=https://friendica.opensocial.space/photo/abc123-0.png]'
      '[img=https://friendica.opensocial.space/photo/abc123-1.png]Desktop Screenshot[/img][/url]',
    );

    const smallMedia = MediaAttachment(
      id: '100',
      type: 'image',
      url: 'https://friendica.opensocial.space/photo/small1-0.png',
      previewUrl: '',
    );
    expect(
      smallMedia.bbcode,
      '[url=https://friendica.opensocial.space/photo/small1-0.png]'
      '[img=https://friendica.opensocial.space/photo/small1-0.png][/img][/url]',
    );

    final previewHtml = FriendicaBbcodePreview.toHtml(media.bbcode);
    expect(
      previewHtml,
      contains(
        '<p><a href="https://friendica.opensocial.space/photo/abc123-0.png">'
        '<img src="https://friendica.opensocial.space/photo/abc123-1.png" '
        'alt="Desktop Screenshot" title="Desktop Screenshot" /></a></p>',
      ),
    );
    expect(previewHtml.contains('<a href="https://friendica.opensocial.space/photo/abc123-0.png"><p>'), isFalse);
  });

  test('StatusCard.filterNonInlineAttachments deduplicates remote Friendica proxy attachments via remote_url', () {
    final status = FriendicaStatus.fromJson({
      'id': '555',
      'created_at': '2026-12-13T09:49:00.000Z',
      'content': '<p>Gleiches Bild</p>',
      'account': {'id': '7', 'username': 'feb', 'acct': 'feb@loma.ml', 'display_name': 'Matthias (feb)'},
      'friendica': {
        'content': '<p>Gleiches Bild</p>'
            '<a href="https://loma.ml/photo/18523097486b1dd5c1866ae060756398-0.png">'
            '<img src="https://loma.ml/photo/18523097486b1dd5c1866ae060756398-1.png" alt="Zwei Artikel"/></a>',
      },
      'media_attachments': [
        {
          'id': '98765',
          'type': 'image',
          'url': 'https://friendica.opensocial.space/photo/preview/98765',
          'preview_url': 'https://friendica.opensocial.space/photo/preview/640/98765',
          'remote_url': 'https://loma.ml/photo/18523097486b1dd5c1866ae060756398-0.png',
          'description': 'Zwei Artikel',
        },
        {
          'id': '98766',
          'type': 'image',
          'url': 'https://friendica.opensocial.space/photo/preview/98766',
          'preview_url': 'https://friendica.opensocial.space/photo/preview/640/98766',
          'remote_url': 'https://loma.ml/photo/ffffffffffffffffffffffffffffffff-0.png',
          'description': 'Zweites separates Bild',
        },
      ],
    });

    final remaining = StatusCard.filterNonInlineAttachments(status);
    expect(remaining, hasLength(1));
    expect(remaining.first.id, '98766');
  });

  test('XmppClient.parseChatMessageElement parses XEP-0313 MAM message & XEP-0308 <replace>', () {
    final doc = XmlDocument.parse('''
      <message from="helup@conference.trashserver.net/thofied" type="groupchat" id="corr_2">
        <body>Korrigierter Text</body>
        <replace xmlns="urn:xmpp:message-correct:0" id="orig_1"/>
      </message>
    ''');
    final parsed = XmppClient.parseChatMessageElement(
      doc.rootElement,
      ownBareJid: 'raroun@trashserver.net',
      isArchive: true,
      overrideTimestamp: DateTime.utc(2026, 12, 12, 15, 32),
      archiveChatJid: 'helup@conference.trashserver.net',
      archiveIsMuc: true,
    );
    expect(parsed, isNotNull);
    expect(parsed!.chatJid, 'helup@conference.trashserver.net');
    expect(parsed.senderName, 'thofied');
    expect(parsed.body, 'Korrigierter Text');
    expect(parsed.isArchive, isTrue);
    expect(parsed.replacesId, 'orig_1');
  });

  group('XEP-0384 OMEMO End-to-End Encryption', () {
    test('full Alice <-> Bob Signal X3DH + Double Ratchet + AES-128-GCM round-trip', () async {
      final alice = OmemoManager(
        ownBareJid: 'alice@trashserver.net',
        storage: InMemoryOmemoStorageBackend(),
      );
      final bob = OmemoManager(
        ownBareJid: 'bob@trashserver.net',
        storage: InMemoryOmemoStorageBackend(),
      );
      final eve = OmemoManager(
        ownBareJid: 'eve@trashserver.net',
        storage: InMemoryOmemoStorageBackend(),
      );

      await alice.initialize();
      await bob.initialize();
      await eve.initialize();

      // Fingerprint must follow Conversations 8x8 hex group format (64 hex + 7 spaces = 71 chars)
      final aliceFp = await alice.getOwnFingerprint();
      expect(aliceFp.split(' '), hasLength(8));
      expect(aliceFp.length, 71);

      // Merging own device list preserves existing devices (e.g. Conversations on Android)
      final merged = alice.buildMergedOwnDeviceList([987654321]);
      expect(merged, containsAll([987654321, alice.ownDeviceId]));

      // Publish & parse Bob's PEP bundle XML
      final bobBundleXml = await bob.buildLocalBundleXml();
      final bobBundleParsed = OmemoBundle.parseFromElement(
        XmlDocument.parse(bobBundleXml).rootElement,
        bob.ownDeviceId,
      );
      expect(bobBundleParsed, isNotNull);
      expect(bobBundleParsed!.preKeys.length, greaterThanOrEqualTo(50));

      // Alice learns Bob's device list & establishes X3DH session from Bob's bundle
      await alice.updateDeviceList('bob@trashserver.net', [bob.ownDeviceId]);
      final okSession = await alice.processRemoteBundle(
        'bob@trashserver.net',
        bob.ownDeviceId,
        bobBundleParsed,
      );
      expect(okSession, isTrue);

      // 1. Alice -> Bob first message (PreKeySignalMessage, prekey="true")
      const msg1 = 'Hallo Bob! Schöne Grüße aus Rarounic 🔐✨';
      final enc1 = await alice.encryptMessage(
        recipientBareJids: ['bob@trashserver.net'],
        plaintext: msg1,
      );
      expect(enc1.isSuccess, isTrue);
      expect(enc1.encryptedXml, contains('prekey="true"'));
      expect(enc1.encryptedXml, contains('xmlns="eu.siacs.conversations.axolotl"'));

      final encEl1 = XmlDocument.parse(enc1.encryptedXml!).rootElement;

      // Bob decrypts Alice's PreKey message
      final dec1 = await bob.decryptEncryptedElement(
        encryptedEl: encEl1,
        senderBareJid: 'alice@trashserver.net',
      );
      expect(dec1.status, OmemoDecryptStatus.success);
      expect(dec1.plaintext, msg1);

      // Eve (different device ID) receives graceful notForThisDevice status
      final eveDec = await eve.decryptEncryptedElement(
        encryptedEl: encEl1,
        senderBareJid: 'alice@trashserver.net',
      );
      expect(eveDec.status, OmemoDecryptStatus.notForThisDevice);

      // 2. Bob replies to Alice using the established Double Ratchet session
      await bob.updateDeviceList('alice@trashserver.net', [alice.ownDeviceId]);
      const msg2 = 'Hi Alice, OMEMO klappt perfekt mit Umlauten: äöüß!';
      final enc2 = await bob.encryptMessage(
        recipientBareJids: ['alice@trashserver.net'],
        plaintext: msg2,
      );
      expect(enc2.isSuccess, isTrue);

      final dec2 = await alice.decryptEncryptedElement(
        encryptedEl: XmlDocument.parse(enc2.encryptedXml!).rootElement,
        senderBareJid: 'bob@trashserver.net',
      );
      expect(dec2.status, OmemoDecryptStatus.success);
      expect(dec2.plaintext, msg2);

      // 3. Alice sends a follow-up (normal SignalMessage after ratchet turn)
      const msg3 = 'Super, Double Ratchet läuft!';
      final enc3 = await alice.encryptMessage(
        recipientBareJids: ['bob@trashserver.net'],
        plaintext: msg3,
      );
      expect(enc3.isSuccess, isTrue);
      final dec3 = await bob.decryptEncryptedElement(
        encryptedEl: XmlDocument.parse(enc3.encryptedXml!).rootElement,
        senderBareJid: 'alice@trashserver.net',
      );
      expect(dec3.status, OmemoDecryptStatus.success);
      expect(dec3.plaintext, msg3);
    });
  });

  test('TimelineView.mergeRefreshedStatuses keeps scroll position stable & buffers new posts', () {
    FriendicaStatus makeStatus(String id, {int favs = 0}) => FriendicaStatus.fromJson({
          'id': id,
          'created_at': '2026-12-13T10:00:00.000Z',
          'content': '<p>Post $id</p>',
          'favourites_count': favs,
          'account': {'id': '1', 'username': 'u', 'acct': 'u@example.org', 'display_name': 'U'},
        });

    final current = [makeStatus('3', favs: 1), makeStatus('2'), makeStatus('1')];
    final incoming = [makeStatus('5'), makeStatus('4'), makeStatus('3', favs: 9), makeStatus('2')];

    // While scrolled down (preservePosition = true): existing indices stay identical,
    // counts update in-place, and new posts go into pendingNewStatuses (0 px shift!).
    final preserved = TimelineView.mergeRefreshedStatuses(
      current: current,
      existingPending: const [],
      incoming: incoming,
      preservePosition: true,
    );
    expect(preserved.visibleStatuses.map((s) => s.id).toList(), ['3', '2', '1']);
    expect(preserved.visibleStatuses.first.favouritesCount, 9);
    expect(preserved.pendingNewStatuses.map((s) => s.id).toList(), ['5', '4']);

    // Subsequent poll accumulates even newer posts without duplicates
    final preserved2 = TimelineView.mergeRefreshedStatuses(
      current: preserved.visibleStatuses,
      existingPending: preserved.pendingNewStatuses,
      incoming: [makeStatus('6'), makeStatus('5'), makeStatus('4'), makeStatus('3', favs: 12)],
      preservePosition: true,
    );
    expect(preserved2.visibleStatuses.map((s) => s.id).toList(), ['3', '2', '1']);
    expect(preserved2.visibleStatuses.first.favouritesCount, 12);
    expect(preserved2.pendingNewStatuses.map((s) => s.id).toList(), ['6', '5', '4']);

    // Manual refresh at top (preservePosition = false) prepends new items while keeping older pages
    final atTop = TimelineView.mergeRefreshedStatuses(
      current: current,
      existingPending: preserved.pendingNewStatuses,
      incoming: incoming,
      preservePosition: false,
    );
    expect(atTop.visibleStatuses.map((s) => s.id).toList(), ['5', '4', '3', '2', '1']);
    expect(atTop.pendingNewStatuses, isEmpty);
  });

  test('SecureTokenStore vault2 cascade (AES-256-GCM + XChaCha20-Poly1305) encrypts, rejects wrong key, and auto-migrates legacy aes256gcm & b64', () async {
    final tmpDir = await Directory.systemTemp.createTemp('rarounic_vault2_test_');
    addTearDown(() => tmpDir.delete(recursive: true));

    final keyA = Uint8List.fromList(List<int>.generate(32, (i) => i + 1));
    final keyB = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));

    final storeA = SecureTokenStore(
      directoryProvider: () async => tmpDir,
      masterKeyProvider: () async => keyA,
    );

    const secret = 'SuperGeheimesPasswort!äöüß🔐';
    await storeA.write(key: 'xmpp_pass', value: secret);

    // Raw file on disk must hold vault2: dual-cipher ciphertext and never the plaintext
    final vaultFile = File('${tmpDir.path}${Platform.pathSeparator}rarounic_vault.json');
    final rawContent = await vaultFile.readAsString();
    expect(rawContent, contains('vault2:'));
    expect(rawContent, isNot(contains(secret)));
    expect(await storeA.read(key: 'xmpp_pass'), secret);

    // Different master key must fail authentication and return null
    final storeB = SecureTokenStore(
      directoryProvider: () async => tmpDir,
      masterKeyProvider: () async => keyB,
    );
    expect(await storeB.read(key: 'xmpp_pass'), isNull);

    // Legacy aes256gcm: entry must be readable AND transparently upgraded on disk to vault2:
    final legacyAes = await SecureTokenStore.encryptAes256Gcm('legacy-aes-secret-456', keyA);
    expect(legacyAes, startsWith('aes256gcm:'));
    await vaultFile.writeAsString(jsonEncode({'aes_tok': legacyAes}), flush: true);
    expect(await storeA.read(key: 'aes_tok'), 'legacy-aes-secret-456');
    final upgradedAesRaw = await vaultFile.readAsString();
    expect(upgradedAesRaw, contains('vault2:'));
    expect(upgradedAesRaw, isNot(contains('aes256gcm:')));
    expect(await storeA.read(key: 'aes_tok'), 'legacy-aes-secret-456');

    // Legacy b64: entry must be readable AND transparently upgraded on disk to vault2:
    final legacyMap = {'legacy_tok': 'b64:${base64Encode(utf8.encode('legacy-secret-123'))}'};
    await vaultFile.writeAsString(jsonEncode(legacyMap), flush: true);
    expect(await storeA.read(key: 'legacy_tok'), 'legacy-secret-123');
    final migratedRaw = await vaultFile.readAsString();
    expect(migratedRaw, contains('vault2:'));
    expect(migratedRaw, isNot(contains('b64:')));
  });

  test('MasterPasswordService Argon2id setup, unlock, rotation, and legacy pbkdf2_v1 auto-migration', () async {
    final tmpDir = await Directory.systemTemp.createTemp('rarounic_master_pw_test_');
    addTearDown(() {
      MasterPasswordService.lock();
      tmpDir.deleteSync(recursive: true);
    });
    MasterPasswordService.lock();

    final service = MasterPasswordService(
      directoryProvider: () async => tmpDir,
      portableModeDetector: () async => true,
      pbkdf2Iterations: 5000, // fast parameters for unit test; prod uses OWASP defaults
      argon2MemoryKiB: 1024,
      argon2Iterations: 1,
    );

    // First run in portable mode requires setup
    expect(await service.checkStatus(), MasterPasswordStatus.needsSetup);

    await service.setupMasterPassword('MeinStarkesKennwort!');
    expect(await service.checkStatus(), MasterPasswordStatus.unlocked);

    final metaFile = File('${tmpDir.path}${Platform.pathSeparator}rarounic_master.json');
    expect(await metaFile.readAsString(), contains('argon2id_v2'));

    // Vault now encrypts with Master Password vault2: cascade (even on Windows!)
    final store = SecureTokenStore(directoryProvider: () async => tmpDir);
    await store.write(key: 'tok', value: 'portable-secret-xyz');
    final vaultFile = File('${tmpDir.path}${Platform.pathSeparator}rarounic_vault.json');
    final rawVault = await vaultFile.readAsString();
    expect(rawVault, contains('vault2:'));
    expect(rawVault, isNot(contains('portable-secret-xyz')));

    // Simulate app restart (lock clears RAM key)
    MasterPasswordService.lock();
    expect(await service.checkStatus(), MasterPasswordStatus.locked);
    expect(await service.unlock('FalschesPasswort'), isFalse);
    expect(await service.unlock('MeinStarkesKennwort!'), isTrue);
    expect(await store.read(key: 'tok'), 'portable-secret-xyz');

    // Rotate Master Password and verify secret remains readable under new password only
    expect(
      await service.changeMasterPassword(
        currentPassword: 'Falsch',
        newPassword: 'NeuesKennwort2026!',
      ),
      isFalse,
    );
    expect(
      await service.changeMasterPassword(
        currentPassword: 'MeinStarkesKennwort!',
        newPassword: 'NeuesKennwort2026!',
      ),
      isTrue,
    );
    MasterPasswordService.lock();
    expect(await service.unlock('MeinStarkesKennwort!'), isFalse);
    expect(await service.unlock('NeuesKennwort2026!'), isTrue);
    expect(await store.read(key: 'tok'), 'portable-secret-xyz');

    // Legacy pbkdf2_v1 + aes256gcm: vault must unlock AND transparently migrate to argon2id_v2 + vault2:
    MasterPasswordService.lock();
    final legacySalt = Uint8List.fromList(List<int>.generate(16, (i) => i + 7));
    final legacyKey = await MasterPasswordService.deriveKey(
      password: 'AltKennwort123!',
      salt: legacySalt,
      iterations: 5000,
    );
    final legacyVerifier = await SecureTokenStore.encryptAes256Gcm('rarounic-master-v1', legacyKey);
    final legacySecret = await SecureTokenStore.encryptAes256Gcm('alter-token-wert', legacyKey);
    await metaFile.writeAsString(
      jsonEncode({
        'mode': 'pbkdf2_v1',
        'iterations': 5000,
        'salt': base64Encode(legacySalt),
        'verifier': legacyVerifier,
      }),
      flush: true,
    );
    await vaultFile.writeAsString(jsonEncode({'old_tok': legacySecret}), flush: true);

    expect(await service.checkStatus(), MasterPasswordStatus.locked);
    expect(await service.unlock('Falsch'), isFalse);
    expect(await service.unlock('AltKennwort123!'), isTrue);
    // Secret readable and both metadata & vault upgraded on disk
    expect(await store.read(key: 'old_tok'), 'alter-token-wert');
    expect(await metaFile.readAsString(), contains('argon2id_v2'));
    final upgradedVault = await vaultFile.readAsString();
    expect(upgradedVault, contains('vault2:'));
    expect(upgradedVault, isNot(contains('aes256gcm:')));

    // Subsequent unlock uses upgraded Argon2id metadata seamlessly
    MasterPasswordService.lock();
    expect(await service.unlock('AltKennwort123!'), isTrue);
    expect(await store.read(key: 'old_tok'), 'alter-token-wert');
  });

  test('SidebarLayoutConfig reorders groups & items, round-trips JSON, and merges missing defaults',
      () {
    var cfg = SidebarLayoutConfig.defaults;
    expect(cfg.groupOrder, ['streams', 'communication', 'collections', 'tools', 'filters']);

    // Drag 'collections' (index 2) to the very top (index 0)
    cfg = cfg.reorderGroup(2, 0);
    expect(cfg.groupOrder.first, 'collections');

    // Move 'filters' up by 1 using arrow helper
    cfg = cfg.moveGroup('filters', -1);
    expect(cfg.groupOrder[3], 'filters');

    // Reorder items inside 'tools' (move 'settings' from index 4 to index 0)
    final visibleTools = cfg.itemsFor('tools');
    cfg = cfg.reorderItem('tools', visibleTools, 4, 0);
    expect(cfg.itemsFor('tools').first, 'settings');

    // Move 'photos' down by 1 within 'tools'
    cfg = cfg.moveItem('tools', cfg.itemsFor('tools'), 'photos', 1);
    expect(cfg.itemsFor('tools')[2], 'photos');

    // JSON round-trip preserves exact ordering
    final decoded = SidebarLayoutConfig.fromJson(
      jsonDecode(jsonEncode(cfg.toJson())) as Map<String, dynamic>,
    );
    expect(decoded.groupOrder, cfg.groupOrder);
    expect(decoded.itemsFor('tools'), cfg.itemsFor('tools'));

    // Partial/legacy JSON automatically appends missing groups & items
    final partial = SidebarLayoutConfig.fromJson({
      'groupOrder': ['tools', 'unknown_legacy'],
      'itemOrders': {
        'streams': ['federated', 'home'],
      },
    });
    expect(partial.groupOrder.first, 'tools');
    expect(partial.groupOrder.length, SidebarLayoutConfig.defaultGroupOrder.length);
    expect(partial.itemsFor('streams'), ['federated', 'home', 'local', 'deck']);
  });

  test('StatusCard.shouldShowDeliveryTracker hides stale 169/170 federation bars', () {
    final now = DateTime.utc(2026, 12, 13, 15, 0);
    FriendicaStatus makePost({
      required DateTime createdAt,
      required int total,
      required int done,
    }) =>
        FriendicaStatus.fromJson({
          'id': '1',
          'created_at': createdAt.toIso8601String(),
          'content': '<p>Hallo</p>',
          'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun', 'display_name': 'Raroun'},
          'friendica': {
            'delivery_data': {
              'delivery_queue_count': total,
              'delivery_queue_done': done,
              'delivery_queue_failed': 0,
            },
          },
        });

    // Fresh post (5 min old) at 169/170 -> still show
    expect(
      StatusCard.shouldShowDeliveryTracker(
        makePost(createdAt: now.subtract(const Duration(minutes: 5)), total: 170, done: 169),
        now: now,
      ),
      isTrue,
    );

    // Stuck at 169/170 after 35 min -> auto-hide!
    expect(
      StatusCard.shouldShowDeliveryTracker(
        makePost(createdAt: now.subtract(const Duration(minutes: 35)), total: 170, done: 169),
        now: now,
      ),
      isFalse,
    );

    // Still genuinely federating (50/170) after 45 min -> still show
    expect(
      StatusCard.shouldShowDeliveryTracker(
        makePost(createdAt: now.subtract(const Duration(minutes: 45)), total: 170, done: 50),
        now: now,
      ),
      isTrue,
    );

    // Older than 2 hours -> always hide regardless of progress
    expect(
      StatusCard.shouldShowDeliveryTracker(
        makePost(createdAt: now.subtract(const Duration(hours: 2, minutes: 5)), total: 170, done: 50),
        now: now,
      ),
      isFalse,
    );
  });

  group('AppL10n automatic OS locale detection', () {
    test('resolves German OS locales to de and all others to en', () {
      expect(AppL10n.resolveLocale(const Locale('de', 'DE'), AppL10n.supportedLocales), const Locale('de'));
      expect(AppL10n.resolveLocale(const Locale('de', 'AT'), AppL10n.supportedLocales), const Locale('de'));
      expect(AppL10n.resolveLocale(const Locale('de', 'CH'), AppL10n.supportedLocales), const Locale('de'));
      expect(AppL10n.resolveLocale(const Locale('en', 'US'), AppL10n.supportedLocales), const Locale('en'));
      expect(AppL10n.resolveLocale(const Locale('en', 'GB'), AppL10n.supportedLocales), const Locale('en'));
      expect(AppL10n.resolveLocale(const Locale('fr', 'FR'), AppL10n.supportedLocales), const Locale('en'));
      expect(AppL10n.resolveLocale(null, AppL10n.supportedLocales), const Locale('en'));
    });

    test('TimelineSpec.localizedTitle translates built-in stream titles and list prefixes', () {
      const home = TimelineSpec(kind: 'home', title: 'Netzwerk');
      const local = TimelineSpec(kind: 'local', title: 'Lokale Community');
      const fed = TimelineSpec(kind: 'federated', title: 'Globales Fediverse');
      const circle = TimelineSpec(kind: 'list', title: 'Kreis: Freunde', param: '42');
      const channel = TimelineSpec(kind: 'list', title: 'Kanal: Technik', param: 'channel:tech');

      expect(home.localizedTitle(true), 'Netzwerk');
      expect(home.localizedTitle(false), 'Network');
      expect(local.localizedTitle(false), 'Local Community');
      expect(fed.localizedTitle(false), 'Global Fediverse');
      expect(circle.localizedTitle(true), 'Kreis: Freunde');
      expect(circle.localizedTitle(false), 'Circle: Freunde');
      expect(channel.localizedTitle(false), 'Channel: Technik');
    });
  });

  group('Unread counters (Friendica native notifications & DMs)', () {
    test('countUnseenFriendicaNotifications only counts unseen items', () {
      final raw = [
        {'id': 1, 'seen': 0},
        {'id': 2, 'seen': false},
        {'id': 3, 'seen': 1},
        {'id': 4, 'seen': true},
        {'id': 5, 'seen': '1'},
        {'id': 6, 'seen': '0'},
      ];
      expect(FriendicaApiClient.countUnseenFriendicaNotifications(raw), 3);
      expect(FriendicaApiClient.countUnseenFriendicaNotifications(false), 0);
    });

    test('countCombinedUnreadNotifications unions v1 undismissed likes & native unseen without double-counting', () {
      const dummyAcc = FriendicaAccount(
        id: '1',
        username: 'jools',
        acct: 'jools@friendica.de',
        displayName: 'Jools',
      );
      final v1 = [
        FriendicaNotification(
          id: '100',
          type: 'favourite',
          createdAt: DateTime.utc(2026, 12, 22, 13, 27),
          account: dummyAcc,
          dismissed: false,
        ),
        FriendicaNotification(
          id: '101',
          type: 'favourite',
          createdAt: DateTime.utc(2026, 12, 22, 13, 26),
          account: dummyAcc,
          dismissed: false,
        ),
        FriendicaNotification(
          id: '102',
          type: 'mention',
          createdAt: DateTime.utc(2026, 12, 22, 12, 00),
          account: dummyAcc,
          dismissed: true,
        ),
      ];
      // Native Friendica bell is empty (e.g. likes not in `notify` table) -> still counts 2!
      expect(
        FriendicaApiClient.countCombinedUnreadNotifications(
          v1Undismissed: v1,
          nativeNotificationPayload: {'note': false},
        ),
        2,
      );
      // Native bell has overlap (`101`) + one native-only unseen (`200`) + one seen (`201`) -> 3 total!
      expect(
        FriendicaApiClient.countCombinedUnreadNotifications(
          v1Undismissed: v1,
          nativeNotificationPayload: [
            {'id': 101, 'seen': 0},
            {'id': 200, 'seen': 0},
            {'id': 201, 'seen': 1},
          ],
        ),
        3,
      );

      // Friendica v1 reply (`84210`, real text) + native notify row (`9102`, summary text)
      // with different IDs for the same author & timestamp -> deduplicated to 1 keeping rich text!
      const diritschka = FriendicaAccount(
        id: '55',
        username: 'diritschka',
        acct: 'diritschka@squeet.me',
        displayName: 'diritschka',
        url: 'https://squeet.me/profile/diritschka',
      );
      final v1Reply = FriendicaNotification(
        id: '84210',
        type: 'mention',
        createdAt: DateTime.utc(2026, 12, 24, 8, 41, 10),
        account: diritschka,
        status: FriendicaStatus(
          id: '5001',
          createdAt: DateTime.utc(2026, 12, 24, 8, 41, 10),
          account: diritschka,
          content: '<p>Danke, hat geholfen.</p>',
          url: 'https://friendica.opensocial.space/display/abc123',
        ),
        dismissed: false,
      );
      final nativePayload = [
        {
          'id': 9102,
          'seen': 0,
          'name': 'diritschka',
          'url': 'https://squeet.me/profile/diritschka',
          'msg_plain': 'diritschka hat deinen Kommentar "@diritschka" kommentiert',
          'created': '2026-12-24 08:41:12',
          'otype': 'item',
        },
      ];
      final merged = FriendicaApiClient.mergeAndDeduplicateNotifications(
        allV1: [v1Reply],
        unseenV1: [v1Reply],
        unseenNative: FriendicaApiClient.parseUnseenNativeNotifications(nativePayload),
      );
      expect(merged.length, 1);
      expect(merged.first.id, '84210');
      expect(merged.first.status?.plainText, 'Danke, hat geholfen.');
      expect(merged.first.companionIds, ['9102']);
      expect(
        FriendicaApiClient.countCombinedUnreadNotifications(
          v1Undismissed: [v1Reply],
          nativeNotificationPayload: nativePayload,
        ),
        1,
      );

      // Two distinct replies from the same author 30 seconds apart with different
      // concrete post IDs MUST NOT be collapsed into one!
      final nativeSecondDistinct = [
        ...nativePayload,
        {
          'id': 9103,
          'iid': 5002,
          'seen': 0,
          'name': 'diritschka',
          'url': 'https://squeet.me/profile/diritschka',
          'msg_plain': 'diritschka hat einen zweiten Kommentar geschrieben',
          'created': '2026-12-24 08:41:40',
          'otype': 'item',
        },
      ];
      final mergedDistinct = FriendicaApiClient.mergeAndDeduplicateNotifications(
        allV1: [v1Reply],
        unseenV1: [v1Reply],
        unseenNative: FriendicaApiClient.parseUnseenNativeNotifications(nativeSecondDistinct),
      );
      expect(mergedDistinct.length, 2);
    });

    test('countUnseenDirectMessages only counts unseen incoming DMs', () {
      final raw = [
        {'id': 10, 'friendica_seen': false},
        {'id': 11, 'friendica_seen': 0},
        {'id': 12, 'friendica_seen': true},
        {'id': 13, 'friendica_seen': 1},
      ];
      expect(FriendicaApiClient.countUnseenDirectMessages(raw), 2);
    });
  });

  group('ServerCapabilities detection (Friendica primary + Mastodon secondary)', () {
    test('detects Friendica vs Mastodon instances and scopes features cleanly', () {
      final friendicaInst = FriendicaInstance.fromJson({
        'domain': 'friendica.opensocial.space',
        'title': 'OpenSocial',
        'version': '2.8.0 (compatible; Friendica 2026.08-rc)',
        'friendica': {'version': '2026.08-rc', 'codename': 'Test', 'db_version': 1600},
      });
      expect(friendicaInst.isFriendica, isTrue);
      expect(friendicaInst.effectiveServerVersion, '2026.08-rc');

      final mastodonInst = FriendicaInstance.fromJson({
        'domain': 'mastodon.social',
        'title': 'Mastodon',
        'version': '4.3.2',
        'configuration': {
          'statuses': {'max_characters': 500, 'max_media_attachments': 4},
        },
      });
      expect(mastodonInst.isFriendica, isFalse);
      expect(mastodonInst.effectiveServerVersion, 'Mastodon 4.3.2');
      expect(mastodonInst.maxCharacters, 500);

      final mSession = AccountSession(
        id: 'alice@mastodon.social',
        instanceUrl: 'https://mastodon.social',
        authType: AuthType.oauth,
        username: 'alice',
        displayName: 'Alice',
        acct: 'alice',
        accountId: '1',
        friendicaVersion: mastodonInst.effectiveServerVersion,
      );
      expect(mSession.isMastodon, isTrue);
      expect(mSession.capabilities.supportsPhotoAlbums, isFalse);
      expect(mSession.capabilities.supportsCirclesAndAcl, isFalse);
      expect(mSession.capabilities.supportsDislikes, isFalse);
      expect(mSession.capabilities.supportsDirectMessages, isFalse);

      // Auth headers must only be attached to the account's own instance host
      expect(
        mSession.authHeadersForUrl('https://mastodon.social/photo/1', 'Bearer tok'),
        {'Authorization': 'Bearer tok'},
      );
      expect(
        mSession.authHeadersForUrl('https://other.server/photo/1', 'Bearer tok'),
        isNull,
      );
    });
  });

  group('MentionTrigger (@, !, # autocomplete)', () {
    test('detects @user, !forum, @user@domain, and #hashtag and replaces cleanly', () {
      final at = MentionTrigger.detect('Hallo @feb', 10);
      expect(at, isNotNull);
      expect(at!.sigil, '@');
      expect(at.query, 'feb');
      final appliedAt = at.apply('Hallo @feb', 'feb@libranet.de');
      expect(appliedAt.text, 'Hallo @feb@libranet.de ');

      final bang = MentionTrigger.detect('Frage an !frie', 14);
      expect(bang, isNotNull);
      expect(bang!.sigil, '!');
      expect(bang.query, 'frie');
      final appliedBang = bang.apply('Frage an !frie', 'friendica@forum.example');
      expect(appliedBang.text, 'Frage an !friendica@forum.example ');

      final fullHandle = MentionTrigger.detect('Hi @feb@libra', 13);
      expect(fullHandle, isNotNull);
      expect(fullHandle!.sigil, '@');
      expect(fullHandle.query, 'feb@libra');

      final hash = MentionTrigger.detect('Test #lin', 9);
      expect(hash, isNotNull);
      expect(hash!.sigil, '#');
      expect(hash.query, 'lin');

      // Plain email in middle of word must NOT trigger
      expect(MentionTrigger.detect('mail@example.com', 16), isNull);
    });
  });

  group('ExifUtils (pure-Dart EXIF reader & lossless stripper)', () {
    /// Builds a valid synthetic JPEG containing APP1 EXIF (camera + orientation + GPS)
    /// and a dummy SOS + EOI payload to test parsing and lossless stripping.
    Uint8List buildTestJpeg({int orientation = 6, bool includeGps = true}) {
      // Build a clean big-endian TIFF block inside APP1:
      // Header (8) + IFD0 (2 + 5*12 + 4 = 66) = offset 74 for strings/sub-IFDs
      final tiff = Uint8List(512);
      final bd = ByteData.sublistView(tiff);
      tiff[0] = 0x4D; // 'M'
      tiff[1] = 0x4D; // 'M'
      bd.setUint16(2, 42, Endian.big);
      bd.setUint32(4, 8, Endian.big); // IFD0 offset

      void writeEntry(int pos, int tag, int type, int count, int valOrOff) {
        bd.setUint16(pos, tag, Endian.big);
        bd.setUint16(pos + 2, type, Endian.big);
        bd.setUint32(pos + 4, count, Endian.big);
        if (type == 3 && count == 1) {
          bd.setUint16(pos + 8, valOrOff, Endian.big);
        } else {
          bd.setUint32(pos + 8, valOrOff, Endian.big);
        }
      }

      int writeAscii(int pos, String s) {
        final bytes = [...utf8.encode(s), 0];
        tiff.setRange(pos, pos + bytes.length, bytes);
        return bytes.length;
      }

      int cursor = 80;
      final makeOff = cursor;
      final makeLen = writeAscii(cursor, 'Fujifilm');
      cursor += makeLen;
      final modelOff = cursor;
      final modelLen = writeAscii(cursor, 'X-T5');
      cursor += modelLen;
      final lensOff = cursor;
      final lensLen = writeAscii(cursor, 'XF35mmF1.4 R');
      cursor += lensLen;
      final dateOff = cursor;
      final dateLen = writeAscii(cursor, '2026:12:15 14:30:00');
      cursor += dateLen;

      // Exif Sub-IFD
      final exifIfdOff = cursor;
      bd.setUint16(exifIfdOff, 6, Endian.big);
      cursor += 2 + 6 * 12 + 4;
      final expOff = cursor;
      bd.setUint32(expOff, 1, Endian.big);
      bd.setUint32(expOff + 4, 250, Endian.big);
      cursor += 8;
      final fnOff = cursor;
      bd.setUint32(fnOff, 18, Endian.big);
      bd.setUint32(fnOff + 4, 10, Endian.big);
      cursor += 8;
      final flOff = cursor;
      bd.setUint32(flOff, 35, Endian.big);
      bd.setUint32(flOff + 4, 1, Endian.big);
      cursor += 8;

      writeEntry(exifIfdOff + 2 + 0 * 12, 0x829A, 5, 1, expOff); // ExposureTime 1/250
      writeEntry(exifIfdOff + 2 + 1 * 12, 0x829D, 5, 1, fnOff); // FNumber f/1.8
      writeEntry(exifIfdOff + 2 + 2 * 12, 0x8827, 3, 1, 400); // ISO 400
      writeEntry(exifIfdOff + 2 + 3 * 12, 0x9003, 2, dateLen, dateOff); // DateTimeOriginal
      writeEntry(exifIfdOff + 2 + 4 * 12, 0x920A, 5, 1, flOff); // FocalLength 35mm
      writeEntry(exifIfdOff + 2 + 5 * 12, 0xA434, 2, lensLen, lensOff); // LensModel
      bd.setUint32(exifIfdOff + 2 + 6 * 12, 0, Endian.big);

      // Optional GPS Sub-IFD (51° 33' 0" N, 7° 18' 36" E)
      int gpsIfdOff = 0;
      if (includeGps) {
        gpsIfdOff = cursor;
        bd.setUint16(gpsIfdOff, 4, Endian.big);
        cursor += 2 + 4 * 12 + 4;
        final latOff = cursor;
        bd.setUint32(latOff + 0, 51, Endian.big);
        bd.setUint32(latOff + 4, 1, Endian.big);
        bd.setUint32(latOff + 8, 33, Endian.big);
        bd.setUint32(latOff + 12, 1, Endian.big);
        bd.setUint32(latOff + 16, 0, Endian.big);
        bd.setUint32(latOff + 20, 1, Endian.big);
        cursor += 24;
        final lonOff = cursor;
        bd.setUint32(lonOff + 0, 7, Endian.big);
        bd.setUint32(lonOff + 4, 1, Endian.big);
        bd.setUint32(lonOff + 8, 18, Endian.big);
        bd.setUint32(lonOff + 12, 1, Endian.big);
        bd.setUint32(lonOff + 16, 36, Endian.big);
        bd.setUint32(lonOff + 20, 1, Endian.big);
        cursor += 24;

        // Inline ASCII 'N\0' and 'E\0' (<= 4 bytes stored in valueOffsetPos)
        writeEntry(gpsIfdOff + 2 + 0 * 12, 0x0001, 2, 2, 0x4E000000);
        writeEntry(gpsIfdOff + 2 + 1 * 12, 0x0002, 5, 3, latOff);
        writeEntry(gpsIfdOff + 2 + 2 * 12, 0x0003, 2, 2, 0x45000000);
        writeEntry(gpsIfdOff + 2 + 3 * 12, 0x0004, 5, 3, lonOff);
        bd.setUint32(gpsIfdOff + 2 + 4 * 12, 0, Endian.big);
      }

      // IFD0 entries
      final ifd0Count = includeGps ? 5 : 4;
      bd.setUint16(8, ifd0Count, Endian.big);
      writeEntry(10 + 0 * 12, 0x010F, 2, makeLen, makeOff);
      writeEntry(10 + 1 * 12, 0x0110, 2, modelLen, modelOff);
      writeEntry(10 + 2 * 12, 0x0112, 3, 1, orientation);
      writeEntry(10 + 3 * 12, 0x8769, 4, 1, exifIfdOff);
      if (includeGps) {
        writeEntry(10 + 4 * 12, 0x8825, 4, 1, gpsIfdOff);
      }
      bd.setUint32(10 + ifd0Count * 12, 0, Endian.big);

      final tiffSlice = tiff.sublist(0, cursor);
      final segLen = 2 + 6 + tiffSlice.length;

      final out = BytesBuilder()
        ..add(const [0xFF, 0xD8]) // SOI
        ..add([0xFF, 0xE1, (segLen >> 8) & 0xFF, segLen & 0xFF])
        ..add(const [0x45, 0x78, 0x69, 0x66, 0x00, 0x00]) // "Exif\0\0"
        ..add(tiffSlice)
        ..add(const [0xFF, 0xDA, 0x00, 0x04, 0x11, 0x22, 0x33, 0x44, 0xFF, 0xD9]); // SOS + EOI
      return out.toBytes();
    }

    test('parses camera settings, orientation, and GPS coordinates accurately', () {
      final jpeg = buildTestJpeg(orientation: 6, includeGps: true);
      final exif = ExifUtils.parseFromBytes(jpeg);
      expect(exif, isNotNull);
      expect(exif!.cameraDisplayName, 'Fujifilm X-T5');
      expect(exif.lensModel, 'XF35mmF1.4 R');
      expect(exif.exposureTime, '1/250 s');
      expect(exif.fNumber, 'f/1.8');
      expect(exif.iso, 400);
      expect(exif.focalLength, '35 mm');
      expect(exif.dateTimeOriginal, '15.12.2026 14:30');
      expect(exif.orientation, 6);
      expect(exif.hasGps, isTrue);
      expect(exif.gpsLatitude, closeTo(51.55, 0.01));
      expect(exif.gpsLongitude, closeTo(7.31, 0.01));
      final caption = exif.formatCameraCaption();
      expect(caption, '📷 Fujifilm X-T5 • XF35mmF1.4 R • 35 mm • f/1.8 • 1/250 s • ISO 400');
      expect(caption.contains('51.55'), isFalse);
    });

    test('gpsOnly mode scrubs GPS while preserving camera EXIF and image scan data', () {
      final jpeg = buildTestJpeg(orientation: 6, includeGps: true);
      final cleaned = ExifUtils.stripMetadata(jpeg, mode: ExifStripMode.gpsOnly);
      final exif = ExifUtils.parseFromBytes(cleaned);
      expect(exif, isNotNull);
      expect(exif!.hasGps, isFalse);
      expect(exif.gpsLatitude, isNull);
      expect(exif.cameraDisplayName, 'Fujifilm X-T5');
      expect(exif.exposureTime, '1/250 s');
      expect(exif.iso, 400);
      expect(exif.orientation, 6);
      // Scan payload bytes preserved verbatim
      expect(cleaned.sublist(cleaned.length - 10), jpeg.sublist(jpeg.length - 10));
    });

    test('all mode strips camera & GPS while keeping non-default portrait Orientation', () {
      final jpeg = buildTestJpeg(orientation: 6, includeGps: true);
      final cleaned = ExifUtils.stripMetadata(jpeg, mode: ExifStripMode.all);
      final exif = ExifUtils.parseFromBytes(cleaned);
      // Only minimal Orientation tag remains (no camera/GPS -> parseFromBytes returns null because isEmpty)
      expect(exif, isNull);
      // Verify minimal Orientation APP1 marker is still present and scan data intact
      expect(cleaned.length, lessThan(jpeg.length));
      expect(cleaned.sublist(cleaned.length - 10), jpeg.sublist(jpeg.length - 10));
    });
  });

  group('EventsView (birthday deduplication, ISO weeks & ICS export)', () {
    test('deduplicates yearly Friendica birthday rows, computes ISO weeks, and builds valid ICS', () {
      final raw = [
        FriendicaEvent(
          id: 1,
          name: 'Gerhard Hallsteins Geburtstag',
          type: 'birthday',
          startTime: DateTime(2024, 12, 23),
        ),
        FriendicaEvent(
          id: 2,
          name: 'Gerhard Hallsteins Geburtstag',
          type: 'birthday',
          startTime: DateTime(2025, 12, 23),
        ),
        FriendicaEvent(
          id: 3,
          name: 'Gerhard Hallsteins Geburtstag',
          type: 'birthday',
          startTime: DateTime(2026, 12, 23),
        ),
        FriendicaEvent(
          id: 4,
          name: 'Community-Treffen',
          type: 'event',
          startTime: DateTime.utc(2026, 12, 20, 18, 0),
          endTime: DateTime.utc(2026, 12, 20, 20, 0),
          place: 'Castrop-Rauxel',
          descHtml: '<p>Gemütlicher Austausch!</p>',
        ),
      ];

      final deduped = EventsView.deduplicateEvents(raw);
      expect(deduped.length, 2);
      expect(deduped.where((e) => e.isBirthday).length, 1);

      expect(EventsView.isoWeekNumber(DateTime(2026, 1, 1)), 1);
      expect(EventsView.isoWeekNumber(DateTime(2026, 12, 17)), 51);

      final icsBirthday = EventsView.buildIcsContent(deduped.first);
      expect(icsBirthday, contains('BEGIN:VCALENDAR'));
      expect(icsBirthday, contains('RRULE:FREQ=YEARLY'));
      expect(icsBirthday, contains('SUMMARY:Gerhard Hallsteins Geburtstag'));

      final icsEvent = EventsView.buildIcsContent(deduped.last);
      expect(icsEvent, contains('LOCATION:Castrop-Rauxel'));
      expect(icsEvent, contains('DESCRIPTION:Gemütlicher Austausch!'));
      expect(icsEvent, contains('DTSTART:20261220T180000Z'));

      // Ownership check: only own non-birthday events may be deleted
      final ownLocal = FriendicaEvent.fromJson({
        'id': 10,
        'uid': 1,
        'cid': 0,
        'name': 'Mein Event',
        'type': 'event',
        'uri': 'https://friendica.opensocial.space/event/10',
        'start_time': '2026-12-20 18:00:00',
      });
      final ownSelfCid = FriendicaEvent.fromJson({
        'id': 11,
        'uid': 1,
        'cid': 7,
        'name': 'Eigenes Event mit Self-CID',
        'type': 'event',
        'uri': 'https://friendica.opensocial.space/event/11',
        'start_time': '2026-12-20 18:00:00',
      });
      final foreignSameServer = FriendicaEvent.fromJson({
        'id': 12,
        'uid': 1,
        'cid': 42,
        'name': 'Fremdes Event gleicher Server',
        'type': 'event',
        'uri': 'https://friendica.opensocial.space/event/12',
        'start_time': '2026-12-20 18:00:00',
      });
      final foreignRemoteServer = FriendicaEvent.fromJson({
        'id': 13,
        'uid': 1,
        'cid': 0,
        'name': 'Fremdes Event anderer Server',
        'type': 'event',
        'uri': 'https://other.friendica.example/event/13',
        'start_time': '2026-12-20 18:00:00',
      });
      final birthdayEv = deduped.first;

      expect(
        ownLocal.isOwnedBy(myAccountId: '7', myInstanceUrl: 'https://friendica.opensocial.space'),
        isTrue,
      );
      expect(
        ownSelfCid.isOwnedBy(myAccountId: '7', myInstanceUrl: 'https://friendica.opensocial.space'),
        isTrue,
      );
      expect(
        foreignSameServer.isOwnedBy(
          myAccountId: '7',
          myInstanceUrl: 'https://friendica.opensocial.space',
        ),
        isFalse,
      );
      expect(
        foreignRemoteServer.isOwnedBy(
          myAccountId: '7',
          myInstanceUrl: 'https://friendica.opensocial.space',
        ),
        isFalse,
      );
      expect(
        birthdayEv.isOwnedBy(myAccountId: '7', myInstanceUrl: 'https://friendica.opensocial.space'),
        isFalse,
      );
    });
  });

  group('ConversationDraftsNotifier (per-conversation draft persistence)', () {
    test('builds scoped keys, round-trips JSON cleanly, and formats previews', () {
      final dmA = ConversationDraftsNotifier.dmKey('acc1', 'uri:https://example.org/dm/1');
      final dmB = ConversationDraftsNotifier.dmKey('acc1', 'uri:https://example.org/dm/2');
      final xmppA = ConversationDraftsNotifier.xmppKey('Alice@Example.org', 'Bob@Chat.org');
      final threadA = ConversationDraftsNotifier.threadKey('acc1', '42');

      expect(dmA, isNot(dmB));
      expect(xmppA, 'xmpp:alice@example.org:bob@chat.org');
      expect(threadA, 'thread:acc1:42');

      final encoded = ConversationDraftsNotifier.encodeDraftsJson({
        dmA: 'Hallo Matthias, wir können das gern besprechen!',
        dmB: '   \n  ', // whitespace-only should be dropped
        xmppA: 'Bin gleich da',
        threadA: 'Super Idee!',
      });
      final decoded = ConversationDraftsNotifier.decodeDraftsJson(encoded);
      expect(decoded.length, 3);
      expect(decoded[dmA], 'Hallo Matthias, wir können das gern besprechen!');
      expect(decoded.containsKey(dmB), isFalse);
      expect(decoded[xmppA], 'Bin gleich da');
      expect(decoded[threadA], 'Super Idee!');

      expect(ConversationDraftsNotifier.decodeDraftsJson('not-valid-json'), isEmpty);

      expect(
        ConversationDraftsNotifier.previewText(
          'Schau mal:\n[url=https://ex/p/1][img=https://ex/p/1.jpg][/img][/url]   cool!',
          isDe: true,
        ),
        'Schau mal: [Foto] cool!',
      );
      expect(
        ConversationDraftsNotifier.previewText(
          '[img]https://ex/p/2.jpg[/img] hi',
          isDe: false,
        ),
        '[Photo] hi',
      );
    });
  });

  group('Modern XMPP XEPs (0333, 0359, 0444, 0461/0428, 0424, 0393, 0454, 0084)', () {
    test('XEP-0359 stanza-id & XEP-0333 displayed markers work in MUC and 1:1', () {
      final mucMsgXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/feb" id="client-42">
          <stanza-id xmlns="urn:xmpp:sid:0" by="dev@conference.example.org" id="srv-uuid-99"/>
          <body>ActivityPub 1.1 ist draußen!</body>
        </message>
      ''').rootElement;
      final parsed = XmppClient.parseChatMessageElement(
        mucMsgXml,
        ownBareJid: 'raroun@example.org',
      );
      expect(parsed, isNotNull);
      expect(parsed!.id, 'client-42');
      expect(parsed.stanzaId, 'srv-uuid-99');
      expect(parsed.matchesId('srv-uuid-99'), isTrue);
      expect(parsed.matchesId('client-42'), isTrue);
      expect(parsed.referenceId(), 'srv-uuid-99');

      final displayedXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/tuxi">
          <displayed xmlns="urn:xmpp:chat-markers:0" id="srv-uuid-99"/>
          <x xmlns="http://jabber.org/protocol/muc#user">
            <item jid="tuxi@example.org/Conversations"/>
          </x>
        </message>
      ''').rootElement;
      final marker = XmppClient.parseReadMarkerElement(
        displayedXml,
        ownBareJid: 'raroun@example.org',
      );
      expect(marker, isNotNull);
      expect(marker!.chatJid, 'dev@conference.example.org');
      expect(marker.readerId, 'tuxi@example.org');
      expect(marker.readerName, 'tuxi');
      expect(marker.messageId, 'srv-uuid-99');
      expect(marker.isOwnMarker, isFalse);

      final ownDisplayedXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/RarounMobile">
          <displayed xmlns="urn:xmpp:chat-markers:0" id="srv-uuid-99"/>
          <x xmlns="http://jabber.org/protocol/muc#user">
            <item jid="raroun@example.org/Conversations"/>
          </x>
        </message>
      ''').rootElement;
      final ownMarker = XmppClient.parseReadMarkerElement(
        ownDisplayedXml,
        ownBareJid: 'raroun@example.org',
      );
      expect(ownMarker, isNotNull);
      expect(ownMarker!.isOwnMarker, isTrue);
    });

    test('XEP-0444 emoji reactions parse additions and empty clears', () {
      final addXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/feb">
          <reactions xmlns="urn:xmpp:reactions:0" id="srv-uuid-99">
            <reaction>👍</reaction>
            <reaction>🎉</reaction>
          </reactions>
        </message>
      ''').rootElement;
      final r1 = XmppClient.parseReactionElement(addXml, ownBareJid: 'raroun@example.org');
      expect(r1, isNotNull);
      expect(r1!.messageId, 'srv-uuid-99');
      expect(r1.emojis, ['👍', '🎉']);

      final clearXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/feb">
          <reactions xmlns="urn:xmpp:reactions:0" id="srv-uuid-99"/>
        </message>
      ''').rootElement;
      final r2 = XmppClient.parseReactionElement(clearXml, ownBareJid: 'raroun@example.org');
      expect(r2, isNotNull);
      expect(r2!.emojis, isEmpty);
    });

    test('XEP-0461 reply & XEP-0428 Unicode codepoint fallback stripping', () {
      const prefix = '> Hallo 🚀 Welt\n';
      final endRunes = prefix.runes.length;
      final replyXml = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/tuxi" id="r-1">
          <reply xmlns="urn:xmpp:reply:0" to="dev@conference.example.org/feb" id="srv-uuid-99"/>
          <fallback xmlns="urn:xmpp:fallback:0" for="urn:xmpp:reply:0">
            <body start="0" end="$endRunes"/>
          </fallback>
          <body>${prefix}Danke für den Hinweis!</body>
        </message>
      ''').rootElement;
      final msg = XmppClient.parseChatMessageElement(
        replyXml,
        ownBareJid: 'raroun@example.org',
      );
      expect(msg, isNotNull);
      expect(msg!.replyToId, 'srv-uuid-99');
      expect(msg.replyToJid, 'dev@conference.example.org/feb');
      expect(msg.body, 'Danke für den Hinweis!');
    });

    test('XEP-0424 retraction parses modern v1 and legacy v0 fasten stanzas', () {
      final modern = XmlDocument.parse('''
        <message type="chat" from="feb@example.org/Conversations" to="raroun@example.org">
          <retract xmlns="urn:xmpp:message-retract:1" id="msg-123"/>
          <body>This person attempted to retract a previous message</body>
        </message>
      ''').rootElement;
      final ev1 = XmppClient.parseRetractionElement(modern, ownBareJid: 'raroun@example.org');
      expect(ev1, isNotNull);
      expect(ev1!.targetMessageId, 'msg-123');

      final legacy = XmlDocument.parse('''
        <message type="groupchat" from="dev@conference.example.org/feb">
          <apply-to xmlns="urn:xmpp:fasten:0" id="srv-uuid-55">
            <retract xmlns="urn:xmpp:message-retract:0"/>
          </apply-to>
        </message>
      ''').rootElement;
      final ev2 = XmppClient.parseRetractionElement(legacy, ownBareJid: 'raroun@example.org');
      expect(ev2, isNotNull);
      expect(ev2!.targetMessageId, 'srv-uuid-55');
    });

    test('XEP-0393 styling parses blocks & inline spans without mangling URLs or snake_case', () {
      const sample = '> Zitat von feb\n'
          'Das ist *fett*, _kursiv_, ~alt~ und `code` mit my_snake_var und https://example.org/foo_bar_baz.\n'
          '```\nfinal x = 42;\n```';
      final blocks = XmppMessageStyling.parseBlocks(sample);
      expect(blocks.length, 3);
      expect(blocks[0].kind, XmppBlockKind.quote);
      expect(blocks[0].text, 'Zitat von feb');
      expect(blocks[1].kind, XmppBlockKind.paragraph);
      expect(blocks[2].kind, XmppBlockKind.codeBlock);
      expect(blocks[2].text, 'final x = 42;');

      final spans = blocks[1].spans;
      expect(spans.any((s) => s.kind == XmppInlineKind.bold && s.text == 'fett'), isTrue);
      expect(spans.any((s) => s.kind == XmppInlineKind.italic && s.text == 'kursiv'), isTrue);
      expect(spans.any((s) => s.kind == XmppInlineKind.strike && s.text == 'alt'), isTrue);
      expect(spans.any((s) => s.kind == XmppInlineKind.code && s.text == 'code'), isTrue);
      expect(
        spans.any((s) => s.kind == XmppInlineKind.link && s.text == 'https://example.org/foo_bar_baz'),
        isTrue,
      );
      expect(
        spans.any((s) => s.kind == XmppInlineKind.plain && s.text.contains('my_snake_var')),
        isTrue,
      );
    });

    test('XEP-0454 AES-GCM media encrypts/decrypts 12B & 16B IVs and XEP-0084 parses avatar hash', () async {
      final plain = Uint8List.fromList(utf8.encode('Secret OMEMO photo payload 12345'));
      final enc = await XmppAesGcmMedia.encryptBytes(plain);
      final url = enc.buildAesGcmUrl('https://upload.example.org/slots/photo.jpg');
      expect(url.startsWith('aesgcm://upload.example.org/slots/photo.jpg#'), isTrue);
      expect(XmppAesGcmMedia.extractUrls('Check $url now'), [url]);

      final parsed = XmppAesGcmMedia.parseUrl(url);
      expect(parsed, isNotNull);
      expect(parsed!.httpsUrl, 'https://upload.example.org/slots/photo.jpg');
      expect(parsed.isImage, isTrue);
      expect(parsed.iv.length, 12);
      expect(parsed.key.length, 32);

      final decrypted = await XmppAesGcmMedia.decryptBytes(
        enc.ciphertextWithTag,
        iv: parsed.iv,
        key: parsed.key,
      );
      expect(decrypted, plain);

      // Legacy 16-byte IV (96 hex chars) compatibility with older Conversations
      final iv16 = Uint8List.fromList(List<int>.generate(16, (i) => i + 1));
      final key32 = Uint8List.fromList(List<int>.generate(32, (i) => 255 - i));
      final box16 = await AesGcm.with256bits(nonceLength: 16).encrypt(
        plain,
        secretKey: SecretKey(key32),
        nonce: iv16,
      );
      final combined16 = Uint8List.fromList([...box16.cipherText, ...box16.mac.bytes]);
      final hex16 = [
        for (final b in [...iv16, ...key32]) b.toRadixString(16).padLeft(2, '0'),
      ].join();
      final parsed16 = XmppAesGcmMedia.parseUrl('aesgcm://upload.example.org/pic.png#$hex16');
      expect(parsed16, isNotNull);
      expect(parsed16!.iv.length, 16);
      final clear16 = await XmppAesGcmMedia.decryptBytes(
        combined16,
        iv: parsed16.iv,
        key: parsed16.key,
      );
      expect(clear16, plain);

      // XEP-0084 User Avatar metadata hash extraction
      final avatarIq = XmlDocument.parse('''
        <iq type="result" from="feb@example.org">
          <pubsub xmlns="http://jabber.org/protocol/pubsub">
            <items node="urn:xmpp:avatar:metadata">
              <item id="111f4b3c50d7b0df729d299bc6f8e9ef9066971f">
                <metadata xmlns="urn:xmpp:avatar:metadata">
                  <info bytes="12345" id="111f4b3c50d7b0df729d299bc6f8e9ef9066971f" type="image/png"/>
                </metadata>
              </item>
            </items>
          </pubsub>
        </iq>
      ''').rootElement;
      expect(
        XmppClient.parseAvatarHashFromElement(avatarIq),
        '111f4b3c50d7b0df729d299bc6f8e9ef9066971f',
      );
    });

    test('XEP-0045 XmppMucMember ranks owners/admins/mods/members and formats displayName & badges', () {
      const owner = XmppMucMember(
        roomJid: 'dev@conference.example.org',
        key: 'feb@example.org',
        nick: 'feb',
        bareJid: 'feb@example.org',
        affiliation: 'owner',
        role: 'moderator',
        presence: XmppPresenceState.online,
      );
      const offlineMember = XmppMucMember(
        roomJid: 'dev@conference.example.org',
        key: 'tuxi@example.org',
        bareJid: 'tuxi@example.org',
        affiliation: 'member',
        presence: XmppPresenceState.offline,
      );
      expect(owner.isOnline, isTrue);
      expect(owner.badgeLabel(true), 'Besitzer');
      expect(owner.badgeLabel(false), 'Owner');
      expect(offlineMember.isOnline, isFalse);
      expect(offlineMember.displayName, 'tuxi');
      expect(owner.rankWeight, lessThan(offlineMember.rankWeight));
    });
  });

  group('DirectMessage SQLite serialization & single-DM parsing', () {
    test('FriendicaDirectMessage round-trips cleanly through toJson / fromJson', () {
      final original = FriendicaDirectMessage(
        id: 4242,
        title: 'Performance',
        text: '<p>Hallo Welt!</p>',
        createdAt: DateTime.utc(2026, 12, 19, 10, 20, 30),
        senderId: 12,
        senderCid: 112,
        senderName: 'VegOS',
        senderScreenName: 'vegos_f06',
        senderAvatar: 'https://example.org/avatar/vegos.png',
        recipientId: 1,
        recipientCid: 101,
        recipientName: 'Raroun',
        recipientScreenName: 'raroun',
        recipientAvatar: 'https://example.org/avatar/raroun.png',
        uri: 'https://example.org/mail/4242',
        parentUri: 'https://example.org/mail/1000',
        seen: false,
      );

      final roundTripped = FriendicaDirectMessage.fromJson(original.toJson());
      expect(roundTripped.id, original.id);
      expect(roundTripped.title, original.title);
      expect(roundTripped.text, original.text);
      expect(roundTripped.createdAt.toUtc(), original.createdAt.toUtc());
      expect(roundTripped.senderId, original.senderId);
      expect(roundTripped.senderCid, original.senderCid);
      expect(roundTripped.senderName, original.senderName);
      expect(roundTripped.senderScreenName, original.senderScreenName);
      expect(roundTripped.senderAvatar, original.senderAvatar);
      expect(roundTripped.recipientId, original.recipientId);
      expect(roundTripped.recipientCid, original.recipientCid);
      expect(roundTripped.peerFor('raroun').cid, 112);
      expect(roundTripped.recipientName, original.recipientName);
      expect(roundTripped.recipientScreenName, original.recipientScreenName);
      expect(roundTripped.recipientAvatar, original.recipientAvatar);
      expect(roundTripped.uri, original.uri);
      expect(roundTripped.parentUri, original.parentUri);
      expect(roundTripped.threadUri, original.threadUri);
      expect(roundTripped.seen, isFalse);
    });

    test('parseSingleDirectMessage handles top-level, wrapped, and error payloads', () {
      final direct = FriendicaApiClient.parseSingleDirectMessage({
        'id': 99,
        'title': 'Hi',
        'text': '<p>Antwort</p>',
        'created_at': '2026-12-19T11:00:00Z',
        'sender_id': 1,
        'sender_screen_name': 'raroun',
        'recipient_id': 2,
        'recipient_screen_name': 'vegos_f06',
        'friendica_uri': 'urn:mail:99',
        'friendica_parent_uri': 'urn:mail:1',
        'friendica_seen': true,
      });
      expect(direct, isNotNull);
      expect(direct!.id, 99);
      expect(direct.threadUri, 'urn:mail:1');

      final wrapped = FriendicaApiClient.parseSingleDirectMessage({
        'direct_message': {
          'id': 100,
          'text': 'Ok',
          'sender_screen_name': 'raroun',
          'recipient_screen_name': 'vegos_f06',
        },
      });
      expect(wrapped, isNotNull);
      expect(wrapped!.id, 100);

      expect(FriendicaApiClient.parseSingleDirectMessage({'error': -1}), isNull);
      expect(FriendicaApiClient.parseSingleDirectMessage(null), isNull);
    });
  });

  group('Friendica Event RSVP (detection & friendica_activities parsing)', () {
    test('FriendicaStatus.isEventStatus detects vevent/event-summary HTML without false positives', () {
      final eventStatus = FriendicaStatus.fromJson({
        'id': '9001',
        'created_at': '2026-12-20T10:00:00Z',
        'content': '<div class="vevent"><div class="summary event-summary">Stammtisch</div></div>',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
      });
      final plainStatus = FriendicaStatus.fromJson({
        'id': '9002',
        'created_at': '2026-12-20T10:00:00Z',
        'content': '<p>Normaler Beitrag ohne Termin.</p>',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
      });
      expect(eventStatus.isEventStatus, isTrue);
      expect(plainStatus.isEventStatus, isFalse);
    });

    test('EventAttendance parses attendyes/attendmaybe/attendno and resolves myChoice', () {
      final attendance = EventAttendance.fromTwitterStatusJson({
        'id': 9001,
        'friendica_activities': {
          'attendyes': [
            {'cid': 42, 'name': 'Raroun', 'screen_name': 'raroun', 'profile_image_url_https': 'https://ex/a.png'},
            {'cid': 77, 'name': 'VegOS', 'screen_name': 'vegos_f06'},
          ],
          'attendmaybe': [
            {'cid': 88, 'name': 'Matthias', 'screen_name': 'feb'},
          ],
          'attendno': [],
        },
      });
      expect(attendance.statusId, '9001');
      expect(attendance.yes.length, 2);
      expect(attendance.maybe.length, 1);
      expect(attendance.no, isEmpty);
      expect(attendance.totalResponses, 3);
      expect(
        attendance.myChoice(myAccountId: '42', myUsername: 'raroun'),
        EventRsvpChoice.yes,
      );
      expect(
        attendance.myChoice(myUsername: 'feb'),
        EventRsvpChoice.maybe,
      );
      expect(
        attendance.myChoice(myUsername: 'someone_else'),
        isNull,
      );
    });
  });

  group('NativeVideoPlayerCard (HLS / MP4 detection & deduplication)', () {
    test('isHlsUrl detects .m3u8 playlists, query strings and HLS hints', () {
      expect(
        NativeVideoPlayerCard.isHlsUrl('https://peertube.example/static/streaming-playlists/hls/abc/master.m3u8'),
        isTrue,
      );
      expect(
        NativeVideoPlayerCard.isHlsUrl('https://cdn.example/live/index.m3u8?token=xyz123'),
        isTrue,
      );
      expect(
        NativeVideoPlayerCard.isHlsUrl('https://video.example/stream?id=7&format=hls'),
        isTrue,
      );
      expect(
        NativeVideoPlayerCard.isHlsUrl('https://cdn.example/clip.mp4'),
        isFalse,
      );
      expect(
        NativeVideoPlayerCard.isHlsUrl('https://cdn.example/photo.jpg'),
        isFalse,
      );
      expect(NativeVideoPlayerCard.isHlsUrl(''), isFalse);
    });

    test('pickBestVideoSource prefers HLS, falls back to MP4, ignores invalid URLs', () {
      expect(
        NativeVideoPlayerCard.pickBestVideoSource([
          (src: '/relative/video.mp4', type: 'video/mp4'),
          (src: 'https://video.example/720p.mp4', type: 'video/mp4'),
          (src: 'https://video.example/master.m3u8', type: 'application/vnd.apple.mpegurl'),
        ]),
        'https://video.example/master.m3u8',
      );
      expect(
        NativeVideoPlayerCard.pickBestVideoSource([
          (src: 'https://video.example/clip.webm', type: 'video/webm'),
          (src: 'https://video.example/clip.mp4', type: 'video/mp4'),
        ]),
        'https://video.example/clip.mp4',
      );
      expect(
        NativeVideoPlayerCard.pickBestVideoSource([
          (src: 'javascript:alert(1)', type: 'video/mp4'),
        ]),
        isNull,
      );
    });

    test('StatusCard.filterNonInlineAttachments deduplicates inline HTML <video> sources', () {
      final status = FriendicaStatus.fromJson({
        'id': '9901',
        'created_at': '2026-12-21T18:00:00.000Z',
        'content': '<p>Schau mal</p>',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
        'friendica': {
          'content': '<p>Schau mal</p>'
              '<video poster="https://video.example/thumb.jpg">'
              '<source src="https://video.example/hls/master.m3u8" type="application/vnd.apple.mpegurl" />'
              '</video>',
        },
        'media_attachments': [
          {
            'id': 'v1',
            'type': 'video',
            'url': 'https://video.example/hls/master.m3u8',
            'preview_url': 'https://video.example/thumb.jpg',
          },
          {
            'id': 'v2',
            'type': 'video',
            'url': 'https://video.example/other/clip.mp4',
          },
        ],
      });

      final remaining = StatusCard.filterNonInlineAttachments(status);
      expect(remaining, hasLength(1));
      expect(remaining.first.id, 'v2');
    });
  });

  group('ProfileView.filterProfileStatuses (shared posts & replies)', () {
    test('keeps own posts and reshares while hiding standalone replies when includeReplies is false', () {
      final ownPost = FriendicaStatus.fromJson({
        'id': '101',
        'created_at': '2026-12-21T18:00:00.000Z',
        'content': '<p>Eigener Beitrag</p>',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
      });
      final reshare = FriendicaStatus.fromJson({
        'id': '102',
        'created_at': '2026-12-21T18:05:00.000Z',
        'content': '',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
        'reblog': {
          'id': '555',
          'created_at': '2026-12-21T17:00:00.000Z',
          'content': '<p>Geteilter fremder Beitrag</p>',
          'in_reply_to_id': '400',
          'account': {'id': '9', 'username': 'alice', 'acct': 'alice@example.org'},
        },
      });
      final reply = FriendicaStatus.fromJson({
        'id': '103',
        'created_at': '2026-12-21T18:10:00.000Z',
        'content': '<p>Mein Kommentar</p>',
        'in_reply_to_id': '999',
        'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
      });

      final all = [ownPost, reshare, reply];
      final postsAndShares = ProfileView.filterProfileStatuses(all, includeReplies: false);
      expect(postsAndShares.map((s) => s.id).toList(), ['101', '102']);

      final withReplies = ProfileView.filterProfileStatuses(all, includeReplies: true);
      expect(withReplies.map((s) => s.id).toList(), ['101', '102', '103']);
    });

    test('FriendicaStatus.isAuthoredBy matches own posts/comments and rejects remote/reblogs', () {
      final ownComment = FriendicaStatus.fromJson({
        'id': '201',
        'created_at': '2026-12-21T19:00:00.000Z',
        'content': '<p>Antwort</p>',
        'in_reply_to_id': '100',
        'account': {'id': '42', 'username': 'raroun', 'acct': 'raroun'},
      });
      final remoteSameUsername = FriendicaStatus.fromJson({
        'id': '202',
        'created_at': '2026-12-21T19:00:00.000Z',
        'content': '<p>Fremder</p>',
        'account': {'id': '999', 'username': 'raroun', 'acct': 'raroun@other.example'},
      });
      final reshare = FriendicaStatus.fromJson({
        'id': '203',
        'created_at': '2026-12-21T19:05:00.000Z',
        'content': '',
        'account': {'id': '42', 'username': 'raroun', 'acct': 'raroun'},
        'reblog': {
          'id': '300',
          'created_at': '2026-12-21T18:00:00.000Z',
          'content': '<p>Fremd</p>',
          'account': {'id': '500', 'username': 'dieter', 'acct': 'dieter@example.org'},
        },
      });

      expect(ownComment.isAuthoredBy(accountId: '42', acct: 'raroun@friendica.opensocial.space'), isTrue);
      expect(ownComment.isAuthoredBy(accountId: '', acct: 'raroun@friendica.opensocial.space'), isTrue);
      expect(remoteSameUsername.isAuthoredBy(accountId: '42', acct: 'raroun@friendica.opensocial.space'), isFalse);
      expect(reshare.isAuthoredBy(accountId: '42', acct: 'raroun@friendica.opensocial.space'), isFalse);
    });
  });

  group('RarounicSpellCheck (BBCode, URL, mention & hashtag masking)', () {
    test('maskIgnoredTokens preserves exact UTF-16 length and keeps prose offsets intact', () {
      const input =
          'Hallo [b]Weelt[/b]!\n'
          '[code]const foo = barz;[/code]\n'
          'Siehe https://rarounic.app/test bei @raroun@friendica.opensocial.space '
          'und !friendica #Fediverse.';
      final res = RarounicSpellCheck.maskIgnoredTokens(input);

      expect(res.masked.length, input.length);
      expect(res.masked.substring(0, 5), 'Hallo');
      final typoStart = input.indexOf('Weelt');
      expect(res.masked.substring(typoStart, typoStart + 5), 'Weelt');
      expect(res.masked.contains('[b]'), isFalse);
      expect(res.masked.contains('barz'), isFalse);
      expect(res.masked.contains('https://'), isFalse);
      expect(res.masked.contains('@raroun'), isFalse);
      expect(res.masked.contains('!friendica'), isFalse);
      expect(res.masked.contains('#Fediverse'), isFalse);
      expect(res.masked.split('\n').length, input.split('\n').length);
    });
  });

  group('LinuxRendererPref (Nouveau/X11 software-GL guard & preference)', () {
    test('parseMode and serializeMode round-trip cleanly with safe auto fallback', () {
      expect(LinuxRendererPref.parseMode('software\n'), LinuxRendererMode.software);
      expect(LinuxRendererPref.parseMode('GPU'), LinuxRendererMode.gpu);
      expect(LinuxRendererPref.parseMode('auto'), LinuxRendererMode.auto);
      expect(LinuxRendererPref.parseMode(''), LinuxRendererMode.auto);
      expect(LinuxRendererPref.parseMode(null), LinuxRendererMode.auto);
      expect(LinuxRendererPref.parseMode('unknown'), LinuxRendererMode.auto);

      for (final mode in LinuxRendererMode.values) {
        expect(LinuxRendererPref.parseMode(LinuxRendererPref.serializeMode(mode)), mode);
      }
    });
  });

  group('Full thread resolution & notification jump-to-comment', () {
    FriendicaStatus mkStatus(
      String id, {
      String? inReplyToId,
      String body = '',
      int minuteOffset = 0,
    }) {
      final ts = DateTime.utc(2026, 12, 22, 9, 0).add(Duration(minutes: minuteOffset));
      return FriendicaStatus.fromJson({
        'id': id,
        'in_reply_to_id': inReplyToId,
        'created_at': ts.toIso8601String(),
        'content': '<p>${body.isEmpty ? 'Beitrag $id' : body}</p>',
        'replies_count': 0,
        'account': {
          'id': 'u_$id',
          'username': 'user$id',
          'acct': 'user$id',
          'display_name': 'User $id',
        },
      });
    }

    test('getFullThread climbs from a leaf notification comment to root and loads all siblings', () async {
      final root = mkStatus('1', body: 'Ursprünglicher Beitrag', minuteOffset: 0);
      final c1 = mkStatus('2', inReplyToId: '1', body: 'Erster Kommentar', minuteOffset: 1);
      final c2 = mkStatus('3', inReplyToId: '2', body: 'Antwort auf ersten Kommentar', minuteOffset: 2);
      final c3 = mkStatus('4', inReplyToId: '1', body: 'Benachrichtigungs-Kommentar', minuteOffset: 3);
      final c4 = mkStatus('5', inReplyToId: '1', body: 'Späterer Kommentar', minuteOffset: 4);

      final client = _FakeThreadApiClient(
        statuses: {'1': root, '2': c1, '3': c2, '4': c3, '5': c4},
        contexts: {
          // Simulates real Friendica/Mastodon API: context of leaf comment `4`
          // only returns `[root]` as ancestor and `[]` as descendants!
          '4': [
            ThreadContext(ancestors: [root], descendants: const []),
          ],
          // Context of root `1` returns the full conversation across 2 pages!
          '1': [
            ThreadContext(ancestors: const [], descendants: [c1, c2], nextCursor: 'page2'),
            ThreadContext(ancestors: const [], descendants: [c3, c4]),
          ],
        },
      );

      final resolved = await client.getFullThread(c3);

      expect(resolved.root.id, '1');
      expect(resolved.target.id, '4');
      expect(resolved.hasDistinctTarget, isTrue);
      expect(resolved.context.ancestors, isEmpty);
      expect(
        resolved.context.descendants.map((s) => s.id).toList(),
        ['2', '3', '4', '5'],
      );
      expect(resolved.context.ancestorChainIds('3', rootStatusId: '1'), {'2'});
    });

    test('getFullThread walks past truncated ancestors and preserves target even if omitted from root context', () async {
      final root = mkStatus('10', body: 'Root', minuteOffset: 0);
      final mid = mkStatus('11', inReplyToId: '10', body: 'Mid', minuteOffset: 1);
      final sibling = mkStatus('12', inReplyToId: '10', body: 'Sibling', minuteOffset: 2);
      final deep = mkStatus('13', inReplyToId: '11', body: 'Deep reply', minuteOffset: 3);

      final client = _FakeThreadApiClient(
        statuses: {'10': root, '11': mid, '12': sibling, '13': deep},
        contexts: {
          // Only returns `mid` (whose inReplyToId still points to `10`).
          '13': [
            ThreadContext(ancestors: [mid], descendants: const []),
          ],
          // Climbing from `mid` finds `root`.
          '11': [
            ThreadContext(ancestors: [root], descendants: [deep]),
          ],
          // Suppose root's context omitted `deep` (e.g. muted/filtered); merge must retain it!
          '10': [
            ThreadContext(ancestors: const [], descendants: [mid, sibling]),
          ],
        },
      );

      final resolved = await client.getFullThread(deep);

      expect(resolved.root.id, '10');
      expect(resolved.target.id, '13');
      expect(
        resolved.context.descendants.map((s) => s.id).toList(),
        ['11', '12', '13'],
      );
    });

    testWidgets('ThreadView loads full thread for notification comment and scrolls to it', (tester) async {
      final root = mkStatus('100', body: 'Root Post Content', minuteOffset: 0);
      final comments = <FriendicaStatus>[
        for (var i = 1; i <= 20; i++)
          mkStatus(
            '${100 + i}',
            inReplyToId: '100',
            body: 'Kommentar Nummer $i mit etwas längerem Text für die Scrollhöhe',
            minuteOffset: i,
          ),
      ];
      final targetComment = comments[17]; // Kommentar Nummer 18 (id: 118)

      final fakeClient = _FakeThreadApiClient(
        statuses: {
          root.id: root,
          for (final c in comments) c.id: c,
        },
        contexts: {
          // Leaf notification comment context only returns root + no descendants.
          targetComment.id: [
            ThreadContext(ancestors: [root], descendants: const []),
          ],
          // Root context returns all 20 comments.
          root.id: [
            ThreadContext(ancestors: const [], descendants: comments),
          ],
        },
      );

      tester.view.physicalSize = const Size(900, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(fakeClient),
            accountsProvider.overrideWith(_StaticAccountsNotifier.new),
            conversationDraftsProvider.overrideWith(_StaticDraftsNotifier.new),
            spellCheckEnabledProvider.overrideWith(_StaticSpellCheckNotifier.new),
            followedTagsProvider.overrideWith((ref) async => const <String>[]),
            mentionContactsProvider.overrideWith((ref) async => const <FriendicaAccount>[]),
          ],
          child: MaterialApp(
            locale: const Locale('de'),
            supportedLocales: AppL10n.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Scaffold(
              body: ThreadView(rootStatus: targetComment),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Header reflects all 20 comments of the full thread, not 0.
      expect(find.text('Thread (20 Kommentare)'), findsOneWidget);
      // Both sibling comments AND the triggering comment are present (rendered in HtmlWidget RichText).
      expect(find.textContaining('Kommentar Nummer 1 ', findRichText: true), findsOneWidget);
      expect(find.textContaining('Kommentar Nummer 18 ', findRichText: true), findsOneWidget);
      expect(find.textContaining('Kommentar Nummer 20 ', findRichText: true), findsOneWidget);
      // Highlight badge and jump button are displayed for the linked comment.
      expect(find.text('Verlinkter Kommentar'), findsOneWidget);
      expect(find.byIcon(Icons.my_location_rounded), findsOneWidget);

      // The scroll view actually scrolled down to reveal comment #18 inside the viewport!
      final scrollView = tester.widget<SingleChildScrollView>(find.byType(SingleChildScrollView));
      expect(scrollView.controller, isNotNull);
      expect(scrollView.controller!.offset, greaterThan(0));
      final badgeTopLeft = tester.getTopLeft(find.text('Verlinkter Kommentar'));
      expect(badgeTopLeft.dy, greaterThanOrEqualTo(0));
      expect(badgeTopLeft.dy, lessThan(600));
    });

    test('ThreadIndentMetrics caps indentation cleanly on narrow phones and desktop', () {
      // Portrait phone (390 px): 10 px per level, capped at 3 levels (30 px max).
      expect(ThreadIndentMetrics.compute(390, 0).leftIndent, 0);
      expect(ThreadIndentMetrics.compute(390, 1).leftIndent, 10);
      expect(ThreadIndentMetrics.compute(390, 2).leftIndent, 20);
      final phoneDepth3 = ThreadIndentMetrics.compute(390, 3);
      expect(phoneDepth3.leftIndent, 30);
      expect(phoneDepth3.isDepthCapped, isTrue);
      expect(ThreadIndentMetrics.compute(390, 8).leftIndent, 30);

      // Desktop (900 px): 16 px per level, capped at 5 levels (80 px max).
      expect(ThreadIndentMetrics.compute(900, 1).leftIndent, 16);
      expect(ThreadIndentMetrics.compute(900, 5).leftIndent, 80);
      expect(ThreadIndentMetrics.compute(900, 9).leftIndent, 80);
    });

    testWidgets('ThreadView keeps deep mobile portrait threads wide with parent link & smart collapse', (tester) async {
      final root = mkStatus('200', body: 'Root Mobile Thread', minuteOffset: 0);
      // 7-level deep chain: 200 -> 201 -> 202 -> 203 -> 204 -> 205 -> 206 -> 207
      final chain = <FriendicaStatus>[
        for (var i = 1; i <= 7; i++)
          mkStatus(
            '${200 + i}',
            inReplyToId: '${200 + i - 1}',
            body: 'Tiefe Antwort Ebene $i im mobilen Thread',
            minuteOffset: i,
          ),
      ];

      final fakeClient = _FakeThreadApiClient(
        statuses: {
          root.id: root,
          for (final c in chain) c.id: c,
        },
        contexts: {
          root.id: [ThreadContext(ancestors: const [], descendants: chain)],
        },
      );

      tester.view.physicalSize = const Size(360, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(fakeClient),
            accountsProvider.overrideWith(_StaticAccountsNotifier.new),
            conversationDraftsProvider.overrideWith(_StaticDraftsNotifier.new),
            spellCheckEnabledProvider.overrideWith(_StaticSpellCheckNotifier.new),
            followedTagsProvider.overrideWith((ref) async => const <String>[]),
            mentionContactsProvider.overrideWith((ref) async => const <FriendicaAccount>[]),
          ],
          child: MaterialApp(
            locale: const Locale('de'),
            supportedLocales: AppL10n.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: Scaffold(
              body: ThreadView(rootStatus: root),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      // Deepest comment (depth 6) keeps >= 300 px card width on a 360 px screen (max 30 px indent)!
      final deepestCard = find.ancestor(
        of: find.textContaining('Tiefe Antwort Ebene 7', findRichText: true),
        matching: find.byType(StatusCard),
      );
      expect(deepestCard, findsOneWidget);
      expect(tester.getSize(deepestCard).width, greaterThanOrEqualTo(300));

      // Deep comments at/above the visual cap show tappable parent reference.
      expect(find.text('Antwort an User 206'), findsOneWidget);

      // Single-child parent (206 -> 207) does NOT show cluttering collapse row,
      // while branch root 201 (6 descendants) shows total subtree count and collapses cleanly.
      expect(find.text('1 Antworten einklappen'), findsNothing);
      final collapseBtn = find.text('6 Antworten einklappen');
      expect(collapseBtn, findsOneWidget);

      await tester.ensureVisible(collapseBtn);
      await tester.tap(collapseBtn);
      await tester.pumpAndSettle();

      expect(find.text('6 Antworten anzeigen'), findsOneWidget);
      expect(find.textContaining('Tiefe Antwort Ebene 7', findRichText: true), findsNothing);

      // Expanding restores the deep branch.
      await tester.tap(find.text('6 Antworten anzeigen'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Tiefe Antwort Ebene 7', findRichText: true), findsOneWidget);
    });
  });

  group('AccountProfileView Direct Message button', () {
    const contact = FriendicaAccount(
      id: '777',
      username: 'heluecht',
      acct: 'heluecht@pirati.ca',
      displayName: 'Michael',
    );
    const groupAcc = FriendicaAccount(
      id: '778',
      username: 'friendica',
      acct: 'friendica@forum.example',
      displayName: 'Friendica Forum',
      group: true,
    );

    test('canSendDirectMessage enforces Friendica contact, group, block, self, and server rules', () {
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: contact,
          relationship: const {'following': true},
          ownAccountId: '42',
          ownAcct: 'raroun@example.org',
        ),
        isTrue,
      );
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: contact,
          relationship: const {'followed_by': true},
          ownAccountId: '42',
        ),
        isTrue,
      );
      // Stranger (no follow/follower relationship)
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: contact,
          relationship: const {'following': false, 'followed_by': false},
          ownAccountId: '42',
        ),
        isFalse,
      );
      // Blocked contact
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: contact,
          relationship: const {'following': true, 'blocking': true},
          ownAccountId: '42',
        ),
        isFalse,
      );
      // Forum / Group
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: groupAcc,
          relationship: const {'following': true},
          ownAccountId: '42',
        ),
        isFalse,
      );
      // Own profile
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.friendica,
          account: contact,
          relationship: const {'following': true},
          ownAccountId: '777',
        ),
        isFalse,
      );
      // Mastodon account does not support Friendica DMs
      expect(
        AccountProfileView.canSendDirectMessage(
          capabilities: ServerCapabilities.mastodon,
          account: contact,
          relationship: const {'following': true},
          ownAccountId: '42',
        ),
        isFalse,
      );
    });

    testWidgets('shows DM button for Friendica contact and sends DM via compose dialog', (tester) async {
      final fakeClient = _FakeProfileDmApiClient(
        account: contact,
        relationship: const {'following': true, 'followed_by': true},
      );

      tester.view.physicalSize = const Size(900, 780);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(fakeClient),
            accountsProvider.overrideWith(_StaticAccountsNotifier.new),
            spellCheckEnabledProvider.overrideWith(_StaticSpellCheckNotifier.new),
            listsProvider.overrideWith((ref) async => const <FriendicaList>[]),
            cachedDirectMessagesProvider.overrideWith(_StaticCachedDmNotifier.new),
          ],
          child: MaterialApp(
            locale: const Locale('de'),
            supportedLocales: AppL10n.supportedLocales,
            localizationsDelegates: GlobalMaterialLocalizations.delegates,
            home: const Scaffold(
              body: AccountProfileView(initialAccount: contact),
            ),
          ),
        ),
      );

      await tester.pumpAndSettle();

      final dmButton = find.byIcon(Icons.mail_outline_rounded);
      expect(dmButton, findsOneWidget);

      await tester.tap(dmButton);
      await tester.pumpAndSettle();

      expect(find.text('Private Nachricht an Michael'), findsOneWidget);

      // Fill Subject and Message fields inside the AlertDialog.
      final textFields = find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(textFields.at(0), 'Hallo Michael');
      await tester.enterText(textFields.at(1), 'Viele Grüße aus Rarounic!');
      await tester.pump();

      await tester.tap(find.text('Senden'));
      await tester.pumpAndSettle();

      expect(fakeClient.sentRecipientId, 777);
      expect(fakeClient.sentTitle, 'Hallo Michael');
      expect(fakeClient.sentText, 'Viele Grüße aus Rarounic!');
      expect(find.byType(AlertDialog), findsNothing);
    });
  });

  group('FriendicaApiClient stale HTTP keep-alive retry', () {
    test('retries safe GET once on closed keep-alive socket and never retries POST', () async {
      final getErr = DioException(
        requestOptions: RequestOptions(path: '/api/friendica/events', method: 'GET'),
        type: DioExceptionType.connectionError,
        error: const HttpException('Connection closed before full header was received'),
        message: 'The connection errored: Connection closed before full header was received',
      );
      expect(FriendicaApiClient.isRetryableStaleConnectionError(getErr), isTrue);

      final postErr = DioException(
        requestOptions: RequestOptions(path: '/api/v1/statuses', method: 'POST'),
        type: DioExceptionType.connectionError,
        error: const HttpException('Connection closed before full header was received'),
      );
      expect(FriendicaApiClient.isRetryableStaleConnectionError(postErr), isFalse);

      var attempts = 0;
      final dio = Dio(BaseOptions(baseUrl: 'https://example.org'));
      dio.httpClientAdapter = _FlakyKeepAliveAdapter(
        onFetch: (opts) {
          attempts++;
          if (attempts == 1) {
            throw const HttpException('Connection closed before full header was received');
          }
          return ResponseBody.fromString(
            '{"ok":true}',
            200,
            headers: {
              Headers.contentTypeHeader: [Headers.jsonContentType],
            },
          );
        },
      );
      FriendicaApiClient.installStaleConnectionRetry(dio);

      final resp = await dio.get<Map<String, dynamic>>('/api/friendica/events');
      expect(attempts, 2);
      expect(resp.data?['ok'], isTrue);
    });
  });

  group('FriendicaStatus.plainText & previewPlainText HTML line breaks', () {
    test('preserves <br> and </p><p> line breaks instead of gluing adjacent words', () {
      final mentionReply = FriendicaStatus(
        id: '1',
        uri: 'https://example.org/p/1',
        createdAt: DateTime.utc(2026, 12, 23, 7, 19),
        content: '<p><a href="https://ex/@weserfeuer">@weserfeuer</a> '
            '<a href="https://ex/@raroun">@Raroun</a><br />Supi 👍</p>',
        account: const FriendicaAccount(
          id: '2',
          username: 'marcus',
          acct: 'marcus@friendica.de',
          displayName: 'Marcus',
        ),
      );
      expect(mentionReply.plainText, '@weserfeuer @Raroun\nSupi 👍');
      expect(mentionReply.previewPlainText, '@weserfeuer @Raroun\nSupi 👍');

      final multiParagraph = FriendicaStatus(
        id: '2',
        uri: 'https://example.org/p/2',
        createdAt: DateTime.utc(2026, 12, 23, 5, 28),
        content: '<p><a href="https://ex/@dieter">@Dieter Fröhling</a><br>'
            'Im Playstore noch nicht verfügbar.</p>'
            '<p>F-Droid verlangt 6 Monate.</p>',
        account: const FriendicaAccount(
          id: '3',
          username: 'raroun',
          acct: 'raroun@example.org',
          displayName: 'Raroun',
        ),
      );
      expect(
        multiParagraph.plainText,
        '@Dieter Fröhling\nIm Playstore noch nicht verfügbar.\n\nF-Droid verlangt 6 Monate.',
      );
      expect(
        multiParagraph.previewPlainText,
        '@Dieter Fröhling\nIm Playstore noch nicht verfügbar.\nF-Droid verlangt 6 Monate.',
      );
    });
  });

  group('StreamSubBarConfig (visibility, order & customization)', () {
    test('defaults, copyWith, reorderItem, hasAnyItems, and JSON round-trip work cleanly', () {
      const defaults = StreamSubBarConfig();
      expect(defaults.visible, isTrue);
      expect(defaults.hasAnyItems, isTrue);
      expect(defaults.isDefaultOrder, isTrue);
      expect(defaults.itemOrder, StreamSubBarConfig.defaultOrder);

      final reordered = defaults.reorderItem(4, 0); // move `threads` to front
      expect(reordered.isDefaultOrder, isFalse);
      expect(reordered.itemOrder, const [
        StreamSubBarItem.threads,
        StreamSubBarItem.sort,
        StreamSubBarItem.personal,
        StreamSubBarItem.bookmarks,
        StreamSubBarItem.media,
      ]);

      final custom = reordered
          .copyWith(visible: false)
          .withItemVisible(StreamSubBarItem.personal, false)
          .withItemVisible(StreamSubBarItem.threads, false);
      final restored = StreamSubBarConfig.fromJson(custom.toJson());
      expect(restored.visible, isFalse);
      expect(restored.showSortTabs, isTrue);
      expect(restored.showPersonalTab, isFalse);
      expect(restored.showBookmarksTab, isTrue);
      expect(restored.showMediaFilter, isTrue);
      expect(restored.showThreadsFilter, isFalse);
      expect(restored.itemOrder, reordered.itemOrder);
      expect(restored.hasAnyItems, isTrue);

      // Legacy JSON without `itemOrder` or with partial/unknown entries merges missing defaults
      final partial = StreamSubBarConfig.fromJson({
        'visible': true,
        'itemOrder': ['media', 'unknown_key', 'media'],
      });
      expect(partial.itemOrder, const [
        StreamSubBarItem.media,
        StreamSubBarItem.sort,
        StreamSubBarItem.personal,
        StreamSubBarItem.bookmarks,
        StreamSubBarItem.threads,
      ]);

      final empty = const StreamSubBarConfig(
        showSortTabs: false,
        showPersonalTab: false,
        showBookmarksTab: false,
        showMediaFilter: false,
        showThreadsFilter: false,
      );
      expect(empty.hasAnyItems, isFalse);
    });
  });

  group('ThreadContext.deduplicateDescendants (Issue #4 duplicate forum boosts)', () {
    FriendicaAccount acc(String id, String name) => FriendicaAccount(
          id: id,
          username: name.toLowerCase().replaceAll(' ', ''),
          acct: '${name.toLowerCase().replaceAll(' ', '')}@example.org',
          displayName: name,
        );

    test('drops reblog wrapper of an existing comment and reparents child replies cleanly', () {
      final root = FriendicaStatus(
        id: '100',
        uri: 'https://example.org/p/100',
        createdAt: DateTime.utc(2026, 12, 23, 10, 0),
        content: 'Root post',
        account: acc('1', 'Raroun'),
      );
      final originalComment = FriendicaStatus(
        id: '200',
        uri: 'https://example.org/p/200',
        inReplyToId: '100',
        createdAt: DateTime.utc(2026, 12, 23, 11, 0),
        content: 'Wie halte ich die aktuell?',
        account: acc('2', 'Lasse Gismo'),
      );
      final forumBoostOfComment = FriendicaStatus(
        id: '201',
        uri: 'https://example.org/p/201',
        inReplyToId: '200',
        createdAt: DateTime.utc(2026, 12, 23, 11, 1),
        content: '',
        account: acc('9', 'Friendica Admins'),
        reblog: originalComment,
      );
      final boostOfRoot = FriendicaStatus(
        id: '101',
        uri: 'https://example.org/p/101',
        inReplyToId: '100',
        createdAt: DateTime.utc(2026, 12, 23, 10, 5),
        content: '',
        account: acc('9', 'Friendica Admins'),
        reblog: root,
      );
      final replyToBoost = FriendicaStatus(
        id: '300',
        uri: 'https://example.org/p/300',
        inReplyToId: '201',
        createdAt: DateTime.utc(2026, 12, 23, 12, 0),
        content: 'Antwort von Tealk',
        account: acc('3', 'Tealk'),
      );

      final ctx = ThreadContext(
        ancestors: const [],
        descendants: [forumBoostOfComment, boostOfRoot, originalComment, replyToBoost],
      );
      final tree = ctx.buildDescendantTree('100');

      expect(tree.length, 1);
      expect(tree.first.status.id, '200');
      expect(tree.first.status.reblog, isNull);
      expect(tree.first.children.length, 1);
      expect(tree.first.children.first.status.id, '300');
      expect(tree.first.children.first.status.inReplyToId, '200');
      expect(ctx.ancestorChainIds('300', rootStatusId: '100'), {'200'});
    });

    test('collapses multiple boosts without original and attaches replies referencing content ID', () {
      final missingOriginal = FriendicaStatus(
        id: '500',
        uri: 'https://example.org/p/500',
        inReplyToId: '100',
        createdAt: DateTime.utc(2026, 12, 23, 11, 0),
        content: 'Original comment',
        account: acc('2', 'Lasse'),
      );
      final boost1 = FriendicaStatus(
        id: '501',
        uri: 'https://example.org/p/501',
        inReplyToId: '100',
        createdAt: DateTime.utc(2026, 12, 23, 11, 1),
        content: '',
        account: acc('9', 'Forum A'),
        reblog: missingOriginal,
      );
      final boost2 = FriendicaStatus(
        id: '502',
        uri: 'https://example.org/p/502',
        inReplyToId: '100',
        createdAt: DateTime.utc(2026, 12, 23, 11, 2),
        content: '',
        account: acc('10', 'Forum B'),
        reblog: missingOriginal,
      );
      final replyToSecondBoost = FriendicaStatus(
        id: '600',
        uri: 'https://example.org/p/600',
        inReplyToId: '502',
        createdAt: DateTime.utc(2026, 12, 23, 12, 0),
        content: 'Reply to boost 2',
        account: acc('3', 'Tealk'),
      );
      final replyToContentId = FriendicaStatus(
        id: '601',
        uri: 'https://example.org/p/601',
        inReplyToId: '500',
        createdAt: DateTime.utc(2026, 12, 23, 12, 5),
        content: 'Reply to original id',
        account: acc('4', 'Alice'),
      );

      final tree = ThreadContext(
        ancestors: const [],
        descendants: [boost1, boost2, replyToSecondBoost, replyToContentId],
      ).buildDescendantTree('100');

      expect(tree.length, 1);
      expect(tree.first.status.id, '501');
      expect(tree.first.children.map((c) => c.status.id).toSet(), {'600', '601'});
    });
  });

  group('Polls (Friendica develop / Mastodon API & capability detection)', () {
    test('PollServerConfig detects 2026.08-rc zeros as unsupported and develop/Mastodon as supported', () {
      final rc = FriendicaInstance.fromJson({
        'domain': 'friendica.opensocial.space',
        'version': '2.8.0 (compatible; Friendica 2026.08-rc)',
        'configuration': {
          'polls': {
            'max_options': 0,
            'max_characters_per_option': 0,
            'min_expiration': 0,
            'max_expiration': 0,
          },
        },
      });
      expect(rc.pollConfig.isSupported, isFalse);

      final dev = FriendicaInstance.fromJson({
        'domain': 'dev.friendica.example',
        'version': '2.8.0 (compatible; Friendica 2026.12-dev)',
        'configuration': {
          'polls': {
            'max_options': 4,
            'max_characters_per_option': 50,
            'min_expiration': 300,
            'max_expiration': 2629746,
          },
        },
      });
      expect(dev.pollConfig.isSupported, isTrue);
      expect(dev.pollConfig.effectiveMaxOptions, 4);
      expect(dev.pollConfig.effectiveMaxChars, 50);
    });

    test('PollData handles hide_totals nulls, own_votes, voters_count, and sparse option maps', () {
      final hiddenPoll = PollData.fromJson({
        'id': '42',
        'expires_at': DateTime.now().toUtc().add(const Duration(hours: 2)).toIso8601String(),
        'expired': false,
        'multiple': true,
        'votes_count': 5,
        'voters_count': 3,
        'voted': true,
        'own_votes': [0, 2],
        'options': {
          '0': {'title': '82', 'votes_count': null},
          '2': {'title': 'Ufff!', 'votes_count': null},
        },
      });
      expect(hiddenPoll.isTotalsHidden, isTrue);
      expect(hiddenPoll.isEffectivelyExpired(), isFalse);
      expect(hiddenPoll.voted, isTrue);
      expect(hiddenPoll.ownVotes, [0, 2]);
      expect(hiddenPoll.votersCount, 3);
      expect(hiddenPoll.percentageBase, 3);
      expect(hiddenPoll.options.map((o) => o.title).toList(), ['82', 'Ufff!']);

      final draft = PollDraft.fromPollData(
        hiddenPoll,
        const PollServerConfig(
          maxOptions: 4,
          maxCharactersPerOption: 50,
          minExpiration: 300,
          maxExpiration: 2629746,
        ),
      );
      final apiJson = draft.toApiJson();
      expect(apiJson['options'], ['82', 'Ufff!']);
      expect(apiJson['multiple'], isTrue);
      expect(apiJson['hide_totals'], isTrue);
      expect((apiJson['expires_in'] as int) >= 300, isTrue);
    });
  });

  group('Timeline sparse-page backfill & non-List response hardening', () {
    Map<String, dynamic> statusJson(
      String id, {
      required String createdAt,
      String? commentedAt,
      String? receivedAt,
    }) =>
        {
          'id': id,
          'uri': 'https://example.org/p/$id',
          'created_at': createdAt,
          'content': '<p>Post $id</p>',
          'account': {'id': '1', 'username': 'raroun', 'acct': 'raroun'},
          'friendica': {
            'commented_at': ?commentedAt,
            'received_at': ?receivedAt,
          },
        };

    FriendicaApiClient makeClient(
      ResponseBody Function(RequestOptions options) onFetch,
    ) {
      final dio = Dio(BaseOptions(baseUrl: 'https://example.org'));
      dio.httpClientAdapter = _FlakyKeepAliveAdapter(onFetch: onFetch);
      return FriendicaApiClient(
        instanceUrl: 'https://example.org',
        authorizationHeader: 'Bearer test',
        dio: dio,
      );
    }

    ResponseBody jsonResp(
      Object body, {
      String contentType = Headers.jsonContentType,
      String? linkHeader,
    }) {
      return ResponseBody.fromString(
        body is String ? body : jsonEncode(body),
        200,
        headers: {
          Headers.contentTypeHeader: [contentType],
          if (linkHeader != null) 'link': [linkHeader],
        },
      );
    }

    test('healthy page (>= 5 items) performs exactly 1 request with zero overhead', () async {
      final calls = <Map<String, dynamic>>[];
      final client = makeClient((opts) {
        calls.add(Map<String, dynamic>.from(opts.queryParameters));
        return jsonResp([
          for (var i = 1; i <= 6; i++)
            statusJson('$i', createdAt: '2026-12-23T15:0$i:00.000Z'),
        ]);
      });

      final page = await client.getHomeTimeline(order: TimelineOrder.commented);
      expect(page.items.length, 6);
      expect(calls.length, 1);
      expect(calls.first['limit'], 20);
    });

    test('sparse Friendica commented page widens to limit=60 and skips unfetchable gap', () async {
      final calls = <Map<String, dynamic>>[];
      final client = makeClient((opts) {
        calls.add(Map<String, dynamic>.from(opts.queryParameters));
        final lim = opts.queryParameters['limit'] as int;
        if (lim <= 20) {
          return jsonResp([
            statusJson('101', createdAt: '2026-12-23T10:00:00.000Z', commentedAt: '2026-12-23T15:40:00.000Z'),
            statusJson('102', createdAt: '2026-12-23T14:00:00.000Z', commentedAt: '2026-12-23T15:39:00.000Z'),
          ]);
        }
        return jsonResp(
          [
            for (var i = 101; i <= 112; i++)
              statusJson('$i', createdAt: '2026-12-23T10:00:00.000Z', commentedAt: '2026-12-23T15:${50 - (i - 101)}:00.000Z'),
          ],
          linkHeader:
              '<https://example.org/api/v1/timelines/home?friendica_order=commented&max_id=2026-12-23T15%3A39%3A00.000Z>; rel="next"',
        );
      });

      final page = await client.getHomeTimeline(order: TimelineOrder.commented);
      expect(calls.map((c) => c['limit']).toList(), [20, 60]);
      expect(page.items.length, 12);
      expect(page.nextCursor, '2026-12-23T15:39:00.000Z');
    });

    test('empty limit=20 and limit=60 commented pages widen to limit=120 to recover stream', () async {
      final calls = <Map<String, dynamic>>[];
      final client = makeClient((opts) {
        calls.add(Map<String, dynamic>.from(opts.queryParameters));
        final lim = opts.queryParameters['limit'] as int;
        if (lim < 120) return jsonResp(const []);
        return jsonResp([
          for (var i = 1; i <= 8; i++)
            statusJson('$i', createdAt: '2026-12-23T12:0$i:00.000Z', commentedAt: '2026-12-23T14:0$i:00.000Z'),
        ]);
      });

      final page = await client.getHomeTimeline(order: TimelineOrder.commented);
      expect(calls.map((c) => c['limit']).toList(), [20, 60, 120]);
      expect(page.items.length, 8);
    });

    test('when even limit=120 commented is blocked, falls back to received sorted by latest activity', () async {
      final calls = <Map<String, dynamic>>[];
      final client = makeClient((opts) {
        calls.add(Map<String, dynamic>.from(opts.queryParameters));
        final order = opts.queryParameters['friendica_order'];
        if (order == 'commented') {
          return jsonResp([
            statusJson('201', createdAt: '2026-12-23T08:00:00.000Z', commentedAt: '2026-12-23T15:40:00.000Z'),
          ]);
        }
        // `received` returns posts in received order, NOT commented order.
        return jsonResp([
          statusJson('301', createdAt: '2026-12-23T15:30:00.000Z', commentedAt: '2026-12-23T15:30:00.000Z'),
          statusJson('302', createdAt: '2026-12-23T09:00:00.000Z', commentedAt: '2026-12-23T15:39:00.000Z'),
          statusJson('303', createdAt: '2026-12-23T14:00:00.000Z', commentedAt: '2026-12-23T15:35:00.000Z'),
          statusJson('304', createdAt: '2026-12-23T13:00:00.000Z', commentedAt: '2026-12-23T15:10:00.000Z'),
          statusJson('305', createdAt: '2026-12-23T12:00:00.000Z', commentedAt: '2026-12-23T15:38:00.000Z'),
        ]);
      });

      final page = await client.getHomeTimeline(order: TimelineOrder.commented);
      expect(calls.length, 4);
      expect(calls.last['friendica_order'], 'received');
      expect(calls.last['limit'], 40);
      // Merged and sorted descending by commentedAt (newest activity on top!)
      expect(page.items.map((s) => s.id).toList(), ['201', '302', '305', '303', '301', '304']);
      expect(page.nextCursor, '2026-12-23T15:10:00.000Z');
    });

    test('backfillSparse=false (Mastodon) performs only 1 call even when sparse', () async {
      var callCount = 0;
      final client = makeClient((_) {
        callCount++;
        return jsonResp([
          statusJson('1', createdAt: '2026-12-23T15:00:00.000Z'),
        ]);
      });

      final page = await client.getHomeTimeline(
        order: TimelineOrder.commented,
        backfillSparse: false,
      );
      expect(callCount, 1);
      expect(page.items.length, 1);
    });

    test('_fetchStatusTimeline parses text/plain JSON arrays and throws on non-List responses', () async {
      final plainJsonClient = makeClient((_) => jsonResp(
            jsonEncode([statusJson('7', createdAt: '2026-12-23T15:00:00.000Z')]),
            contentType: 'text/plain',
          ));
      final okPage = await plainJsonClient.getHomeTimeline(backfillSparse: false);
      expect(okPage.items.map((s) => s.id).toList(), ['7']);

      final htmlClient = makeClient((_) => jsonResp(
            '<html><body>PHP Warning: broken</body></html>',
            contentType: 'text/html',
          ));
      await expectLater(
        () => htmlClient.getHomeTimeline(backfillSparse: false),
        throwsA(isA<FriendicaApiException>()),
      );

      final errorObjClient = makeClient((_) => jsonResp({'error': 'Token expired'}));
      await expectLater(
        () => errorObjClient.getHomeTimeline(backfillSparse: false),
        throwsA(
          isA<FriendicaApiException>().having((e) => e.message, 'message', 'Token expired'),
        ),
      );
    });
  });

  group('ProfileView collapsible header scrolling (phone viewport)', () {
    testWidgets('scrolls hero header away while pinning TabBar so posts use full viewport', (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      const me = FriendicaAccount(
        id: '42',
        username: 'raroun',
        acct: 'raroun',
        displayName: 'Raroun',
        statusesCount: 20,
        followersCount: 178,
        followingCount: 198,
      );
      final posts = [
        for (var i = 1; i <= 10; i++)
          FriendicaStatus(
            id: '$i',
            uri: 'https://example.org/p/$i',
            createdAt: DateTime.utc(2026, 12, 23, 15, 30 - i),
            content: '<p>Profil-Beitrag Nummer $i mit genug Text für eine normale Karte.</p>',
            account: me,
          ),
      ];
      final fakeClient = _FakeOwnProfileApiClient(account: me, statuses: posts);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiClientProvider.overrideWithValue(fakeClient),
            accountsProvider.overrideWith(_StaticAccountsNotifier.new),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: ProfileView(onSelectStatus: (_) {}),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Initially the hero header button & first post are visible.
      expect(find.byType(NestedScrollView), findsOneWidget);
      expect(find.byIcon(Icons.edit_outlined), findsOneWidget);
      final initialTabTop = tester.getTopLeft(find.byType(TabBar)).dy;
      expect(initialTabTop, greaterThan(180));

      // Scrolling down collapses the hero header and pins TabBar near the top!
      await tester.drag(find.byType(NestedScrollView), const Offset(0, -420));
      await tester.pumpAndSettle();

      final scrolledTabTop = tester.getTopLeft(find.byType(TabBar)).dy;
      expect(scrolledTabTop, lessThan(40));
    });
  });

  group('Multi-Deck column reordering (Desktop & Mobile)', () {
    test('DeckColumnsNotifier.moveList moves columns left/right and guards bounds', () {
      const cols = [
        TimelineSpec(kind: 'home', title: 'Netzwerk'),
        TimelineSpec(kind: 'local', title: 'Lokale Community'),
        TimelineSpec(kind: 'personal', title: 'Persönlich'),
      ];

      // Move first column to last index (onReorderItem provides adjusted 0..len-1 index)
      final movedRight = DeckColumnsNotifier.moveList(cols, 0, 2);
      expect(movedRight.map((c) => c.kind).toList(), ['local', 'personal', 'home']);

      // Move last column back to index 0
      final movedLeft = DeckColumnsNotifier.moveList(movedRight, 2, 0);
      expect(movedLeft.map((c) => c.kind).toList(), ['home', 'local', 'personal']);

      // Swap adjacent middle -> left
      final swapped = DeckColumnsNotifier.moveList(cols, 1, 0);
      expect(swapped.map((c) => c.kind).toList(), ['local', 'home', 'personal']);

      // Out-of-bounds or no-op returns unchanged list
      expect(DeckColumnsNotifier.moveList(cols, -1, 1), cols);
      expect(DeckColumnsNotifier.moveList(cols, 1, 1), cols);
      expect(DeckColumnsNotifier.moveList(cols, 1, 3), cols);
    });
  });

  group('NativeVideoPlayerCard GIF detection & URL normalization', () {
    test('separates raster .gif images from video GIFVs and normalizes non-ASCII URLs', () {
      expect(
        NativeVideoPlayerCard.isRasterGifUrl('https://friendica.example/photo/abc.gif?v=1'),
        isTrue,
      );
      expect(
        NativeVideoPlayerCard.isRasterGifUrl('https://friendica.example/media/clip.mp4'),
        isFalse,
      );
      expect(
        NativeVideoPlayerCard.looksLikeGifVideo(
          'https://media.tenor.com/abc/christmas.mp4',
          type: 'video',
        ),
        isTrue,
      );
      expect(
        NativeVideoPlayerCard.looksLikeGifVideo(
          'https://friendica.smartunity.space/cloud/thofied/Schöne_Weihnachten.mp4',
          type: 'video',
        ),
        isFalse,
      );
      expect(
        NativeVideoPlayerCard.normalizeMediaUrl(
          'https://friendica.smartunity.space/cloud/thofied/Schöne_Weihnachten.mp4',
        ),
        'https://friendica.smartunity.space/cloud/thofied/Sch%C3%B6ne_Weihnachten.mp4',
      );
    });
  });

  group('UnifiedPush & WebPush API (opt-in defaults, payload parsing, Friendica compat)', () {
    test('UnifiedPushConfig defaults strictly to disabled (opt-in) and round-trips JSON', () {
      const defaults = UnifiedPushConfig();
      expect(defaults.enabled, isFalse);
      expect(defaults.distributorId, isNull);
      expect(defaults.registeredEndpoint, isNull);
      expect(defaults.alerts.mention, isTrue);
      expect(defaults.alerts.favourite, isTrue);
      expect(defaults.alerts.reblog, isTrue);
      expect(defaults.alerts.follow, isTrue);
      expect(defaults.alerts.followRequest, isTrue);
      expect(defaults.alerts.poll, isTrue);
      expect(defaults.alerts.status, isFalse);

      final custom = defaults.copyWith(
        enabled: true,
        distributorId: 'io.heckel.ntfy',
        registeredEndpoint: 'https://ntfy.sh/up1234567890abcdef',
        registeredAccountId: 'acc_42',
        alerts: defaults.alerts.copyWith(favourite: false, status: true),
      );
      final restored = UnifiedPushConfig.fromJson(custom.toJson());
      expect(restored.enabled, isTrue);
      expect(restored.distributorId, 'io.heckel.ntfy');
      expect(restored.registeredEndpoint, 'https://ntfy.sh/up1234567890abcdef');
      expect(restored.registeredAccountId, 'acc_42');
      expect(restored.alerts.favourite, isFalse);
      expect(restored.alerts.status, isTrue);
      expect(restored.alerts.mention, isTrue);
    });

    test('builds Friendica/Mastodon WebPush payload and parses normal + duplicated JSON responses', () {
      final alerts = const PushAlertsConfig(
        mention: true,
        favourite: false,
        reblog: true,
        follow: true,
        followRequest: true,
        poll: false,
        status: true,
      );
      final payload = FriendicaApiClient.buildPushSubscriptionPayload(
        endpoint: 'https://ntfy.sh/up_test_token',
        p256dh: 'BOr_test_p256dh',
        auth: 'test_auth_secret',
        alerts: alerts,
      );
      expect(payload['subscription'], {
        'endpoint': 'https://ntfy.sh/up_test_token',
        'keys': {
          'p256dh': 'BOr_test_p256dh',
          'auth': 'test_auth_secret',
        },
      });
      expect(payload['data'], {
        'alerts': {
          'mention': true,
          'favourite': false,
          'reblog': true,
          'follow': true,
          'follow_request': true,
          'poll': false,
          'status': true,
        },
        'policy': 'all',
      });

      // Standard Map response
      final parsedMap = FriendicaApiClient.parsePushSubscriptionResponse({
        'id': 17,
        'endpoint': 'https://ntfy.sh/up_test_token',
        'server_key': 'VAPID_KEY_123',
        'alerts': {'mention': true, 'favourite': false},
      });
      expect(parsedMap.id, '17');
      expect(parsedMap.endpoint, 'https://ntfy.sh/up_test_token');
      expect(parsedMap.serverKey, 'VAPID_KEY_123');
      expect(parsedMap.alerts.mention, isTrue);
      expect(parsedMap.alerts.favourite, isFalse);

      // Legacy Friendica duplicated JSON body (`{...}{...}`)
      const dupJson =
          '{"id":42,"endpoint":"https://ntfy.sh/up_dup","server_key":"KEY1","alerts":{"reblog":false}}'
          '{"id":42,"endpoint":"https://ntfy.sh/up_dup","server_key":"KEY1","alerts":{"reblog":false}}';
      final parsedDup = FriendicaApiClient.parsePushSubscriptionResponse(dupJson);
      expect(parsedDup.id, '42');
      expect(parsedDup.endpoint, 'https://ntfy.sh/up_dup');
      expect(parsedDup.alerts.reblog, isFalse);
    });

    test('parses decrypted aes128gcm JSON payloads and signals wake-up fetch for undecrypted aesgcm', () {
      final rawJson = Uint8List.fromList(utf8.encode(jsonEncode({
        'notification_id': '9981',
        'notification_type': 'mention',
        'title': 'Anna hat dich erwähnt',
        'body': 'Hallo aus dem Fediverse!',
      })));

      // Decrypted Mastodon / RFC 8291 payload -> direct local notification
      final direct = UnifiedPushService.tryParsePayload(rawJson, decrypted: true);
      expect(direct, isNotNull);
      expect(direct!.title, 'Anna hat dich erwähnt');
      expect(direct.body, 'Hallo aus dem Fediverse!');
      expect(direct.notificationId, '9981');
      expect(direct.notificationType, 'mention');

      // Undecrypted Friendica aesgcm payload -> null (triggers direct instance wake-up fetch)
      expect(
        UnifiedPushService.tryParsePayload(rawJson, decrypted: false),
        isNull,
      );

      // Non-JSON / empty payload -> null (triggers direct instance wake-up fetch)
      expect(
        UnifiedPushService.tryParsePayload(
          Uint8List.fromList([0xde, 0xad, 0xbe, 0xef]),
          decrypted: true,
        ),
        isNull,
      );
    });

    test('maps friendly distributor names, masks endpoints, and round-trips account instance IDs', () {
      expect(UnifiedPushService.friendlyDistributorName('io.heckel.ntfy'), 'ntfy');
      expect(
        UnifiedPushService.friendlyDistributorName('org.unifiedpush.distributor.sunup'),
        'Sunup',
      );
      expect(
        UnifiedPushService.friendlyDistributorName('org.unifiedpush.distributor.nextpush'),
        'NextPush',
      );
      expect(
        UnifiedPushService.friendlyDistributorName('com.example.custompush'),
        'Custompush',
      );

      expect(
        UnifiedPushService.shortenEndpoint('https://ntfy.sh/up_supersecret_token_99ab'),
        'https://ntfy.sh/up_su••••99ab',
      );

      final inst = UnifiedPushService.instanceIdForAccount('session_123');
      expect(UnifiedPushService.accountIdFromInstance(inst), 'session_123');
      expect(UnifiedPushService.accountIdFromInstance('default'), isNull);
    });
  });

  group('FriendicaApiClient.cleanStatusSourceText (edit link deduplication)', () {
    test('deduplicates repeated truncated Friendica URL stubs and keeps full URL once', () {
      const friendicaSource =
          '@jakob@soc.schuerz.at\n\n'
          'Danke für den Hinweis und ebenfalls frohe Weihnachten! 🎄\n\n'
          'github.com/Raroun/rarounic/com...\n\n'
          'github.com/Raroun/rarounic/com...\n\n'
          'https://github.com/Raroun/rarounic/commit/31881d4';

      final cleaned = FriendicaApiClient.cleanStatusSourceText(friendicaSource);
      expect(
        cleaned,
        '@jakob@soc.schuerz.at\n\n'
        'Danke für den Hinweis und ebenfalls frohe Weihnachten! 🎄\n\n'
        'https://github.com/Raroun/rarounic/commit/31881d4',
      );
    });

    test('restores inline truncated link using HTML hrefs and leaves normal prose untouched', () {
      const html =
          '<p>Siehe <a href="https://github.com/Raroun/rarounic/releases/tag/v0.9.8">'
          'github.com/Raroun/rarounic/rel...</a> für Details...</p>';
      final urls = FriendicaApiClient.extractHtmlLinkUrls(html);
      expect(urls, ['https://github.com/Raroun/rarounic/releases/tag/v0.9.8']);

      const src =
          'Siehe github.com/Raroun/rarounic/rel... für Details...\n\n'
          'https://github.com/Raroun/rarounic/releases/tag/v0.9.8';
      expect(
        FriendicaApiClient.cleanStatusSourceText(src, knownUrls: urls),
        'Siehe https://github.com/Raroun/rarounic/releases/tag/v0.9.8 für Details...',
      );

      // Clean Mastodon source without truncated stubs stays byte-for-byte identical
      const clean = 'Hallo Welt...\n\nhttps://rarounic.app/';
      expect(FriendicaApiClient.cleanStatusSourceText(clean), clean);
    });
  });

  group('SettingsCenterView (lazy server loading & App tab default)', () {
    testWidgets(
      'opens directly on App & Design with zero API calls and zero WebView',
      (tester) async {
        final fakeApi = _CountingSettingsApiClient();

        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              apiClientProvider.overrideWithValue(fakeApi),
              accountsProvider.overrideWith(_StaticAccountsNotifier.new),
            ],
            child: const MaterialApp(
              locale: Locale('en'),
              home: Scaffold(body: SettingsCenterView()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Tab 0 is App & Appearance — no EmbeddedSettingsWebView, no server requests
        expect(SettingsCenterView.tabApp, 0);
        expect(find.byType(EmbeddedSettingsWebView), findsNothing);
        expect(fakeApi.verifyCalls, 0);
        expect(fakeApi.moderationCalls, 0);

        // Switching to Account & Privacy lazily triggers account API only
        final accountTab = find.text('Account & Privacy').evaluate().isNotEmpty
            ? find.text('Account & Privacy')
            : find.text('Konto & Privatsphäre');
        await tester.tap(accountTab);
        await tester.pumpAndSettle();
        expect(fakeApi.verifyCalls, 1);
        expect(fakeApi.moderationCalls, 0);
        expect(find.byType(EmbeddedSettingsWebView), findsNothing);
      },
    );
  });

  group('Follow request notification auto-dismiss', () {
    test('matches unread follow_request & native intro notifications for the same account', () {
      const requester = FriendicaAccount(
        id: '42',
        username: 'zeitverschreib',
        acct: 'zeitverschreib@example.org',
        displayName: 'zeitverschreib',
        url: 'https://example.org/profile/zeitverschreib',
      );
      const otherAccount = FriendicaAccount(
        id: '99',
        username: 'other',
        acct: 'other@example.org',
        displayName: 'Other User',
        url: 'https://example.org/profile/other',
      );

      final v1FollowReq = FriendicaNotification(
        id: '1001',
        type: 'follow_request',
        createdAt: DateTime.utc(2026, 12, 30, 21, 38),
        account: requester,
        companionIds: const ['5001'],
        dismissed: false,
      );
      final alreadyRead = v1FollowReq.copyWith(dismissed: true);
      final nativeIntro = FriendicaNotification(
        id: '5001',
        type: 'follow',
        createdAt: DateTime.utc(2026, 12, 30, 21, 38),
        account: const FriendicaAccount(
          id: 'different_native_uid',
          username: 'zeitverschreib',
          acct: 'zeitverschreib',
          displayName: 'zeitverschreib',
          url: 'https://example.org/profile/zeitverschreib/',
        ),
        status: FriendicaStatus(
          id: 'native:5001',
          createdAt: DateTime.utc(2026, 12, 30, 21, 38),
          account: requester,
          content: '<p>zeitverschreib möchte dir folgen</p>',
        ),
        dismissed: false,
      );
      final mentionFromSame = FriendicaNotification(
        id: '1002',
        type: 'mention',
        createdAt: DateTime.utc(2026, 12, 30, 21, 39),
        account: requester,
        dismissed: false,
      );
      final otherFollowReq = FriendicaNotification(
        id: '1003',
        type: 'follow_request',
        createdAt: DateTime.utc(2026, 12, 30, 21, 40),
        account: otherAccount,
        dismissed: false,
      );

      expect(FriendicaApiClient.isFollowRequestNotificationForAccount(v1FollowReq, requester), isTrue);
      expect(FriendicaApiClient.isFollowRequestNotificationForAccount(nativeIntro, requester), isTrue);
      expect(FriendicaApiClient.isFollowRequestNotificationForAccount(alreadyRead, requester), isFalse);
      expect(FriendicaApiClient.isFollowRequestNotificationForAccount(mentionFromSame, requester), isFalse);
      expect(FriendicaApiClient.isFollowRequestNotificationForAccount(otherFollowReq, requester), isFalse);
    });

    test('dismissFollowRequestNotificationsFor dismisses primary and companion IDs', () async {
      const requester = FriendicaAccount(
        id: '42',
        username: 'zeitverschreib',
        acct: 'zeitverschreib@example.org',
        displayName: 'zeitverschreib',
        url: 'https://example.org/profile/zeitverschreib',
      );
      final fakeClient = _RecordingDismissApiClient();
      final known = [
        FriendicaNotification(
          id: '1001',
          type: 'follow_request',
          createdAt: DateTime.utc(2026, 12, 30, 21, 38),
          account: requester,
          companionIds: const ['5001'],
          dismissed: false,
        ),
      ];

      final dismissed = await fakeClient.dismissFollowRequestNotificationsFor(
        requester,
        knownNotifications: known,
      );
      expect(dismissed, {'1001', '5001'});
      expect(fakeClient.dismissedCalls.length, 1);
      expect(fakeClient.dismissedCalls.first.$1, '1001');
      expect(fakeClient.dismissedCalls.first.$2, ['5001']);
    });
  });
}

class _RecordingDismissApiClient extends FriendicaApiClient {
  _RecordingDismissApiClient()
      : super(instanceUrl: 'https://example.org', authorizationHeader: 'Bearer test');

  final List<(String, List<String>)> dismissedCalls = [];

  @override
  Future<void> dismissNotification(
    String id, {
    Iterable<String> companionIds = const [],
  }) async {
    dismissedCalls.add((id, companionIds.toList()));
  }
}

class _CountingSettingsApiClient extends FriendicaApiClient {
  _CountingSettingsApiClient()
      : super(instanceUrl: 'https://example.org', authorizationHeader: 'Bearer test');

  int verifyCalls = 0;
  int moderationCalls = 0;

  @override
  Future<FriendicaAccount> verifyCredentials() async {
    verifyCalls++;
    return const FriendicaAccount(
      id: '1',
      username: 'tester',
      acct: 'tester@example.org',
      displayName: 'Tester',
      avatar: '',
      header: '',
      note: '',
      url: 'https://example.org/profile/tester',
    );
  }

  @override
  Future<Map<String, dynamic>> getServerPreferences() async => const {};

  @override
  Future<List<FriendicaAccount>> getFollowRequests() async => const [];

  @override
  Future<List<FriendicaAccount>> getBlockedAccounts({int limit = 80}) async {
    moderationCalls++;
    return const [];
  }

  @override
  Future<List<FriendicaAccount>> getMutedAccounts({int limit = 80}) async {
    moderationCalls++;
    return const [];
  }
}

class _FlakyKeepAliveAdapter implements HttpClientAdapter {
  _FlakyKeepAliveAdapter({required this.onFetch});
  final ResponseBody Function(RequestOptions options) onFetch;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async =>
      onFetch(options);

  @override
  void close({bool force = false}) {}
}

class _StaticCachedDmNotifier extends CachedDirectMessagesNotifier {
  @override
  CachedDirectMessagesState build() => const CachedDirectMessagesState();

  @override
  void mergeMessages(
    List<FriendicaDirectMessage> incoming, {
    bool isInboxBatch = false,
    String? fetchedThreadUri,
    bool? threadHasMore,
  }) {}
}

class _FakeProfileDmApiClient extends FriendicaApiClient {
  _FakeProfileDmApiClient({
    required this.account,
    required this.relationship,
  }) : super(instanceUrl: 'https://example.org', authorizationHeader: 'Bearer test');

  final FriendicaAccount account;
  final Map<String, dynamic> relationship;
  int? sentRecipientId;
  String? sentTitle;
  String? sentText;

  @override
  Future<FriendicaAccount> getAccount(String id) async => account;

  @override
  Future<Map<String, dynamic>> getRelationship(String id) async => relationship;

  @override
  Future<PageResult<FriendicaStatus>> getAccountStatuses(
    String accountId, {
    TimelineOrder order = TimelineOrder.created,
    String? maxId,
    int limit = 20,
    bool onlyMedia = false,
    bool excludeReplies = false,
    bool pinned = false,
  }) async =>
      const PageResult<FriendicaStatus>(items: []);

  @override
  Future<List<FriendicaList>> getAccountLists(String accountId) async => const [];

  @override
  Future<FriendicaDirectMessage?> sendDirectMessage({
    required int recipientUserId,
    required String text,
    String title = '',
    int? replyToId,
  }) async {
    sentRecipientId = recipientUserId;
    sentTitle = title;
    sentText = text;
    return FriendicaDirectMessage(
      id: 999,
      title: title,
      text: text,
      createdAt: DateTime.utc(2026, 12, 22, 10, 50),
      senderId: 42,
      senderName: 'Raroun',
      senderScreenName: 'raroun',
      recipientId: recipientUserId,
      recipientName: account.effectiveName,
      recipientScreenName: account.acct,
      seen: true,
    );
  }
}

class _StaticAccountsNotifier extends AccountsNotifier {
  @override
  AccountsState build() => const AccountsState(initialized: true);
}

class _StaticDraftsNotifier extends ConversationDraftsNotifier {
  @override
  Map<String, String> build() => const {};

  @override
  void setDraft(String key, String text, {bool immediate = false}) {}

  @override
  void flush() {}
}

class _StaticSpellCheckNotifier extends SpellCheckEnabledNotifier {
  @override
  bool build() => false;
}

class _FakeThreadApiClient extends FriendicaApiClient {
  _FakeThreadApiClient({
    required this.statuses,
    required this.contexts,
  }) : super(instanceUrl: 'https://example.org', authorizationHeader: 'Bearer test');

  final Map<String, FriendicaStatus> statuses;
  final Map<String, List<ThreadContext>> contexts;

  @override
  Future<FriendicaStatus> getStatus(String id) async {
    final s = statuses[id];
    if (s == null) throw Exception('Status $id not found');
    return s;
  }

  @override
  Future<ThreadContext> getStatusContext(
    String id, {
    String? maxId,
    int limit = 60,
    bool showAll = false,
  }) async {
    final pages = contexts[id] ?? const [ThreadContext(ancestors: [], descendants: [])];
    if (maxId == null || maxId.isEmpty) {
      return pages.first;
    }
    for (var i = 0; i < pages.length - 1; i++) {
      if (pages[i].nextCursor == maxId) {
        return pages[i + 1];
      }
    }
    return const ThreadContext(ancestors: [], descendants: []);
  }
}

class _FakeOwnProfileApiClient extends FriendicaApiClient {
  _FakeOwnProfileApiClient({
    required this.account,
    required this.statuses,
  }) : super(instanceUrl: 'https://example.org', authorizationHeader: 'Bearer test');

  final FriendicaAccount account;
  final List<FriendicaStatus> statuses;

  @override
  Future<FriendicaAccount> verifyCredentials() async => account;

  @override
  Future<PageResult<FriendicaStatus>> getAccountStatuses(
    String accountId, {
    TimelineOrder order = TimelineOrder.commented,
    String? maxId,
    int limit = 20,
    bool onlyMedia = false,
    bool pinned = false,
    bool excludeReplies = true,
  }) async =>
      PageResult(items: statuses);

  @override
  Future<Map<String, dynamic>> getFriendicaProfileRaw() async => const {};
}
