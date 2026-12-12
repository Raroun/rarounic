// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:rarounic/core/api/friendica_api_client.dart';
import 'package:rarounic/core/models/friendica_models.dart';

/// Optional live integration tests against a real Friendica server.
/// Set FRIENDICA_TEST_URL, FRIENDICA_TEST_USER, FRIENDICA_TEST_PASS in env to run.
void main() {
  final url = Platform.environment['FRIENDICA_TEST_URL'];
  final user = Platform.environment['FRIENDICA_TEST_USER'];
  final pass = Platform.environment['FRIENDICA_TEST_PASS'];

  final skipReason = (url == null || user == null || pass == null)
      ? 'Set FRIENDICA_TEST_URL, FRIENDICA_TEST_USER, FRIENDICA_TEST_PASS to run live API tests.'
      : null;

  test('Live Friendica 2026.08-rc read-only verification', () async {
    final client = FriendicaApiClient(
      instanceUrl: url!,
      authorizationHeader: FriendicaApiClient.buildBasicAuthHeader(user!, pass!),
    );

    final instance = await client.getInstanceV2();
    expect(instance.domain, isNotEmpty);
    expect(instance.friendicaVersion, isNotEmpty);

    final me = await client.verifyCredentials();
    expect(me.username, isNotEmpty);

    final home = await client.getHomeTimeline(order: TimelineOrder.commented, limit: 20);
    expect(home.items, isNotEmpty);
    expect(home.nextCursor, isNotNull);

    // Verify timestamp-based pagination works seamlessly for next page!
    final page2 = await client.getHomeTimeline(
      order: TimelineOrder.commented,
      maxId: home.nextCursor,
      limit: 20,
    );
    expect(page2.items, isNotEmpty);

    final lists = await client.getLists();
    expect(lists.where((l) => l.kind == FriendicaListKind.circle), isNotEmpty);
    expect(lists.where((l) => l.kind == FriendicaListKind.channel), isNotEmpty);

    final circles = await client.getCirclesWithMembers();
    expect(circles, isNotEmpty);

    final events = await client.getEvents(count: 5);
    expect(events, isA<List<FriendicaEvent>>());

    final albums = await client.getPhotoAlbums();
    expect(albums, isA<List<FriendicaPhotoAlbum>>());

    final notifs = await client.getNotifications(limit: 5);
    expect(notifs, isA<List<FriendicaNotification>>());

    final dms = await client.getDirectMessages(count: 5);
    expect(dms, isA<List<FriendicaDirectMessage>>());
  }, skip: skipReason);
}
