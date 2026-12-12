// SPDX-License-Identifier: AGPL-3.0-or-later

import 'package:flutter_svg/flutter_svg.dart';
import 'package:material_ui/material_ui.dart';

/// Official Friendica platform/network SVG logo renderer.
///
/// Faithfully ports `Friendica\Content\ContactSelector::networkToSVG()` from the
/// Friendica source (`src/Content/ContactSelector.php`) using Friendica's own
/// AGPL-licensed `images/platforms/{color,black}/*.svg` vector set (130 platforms).
class PlatformLogo extends StatelessWidget {
  const PlatformLogo({
    super.key,
    this.platform,
    this.network,
    this.size = 18,
    this.showTooltip = true,
  });

  final String? platform;
  final String? network;
  final double size;
  final bool showTooltip;

  static const Set<String> _colorSvgs = {
    'aardwolf', 'activitypods', 'activitypub', 'akkoma', 'atprotocol', 'bluesky',
    'chuckya', 'decodon', 'discourse', 'eurosky', 'fedify', 'firefish', 'flipboard',
    'friendica', 'gitlab', 'gnusocial', 'iceshrimp', 'kookie', 'loops', 'mastodon',
    'mbin', 'misskey', 'neodb', 'newsmast', 'nodebb', 'northsky', 'peertube',
    'pixelfed', 'pleroma', 'rss', 'sharky', 'tumblr', 'vervis', 'vocata',
    'wordpress', 'wsocial',
  };

  static const Set<String> _monoSvgs = {
    'anfora', 'awakari', 'azorius', 'blacksky', 'bonfire', 'bookwyrm', 'bridgy_fed',
    'brighteon_social', 'brutalinks', 'calckey', 'castopod', 'catodon', 'chatter_net',
    'clubsall', 'communecter', 'diaspora', 'dolphin', 'drupal', 'email', 'emissary',
    'epicyon', 'f2ap', 'fedibird', 'flohmarkt', 'forgefriends', 'forgejo', 'forte',
    'foundkey', 'funkwhale', 'gancio', 'gath.io', 'ghost', 'glitch-soc', 'glitchsoc',
    'gnu_social', 'go-fed', 'goblin', 'gotosocial', 'greatape', 'guppe', 'hollo',
    'hometown', 'honk', 'hubzilla', 'juick', 'kazarma', 'kbin', 'kepi', 'kitsune',
    'kmyblue', 'ktistec', 'lemmy', 'micro.blog', 'minds', 'mistpark', 'mitra',
    'mobilizon', 'nextcloud_social', 'osada', 'owncast', 'piefed', 'pinetta', 'plume',
    'postmarks', 'prismo', 'pump-io', 'rebased', 'redmatrix', 'reel2bits', 'ruffy',
    'sakura', 'seppo', 'shadowfacts', 'shuttlecraft', 'smilodon', 'smithereen', 'snac',
    'soapbox', 'socialhome', 'streams', 'sublinks', 'sutty', 'takahe', 'takesama',
    'threads', 'vernissage', 'vidzy', 'wafrn', 'wildebeest', 'write.as', 'writefreely',
    'wxwclub', 'xwiki', 'zap',
  };

  static const Map<String, String> _networkToSlug = {
    'apub': 'activitypub',
    'activitypub': 'activitypub',
    'at': 'atprotocol',
    'atproto': 'atprotocol',
    'at protocol': 'atprotocol',
    'at protokoll': 'atprotocol',
    'dfrn': 'friendica',
    'dias': 'diaspora',
    'diaspora': 'diaspora',
    'diaspora2': 'diaspora',
    'disc': 'discourse',
    'discourse': 'discourse',
    'feed': 'rss',
    'rss': 'rss',
    'mail': 'email',
    'email': 'email',
    'e-mail': 'email',
    'pump': 'pump-io',
    'pumpio': 'pump-io',
    'tumb': 'tumblr',
    'tumblr': 'tumblr',
    'zot': 'hubzilla',
    'zot6': 'hubzilla',
  };

  static const Map<String, String> _platformAliases = {
    'brighteon': 'brighteon_social',
    'bridgy-fed': 'bridgy_fed',
    'bsky': 'bluesky',
    'friendika': 'friendica',
    'gathio': 'gath.io',
    'gnu social': 'gnusocial',
    'gnu_social': 'gnusocial',
    'guppe groups': 'guppe',
    'microblog': 'micro.blog',
    'microblogpub': 'micro.blog',
    'nextcloud': 'nextcloud_social',
    'red': 'redmatrix',
    'sharkey': 'sharky',
    'sutty-distributed-press': 'sutty',
    'takahē': 'takahe',
  };

  /// Resolves `(assetPath, isColor, displayLabel)` exactly like Friendica's `networkToSVG()`.
  static ({String? assetPath, bool isColor, String label}) resolve({
    String? platform,
    String? network,
  }) {
    final rawPlat = (platform ?? '').trim();
    final rawNet = (network ?? '').trim();
    final netLower = rawNet.toLowerCase();
    final platLower = rawPlat.toLowerCase();

    // 1. Network fallback slug
    String slug = _networkToSlug[netLower] ?? '';

    // 2. Platform overrides network if known in Friendica's SVG catalog
    if (platLower.isNotEmpty) {
      final aliased = _platformAliases[platLower] ?? platLower.replaceAll(' ', '_');
      if (_colorSvgs.contains(aliased) || _monoSvgs.contains(aliased)) {
        slug = aliased;
      } else if (_colorSvgs.contains(platLower) || _monoSvgs.contains(platLower)) {
        slug = platLower;
      } else {
        // Substring check for versioned platform strings like "Mastodon 4.3" or "Friendica 2026.08"
        final firstWord = platLower.split(RegExp(r'[\s/\(]')).first;
        final mapped = _platformAliases[firstWord] ?? firstWord;
        if (_colorSvgs.contains(mapped) || _monoSvgs.contains(mapped)) {
          slug = mapped;
        }
      }
    }

    final displayLabel = rawPlat.isNotEmpty
        ? rawPlat
        : switch (slug) {
            'friendica' => 'Friendica',
            'activitypub' => 'ActivityPub',
            'atprotocol' => 'AT Protocol',
            'diaspora' => 'Diaspora',
            'rss' => 'RSS / Feed',
            'email' => 'E-Mail',
            'hubzilla' => 'Hubzilla',
            '' => rawNet.toUpperCase(),
            _ => '${slug[0].toUpperCase()}${slug.substring(1)}',
          };

    if (slug.isEmpty) {
      return (assetPath: null, isColor: false, label: displayLabel);
    }
    if (_colorSvgs.contains(slug)) {
      return (
        assetPath: 'assets/platforms/color/$slug.svg',
        isColor: true,
        label: displayLabel,
      );
    }
    if (_monoSvgs.contains(slug)) {
      return (
        assetPath: 'assets/platforms/mono/$slug.svg',
        isColor: false,
        label: displayLabel,
      );
    }
    return (assetPath: null, isColor: false, label: displayLabel);
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final info = resolve(platform: platform, network: network);

    Widget iconWidget;
    if (info.assetPath != null) {
      iconWidget = SvgPicture.asset(
        info.assetPath!,
        width: size,
        height: size,
        colorFilter: info.isColor
            ? null
            : ColorFilter.mode(cs.onSurface.withValues(alpha: 0.85), BlendMode.srcIn),
      );
    } else {
      iconWidget = Icon(Icons.public_rounded, size: size, color: cs.onSurfaceVariant);
    }

    if (!showTooltip || info.label.isEmpty) return iconWidget;
    return Tooltip(message: info.label, child: iconWidget);
  }
}
