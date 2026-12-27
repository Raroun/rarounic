// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:html/parser.dart' as html_parser;

/// Native Friendica timeline sort orders from `TimelineOrderByTypes.php`.
enum TimelineOrder {
  commented('commented', 'Aktivität', 'Threads mit neuen Kommentaren oben (Friendica-Standard)'),
  created('created', 'Erstellt', 'Nach Erstellungsdatum sortiert'),
  received('received', 'Empfangen', 'Nach Eingangszeit auf dem Server sortiert'),
  changed('changed', 'Geändert', 'Nach letzter Änderung sortiert'),
  edited('edited', 'Bearbeitet', 'Nach letzter Bearbeitung sortiert'),
  id('id', 'ID (Mastodon)', 'Klassische flache Mastodon-ID-Sortierung');

  const TimelineOrder(this.apiValue, this.label, this.description);
  final String apiValue;
  final String label;
  final String description;

  bool get usesTimestampPagination => this != TimelineOrder.id;

  static TimelineOrder fromApiValue(String? value) {
    return TimelineOrder.values.firstWhere(
      (e) => e.apiValue == value,
      orElse: () => TimelineOrder.commented,
    );
  }
}

enum AuthType { oauth, basic }

/// Feature capabilities detected automatically from the connected Fediverse server.
///
/// Friendica remains Rarounic's primary focus; non-Friendica Mastodon-API servers
/// (such as Mastodon) are supported cleanly as secondary accounts by hiding
/// Friendica-exclusive modules and controls.
class ServerCapabilities {
  const ServerCapabilities({required this.isFriendica});

  final bool isFriendica;

  bool get isMastodon => !isFriendica;
  bool get supportsPhotoAlbums => isFriendica;
  bool get supportsEvents => isFriendica;
  bool get supportsDirectMessages => isFriendica;
  bool get supportsCirclesAndAcl => isFriendica;
  bool get supportsDislikes => isFriendica;
  bool get supportsPostTitles => isFriendica;
  bool get supportsNativeTimelineOrder => isFriendica;
  bool get supportsProtocolFilter => isFriendica;
  bool get supportsFriendicaSettings => isFriendica;

  static const friendica = ServerCapabilities(isFriendica: true);
  static const mastodon = ServerCapabilities(isFriendica: false);

  factory ServerCapabilities.forSession(AccountSession? session) {
    if (session == null) return friendica;
    return session.isFriendica ? friendica : mastodon;
  }
}

class AccountSession {
  const AccountSession({
    required this.id,
    required this.instanceUrl,
    required this.authType,
    required this.username,
    required this.displayName,
    required this.acct,
    required this.accountId,
    this.avatarUrl = '',
    this.instanceTitle = '',
    this.friendicaVersion = '',
    this.friendicaCodename = '',
    this.maxCharacters = 200000,
  });

  final String id;
  final String instanceUrl;
  final AuthType authType;
  final String username;
  final String displayName;
  final String acct;
  final String accountId;
  final String avatarUrl;
  final String instanceTitle;
  final String friendicaVersion;
  final String friendicaCodename;
  final int maxCharacters;

  String get fullHandle => acct.contains('@') ? '@$acct' : '@$username@${Uri.tryParse(instanceUrl)?.host ?? instanceUrl}';

  /// Whether this account runs on a Mastodon (or non-Friendica Mastodon-API) server.
  bool get isMastodon => friendicaVersion.toLowerCase().startsWith('mastodon');

  /// Whether this account runs on a Friendica server (primary focus).
  bool get isFriendica => !isMastodon;

  ServerCapabilities get capabilities => ServerCapabilities.forSession(this);

  /// Returns `{'Authorization': authHeader}` ONLY when [url] points to this
  /// account's own instance host (so authenticated Friendica 2026.10-dev
  /// avatars/headers load cleanly without ever leaking tokens to third parties).
  Map<String, String>? authHeadersForUrl(String url, String? authHeader) {
    if (authHeader == null || authHeader.isEmpty || url.isEmpty) return null;
    final targetHost = Uri.tryParse(url)?.host.toLowerCase() ?? '';
    final ownHost = Uri.tryParse(instanceUrl)?.host.toLowerCase() ?? '';
    if (targetHost.isEmpty || ownHost.isEmpty || targetHost != ownHost) return null;
    return {'Authorization': authHeader};
  }

  Map<String, Object?> toDbMap() => {
        'id': id,
        'instance_url': instanceUrl,
        'auth_type': authType.name,
        'username': username,
        'display_name': displayName,
        'acct': acct,
        'account_id': accountId,
        'avatar_url': avatarUrl,
        'instance_title': instanceTitle,
        'friendica_version': friendicaVersion,
        'friendica_codename': friendicaCodename,
        'max_characters': maxCharacters,
      };

  factory AccountSession.fromDbMap(Map<String, Object?> map) => AccountSession(
        id: map['id'] as String,
        instanceUrl: map['instance_url'] as String,
        authType: (map['auth_type'] as String) == 'basic' ? AuthType.basic : AuthType.oauth,
        username: map['username'] as String? ?? '',
        displayName: map['display_name'] as String? ?? '',
        acct: map['acct'] as String? ?? '',
        accountId: map['account_id'] as String? ?? '',
        avatarUrl: map['avatar_url'] as String? ?? '',
        instanceTitle: map['instance_title'] as String? ?? '',
        friendicaVersion: map['friendica_version'] as String? ?? '',
        friendicaCodename: map['friendica_codename'] as String? ?? '',
        maxCharacters: (map['max_characters'] as num?)?.toInt() ?? 200000,
      );
}

class PageResult<T> {
  const PageResult({
    required this.items,
    this.nextCursor,
    this.prevCursor,
  });

  final List<T> items;
  final String? nextCursor;
  final String? prevCursor;
}

class PollServerConfig {
  const PollServerConfig({
    this.maxOptions = 0,
    this.maxCharactersPerOption = 0,
    this.minExpiration = 0,
    this.maxExpiration = 0,
  });

  final int maxOptions;
  final int maxCharactersPerOption;
  final int minExpiration;
  final int maxExpiration;

  /// True when the connected server advertises native poll creation & voting
  /// via `/api/v2/instance` (`configuration.polls.max_options >= 2`).
  ///
  /// Older Friendica releases (e.g. `2026.08-rc`) report all zeros and do not
  /// yet expose `POST /api/v1/polls/:id/votes`.
  bool get isSupported => maxOptions >= 2;

  int get effectiveMaxOptions => maxOptions >= 2 ? maxOptions : 4;
  int get effectiveMaxChars => maxCharactersPerOption > 0 ? maxCharactersPerOption : 50;
  int get effectiveMinExpiration => minExpiration > 0 ? minExpiration : 300;
  int get effectiveMaxExpiration => maxExpiration >= effectiveMinExpiration ? maxExpiration : 2629746;

  static const unsupported = PollServerConfig();

  factory PollServerConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return unsupported;
    return PollServerConfig(
      maxOptions: _asInt(json['max_options']),
      maxCharactersPerOption: _asInt(json['max_characters_per_option']),
      minExpiration: _asInt(json['min_expiration']),
      maxExpiration: _asInt(json['max_expiration']),
    );
  }
}

class PollDraft {
  const PollDraft({
    required this.options,
    required this.expiresInSeconds,
    this.multiple = false,
    this.hideTotals = false,
  });

  final List<String> options;
  final int expiresInSeconds;
  final bool multiple;
  final bool hideTotals;

  Map<String, dynamic> toApiJson() => {
        'options': options,
        'expires_in': expiresInSeconds,
        'multiple': multiple,
        'hide_totals': hideTotals,
      };

  factory PollDraft.fromPollData(PollData poll, PollServerConfig config) {
    final now = DateTime.now().toUtc();
    final remaining = poll.expiresAt != null
        ? poll.expiresAt!.toUtc().difference(now).inSeconds
        : 86400;
    final clampedDuration = remaining
        .clamp(config.effectiveMinExpiration, config.effectiveMaxExpiration);
    return PollDraft(
      options: poll.options.map((o) => o.title).toList(),
      expiresInSeconds: clampedDuration,
      multiple: poll.multiple,
      hideTotals: poll.isTotalsHidden,
    );
  }
}

class FriendicaInstance {
  const FriendicaInstance({
    required this.domain,
    required this.title,
    required this.version,
    required this.description,
    required this.friendicaVersion,
    required this.friendicaCodename,
    required this.dbVersion,
    required this.maxCharacters,
    required this.maxMediaAttachments,
    this.pollConfig = PollServerConfig.unsupported,
    this.thumbnailUrl,
    this.activeMonthlyUsers = 0,
  });

  final String domain;
  final String title;
  final String version;
  final String description;
  final String friendicaVersion;
  final String friendicaCodename;
  final int dbVersion;
  final int maxCharacters;
  final int maxMediaAttachments;
  final PollServerConfig pollConfig;
  final String? thumbnailUrl;
  final int activeMonthlyUsers;

  /// True when the instance identifies itself as Friendica (either via the
  /// native `friendica` block or `compatible; Friendica` in `version`).
  bool get isFriendica =>
      friendicaVersion.isNotEmpty || version.toLowerCase().contains('friendica');

  /// Persisted version label stored in `AccountSession.friendicaVersion`:
  /// e.g. `2026.08-rc` for Friendica or `Mastodon 4.3.2` for Mastodon.
  String get effectiveServerVersion {
    if (isFriendica) {
      return friendicaVersion.isNotEmpty ? friendicaVersion : version;
    }
    final clean = version.trim();
    if (clean.isEmpty) return 'Mastodon';
    if (clean.toLowerCase().startsWith('mastodon')) return clean;
    return 'Mastodon $clean';
  }

