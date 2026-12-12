// SPDX-License-Identifier: AGPL-3.0-or-later

/// Parses Friendica's RFC 5988 `Link` pagination headers.
///
/// Works for BOTH:
/// - `friendica_order=id` (numeric `max_id` / `min_id`)
/// - `friendica_order=commented|created|received|changed|edited`
///   (URL-encoded ISO-8601 UTC timestamps like `2026-12-10T21%3A49%3A46.000Z`).
class LinkHeaderPagination {
  const LinkHeaderPagination({this.nextMaxId, this.prevMinId});

  final String? nextMaxId;
  final String? prevMinId;

  static LinkHeaderPagination parse(String? linkHeader) {
    if (linkHeader == null || linkHeader.trim().isEmpty) {
      return const LinkHeaderPagination();
    }

    String? nextMaxId;
    String? prevMinId;

    final matches = RegExp(r'<([^>]+)>\s*;\s*rel="([^"]+)"').allMatches(linkHeader);
    for (final match in matches) {
      final urlStr = match.group(1);
      final rel = match.group(2);
      if (urlStr == null || rel == null) continue;
      final uri = Uri.tryParse(urlStr);
      if (uri == null) continue;
      if (rel == 'next') {
        nextMaxId = uri.queryParameters['max_id'];
      } else if (rel == 'prev') {
        prevMinId = uri.queryParameters['min_id'] ?? uri.queryParameters['since_id'];
      }
    }

    return LinkHeaderPagination(nextMaxId: nextMaxId, prevMinId: prevMinId);
  }
}
