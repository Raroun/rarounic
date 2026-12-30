// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../models/friendica_models.dart';
import 'link_header_parser.dart';

class FriendicaApiException implements Exception {
  const FriendicaApiException(this.message, {this.statusCode});
  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode != null ? 'HTTP $statusCode: $message' : message;
}

/// Unified client accessing ALL THREE Friendica API layers under one auth header:
/// 1. Mastodon v1/v2 API + Friendica Extensions (`friendica_order`, `friendica.*`)
/// 2. Native `/api/friendica/*` (Dislikes, Circles, Events, Photoalbums, DMs, Profile)
/// 3. Legacy `/api/*` (Full 4-way ACL posting, Direct Message threads, Saved Searches)
class FriendicaApiClient {
  FriendicaApiClient({
    required String instanceUrl,
    String? authorizationHeader,
    Dio? dio,
  })  : instanceUrl = normalizeInstanceUrl(instanceUrl),
        _dio = dio ??
            _createConfiguredDio(
              baseUrl: normalizeInstanceUrl(instanceUrl),
              authorizationHeader: authorizationHeader,
            );

  static Dio _createConfiguredDio({
    required String baseUrl,
    String? authorizationHeader,
  }) {
    final dio = Dio(
      BaseOptions(
        baseUrl: baseUrl,
        connectTimeout: const Duration(seconds: 20),
        receiveTimeout: const Duration(seconds: 30),
        headers: {
          'Accept': 'application/json',
          'User-Agent': 'Rarounic/1.0 (+https://friendi.ca)',
          'Authorization': ?authorizationHeader,
        },
      ),
    );
    // Keep idle pooled sockets shorter than common nginx/Apache keep-alive
    // timeouts (5–15 s) to avoid "Connection closed before full header was received".
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient()..idleTimeout = const Duration(seconds: 4),
    );
    installStaleConnectionRetry(dio);
    return dio;
  }

  /// Detects transient half-closed HTTP keep-alive socket errors on safe
  /// idempotent requests (`GET` / `HEAD`) where no HTTP response was received.
  static bool isRetryableStaleConnectionError(DioException e) {
    if (e.response != null) return false;
    final method = e.requestOptions.method.toUpperCase();
    if (method != 'GET' && method != 'HEAD') return false;
    if (e.requestOptions.extra['_staleRetryDone'] == true) return false;

    final isConnErr = e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.unknown;
    if (!isConnErr) return false;

    final inner = e.error;
    final combined = '${e.message ?? ''} ${inner ?? ''}'.toLowerCase();
    return inner is HttpException ||
        combined.contains('connection closed before full header') ||
        combined.contains('connection closed while receiving data') ||
        combined.contains('connection reset by peer') ||
        combined.contains('broken pipe');
  }

  /// Installs a transparent 1-shot retry interceptor on [dio] so stale pooled
  /// HTTP keep-alive connections recover silently on a fresh socket.
  static void installStaleConnectionRetry(Dio dio) {
    dio.interceptors.add(
      InterceptorsWrapper(
        onError: (err, handler) async {
          if (!isRetryableStaleConnectionError(err)) {
            handler.next(err);
            return;
          }
          try {
            await Future<void>.delayed(const Duration(milliseconds: 120));
            final opts = err.requestOptions;
            opts.extra['_staleRetryDone'] = true;
            final resp = await dio.fetch<dynamic>(opts);
            handler.resolve(resp);
          } on DioException catch (retryErr) {
            handler.next(retryErr);
          } catch (_) {
            handler.next(err);
          }
        },
      ),
    );
  }

  final String instanceUrl;
  final Dio _dio;

  static String normalizeInstanceUrl(String raw) {
    var url = raw.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      url = 'https://$url';
    }
    while (url.endsWith('/')) {
      url = url.substring(0, url.length - 1);
    }
    return url;
  }

  static String buildBasicAuthHeader(String username, String password) {
    final encoded = base64Encode(utf8.encode('$username:$password'));
    return 'Basic $encoded';
  }

  static String buildBearerAuthHeader(String accessToken) => 'Bearer $accessToken';

  // ---------------------------------------------------------------------------
  // Instance & OAuth2
  // ---------------------------------------------------------------------------

  Future<FriendicaInstance> getInstanceV2() async {
    final data = await _getJson('/api/v2/instance');
    return FriendicaInstance.fromJson(data as Map<String, dynamic>);
  }

  /// Fetches custom emojis registered on the Friendica or Mastodon instance
  /// (`GET /api/v1/custom_emojis`).
  Future<List<({String shortcode, String url, String category})>> getCustomEmojis() async {
    try {
      final data = await _getJson('/api/v1/custom_emojis');
      if (data is! List) return const [];
      final out = <({String shortcode, String url, String category})>[];
      for (final item in data.whereType<Map<String, dynamic>>()) {
        final code = item['shortcode']?.toString().trim() ?? '';
        final url = (item['static_url'] ?? item['url'])?.toString().trim() ?? '';
        final visible = item['visible_in_picker'] != false;
        if (code.isNotEmpty && url.isNotEmpty && visible) {
          out.add((
            shortcode: code,
            url: url,
            category: item['category']?.toString().trim() ?? '',
          ));
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Returns the registered OAuth application name on the Friendica server
  /// (`GET /api/v1/apps/verify_credentials`), or `null` for Basic Auth / errors.
  /// Used to detect legacy pre-rename OAuth tokens still registered as "Friendiverse".
  Future<String?> getCurrentOAuthAppName() async {
    try {
      final data = await _getJson('/api/v1/apps/verify_credentials');
      if (data is Map<String, dynamic>) {
        final name = data['name']?.toString().trim();
        if (name != null && name.isNotEmpty) return name;
      }
    } catch (_) {}
    return null;
  }

  Future<Map<String, String>> registerOAuthApp({
    required String clientName,
    required String redirectUri,
    String scopes = 'read write follow push',
    String website = 'https://friendi.ca',
  }) async {
    final data = await _postJson(
      '/api/v1/apps',
      data: {
        'client_name': clientName,
        'redirect_uris': redirectUri,
        'scopes': scopes,
        'website': website,
      },
    ) as Map<String, dynamic>;
    return {
      'client_id': data['client_id']?.toString() ?? '',
      'client_secret': data['client_secret']?.toString() ?? '',
    };
  }

  Future<String> exchangeOAuthCode({
    required String clientId,
    required String clientSecret,
    required String redirectUri,
    required String code,
    String scopes = 'read write follow push',
  }) async {
    final data = await _postJson(
      '/oauth/token',
      data: {
        'client_id': clientId,
        'client_secret': clientSecret,
        'redirect_uri': redirectUri,
        'grant_type': 'authorization_code',
        'code': code,
        'scope': scopes,
      },
    ) as Map<String, dynamic>;
    final token = data['access_token']?.toString() ?? '';
    if (token.isEmpty) {
      throw const FriendicaApiException('Server lieferte kein OAuth-Access-Token zurück.');
    }
    return token;
  }

  // ---------------------------------------------------------------------------
  // Accounts
  // ---------------------------------------------------------------------------

  Future<FriendicaAccount> verifyCredentials() async {
    final data = await _getJson('/api/v1/accounts/verify_credentials');
    return FriendicaAccount.fromJson(data as Map<String, dynamic>);
  }

  /// Updates the user's avatar via `POST /api/account/update_profile_image`
  /// (uses POST multipart so PHP always populates `$_FILES['image']`).
  Future<FriendicaAccount> updateProfileImage(File imageFile) async {
    final form = FormData.fromMap({
      'image': await MultipartFile.fromFile(
        imageFile.path,
        filename: imageFile.uri.pathSegments.last,
      ),
    });
    await _postJson('/api/account/update_profile_image.json', data: form);
    return verifyCredentials();
  }

  /// Updates profile display name, bio, privacy flags, and optional header banner.
  Future<FriendicaAccount> updateCredentials({
    String? displayName,
    String? note,
    bool? locked,
    bool? discoverable,
    bool? bot,
    File? headerFile,
  }) async {
    final map = <String, dynamic>{
      'display_name': ?displayName,
      'note': ?note,
      if (locked != null) 'locked': locked ? '1' : '0',
      if (discoverable != null) 'discoverable': discoverable ? '1' : '0',
      if (bot != null) 'bot': bot ? '1' : '0',
      if (headerFile != null)
        'header': await MultipartFile.fromFile(
          headerFile.path,
          filename: headerFile.uri.pathSegments.last,
        ),
    };
    final data = await _patchJson(
      '/api/v1/accounts/update_credentials',
      data: headerFile != null ? FormData.fromMap(map) : map,
    );
    return FriendicaAccount.fromJson(data as Map<String, dynamic>);
  }

  /// Read-only server posting/reading preferences from `GET /api/v1/preferences`.
  Future<Map<String, dynamic>> getServerPreferences() async {
    final data = await _getJson('/api/v1/preferences');
    return data is Map<String, dynamic> ? data : const {};
  }

  Future<List<FriendicaAccount>> getBlockedAccounts({int limit = 80}) async {
    final data = await _getJson('/api/v1/blocks', query: {'limit': limit});
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<List<FriendicaAccount>> getMutedAccounts({int limit = 80}) async {
    final data = await _getJson('/api/v1/mutes', query: {'limit': limit});
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<Map<String, dynamic>> getFriendicaProfileRaw() async {
    final data = await _getJson('/api/friendica/profile/show');
    return data is Map<String, dynamic> ? data : const {};
  }

  Future<FriendicaAccount> getAccount(String accountId) async {
    final data = await _getJson('/api/v1/accounts/$accountId');
    return FriendicaAccount.fromJson(data as Map<String, dynamic>);
  }

  /// Fetches statuses for an account (`GET /api/v1/accounts/:id/statuses`).
  ///
  /// Note for Friendica servers: passing `excludeReplies: true` makes Friendica
  /// query `post-timeline-thread-view` (`post-thread-user`), which hardcodes
  /// `gravity = 0` and omits all `GRAVITY_ACTIVITY` / `ANNOUNCE` reshares.
  /// Pass `excludeReplies: false` and filter replies client-side whenever
  /// shared posts (reblogs) must be included.
  Future<PageResult<FriendicaStatus>> getAccountStatuses(
    String accountId, {
    TimelineOrder order = TimelineOrder.commented,
    String? maxId,
    int limit = 20,
    bool onlyMedia = false,
    bool pinned = false,
    bool excludeReplies = true,
  }) {
    return _fetchStatusTimeline(
      '/api/v1/accounts/$accountId/statuses',
      query: {
        'friendica_order': order.apiValue,
        'limit': limit,
        'exclude_replies': excludeReplies,
        if (onlyMedia) 'only_media': true,
        if (pinned) 'pinned': true,
        if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
      },
    );
  }

  Future<Map<String, dynamic>> followAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/follow')) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> unfollowAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/unfollow')) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> muteAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/mute')) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> unmuteAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/unmute')) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> blockAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/block')) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> unblockAccount(String accountId) async {
    return (await _postJson('/api/v1/accounts/$accountId/unblock')) as Map<String, dynamic>;
  }

  /// Blocks a remote Fediverse server/domain (`POST /api/v1/domain_blocks`).
  Future<void> blockDomain(String domain) async {
    final clean = domain.trim().toLowerCase();
    if (clean.isEmpty) return;
    await _postJson('/api/v1/domain_blocks', data: {'domain': clean});
  }

  /// Unblocks a previously blocked domain (`DELETE /api/v1/domain_blocks`).
  Future<void> unblockDomain(String domain) async {
    final clean = domain.trim().toLowerCase();
    if (clean.isEmpty) return;
    await _deleteJson('/api/v1/domain_blocks', data: {'domain': clean});
  }

  /// Reports an account/status to instance moderators (`POST /api/v1/reports`).
  Future<void> reportStatus({
    required String accountId,
    required String statusId,
    String comment = '',
    bool forward = false,
  }) async {
    await _postJson(
      '/api/v1/reports',
      data: {
        'account_id': accountId,
        'status_ids': [statusId],
        if (comment.trim().isNotEmpty) 'comment': comment.trim(),
        'forward': forward,
      },
    );
  }

  Future<Map<String, dynamic>> updateAccountNote(String accountId, String comment) async {
    return (await _postJson('/api/v1/accounts/$accountId/note', data: {'comment': comment}))
        as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> getRelationship(String accountId) async {
    final data = await _getJson('/api/v1/accounts/relationships', query: {'id[]': accountId});
    if (data is List && data.isNotEmpty && data.first is Map<String, dynamic>) {
      return data.first as Map<String, dynamic>;
    }
    return const {};
  }

  Future<List<FriendicaList>> getAccountLists(String accountId) async {
    final data = await _getJson('/api/v1/accounts/$accountId/lists');
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaList.fromJson).toList();
  }

  Future<List<FriendicaAccount>> getDirectory({int limit = 40, bool local = false}) async {
    final data = await _getJson('/api/v1/directory', query: {'limit': limit, 'local': local});
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<List<FriendicaAccount>> getSuggestions({int limit = 25}) async {
    final data = await _getJson('/api/v1/suggestions', query: {'limit': limit});
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map((e) {
      if (e['account'] is Map<String, dynamic>) {
        return FriendicaAccount.fromJson(e['account'] as Map<String, dynamic>);
      }
      return FriendicaAccount.fromJson(e);
    }).toList();
  }

  // ---------------------------------------------------------------------------
  // Timelines (Native Friendica Ordering + Timestamp Link-Header Paging!)
  // ---------------------------------------------------------------------------

  Future<PageResult<FriendicaStatus>> getHomeTimeline({
    TimelineOrder order = TimelineOrder.commented,
    String? maxId,
    String? minId,
    int limit = 20,
    bool excludeReplies = true,
    bool onlyMedia = false,
    bool local = false,
    bool remote = false,
    bool withMuted = false,
    bool backfillSparse = true,
  }) {
    Future<PageResult<FriendicaStatus>> fetchPage(
      int effectiveLimit, {
      TimelineOrder? overrideOrder,
    }) {
      final activeOrder = overrideOrder ?? order;
      return _fetchStatusTimeline(
        '/api/v1/timelines/home',
        query: {
          'friendica_order': activeOrder.apiValue,
          'limit': effectiveLimit,
          'exclude_replies': excludeReplies,
          if (onlyMedia) 'only_media': true,
          if (local) 'local': true,
          if (remote) 'remote': true,
          if (withMuted) 'with_muted': true,
          if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
          if (minId != null && minId.isNotEmpty) 'min_id': minId,
        },
      );
    }

    if (!backfillSparse) {
      return fetchPage(limit);
    }
    final isTopOfStream =
        (maxId == null || maxId.isEmpty) && (minId == null || minId.isEmpty);
    return _fetchTimelineWithSparseBackfill(
      fetch: fetchPage,
      requestedLimit: limit,
      order: order,
      isTopOfStream: isTopOfStream,
      allowReceivedFallback: isTopOfStream &&
          order == TimelineOrder.commented &&
          !onlyMedia &&
          !local &&
          !remote,
    );
  }

  Future<PageResult<FriendicaStatus>> getPublicTimeline({
    TimelineOrder order = TimelineOrder.commented,
    bool local = false,
    bool remote = false,
    bool onlyMedia = false,
    bool excludeReplies = true,
    String? maxId,
    int limit = 20,
    bool backfillSparse = true,
  }) {
    Future<PageResult<FriendicaStatus>> fetchPage(
      int effectiveLimit, {
      TimelineOrder? overrideOrder,
    }) {
      final activeOrder = overrideOrder ?? order;
      return _fetchStatusTimeline(
        '/api/v1/timelines/public',
        query: {
          'friendica_order': activeOrder.apiValue,
          'limit': effectiveLimit,
          'exclude_replies': excludeReplies,
          if (local) 'local': true,
          if (remote) 'remote': true,
          if (onlyMedia) 'only_media': true,
          if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
        },
      );
    }

    if (!backfillSparse) {
      return fetchPage(limit);
    }
    return _fetchTimelineWithSparseBackfill(
      fetch: fetchPage,
      requestedLimit: limit,
      order: order,
      isTopOfStream: maxId == null || maxId.isEmpty,
      allowReceivedFallback: false,
    );
  }

  Future<PageResult<FriendicaStatus>> getListTimeline(
    String listId, {
    TimelineOrder order = TimelineOrder.commented,
    bool excludeReplies = true,
    bool onlyMedia = false,
    String? maxId,
    int limit = 20,
    bool backfillSparse = true,
  }) {
    // Friendica's `ListTimeline::getStatusesForGroup()` wraps a UNION subquery
    // exposing only `uri-id` and `paging-id`, so any `friendica_order` other than
    // `id` triggers a server SQL error ("Unknown column in order clause") and returns [].
    // Channels similarly only support `id` ordering.
    final effectiveOrder =
        (listId.startsWith('channel:') || listId.startsWith('group:'))
            ? TimelineOrder.id
            : order;

    Future<PageResult<FriendicaStatus>> fetchPage(
      int effectiveLimit, {
      TimelineOrder? overrideOrder,
    }) {
      final activeOrder = overrideOrder ?? effectiveOrder;
      return _fetchStatusTimeline(
        '/api/v1/timelines/list/${Uri.encodeComponent(listId)}',
        query: {
          'friendica_order': activeOrder.apiValue,
          'limit': effectiveLimit,
          'exclude_replies': excludeReplies,
          if (onlyMedia) 'only_media': true,
          if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
        },
      );
    }

    if (!backfillSparse) {
      return fetchPage(limit);
    }
    return _fetchTimelineWithSparseBackfill(
      fetch: fetchPage,
      requestedLimit: limit,
      order: effectiveOrder,
      isTopOfStream: maxId == null || maxId.isEmpty,
      allowReceivedFallback: false,
    );
  }

  Future<PageResult<FriendicaStatus>> getTagTimeline(
    String hashtag, {
    String? maxId,
    int limit = 20,
    bool local = false,
  }) {
    return _fetchStatusTimeline(
      '/api/v1/timelines/tag/${Uri.encodeComponent(hashtag.replaceFirst('#', ''))}',
      query: {
        'limit': limit,
        if (local) 'local': true,
        if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
      },
    );
  }

  Future<PageResult<FriendicaStatus>> getBookmarks({String? maxId, int limit = 20}) {
    return _fetchStatusTimeline(
      '/api/v1/bookmarks',
      query: {
        'limit': limit,
        if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
      },
    );
  }

  // ---------------------------------------------------------------------------
  // Threads, Context & Interactions (including Native Friendica Dislikes!)
  // ---------------------------------------------------------------------------

  Future<FriendicaStatus> getStatus(String id) async {
    final data = await _getJson('/api/v1/statuses/$id');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<ThreadContext> getStatusContext(
    String id, {
    String? maxId,
    int limit = 60,
    bool showAll = false,
  }) async {
    final resp = await _getRaw(
      '/api/v1/statuses/$id/context',
      query: {
        'limit': limit,
        if (showAll) 'show_all': true,
        if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
      },
    );
    final data = resp.data as Map<String, dynamic>;
    final paging = LinkHeaderPagination.parse(resp.headers.value('link'));
    final ancestors = (data['ancestors'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(FriendicaStatus.fromJson)
        .toList();
    final descendants = (data['descendants'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(FriendicaStatus.fromJson)
        .toList();
    return ThreadContext(
      ancestors: ancestors,
      descendants: descendants,
      nextCursor: paging.nextMaxId,
    );
  }

  /// Fetches ALL pages of `/api/v1/statuses/:id/context`, following RFC 5988
  /// `Link` pagination headers when present so long threads are never truncated.
  Future<ThreadContext> getFullStatusContext(
    String id, {
    bool showAll = false,
    int pageLimit = 100,
    int maxPages = 15,
  }) async {
    final first = await getStatusContext(
      id,
      limit: pageLimit,
      showAll: showAll,
    );
    final ancestorsById = <String, FriendicaStatus>{
      for (final a in first.ancestors)
        if (a.id != id) a.id: a,
    };
    final descendantsById = <String, FriendicaStatus>{
      for (final d in first.descendants)
        if (d.id != id) d.id: d,
    };

    var cursor = first.nextCursor;
    final seenCursors = <String>{};
    var pages = 1;

    while (cursor != null &&
        cursor.isNotEmpty &&
        !seenCursors.contains(cursor) &&
        pages < maxPages) {
      seenCursors.add(cursor);
      pages++;
      ThreadContext nextPage;
      try {
        nextPage = await getStatusContext(
          id,
          maxId: cursor,
          limit: pageLimit,
          showAll: showAll,
        );
      } catch (_) {
        break;
      }

      var added = 0;
      for (final a in nextPage.ancestors) {
        if (a.id != id && !ancestorsById.containsKey(a.id)) {
          ancestorsById[a.id] = a;
          added++;
        }
      }
      for (final d in nextPage.descendants) {
        if (d.id != id && !descendantsById.containsKey(d.id)) {
          descendantsById[d.id] = d;
          added++;
        }
      }
      if (added == 0) break;
      cursor = nextPage.nextCursor;
    }

    return ThreadContext(
      ancestors: ancestorsById.values.toList(),
      descendants: descendantsById.values.toList(),
      nextCursor: cursor,
    );
  }

  /// Resolves the complete conversation thread for any [target] status (whether
  /// it is a root post or a deeply nested reply opened from a notification).
  ///
  /// When [target] is a reply, `/api/v1/statuses/:targetId/context` only returns
  /// its direct ancestor chain and its own sub-replies — sibling comments and
  /// other branches of the thread would be missing. This method walks up to the
  /// true conversation root, loads the full paginated context from that root,
  /// and merges [target] plus any intermediate ancestors/sub-replies so the
  /// triggering comment is guaranteed to appear inside the complete thread.
  Future<ResolvedThread> getFullThread(
    FriendicaStatus target, {
    bool showAll = false,
    int pageLimit = 100,
    int maxPages = 15,
  }) async {
    final targetCtx = await getFullStatusContext(
      target.id,
      showAll: showAll,
      pageLimit: pageLimit,
      maxPages: maxPages,
    );

    final hasReplyParent = target.inReplyToId != null && target.inReplyToId!.isNotEmpty;
    if (targetCtx.ancestors.isEmpty && !hasReplyParent) {
      final merged = _mergeAndSortDescendants(
        rootId: target.id,
        sources: [targetCtx.descendants],
      );
      return ResolvedThread(
        root: target,
        target: target,
        context: ThreadContext(
          ancestors: const [],
          descendants: merged.items,
          nextCursor: targetCtx.nextCursor,
        ),
      );
    }

    // Collect every discovered ancestor/intermediate status so nothing is lost.
    final collectedIntermediates = <FriendicaStatus>[
      ...targetCtx.ancestors,
      target,
      ...targetCtx.descendants,
    ];

    FriendicaStatus top = targetCtx.ancestors.isNotEmpty
        ? _pickTopMostAncestor(targetCtx.ancestors)
        : target;

    // Walk further up if the highest returned ancestor still points to a parent
    // (e.g. deeply nested threads or servers that truncate `ancestors`).
    final visitedRootIds = <String>{top.id};
    for (var hop = 0; hop < 5; hop++) {
      final parentId = top.inReplyToId;
      if (parentId == null || parentId.isEmpty || visitedRootIds.contains(parentId)) {
        break;
      }

      FriendicaStatus? higher;
      if (top.id != target.id) {
        try {
          final parentCtx = await getStatusContext(
            top.id,
            limit: pageLimit,
            showAll: showAll,
          );
          if (parentCtx.ancestors.isNotEmpty) {
            collectedIntermediates.addAll(parentCtx.ancestors);
            final candidate = _pickTopMostAncestor(parentCtx.ancestors);
            if (!visitedRootIds.contains(candidate.id)) {
              higher = candidate;
            }
          }
        } catch (_) {}
      }

      if (higher == null) {
        try {
          final fetchedParent = await getStatus(parentId);
          if (!visitedRootIds.contains(fetchedParent.id)) {
            collectedIntermediates.add(fetchedParent);
            higher = fetchedParent;
          }
        } catch (_) {
          // Parent may be deleted or unavailable on this server -> stop here.
          break;
        }
      }

      if (higher == null) break;
      visitedRootIds.add(higher.id);
      top = higher;
    }

    // If we couldn't climb above `target`, keep `target` as focal root.
    if (top.id == target.id) {
      final merged = _mergeAndSortDescendants(
        rootId: target.id,
        sources: [targetCtx.descendants],
      );
      return ResolvedThread(
        root: target,
        target: target,
        context: ThreadContext(
          ancestors: ThreadContext.deduplicateDescendants(
            rootStatusId: target.id,
            descendants: targetCtx.ancestors,
          ).items,
          descendants: merged.items,
          nextCursor: targetCtx.nextCursor,
        ),
      );
    }

    // Fetch fresh root status and the full thread context anchored on `top` in parallel.
    final results = await Future.wait<dynamic>([
      getStatus(top.id).catchError((_) => top),
      getFullStatusContext(
        top.id,
        showAll: showAll,
        pageLimit: pageLimit,
        maxPages: maxPages,
      ),
    ]);
    final freshRoot = results[0] as FriendicaStatus;
    final rootCtx = results[1] as ThreadContext;

    // Merge root's full descendants with target + intermediate chain so the
    // triggering comment is guaranteed to exist even if filtered out of rootCtx,
    // while deduplicating forum/user reblog wrappers (`ANNOUNCE`).
    final merged = _mergeAndSortDescendants(
      rootId: freshRoot.id,
      sources: [
        rootCtx.descendants,
        collectedIntermediates,
        [target],
      ],
    );

    final canonicalTargetId = merged.aliases[target.id] ?? target.id;
    final resolvedTarget = merged.items.firstWhere(
      (s) => s.id == canonicalTargetId,
      orElse: () => target,
    );

    return ResolvedThread(
      root: freshRoot,
      target: resolvedTarget,
      context: ThreadContext(
        ancestors: ThreadContext.deduplicateDescendants(
          rootStatusId: freshRoot.id,
          descendants: rootCtx.ancestors,
        ).items,
        descendants: merged.items,
        nextCursor: rootCtx.nextCursor,
      ),
    );
  }

  static FriendicaStatus _pickTopMostAncestor(List<FriendicaStatus> ancestors) {
    final ids = {for (final a in ancestors) a.id};
    for (final a in ancestors) {
      if (a.inReplyToId == null || a.inReplyToId!.isEmpty) return a;
    }
    for (final a in ancestors) {
      if (!ids.contains(a.inReplyToId)) return a;
    }
    return ancestors.first;
  }

  static ({List<FriendicaStatus> items, Map<String, String> aliases})
      _mergeAndSortDescendants({
    required String rootId,
    required List<List<FriendicaStatus>> sources,
  }) {
    final byId = <String, FriendicaStatus>{};
    for (final list in sources) {
      for (final s in list) {
        if (s.id.isEmpty || s.id == rootId) continue;
        byId[s.id] = s;
      }
    }
    final dedup = ThreadContext.deduplicateDescendants(
      rootStatusId: rootId,
      descendants: byId.values,
    );
    final merged = dedup.items.toList()
      ..sort((a, b) {
        final cmp = a.createdAt.compareTo(b.createdAt);
        if (cmp != 0) return cmp;
        final aNum = int.tryParse(a.id);
        final bNum = int.tryParse(b.id);
        if (aNum != null && bNum != null) return aNum.compareTo(bNum);
        return a.id.compareTo(b.id);
      });
    return (items: merged, aliases: dedup.aliases);
  }

  Future<FriendicaStatus> toggleFavourite(String statusId, {required bool favourite}) async {
    final action = favourite ? 'favourite' : 'unfavourite';
    final data = await _postJson('/api/v1/statuses/$statusId/$action');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  /// Native Friendica Dislike endpoint (`/api/friendica/statuses/:id/dislike|undislike`).
  Future<FriendicaStatus> toggleDislike(String statusId, {required bool dislike}) async {
    final action = dislike ? 'dislike' : 'undislike';
    final data = await _postJson('/api/friendica/statuses/$statusId/$action');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<FriendicaStatus> toggleReblog(String statusId, {required bool reblog}) async {
    final action = reblog ? 'reblog' : 'unreblog';
    final data = await _postJson('/api/v1/statuses/$statusId/$action');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<FriendicaStatus> toggleBookmark(String statusId, {required bool bookmark}) async {
    final action = bookmark ? 'bookmark' : 'unbookmark';
    final data = await _postJson('/api/v1/statuses/$statusId/$action');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<void> deleteStatus(String statusId) async {
    await _deleteJson('/api/v1/statuses/$statusId');
  }

  Future<FriendicaStatus> togglePin(String statusId, {required bool pin}) async {
    final data = await _postJson('/api/v1/statuses/$statusId/${pin ? "pin" : "unpin"}');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<FriendicaStatus> toggleMuteConversation(String statusId, {required bool mute}) async {
    final data = await _postJson('/api/v1/statuses/$statusId/${mute ? "mute" : "unmute"}');
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  Future<({String text, String spoilerText})> getStatusSource(String statusId) async {
    final data = await _getJson('/api/v1/statuses/$statusId/source') as Map<String, dynamic>;
    return (
      text: data['text']?.toString() ?? '',
      spoilerText: data['spoiler_text']?.toString() ?? '',
    );
  }

  /// Extracts all `http(s)` URLs from `<a href="...">` attributes in rendered HTML
  /// so truncated link stubs returned by Friendica's `/api/v1/statuses/:id/source`
  /// can be restored accurately to their full URLs.
  static List<String> extractHtmlLinkUrls(String html) {
    if (html.isEmpty) return const [];
    final out = <String>[];
    final seen = <String>{};
    final re = RegExp(
      r'''<a\b[^>]*\bhref\s*=\s*["'](https?://[^"'\s]+)["']''',
      caseSensitive: false,
    );
    for (final m in re.allMatches(html)) {
      final raw = m.group(1)?.replaceAll('&amp;', '&').trim() ?? '';
      if (raw.isNotEmpty && seen.add(raw)) {
        out.add(raw);
      }
    }
    return out;
  }

  /// Cleans duplicate/truncated link lines produced by Friendica's
  /// `StatusSource::createFromUriId()` (which runs `Post\Media::addHTMLLinkToBody()`
  /// followed by `BBCode::toPlaintext()`, turning shortened `[url=...]` links into
  /// truncated `domain/path...` stubs while appending the full URL at the end).
  ///
  /// On Mastodon or clean plain-text posts without truncated stubs, returns [rawText]
  /// unchanged.
  static String cleanStatusSourceText(
    String rawText, {
    Iterable<String> knownUrls = const [],
  }) {
    if (rawText.isEmpty) return rawText;
    final text = rawText.replaceAll('\r\n', '\n');

    final fullUrlRe = RegExp(r'https?://[^\s<>()]+', caseSensitive: false);
    final candidateUrls = <String>[];
    final seenCandidates = <String>{};

    void addCandidate(String raw) {
      var u = raw.trim();
      while (u.isNotEmpty && '.,;:!?)]}'.contains(u[u.length - 1])) {
        u = u.substring(0, u.length - 1);
      }
      if (u.startsWith('http://') || u.startsWith('https://')) {
        if (seenCandidates.add(u)) candidateUrls.add(u);
      }
    }

    for (final m in fullUrlRe.allMatches(text)) {
      addCandidate(m.group(0)!);
    }
    for (final u in knownUrls) {
      addCandidate(u);
    }
    if (candidateUrls.isEmpty) return text;

    String? resolveStub(String rawToken) {
      final token = rawToken.trim();
      String prefix;
      if (token.endsWith('...')) {
        prefix = token.substring(0, token.length - 3);
      } else if (token.endsWith('…')) {
        prefix = token.substring(0, token.length - 1);
      } else {
        return null;
      }
      if (prefix.length < 10 || !prefix.contains('.') || !prefix.contains('/')) {
        return null;
      }
      final prefixNoScheme = prefix
          .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
          .replaceFirst(RegExp(r'^www\.', caseSensitive: false), '')
          .toLowerCase();
      if (prefixNoScheme.length < 8) return null;

      for (final full in candidateUrls) {
        final fullNoScheme = full
            .replaceFirst(RegExp(r'^https?://', caseSensitive: false), '')
            .replaceFirst(RegExp(r'^www\.', caseSensitive: false), '')
            .toLowerCase();
        if (fullNoScheme.startsWith(prefixNoScheme) &&
            fullNoScheme.length > prefixNoScheme.length) {
          return full;
        }
      }
      return null;
    }

    final stubTokenRe = RegExp(
      r'(?:https?://)?[A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+/[^\s<>()]*?(?:\.{3}|…)',
    );

    final lines = text.split('\n');
    final restoredUrls = <String>{};
    final outLines = <String>[];
    bool changed = false;

    for (final line in lines) {
      final trimmed = line.trim();

      // Case 1: Standalone truncated URL line (e.g. `github.com/Raroun/rarounic/com...`)
      final standaloneMatch = resolveStub(trimmed);
      if (standaloneMatch != null && !trimmed.contains(' ')) {
        changed = true;
        if (restoredUrls.add(standaloneMatch)) {
          outLines.add(standaloneMatch);
        }
        // Else drop duplicate truncated stub line
        continue;
      }

      // Case 2: Standalone full URL line that was already restored from an earlier stub
      // (Friendica's `Post\Media::addHTMLLinkToBody()` appends it at the bottom)
      if (!trimmed.contains(' ') && restoredUrls.contains(trimmed)) {
        changed = true;
        continue;
      }

      // Case 3: Inline truncated URL token inside a sentence/paragraph
      var replacedLine = line;
      if (trimmed.contains('...') || trimmed.contains('…')) {
        replacedLine = line.replaceAllMapped(stubTokenRe, (m) {
          final raw = m.group(0)!;
          final resolved = resolveStub(raw);
          if (resolved != null) {
            changed = true;
            restoredUrls.add(resolved);
            return resolved;
          }
          return raw;
        });
      }
      outLines.add(replacedLine);
    }

    if (!changed) return text;

    // Collapse runs of 3+ blank lines created by removing duplicate standalone link lines
    final collapsed = outLines
        .join('\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trimRight();
    return collapsed;
  }

  Future<FriendicaStatus> editStatus({
    required String statusId,
    required String body,
    String title = '',
    String spoilerText = '',
    bool sensitive = false,
    List<String> mediaIds = const [],
    List<Map<String, String>> mediaAttributes = const [],
    PollDraft? poll,
  }) async {
    final data = await _putJson(
      '/api/v1/statuses/$statusId',
      data: {
        'status': body,
        'spoiler_text': spoilerText,
        'sensitive': sensitive,
        'media_ids': mediaIds,
        if (mediaAttributes.isNotEmpty) 'media_attributes': mediaAttributes,
        // Friendica `develop` & Mastodon remove an existing poll if `poll` is
        // omitted on PUT — preserve/send it explicitly whenever present.
        if (poll != null) 'poll': poll.toApiJson(),
        'friendica': {'title': title},
      },
    );
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  /// Fetches the current state of a poll (`GET /api/v1/polls/:id`).
  Future<PollData> getPoll(String pollId) async {
    final data = await _getJson('/api/v1/polls/$pollId');
    return PollData.fromJson(data as Map<String, dynamic>);
  }

  /// Submits one or more option indices (`0`-based) for a poll
  /// (`POST /api/v1/polls/:id/votes`). Supported on Friendica `develop` and Mastodon.
  Future<PollData> votePoll(String pollId, List<int> choices) async {
    final data = await _postJson(
      '/api/v1/polls/$pollId/votes',
      data: {'choices': choices},
    );
    return PollData.fromJson(data as Map<String, dynamic>);
  }

  Future<List<FriendicaAccount>> getFavouritedBy(String statusId) async {
    final data = await _getJson('/api/v1/statuses/$statusId/favourited_by');
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<List<FriendicaAccount>> getDislikedBy(String statusId) async {
    final data = await _getJson('/api/friendica/statuses/$statusId/disliked_by');
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<List<FriendicaAccount>> getRebloggedBy(String statusId) async {
    final data = await _getJson('/api/v1/statuses/$statusId/reblogged_by');
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().map(FriendicaAccount.fromJson).toList();
  }

  Future<List<String>> getFollowedTags() async {
    final data = await _getJson('/api/v1/followed_tags');
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map((t) => t['name']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
  }

  Future<void> followTag(String tag) async {
    await _postJson('/api/v1/tags/${Uri.encodeComponent(tag.replaceFirst('#', ''))}/follow');
  }

  Future<void> unfollowTag(String tag) async {
    await _postJson('/api/v1/tags/${Uri.encodeComponent(tag.replaceFirst('#', ''))}/unfollow');
  }

  Future<List<Map<String, dynamic>>> getScheduledStatuses() async {
    final data = await _getJson('/api/v1/scheduled_statuses');
    if (data is! List) return const [];
    return data.whereType<Map<String, dynamic>>().toList();
  }

  Future<void> deleteScheduledStatus(String id) async {
    await _deleteJson('/api/v1/scheduled_statuses/$id');
  }

  /// Personal stream: statuses from notifications of type mention/status (personal interactions).
  Future<PageResult<FriendicaStatus>> getPersonalTimeline({String? maxId, int limit = 25}) async {
    final notifs = await getNotifications(limit: limit, includeAll: true, maxId: maxId);
    final seen = <String>{};
    final items = <FriendicaStatus>[];
    for (final n in notifs) {
      if (n.status != null && seen.add(n.status!.id)) {
        items.add(n.status!);
      }
    }
    final next = notifs.isNotEmpty ? notifs.last.id : null;
    return PageResult(items: items, nextCursor: next);
  }

  /// Native Friendica activity verb (`attendyes`, `attendno`, `attendmaybe`, `unattend*`, etc.).
  Future<void> sendActivityVerb(String statusId, String verb) async {
    await _postJson('/api/friendica/activity/$verb', data: {'id': statusId});
  }

  // ---------------------------------------------------------------------------
  // Posting & Media (Hybrid Mastodon + Native 4-Way ACL!)
  // ---------------------------------------------------------------------------

  Future<MediaAttachment> uploadMedia(File file, {String description = ''}) async {
    final formData = FormData.fromMap({
      'file': await MultipartFile.fromFile(file.path, filename: file.uri.pathSegments.last),
      if (description.isNotEmpty) 'description': description,
    });
    final data = await _postJson('/api/v1/media', data: formData);
    return MediaAttachment.fromJson(data as Map<String, dynamic>);
  }

  /// Publishes a status or reply.
  ///
  /// - Uses `POST /api/statuses/update` automatically when full 4-way Friendica ACL
  ///   (multiple circles, specific contacts, or deny lists) is configured.
  /// - Uses `POST /api/v1/statuses` otherwise, passing explicit `friendica[title]`
  ///   separately from `spoiler_text`, plus `quote_id` and `scheduled_at`.
  Future<FriendicaStatus?> publishStatus({
    required String body,
    String title = '',
    String spoilerText = '',
    String visibility = 'public',
    bool sensitive = false,
    String? inReplyToId,
    String? quoteId,
    String? scheduledAtIso,
    List<String> mediaIds = const [],
    List<int> allowGids = const [],
    List<int> allowCids = const [],
    List<int> denyGids = const [],
    List<int> denyCids = const [],
    PollDraft? poll,
  }) async {
    final needsFourWayAcl =
        allowCids.isNotEmpty || denyCids.isNotEmpty || denyGids.isNotEmpty || allowGids.length > 1;

    if (needsFourWayAcl &&
        poll == null &&
        quoteId == null &&
        (scheduledAtIso == null || scheduledAtIso.isEmpty)) {
      final payload = <String, dynamic>{
        'status': body,
        'title': title,
        'source': 'Rarounic',
        if (inReplyToId != null && inReplyToId.isNotEmpty) 'in_reply_to_status_id': inReplyToId,
        if (mediaIds.isNotEmpty) 'media_ids': mediaIds.join(','),
        'circle_allow': _formatAcl(allowGids),
        'contact_allow': _formatAcl(allowCids),
        'circle_deny': _formatAcl(denyGids),
        'contact_deny': _formatAcl(denyCids),
      };
      final data = await _postJson(
        '/api/statuses/update.json',
        data: payload,
        query: const {'source': 'Rarounic'},
      );
      if (data is Map<String, dynamic> && data['id'] != null) {
        return getStatus(data['id'].toString());
      }
      return null;
    }

    final effectiveVisibility =
        allowGids.length == 1 ? allowGids.first.toString() : visibility;

    final payload = <String, dynamic>{
      'status': body,
      'source': 'Rarounic',
      'visibility': effectiveVisibility,
      'sensitive': sensitive,
      'spoiler_text': spoilerText,
      // Explicitly pass friendica.title (even empty string) so Friendica never
      // conflates spoiler_text with title.
      'friendica': {'title': title},
      if (inReplyToId != null && inReplyToId.isNotEmpty) 'in_reply_to_id': inReplyToId,
      if (quoteId != null && quoteId.isNotEmpty) 'quote_id': quoteId,
      if (scheduledAtIso != null && scheduledAtIso.isNotEmpty) 'scheduled_at': scheduledAtIso,
      if (mediaIds.isNotEmpty && poll == null) 'media_ids': mediaIds,
      if (poll != null) 'poll': poll.toApiJson(),
    };

    // Also pass `source=Rarounic` as a query parameter because Friendica's
    // `BasicAuth::getCurrentApplicationToken()` reads `$_REQUEST['source']`
    // (which ignores JSON request bodies).
    final data = await _postJson(
      '/api/v1/statuses',
      data: payload,
      query: const {'source': 'Rarounic'},
    );
    if (scheduledAtIso != null && scheduledAtIso.isNotEmpty) {
      return null; // Returns ScheduledStatus instead of Status
    }
    return FriendicaStatus.fromJson(data as Map<String, dynamic>);
  }

  static String _formatAcl(List<int> ids) => ids.map((id) => '<$id>').join();

  // ---------------------------------------------------------------------------
  // Circles, Channels & Forums
  // ---------------------------------------------------------------------------

  Future<List<FriendicaList>> getLists() async {
    final data = await _getJson('/api/v1/lists');
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaList.fromJson)
        .toList();
  }

  /// Loads all Friendica circles with their real members.
  ///
  /// Note: Friendica's `/api/friendica/circle_show` calls `Contact\Circle::getById()`,
  /// which uses `DI::userSession()->getLocalUserId()` instead of `BaseApi::getCurrentUserID()`,
  /// returning empty `user: []` arrays for OAuth Bearer sessions. Whenever `circle_show`
  /// returns empty members (or fails), we automatically hydrate each circle via
  /// `/api/v1/lists/:gid/accounts?limit=0`, which properly uses `self::getCurrentUserID()`.
  Future<List<FriendicaCircle>> getCirclesWithMembers() async {
    List<FriendicaCircle> circles = const [];
    try {
      final data = await _getJson('/api/friendica/circle_show');
      if (data is List) {
        circles = data
            .whereType<Map<String, dynamic>>()
            .map(FriendicaCircle.fromJson)
            .toList();
      }
    } catch (_) {}

    // Fallback to /api/v1/lists if circle_show returned nothing
    if (circles.isEmpty) {
      final lists = await getLists();
      circles = lists
          .where((l) => l.kind == FriendicaListKind.circle)
          .map((l) => FriendicaCircle(gid: int.tryParse(l.id) ?? 0, name: l.title))
          .where((c) => c.gid > 0)
          .toList();
    }

    // Hydrate any circle whose members came back empty via `/api/v1/lists/:gid/accounts?limit=0`
    final hydrated = await Future.wait(
      circles.map((c) async {
        if (c.members.isNotEmpty || c.gid <= 0) return c;
        try {
          final accountsData = await _getJson(
            '/api/v1/lists/${c.gid}/accounts',
            query: {'limit': 0},
          );
          if (accountsData is List && accountsData.isNotEmpty) {
            final members = accountsData
                .whereType<Map<String, dynamic>>()
                .map((m) {
                  final acc = FriendicaAccount.fromJson(m);
                  return CircleContact(
                    cid: int.tryParse(acc.id) ?? 0,
                    name: acc.effectiveName,
                    screenName: acc.acct.isNotEmpty ? acc.acct : acc.username,
                    avatarUrl: acc.avatar,
                    profileUrl: acc.url,
                  );
                })
                .toList();
            return FriendicaCircle(gid: c.gid, name: c.name, members: members);
          }
        } catch (_) {}
        return c;
      }),
    );

    return hydrated;
  }

  Future<void> createCircle(String name) async {
    await _postJson('/api/v1/lists', data: {'title': name});
  }

  Future<void> renameCircle(String circleId, String newName) async {
    await _putJson('/api/v1/lists/$circleId', data: {'title': newName});
  }

  Future<void> deleteCircle(String circleId) async {
    await _deleteJson('/api/v1/lists/$circleId');
  }

  Future<void> addAccountsToCircle(String circleId, List<String> accountIds) async {
    if (accountIds.isEmpty) return;
    await _postJson('/api/v1/lists/$circleId/accounts', data: {'account_ids': accountIds});
  }

  Future<void> removeAccountsFromCircle(String circleId, List<String> accountIds) async {
    if (accountIds.isEmpty) return;
    await _deleteJson('/api/v1/lists/$circleId/accounts', data: {'account_ids': accountIds});
  }

  /// Fetches all followed accounts for [accountId], paginating via Link headers.
  Future<List<FriendicaAccount>> getAllFollowing(
    String accountId, {
    int maxPages = 15,
  }) async {
    if (accountId.isEmpty) return const [];
    final result = <FriendicaAccount>[];
    final seen = <String>{};
    String? maxId;
    for (int page = 0; page < maxPages; page++) {
      final resp = await _getRaw(
        '/api/v1/accounts/$accountId/following',
        query: {
          'limit': 80,
          'max_id': ?maxId,
        },
      );
      final raw = resp.data;
      if (raw is! List || raw.isEmpty) break;
      int added = 0;
      for (final item in raw.whereType<Map<String, dynamic>>()) {
        final acc = FriendicaAccount.fromJson(item);
        if (acc.id.isNotEmpty && seen.add(acc.id)) {
          result.add(acc);
          added++;
        }
      }
      final paging = LinkHeaderPagination.parse(resp.headers.value('link'));
      if (paging.nextMaxId == null || paging.nextMaxId == maxId || added == 0) {
        break;
      }
      maxId = paging.nextMaxId;
    }
    return result;
  }

  // ---------------------------------------------------------------------------
  // Direct Messages (Native Friendica Private Messages)
  // ---------------------------------------------------------------------------

  Future<List<FriendicaDirectMessage>> getDirectMessages({
    int count = 35,
    int page = 1,
    int? sinceId,
    int? maxId,
  }) async {
    final query = <String, dynamic>{
      'count': count,
      'getText': 'html',
    };
    if (sinceId != null && sinceId > 0) {
      query['since_id'] = sinceId;
    } else if (maxId != null && maxId > 0) {
      query['max_id'] = maxId;
    } else {
      query['page'] = page;
    }
    final data = await _getJson('/api/direct_messages/all', query: query);
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaDirectMessage.fromJson)
        .toList();
  }

  Future<List<FriendicaDirectMessage>> getDirectMessageConversation(
    String parentUri, {
    int count = 30,
    int? maxId,
    int? sinceId,
  }) async {
    final query = <String, dynamic>{
      'uri': parentUri,
      'count': count,
      'getText': 'html',
    };
    if (sinceId != null && sinceId > 0) {
      query['since_id'] = sinceId;
    }
    if (maxId != null && maxId > 0) {
      query['max_id'] = maxId;
    }
    final data = await _getJson('/api/direct_messages/conversation', query: query);
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaDirectMessage.fromJson)
        .toList();
  }

  Future<List<FriendicaDirectMessage>> searchDirectMessages(String query) async {
    final data = await _getJson(
      '/api/friendica/direct_messages_search',
      query: {'searchstring': query, 'getText': 'html'},
    );
    if (data is Map<String, dynamic> && data['search_results'] is List) {
      return (data['search_results'] as List<dynamic>)
          .whereType<Map<String, dynamic>>()
          .map(FriendicaDirectMessage.fromJson)
          .toList();
    }
    return const [];
  }

  /// Sends a Direct Message and returns the created message returned by
  /// Friendica's `/api/direct_messages/new` endpoint (so callers can insert it
  /// directly into cache without re-fetching the entire inbox/thread).
  Future<FriendicaDirectMessage?> sendDirectMessage({
    required int recipientUserId,
    required String text,
    String title = '',
    int? replyToId,
  }) async {
    final data = await _postJson(
      '/api/direct_messages/new',
      data: {
        'user_id': recipientUserId,
        'text': text,
        'getText': 'html',
        if (title.isNotEmpty) 'title': title,
        'replyto': ?replyToId,
      },
    );
    return parseSingleDirectMessage(data);
  }

  /// Parses a single `FriendicaDirectMessage` JSON payload returned by
  /// `/api/direct_messages/new` (either top-level map or wrapped under `direct_message`).
  static FriendicaDirectMessage? parseSingleDirectMessage(dynamic data) {
    if (data is! Map) return null;
    final map = Map<String, dynamic>.from(data);
    final inner = map['direct_message'] is Map
        ? Map<String, dynamic>.from(map['direct_message'] as Map)
        : map;
    if (inner['error'] != null) return null;
    final parsed = FriendicaDirectMessage.fromJson(inner);
    return parsed.id > 0 ? parsed : null;
  }

  /// Counts unread incoming Direct Messages using the received-only
  /// `/api/direct_messages` endpoint with a small page size (`count: 20`).
  Future<int> getUnreadDirectMessageCount() async {
    final data = await _getJson(
      '/api/direct_messages',
      query: {'count': 20, 'page': 1},
    );
    return countUnseenDirectMessages(data);
  }

  /// Counts unseen items from `/api/direct_messages` JSON.
  static int countUnseenDirectMessages(dynamic data) {
    if (data is! List) return 0;
    int unseen = 0;
    for (final item in data.whereType<Map<String, dynamic>>()) {
      final rawSeen = item['friendica_seen'];
      final seen = rawSeen == true || rawSeen == 1 || rawSeen == '1';
      if (!seen) unseen++;
    }
    return unseen;
  }

  Future<void> markDirectMessageSeen(int messageId) async {
    await _postJson('/api/friendica/direct_messages_setseen', data: {'id': messageId});
  }

  Future<void> deleteDirectMessage(int messageId) async {
    await _postJson(
      '/api/direct_messages/destroy',
      data: {'id': messageId, 'friendica_verbose': true},
    );
  }

  // ---------------------------------------------------------------------------
  // Events & Calendar
  // ---------------------------------------------------------------------------

  Future<List<FriendicaEvent>> getEvents({int count = 100}) async {
    final data = await _getJson('/api/friendica/events', query: {'count': count});
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaEvent.fromJson)
        .toList();
  }

  Future<void> createEvent({
    required String name,
    required DateTime startTime,
    DateTime? endTime,
    String desc = '',
    String place = '',
    bool publish = true,
  }) async {
    await _postJson(
      '/api/friendica/event_create',
      data: {
        'name': name,
        'start_time': startTime.toUtc().toIso8601String(),
        if (endTime != null) 'end_time': endTime.toUtc().toIso8601String(),
        if (desc.isNotEmpty) 'desc': desc,
        if (place.isNotEmpty) 'place': place,
        'publish': publish ? 1 : 0,
      },
    );
  }

  Future<void> deleteEvent(int eventId) async {
    await _postJson('/api/friendica/event_delete', data: {'id': eventId});
  }

  /// Resolves a calendar event's `uri` (from `/api/friendica/events`) into its
  /// linked Friendica status `uri-id` so native RSVP actions (`attendyes`,
  /// `attendmaybe`, `attendno`) can be performed directly from the Calendar.
  /// Returns `null` for private calendar-only entries with no associated post.
  Future<String?> resolveEventStatusId(String eventUri) async {
    final uri = eventUri.trim();
    if (uri.isEmpty) return null;
    try {
      final data = await _getJson(
        '/api/v2/search',
        query: {'q': uri, 'type': 'statuses', 'limit': 1},
      );
      if (data is Map<String, dynamic>) {
        final statuses = data['statuses'];
        if (statuses is List && statuses.isNotEmpty) {
          final first = statuses.first;
          if (first is Map) {
            final id = first['id']?.toString().trim() ?? '';
            if (id.isNotEmpty) return id;
          }
        }
      }
    } catch (_) {}
    return null;
  }

  /// Fetches the current Friendica event attendance lists (`attendyes`,
  /// `attendmaybe`, `attendno`) for a status `uri-id` via `/api/statuses/show`.
  Future<EventAttendance?> getEventAttendance(String statusId) async {
    final id = statusId.trim();
    if (id.isEmpty) return null;
    final data = await _getJson(
      '/api/statuses/show',
      query: {'id': id},
    );
    if (data is! Map) return null;
    return EventAttendance.fromTwitterStatusJson(
      Map<String, dynamic>.from(data),
      fallbackStatusId: id,
    );
  }

  /// Submits or clears a Friendica event RSVP (`attendyes` / `attendmaybe` /
  /// `attendno` or `unattend*`) and parses the updated attendance state returned
  /// directly by Friendica's `/api/friendica/activity/<verb>` endpoint.
  Future<EventAttendance?> respondToEvent(
    String statusId, {
    required EventRsvpChoice choice,
    bool remove = false,
  }) async {
    final verb = switch (choice) {
      EventRsvpChoice.yes => remove ? 'unattendyes' : 'attendyes',
      EventRsvpChoice.maybe => remove ? 'unattendmaybe' : 'attendmaybe',
      EventRsvpChoice.no => remove ? 'unattendno' : 'attendno',
    };
    final data = await _postJson(
      '/api/friendica/activity/$verb',
      data: {'id': statusId},
    );
    if (data is Map) {
      return EventAttendance.fromTwitterStatusJson(
        Map<String, dynamic>.from(data),
        fallbackStatusId: statusId,
      );
    }
    return getEventAttendance(statusId);
  }

  // ---------------------------------------------------------------------------
  // Photo Albums
  // ---------------------------------------------------------------------------

  Future<List<FriendicaPhotoAlbum>> getPhotoAlbums() async {
    final data = await _getJson('/api/friendica/photoalbums');
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaPhotoAlbum.fromJson)
        .toList();
  }

  Future<List<FriendicaPhoto>> getPhotoAlbumPhotos(
    String albumName, {
    int limit = 50,
    int offset = 0,
    bool latestFirst = true,
  }) async {
    final data = await _getJson(
      '/api/friendica/photoalbum',
      query: {
        'album': albumName,
        'limit': limit,
        'offset': offset,
        'latest_first': latestFirst,
      },
    );
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaPhoto.fromJson)
        .toList();
  }

  /// Uploads a photo into [album] via `POST /api/friendica/photo/create`
  /// using multipart `$_FILES['media']` as required by Friendica's `Photo\Create.php`.
  Future<FriendicaPhoto?> uploadPhotoToAlbum({
    required File file,
    required String album,
    String description = '',
    List<int> allowGids = const [],
    List<int> denyGids = const [],
    List<int> allowCids = const [],
    List<int> denyCids = const [],
  }) async {
    final form = FormData.fromMap({
      'album': album,
      'media': await MultipartFile.fromFile(
        file.path,
        filename: file.uri.pathSegments.last,
      ),
      if (description.isNotEmpty) 'desc': description,
      if (allowGids.isNotEmpty) 'allow_gid': _formatAcl(allowGids),
      if (denyGids.isNotEmpty) 'deny_gid': _formatAcl(denyGids),
      if (allowCids.isNotEmpty) 'allow_cid': _formatAcl(allowCids),
      if (denyCids.isNotEmpty) 'deny_cid': _formatAcl(denyCids),
    });
    final data = await _postJson('/api/friendica/photo/create', data: form);
    if (data is Map<String, dynamic>) {
      final photoMap = data['photo'] is Map<String, dynamic>
          ? data['photo'] as Map<String, dynamic>
          : data;
      if (photoMap['id'] != null) {
        return FriendicaPhoto.fromJson(photoMap);
      }
    }
    return null;
  }

  /// Fetches full photo details including `scales`, ACL fields,
  /// `friendica_activities` (likes/dislikes), `friendica_comments`, and `rights_mismatch`.
  Future<FriendicaPhotoDetail?> getPhotoDetail(String photoId) async {
    final data = await _getJson('/api/friendica/photo', query: {'photo_id': photoId});
    if (data is! Map<String, dynamic>) return null;
    final photoMap = data['photo'] is Map<String, dynamic>
        ? data['photo'] as Map<String, dynamic>
        : data;
    if (photoMap['id'] == null) return null;

    final photo = FriendicaPhoto.fromJson(photoMap);
    final acts = photoMap['friendica_activities'];
    int likes = 0;
    int dislikes = 0;
    if (acts is Map<String, dynamic>) {
      if (acts['like'] is List) likes = (acts['like'] as List).length;
      if (acts['dislike'] is List) dislikes = (acts['dislike'] as List).length;
    }

    final rawComments = photoMap['friendica_comments'];
    final excerpts = <({String id, String author, String text, String createdAt})>[];
    if (rawComments is List) {
      for (final c in rawComments.whereType<Map<String, dynamic>>()) {
        final user = c['user'] as Map<String, dynamic>? ?? const {};
        excerpts.add((
          id: c['id']?.toString() ?? '',
          author: user['name']?.toString() ?? user['screen_name']?.toString() ?? '',
          text: c['text']?.toString() ?? '',
          createdAt: c['created_at']?.toString() ?? '',
        ));
      }
    }

    return FriendicaPhotoDetail(
      photo: photo,
      rightsMismatch: photoMap['rights_mismatch'] == true,
      likesCount: likes,
      dislikesCount: dislikes,
      commentsCount: excerpts.length,
      commentExcerpts: excerpts,
    );
  }

  /// Updates photo metadata, moves it to [newAlbum], and/or updates its Friendica ACL.
  Future<void> updatePhoto({
    required String photoId,
    required String album,
    String? newAlbum,
    String? description,
    List<int>? allowGids,
    List<int>? denyGids,
    List<int>? allowCids,
    List<int>? denyCids,
  }) async {
    await _postJson(
      '/api/friendica/photo/update',
      data: {
        'photo_id': photoId,
        'album': album,
        'album_new': ?newAlbum,
        'desc': ?description,
        if (allowGids != null) 'allow_gid': _formatAcl(allowGids),
        if (denyGids != null) 'deny_gid': _formatAcl(denyGids),
        if (allowCids != null) 'allow_cid': _formatAcl(allowCids),
        if (denyCids != null) 'deny_cid': _formatAcl(denyCids),
      },
    );
  }

  /// Downloads raw bytes from [url] using the active session Authorization header.
  Future<Uint8List> downloadBytes(String url) async {
    try {
      final resp = await _dio.get<List<int>>(
        url,
        options: Options(responseType: ResponseType.bytes),
      );
      return Uint8List.fromList(resp.data ?? const []);
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  /// Fetches the leading bytes (default 128 KB) of an image using an HTTP
  /// `Range` header so EXIF camera metadata can be parsed quickly without
  /// downloading multi-megabyte originals. Never forwards our Authorization
  /// header to third-party hosts, and falls back transparently if `Range` is rejected.
  Future<Uint8List?> downloadImageHeaderBytes(
    String url, {
    int maxBytes = 131072,
  }) async {
    final uri = Uri.tryParse(url);
    final baseUri = Uri.tryParse(_dio.options.baseUrl);
    final sameHost = uri != null &&
        baseUri != null &&
        uri.host.isNotEmpty &&
        uri.host.toLowerCase() == baseUri.host.toLowerCase();

    final client = sameHost
        ? _dio
        : Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 12),
              receiveTimeout: const Duration(seconds: 15),
              headers: {'User-Agent': 'Rarounic/0.9.1'},
            ),
          );

    try {
      final resp = await client.get<List<int>>(
        url,
        options: Options(
          responseType: ResponseType.bytes,
          headers: {'Range': 'bytes=0-${maxBytes - 1}'},
          validateStatus: (s) => s != null && (s == 200 || s == 206),
        ),
      );
      final data = resp.data;
      if (data != null && data.isNotEmpty) return Uint8List.fromList(data);
    } catch (_) {
      // Some servers (or files smaller than maxBytes) reject Range with 416/400 -> retry plain GET
      try {
        final resp = await client.get<List<int>>(
          url,
          options: Options(
            responseType: ResponseType.bytes,
            validateStatus: (s) => s != null && s == 200,
          ),
        );
        final data = resp.data;
        if (data != null && data.isNotEmpty) return Uint8List.fromList(data);
      } catch (_) {}
    } finally {
      if (!sameHost) client.close();
    }
    return null;
  }

  Future<void> deletePhoto(String photoId) async {
    await _postJson('/api/friendica/photo/delete', data: {'photo_id': photoId});
  }

  Future<void> renamePhotoAlbum(String album, String newName) async {
    await _postJson('/api/friendica/photoalbum/update', data: {
      'album': album,
      'album_new': newName,
    });
  }

  Future<void> deletePhotoAlbum(String album) async {
    await _postJson('/api/friendica/photoalbum/delete', data: {'album': album});
  }

  // ---------------------------------------------------------------------------
  // Notifications & Follow Requests (incl. Friendica `ignore`)
  // ---------------------------------------------------------------------------

  Future<List<FriendicaNotification>> getNotifications({
    int limit = 30,
    bool includeAll = true,
    String? maxId,
  }) async {
    final data = await _getJson(
      '/api/v1/notifications',
      query: {
        'limit': limit,
        'include_all': includeAll,
        if (maxId != null && maxId.isNotEmpty) 'max_id': maxId,
      },
    );
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaNotification.fromJson)
        .toList();
  }

  /// Counts genuinely **unread** notifications in sync with `NotificationsView`:
  /// - On **Friendica**: takes the deduplicated union of undismissed
  ///   `/api/v1/notifications?include_all=false` (which includes Likes/Reblogs
  ///   even when Friendica's legacy web bell omits them) and unseen (`seen == 0`)
  ///   entries from `/api/friendica/notification`.
  /// - On **Mastodon**: uses `/api/v1/notifications/unread_count` (Mastodon 4.3+),
  ///   falling back to `/api/v1/notifications?include_all=false`.
  Future<int> getUnreadNotificationCount({bool isFriendica = true}) async {
    if (isFriendica) {
      final results = await Future.wait<dynamic>([
        getNotifications(includeAll: false, limit: 40)
            .catchError((_) => const <FriendicaNotification>[]),
        _getJson('/api/friendica/notification').catchError((_) => null),
      ]);
      final unseenV1 = results[0] as List<FriendicaNotification>;
      final nativeRaw = results[1];
      return countCombinedUnreadNotifications(
        v1Undismissed: unseenV1,
        nativeNotificationPayload: nativeRaw,
      );
    }
    try {
      final data = await _getJson('/api/v1/notifications/unread_count');
      if (data is Map<String, dynamic>) {
        return (data['count'] as num?)?.toInt() ?? 0;
      }
    } catch (_) {}
    try {
      final unseenV1 = await getNotifications(includeAll: false, limit: 40);
      return unseenV1.where((n) => !n.dismissed).length;
    } catch (_) {}
    return 0;
  }

  /// Combines undismissed Mastodon-API notifications (`/api/v1/notifications?include_all=false`)
  /// with unseen native Friendica notifications (`/api/friendica/notification`, `seen == 0`),
  /// deduplicating overlapping events (both by ID and by matching status/URL/author+timestamp)
  /// so the sidebar badge always matches `NotificationsView`.
  static int countCombinedUnreadNotifications({
    required List<FriendicaNotification> v1Undismissed,
    dynamic nativeNotificationPayload,
  }) {
    final merged = mergeAndDeduplicateNotifications(
      allV1: const [],
      unseenV1: v1Undismissed.where((n) => !n.dismissed).toList(),
      unseenNative: parseUnseenNativeNotifications(nativeNotificationPayload),
    );
    return merged.where((n) => !n.dismissed).length;
  }

  /// Merges `/api/v1/notifications` (all + unseen) with unseen native Friendica
  /// `/api/friendica/notification` entries, collapsing duplicate rows that refer
  /// to the same reply/like/boost/follow under different ID spaces while keeping
  /// the richer v1 item (actual comment text) and preserving native IDs in
  /// [FriendicaNotification.companionIds] so dismissing clears both.
  static List<FriendicaNotification> mergeAndDeduplicateNotifications({
    required List<FriendicaNotification> allV1,
    required List<FriendicaNotification> unseenV1,
    required List<FriendicaNotification> unseenNative,
  }) {
    final merged = <FriendicaNotification>[];
    final indexById = <String, int>{};

    void upsertV1(FriendicaNotification n) {
      if (n.id.isEmpty) return;
      final existingIdx = indexById[n.id];
      if (existingIdx != null) {
        merged[existingIdx] = n;
      } else {
        indexById[n.id] = merged.length;
        merged.add(n);
      }
    }

    for (final n in allV1) {
      upsertV1(n);
    }
    for (final n in unseenV1) {
      upsertV1(n);
    }

    for (final nativeN in unseenNative) {
      if (nativeN.id.isEmpty) continue;
      int matchIdx = indexById[nativeN.id] ?? -1;
      if (matchIdx < 0) {
        for (int i = 0; i < merged.length; i++) {
          if (_isSameNotificationEvent(merged[i], nativeN)) {
            matchIdx = i;
            break;
          }
        }
      }
      if (matchIdx < 0) {
        indexById[nativeN.id] = merged.length;
        merged.add(nativeN);
      } else {
        final existing = merged[matchIdx];
        final nextCompanions = <String>{
          ...existing.companionIds,
          if (nativeN.id != existing.id) nativeN.id,
          ...nativeN.companionIds,
        }.toList();
        merged[matchIdx] = existing.copyWith(
          dismissed: false,
          companionIds: nextCompanions,
        );
        indexById[nativeN.id] = matchIdx;
      }
    }

    merged.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return merged;
  }

  static bool _notificationTypesCompatible(String a, String b) {
    final na = a.toLowerCase();
    final nb = b.toLowerCase();
    if (na == nb) return true;
    const mentionGroup = {'mention', 'status', 'comment', 'reply'};
    if (mentionGroup.contains(na) && mentionGroup.contains(nb)) return true;
    const followGroup = {'follow', 'follow_request'};
    if (followGroup.contains(na) && followGroup.contains(nb)) return true;
    return false;
  }

  static String _normalizeUrlKey(String raw) {
    var u = raw.trim().toLowerCase();
    if (u.isEmpty) return '';
    final qIdx = u.indexOf('?');
    if (qIdx >= 0) u = u.substring(0, qIdx);
    final hIdx = u.indexOf('#');
    if (hIdx >= 0) u = u.substring(0, hIdx);
    while (u.endsWith('/')) {
      u = u.substring(0, u.length - 1);
    }
    return u;
  }

  static String? _extractDisplayGuid(String rawUrl) {
    final m = RegExp(r'/display/([a-z0-9._-]+)', caseSensitive: false).firstMatch(rawUrl);
    return m?.group(1)?.toLowerCase();
  }

  static bool _accountsMatch(FriendicaAccount a, FriendicaAccount b) {
    final urlA = _normalizeUrlKey(a.url);
    final urlB = _normalizeUrlKey(b.url);
    if (urlA.isNotEmpty && urlB.isNotEmpty && urlA == urlB) return true;

    Set<String> tokens(FriendicaAccount acc) {
      final s = <String>{};
      for (final raw in [acc.displayName, acc.username, acc.acct]) {
        final t = raw.trim().toLowerCase();
        if (t.isEmpty) continue;
        s.add(t);
        if (t.contains('@')) {
          final local = t.split('@').first.trim();
          if (local.isNotEmpty) s.add(local);
        }
      }
      return s;
    }

    final ta = tokens(a);
    final tb = tokens(b);
    return ta.any(tb.contains);
  }

  static bool _isSameNotificationEvent(
    FriendicaNotification existing,
    FriendicaNotification incoming,
  ) {
    if (existing.id == incoming.id || existing.companionIds.contains(incoming.id)) {
      return true;
    }
    if (!_notificationTypesCompatible(existing.type, incoming.type)) {
      return false;
    }

    // 1. Same or provably different concrete post ID
    final exStatusId = existing.status?.id ?? '';
    final inStatusId = incoming.status?.id ?? '';
    final exConcreteId = exStatusId.isNotEmpty && !exStatusId.startsWith('native:');
    final inConcreteId = inStatusId.isNotEmpty && !inStatusId.startsWith('native:');
    if (exConcreteId && inConcreteId) {
      return exStatusId == inStatusId;
    }

    // 2. Same or provably different post URL / Friendica `/display/<guid>`
    final exUrl = _normalizeUrlKey(existing.status?.url ?? '');
    final inUrl = _normalizeUrlKey(incoming.status?.url ?? '');
    if (exUrl.isNotEmpty && inUrl.isNotEmpty) {
      if (exUrl == inUrl) return true;
      final g1 = _extractDisplayGuid(exUrl);
      final g2 = _extractDisplayGuid(inUrl);
      if (g1 != null && g2 != null) {
        return g1 == g2;
      }
    }

    // 3. Fallback when native notification lacks a concrete status ID/GUID:
    //    same author + compatible type + timestamp within ±2 minutes.
    if (_accountsMatch(existing.account, incoming.account)) {
      final diff = existing.createdAt.difference(incoming.createdAt).abs();
      if (diff <= const Duration(minutes: 2)) {
        return true;
      }
    }

    return false;
  }

  static DateTime _parseNativeNotificationDate(dynamic rawCreated, dynamic rawDate) {
    for (final v in [rawCreated, rawDate]) {
      final s = v?.toString().trim() ?? '';
      if (s.isEmpty || s.startsWith('0000-') || s.startsWith('0001-')) continue;
      var normalized = s.contains('T') ? s : s.replaceFirst(' ', 'T');
      final hasTz = RegExp(r'(?:[Zz]|[+-]\d{2}:?\d{2})$').hasMatch(normalized);
      if (!hasTz && RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}').hasMatch(normalized)) {
        normalized = '${normalized}Z';
      }
      final parsed = DateTime.tryParse(normalized);
      if (parsed != null) return parsed.toUtc();
    }
    return DateTime.now().toUtc();
  }

  /// Parses unseen (`seen == 0`) native Friendica notifications from a raw
  /// `/api/friendica/notification` response payload.
  static List<FriendicaNotification> parseUnseenNativeNotifications(dynamic data) {
    final items = extractFriendicaNotificationItems(data);
    final out = <FriendicaNotification>[];
    for (final item in items) {
      final rawSeen = item['seen'];
      final isSeen = rawSeen == true || rawSeen == 1 || rawSeen == '1';
      if (isSeen) continue;
      final id = item['id']?.toString() ?? '';
      if (id.isEmpty) continue;
      final name = item['name']?.toString() ?? 'Friendica';
      final photo = item['photo']?.toString() ?? '';
      final rawMsg = item['msg']?.toString() ?? '';
      final rawPlain = item['msg_plain']?.toString() ?? '';
      final rawHtml = item['msg_html']?.toString() ?? '';
      final cleanMsg = _cleanNativeNotificationText(
        plain: rawPlain,
        html: rawHtml,
        bbcode: rawMsg,
      );
      final profileUrl = item['url']?.toString() ?? '';
      var postUrl = item['link']?.toString().trim() ?? '';
      if (postUrl.isEmpty) {
        final m = RegExp(r'\[url=([^\]]+/display/[^\]]+)\]', caseSensitive: false)
            .firstMatch(rawMsg);
        if (m != null) postUrl = m.group(1)!.trim();
      }
      final rawItemId =
          (item['iid'] ?? item['item_id'] ?? item['parent'])?.toString().trim() ?? '';
      final resolvedStatusId =
          (rawItemId.isNotEmpty && rawItemId != '0') ? rawItemId : 'native:$id';
      final rawType =
          (item['otype']?.toString() ?? item['type']?.toString() ?? '').toLowerCase();
      final mappedType = rawType.contains('intro') || rawType.contains('follow')
          ? 'follow'
          : rawType.contains('like') || rawType.contains('fav')
              ? 'favourite'
              : rawType.contains('reshare') || rawType.contains('reblog')
                  ? 'reblog'
                  : 'mention';
      final createdAt = _parseNativeNotificationDate(item['created'], item['date']);
      out.add(
        FriendicaNotification(
          id: id,
          type: mappedType,
          createdAt: createdAt,
          account: FriendicaAccount(
            id: item['uid']?.toString() ?? id,
            username: name,
            acct: name,
            displayName: name,
            avatar: photo,
            url: profileUrl,
          ),
          status: (cleanMsg.isNotEmpty || postUrl.isNotEmpty)
              ? FriendicaStatus(
                  id: resolvedStatusId,
                  createdAt: createdAt,
                  account: FriendicaAccount(
                    id: item['uid']?.toString() ?? id,
                    username: name,
                    acct: name,
                    displayName: name,
                    avatar: photo,
                    url: profileUrl,
                  ),
                  content: '<p>$cleanMsg</p>',
                  url: postUrl.isNotEmpty ? postUrl : profileUrl,
                )
              : null,
          dismissed: false,
        ),
      );
    }
    return out;
  }

  /// Extracts notification maps from `/api/friendica/notification` regardless of
  /// whether the server returns a raw JSON array or `{notes: [...]}`.
  static List<Map<String, dynamic>> extractFriendicaNotificationItems(dynamic data) {
    List<dynamic> list = const [];
    if (data is List) {
      list = data;
    } else if (data is Map<String, dynamic>) {
      final notes = data['notes'] ?? data['note'];
      if (notes is List) {
        list = notes;
      } else if (notes is Map<String, dynamic> && notes['note'] is List) {
        list = notes['note'] as List<dynamic>;
      }
    }
    return list.whereType<Map<String, dynamic>>().toList();
  }

  /// Counts entries with `seen == 0 / false` from `/api/friendica/notification`.
  static int countUnseenFriendicaNotifications(dynamic data) {
    int unseen = 0;
    for (final item in extractFriendicaNotificationItems(data)) {
      final rawSeen = item['seen'];
      final isSeen = rawSeen == true || rawSeen == 1 || rawSeen == '1';
      if (!isSeen) unseen++;
    }
    return unseen;
  }

  /// Loads unseen (`seen == 0`) native Friendica notifications from `/api/friendica/notification`
  /// so Friendica-specific or older unseen notifications always appear in the Unread tab.
  Future<List<FriendicaNotification>> getUnseenNativeNotifications() async {
    try {
      final data = await _getJson('/api/friendica/notification');
      return parseUnseenNativeNotifications(data);
    } catch (_) {
      return const [];
    }
  }

  static String _cleanNativeNotificationText({
    required String plain,
    required String html,
    required String bbcode,
  }) {
    if (plain.trim().isNotEmpty) return plain.trim();
    if (html.trim().isNotEmpty) {
      return html.replaceAll(RegExp(r'<[^>]+>'), '').replaceAll(RegExp(r'\s+'), ' ').trim();
    }
    var text = bbcode;
    // Replace [url=...]Label[/url] with Label, and [url]link[/url] with link
    text = text.replaceAllMapped(
      RegExp(r'\[url=[^\]]*\](.*?)\[/url\]', caseSensitive: false, dotAll: true),
      (m) => m.group(1) ?? '',
    );
    text = text.replaceAll(RegExp(r'\[/?[a-zA-Z0-9_]+(?:=[^\]]*)?\]'), '');
    text = text.replaceAll(RegExp(r'<[^>]+>'), '');
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }

  /// Resolves a post URL (e.g. a Friendica `/display/<guid>` notification link)
  /// to a full [FriendicaStatus] via `/api/v2/search?resolve=true&type=statuses`.
  Future<FriendicaStatus?> resolveStatusByUrl(String url) async {
    final q = url.trim();
    if (q.isEmpty) return null;
    try {
      final data = await _getJson(
        '/api/v2/search',
        query: {'q': q, 'type': 'statuses', 'resolve': 'true', 'limit': 1},
      );
      if (data is Map<String, dynamic> && data['statuses'] is List) {
        final list = (data['statuses'] as List<dynamic>).whereType<Map<String, dynamic>>();
        if (list.isNotEmpty) {
          return FriendicaStatus.fromJson(list.first);
        }
      }
    } catch (_) {}
    return null;
  }

  Future<void> markFriendicaNotificationSeen(int id) async {
    final opts = Options(contentType: Headers.formUrlEncodedContentType);
    try {
      await _dio.post<dynamic>(
        '/api/friendica/notifications/seen',
        queryParameters: {'id': id},
        data: {'id': id.toString()},
        options: opts,
      );
      return;
    } on DioException catch (_) {
      // Fallback to singular endpoint on Friendica versions without plural alias
    }
    await _dio.post<dynamic>(
      '/api/friendica/notification/seen',
      queryParameters: {'id': id},
      data: {'id': id.toString()},
      options: opts,
    );
  }

  Future<void> dismissNotification(
    String id, {
    Iterable<String> companionIds = const [],
  }) async {
    final allIds = <String>{id, ...companionIds}.where((s) => s.isNotEmpty);
    for (final targetId in allIds) {
      final intId = int.tryParse(targetId);
      if (intId != null && intId > 0) {
        try {
          await markFriendicaNotificationSeen(intId);
        } catch (_) {}
      }
      try {
        await _postJson('/api/v1/notifications/$targetId/dismiss');
      } catch (_) {}
    }
  }

  /// Marks all unseen native Friendica notifications as seen in addition to
  /// Mastodon's `/api/v1/notifications/clear`.
  Future<void> clearNotifications() async {
    try {
      final data = await _getJson('/api/friendica/notification');
      final unseenIds = <int>[];
      for (final item in extractFriendicaNotificationItems(data)) {
        final rawSeen = item['seen'];
        final isSeen = rawSeen == true || rawSeen == 1 || rawSeen == '1';
        final id = int.tryParse(item['id']?.toString() ?? '');
        if (!isSeen && id != null && id > 0) unseenIds.add(id);
      }
      if (unseenIds.isNotEmpty) {
        await Future.wait(
          unseenIds.take(100).map((id) => markFriendicaNotificationSeen(id).catchError((_) {})),
        );
      }
    } catch (_) {}
    try {
      await _postJson('/api/v1/notifications/clear');
    } catch (_) {}
  }

  Future<List<FriendicaAccount>> getFollowRequests() async {
    final data = await _getJson('/api/v1/follow_requests');
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map(FriendicaAccount.fromJson)
        .toList();
  }

  /// [action]: `authorize`, `reject`, or Friendica-native `ignore`.
  Future<void> handleFollowRequest(String requestId, String action) async {
    await _postJson('/api/v1/follow_requests/$requestId/$action');
  }

  /// Returns true when [n] is an unread `follow_request` (or paired native
  /// Friendica `intro`) notification belonging to [account].
  static bool isFollowRequestNotificationForAccount(
    FriendicaNotification n,
    FriendicaAccount account,
  ) {
    if (n.dismissed) return false;
    final t = n.type.toLowerCase();
    final isFollowReqType = t == 'follow_request' ||
        (t == 'follow' &&
            ((n.status?.id.startsWith('native:') ?? false) ||
                n.companionIds.isNotEmpty));
    if (!isFollowReqType) return false;
    if (n.account.id.isNotEmpty &&
        account.id.isNotEmpty &&
        n.account.id == account.id) {
      return true;
    }
    return _accountsMatch(n.account, account);
  }

  /// Dismisses unread `follow_request` (and paired native Friendica `intro`)
  /// notifications belonging to [account] after accepting/ignoring/rejecting
  /// their contact request. Returns all dismissed notification IDs.
  Future<Set<String>> dismissFollowRequestNotificationsFor(
    FriendicaAccount account, {
    Iterable<FriendicaNotification>? knownNotifications,
    bool includeNative = true,
  }) async {
    final candidates = <FriendicaNotification>[];
    if (knownNotifications != null) {
      candidates.addAll(
        knownNotifications.where((n) => isFollowRequestNotificationForAccount(n, account)),
      );
    }
    if (candidates.isEmpty) {
      try {
        final results = await Future.wait([
          getNotifications(includeAll: false, limit: 40)
              .catchError((_) => const <FriendicaNotification>[]),
          if (includeNative)
            getUnseenNativeNotifications()
          else
            Future.value(const <FriendicaNotification>[]),
        ]);
        final merged = mergeAndDeduplicateNotifications(
          allV1: const [],
          unseenV1: results[0],
          unseenNative: results[1],
        );
        candidates.addAll(
          merged.where((n) => isFollowRequestNotificationForAccount(n, account)),
        );
      } catch (_) {}
    }

    final dismissedIds = <String>{};
    for (final n in candidates) {
      try {
        await dismissNotification(n.id, companionIds: n.companionIds);
        dismissedIds.add(n.id);
        dismissedIds.addAll(n.companionIds);
      } catch (_) {}
    }
    return dismissedIds;
  }

  // ---------------------------------------------------------------------------
  // WebPush Subscriptions (UnifiedPush — Mastodon & Friendica `/api/v1/push/subscription`)
  // ---------------------------------------------------------------------------

  /// Builds the Mastodon/Friendica-compatible JSON payload for
  /// `POST /api/v1/push/subscription`.
  static Map<String, dynamic> buildPushSubscriptionPayload({
    required String endpoint,
    required String p256dh,
    required String auth,
    PushAlertsConfig alerts = const PushAlertsConfig(),
    String policy = 'all',
  }) =>
      {
        'subscription': {
          'endpoint': endpoint,
          'keys': {
            'p256dh': p256dh,
            'auth': auth,
          },
        },
        'data': {
          'alerts': alerts.toApiJson(),
          'policy': policy,
        },
      };

  /// Parses `/api/v1/push/subscription` responses defensively, including older
  /// Friendica versions that occasionally concatenated duplicate JSON objects
  /// (`{...}{...}`) in a single HTTP 200 body.
  static PushSubscriptionInfo parsePushSubscriptionResponse(
    dynamic raw, {
    String fallbackEndpoint = '',
    PushAlertsConfig fallbackAlerts = const PushAlertsConfig(),
  }) {
    if (raw is Map) {
      return PushSubscriptionInfo.fromJson(Map<String, dynamic>.from(raw));
    }
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isNotEmpty) {
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map) {
            return PushSubscriptionInfo.fromJson(Map<String, dynamic>.from(decoded));
          }
        } catch (_) {
          // Handle concatenated duplicate JSON bodies like `{"id":1,...}{"id":1,...}`
          final firstClose = _findFirstJsonObjectEnd(trimmed);
          if (firstClose > 0) {
            try {
              final decoded = jsonDecode(trimmed.substring(0, firstClose));
              if (decoded is Map) {
                return PushSubscriptionInfo.fromJson(Map<String, dynamic>.from(decoded));
              }
            } catch (_) {}
          }
        }
      }
    }
    return PushSubscriptionInfo(
      id: '',
      endpoint: fallbackEndpoint,
      alerts: fallbackAlerts,
    );
  }

  static int _findFirstJsonObjectEnd(String s) {
    if (!s.startsWith('{')) return -1;
    int depth = 0;
    bool inString = false;
    bool escaped = false;
    for (int i = 0; i < s.length; i++) {
      final c = s.codeUnitAt(i);
      if (inString) {
        if (escaped) {
          escaped = false;
        } else if (c == 0x5C /* \ */) {
          escaped = true;
        } else if (c == 0x22 /* " */) {
          inString = false;
        }
        continue;
      }
      if (c == 0x22 /* " */) {
        inString = true;
      } else if (c == 0x7B /* { */) {
        depth++;
      } else if (c == 0x7D /* } */) {
        depth--;
        if (depth == 0) return i + 1;
      }
    }
    return -1;
  }

  /// Returns the currently registered WebPush subscription for this OAuth token,
  /// or `null` when none exists (HTTP 404).
  Future<PushSubscriptionInfo?> getPushSubscription() async {
    try {
      final data = await _getJson('/api/v1/push/subscription');
      return parsePushSubscriptionResponse(data);
    } on FriendicaApiException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// Creates or replaces the WebPush subscription on the Friendica/Mastodon server
  /// (`POST /api/v1/push/subscription`). Requires OAuth scope `push`.
  Future<PushSubscriptionInfo> createPushSubscription({
    required String endpoint,
    required String p256dh,
    required String auth,
    PushAlertsConfig alerts = const PushAlertsConfig(),
    String policy = 'all',
  }) async {
    final data = await _postJson(
      '/api/v1/push/subscription',
      data: buildPushSubscriptionPayload(
        endpoint: endpoint,
        p256dh: p256dh,
        auth: auth,
        alerts: alerts,
        policy: policy,
      ),
    );
    return parsePushSubscriptionResponse(
      data,
      fallbackEndpoint: endpoint,
      fallbackAlerts: alerts,
    );
  }

  /// Updates alert categories for the active WebPush subscription
  /// (`PUT /api/v1/push/subscription`).
  Future<PushSubscriptionInfo> updatePushSubscription({
    required PushAlertsConfig alerts,
    String policy = 'all',
  }) async {
    final data = await _putJson(
      '/api/v1/push/subscription',
      data: {
        'data': {
          'alerts': alerts.toApiJson(),
          'policy': policy,
        },
      },
    );
    return parsePushSubscriptionResponse(data, fallbackAlerts: alerts);
  }

  /// Deletes the active WebPush subscription (`DELETE /api/v1/push/subscription`).
  /// Treats HTTP 404 as already removed.
  Future<void> deletePushSubscription() async {
    try {
      await _deleteJson('/api/v1/push/subscription');
    } on FriendicaApiException catch (e) {
      if (e.statusCode == 404) return;
      rethrow;
    }
  }

  // ---------------------------------------------------------------------------
  // Search, Trends & Read Markers
  // ---------------------------------------------------------------------------

  Future<({List<FriendicaAccount> accounts, List<FriendicaStatus> statuses, List<String> hashtags})>
      searchV2(String query, {int limit = 20}) async {
    final data = await _getJson('/api/v2/search', query: {'q': query, 'limit': limit})
        as Map<String, dynamic>;
    final accounts = (data['accounts'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(FriendicaAccount.fromJson)
        .toList();
    final statuses = (data['statuses'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map(FriendicaStatus.fromJson)
        .toList();
    final hashtags = (data['hashtags'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .map((h) => h['name']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
    return (accounts: accounts, statuses: statuses, hashtags: hashtags);
  }

  /// Searches accounts via `/api/v1/accounts/search` (supported on Friendica & Mastodon)
  /// for live `@` and `!` mention autocomplete.
  Future<List<FriendicaAccount>> searchAccounts(
    String query, {
    int limit = 15,
    bool following = false,
  }) async {
    final q = query.trim();
    if (q.isEmpty) return const [];
    final data = await _getJson(
      '/api/v1/accounts/search',
      query: {
        'q': q,
        'limit': limit,
        if (following) 'following': 'true',
      },
    );
    if (data is List) {
      return data
          .whereType<Map<String, dynamic>>()
          .map(FriendicaAccount.fromJson)
          .toList();
    }
    return const [];
  }

  Future<List<String>> getTrendingTags({bool friendicaLocal = false, int limit = 15}) async {
    final data = await _getJson(
      '/api/v1/trends/tags',
      query: {'limit': limit, if (friendicaLocal) 'friendica_local': true},
    );
    if (data is! List) return const [];
    return data
        .whereType<Map<String, dynamic>>()
        .map((t) => t['name']?.toString() ?? '')
        .where((s) => s.isNotEmpty)
        .toList();
  }

  Future<void> saveMarker({required String timeline, required String lastReadId}) async {
    try {
      await _postJson(
        '/api/v1/markers',
        data: {
          timeline: {'last_read_id': lastReadId},
        },
      );
    } catch (_) {
      // Markers require OAuth application token; safely ignore under Basic Auth.
    }
  }

  // ---------------------------------------------------------------------------
  // Low-level HTTP helpers
  // ---------------------------------------------------------------------------

  static const int _sparseTimelineThreshold = 5;
  static const int _sparseWidenedLimit = 60;
  static const int _sparseExtraWidenedLimit = 120;
  static const int _receivedFallbackLimit = 40;

  static DateTime _activityTimestamp(FriendicaStatus s) =>
      s.friendica?.commentedAt ??
      s.displayStatus.friendica?.commentedAt ??
      s.friendica?.receivedAt ??
      s.createdAt;

  /// Works around Friendica's `Home.php` / timeline endpoints applying SQL `LIMIT`
  /// *before* `createFromUriId()`, which silently drops unfetchable rows
  /// (`Post not fetchable`) without backfilling.
  ///
  /// When the initial page is healthy (`>= 5` items), this performs zero extra
  /// requests. When a Friendica `commented` (or other) page returns `< 5` items
  /// because unfetchable entries occupy the top of the window, it retries once
  /// with a wider `limit` (`60`, and on top-of-stream `commented` up to `120`).
  /// If even `limit=120` on `home` + `commented` still yields `< 5` items, it
  /// falls back to `friendica_order=received` and sorts client-side by latest
  /// activity (`commented_at` / reactions) descending so all posts remain visible
  /// in activity order.
  Future<PageResult<FriendicaStatus>> _fetchTimelineWithSparseBackfill({
    required Future<PageResult<FriendicaStatus>> Function(
      int effectiveLimit, {
      TimelineOrder? overrideOrder,
    }) fetch,
    required int requestedLimit,
    required TimelineOrder order,
    required bool isTopOfStream,
    required bool allowReceivedFallback,
  }) async {
    final first = await fetch(requestedLimit);
    if (first.items.length >= _sparseTimelineThreshold ||
        requestedLimit >= _sparseWidenedLimit) {
      return first;
    }

    PageResult<FriendicaStatus> best = first;

    // Step 1: Widen limit to jump over a cluster of unfetchable rows.
    try {
      final widened = await fetch(_sparseWidenedLimit);
      if (widened.items.length > best.items.length ||
          (widened.items.length == best.items.length &&
              widened.nextCursor != null &&
              best.nextCursor == null)) {
        best = widened;
      }
      if (best.items.length >= _sparseTimelineThreshold) {
        return best;
      }
    } catch (_) {
      // Never turn a valid (even sparse) initial response into a hard error.
      return best;
    }

    // Step 2: On top-of-stream `commented`, try one wider pass (`limit=120`)
    // in case >60 unfetchable entries sit right at the top of `post-thread-user`.
    if (isTopOfStream && order == TimelineOrder.commented) {
      try {
        final extra = await fetch(_sparseExtraWidenedLimit);
        if (extra.items.length > best.items.length ||
            (extra.items.length == best.items.length &&
                extra.nextCursor != null &&
                best.nextCursor == null)) {
          best = extra;
        }
        if (best.items.length >= _sparseTimelineThreshold) {
          return best;
        }
      } catch (_) {
        return best;
      }
    }

    // Step 3: Last-resort fallback for `home` + `commented` when even `limit=120`
    // is still blocked by unfetchable rows: load `received` and sort client-side
    // by latest activity (newest comments/reactions on top).
    if (allowReceivedFallback && best.items.length < _sparseTimelineThreshold) {
      try {
        final received = await fetch(
          _receivedFallbackLimit,
          overrideOrder: TimelineOrder.received,
        );
        if (received.items.length > best.items.length) {
          final byId = <String, FriendicaStatus>{};
          for (final s in best.items) {
            byId[s.id] = s;
          }
          for (final s in received.items) {
            byId.putIfAbsent(s.id, () => s);
          }
          final merged = byId.values.toList()
            ..sort((a, b) {
              final cmp = _activityTimestamp(b).compareTo(_activityTimestamp(a));
              if (cmp != 0) return cmp;
              final aNum = int.tryParse(a.id);
              final bNum = int.tryParse(b.id);
              if (aNum != null && bNum != null) return bNum.compareTo(aNum);
              return b.id.compareTo(a.id);
            });
          final oldestActivity = merged.isNotEmpty
              ? _activityTimestamp(merged.last).toUtc().toIso8601String()
              : null;
          return PageResult(
            items: merged,
            nextCursor: oldestActivity ?? best.nextCursor ?? received.nextCursor,
            prevCursor: best.prevCursor ?? received.prevCursor,
          );
        }
      } catch (_) {
        return best;
      }
    }

    return best;
  }

  Future<PageResult<FriendicaStatus>> _fetchStatusTimeline(
    String path, {
    Map<String, dynamic>? query,
  }) async {
    final resp = await _getRaw(path, query: query);
    final paging = LinkHeaderPagination.parse(resp.headers.value('link'));
    final raw = resp.data;

    List<dynamic> list;
    if (raw is List) {
      list = raw;
    } else if (raw is Map<String, dynamic>) {
      final errMsg = raw['error_description']?.toString() ??
          raw['error']?.toString() ??
          'Unerwartete Server-Antwort (JSON-Objekt statt Beitragsliste).';
      throw FriendicaApiException(errMsg, statusCode: resp.statusCode);
    } else if (raw is String) {
      final trimmed = raw.trim();
      dynamic decoded;
      if (trimmed.startsWith('[')) {
        try {
          decoded = jsonDecode(trimmed);
        } catch (_) {
          decoded = null;
        }
      }
      if (decoded is List) {
        list = decoded;
      } else {
        final snippet = trimmed.isEmpty
            ? 'leere Antwort'
            : (trimmed.length > 140 ? '${trimmed.substring(0, 140)}…' : trimmed);
        throw FriendicaApiException(
          'Unerwartete Server-Antwort (kein JSON-Array): $snippet',
          statusCode: resp.statusCode,
        );
      }
    } else {
      throw FriendicaApiException(
        'Unerwartete Server-Antwort (${raw.runtimeType}).',
        statusCode: resp.statusCode,
      );
    }

    final items = list
        .whereType<Map<String, dynamic>>()
        .map(FriendicaStatus.fromJson)
        .toList();
    return PageResult(
      items: items,
      nextCursor: paging.nextMaxId,
      prevCursor: paging.prevMinId,
    );
  }

  Future<Response<dynamic>> _getRaw(String path, {Map<String, dynamic>? query}) async {
    try {
      return await _dio.get<dynamic>(path, queryParameters: query);
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  Future<dynamic> _getJson(String path, {Map<String, dynamic>? query}) async {
    final resp = await _getRaw(path, query: query);
    return resp.data;
  }

  Future<dynamic> _postJson(
    String path, {
    Object? data,
    Map<String, dynamic>? query,
  }) async {
    try {
      final resp = await _dio.post<dynamic>(
        path,
        data: data,
        queryParameters: query,
      );
      return resp.data;
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  Future<dynamic> _patchJson(String path, {Object? data}) async {
    try {
      final resp = await _dio.patch<dynamic>(path, data: data);
      return resp.data;
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  Future<dynamic> _putJson(String path, {Object? data}) async {
    try {
      final resp = await _dio.put<dynamic>(path, data: data);
      return resp.data;
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  Future<dynamic> _deleteJson(String path, {Object? data}) async {
    try {
      final resp = await _dio.delete<dynamic>(path, data: data);
      return resp.data;
    } on DioException catch (e) {
      throw _wrapDioError(e);
    }
  }

  FriendicaApiException _wrapDioError(DioException e) {
    final code = e.response?.statusCode;
    final body = e.response?.data;
    String msg = e.message ?? 'Netzwerkfehler';
    if (body is Map<String, dynamic>) {
      msg = body['error_description']?.toString() ?? body['error']?.toString() ?? msg;
    } else if (body is String && body.trim().isNotEmpty && body.length < 300) {
      msg = body.trim();
    } else if (code == null) {
      final lower = '${e.message ?? ''} ${e.error ?? ''}'.toLowerCase();
      if (lower.contains('connection closed before full header') ||
          lower.contains('connection closed while receiving data') ||
          lower.contains('connection reset by peer')) {
        msg = 'Verbindung vom Server unterbrochen — bitte erneut versuchen.';
      } else if (e.type == DioExceptionType.connectionTimeout ||
          e.type == DioExceptionType.receiveTimeout ||
          e.type == DioExceptionType.sendTimeout) {
        msg = 'Zeitüberschreitung bei der Serververbindung — bitte erneut versuchen.';
      }
    }
    return FriendicaApiException(msg, statusCode: code);
  }
}
