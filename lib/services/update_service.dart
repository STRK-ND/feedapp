import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/foundation.dart';
import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';

import '../di/service_locator.dart';
import '../providers/version_provider.dart';
import '../utils/constants.dart';
import '../utils/error_handler.dart';
import '../utils/helpers.dart';
import 'notification_service.dart';

/// UpdateService — GitHub Releases based OTA.
///
/// Two install paths:
///  - `downloadApk` + `triggerInstall`: in-app download → Android system
///    installer via `open_filex` (Reeder-style, one tap inside our app).
///  - `openDownloadUrl`: legacy browser-handoff fallback for users
///    without the install permission or on platforms where the
///    installer intent is unavailable.
///
/// Manifest update only adds new code; existing public surface is
/// stable. `checkForUpdates` and `ignoreVersion` are unchanged.
class UpdateService {
  // GitHub repository URL for OTA update metadata. Overridable at build
  // time (--dart-define=UPDATES_REPO=owner/name) so forks don't edit source.
  static const String githubApiUrl =
      'https://api.github.com/repos/${String.fromEnvironment('UPDATES_REPO', defaultValue: 'STRK-ND/feedapp')}/releases/latest';

  // Android MIME type for an APK file. Used when opening the cached
  // APK with the system installer intent.
  static const String _apkMimeType = 'application/vnd.android.package-archive';

  // Diagnostic state for manual checks (Settings / Feed menu) to distinguish
  // up-to-date from rate-limit or network failures.
  static bool lastCheckRateLimited = false;
  static bool lastCheckSucceeded = false;

  // Keys for SharedPreferences
  static const String _lastCheckedKey = 'last_update_check';
  static const String _ignoredVersionKey = 'ignored_update_version';

  /// Injected client wins (tests); otherwise reuse the DI-registered shared
  /// client so requests ride its one keep-alive pool; only a bare unit-test
  /// call with no DI gets a throwaway client, reported via [onOwned] so the
  /// caller closes it.
  static http.Client _resolveHttpClient(
    http.Client? injected,
    void Function(http.Client) onOwned,
  ) {
    if (injected != null) return injected;
    if (getIt.isRegistered<http.Client>()) return getIt<http.Client>();
    final created = http.Client();
    onOwned(created);
    return created;
  }

  /// Check for updates (throttle to at most once per hour).
  /// Behavior unchanged from before the OTA pass.
  /// `client` is optional and injectable so tests can mock the
  /// GitHub HTTP call; defaults to a real [http.Client].
  static Future<UpdateInfo?> checkForUpdates({
    bool forceCheck = false,
    http.Client? client,
  }) async {
    http.Client? ownedClient;
    lastCheckRateLimited = false;
    lastCheckSucceeded = false;
    try {
      final prefs = await SharedPreferences.getInstance();
      final lastChecked = prefs.getInt(_lastCheckedKey) ?? 0;
      final now = DateTime.now().millisecondsSinceEpoch;
      const oneHourInMs = 3600000;

      if (!forceCheck && (now - lastChecked) < oneHourInMs) {
        return null;
      }

      final response = await _resolveHttpClient(
        client,
        (c) => ownedClient = c,
      ).get(
            Uri.parse(githubApiUrl),
            headers: {'Accept': 'application/vnd.github.v3+json'},
          )
          .timeout(const Duration(seconds: 10));

      // P-2 follow-up: GitHub buckets the unauthenticated limit (60/hour)
      // per source IP, so on CGNAT/NAT the budget is shared with every
      // other user behind that egress. Surface exhaustion instead of
      // degrading to the same silent null as every other error path.
      if (response.statusCode == 403 || response.statusCode == 429) {
        lastCheckRateLimited = true;
        final reset = response.headers['x-ratelimit-reset'];
        unawaited(
          ErrorHandler.logWarning(
            'GitHub update check rate-limited (reset at $reset). '
            'Update notifications will be missed until then.',
          ),
        );
        return null;
      }

      if (response.statusCode == 200) {
        lastCheckSucceeded = true;
        final data = json.decode(response.body) as Map<String, dynamic>;
        final latestVersion = data['tag_name'] as String;

        // Remove 'v' prefix if present
        final cleanVersion = latestVersion.startsWith('v')
            ? latestVersion.substring(1)
            : latestVersion;

        final currentVersion = await VersionProvider.getVersionWithoutBuild();

        await prefs.setInt(_lastCheckedKey, now);

        if (Helpers.isNewerVersion(currentVersion, cleanVersion)) {
          final ignoredVersion = prefs.getString(_ignoredVersionKey);
          if (ignoredVersion != cleanVersion) {
            final info = UpdateInfo(
              version: cleanVersion,
              releaseDate: data['published_at'] as String,
              downloadUrl: _getApkDownloadUrl(data),
              checksumUrl: _getChecksumUrl(data, latestVersion),
              releaseNotes: data['body'] as String? ?? '',
              htmlUrl: data['html_url'] as String,
            );
            // Best-effort: surface an OTA heads-up notification
            // when a published release is detected, so users who
            // don't open the app on launch day still get a nudge.
            // Silent no-op if the user disabled notifications or
            // if this version was already announced.
            try {
              await NotificationService().announceUpdate(info);
            } catch (e) {
              debugPrint('[UpdateService] announceUpdate failed: $e');
            }
            return info;
          }
        }
      }
      return null;
    } catch (e) {
      debugPrint('Error checking for updates: $e');
      return null;
    } finally {
      // Close the per-call client so its connection pool isn't leaked; an
      // injected client is owned by the caller (data-layer L7).
      ownedClient?.close();
    }
  }

