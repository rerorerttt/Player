import 'package:flutter/foundation.dart';
import 'package:mornye/services/download_request_payload.dart';
import 'package:mornye/services/platform_bridge.dart';
import 'package:mornye/services/media_kind.dart';
import 'package:mornye/services/music_player_runtime.dart';
import 'package:mornye/services/playable_media.dart';
import 'package:mornye/services/stream_gateway.dart';
import 'package:mornye/services/streaming/icy.dart';
import 'package:mornye/services/streaming/open_http.dart';
import 'package:mornye/services/streaming/stream_playlist.dart';
import 'package:mornye/services/streaming/stream_relay.dart';
import 'package:mornye/services/streaming/stream_resolver.dart';

/// What a station link turned out to be, for the screen that adds one.
sealed class StreamProbe {
  const StreamProbe();
}

/// Audio that plays as it comes, with what its ICY headers say.
final class AudioStreamProbe extends StreamProbe {
  const AudioStreamProbe({
    required this.url,
    required this.finalUrl,
    required this.contentType,
    this.icy = const IcyHeaders(),
  });

  final Uri url;
  final Uri finalUrl;

  /// The media type the relay serves it as.
  final String contentType;
  final IcyHeaders icy;

  String? get name => icy.name;
  int? get bitrate => icy.bitrate;
  String? get genre => icy.genre;
  String? get description => icy.description;
}

final class HlsStreamProbe extends StreamProbe {
  const HlsStreamProbe({required this.url, required this.finalUrl});

  final Uri url;
  final Uri finalUrl;
}

/// A playlist, with the streams it names and the first that answered.
final class PlaylistStreamProbe extends StreamProbe {
  const PlaylistStreamProbe({
    required this.url,
    required this.format,
    required this.candidates,
    this.first,
  });

  final Uri url;
  final StreamPlaylistFormat? format;
  final List<StreamCandidate> candidates;

  /// The first entry that resolved to audio or HLS; null when none did.
  final StreamProbe? first;
}

final class FailedStreamProbe extends StreamProbe {
  const FailedStreamProbe(this.error);

  final StreamOpenException error;
}

/// The [StreamGateway] the app installs: every station and every streamed
/// episode on plain http goes through the loopback [StreamRelay]; https
/// episodes and https HLS stations reach the engine as they are.
class RelayStreamGateway implements StreamGateway {
  RelayStreamGateway({
    OpenHttp? http,
    StreamRelay? relay,
    StreamResolver? resolver,
  }) : this._(http ?? OpenHttp(), relay, resolver);

  RelayStreamGateway._(
    OpenHttp http,
    StreamRelay? relay,
    StreamResolver? resolver,
  ) : _http = http,
      _relay = relay ?? StreamRelay(http: http),
      _resolver = resolver ?? StreamResolver(http: http);

  static RelayStreamGateway? _installed;

  /// Makes one shared gateway the one the player uses.
  static RelayStreamGateway install() {
    final gateway = _installed ??= RelayStreamGateway();
    PlaybackDependencies.appStreamGateway = gateway;
    return gateway;
  }

  static const _redirectProbeTimeout = Duration(seconds: 8);

  final OpenHttp _http;
  final StreamRelay _relay;
  final StreamResolver _resolver;

  /// Throws [StreamOpenException] when a station link leads nowhere
  /// playable. Episodes never throw: when their redirects cannot be read
  /// the engine gets the address as it is (through the relay for http).
  @override
  Future<String> open(PlayableMedia media) async {
    if (media.source.startsWith('$qobuzStreamScheme:')) {
      return _openQobuzStream(media);
    }
    final url = _webUrl(media.source);
    if (url == null) return media.source;
    switch (media.kind) {
      case MediaKind.radio:
        final stream = await _resolver.resolve(url);
        if (stream.isHls) {
          if (stream.finalUrl.scheme == 'https') {
            await _relay.close(media.id);
            return stream.finalUrl.toString();
          }
          return (await _relay.openHls(media.id, stream.finalUrl)).toString();
        }
        return (await _relay.openLive(media.id, stream)).toString();
      case MediaKind.episode:
        final target = await _redirectTarget(url);
        if (target.scheme == 'https') {
          await _relay.close(media.id);
          return target.toString();
        }
        return (await _relay.openFile(media.id, target)).toString();
      case MediaKind.song || MediaKind.book:
        return media.source;
    }
  }

