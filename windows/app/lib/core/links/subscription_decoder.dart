import 'dart:convert';
import 'dart:io';

import 'package:wayfork/core/links/proxy_link_parser.dart';

/// One line of a subscription body after decoding: a link the parser
/// accepted, a line it did not, with the reason shown next to it, or a
/// provider notice — a link to a placeholder address whose name is a message
/// to the user. Line numbers are 1-based and count lines of the decoded text.
sealed class SubscriptionEntry {
  const SubscriptionEntry({required this.line});

  final int line;
}

final class SubscriptionLink extends SubscriptionEntry {
  const SubscriptionLink(this.link, {required super.line, required this.uri});

  final ProxyLink link;
  final String uri;
}

final class SubscriptionSkipped extends SubscriptionEntry {
  const SubscriptionSkipped({required super.line, required this.reason});

  final String reason;
}

final class SubscriptionNotice extends SubscriptionEntry {
  const SubscriptionNotice({required super.line, required this.text});

  final String text;
}

/// Dart twin of Swift's `SubscriptionDecoder` (docs/design/04-tunnels.md,
/// "Subscriptions"), replaying `fixtures/links/subscription.json`. Pure: the
/// body comes from `SubscriptionFetcher`.
abstract final class SubscriptionDecoder {
  static const schemes = ['vless://', 'ss://', 'trojan://', 'vmess://'];

  /// Plain link lines win; otherwise the whole body is tried as base64 of
  /// such lines. Anything else (YAML, JSON, HTML) is refused. Lines the link
  /// parser refuses are reported per line, never fatal.
  static List<SubscriptionEntry> decode(String body) {
    final text = _normalized(body);
    if (text.isEmpty) {
      throw const ProxyLinkException(
        ProxyLinkError.invalid,
        'subscription is empty',
      );
    }
    final List<String> lines;
    if (_containsLinkLine(text)) {
      lines = text.split('\n');
    } else {
      final decoded = _decodeBase64Body(text);
      if (decoded == null || !_containsLinkLine(decoded)) {
        throw const ProxyLinkException(
          ProxyLinkError.invalid,
          'not a list of links',
        );
      }
      lines = decoded.split('\n');
    }

    final entries = <SubscriptionEntry>[];
    for (var index = 0; index < lines.length; index++) {
      final line = lines[index].trim();
      final number = index + 1;
      if (line.isEmpty || line.startsWith('#') || line.startsWith('//')) {
        continue;
      }
      final schemeEnd = line.indexOf('://');
      if (schemeEnd == -1) {
        entries.add(SubscriptionSkipped(line: number, reason: 'not a link'));
        continue;
      }
      final scheme = line.substring(0, schemeEnd + 3).toLowerCase();
      if (!schemes.contains(scheme)) {
        entries.add(
          SubscriptionSkipped(
            line: number,
            reason: 'unsupported scheme $scheme',
          ),
        );
        continue;
      }
      try {
        final link = ProxyLinkParser.parse(line);
        entries.add(
          isPlaceholder(link.server)
              ? SubscriptionNotice(line: number, text: _noticeText(line, link))
              : SubscriptionLink(link, line: number, uri: line),
        );
      } on ProxyLinkException catch (error) {
        entries.add(SubscriptionSkipped(line: number, reason: error.message));
      }
    }
    return entries;
  }

  static const noticeWithoutText = '(notice without text)';

  /// Panels write messages to the user as servers no tunnel can reach: the
  /// unspecified address or loopback. Such a line is a notice, never a server.
  static bool isPlaceholder(String server) {
    var host = server;
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    // tryParse alone accepts forms such as `127.1`; only dotted quads and
    // colon-hex count, as in the Swift twin's inet_pton.
    final isV4 = RegExp(r'^\d{1,3}(\.\d{1,3}){3}$').hasMatch(host);
    final address = (isV4 || host.contains(':'))
        ? InternetAddress.tryParse(host)
        : null;
    if (address == null) return false;
    final bytes = address.rawAddress;
    if (bytes.every((byte) => byte == 0)) return true;
    if (address.type == InternetAddressType.IPv4) return bytes[0] == 127;
    return bytes.take(15).every((byte) => byte == 0) && bytes[15] == 1;
  }

  /// The whole message: the URI fragment, not `linkName`, which the parsers
  /// cut to a tunnel name's length and fill with the server when empty. VMess
  /// keeps its message in the JSON `ps`, which only `linkName` carries.
  static String _noticeText(String line, ProxyLink link) {
    var text = '';
    if (link is ProxyLinkVMess) {
      text = link.linkName == link.server ? '' : link.linkName;
    } else {
      final hash = line.indexOf('#');
      if (hash != -1) {
        final fragment = line.substring(hash + 1);
        try {
          text = Uri.decodeComponent(fragment).trim();
        } on ArgumentError {
          text = fragment.trim();
        } on FormatException {
          text = fragment.trim();
        }
      }
    }
    return text.isEmpty ? noticeWithoutText : text;
  }

  /// Whether a subscription-looking URL was pasted where a link was expected.
  static bool isURL(String text) {
    final lowercased = text.trim().toLowerCase();
    return lowercased.startsWith('https://') ||
        lowercased.startsWith('http://');
  }

  static String _normalized(String body) =>
      body.replaceAll('\r\n', '\n').replaceAll('\r', '\n').trim();

  static bool _containsLinkLine(String text) => text.split('\n').any((line) {
    final lowercased = line.trim().toLowerCase();
    return schemes.any(lowercased.startsWith);
  });

  static final _base64Alphabet = RegExp(r'^[A-Za-z0-9+/=]*$');

  /// Standard or URL-safe alphabet, padding optional, whitespace anywhere
  /// (exporters wrap the base64 at 76 columns).
  static String? _decodeBase64Body(String text) {
    final compact = text
        .replaceAll(RegExp(r'\s'), '')
        .replaceAll('-', '+')
        .replaceAll('_', '/');
    if (!_base64Alphabet.hasMatch(compact)) return null;
    final unpadded = compact.replaceAll(RegExp(r'=+$'), '');
    if (unpadded.isEmpty || unpadded.length % 4 == 1) return null;
    final padded = unpadded + '=' * ((4 - unpadded.length % 4) % 4);
    try {
      return _normalized(utf8.decode(base64.decode(padded)));
    } on FormatException {
      return null;
    }
  }
}