  /// Extract the .apk asset URL from a GitHub release payload.
  static String _getApkDownloadUrl(Map<String, dynamic> releaseData) {
    final assets = releaseData['assets'] as List<dynamic>?;
    if (assets != null && assets.isNotEmpty) {
      String? fallbackApkUrl;
      for (final asset in assets) {
        final name = asset['name'] as String?;
        if (name != null && name.endsWith('.apk')) {
          final url = asset['browser_download_url'] as String?;
          if (url != null) {
            // Prefer universal or main branded APK if multiple per-arch APKs exist
            if (name.toLowerCase().contains('universal') ||
                !name.contains('-arm') && !name.contains('-x86')) {
              return url;
            }
            fallbackApkUrl ??= url;
          }
        }
      }
      if (fallbackApkUrl != null) return fallbackApkUrl;
    }
    return releaseData['html_url'] as String? ?? '';
  }

  /// Extract the SHA256SUMS asset URL for [tag] (e.g. `SHA256SUMS-v1.2.2.txt`,
  /// published by the release pipeline). Returns null when the release does
  /// not carry checksums — downloadApk then refuses the silent-install path
  /// and falls back to the browser download, fail-closed.
  static String? _getChecksumUrl(Map<String, dynamic> releaseData, String tag) {
    final assets = releaseData['assets'] as List<dynamic>?;
    if (assets == null) return null;
    final cleanTag = tag.startsWith('v') ? tag.substring(1) : tag;
    for (final asset in assets) {
      final name = asset['name'] as String?;
      if (name != null &&
          (name == 'SHA256SUMS-$tag.txt' ||
              name == 'SHA256SUMS-v$cleanTag.txt' ||
              name == 'SHA256SUMS-$cleanTag.txt' ||
              name == 'SHA256SUMS.txt')) {
        return asset['browser_download_url'] as String?;
      }
    }
    return null;
  }

  /// Filename of the downloadable asset at [url], with percent-encoding
  /// resolved. GitHub encodes spaces in asset names as `%20` inside download
  /// URLs while SHA256SUMS entries carry the literal name, so lookup keys
  /// must be decoded to match (e.g. `Curated%20Feeds%20v1.0.0.apk` →
  /// `Curated Feeds v1.0.0.apk`). Falls back to [fallback] for segment-less
  /// or empty final segments.
  static String extractApkFileName(String url, {required String fallback}) {
    final segments = Uri.parse(url).pathSegments;
    if (segments.isEmpty) return fallback;
    final decoded = Uri.decodeComponent(segments.last);
    return decoded.isEmpty ? fallback : decoded;
  }

  /// Fetch the published SHA256SUMS file and return the expected digest for
  /// [apkFileName], or null when the file/entry is missing or malformed.
  static Future<String?> fetchExpectedChecksum({
    required String checksumUrl,
    required String apkFileName,
    http.Client? client,
  }) async {
    http.Client? ownedClient;
    try {
      final response = await _resolveHttpClient(
        client,
        (c) => ownedClient = c,
      ).get(Uri.parse(checksumUrl))
          .timeout(const Duration(seconds: 10));
      if (response.statusCode != 200) return null;
      // Format: one "<sha256>  <filename>" pair per line (sha256sum output).
      // Filenames may contain spaces (e.g. "Curated Feeds v1.0.0.apk"), so
      // the first token is the digest and everything after the first
      // whitespace run is the filename — do not require exactly two columns.
      // Also handles binary-mode output (e.g. "<sha256> *filename").
      for (final line in response.body.split('\n')) {
        final match = RegExp(
          r'^([0-9A-Fa-f]{64})\s+(.+)$',
        ).firstMatch(line.trim());
        if (match == null) continue;
        final candidate = match
            .group(2)!
            .replaceFirst(RegExp(r'^\*'), '')
            .trim();
        if (candidate == apkFileName) {
          return match.group(1)!.toLowerCase();
        }
      }
      return null;
    } catch (e) {
      debugPrint('[UpdateService] Failed to fetch checksums: $e');
      return null;
    } finally {
      ownedClient?.close();
    }
  }

