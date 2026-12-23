// SPDX-License-Identifier: AGPL-3.0-or-later

import 'dart:async';
import 'dart:io';

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:media_kit_video/media_kit_video.dart' as mk_video;
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

import '../core/l10n/app_l10n.dart';

/// Click-to-play video card with native **HLS (`.m3u8`), MP4, WebM & GIFV**
/// inline playback across all platforms:
///
/// - **Android (ExoPlayer), iOS & macOS (AVPlayer)**: Flutter's official
///   `video_player` plugin (zero `libmpv` bloat on mobile/Apple).
/// - **Windows & Linux (`libmpv` via `media_kit`)**: GPU-textured native inline
///   playback with zero CORS/proxy quirks. On Linux systems without `libmpv2`
///   installed, gracefully falls back to opening the stream externally.
class NativeVideoPlayerCard extends StatefulWidget {
  const NativeVideoPlayerCard({
    super.key,
    required this.url,
    this.posterUrl,
    this.description,
    this.isGifv = false,
    this.aspectRatio,
    this.httpHeaders,
    this.posterHeaders,
    this.onInteractiveTap,
  });

  final String url;
  final String? posterUrl;
  final String? description;
  final bool isGifv;
  final double? aspectRatio;
  final Map<String, String>? httpHeaders;
  final Map<String, String>? posterHeaders;
  final VoidCallback? onInteractiveTap;

  /// Set to `true` in `main()` after `MediaKit.ensureInitialized()` succeeds
  /// on Windows / Linux.
  static bool desktopBackendReady = false;

  static bool get _usesMobileNativePlayer =>
      !kIsWeb && (Platform.isAndroid || Platform.isIOS || Platform.isMacOS);

  static bool get _usesDesktopMediaKit =>
      !kIsWeb && (Platform.isWindows || Platform.isLinux) && desktopBackendReady;

  /// True whenever inline native playback is available on the current platform.
  static bool get supportsNativePlayback =>
      _usesMobileNativePlayer || _usesDesktopMediaKit;

  /// Detects HLS playlist URLs (`.m3u8`, including query strings).
  static bool isHlsUrl(String url) {
    final lower = url.trim().toLowerCase();
    if (lower.isEmpty) return false;
    final pathOnly = lower.split('?').first.split('#').first;
    return pathOnly.endsWith('.m3u8') ||
        lower.contains('.m3u8?') ||
        lower.contains('format=hls') ||
        lower.contains('mpegurl');
  }

  /// True when [url] (or [remoteUrl]) points to an actual raster `.gif` image
  /// rather than an MP4/WebM/HLS video container.
  ///
  /// Friendica's Mastodon API maps `image/gif` attachments to `type: "gifv"`,
  /// which renders far better and loops endlessly via Flutter's native image
  /// decoder than via a video player (and avoids ExoPlayer/AVPlayer `.gif` errors).
  static bool isRasterGifUrl(String url, {String? remoteUrl}) {
    bool hasGifExt(String raw) {
      final pathOnly = raw.trim().toLowerCase().split('?').first.split('#').first;
      return pathOnly.endsWith('.gif');
    }

    bool hasVideoExt(String raw) {
      final pathOnly = raw.trim().toLowerCase().split('?').first.split('#').first;
      return pathOnly.endsWith('.mp4') ||
          pathOnly.endsWith('.m4v') ||
          pathOnly.endsWith('.webm') ||
          pathOnly.endsWith('.mov') ||
          pathOnly.endsWith('.m3u8');
    }

    if (hasVideoExt(url)) return false;
    if (hasGifExt(url)) return true;
    if (remoteUrl != null && !hasVideoExt(remoteUrl) && hasGifExt(remoteUrl)) {
      return true;
    }
    return false;
  }

  /// Detects video-encoded GIFs (`gifv`, Tenor, Giphy, Klipy, `.gif.mp4`) even
  /// when Friendica's API re-labels silent MP4 GIFs as `type: "video"`.
  static bool looksLikeGifVideo(
    String url, {
    String? remoteUrl,
    String? type,
  }) {
    if (type == 'gifv') return true;
    bool matchesGifHostOrName(String raw) {
      final lower = raw.trim().toLowerCase();
      if (lower.isEmpty) return false;
      return lower.contains('gifv') ||
          lower.contains('tenor.com') ||
          lower.contains('giphy.com') ||
          lower.contains('klipy.') ||
          lower.contains('.gif.mp4') ||
          lower.contains('.gif.webm');
    }

    return matchesGifHostOrName(url) ||
        (remoteUrl != null && matchesGifHostOrName(remoteUrl));
  }

  /// Percent-encodes unescaped non-ASCII characters (e.g. `Schöne_Weihnachten.mp4`)
  /// and spaces without double-encoding existing `%XX` escape sequences.
  static String normalizeMediaUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return trimmed;
    final parsed = Uri.tryParse(trimmed);
    if (parsed == null) return trimmed;
    return parsed.toString();
  }

  /// Picks the best playable video source from a list of `(src, type)` candidates
  /// (e.g. HTML `<video>` / `<source>` elements), preferring HLS (`.m3u8`) or MP4.
  static String? pickBestVideoSource(List<({String src, String type})> sources) {
    final valid = sources
        .where((s) => s.src.startsWith('http://') || s.src.startsWith('https://'))
        .toList();
    if (valid.isEmpty) return null;

    for (final s in valid) {
      final t = s.type.toLowerCase();
      if (isHlsUrl(s.src) || t.contains('mpegurl') || t.contains('hls')) {
        return s.src;
      }
    }
    for (final s in valid) {
      final t = s.type.toLowerCase();
      final p = s.src.toLowerCase().split('?').first;
      if (t.contains('mp4') || p.endsWith('.mp4') || p.endsWith('.m4v')) {
        return s.src;
      }
    }
    return valid.first.src;
  }

  @override
  State<NativeVideoPlayerCard> createState() => _NativeVideoPlayerCardState();
}