  factory FriendicaInstance.fromJson(Map<String, dynamic> json) {
    final friendica = json['friendica'] as Map<String, dynamic>? ?? const {};
    final config = json['configuration'] as Map<String, dynamic>? ?? const {};
    final statuses = config['statuses'] as Map<String, dynamic>? ?? const {};
    final polls = config['polls'] as Map<String, dynamic>?;
    final usage = json['usage'] as Map<String, dynamic>? ?? const {};
    final users = usage['users'] as Map<String, dynamic>? ?? const {};
    final thumbnail = json['thumbnail'] as Map<String, dynamic>?;
    final rawVersion = json['version']?.toString() ?? '';
    final rawFriendicaVersion = friendica['version']?.toString() ?? '';
    final detectedFriendica =
        rawFriendicaVersion.isNotEmpty || rawVersion.toLowerCase().contains('friendica');
    return FriendicaInstance(
      domain: json['domain']?.toString() ?? '',
      title: json['title']?.toString() ?? '',
      version: rawVersion,
      description: json['description']?.toString() ?? '',
      friendicaVersion: rawFriendicaVersion,
      friendicaCodename: friendica['codename']?.toString() ?? '',
      dbVersion: _asInt(friendica['db_version']),
      maxCharacters: _asInt(
        statuses['max_characters'],
        fallback: detectedFriendica ? 200000 : 500,
      ),
      maxMediaAttachments: _asInt(
        statuses['max_media_attachments'],
        fallback: detectedFriendica ? 99 : 4,
      ),
      pollConfig: PollServerConfig.fromJson(polls),
      thumbnailUrl: thumbnail?['url']?.toString(),
      activeMonthlyUsers: _asInt(users['active_month']),
    );
  }
}

class AccountField {
  const AccountField({
    required this.name,
    required this.value,
    this.verifiedAt,
  });

  final String name;
  final String value;
  final String? verifiedAt;

  factory AccountField.fromJson(Map<String, dynamic> json) => AccountField(
        name: json['name']?.toString() ?? '',
        value: json['value']?.toString() ?? '',
        verifiedAt: json['verified_at']?.toString(),
      );

  Map<String, dynamic> toJson() => {
        'name': name,
        'value': value,
        'verified_at': verifiedAt,
      };
}

class FriendicaAccount {
  const FriendicaAccount({
    required this.id,
    required this.username,
    required this.acct,
    required this.displayName,
    this.note = '',
    this.url = '',
    this.avatar = '',
    this.header = '',
    this.locked = false,
    this.bot = false,
    this.group = false,
    this.discoverable = true,
    this.followersCount = 0,
    this.followingCount = 0,
    this.statusesCount = 0,
    this.fields = const [],
  });

  final String id;
  final String username;
  final String acct;
  final String displayName;
  final String note;
  final String url;
  final String avatar;
  final String header;
  final bool locked;
  final bool bot;
  final bool group;
  final bool discoverable;
  final int followersCount;
  final int followingCount;
  final int statusesCount;
  final List<AccountField> fields;

  String get effectiveName => displayName.trim().isNotEmpty ? displayName : username;