  /// Mark a version as ignored.
  static Future<void> ignoreVersion(String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_ignoredVersionKey, version);
  }

  /// Fallback: open the APK URL in the system browser.
  /// Used when in-app download/install fails (no install permission,
  /// unsupported platform, IO error, etc.) — never strand the user.
  ///
  /// §7 hardening: the URL is *remote, unvalidated* data — it comes from
  /// the GitHub Releases API response, so it is only as trustworthy as
  /// that response (or whoever controls DNS/CDN for it). Restrict the
  /// scheme to http/https, exactly as the article-link launcher does, so a
  /// hostile or compromised release payload cannot hand an `intent://`,
  /// `file://`, or `content://` URI to the system installer/browser. The
  /// install path itself stays checksum-gated independently.
  static Future<bool> openDownloadUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return false;
    // Scheme allowlist: only real web URLs may leave the app (blocks
    // intent:// and other app-handoff schemes).
    if (uri.scheme != 'http' && uri.scheme != 'https') {
      return false;
    }
    if (await canLaunchUrl(uri)) {
      return await launchUrl(uri, mode: LaunchMode.externalApplication);
    }
    return false;
  }

  /// Download the release APK to the device temp dir.
  ///
  /// Returns a handle to the saved file. Throws (and is caught by the
  /// dialog) on network/IO failure so the caller can fall back to
  /// `openDownloadUrl`.
  ///
  /// Verification: when [checksumUrl] is provided, the streamed bytes are
  /// hashed while downloading and compared against the digest published in
  /// the release's SHA256SUMS asset; a mismatch (or an unusable checksum
  /// file) throws before the file is ever renamed to its installable name.
  /// Without [checksumUrl] the download is kept but the caller must treat
  /// the handle as unverified — `installable` is false and `triggerInstall`
  /// refuses it, so no unverified APK can reach the system installer.
  ///
  /// Streams via `http.Client().send` straight to disk — the whole APK is
  /// never held in memory — and aborts as soon as [AppConfig.maxApkDownloadSizeMB]
  /// is exceeded (the cap was previously declared but never checked, and a
  /// `bodyBytes` download would OOM long before disk ran out). `onProgress`
  /// receives 0.0–1.0 when content-length is known; null otherwise means
  /// indeterminate. `client` is optional and injectable for tests,
  /// mirroring [checkForUpdates].
  static Future<UpdateDownloadHandle> downloadApk({
    required String url,
    required String version,
    String? checksumUrl,
    http.Client? client,
    void Function(double? progress)? onProgress,
  }) async {
    http.Client? ownedClient;
    final owned = _resolveHttpClient(client, (c) => ownedClient = c);
    File? file;
    try {
      // Resolve the expected digest BEFORE spending the download: a release
      // without a usable SHA256SUMS entry must not be silently installed.
      final apkFileName = extractApkFileName(
        url,
        fallback: 'curatedfeeds-$version.apk',
      );
      String? expectedDigest;
      if (checksumUrl != null && checksumUrl.isNotEmpty) {
        expectedDigest = await fetchExpectedChecksum(
          checksumUrl: checksumUrl,
          apkFileName: apkFileName,
          client: client,
        );
        if (expectedDigest == null) {
          throw HttpException(
            'Release checksum file unusable for $apkFileName',
            uri: Uri.parse(url),
          );
        }
      }

      final request = http.Request('GET', Uri.parse(url));
      final response = await owned
          .send(request)
          .timeout(const Duration(minutes: 4));

      if (response.statusCode != 200) {
        throw HttpException(
          'Download failed: ${response.statusCode}',
          uri: Uri.parse(url),
        );
      }

      final expectedBytes = response.contentLength;
      const maxBytes = AppConfig.maxApkDownloadSizeMB * 1024 * 1024;
      if (expectedBytes != null && expectedBytes > maxBytes) {
        throw HttpException(
          'Download too large: $expectedBytes bytes',
          uri: Uri.parse(url),
        );
      }

      final dir = await getTemporaryDirectory();
      final safeVersion = version.replaceAll(RegExp(r'[^0-9A-Za-z._-]'), '_');
      // Write to a .part file first so an interrupted download can't be
      // mistaken for a complete installable APK.
      file = File('${dir.path}/curatedfeeds-$safeVersion.apk.part');

      final sink = file.openWrite();
      var received = 0;
      // Hash while streaming: package:crypto delivers the Digest to the
      // collector sink when the conversion is closed.
      final digestCollector = _DigestCollector();
      final digestSink = expectedDigest != null
          ? crypto.sha256.startChunkedConversion(digestCollector)
          : null;
      try {
        await for (final chunk in response.stream) {
          received += chunk.length;
          if (received > maxBytes) {
            throw HttpException(
              'Download exceeded ${AppConfig.maxApkDownloadSizeMB}MB limit',
              uri: Uri.parse(url),
            );
          }
          sink.add(chunk);
          digestSink?.add(chunk);
          if (onProgress != null) {
            onProgress(
              expectedBytes != null && expectedBytes > 0
                  ? (received / expectedBytes).clamp(0.0, 1.0)
                  : null,
            );
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }

      // Verify the streamed bytes against the published digest before the
      // file becomes an installable APK (no .part suffix). On mismatch the
      // file is deleted by the finally block below.
      var verified = false;
      if (digestSink != null) {
        digestSink.close();
        final actual = digestCollector.digest!.toString();
        verified = actual == expectedDigest;
        if (!verified) {
          debugPrint(
            '[UpdateService] Checksum mismatch: '
            'expected $expectedDigest, got $actual',
          );
          throw HttpException('APK checksum mismatch', uri: Uri.parse(url));
        }
      }

      final complete = File(file.path.replaceAll(RegExp(r'\.part$'), ''));
      if (await complete.exists()) {
        try {
          await complete.delete();
        } catch (_) {}
      }
      await file.rename(complete.path);
      return UpdateDownloadHandle(
        file: complete,
        version: version,
        sizeBytes: received,
        installable: expectedDigest != null ? verified : false,
      );
    } finally {
      // Never leave a partial file behind on failure.
      if (file != null && await file.exists()) {
        try {
          await file.delete();
        } catch (_) {}
      }
      ownedClient?.close();
    }
  }

  /// Hand the cached APK to the Android system installer. Returns
  /// `true` if `open_filex` resolved an installer intent, `false`
  /// otherwise (caller falls back to browser handoff).
  ///
  /// Fail-closed: refuses files whose download was not checksum-verified
  /// ([UpdateDownloadHandle.installable] is false). Older call sites that
  /// hand over a bare file bypass this check — the handle-based API is the
  /// only sanctioned install route.
  static Future<bool> triggerInstall({
    required UpdateDownloadHandle handle,
  }) async {
    if (!handle.installable) {
      debugPrint(
        '[UpdateService] Install refused: APK was not checksum-verified.',
      );
      return false;
    }
    final apkFile = handle.file;
    if (defaultTargetPlatform != TargetPlatform.android) {
      return false;
    }
    final fileExists = await apkFile.exists();
    if (!fileExists) {
      debugPrint('[UpdateService] APK missing at ${apkFile.path}');
      return false;
    }
    final result = await OpenFilex.open(apkFile.path, type: _apkMimeType);
    // result.type contains a string status. Anything other than
    // 'done' / 'opened' means we did not successfully start the
    // installer.
    if (result.type != ResultType.done) {
      debugPrint(
        '[UpdateService] triggerInstall failed: ${result.type} — ${result.message}',
      );
      return false;
    }
    return true;
  }
}

class UpdateInfo {
  final String version;
  final String releaseDate;
  final String downloadUrl;

  /// Release SHA256SUMS asset URL (null when the release predates checksum
  /// publishing). Drives the fail-closed verification in [downloadApk].
  final String? checksumUrl;
  final String releaseNotes;
  final String htmlUrl;

  UpdateInfo({
    required this.version,
    required this.releaseDate,
    required this.downloadUrl,
    this.checksumUrl,
    required this.releaseNotes,
    required this.htmlUrl,
  });
}

/// A handle to a downloaded APK on disk. Returned by `downloadApk`
/// for the dialog to pass into `triggerInstall`.
///
/// [installable] is true only when the streamed bytes matched the digest
/// published in the release's SHA256SUMS asset. `triggerInstall` refuses
/// handles that are not installable, so an unverified APK can never reach
/// the system installer.
class UpdateDownloadHandle {
  final File file;
  final String version;
  final int sizeBytes;
  final bool installable;

  const UpdateDownloadHandle({
    required this.file,
    required this.version,
    required this.sizeBytes,
    this.installable = false,
  });
}

/// Receives the final Digest from the streaming sha256 conversion.
class _DigestCollector implements Sink<crypto.Digest> {
  crypto.Digest? digest;

  @override
  void add(crypto.Digest d) => digest = d;

  @override
  void close() {}
}
