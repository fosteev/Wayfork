import 'dart:convert';
import 'dart:io';

/// Validation errors for `Settings.probeURL` / `RuntimePlan.probeURL` (D4).
enum ProbeURLValidationError {
  empty('Enter an HTTPS URL.'),
  tooLong('Probe URL must be 256 bytes or fewer.'),
  invalidCharacters(
    'Probe URL must not contain whitespace or control characters.',
  ),
  invalidScheme('Probe URL must start with https://.'),
  containsFragment('Probe URL must not contain a # fragment.'),
  containsUserinfo('Probe URL must not contain a username or password.'),
  missingHost('Probe URL must include a host.'),
  invalidHost('Probe URL host is invalid.'),
  invalidPort('Probe URL port must be between 1 and 65535.'),
  invalidURL('Enter a valid HTTPS URL.');

  const ProbeURLValidationError(this.description);

  final String description;
}

sealed class ProbeURLValidationResult {
  const ProbeURLValidationResult();

  const factory ProbeURLValidationResult.valid(String value) = ProbeURLValid;
  const factory ProbeURLValidationResult.invalid(
    ProbeURLValidationError error,
  ) = ProbeURLInvalid;
}

final class ProbeURLValid extends ProbeURLValidationResult {
  const ProbeURLValid(this.value);

  final String value;

  @override
  bool operator ==(Object other) =>
      other is ProbeURLValid && value == other.value;

  @override
  int get hashCode => Object.hash(runtimeType, value);
}

final class ProbeURLInvalid extends ProbeURLValidationResult {
  const ProbeURLInvalid(this.error);

  final ProbeURLValidationError error;

  @override
  bool operator ==(Object other) =>
      other is ProbeURLInvalid && error == other.error;

  @override
  int get hashCode => Object.hash(runtimeType, error);
}

/// Shared validation for `Settings.probeURL` / `RuntimePlan.probeURL` (D4),
/// mirroring Swift `ProbeURLValidation` and Go `ValidateProbeURL`.
abstract final class ProbeURLValidation {
  static const maxUTF8Bytes = 256;
  static final _whitespace = RegExp(r'\s', unicode: true);

  /// Validates [raw] and returns the normalized URL string (outer whitespace
  /// trimmed, scheme lowercased to `https://`, path and query case preserved).
  static ProbeURLValidationResult validate(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.empty,
      );
    }
    final bytes = utf8.encode(trimmed);
    if (bytes.length > maxUTF8Bytes) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.tooLong,
      );
    }
    if (bytes.any((b) => b <= 0x1F || b == 0x7F) ||
        _whitespace.hasMatch(trimmed)) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.invalidCharacters,
      );
    }
    if (trimmed.contains('#')) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.containsFragment,
      );
    }

    final schemeEnd = trimmed.indexOf('://');
    if (schemeEnd < 0) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.invalidScheme,
      );
    }
    final scheme = trimmed.substring(0, schemeEnd);
    if (scheme.toLowerCase() != 'https') {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.invalidScheme,
      );
    }

    final afterScheme = trimmed.substring(schemeEnd + 3);
    final slashIndex = afterScheme.indexOf('/');
    final queryIndex = afterScheme.indexOf('?');
    final int authorityEnd;
    if (slashIndex >= 0 && queryIndex >= 0) {
      authorityEnd = slashIndex < queryIndex ? slashIndex : queryIndex;
    } else if (slashIndex >= 0) {
      authorityEnd = slashIndex;
    } else if (queryIndex >= 0) {
      authorityEnd = queryIndex;
    } else {
      authorityEnd = afterScheme.length;
    }
    final authority = afterScheme.substring(0, authorityEnd);
    final normalized = 'https://$afterScheme';

    if (authority.contains('@')) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.containsUserinfo,
      );
    }
    if (authority.contains('\\')) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.invalidHost,
      );
    }
    if (authority.isEmpty) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.missingHost,
      );
    }

    if (authority.startsWith('[')) {
      final closeBracket = authority.indexOf(']');
      if (closeBracket < 0) {
        return const ProbeURLValidationResult.invalid(
          ProbeURLValidationError.invalidHost,
        );
      }
      final ipv6Host = authority.substring(1, closeBracket);
      if (ipv6Host.isEmpty || !_isValidIPv6(ipv6Host)) {
        return const ProbeURLValidationResult.invalid(
          ProbeURLValidationError.invalidHost,
        );
      }
      final tail = authority.substring(closeBracket + 1);
      if (tail.isNotEmpty) {
        if (!tail.startsWith(':')) {
          return const ProbeURLValidationResult.invalid(
            ProbeURLValidationError.invalidHost,
          );
        }
        if (!_isValidPort(tail.substring(1))) {
          return const ProbeURLValidationResult.invalid(
            ProbeURLValidationError.invalidPort,
          );
        }
      }
    } else {
      if (authority.contains('[') || authority.contains(']')) {
        return const ProbeURLValidationResult.invalid(
          ProbeURLValidationError.invalidHost,
        );
      }
      final colon = authority.indexOf(':');
      if (colon >= 0) {
        final host = authority.substring(0, colon);
        if (host.isEmpty) {
          return const ProbeURLValidationResult.invalid(
            ProbeURLValidationError.missingHost,
          );
        }
        final portText = authority.substring(colon + 1);
        if (portText.contains(':')) {
          return const ProbeURLValidationResult.invalid(
            ProbeURLValidationError.invalidHost,
          );
        }
        if (!_isValidPort(portText)) {
          return const ProbeURLValidationResult.invalid(
            ProbeURLValidationError.invalidPort,
          );
        }
      }
    }

    final uri = Uri.tryParse(normalized);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      return const ProbeURLValidationResult.invalid(
        ProbeURLValidationError.invalidURL,
      );
    }

    return ProbeURLValidationResult.valid(normalized);
  }

  static bool _isValidPort(String text) {
    if (text.isEmpty) return false;
    for (final unit in text.codeUnits) {
      if (unit < 0x30 || unit > 0x39) return false;
    }
    final port = int.tryParse(text);
    return port != null && port >= 1 && port <= 65535;
  }

  static bool _isValidIPv6(String host) {
    if (host.contains('%')) return false;
    final parsed = InternetAddress.tryParse(host);
    return parsed != null && parsed.type == InternetAddressType.IPv6;
  }
}
