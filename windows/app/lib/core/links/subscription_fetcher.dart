import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:wayfork/core/links/proxy_link_parser.dart';
import 'package:wayfork/core/links/subscription_device_id.dart';
import 'package:wayfork/core/version.dart';

/// The panel's verdict on the device, from the `x-hwid-*` response headers.
enum DeviceLimitStatus {
  none,

  /// `x-hwid-max-devices-reached: true`.
  limitReached,

  /// `x-hwid-not-supported: true`: the panel did not accept the device ID
  /// (or got none).
  rejected;

  /// Reads the status from response headers; [header] looks a name up
  /// case-insensitively, values compare case-insensitively to `true`.
  static DeviceLimitStatus fromHeaders(String? Function(String name) header) {
    bool isTrue(String name) => header(name)?.trim().toLowerCase() == 'true';
    if (isTrue('x-hwid-max-devices-reached')) return limitReached;
    if (isTrue('x-hwid-not-supported')) return rejected;
    return none;
  }
}

/// A fetched subscription: the body for `SubscriptionDecoder` and the device
/// verdict.
final class SubscriptionResponse {
  const SubscriptionResponse({
    required this.body,
    this.deviceLimit = DeviceLimitStatus.none,
    this.sentDeviceId = true,
  });

  final String body;
  final DeviceLimitStatus deviceLimit;

  /// Whether the request carried `x-hwid`; false only when the machine ID was
  /// unreadable.
  final bool sentDeviceId;
}

/// Fetches a subscription body for `SubscriptionDecoder`
/// (docs/design/04-tunnels.md, "Subscriptions"): https only, redirects
/// followed, 15 s, 1 MiB, a neutral User-Agent so converters answer with raw
/// links rather than Clash YAML, and the device headers device-limited panels
/// require ("Device ID and provider notices"). The URL is a bearer token —
/// callers must not log or store it; this class never does.
abstract final class SubscriptionFetcher {
  static const timeout = Duration(seconds: 15);
  static const maxBodyBytes = 1048576;

  static Future<SubscriptionResponse> fetch(
    Uri url, {
    DeviceFacts? device,
    HttpClient? client,
  }) async {
    if (url.scheme.toLowerCase() != 'https') {
      throw const ProxyLinkException(
        ProxyLinkError.unsupported,
        'subscriptions must use https',
      );
    }
    final http = client ?? HttpClient();
    http.connectionTimeout = timeout;
    http.userAgent = 'Wayfork/${WayforkVersion.app}';
    // The host the user pasted, before any redirect, keys the device ID.
    final deviceHeaders = device?.headers(url.host) ?? const <String, String>{};
    try {
      final HttpClientResponse response;
      final List<int> bytes;
      try {
        final request = await http.getUrl(url).timeout(timeout);
        request.headers.set(HttpHeaders.acceptHeader, 'text/plain, */*;q=0.1');
        deviceHeaders.forEach(request.headers.set);
        response = await request.close().timeout(timeout);
        bytes = await response
            .fold<List<int>>([], (all, chunk) => all..addAll(chunk))
            .timeout(timeout);
      } on Object catch (error) {
        throw ProxyLinkException(ProxyLinkError.invalid, _describe(error));
      }
      final finalUrl = response.redirects.isEmpty
          ? url
          : response.redirects.last.location;
      if (finalUrl.scheme.toLowerCase() != 'https' && finalUrl.hasScheme) {
        throw const ProxyLinkException(
          ProxyLinkError.unsupported,
          'subscription redirected away from https',
        );
      }
      if (response.statusCode < 200 || response.statusCode > 299) {
        throw ProxyLinkException(
          ProxyLinkError.invalid,
          'server answered ${response.statusCode}',
        );
      }
      if (bytes.length > maxBodyBytes) {
        throw const ProxyLinkException(
          ProxyLinkError.invalid,
          'subscription is larger than 1 MiB',
        );
      }
      final deviceLimit = DeviceLimitStatus.fromHeaders(response.headers.value);
      try {
        return SubscriptionResponse(
          body: utf8.decode(bytes),
          deviceLimit: deviceLimit,
          sentDeviceId: deviceHeaders.containsKey('x-hwid'),
        );
      } on FormatException {
        throw const ProxyLinkException(
          ProxyLinkError.invalid,
          'subscription is not text',
        );
      }
    } finally {
      if (client == null) http.close(force: true);
    }
  }

  static String _describe(Object error) => switch (error) {
    TimeoutException() => 'timed out',
    SocketException(:final message) => message,
    HttpException(:final message) => message,
    _ => '$error',
  };
}