  Future<String> _openQobuzStream(PlayableMedia media) async {
    final raw = media.source.substring(qobuzStreamScheme.length + 1);
    final slash = raw.indexOf('/');
    if (slash <= 0 || slash == raw.length - 1) {
      throw const FormatException('Invalid Qobuz stream reference');
    }
    final extensionId = Uri.decodeComponent(raw.substring(0, slash));
    final trackId = Uri.decodeComponent(raw.substring(slash + 1));
    if (extensionId != 'qobuz-web' || trackId.trim().isEmpty) {
      throw const FormatException('Unsupported Qobuz stream reference');
    }

    final response = await PlatformBridge.downloadByStrategy(
      payload: DownloadRequestPayload(
        service: extensionId,
        downloadProvider: extensionId,
        providerTrackId: trackId,
        trackName: media.title,
        artistName: media.artist,
        albumName: media.album,
        albumArtist: media.albumArtist ?? media.artist,
        coverUrl: media.artUri ?? '',
        isrc: media.displayMetadata['isrc']?.toString() ?? '',
        trackNumber: media.trackNumber ?? 0,
        discNumber: media.discNumber ?? 0,
        durationMs: media.duration?.inMilliseconds ?? 0,
        source: extensionId,
        qobuzId: trackId,
        filenameFormat: '{artist} - {title}',
        outputDir: '',
        outputExt: '.flac',
        quality: 'HI_RES_LOSSLESS',
        embedMetadata: false,
        embedLyrics: false,
        useExtensions: true,
        useFallback: false,
        streamOnly: true,
      ),
      useExtensions: true,
      useFallback: false,
    );
    if (response['success'] != true) {
      final message =
          response['error']?.toString() ??
          response['message']?.toString() ??
          'Qobuz could not resolve this track';
      throw StateError(message);
    }

    final streamUrl = response['stream_url']?.toString().trim() ?? '';
    final uri = Uri.tryParse(streamUrl);
    if (uri == null || uri.host.isEmpty || uri.scheme != 'https') {
      throw StateError('Qobuz returned an invalid audio stream');
    }
    const qobuzAllowedHosts = {
      'api.zarz.moe',
      'www.qobuz.com',
      'qobuz.com',
      'play.qobuz.com',
      'open.qobuz.com',
      'static.qobuz.com',
      'streaming-qobuz-std.akamaized.net',
      'streaming.qobuz.com',
    };
    // The extension host already validated the initial URL against the
    // extension's manifest and any granted custom endpoint. Keep that origin
    // plus the manifest's known Qobuz redirect hosts for subsequent requests.
    final allowedHosts = {
      ...qobuzAllowedHosts,
      uri.host.toLowerCase(),
    };
    final rawHeaders = response['stream_headers'];
    final headers = <String, String>{};
    if (rawHeaders is Map) {
      for (final entry in rawHeaders.entries) {
        final key = entry.key.toString().trim();
        final value = entry.value?.toString() ?? '';
        if (key.isNotEmpty && value.isNotEmpty) headers[key] = value;
      }
    }
    return (
      await _relay.openFile(
        media.id,
        uri,
        headers: headers,
        allowedHosts: allowedHosts,
      )
    ).toString();
  }

  @override
  Future<void> close(String mediaId) => _relay.close(mediaId);

  @override
  ValueListenable<LiveStreamInfo?> get live => _relay.live;

  /// Reads what a station link is without starting a session.
  Future<StreamProbe> probe(Uri url) async {
    try {
      final inspection = await _resolver.inspect(url);
      final resource = inspection.resource;
      switch (resource.kind) {
        case StreamResourceKind.audio:
          return AudioStreamProbe(
            url: url,
            finalUrl: inspection.finalUrl,
            contentType: StreamPlaylists.audioContentType(
              inspection.contentType,
              inspection.head,
            ),
            icy: inspection.icy,
          );
        case StreamResourceKind.hls:
          return HlsStreamProbe(url: url, finalUrl: inspection.finalUrl);
        case StreamResourceKind.unknown:
          return FailedStreamProbe(
            StreamOpenException(StreamOpenFailure.notAudio, url: url),
          );
        case StreamResourceKind.playlist:
          if (resource.candidates.isEmpty) {
            return FailedStreamProbe(
              StreamOpenException(StreamOpenFailure.emptyPlaylist, url: url),
            );
          }
          StreamProbe? first;
          try {
            final stream = await _resolver.resolve(url);
            first = stream.isHls
                ? HlsStreamProbe(url: stream.url, finalUrl: stream.finalUrl)
                : AudioStreamProbe(
                    url: stream.url,
                    finalUrl: stream.finalUrl,
                    contentType: stream.contentType,
                    icy: stream.icy,
                  );
          } on StreamOpenException {
            first = null;
          }
          return PlaylistStreamProbe(
            url: url,
            format: resource.format,
            candidates: resource.candidates,
            first: first,
          );
      }
    } on StreamOpenException catch (error) {
      return FailedStreamProbe(error);
    }
  }

  /// Ends every session.
  Future<void> dispose() => _relay.dispose();

  static Uri? _webUrl(String source) {
    final url = Uri.tryParse(source.trim());
    if (url == null || url.host.isEmpty) return null;
    final scheme = url.scheme.toLowerCase();
    if (scheme == 'icy' || scheme == 'icyx') return url.replace(scheme: 'http');
    return scheme == 'http' || scheme == 'https' ? url : null;
  }

  /// Where [url] leads after redirects: a `HEAD`, or a one-byte `GET` for
  /// servers that refuse `HEAD`; [url] itself when neither answers.
  Future<Uri> _redirectTarget(Uri url) async {
    try {
      final response = await _http.head(url, timeout: _redirectProbeTimeout);
      await response.close();
      if (response.isSuccess) return response.finalUrl;
    } on OpenHttpException {
      // Some servers drop HEAD outright; the GET below decides.
    }
    try {
      final response = await _http.get(
        url,
        headers: const {'Range': 'bytes=0-0'},
        timeout: _redirectProbeTimeout,
      );
      await response.close();
      if (response.isSuccess) return response.finalUrl;
    } on OpenHttpException {
      // The engine reports the failure when it opens the address.
    }
    return url;
  }
}