class _NativeVideoPlayerCardState extends State<NativeVideoPlayerCard> {
  static const _userAgent = 'Rarounic/0.9.8 (+https://rarounic.app)';

  // Mobile / macOS backend (`video_player`)
  VideoPlayerController? _vpController;

  // Desktop backend (`media_kit` / `libmpv`)
  mk.Player? _mkPlayer;
  mk_video.VideoController? _mkController;
  final List<StreamSubscription<dynamic>> _mkSubs = [];
  bool _mkReady = false;
  bool _mkPlaying = false;
  bool _mkBuffering = false;
  bool _mkHasAudioTrack = true;
  bool _mkTracksInspected = false;
  Duration _mkPosition = Duration.zero;
  Duration _mkDuration = Duration.zero;
  double? _mkAspectRatio;

  bool _initializing = false;
  bool _showControls = true;
  bool _muted = false;
  bool _looping = false;
  bool _triedSoftwareFallback = false;
  String? _error;
  Timer? _hideControlsTimer;
  Timer? _mkErrorGraceTimer;

  bool get _isHls => NativeVideoPlayerCard.isHlsUrl(widget.url);

  bool get _isEffectiveGif =>
      widget.isGifv ||
      NativeVideoPlayerCard.looksLikeGifVideo(widget.url) ||
      (_mkTracksInspected &&
          !_mkHasAudioTrack &&
          _mkDuration > Duration.zero &&
          _mkDuration <= const Duration(seconds: 30));

  bool get _isPlayingActive =>
      (_vpController != null && _vpController!.value.isInitialized) ||
      (_mkController != null && _mkReady);

  bool get _isCurrentlyPlaying {
    if (_vpController != null) return _vpController!.value.isPlaying;
    if (_mkPlayer != null) return _mkPlaying;
    return false;
  }

  Duration get _currentPosition {
    if (_vpController != null) return _vpController!.value.position;
    return _mkPosition;
  }

  Duration get _currentDuration {
    if (_vpController != null) return _vpController!.value.duration;
    return _mkDuration;
  }

  double get _effectiveAspectRatio {
    final vpRatio = _vpController?.value.isInitialized == true
        ? _vpController!.value.aspectRatio
        : null;
    if (vpRatio != null && vpRatio.isFinite && vpRatio > 0.1) {
      return vpRatio.clamp(0.56, 2.35);
    }
    if (_mkAspectRatio != null && _mkAspectRatio!.isFinite && _mkAspectRatio! > 0.1) {
      return _mkAspectRatio!.clamp(0.56, 2.35);
    }
    final hint = widget.aspectRatio;
    if (hint != null && hint.isFinite && hint > 0.1) {
      return hint.clamp(0.56, 2.35);
    }
    return 16 / 9;
  }

  @override
  void initState() {
    super.initState();
    _looping = widget.isGifv || NativeVideoPlayerCard.looksLikeGifVideo(widget.url);
    _muted = _looping;
  }