  factory FriendicaAccount.fromJson(Map<String, dynamic> json) {
    final rawFields = json['fields'] as List<dynamic>? ?? const [];
    final rawAvatar = json['avatar']?.toString().trim() ?? '';
    final rawAvatarStatic = json['avatar_static']?.toString().trim() ?? '';
    final rawHeader = json['header']?.toString().trim() ?? '';
    final rawHeaderStatic = json['header_static']?.toString().trim() ?? '';
    return FriendicaAccount(
      id: json['id']?.toString() ?? '',
      username: json['username']?.toString() ?? '',
      acct: json['acct']?.toString() ?? '',
      displayName: json['display_name']?.toString() ?? '',
      note: json['note']?.toString() ?? '',
      url: json['url']?.toString() ?? '',
      avatar: rawAvatar.isNotEmpty ? rawAvatar : rawAvatarStatic,
      header: rawHeader.isNotEmpty ? rawHeader : rawHeaderStatic,
      locked: _asBool(json['locked']),
      bot: _asBool(json['bot']),
      group: _asBool(json['group']),
      discoverable: json.containsKey('discoverable') ? _asBool(json['discoverable']) : true,
      followersCount: _asInt(json['followers_count']),
      followingCount: _asInt(json['following_count']),
      statusesCount: _asInt(json['statuses_count']),
      fields: rawFields
          .whereType<Map<String, dynamic>>()
          .map(AccountField.fromJson)
          .toList(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'username': username,
        'acct': acct,
        'display_name': displayName,
        'note': note,
        'url': url,
        'avatar': avatar,
        'header': header,
        'locked': locked,
        'bot': bot,
        'group': group,
        'discoverable': discoverable,
        'followers_count': followersCount,
        'following_count': followingCount,
        'statuses_count': statusesCount,
        'fields': fields.map((f) => f.toJson()).toList(),
      };
}

class FriendicaDeliveryData {
  const FriendicaDeliveryData({
    required this.queueCount,
    required this.queueDone,
    required this.queueFailed,
  });

  final int queueCount;
  final int queueDone;
  final int queueFailed;

  double get progress => queueCount <= 0 ? 1.0 : (queueDone / queueCount).clamp(0.0, 1.0);
  bool get isComplete => queueCount > 0 && (queueDone + queueFailed) >= queueCount;

  factory FriendicaDeliveryData.fromJson(Map<String, dynamic> json) => FriendicaDeliveryData(
        queueCount: _asInt(json['delivery_queue_count']),
        queueDone: _asInt(json['delivery_queue_done']),
        queueFailed: _asInt(json['delivery_queue_failed']),
      );

  Map<String, dynamic> toJson() => {
        'delivery_queue_count': queueCount,
        'delivery_queue_done': queueDone,
        'delivery_queue_failed': queueFailed,
      };
}

class FriendicaVisibility {
  const FriendicaVisibility({
    this.allowCid = const [],
    this.denyCid = const [],
    this.allowGid = const [],
    this.denyGid = const [],
  });

  final List<int> allowCid;
  final List<int> denyCid;
  final List<int> allowGid;
  final List<int> denyGid;

  bool get hasGranularAcl =>
      allowCid.isNotEmpty || denyCid.isNotEmpty || allowGid.isNotEmpty || denyGid.isNotEmpty;

  factory FriendicaVisibility.fromJson(Map<String, dynamic> json) => FriendicaVisibility(
        allowCid: _asIntList(json['allow_cid']),
        denyCid: _asIntList(json['deny_cid']),
        allowGid: _asIntList(json['allow_gid']),
        denyGid: _asIntList(json['deny_gid']),
      );

  Map<String, dynamic> toJson() => {
        'allow_cid': allowCid,
        'deny_cid': denyCid,
        'allow_gid': allowGid,
        'deny_gid': denyGid,
      };
}

class FriendicaStatusExtension {
  const FriendicaStatusExtension({
    this.title = '',
    this.changedAt,
    this.commentedAt,
    this.receivedAt,
    this.dislikesCount = 0,
    this.disliked = false,
    this.network,
    this.platform,
    this.version,
    this.sitename,
    this.deliveryData,
    this.visibility,
    this.content,
  });

  final String title;
  final DateTime? changedAt;
  final DateTime? commentedAt;
  final DateTime? receivedAt;
  final int dislikesCount;
  final bool disliked;
  final String? network;
  final String? platform;
  final String? version;
  final String? sitename;
  final FriendicaDeliveryData? deliveryData;
  final FriendicaVisibility? visibility;

  /// Full Friendica BBCode::EXTERNAL HTML (tables, spoilers, code, headings, inline images).
  final String? content;

  FriendicaStatusExtension copyWith({
    int? dislikesCount,
    bool? disliked,
  }) =>
      FriendicaStatusExtension(
        title: title,
        changedAt: changedAt,
        commentedAt: commentedAt,
        receivedAt: receivedAt,
        dislikesCount: dislikesCount ?? this.dislikesCount,
        disliked: disliked ?? this.disliked,
        network: network,
        platform: platform,
        version: version,
        sitename: sitename,
        deliveryData: deliveryData,
        visibility: visibility,
        content: content,
      );

  factory FriendicaStatusExtension.fromJson(Map<String, dynamic> json) {
    final deliveryRaw = json['delivery_data'];
    final visibilityRaw = json['visibility'];
    return FriendicaStatusExtension(
      title: json['title']?.toString() ?? '',
      changedAt: _asDateTime(json['changed_at']),
      commentedAt: _asDateTime(json['commented_at']),
      receivedAt: _asDateTime(json['received_at']),
      dislikesCount: _asInt(json['dislikes_count']),
      disliked: _asBool(json['disliked']),
      network: json['network']?.toString(),
      platform: json['platform']?.toString(),
      version: json['version']?.toString(),
      sitename: json['sitename']?.toString(),
      deliveryData: deliveryRaw is Map<String, dynamic>
          ? FriendicaDeliveryData.fromJson(deliveryRaw)
          : null,
      visibility: visibilityRaw is Map<String, dynamic>
          ? FriendicaVisibility.fromJson(visibilityRaw)
          : null,
      content: json['content']?.toString(),
    );
  }

  Map<String, dynamic> toJson() => {
        'title': title,
        'changed_at': changedAt?.toUtc().toIso8601String(),
        'commented_at': commentedAt?.toUtc().toIso8601String(),
        'received_at': receivedAt?.toUtc().toIso8601String(),
        'dislikes_count': dislikesCount,
        'disliked': disliked,
        'network': network,
        'platform': platform,
        'version': version,
        'sitename': sitename,
        'delivery_data': deliveryData?.toJson(),
        'visibility': visibility?.toJson(),
        'content': content,
      };
}

/// Builds Friendica-native clickable image BBCode matching
/// `Friendica\Util\Images::getBBCodeByUrl()` and `Post\Media::isLinkToPhoto()`:
/// `[url=<full>][img=<preview>]<description>[/img][/url]`.
///
/// Wrapping `[img=...]` in `[url=<full>]` causes Friendica Web's `Item::addGallery()`
/// to attach `data-fancybox` so clicking the image opens the full-resolution lightbox,
/// while also populating both `url` and `preview` in Friendica's `post-media` table.
String buildFriendicaImageBbcode({
  required String fullUrl,
  String? previewUrl,
  String description = '',
}) {
  final full = fullUrl.trim();
  if (full.isEmpty) return '';
  final preview =
      (previewUrl != null && previewUrl.trim().isNotEmpty) ? previewUrl.trim() : full;
  final desc = description.replaceAll('[', '(').replaceAll(']', ')').trim();
  return '[url=$full][img=$preview]$desc[/img][/url]';
}

class MediaAttachment {
  const MediaAttachment({
    required this.id,
    required this.type,
    required this.url,
    this.previewUrl,
    this.remoteUrl,
    this.previewRemoteUrl,
    this.description,
    this.width,
    this.height,
  });

  final String id;
  final String type; // image, video, gifv, audio, unknown
  final String url;
  final String? previewUrl;
  final String? remoteUrl;
  final String? previewRemoteUrl;
  final String? description;
  final int? width;
  final int? height;

  bool get isGif =>
      type == 'gifv' ||
      url.toLowerCase().endsWith('.gif') ||
      (remoteUrl?.toLowerCase().endsWith('.gif') ?? false);

  /// Friendica-native clickable BBCode for embedding this uploaded image inline
  /// so Friendica Web opens the full-resolution Fancybox lightbox on click.
  String get bbcode => buildFriendicaImageBbcode(
        fullUrl: url,
        previewUrl: isGif ? url : previewUrl,
        description: description ?? '',
      );

  factory MediaAttachment.fromJson(Map<String, dynamic> json) {
    final meta = json['meta'] as Map<String, dynamic>?;
    final orig = meta?['original'] as Map<String, dynamic>?;
    return MediaAttachment(
      id: json['id']?.toString() ?? '',
      type: json['type']?.toString() ?? 'unknown',
      url: json['url']?.toString() ?? '',
      previewUrl: json['preview_url']?.toString(),
      remoteUrl: json['remote_url']?.toString(),
      previewRemoteUrl: json['preview_remote_url']?.toString(),
      description: json['description']?.toString(),
      width: (orig?['width'] as num?)?.toInt(),
      height: (orig?['height'] as num?)?.toInt(),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'type': type,
        'url': url,
        'preview_url': previewUrl,
        if (remoteUrl != null && remoteUrl!.isNotEmpty) 'remote_url': remoteUrl,
        if (previewRemoteUrl != null && previewRemoteUrl!.isNotEmpty)
          'preview_remote_url': previewRemoteUrl,
        'description': description,
        if (width != null || height != null)
          'meta': {
            'original': {'width': width, 'height': height}
          },
      };
}

class LinkCard {
  const LinkCard({
    required this.url,
    required this.title,
    this.description = '',
    this.image,
    this.providerName = '',
  });

  final String url;
  final String title;
  final String description;
  final String? image;
  final String providerName;

  factory LinkCard.fromJson(Map<String, dynamic> json) => LinkCard(
        url: json['url']?.toString() ?? '',
        title: json['title']?.toString() ?? '',
        description: json['description']?.toString() ?? '',
        image: json['image']?.toString(),
        providerName: json['provider_name']?.toString() ?? '',
      );

  Map<String, dynamic> toJson() => {
        'url': url,
        'title': title,
        'description': description,
        'image': image,
        'provider_name': providerName,
      };
}

class PollOption {
  const PollOption({required this.title, this.votesCount});
  final String title;

  /// Vote count for this option, or `null` when the poll hides totals until expiry
  /// (`hide_totals: true` on Friendica `develop` / Mastodon).
  final int? votesCount;

  factory PollOption.fromJson(Map<String, dynamic> json) => PollOption(
        title: json['title']?.toString() ?? '',
        votesCount: json['votes_count'] == null ? null : _asInt(json['votes_count']),
      );

  Map<String, dynamic> toJson() => {'title': title, 'votes_count': votesCount};
}

class PollData {
  const PollData({
    required this.id,
    this.expiresAt,
    this.expired = false,
    this.multiple = false,
    this.votesCount = 0,
    this.votersCount,
    this.voted = false,
    this.ownVotes = const [],
    this.options = const [],
  });

  final String id;
  final DateTime? expiresAt;
  final bool expired;
  final bool multiple;
  final int votesCount;
  final int? votersCount;
  final bool voted;
  final List<int> ownVotes;
  final List<PollOption> options;

  /// True when the server withholds per-option totals until the poll ends.
  bool get isTotalsHidden => options.any((o) => o.votesCount == null);

  /// True when the poll has ended either via server flag or past [expiresAt].
  bool isEffectivelyExpired({DateTime? now}) =>
      expired ||
      (expiresAt != null && !expiresAt!.toUtc().isAfter((now ?? DateTime.now()).toUtc()));

  /// Denominator used to calculate percentage bar widths (uses [votersCount]
  /// for multi-choice polls when provided by the server).
  int get percentageBase =>
      (multiple && votersCount != null && votersCount! > 0) ? votersCount! : votesCount;

  factory PollData.fromJson(Map<String, dynamic> json) {
    final rawOpts = json['options'];
    final List<PollOption> parsedOptions = [];
    if (rawOpts is List) {
      for (final item in rawOpts) {
        if (item is Map<String, dynamic>) {
          parsedOptions.add(PollOption.fromJson(item));
        }
      }
    } else if (rawOpts is Map) {
      final entries = rawOpts.entries.toList()
        ..sort((a, b) {
          final ai = int.tryParse(a.key.toString());
          final bi = int.tryParse(b.key.toString());
          if (ai != null && bi != null) return ai.compareTo(bi);
          return a.key.toString().compareTo(b.key.toString());
        });
      for (final entry in entries) {
        if (entry.value is Map<String, dynamic>) {
          parsedOptions.add(PollOption.fromJson(entry.value as Map<String, dynamic>));
        }
      }
    }

    final rawOwnVotes = json['own_votes'] as List<dynamic>? ?? const [];
    return PollData(
      id: json['id']?.toString() ?? '',
      expiresAt: _asDateTime(json['expires_at']),
      expired: _asBool(json['expired']),
      multiple: _asBool(json['multiple']),
      votesCount: _asInt(json['votes_count']),
      votersCount: json['voters_count'] == null ? null : _asInt(json['voters_count']),
      voted: _asBool(json['voted']),
      ownVotes: rawOwnVotes.map((v) => _asInt(v, fallback: -1)).where((i) => i >= 0).toList(),
      options: parsedOptions,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'expires_at': expiresAt?.toUtc().toIso8601String(),
        'expired': expired,
        'multiple': multiple,
        'votes_count': votesCount,
        'voters_count': votersCount,
        'voted': voted,
        'own_votes': ownVotes,
        'options': options.map((o) => o.toJson()).toList(),
      };
}

class FriendicaStatus {
  const FriendicaStatus({
    required this.id,
    required this.createdAt,
    required this.account,
    this.editedAt,
    this.inReplyToId,
    this.inReplyToAccountId,
    this.inReplyToStatus,
    this.sensitive = false,
    this.spoilerText = '',
    this.visibility = 'public',
    this.language,
    this.uri = '',
    this.url,
    this.repliesCount = 0,
    this.reblogsCount = 0,
    this.favouritesCount = 0,
    this.favourited = false,
    this.reblogged = false,
    this.muted = false,
    this.bookmarked = false,
    this.pinned = false,
    this.content = '',
    this.reblog,
    this.quotedStatus,
    this.quotedStatusId,
    this.applicationName,
    this.mediaAttachments = const [],
    this.tags = const [],
    this.card,
    this.poll,
    this.friendica,
  });

  final String id;
  final DateTime createdAt;
  final DateTime? editedAt;
  final String? inReplyToId;
  final String? inReplyToAccountId;
  final FriendicaStatus? inReplyToStatus;
  final bool sensitive;
  final String spoilerText;
  final String visibility;
  final String? language;
  final String uri;
  final String? url;
  final int repliesCount;
  final int reblogsCount;
  final int favouritesCount;
  final bool favourited;
  final bool reblogged;
  final bool muted;
  final bool bookmarked;
  final bool pinned;
  final String content;
  final FriendicaStatus? reblog;
  final FriendicaStatus? quotedStatus;
  final String? quotedStatusId;
  final String? applicationName;
  final FriendicaAccount account;
  final List<MediaAttachment> mediaAttachments;
  final List<String> tags;
  final LinkCard? card;
  final PollData? poll;
  final FriendicaStatusExtension? friendica;

  /// If this status is a boost/reshare, returns the inner target status.
  FriendicaStatus get displayStatus => reblog ?? this;

  /// True Friendica Post Title (never conflated with CW).
  String get effectiveTitle => (friendica?.title ?? '').trim();

  /// True Content Warning (excludes cases where Friendica copied `title` into `spoiler_text`).
  String get effectiveContentWarning {
    final s = spoilerText.trim();
    if (s.isEmpty) return '';
    if (effectiveTitle.isNotEmpty && s == effectiveTitle) return '';
    return s;
  }

  /// Prefer full Friendica rich HTML (`BBCode::EXTERNAL`) when present.
  String get richHtml {
    final fHtml = friendica?.content;
    if (fHtml != null && fHtml.trim().isNotEmpty) {
      return fHtml;
    }
    return content;
  }

  /// Returns `true` if this Friendica status embeds a calendar event (`vevent`).
  bool get isEventStatus {
    final h = richHtml;
    if (h.isEmpty) return false;
    return h.contains('class="vevent"') ||
        h.contains("class='vevent'") ||
        h.contains('event-summary') ||
        h.contains('event-start') ||
        h.contains('[event-summary]');
  }

  /// Converts Friendica/Mastodon HTML into clean plain text while preserving
  /// line breaks (`<br>`) and paragraph/block boundaries (`</p>`, `</div>`,
  /// `</li>`, `</blockquote>`, `</h1..6>`, `</tr>`, `<hr>`).
  ///
  /// Plain `html_parser.parse(html).body?.text` concatenates adjacent block
  /// elements and `<br>` tags with no separator at all (turning
  /// `@Raroun<br>Supi` into `@RarounSupi`).
  static String htmlToPlainText(String html) {
    if (html.isEmpty) return '';
    final prepared = html
        .replaceAll('\r\n', '\n')
        .replaceAll('\r', '\n')
        // Explicit line breaks (<br>, <br/>, <br />) — consume optional
        // pretty-print newline immediately following the tag so we don't double it.
        .replaceAll(RegExp(r'<br\s*/?>[ \t]*\n?', caseSensitive: false), '\n')
        // Paragraph / major block closings become a blank-line paragraph break.
        .replaceAll(
          RegExp(
            r'</(?:p|div|blockquote|pre|h[1-6])>[ \t]*\n?',
            caseSensitive: false,
          ),
          '\n\n',
        )
        // List items, table rows, and horizontal rules become a single line break.
        .replaceAll(
          RegExp(r'(?:</(?:li|tr)>|<hr\s*/?>)[ \t]*\n?', caseSensitive: false),
          '\n',
        );
    final doc = html_parser.parse(prepared);
    final raw = (doc.body?.text ?? '').replaceAll('\u00A0', ' ');
    return raw
        .replaceAll(RegExp(r'[ \t]+'), ' ')
        .replaceAll(RegExp(r'[ \t]*\n[ \t]*'), '\n')
        .replaceAll(RegExp(r'\n{3,}'), '\n\n')
        .trim();
  }

  /// Plaintext extract used for FTS5 search indexing, copy-text, and filtering.
  String get plainText {
    final body = htmlToPlainText(richHtml);
    return [effectiveTitle, effectiveContentWarning, body]
        .where((s) => s.trim().isNotEmpty)
        .join('\n')
        .trim();
  }

  /// Compact multi-line preview (e.g. for Notifications): keeps single line
  /// breaks from `<br>` / paragraphs intact without wasting lines on blank gaps.
  String get previewPlainText =>
      plainText.replaceAll(RegExp(r'\n{2,}'), '\n').trim();

  DateTime get lastActivityAt => friendica?.commentedAt ?? createdAt;

  /// Returns `true` if this non-reblogged status was authored by the given local
  /// account — matching by numeric [accountId] first, with a safe fallback on
  /// [acct] / local username so older sessions or empty IDs still allow editing
  /// and deleting own posts & comments.
  bool isAuthoredBy({
    required String? accountId,
    String? acct,
  }) {
    if (reblog != null) return false;
    final aid = (accountId ?? '').trim();
    if (aid.isNotEmpty && account.id.isNotEmpty && account.id == aid) {
      return true;
    }
    final ownAcct = (acct ?? '').trim().toLowerCase();
    if (ownAcct.isEmpty) return false;
    final authorAcct = account.acct.trim().toLowerCase();
    final authorUser = account.username.trim().toLowerCase();
    final ownUser = ownAcct.split('@').first;
    return authorAcct == ownAcct ||
        (!authorAcct.contains('@') && authorAcct.isNotEmpty && authorAcct == ownUser) ||
        (!authorAcct.contains('@') && authorUser.isNotEmpty && authorUser == ownUser);
  }

  FriendicaStatus copyWith({
    String? inReplyToId,
    int? favouritesCount,
    bool? favourited,
    int? reblogsCount,
    bool? reblogged,
    bool? bookmarked,
    bool? muted,
    bool? pinned,
    int? repliesCount,
    FriendicaStatusExtension? friendica,
    FriendicaStatus? reblog,
    PollData? poll,
  }) =>
      FriendicaStatus(
        id: id,
        createdAt: createdAt,
        editedAt: editedAt,
        inReplyToId: inReplyToId ?? this.inReplyToId,
        inReplyToAccountId: inReplyToAccountId,
        inReplyToStatus: inReplyToStatus,
        sensitive: sensitive,
        spoilerText: spoilerText,
        visibility: visibility,
        language: language,
        uri: uri,
        url: url,
        repliesCount: repliesCount ?? this.repliesCount,
        reblogsCount: reblogsCount ?? this.reblogsCount,
        favouritesCount: favouritesCount ?? this.favouritesCount,
        favourited: favourited ?? this.favourited,
        reblogged: reblogged ?? this.reblogged,
        muted: muted ?? this.muted,
        bookmarked: bookmarked ?? this.bookmarked,
        pinned: pinned ?? this.pinned,
        content: content,
        reblog: reblog ?? this.reblog,
        quotedStatus: quotedStatus,
        quotedStatusId: quotedStatusId,
        applicationName: applicationName,
        account: account,
        mediaAttachments: mediaAttachments,
        tags: tags,
        card: card,
        poll: poll ?? this.poll,
        friendica: friendica ?? this.friendica,
      );

  factory FriendicaStatus.fromJson(Map<String, dynamic> json) {
    final reblogRaw = json['reblog'];
    final replyRaw = json['in_reply_to_status'];
    final quoteRaw = json['quote'];
    FriendicaStatus? quoted;
    String? quotedId;
    if (quoteRaw is Map<String, dynamic>) {
      if (quoteRaw['quoted_status'] is Map<String, dynamic>) {
        quoted = FriendicaStatus.fromJson(quoteRaw['quoted_status'] as Map<String, dynamic>);
      }
      quotedId = quoteRaw['quoted_status_id']?.toString();
    }

    final mediaRaw = json['media_attachments'] as List<dynamic>? ?? const [];
    final tagsRaw = json['tags'] as List<dynamic>? ?? const [];
    final cardRaw = json['card'];
    final pollRaw = json['poll'];
    final appRaw = json['application'];
    final friendicaRaw = json['friendica'];

    return FriendicaStatus(
      id: json['id']?.toString() ?? '',
      createdAt: _asDateTime(json['created_at']) ?? DateTime.now().toUtc(),
      editedAt: _asDateTime(json['edited_at']),
      inReplyToId: json['in_reply_to_id']?.toString(),
      inReplyToAccountId: json['in_reply_to_account_id']?.toString(),
      inReplyToStatus: replyRaw is Map<String, dynamic> ? FriendicaStatus.fromJson(replyRaw) : null,
      sensitive: _asBool(json['sensitive']),
      spoilerText: json['spoiler_text']?.toString() ?? '',
      visibility: json['visibility']?.toString() ?? 'public',
      language: json['language']?.toString(),
      uri: json['uri']?.toString() ?? '',
      url: json['url']?.toString(),
      repliesCount: _asInt(json['replies_count']),
      reblogsCount: _asInt(json['reblogs_count']),
      favouritesCount: _asInt(json['favourites_count']),
      favourited: _asBool(json['favourited']),
      reblogged: _asBool(json['reblogged']),
      muted: _asBool(json['muted']),
      bookmarked: _asBool(json['bookmarked']),
      pinned: _asBool(json['pinned']),
      content: json['content']?.toString() ?? '',
      reblog: reblogRaw is Map<String, dynamic> ? FriendicaStatus.fromJson(reblogRaw) : null,
      quotedStatus: quoted,
      quotedStatusId: quotedId,
      applicationName: appRaw is Map<String, dynamic> ? appRaw['name']?.toString() : null,
      account: json['account'] is Map<String, dynamic>
          ? FriendicaAccount.fromJson(json['account'] as Map<String, dynamic>)
          : const FriendicaAccount(id: '', username: 'unknown', acct: 'unknown', displayName: 'Unbekannt'),
      mediaAttachments: mediaRaw
          .whereType<Map<String, dynamic>>()
          .map(MediaAttachment.fromJson)
          .toList(),
      tags: tagsRaw
          .whereType<Map<String, dynamic>>()
          .map((t) => t['name']?.toString() ?? '')
          .where((t) => t.isNotEmpty)
          .toList(),
      card: cardRaw is Map<String, dynamic> && (cardRaw['url']?.toString().isNotEmpty ?? false)
          ? LinkCard.fromJson(cardRaw)
          : null,
      poll: pollRaw is Map<String, dynamic> ? PollData.fromJson(pollRaw) : null,
      friendica: friendicaRaw is Map<String, dynamic>
          ? FriendicaStatusExtension.fromJson(friendicaRaw)
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'created_at': createdAt.toUtc().toIso8601String(),
        'edited_at': editedAt?.toUtc().toIso8601String(),
        'in_reply_to_id': inReplyToId,
        'in_reply_to_account_id': inReplyToAccountId,
        'in_reply_to_status': inReplyToStatus?.toJson(),
        'sensitive': sensitive,
        'spoiler_text': spoilerText,
        'visibility': visibility,
        'language': language,
        'uri': uri,
        'url': url,
        'replies_count': repliesCount,
        'reblogs_count': reblogsCount,
        'favourites_count': favouritesCount,
        'favourited': favourited,
        'reblogged': reblogged,
        'muted': muted,
        'bookmarked': bookmarked,
        'pinned': pinned,
        'content': content,
        'reblog': reblog?.toJson(),
        if (quotedStatus != null || quotedStatusId != null)
          'quote': {
            'state': 'accepted',
            if (quotedStatus != null) 'quoted_status': quotedStatus!.toJson(),
            if (quotedStatusId != null) 'quoted_status_id': quotedStatusId,
          },
        if (applicationName != null) 'application': {'name': applicationName},
        'account': account.toJson(),
        'media_attachments': mediaAttachments.map((m) => m.toJson()).toList(),
        'tags': tags.map((t) => {'name': t}).toList(),
        'card': card?.toJson(),
        'poll': poll?.toJson(),
        'friendica': friendica?.toJson(),
      };
}

class ThreadNode {
  ThreadNode({required this.status, this.depth = 0, List<ThreadNode>? children})
      : children = children ?? [];

  final FriendicaStatus status;
  final int depth;
  final List<ThreadNode> children;
}

class ThreadContext {
  const ThreadContext({
    required this.ancestors,
    required this.descendants,
    this.nextCursor,
  });

  final List<FriendicaStatus> ancestors;
  final List<FriendicaStatus> descendants;
  final String? nextCursor;

  /// Deduplicates thread comments by canonical content ID (`s.reblog?.id ?? s.id`)
  /// so Friendica forum/user reblog wrappers (`ANNOUNCE` of a comment or root post)
  /// never render twice inside a conversation tree.
  ///
  /// Always prefers the unwrapped original comment over a reblog wrapper, drops
  /// reblogs of [rootStatusId], and returns an [aliases] map from dropped IDs
  /// (plus any unwrapped content ID when only a wrapper survived) to the
  /// surviving canonical ID so child replies stay attached to the right parent.
  static ({List<FriendicaStatus> items, Map<String, String> aliases})
      deduplicateDescendants({
    required String rootStatusId,
    required Iterable<FriendicaStatus> descendants,
  }) {
    final canonicalByContentId = <String, FriendicaStatus>{};
    final rawAliases = <String, String>{};
    final order = <String>[];

    for (final s in descendants) {
      if (s.id.isEmpty || s.id == rootStatusId) continue;
      final isReblog = s.reblog != null && s.reblog!.id.isNotEmpty;
      final contentId = isReblog ? s.reblog!.id : s.id;

      if (contentId == rootStatusId) {
        rawAliases[s.id] = rootStatusId;
        continue;
      }

      final existing = canonicalByContentId[contentId];
      if (existing == null) {
        canonicalByContentId[contentId] = s;
        order.add(contentId);
        if (isReblog && s.id != contentId) {
          rawAliases[s.id] = contentId;
        }
      } else {
        final existingIsReblog =
            existing.reblog != null && existing.reblog!.id.isNotEmpty;
        if (existingIsReblog && !isReblog) {
          // Always prefer the unwrapped original over a boost/announce wrapper.
          rawAliases[existing.id] = s.id;
          canonicalByContentId[contentId] = s;
        } else if (s.id != existing.id) {
          rawAliases[s.id] = existing.id;
        }
      }
    }

    // Build final alias map resolving every dropped/wrapped ID to its survivor.
    final directAliases = <String, String>{};
    for (final entry in rawAliases.entries) {
      final droppedId = entry.key;
      final target = entry.value;
      final survivor = canonicalByContentId[target]?.id ?? target;
      if (droppedId != survivor) {
        directAliases[droppedId] = survivor;
      }
    }
    for (final entry in canonicalByContentId.entries) {
      final contentId = entry.key;
      final survivor = entry.value;
      if (survivor.id != contentId) {
        // Only a reblog wrapper survived -> let replies referencing the original
        // content ID attach to that surviving wrapper instead of floating.
        directAliases[contentId] = survivor.id;
      }
    }

    String resolveId(String id) {
      var cur = id;
      final seen = <String>{};
      while (directAliases.containsKey(cur) && seen.add(cur)) {
        cur = directAliases[cur]!;
      }
      return cur;
    }

    final aliases = <String, String>{
      for (final k in directAliases.keys) k: resolveId(k),
    };

    final items = <FriendicaStatus>[];
    for (final contentId in order) {
      final s = canonicalByContentId[contentId]!;
      final parentId = s.inReplyToId;
      if (parentId != null && parentId.isNotEmpty) {
        final resolvedParent = resolveId(parentId);
        if (resolvedParent != parentId) {
          items.add(s.copyWith(inReplyToId: resolvedParent));
          continue;
        }
      }
      items.add(s);
    }

    return (items: items, aliases: aliases);
  }

  /// Returns all ancestor comment IDs inside [descendants] leading up to
  /// [targetStatusId] (excluding [rootStatusId] and [targetStatusId] itself).
  Set<String> ancestorChainIds(String targetStatusId, {String? rootStatusId}) {
    final dedup = deduplicateDescendants(
      rootStatusId: rootStatusId ?? '',
      descendants: descendants,
    );
    final byId = <String, FriendicaStatus>{for (final s in dedup.items) s.id: s};
    final resolvedTarget = dedup.aliases[targetStatusId] ?? targetStatusId;
    final chain = <String>{};
    var cur = byId[resolvedTarget]?.inReplyToId;
    while (cur != null &&
        cur.isNotEmpty &&
        cur != rootStatusId &&
        cur != resolvedTarget &&
        !chain.contains(cur)) {
      if (!byId.containsKey(cur)) break;
      chain.add(cur);
      cur = byId[cur]?.inReplyToId;
    }
    return chain;
  }

  /// Builds a nested comment tree anchored on [rootStatusId].
  List<ThreadNode> buildDescendantTree(String rootStatusId) {
    final dedup = deduplicateDescendants(
      rootStatusId: rootStatusId,
      descendants: descendants,
    );
    final unique = dedup.items;
    final byId = <String, FriendicaStatus>{for (final s in unique) s.id: s};

    final childrenMap = <String, List<FriendicaStatus>>{};
    final topLevel = <FriendicaStatus>[];

    for (final s in unique) {
      final parentId = s.inReplyToId;
      if (parentId == null ||
          parentId.isEmpty ||
          parentId == rootStatusId ||
          parentId == s.id ||
          !byId.containsKey(parentId)) {
        topLevel.add(s);
      } else {
        childrenMap.putIfAbsent(parentId, () => []).add(s);
      }
    }

    final visited = <String>{};
    ThreadNode build(FriendicaStatus s, int depth) {
      visited.add(s.id);
      final kids = childrenMap[s.id] ?? const [];
      return ThreadNode(
        status: s,
        depth: depth,
        children: [
          for (final k in kids)
            if (!visited.contains(k.id)) build(k, depth + 1),
        ],
      );
    }

    final roots = <ThreadNode>[
      for (final s in topLevel)
        if (!visited.contains(s.id)) build(s, 0),
    ];
    // Safety net: surface any malformed cyclic subgraph instead of dropping comments.
    for (final s in unique) {
      if (!visited.contains(s.id)) {
        roots.add(build(s, 0));
      }
    }
    return roots;
  }
}

/// A fully resolved conversation thread anchored on its top-most [root] status,
/// while preserving the originally requested [target] status (e.g. a comment
/// opened from a notification so the UI can highlight and scroll directly to it).
class ResolvedThread {
  const ResolvedThread({
    required this.root,
    required this.target,
    required this.context,
  });

  final FriendicaStatus root;
  final FriendicaStatus target;
  final ThreadContext context;

  /// True when the requested status is a reply/comment within [root]'s thread.
  bool get hasDistinctTarget => target.id != root.id;
}

enum FriendicaListKind { circle, channel, group }

/// Represents an item from `GET /api/v1/lists` — Friendica encodes
/// Circles (numeric), Channels (`channel:*`), and Forums/Groups (`group:*`).
class FriendicaList {
  const FriendicaList({
    required this.id,
    required this.title,
    required this.kind,
    this.repliesPolicy = 'list',
  });

  final String id;
  final String title;
  final FriendicaListKind kind;
  final String repliesPolicy;

  int? get numericCircleId => kind == FriendicaListKind.circle ? int.tryParse(id) : null;

  factory FriendicaList.fromJson(Map<String, dynamic> json) {
    final id = json['id']?.toString() ?? '';
    final FriendicaListKind kind;
    if (id.startsWith('channel:')) {
      kind = FriendicaListKind.channel;
    } else if (id.startsWith('group:')) {
      kind = FriendicaListKind.group;
    } else {
      kind = FriendicaListKind.circle;
    }
    return FriendicaList(
      id: id,
      title: (json['title']?.toString() ?? '').trim(),
      kind: kind,
      repliesPolicy: json['replies_policy']?.toString() ?? 'list',
    );
  }
}

class CircleContact {
  const CircleContact({
    required this.cid,
    required this.name,
    required this.screenName,
    this.avatarUrl = '',
    this.profileUrl = '',
    this.network = '',
  });

  final int cid;
  final String name;
  final String screenName;
  final String avatarUrl;
  final String profileUrl;
  final String network;

  factory CircleContact.fromJson(Map<String, dynamic> json) => CircleContact(
        cid: _asInt(json['cid'], fallback: _asInt(json['id'])),
        name: json['name']?.toString() ?? '',
        screenName: json['screen_name']?.toString() ?? '',
        avatarUrl: json['profile_image_url_https']?.toString() ??
            json['profile_image_url']?.toString() ??
            '',
        profileUrl: json['url']?.toString() ?? '',
        network: json['network']?.toString() ?? '',
      );
}

class FriendicaCircle {
  const FriendicaCircle({
    required this.gid,
    required this.name,
    this.members = const [],
  });

  final int gid;
  final String name;
  final List<CircleContact> members;

  factory FriendicaCircle.fromJson(Map<String, dynamic> json) {
    final usersRaw = json['user'] as List<dynamic>? ?? const [];
    return FriendicaCircle(
      gid: _asInt(json['gid']),
      name: json['name']?.toString() ?? '',
      members: usersRaw
          .whereType<Map<String, dynamic>>()
          .map(CircleContact.fromJson)
          .toList(),
    );
  }
}

class FriendicaEvent {
  const FriendicaEvent({
    required this.id,
    required this.name,
    required this.startTime,
    this.endTime,
    this.descHtml = '',
    this.place = '',
    this.type = 'event',
    this.uri = '',
    this.noFinish = false,
    this.ignored = false,
    this.uid,
    this.cid,
  });

  final int id;
  final String name;
  final DateTime startTime;
  final DateTime? endTime;
  final String descHtml;
  final String place;
  final String type; // 'event' or 'birthday'
  final String uri;
  final bool noFinish;
  final bool ignored;
  final int? uid;
  final int? cid;

  bool get isBirthday => type == 'birthday';

  /// Returns `true` only when this event belongs to the currently logged-in
  /// user (and can therefore be deleted by them).
  ///
  /// In Friendica's `/api/friendica/events` response:
  /// - Contact birthdays have `type == 'birthday'` and a contact `cid > 0`.
  /// - Own events have `cid == 0` (or the user's own self-contact `cid`).
  /// - Shared events from other contacts/servers carry that contact's `cid > 0`
  ///   and/or an external `uri` pointing to another host.
  bool isOwnedBy({
    String? myAccountId,
    String? myInstanceUrl,
  }) {
    if (isBirthday) return false;
    if (uri.isNotEmpty && myInstanceUrl != null && myInstanceUrl.isNotEmpty) {
      final evHost = Uri.tryParse(uri)?.host.toLowerCase() ?? '';
      final myHost = Uri.tryParse(myInstanceUrl)?.host.toLowerCase() ?? '';
      if (evHost.isNotEmpty && myHost.isNotEmpty && evHost != myHost) {
        return false;
      }
    }
    if (cid != null) {
      if (cid == 0) return true;
      final myCid = int.tryParse(myAccountId ?? '');
      if (myCid != null && myCid > 0 && cid == myCid) return true;
      return false;
    }
    return true;
  }

  factory FriendicaEvent.fromJson(Map<String, dynamic> json) {
    final endStr = json['end_time']?.toString() ?? '';
    final parsedEnd = endStr.startsWith('0001-') ? null : _asDateTime(endStr);
    return FriendicaEvent(
      id: _asInt(json['id']),
      name: json['name']?.toString() ?? '',
      startTime: _asDateTime(json['start_time']) ?? DateTime.now().toUtc(),
      endTime: parsedEnd,
      descHtml: json['desc']?.toString() ?? '',
      place: json['place']?.toString() ?? '',
      type: json['type']?.toString() ?? 'event',
      uri: json['uri']?.toString() ?? '',
      noFinish: _asBool(json['nofinish']),
      ignored: _asBool(json['ignore']),
      uid: json['uid'] != null ? _asInt(json['uid']) : null,
      cid: json['cid'] != null ? _asInt(json['cid']) : null,
    );
  }
}

enum EventRsvpChoice { yes, maybe, no }

/// Participant returned in Friendica's `friendica_activities.attendyes|attendmaybe|attendno`.
class EventAttendee {
  const EventAttendee({
    required this.id,
    required this.name,
    required this.screenName,
    this.avatar = '',
    this.url = '',
  });

  final String id;
  final String name;
  final String screenName;
  final String avatar;
  final String url;

  String get displayName => name.isNotEmpty ? name : screenName;

  factory EventAttendee.fromTwitterUserJson(Map<String, dynamic> json) => EventAttendee(
        id: (json['cid'] ?? json['id'] ?? '').toString(),
        name: json['name']?.toString() ?? '',
        screenName: json['screen_name']?.toString() ?? '',
        avatar: json['profile_image_url_https']?.toString() ??
            json['profile_image_url']?.toString() ??
            '',
        url: json['url']?.toString() ?? json['statusnet_profile_url']?.toString() ?? '',
      );
}

/// Attendance state for a Friendica event post (`attendyes` / `attendmaybe` / `attendno`).
class EventAttendance {
  const EventAttendance({
    required this.statusId,
    this.yes = const [],
    this.maybe = const [],
    this.no = const [],
  });

  final String statusId;
  final List<EventAttendee> yes;
  final List<EventAttendee> maybe;
  final List<EventAttendee> no;

  int get totalResponses => yes.length + maybe.length + no.length;

  /// Resolves the logged-in user's active RSVP choice (if any).
  EventRsvpChoice? myChoice({
    String? myAccountId,
    String? myUsername,
    String? myAcct,
  }) {
    final idLower = (myAccountId ?? '').trim().toLowerCase();
    final userLower = (myUsername ?? '').trim().toLowerCase();
    final acctShort = (myAcct ?? '').trim().toLowerCase().split('@').first;

    bool matches(EventAttendee a) {
      if (idLower.isNotEmpty && a.id.trim().toLowerCase() == idLower) return true;
      final sn = a.screenName.trim().toLowerCase();
      if (userLower.isNotEmpty && sn == userLower) return true;
      if (acctShort.isNotEmpty && sn == acctShort) return true;
      return false;
    }

    if (yes.any(matches)) return EventRsvpChoice.yes;
    if (maybe.any(matches)) return EventRsvpChoice.maybe;
    if (no.any(matches)) return EventRsvpChoice.no;
    return null;
  }

  factory EventAttendance.fromTwitterStatusJson(
    Map<String, dynamic> statusJson, {
    String fallbackStatusId = '',
  }) {
    final inner = statusJson['status'] is Map
        ? Map<String, dynamic>.from(statusJson['status'] as Map)
        : statusJson;
    final id = (inner['id'] ?? fallbackStatusId).toString();
    final acts = inner['friendica_activities'];
    if (acts is! Map) {
      return EventAttendance(statusId: id);
    }

    List<EventAttendee> parseList(String key) {
      final raw = acts[key];
      if (raw is! List) return const [];
      return raw
          .whereType<Map>()
          .map((m) => EventAttendee.fromTwitterUserJson(Map<String, dynamic>.from(m)))
          .toList();
    }

    return EventAttendance(
      statusId: id,
      yes: parseList('attendyes'),
      maybe: parseList('attendmaybe'),
      no: parseList('attendno'),
    );
  }
}

class FriendicaPhotoAlbum {
  const FriendicaPhotoAlbum({
    required this.name,
    required this.count,
    this.created,
    this.isLocalDraft = false,
  });

  final String name;
  final int count;
  final DateTime? created;

  /// True for locally created empty albums that haven't received their first photo yet
  /// (Friendica persists an album server-side as soon as the first photo enters it).
  final bool isLocalDraft;

  factory FriendicaPhotoAlbum.fromJson(Map<String, dynamic> json) => FriendicaPhotoAlbum(
        name: json['name']?.toString() ?? '',
        count: _asInt(json['count']),
        created: _asDateTime(json['created']),
      );
}

class FriendicaPhotoScale {
  const FriendicaPhotoScale({
    required this.scale,
    required this.link,
    this.width = 0,
    this.height = 0,
    this.sizeBytes = 0,
  });

  final int scale;
  final String link;
  final int width;
  final int height;
  final int sizeBytes;

  factory FriendicaPhotoScale.fromJson(Map<String, dynamic> json) => FriendicaPhotoScale(
        scale: _asInt(json['scale']),
        link: json['link']?.toString() ?? '',
        width: _asInt(json['width']),
        height: _asInt(json['height']),
        sizeBytes: _asInt(json['size']),
      );
}

class FriendicaPhoto {
  const FriendicaPhoto({
    required this.id,
    required this.album,
    required this.filename,
    required this.thumbUrl,
    required this.fullUrl,
    this.title = '',
    this.desc = '',
    this.mimeType = '',
    this.mediaId,
    this.width = 0,
    this.height = 0,
    this.dataSize = 0,
    this.created,
    this.allowCid = '',
    this.denyCid = '',
    this.allowGid = '',
    this.denyGid = '',
    this.scales = const [],
  });

  final String id;
  final String album;
  final String filename;
  final String thumbUrl;
  final String fullUrl;
  final String title;
  final String desc;
  final String mimeType;
  final int? mediaId;
  final int width;
  final int height;
  final int dataSize;
  final DateTime? created;
  final String allowCid;
  final String denyCid;
  final String allowGid;
  final String denyGid;
  final List<FriendicaPhotoScale> scales;

  bool get isPrivate =>
      allowCid.trim().isNotEmpty ||
      denyCid.trim().isNotEmpty ||
      allowGid.trim().isNotEmpty ||
      denyGid.trim().isNotEmpty;

  List<int> get allowGidList => _parseAngleIds(allowGid);
  List<int> get denyGidList => _parseAngleIds(denyGid);

  int get effectiveSizeBytes {
    if (dataSize > 0) return dataSize;
    if (scales.isNotEmpty) {
      return scales.map((s) => s.sizeBytes).fold<int>(0, (a, b) => b > a ? b : a);
    }
    return 0;
  }

  int get effectiveWidth {
    if (width > 0) return width;
    if (scales.isNotEmpty) {
      return scales.map((s) => s.width).fold<int>(0, (a, b) => b > a ? b : a);
    }
    return 0;
  }

  int get effectiveHeight {
    if (height > 0) return height;
    if (scales.isNotEmpty) {
      return scales.map((s) => s.height).fold<int>(0, (a, b) => b > a ? b : a);
    }
    return 0;
  }

  String get formattedSize {
    final bytes = effectiveSizeBytes;
    if (bytes <= 0) return '—';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(0)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  bool get isGif {
    final m = mimeType.toLowerCase();
    final f = filename.toLowerCase();
    final u = fullUrl.toLowerCase();
    return m == 'image/gif' || f.endsWith('.gif') || u.endsWith('.gif');
  }

  /// Best preview URL (`scale 1` or `scale 2`) for Friendica clickable BBCode
  /// (`Post\Media::isLinkToPhoto` expects `-0.`, `-1.`, or `-2.`).
  /// Animated GIFs always keep scale `0` (`fullUrl`) so frames don't break.
  String get bbcodePreviewUrl {
    if (isGif) return fullUrl;
    for (final wantedScale in const [1, 2]) {
      for (final s in scales) {
        if (s.scale == wantedScale && s.link.trim().isNotEmpty) {
          return s.link.trim();
        }
      }
    }
    return fullUrl;
  }

  String get bbcode => buildFriendicaImageBbcode(
        fullUrl: fullUrl,
        previewUrl: bbcodePreviewUrl,
        description: desc,
      );

  FriendicaPhoto copyWith({
    String? album,
    String? desc,
    String? allowCid,
    String? denyCid,
    String? allowGid,
    String? denyGid,
  }) =>
      FriendicaPhoto(
        id: id,
        album: album ?? this.album,
        filename: filename,
        thumbUrl: thumbUrl,
        fullUrl: fullUrl,
        title: title,
        desc: desc ?? this.desc,
        mimeType: mimeType,
        mediaId: mediaId,
        width: width,
        height: height,
        dataSize: dataSize,
        created: created,
        allowCid: allowCid ?? this.allowCid,
        denyCid: denyCid ?? this.denyCid,
        allowGid: allowGid ?? this.allowGid,
        denyGid: denyGid ?? this.denyGid,
        scales: scales,
      );

  static List<int> _parseAngleIds(String raw) {
    final matches = RegExp(r'<(\d+)>').allMatches(raw);
    return matches.map((m) => int.parse(m.group(1)!)).toList();
  }

  factory FriendicaPhoto.fromJson(Map<String, dynamic> json) {
    final rawScales = (json['scales'] as List<dynamic>? ?? const [])
        .whereType<Map<String, dynamic>>()
        .where((s) => (s['link']?.toString().isNotEmpty ?? false))
        .map(FriendicaPhotoScale.fromJson)
        .toList();

    // Sort scales by width descending (and prefer scale 0 original on tie)
    rawScales.sort((a, b) {
      final wCmp = b.width.compareTo(a.width);
      return wCmp != 0 ? wCmp : a.scale.compareTo(b.scale);
    });

    final mime = json['type']?.toString() ?? '';
    final fname = json['filename']?.toString() ?? '';
    final fallbackThumb = json['thumb']?.toString() ?? '';
    final linkList = json['link'] is List ? (json['link'] as List<dynamic>) : const [];
    final fallbackLink =
        linkList.isNotEmpty ? linkList.first.toString() : fallbackThumb;

    // Prefer original scale 0 if present (critical for animated GIFs!)
    FriendicaPhotoScale? originalScale;
    for (final s in rawScales) {
      if (s.scale == 0) {
        originalScale = s;
        break;
      }
    }
    final full = originalScale?.link ??
        (rawScales.isNotEmpty ? rawScales.first.link : fallbackLink);

    final isGifPhoto = mime.toLowerCase() == 'image/gif' ||
        fname.toLowerCase().endsWith('.gif') ||
        full.toLowerCase().endsWith('.gif');

    // For animated GIFs, Friendica's resized scales (scale > 0) can have broken frame
    // disposal/offsets and jump erratically — always use the original fullUrl.
    String thumb = isGifPhoto ? full : fallbackThumb;
    if (!isGifPhoto) {
      for (final s in rawScales.reversed) {
        if (s.width >= 240) {
          thumb = s.link;
          break;
        }
      }
    }
    if (thumb.isEmpty) thumb = full;

    return FriendicaPhoto(
      id: json['id']?.toString() ?? '',
      album: json['album']?.toString() ?? '',
      filename: json['filename']?.toString() ?? '',
      thumbUrl: thumb,
      fullUrl: full,
      title: json['title']?.toString() ?? '',
      desc: json['desc']?.toString() ?? '',
      mimeType: json['type']?.toString() ?? '',
      mediaId: (json['media-id'] as num?)?.toInt(),
      width: _asInt(json['width']),
      height: _asInt(json['height']),
      dataSize: _asInt(json['datasize']),
      created: _asDateTime(json['created']),
      allowCid: json['allow_cid']?.toString() ?? '',
      denyCid: json['deny_cid']?.toString() ?? '',
      allowGid: json['allow_gid']?.toString() ?? '',
      denyGid: json['deny_gid']?.toString() ?? '',
      scales: rawScales,
    );
  }
}

class FriendicaPhotoDetail {
  const FriendicaPhotoDetail({
    required this.photo,
    this.rightsMismatch = false,
    this.likesCount = 0,
    this.dislikesCount = 0,
    this.commentsCount = 0,
    this.commentExcerpts = const [],
  });

  final FriendicaPhoto photo;
  final bool rightsMismatch;
  final int likesCount;
  final int dislikesCount;
  final int commentsCount;
  final List<({String id, String author, String text, String createdAt})> commentExcerpts;
}

class FriendicaDirectMessage {
  const FriendicaDirectMessage({
    required this.id,
    required this.text,
    required this.createdAt,
    required this.senderId,
    required this.senderName,
    required this.senderScreenName,
    required this.recipientId,
    required this.recipientName,
    required this.recipientScreenName,
    this.senderCid = 0,
    this.recipientCid = 0,
    this.title = '',
    this.senderAvatar = '',
    this.recipientAvatar = '',
    this.uri = '',
    this.parentUri = '',
    this.seen = true,
  });

  final int id;
  final String title;
  final String text;
  final DateTime createdAt;
  final int senderId;
  /// User-scoped Friendica `contact.id` (`sender['cid']`) required for ACLs (`allow_cid`).
  final int senderCid;
  final String senderName;
  final String senderScreenName;
  final String senderAvatar;
  final int recipientId;
  /// User-scoped Friendica `contact.id` (`recipient['cid']`) required for ACLs (`allow_cid`).
  final int recipientCid;
  final String recipientName;
  final String recipientScreenName;
  final String recipientAvatar;
  final String uri;
  final String parentUri;
  final bool seen;

  /// Canonical conversation thread URI: replies carry `friendica_parent_uri`
  /// pointing to the root message's `friendica_uri`; root messages have an empty
  /// `parentUri` and identify the thread via their own `uri`.
  String get threadUri => parentUri.isNotEmpty ? parentUri : uri;

  FriendicaDirectMessage copyWith({bool? seen}) => FriendicaDirectMessage(
        id: id,
        title: title,
        text: text,
        createdAt: createdAt,
        senderId: senderId,
        senderCid: senderCid,
        senderName: senderName,
        senderScreenName: senderScreenName,
        senderAvatar: senderAvatar,
        recipientId: recipientId,
        recipientCid: recipientCid,
        recipientName: recipientName,
        recipientScreenName: recipientScreenName,
        recipientAvatar: recipientAvatar,
        uri: uri,
        parentUri: parentUri,
        seen: seen ?? this.seen,
      );

  /// Clean single-line preview text for the conversation sidebar list
  /// (strips HTML tags from `getText=html` and replaces embedded `<img>` with `📷 Bild`).
  String get previewPlainText {
    if (text.isEmpty) return '';
    final hasImg = RegExp(r'<img\b|\[img', caseSensitive: false).hasMatch(text);
    var cleaned = text
        .replaceAll(RegExp(r'<img\b[^>]*>', caseSensitive: false), ' 📷 Bild ')
        .replaceAll(RegExp(r'<br\s*/?>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'</p\s*>', caseSensitive: false), ' ')
        .replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#039;', "'")
        .replaceAll('&#39;', "'")
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    if (cleaned.isEmpty && hasImg) return '📷 Bild';
    return cleaned;
  }

  factory FriendicaDirectMessage.fromJson(Map<String, dynamic> json) {
    final sender = json['sender'] as Map<String, dynamic>? ?? const {};
    final recipient = json['recipient'] as Map<String, dynamic>? ?? const {};
    return FriendicaDirectMessage(
      id: _asInt(json['id']),
      title: json['title']?.toString() ?? '',
      text: json['text']?.toString() ?? '',
      createdAt: _asDateTime(json['created_at']) ?? DateTime.now().toUtc(),
      senderId: _asInt(json['sender_id'], fallback: _asInt(sender['cid'])),
      senderCid: _asInt(sender['cid']),
      senderName: sender['name']?.toString() ?? json['sender_screen_name']?.toString() ?? '',
      senderScreenName: json['sender_screen_name']?.toString() ?? sender['screen_name']?.toString() ?? '',
      senderAvatar: sender['profile_image_url_https']?.toString() ?? sender['profile_image_url']?.toString() ?? '',
      recipientId: _asInt(json['recipient_id'], fallback: _asInt(recipient['cid'])),
      recipientCid: _asInt(recipient['cid']),
      recipientName: recipient['name']?.toString() ?? json['recipient_screen_name']?.toString() ?? '',
      recipientScreenName: json['recipient_screen_name']?.toString() ?? recipient['screen_name']?.toString() ?? '',
      recipientAvatar: recipient['profile_image_url_https']?.toString() ?? recipient['profile_image_url']?.toString() ?? '',
      uri: json['friendica_uri']?.toString() ?? json['uri']?.toString() ?? '',
      parentUri: json['friendica_parent_uri']?.toString() ??
          json['friendica_parenturi']?.toString() ??
          '',
      seen: _asBool(json['friendica_seen'], fallback: true),
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'text': text,
        'created_at': createdAt.toUtc().toIso8601String(),
        'sender_id': senderId,
        'sender_screen_name': senderScreenName,
        'sender': {
          'cid': senderCid,
          'name': senderName,
          'screen_name': senderScreenName,
          'profile_image_url_https': senderAvatar,
        },
        'recipient_id': recipientId,
        'recipient_screen_name': recipientScreenName,
        'recipient': {
          'cid': recipientCid,
          'name': recipientName,
          'screen_name': recipientScreenName,
          'profile_image_url_https': recipientAvatar,
        },
        'friendica_uri': uri,
        'friendica_parent_uri': parentUri,
        'friendica_seen': seen,
      };

  /// Resolves the conversation partner (peer) relative to [myUsername].
  ({int id, int cid, String name, String screenName, String avatar}) peerFor(String myUsername) {
    final isMeSender = senderScreenName.toLowerCase() == myUsername.toLowerCase();
    if (isMeSender) {
      return (
        id: recipientId,
        cid: recipientCid,
        name: recipientName.isNotEmpty ? recipientName : recipientScreenName,
        screenName: recipientScreenName,
        avatar: recipientAvatar,
      );
    }
    return (
      id: senderId,
      cid: senderCid,
      name: senderName.isNotEmpty ? senderName : senderScreenName,
      screenName: senderScreenName,
      avatar: senderAvatar,
    );
  }
}

class FriendicaNotification {
  const FriendicaNotification({
    required this.id,
    required this.type,
    required this.createdAt,
    required this.account,
    this.status,
    this.dismissed = false,
    this.companionIds = const [],
  });

  final String id;
  final String type; // mention, status, reblog, follow, follow_request, favourite, poll
  final DateTime createdAt;
  final FriendicaAccount account;
  final FriendicaStatus? status;
  final bool dismissed;

  /// Additional native Friendica `notify.id` values merged into this notification
  /// (e.g. when `/api/v1/notifications` and `/api/friendica/notification` report
  /// the same reply under different IDs) so dismissing marks all of them seen.
  final List<String> companionIds;

  FriendicaNotification copyWith({
    bool? dismissed,
    List<String>? companionIds,
  }) =>
      FriendicaNotification(
        id: id,
        type: type,
        createdAt: createdAt,
        account: account,
        status: status,
        dismissed: dismissed ?? this.dismissed,
        companionIds: companionIds ?? this.companionIds,
      );

  factory FriendicaNotification.fromJson(Map<String, dynamic> json) {
    final statusRaw = json['status'];
    return FriendicaNotification(
      id: json['id']?.toString() ?? '',
      type: json['type']?.toString() ?? 'mention',
      createdAt: _asDateTime(json['created_at']) ?? DateTime.now().toUtc(),
      account: json['account'] is Map<String, dynamic>
          ? FriendicaAccount.fromJson(json['account'] as Map<String, dynamic>)
          : const FriendicaAccount(id: '', username: 'unknown', acct: 'unknown', displayName: 'Unbekannt'),
      status: statusRaw is Map<String, dynamic> ? FriendicaStatus.fromJson(statusRaw) : null,
      dismissed: _asBool(json['dismissed']),
    );
  }
}

/// Alert category preferences sent to `/api/v1/push/subscription` (`data[alerts]`).
class PushAlertsConfig {
  const PushAlertsConfig({
    this.mention = true,
    this.favourite = true,
    this.reblog = true,
    this.follow = true,
    this.followRequest = true,
    this.poll = true,
    this.status = false,
  });

  final bool mention;
  final bool favourite;
  final bool reblog;
  final bool follow;
  final bool followRequest;
  final bool poll;
  final bool status;

  Map<String, bool> toApiJson() => {
        'mention': mention,
        'favourite': favourite,
        'reblog': reblog,
        'follow': follow,
        'follow_request': followRequest,
        'poll': poll,
        'status': status,
      };

  factory PushAlertsConfig.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const PushAlertsConfig();
    return PushAlertsConfig(
      mention: _asBool(json['mention'], fallback: true),
      favourite: _asBool(json['favourite'], fallback: true),
      reblog: _asBool(json['reblog'], fallback: true),
      follow: _asBool(json['follow'], fallback: true),
      followRequest: _asBool(json['follow_request'], fallback: true),
      poll: _asBool(json['poll'], fallback: true),
      status: _asBool(json['status'], fallback: false),
    );
  }

  PushAlertsConfig copyWith({
    bool? mention,
    bool? favourite,
    bool? reblog,
    bool? follow,
    bool? followRequest,
    bool? poll,
    bool? status,
  }) =>
      PushAlertsConfig(
        mention: mention ?? this.mention,
        favourite: favourite ?? this.favourite,
        reblog: reblog ?? this.reblog,
        follow: follow ?? this.follow,
        followRequest: followRequest ?? this.followRequest,
        poll: poll ?? this.poll,
        status: status ?? this.status,
      );

  bool matchesNotificationType(String type) {
    return switch (type.toLowerCase()) {
      'mention' || 'comment' || 'reply' => mention,
      'favourite' || 'like' => favourite,
      'reblog' || 'boost' || 'reshare' => reblog,
      'follow' => follow,
      'follow_request' => followRequest,
      'poll' => poll,
      'status' => status,
      _ => true,
    };
  }

  @override
  bool operator ==(Object other) =>
      other is PushAlertsConfig &&
      other.mention == mention &&
      other.favourite == favourite &&
      other.reblog == reblog &&
      other.follow == follow &&
      other.followRequest == followRequest &&
      other.poll == poll &&
      other.status == status;

  @override
  int get hashCode =>
      Object.hash(mention, favourite, reblog, follow, followRequest, poll, status);
}

/// Active WebPush subscription returned by `/api/v1/push/subscription`.
class PushSubscriptionInfo {
  const PushSubscriptionInfo({
    required this.id,
    required this.endpoint,
    this.serverKey = '',
    this.alerts = const PushAlertsConfig(),
  });

  final String id;
  final String endpoint;
  final String serverKey;
  final PushAlertsConfig alerts;

  factory PushSubscriptionInfo.fromJson(Map<String, dynamic> json) {
    final alertsRaw = json['alerts'];
    return PushSubscriptionInfo(
      id: (json['id'] ?? '').toString(),
      endpoint: json['endpoint']?.toString() ?? '',
      serverKey: json['server_key']?.toString() ?? '',
      alerts: alertsRaw is Map
          ? PushAlertsConfig.fromJson(Map<String, dynamic>.from(alertsRaw))
          : const PushAlertsConfig(),
    );
  }
}

class PrivacyPreset {
  const PrivacyPreset({
    required this.id,
    required this.name,
    this.allowGids = const [],
    this.allowCids = const [],
    this.denyGids = const [],
    this.denyCids = const [],
  });

  final String id;
  final String name;
  final List<int> allowGids;
  final List<int> allowCids;
  final List<int> denyGids;
  final List<int> denyCids;
}

class LocalFilterRule {
  const LocalFilterRule({
    required this.id,
    required this.name,
    required this.pattern,
    this.isRegex = false,
    this.target = 'content', // content | author | network
    this.enabled = true,
  });

  final String id;
  final String name;
  final String pattern;
  final bool isRegex;
  final String target;
  final bool enabled;

  bool matches(FriendicaStatus status) {
    if (!enabled || pattern.trim().isEmpty) return false;
    final display = status.displayStatus;
    final haystack = switch (target) {
      'author' => '${display.account.displayName} ${display.account.acct} ${display.account.username}',
      'network' => '${display.friendica?.network ?? ''} ${display.friendica?.platform ?? ''}',
      _ => display.plainText,
    };
    if (isRegex) {
      try {
        return RegExp(pattern, caseSensitive: false).hasMatch(haystack);
      } catch (_) {
        return false;
      }
    }
    return haystack.toLowerCase().contains(pattern.toLowerCase());
  }
}

class PostDraft {
  const PostDraft({
    required this.id,
    required this.accountId,
    required this.title,
    required this.spoilerText,
    required this.body,
    required this.visibility,
    required this.updatedAt,
    this.inReplyToId,
    this.quoteId,
    this.allowGids = const [],
    this.allowCids = const [],
    this.denyGids = const [],
    this.denyCids = const [],
  });

  final String id;
  final String accountId;
  final String title;
  final String spoilerText;
  final String body;
  final String visibility;
  final DateTime updatedAt;
  final String? inReplyToId;
  final String? quoteId;
  final List<int> allowGids;
  final List<int> allowCids;
  final List<int> denyGids;
  final List<int> denyCids;
}

int _asInt(dynamic v, {int fallback = 0}) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v) ?? fallback;
  return fallback;
}

bool _asBool(dynamic v, {bool fallback = false}) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final lower = v.toLowerCase();
    if (lower == 'true' || lower == '1') return true;
    if (lower == 'false' || lower == '0' || lower.isEmpty) return false;
  }
  return fallback;
}

List<int> _asIntList(dynamic v) {
  if (v is List) {
    return v.map((e) => _asInt(e, fallback: -1)).where((e) => e >= 0).toList();
  }
  return const [];
}

DateTime? _asDateTime(dynamic v) {
  if (v == null) return null;
  final s = v.toString().trim();
  if (s.isEmpty || s.startsWith('0000-') || s.startsWith('0001-')) return null;
  // ISO-8601 or Friendica MySQL UTC "YYYY-MM-DD HH:MM:SS"
  var normalized = s.contains('T') ? s : s.replaceFirst(' ', 'T');
  // Bare MySQL timestamps from Friendica (without Z or ±HH:MM offset) are UTC;
  // append 'Z' so DateTime.tryParse doesn't misinterpret them as local time.
  final hasTz = RegExp(r'(?:[Zz]|[+-]\d{2}:?\d{2})$').hasMatch(normalized);
  if (!hasTz && RegExp(r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}').hasMatch(normalized)) {
    normalized = '${normalized}Z';
  }
  final parsed = DateTime.tryParse(normalized);
  if (parsed != null) return parsed.toUtc();
  // Twitter RFC-2822 format: "Wed May 23 06:01:13 +0000 2007"
  return _parseTwitterDate(s);
}

DateTime? _parseTwitterDate(String raw) {
  const months = {
    'Jan': 1, 'Feb': 2, 'Mar': 3, 'Apr': 4, 'May': 5, 'Jun': 6,
    'Jul': 7, 'Aug': 8, 'Sep': 9, 'Oct': 10, 'Nov': 11, 'Dec': 12,
  };
  final parts = raw.split(RegExp(r'\s+'));
  if (parts.length < 6) return null;
  final month = months[parts[1]];
  final day = int.tryParse(parts[2]);
  final time = parts[3].split(':');
  final year = int.tryParse(parts[5]);
  if (month == null || day == null || year == null || time.length != 3) return null;
  return DateTime.utc(
    year,
    month,
    day,
    int.tryParse(time[0]) ?? 0,
    int.tryParse(time[1]) ?? 0,
    int.tryParse(time[2]) ?? 0,
  );
}