  @override
  void didUpdateWidget(covariant NativeVideoPlayerCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.url != widget.url) {
      _disposeBackends();
      _error = null;
      _initializing = false;
      _triedSoftwareFallback = false;
      _looping = widget.isGifv || NativeVideoPlayerCard.looksLikeGifVideo(widget.url);
      _muted = _looping;
    }
  }

  @override
  void dispose() {
    _hideControlsTimer?.cancel();
    _mkErrorGraceTimer?.cancel();
    _disposeBackends();
    super.dispose();
  }

  void _disposeBackends() {
    _mkErrorGraceTimer?.cancel();
    final vp = _vpController;
    _vpController = null;
    if (vp != null) {
      vp.removeListener(_onVpTick);
      vp.dispose();
    }

    for (final sub in _mkSubs) {
      sub.cancel();
    }
    _mkSubs.clear();
    final mkp = _mkPlayer;
    _mkPlayer = null;
    _mkController = null;
    _mkReady = false;
    _mkPlaying = false;
    _mkBuffering = false;
    _mkHasAudioTrack = true;
    _mkTracksInspected = false;
    _mkPosition = Duration.zero;
    _mkDuration = Duration.zero;
    _mkAspectRatio = null;
    if (mkp != null) {
      unawaited(mkp.dispose());
    }
  }

  void _onVpTick() {
    if (!mounted) return;
    final val = _vpController?.value;
    if (val != null && val.hasError && _error == null) {
      setState(() {
        _error = val.errorDescription ?? 'Playback error';
        _initializing = false;
      });
      return;
    }
    setState(() {});
  }

  void _scheduleHideControls() {
    _hideControlsTimer?.cancel();
    if (!_isCurrentlyPlaying) return;
    _hideControlsTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _isCurrentlyPlaying) {
        setState(() => _showControls = false);
      }
    });
  }

  Future<void> _openExternal() async {
    widget.onInteractiveTap?.call();
    final uri = Uri.tryParse(NativeVideoPlayerCard.normalizeMediaUrl(widget.url));
    if (uri != null) {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
  }

  Future<void> _startPlayback({bool resetFallback = true}) async {
    widget.onInteractiveTap?.call();
    if (!NativeVideoPlayerCard.supportsNativePlayback) {
      await _openExternal();
      return;
    }
    if (_initializing) return;

    final normalizedUrl = NativeVideoPlayerCard.normalizeMediaUrl(widget.url);
    final uri = Uri.tryParse(normalizedUrl);
    if (uri == null) return;

    if (resetFallback) {
      _triedSoftwareFallback = false;
    }
    _disposeBackends();

    setState(() {
      _initializing = true;
      _error = null;
      _showControls = true;
    });

    final headers = <String, String>{
      'User-Agent': _userAgent,
      ...?widget.httpHeaders,
    };

    if (NativeVideoPlayerCard._usesDesktopMediaKit) {
      await _startDesktopMediaKit(
        normalizedUrl,
        headers,
        hardwareAcceleration: true,
      );
    } else {
      await _startMobileVideoPlayer(uri, headers);
    }
  }

  Future<void> _startMobileVideoPlayer(Uri uri, Map<String, String> headers) async {
    try {
      final ctrl = VideoPlayerController.networkUrl(
        uri,
        formatHint: _isHls ? VideoFormat.hls : null,
        httpHeaders: headers,
      );
      ctrl.addListener(_onVpTick);
      await ctrl.initialize();
      if (!mounted) {
        ctrl.removeListener(_onVpTick);
        await ctrl.dispose();
        return;
      }
      final startLooping =
          _looping || widget.isGifv || NativeVideoPlayerCard.looksLikeGifVideo(widget.url);
      await ctrl.setLooping(startLooping);
      _looping = startLooping;
      if (startLooping) {
        await ctrl.setVolume(0.0);
        _muted = true;
      } else {
        await ctrl.setVolume(1.0);
        _muted = false;
      }
      await ctrl.play();
      if (!mounted) {
        ctrl.removeListener(_onVpTick);
        await ctrl.dispose();
        return;
      }
      setState(() {
        _vpController = ctrl;
        _initializing = false;
        _showControls = true;
      });
      _scheduleHideControls();
    } catch (e) {
      _disposeBackends();
      if (mounted) {
        setState(() {
          _initializing = false;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _startDesktopMediaKit(
    String mediaUrl,
    Map<String, String> headers, {
    required bool hardwareAcceleration,
  }) async {
    try {
      final player = mk.Player(
        configuration: const mk.PlayerConfiguration(
          title: 'Rarounic',
        ),
      );
      final controller = mk_video.VideoController(
        player,
        configuration: mk_video.VideoControllerConfiguration(
          enableHardwareAcceleration: hardwareAcceleration,
        ),
      );

      _mkPlayer = player;
      _mkController = controller;

      void updateAspect() {
        final w = player.state.width;
        final h = player.state.height;
        if (w != null && h != null && w > 0 && h > 0) {
          _mkAspectRatio = w / h;
        }
      }

      void maybeEnableSilentGifLoop() {
        if (_looping || _isHls || !_mkTracksInspected || _mkHasAudioTrack) return;
        if (_mkDuration > Duration.zero && _mkDuration <= const Duration(seconds: 30)) {
          _looping = true;
          unawaited(player.setPlaylistMode(mk.PlaylistMode.single));
        }
      }

      _mkSubs.add(player.stream.playing.listen((playing) {
        if (!mounted || _mkPlayer != player) return;
        setState(() {
          _mkPlaying = playing;
          if (playing && (_mkPosition > Duration.zero || _mkDuration > Duration.zero)) {
            _mkErrorGraceTimer?.cancel();
            _error = null;
          }
        });
        if (playing) {
          _scheduleHideControls();
        } else {
          _hideControlsTimer?.cancel();
          setState(() => _showControls = true);
        }
      }));
      _mkSubs.add(player.stream.buffering.listen((buffering) {
        if (!mounted || _mkPlayer != player) return;
        setState(() => _mkBuffering = buffering);
      }));
      _mkSubs.add(player.stream.position.listen((pos) {
        if (!mounted || _mkPlayer != player) return;
        final progressed = pos > Duration.zero;
        if (progressed) {
          _mkErrorGraceTimer?.cancel();
        }
        setState(() {
          _mkPosition = pos;
          if (progressed && _error != null) {
            _error = null;
          }
        });
      }));
      _mkSubs.add(player.stream.duration.listen((dur) {
        if (!mounted || _mkPlayer != player) return;
        setState(() => _mkDuration = dur);
        maybeEnableSilentGifLoop();
      }));
      _mkSubs.add(player.stream.tracks.listen((tracks) {
        if (!mounted || _mkPlayer != player) return;
        final realAudio = tracks.audio
            .where((t) => t.id != 'auto' && t.id != 'no')
            .toList();
        final realVideo = tracks.video
            .where((t) => t.id != 'auto' && t.id != 'no')
            .toList();
        if (realVideo.isNotEmpty || realAudio.isNotEmpty) {
          _mkTracksInspected = true;
          _mkHasAudioTrack = realAudio.isNotEmpty;
          maybeEnableSilentGifLoop();
          setState(() {});
        }
      }));
      _mkSubs.add(player.stream.width.listen((_) {
        if (_mkPlayer != player) return;
        updateAspect();
        if (mounted) setState(() {});
      }));
      _mkSubs.add(player.stream.height.listen((_) {
        if (_mkPlayer != player) return;
        updateAspect();
        if (mounted) setState(() {});
      }));
      _mkSubs.add(player.stream.error.listen((err) {
        if (!mounted || _mkPlayer != player || err.trim().isEmpty) return;
        // libmpv often logs recoverable hardware-decoder (`vd`) or audio probe
        // errors before falling back to software decoding and starting frames.
        // Wait briefly before treating the error as fatal — and if HW decoding
        // actually stalled at 0:00, automatically retry once in software mode.
        if (_mkPosition > Duration.zero) return;
        _mkErrorGraceTimer?.cancel();
        _mkErrorGraceTimer = Timer(const Duration(milliseconds: 1400), () {
          if (!mounted || _mkPlayer != player) return;
          if (_mkPosition > Duration.zero) return;
          if (hardwareAcceleration && !_triedSoftwareFallback) {
            _triedSoftwareFallback = true;
            _disposeBackends();
            setState(() {
              _initializing = true;
              _error = null;
            });
            unawaited(
              _startDesktopMediaKit(
                mediaUrl,
                headers,
                hardwareAcceleration: false,
              ),
            );
            return;
          }
          setState(() {
            _error = err;
            _initializing = false;
          });
        });
      }));

      final startLooping =
          _looping || widget.isGifv || NativeVideoPlayerCard.looksLikeGifVideo(widget.url);
      _looping = startLooping;
      if (startLooping) {
        await player.setPlaylistMode(mk.PlaylistMode.single);
        await player.setVolume(0.0);
        _muted = true;
      } else {
        await player.setPlaylistMode(mk.PlaylistMode.none);
        await player.setVolume(100.0);
        _muted = false;
      }

      await player.open(
        mk.Media(mediaUrl, httpHeaders: headers),
        play: true,
      );

      if (!mounted || _mkPlayer != player) {
        return;
      }
      setState(() {
        _mkReady = true;
        _initializing = false;
        _showControls = true;
      });
      _scheduleHideControls();
    } catch (e) {
      if (hardwareAcceleration && !_triedSoftwareFallback && mounted) {
        _triedSoftwareFallback = true;
        _disposeBackends();
        await _startDesktopMediaKit(
          mediaUrl,
          headers,
          hardwareAcceleration: false,
        );
        return;
      }
      _disposeBackends();
      if (mounted) {
        setState(() {
          _initializing = false;
          _error = e.toString();
        });
      }
    }
  }

  Future<void> _togglePlayPause() async {
    if (_vpController != null && _vpController!.value.isInitialized) {
      final c = _vpController!;
      if (c.value.isPlaying) {
        await c.pause();
        _hideControlsTimer?.cancel();
        if (mounted) setState(() => _showControls = true);
      } else {
        if (c.value.duration > Duration.zero && c.value.position >= c.value.duration) {
          await c.seekTo(Duration.zero);
        }
        await c.play();
        if (mounted) setState(() => _showControls = true);
        _scheduleHideControls();
      }
      return;
    }
    if (_mkPlayer != null && _mkReady) {
      final p = _mkPlayer!;
      if (_mkPlaying) {
        await p.pause();
        _hideControlsTimer?.cancel();
        if (mounted) setState(() => _showControls = true);
      } else {
        if (_mkDuration > Duration.zero && _mkPosition >= _mkDuration) {
          await p.seek(Duration.zero);
        }
        await p.play();
        if (mounted) setState(() => _showControls = true);
        _scheduleHideControls();
      }
    }
  }

  Future<void> _toggleMute() async {
    final nextMuted = !_muted;
    if (_vpController != null && _vpController!.value.isInitialized) {
      await _vpController!.setVolume(nextMuted ? 0.0 : 1.0);
      if (mounted) setState(() => _muted = nextMuted);
      return;
    }
    if (_mkPlayer != null && _mkReady) {
      await _mkPlayer!.setVolume(nextMuted ? 0.0 : 100.0);
      if (mounted) setState(() => _muted = nextMuted);
    }
  }

  Future<void> _toggleLoop() async {
    final nextLoop = !_looping;
    if (_vpController != null && _vpController!.value.isInitialized) {
      await _vpController!.setLooping(nextLoop);
      if (mounted) setState(() => _looping = nextLoop);
      return;
    }
    if (_mkPlayer != null && _mkReady) {
      await _mkPlayer!.setPlaylistMode(
        nextLoop ? mk.PlaylistMode.single : mk.PlaylistMode.none,
      );
      if (mounted) setState(() => _looping = nextLoop);
    }
  }

  Future<void> _seekToFraction(double fraction) async {
    final dur = _currentDuration;
    if (dur <= Duration.zero) return;
    final target = Duration(
      milliseconds: (dur.inMilliseconds * fraction.clamp(0.0, 1.0)).round(),
    );
    if (_vpController != null && _vpController!.value.isInitialized) {
      await _vpController!.seekTo(target);
    } else if (_mkPlayer != null && _mkReady) {
      await _mkPlayer!.seek(target);
    }
  }

  Future<void> _openFullscreen() async {
    _hideControlsTimer?.cancel();
    if (_vpController != null && _vpController!.value.isInitialized) {
      final c = _vpController!;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _FullscreenMobileVideoPage(
            controller: c,
            isHls: _isHls,
            externalUrl: widget.url,
            description: widget.description,
          ),
        ),
      );
      if (mounted) {
        setState(() {
          _muted = c.value.volume == 0.0;
          _showControls = true;
        });
        _scheduleHideControls();
      }
      return;
    }
    if (_mkPlayer != null && _mkController != null && _mkReady) {
      final p = _mkPlayer!;
      final vc = _mkController!;
      await Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => _FullscreenDesktopVideoPage(
            player: p,
            controller: vc,
            isHls: _isHls,
            externalUrl: widget.url,
            description: widget.description,
          ),
        ),
      );
      if (mounted) {
        setState(() {
          _muted = p.state.volume <= 0.1;
          _showControls = true;
        });
        _scheduleHideControls();
      }
    }
  }

  static String _formatDuration(Duration d) {
    final totalSecs = d.inSeconds;
    if (totalSecs < 0) return '0:00';
    final hours = totalSecs ~/ 3600;
    final mins = (totalSecs % 3600) ~/ 60;
    final secs = totalSecs % 60;
    final secStr = secs.toString().padLeft(2, '0');
    if (hours > 0) {
      return '$hours:${mins.toString().padLeft(2, '0')}:$secStr';
    }
    return '$mins:$secStr';
  }

  Widget _buildBadge(String text, {Color? bgColor}) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
        decoration: BoxDecoration(
          color: bgColor ?? Colors.black.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(6),
        ),
        child: Text(
          text,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 10.5,
            fontWeight: FontWeight.w700,
            letterSpacing: 0.3,
          ),
        ),
      );

  Widget _buildPosterBackground(ColorScheme cs) {
    final poster = widget.posterUrl?.trim() ?? '';
    if (poster.isNotEmpty) {
      return CachedNetworkImage(
        imageUrl: poster,
        httpHeaders: widget.posterHeaders ?? widget.httpHeaders,
        fit: BoxFit.cover,
        width: double.infinity,
        height: double.infinity,
        fadeInDuration: Duration.zero,
        fadeOutDuration: Duration.zero,
        placeholder: (_, _) => _buildFallbackBackdrop(cs),
        errorWidget: (_, _, _) => _buildFallbackBackdrop(cs),
      );
    }
    return _buildFallbackBackdrop(cs);
  }

  Widget _buildFallbackBackdrop(ColorScheme cs) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              const Color(0xFF0F172A),
              cs.primary.withValues(alpha: 0.25),
              const Color(0xFF020617),
            ],
          ),
        ),
      );

  Widget _buildVideoSurface() {
    if (_vpController != null && _vpController!.value.isInitialized) {
      final c = _vpController!;
      return Center(
        child: AspectRatio(
          aspectRatio: c.value.aspectRatio > 0.1 ? c.value.aspectRatio : 16 / 9,
          child: VideoPlayer(c),
        ),
      );
    }
    if (_mkController != null && _mkReady) {
      return mk_video.Video(
        controller: _mkController!,
        controls: mk_video.NoVideoControls,
        fill: Colors.black,
        fit: BoxFit.contain,
      );
    }
    return const SizedBox.shrink();
  }

  Widget _buildProgressBar(ColorScheme cs) {
    if (_vpController != null && _vpController!.value.isInitialized) {
      if (_vpController!.value.duration <= Duration.zero) {
        return const SizedBox.shrink();
      }
      return VideoProgressIndicator(
        _vpController!,
        allowScrubbing: true,
        padding: const EdgeInsets.symmetric(vertical: 4),
        colors: VideoProgressColors(
          playedColor: cs.primary,
          bufferedColor: Colors.white38,
          backgroundColor: Colors.white24,
        ),
      );
    }
    if (_mkDuration <= Duration.zero) return const SizedBox.shrink();
    final progress = (_mkPosition.inMilliseconds / _mkDuration.inMilliseconds).clamp(0.0, 1.0);
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        trackHeight: 3,
        thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 6),
        overlayShape: const RoundSliderOverlayShape(overlayRadius: 12),
        activeTrackColor: cs.primary,
        inactiveTrackColor: Colors.white24,
        thumbColor: Colors.white,
      ),
      child: Slider(
        value: progress,
        onChanged: (v) {
          _scheduleHideControls();
          _seekToFraction(v);
        },
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isPlayingActive = _isPlayingActive;
    final badgeLabel = _isHls ? 'HLS' : (_isEffectiveGif ? 'GIF' : 'Video');
    final hasAlt = widget.description != null && widget.description!.trim().isNotEmpty;
    final dur = _currentDuration;
    final pos = _currentPosition;

    return GestureDetector(
      // Stop taps from bubbling up to parent StatusCard thread-open handler.
      behavior: HitTestBehavior.opaque,
      onTap: () {},
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: Container(
            color: Colors.black,
            child: AspectRatio(
              aspectRatio: _effectiveAspectRatio,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  if (isPlayingActive)
                    GestureDetector(
                      onTap: () {
                        setState(() => _showControls = !_showControls);
                        if (_showControls) _scheduleHideControls();
                      },
                      child: _buildVideoSurface(),
                    )
                  else
                    MouseRegion(
                      cursor: SystemMouseCursors.click,
                      child: GestureDetector(
                        onTap: _startPlayback,
                        child: Stack(
                          fit: StackFit.expand,
                          children: [
                            _buildPosterBackground(cs),
                            Container(color: Colors.black.withValues(alpha: 0.28)),
                            Center(
                              child: _initializing
                                  ? Container(
                                      width: 56,
                                      height: 56,
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(alpha: 0.65),
                                        shape: BoxShape.circle,
                                      ),
                                      padding: const EdgeInsets.all(15),
                                      child: const CircularProgressIndicator(
                                        strokeWidth: 2.5,
                                        color: Colors.white,
                                      ),
                                    )
                                  : Container(
                                      width: 58,
                                      height: 58,
                                      decoration: BoxDecoration(
                                        color: Colors.black.withValues(alpha: 0.65),
                                        shape: BoxShape.circle,
                                        border: Border.all(
                                          color: Colors.white.withValues(alpha: 0.85),
                                          width: 1.8,
                                        ),
                                      ),
                                      child: Icon(
                                        NativeVideoPlayerCard.supportsNativePlayback
                                            ? Icons.play_arrow_rounded
                                            : Icons.open_in_new_rounded,
                                        color: Colors.white,
                                        size: NativeVideoPlayerCard.supportsNativePlayback ? 36 : 26,
                                      ),
                                    ),
                            ),
                          ],
                        ),
                      ),
                    ),

                  // Subtle buffering spinner while libmpv buffers mid-stream
                  if (isPlayingActive && _mkBuffering && !_showControls)
                    const Center(
                      child: SizedBox(
                        width: 28,
                        height: 28,
                        child: CircularProgressIndicator(
                          strokeWidth: 2.5,
                          color: Colors.white70,
                        ),
                      ),
                    ),

                  // Top badges & external open link (shown on preview or when controls visible)
                  if (!isPlayingActive || _showControls)
                    Positioned(
                      top: 8,
                      left: 8,
                      right: 8,
                      child: Row(
                        children: [
                          _buildBadge(badgeLabel),
                          if (!NativeVideoPlayerCard.supportsNativePlayback && !isPlayingActive) ...[
                            const SizedBox(width: 6),
                            _buildBadge(context.tr('Extern öffnen', 'Open external')),
                          ],
                          const Spacer(),
                          Material(
                            color: Colors.black.withValues(alpha: 0.62),
                            borderRadius: BorderRadius.circular(20),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(20),
                              onTap: _openExternal,
                              child: Padding(
                                padding: const EdgeInsets.all(6),
                                child: Tooltip(
                                  message: context.tr('Im Browser öffnen', 'Open in browser'),
                                  child: const Icon(
                                    Icons.open_in_new_rounded,
                                    size: 16,
                                    color: Colors.white,
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),

                  // ALT description badge on preview
                  if (!isPlayingActive && hasAlt)
                    Positioned(
                      left: 8,
                      bottom: 8,
                      child: Tooltip(
                        message: widget.description!.trim(),
                        child: _buildBadge('ALT'),
                      ),
                    ),

                  // Error fallback overlay
                  if (_error != null)
                    Container(
                      color: Colors.black.withValues(alpha: 0.82),
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          const Icon(Icons.error_outline_rounded, color: Colors.white70, size: 28),
                          const SizedBox(height: 6),
                          Text(
                            context.tr(
                              'Video konnte nicht direkt abgespielt werden.',
                              'Could not play video inline.',
                            ),
                            textAlign: TextAlign.center,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 12.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 10),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            alignment: WrapAlignment.center,
                            children: [
                              OutlinedButton.icon(
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.white,
                                  side: BorderSide(color: Colors.white.withValues(alpha: 0.45)),
                                ),
                                onPressed: () => _startPlayback(resetFallback: true),
                                icon: const Icon(Icons.refresh_rounded, size: 16),
                                label: Text(context.tr('Erneut versuchen', 'Retry')),
                              ),
                              FilledButton.tonalIcon(
                                onPressed: _openExternal,
                                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                                label: Text(context.tr('Im Browser öffnen', 'Open in browser')),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),

                  // Active playback controls overlay (hidden when error overlay is visible)
                  if (isPlayingActive && _showControls && _error == null) ...[
                    Center(
                      child: Material(
                        color: Colors.black.withValues(alpha: 0.55),
                        shape: const CircleBorder(),
                        child: InkWell(
                          customBorder: const CircleBorder(),
                          onTap: _togglePlayPause,
                          child: Padding(
                            padding: const EdgeInsets.all(10),
                            child: Icon(
                              _isCurrentlyPlaying
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                              color: Colors.white,
                              size: 32,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: Container(
                        padding: const EdgeInsets.fromLTRB(10, 14, 6, 6),
                        decoration: BoxDecoration(
                          gradient: LinearGradient(
                            begin: Alignment.topCenter,
                            end: Alignment.bottomCenter,
                            colors: [
                              Colors.transparent,
                              Colors.black.withValues(alpha: 0.8),
                            ],
                          ),
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _buildProgressBar(cs),
                            Row(
                              children: [
                                if (dur > Duration.zero)
                                  Text(
                                    '${_formatDuration(pos)} / ${_formatDuration(dur)}',
                                    style: const TextStyle(
                                      color: Colors.white,
                                      fontSize: 11,
                                      fontFeatures: [FontFeature.tabularFigures()],
                                    ),
                                  )
                                else if (_isHls)
                                  _buildBadge(
                                    'LIVE',
                                    bgColor: Colors.redAccent.withValues(alpha: 0.85),
                                  ),
                                const Spacer(),
                                if (!_isHls)
                                  IconButton(
                                    visualDensity: VisualDensity.compact,
                                    padding: EdgeInsets.zero,
                                    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                                    tooltip: _looping
                                        ? context.tr('Endlosschleife aktiv', 'Loop enabled')
                                        : context.tr('In Endlosschleife abspielen', 'Loop video'),
                                    onPressed: _toggleLoop,
                                    icon: Icon(
                                      Icons.repeat_rounded,
                                      color: _looping ? cs.primary : Colors.white70,
                                      size: 19,
                                    ),
                                  ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                                  tooltip: _muted
                                      ? context.tr('Ton einschalten', 'Unmute')
                                      : context.tr('Stummschalten', 'Mute'),
                                  onPressed: _toggleMute,
                                  icon: Icon(
                                    _muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                    color: Colors.white,
                                    size: 19,
                                  ),
                                ),
                                IconButton(
                                  visualDensity: VisualDensity.compact,
                                  padding: EdgeInsets.zero,
                                  constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
                                  tooltip: context.tr('Vollbild', 'Fullscreen'),
                                  onPressed: _openFullscreen,
                                  icon: const Icon(
                                    Icons.fullscreen_rounded,
                                    color: Colors.white,
                                    size: 21,
                                  ),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _FullscreenMobileVideoPage extends StatefulWidget {
  const _FullscreenMobileVideoPage({
    required this.controller,
    required this.isHls,
    required this.externalUrl,
    this.description,
  });

  final VideoPlayerController controller;
  final bool isHls;
  final String externalUrl;
  final String? description;

  @override
  State<_FullscreenMobileVideoPage> createState() => _FullscreenMobileVideoPageState();
}

class _FullscreenMobileVideoPageState extends State<_FullscreenMobileVideoPage> {
  bool _showChrome = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_tick);
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    widget.controller.removeListener(_tick);
    super.dispose();
  }

  void _tick() {
    if (mounted) setState(() {});
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!widget.controller.value.isPlaying) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && widget.controller.value.isPlaying) {
        setState(() => _showChrome = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final ctrl = widget.controller;
    final muted = ctrl.value.volume == 0.0;
    final ratio = ctrl.value.aspectRatio > 0.1 ? ctrl.value.aspectRatio : 16 / 9;

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () {
                setState(() => _showChrome = !_showChrome);
                if (_showChrome) _scheduleHide();
              },
              child: Center(
                child: AspectRatio(
                  aspectRatio: ratio,
                  child: VideoPlayer(ctrl),
                ),
              ),
            ),
            if (_showChrome) ...[
              Positioned(
                top: 8,
                left: 8,
                right: 8,
                child: Row(
                  children: [
                    IconButton(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black.withValues(alpha: 0.55),
                      ),
                      onPressed: () => Navigator.of(context).pop(),
                      icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                    ),
                    const Spacer(),
                    IconButton(
                      style: IconButton.styleFrom(
                        backgroundColor: Colors.black.withValues(alpha: 0.55),
                      ),
                      tooltip: context.tr('Im Browser öffnen', 'Open in browser'),
                      onPressed: () {
                        final uri = Uri.tryParse(widget.externalUrl);
                        if (uri != null) {
                          launchUrl(uri, mode: LaunchMode.externalApplication);
                        }
                      },
                      icon: const Icon(Icons.open_in_new_rounded, color: Colors.white, size: 20),
                    ),
                  ],
                ),
              ),
              Center(
                child: Material(
                  color: Colors.black.withValues(alpha: 0.55),
                  shape: const CircleBorder(),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: () async {
                      if (ctrl.value.isPlaying) {
                        await ctrl.pause();
                        _hideTimer?.cancel();
                      } else {
                        if (ctrl.value.duration > Duration.zero &&
                            ctrl.value.position >= ctrl.value.duration) {
                          await ctrl.seekTo(Duration.zero);
                        }
                        await ctrl.play();
                        _scheduleHide();
                      }
                    },
                    child: Padding(
                      padding: const EdgeInsets.all(14),
                      child: Icon(
                        ctrl.value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded,
                        color: Colors.white,
                        size: 40,
                      ),
                    ),
                  ),
                ),
              ),
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                child: Container(
                  padding: const EdgeInsets.fromLTRB(16, 16, 12, 12),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [Colors.transparent, Colors.black.withValues(alpha: 0.85)],
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (widget.description != null && widget.description!.trim().isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text(
                            widget.description!.trim(),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(color: Colors.white70, fontSize: 12),
                          ),
                        ),
                      if (ctrl.value.duration > Duration.zero)
                        VideoProgressIndicator(
                          ctrl,
                          allowScrubbing: true,
                          padding: const EdgeInsets.symmetric(vertical: 6),
                          colors: VideoProgressColors(
                            playedColor: cs.primary,
                            bufferedColor: Colors.white38,
                            backgroundColor: Colors.white24,
                          ),
                        ),
                      Row(
                        children: [
                          if (ctrl.value.duration > Duration.zero)
                            Text(
                              '${_NativeVideoPlayerCardState._formatDuration(ctrl.value.position)} / ${_NativeVideoPlayerCardState._formatDuration(ctrl.value.duration)}',
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12,
                                fontFeatures: [FontFeature.tabularFigures()],
                              ),
                            )
                          else if (widget.isHls)
                            Container(
                              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                              decoration: BoxDecoration(
                                color: Colors.redAccent.withValues(alpha: 0.85),
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: const Text(
                                'LIVE',
                                style: TextStyle(
                                  color: Colors.white,
                                  fontSize: 10.5,
                                  fontWeight: FontWeight.w800,
                                ),
                              ),
                            ),
                          const Spacer(),
                          IconButton(
                            onPressed: () => ctrl.setVolume(muted ? 1.0 : 0.0),
                            icon: Icon(
                              muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                              color: Colors.white,
                            ),
                          ),
                          IconButton(
                            onPressed: () => Navigator.of(context).pop(),
                            icon: const Icon(Icons.fullscreen_exit_rounded, color: Colors.white),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _FullscreenDesktopVideoPage extends StatefulWidget {
  const _FullscreenDesktopVideoPage({
    required this.player,
    required this.controller,
    required this.isHls,
    required this.externalUrl,
    this.description,
  });

  final mk.Player player;
  final mk_video.VideoController controller;
  final bool isHls;
  final String externalUrl;
  final String? description;

  @override
  State<_FullscreenDesktopVideoPage> createState() => _FullscreenDesktopVideoPageState();
}

class _FullscreenDesktopVideoPageState extends State<_FullscreenDesktopVideoPage> {
  final List<StreamSubscription<dynamic>> _subs = [];
  bool _showChrome = true;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    _subs.add(widget.player.stream.playing.listen((_) {
      if (mounted) setState(() {});
    }));
    _subs.add(widget.player.stream.position.listen((_) {
      if (mounted) setState(() {});
    }));
    _subs.add(widget.player.stream.duration.listen((_) {
      if (mounted) setState(() {});
    }));
    _subs.add(widget.player.stream.volume.listen((_) {
      if (mounted) setState(() {});
    }));
    _scheduleHide();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    for (final s in _subs) {
      s.cancel();
    }
    super.dispose();
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    if (!widget.player.state.playing) return;
    _hideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && widget.player.state.playing) {
        setState(() => _showChrome = false);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final p = widget.player;
    final playing = p.state.playing;
    final pos = p.state.position;
    final dur = p.state.duration;
    final muted = p.state.volume <= 0.1;

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => Navigator.of(context).pop(),
        const SingleActivator(LogicalKeyboardKey.space): () => p.playOrPause(),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          backgroundColor: Colors.black,
          body: SafeArea(
            child: Stack(
              fit: StackFit.expand,
              children: [
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    setState(() => _showChrome = !_showChrome);
                    if (_showChrome) _scheduleHide();
                  },
                  child: mk_video.Video(
                    controller: widget.controller,
                    controls: mk_video.NoVideoControls,
                    fill: Colors.black,
                    fit: BoxFit.contain,
                  ),
                ),
                if (_showChrome) ...[
                  Positioned(
                    top: 10,
                    left: 10,
                    right: 10,
                    child: Row(
                      children: [
                        IconButton(
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.black.withValues(alpha: 0.55),
                          ),
                          tooltip: context.tr('Schließen (Esc)', 'Close (Esc)'),
                          onPressed: () => Navigator.of(context).pop(),
                          icon: const Icon(Icons.arrow_back_rounded, color: Colors.white),
                        ),
                        const Spacer(),
                        IconButton(
                          style: IconButton.styleFrom(
                            backgroundColor: Colors.black.withValues(alpha: 0.55),
                          ),
                          tooltip: context.tr('Im Browser öffnen', 'Open in browser'),
                          onPressed: () {
                            final uri = Uri.tryParse(widget.externalUrl);
                            if (uri != null) {
                              launchUrl(uri, mode: LaunchMode.externalApplication);
                            }
                          },
                          icon: const Icon(Icons.open_in_new_rounded, color: Colors.white, size: 20),
                        ),
                      ],
                    ),
                  ),
                  Center(
                    child: Material(
                      color: Colors.black.withValues(alpha: 0.55),
                      shape: const CircleBorder(),
                      child: InkWell(
                        customBorder: const CircleBorder(),
                        onTap: () async {
                          if (playing) {
                            await p.pause();
                            _hideTimer?.cancel();
                          } else {
                            if (dur > Duration.zero && pos >= dur) {
                              await p.seek(Duration.zero);
                            }
                            await p.play();
                            _scheduleHide();
                          }
                        },
                        child: Padding(
                          padding: const EdgeInsets.all(14),
                          child: Icon(
                            playing ? Icons.pause_rounded : Icons.play_arrow_rounded,
                            color: Colors.white,
                            size: 40,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: 0,
                    child: Container(
                      padding: const EdgeInsets.fromLTRB(16, 16, 12, 12),
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          begin: Alignment.topCenter,
                          end: Alignment.bottomCenter,
                          colors: [Colors.transparent, Colors.black.withValues(alpha: 0.85)],
                        ),
                      ),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (widget.description != null && widget.description!.trim().isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.only(bottom: 8),
                              child: Text(
                                widget.description!.trim(),
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(color: Colors.white70, fontSize: 12),
                              ),
                            ),
                          if (dur > Duration.zero)
                            SliderTheme(
                              data: SliderTheme.of(context).copyWith(
                                trackHeight: 3.5,
                                thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 7),
                                activeTrackColor: cs.primary,
                                inactiveTrackColor: Colors.white24,
                                thumbColor: Colors.white,
                              ),
                              child: Slider(
                                value: (pos.inMilliseconds / dur.inMilliseconds).clamp(0.0, 1.0),
                                onChanged: (v) {
                                  _scheduleHide();
                                  p.seek(
                                    Duration(milliseconds: (dur.inMilliseconds * v).round()),
                                  );
                                },
                              ),
                            ),
                          Row(
                            children: [
                              if (dur > Duration.zero)
                                Text(
                                  '${_NativeVideoPlayerCardState._formatDuration(pos)} / ${_NativeVideoPlayerCardState._formatDuration(dur)}',
                                  style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 12,
                                    fontFeatures: [FontFeature.tabularFigures()],
                                  ),
                                )
                              else if (widget.isHls)
                                Container(
                                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                                  decoration: BoxDecoration(
                                    color: Colors.redAccent.withValues(alpha: 0.85),
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  child: const Text(
                                    'LIVE',
                                    style: TextStyle(
                                      color: Colors.white,
                                      fontSize: 10.5,
                                      fontWeight: FontWeight.w800,
                                    ),
                                  ),
                                ),
                              const Spacer(),
                              IconButton(
                                onPressed: () => p.setVolume(muted ? 100.0 : 0.0),
                                icon: Icon(
                                  muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
                                  color: Colors.white,
                                ),
                              ),
                              IconButton(
                                onPressed: () => Navigator.of(context).pop(),
                                icon: const Icon(
                                  Icons.fullscreen_exit_rounded,
                                  color: Colors.white,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
