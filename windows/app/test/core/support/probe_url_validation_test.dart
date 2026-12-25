import 'package:flutter_test/flutter_test.dart';
import 'package:wayfork/core/support/probe_url_validation.dart';

void main() {
  test('accepts valid HTTPS URLs and normalizes scheme and outer space', () {
    final cases = <(String, String)>[
      (
        'https://cp.cloudflare.com/generate_204',
        'https://cp.cloudflare.com/generate_204',
      ),
      (
        '  HTTPS://Probe.Example/Path?Keep=Case  ',
        'https://Probe.Example/Path?Keep=Case',
      ),
      ('https://10.0.0.5:8443/health', 'https://10.0.0.5:8443/health'),
      ('https://127.0.0.1:1/a', 'https://127.0.0.1:1/a'),
      ('https://example.com:65535', 'https://example.com:65535'),
      ('https://[::1]/generate_204', 'https://[::1]/generate_204'),
      ('https://[2001:db8::1]:8443/p?x=1', 'https://[2001:db8::1]:8443/p?x=1'),
      ('https://[::ffff:192.0.2.1]/204', 'https://[::ffff:192.0.2.1]/204'),
    ];
    for (final (raw, expected) in cases) {
      expect(
        ProbeURLValidation.validate(raw),
        ProbeURLValidationResult.valid(expected),
        reason: 'expected $raw to normalize to $expected',
      );
    }
  });

  test('accepts exactly 256 UTF-8 bytes and rejects 257 bytes', () {
    const prefix = 'https://a.example/';
    final ok = '$prefix${'x' * (256 - prefix.length)}';
    final tooLong = '${ok}y';
    expect(ProbeURLValidation.validate(ok), ProbeURLValidationResult.valid(ok));
    expect(
      ProbeURLValidation.validate(tooLong),
      const ProbeURLValidationResult.invalid(ProbeURLValidationError.tooLong),
    );

    // Multi-byte UTF-8 counts bytes, not Dart UTF-16 code units.
    final multibyte = '$prefix${'é' * ((256 - prefix.length) ~/ 2 + 1)}';
    expect(
      ProbeURLValidation.validate(multibyte),
      const ProbeURLValidationResult.invalid(ProbeURLValidationError.tooLong),
    );
  });

  test('rejects invalid D4 inputs with specific errors', () {
    final cases = <(String, ProbeURLValidationError)>[
      ('', ProbeURLValidationError.empty),
      ('   \t\n  ', ProbeURLValidationError.empty),
      ('https://a.example/b c', ProbeURLValidationError.invalidCharacters),
      ('https://a.example/\u0000', ProbeURLValidationError.invalidCharacters),
      ('https://a.example/\u001f', ProbeURLValidationError.invalidCharacters),
      ('https://a.example/\u007f', ProbeURLValidationError.invalidCharacters),
      ('https://a.example/\u00a0/b', ProbeURLValidationError.invalidCharacters),
      ('http://example.com/204', ProbeURLValidationError.invalidScheme),
      ('ftp://example.com/204', ProbeURLValidationError.invalidScheme),
      ('example.com/204', ProbeURLValidationError.invalidScheme),
      (
        'https://example.com/204#frag',
        ProbeURLValidationError.containsFragment,
      ),
      ('https://example.com/204#', ProbeURLValidationError.containsFragment),
      (
        'https://user@example.com/204',
        ProbeURLValidationError.containsUserinfo,
      ),
      (
        'https://user:pass@example.com/204',
        ProbeURLValidationError.containsUserinfo,
      ),
      ('https:///204', ProbeURLValidationError.missingHost),
      ('https://?a=1', ProbeURLValidationError.missingHost),
      ('https://:443/204', ProbeURLValidationError.missingHost),
      ('https://exa\\mple.com/204', ProbeURLValidationError.invalidHost),
      ('https://[::1/204', ProbeURLValidationError.invalidHost),
      ('https://[]/204', ProbeURLValidationError.invalidHost),
      ('https://[fe80::1%25en0]/204', ProbeURLValidationError.invalidHost),
      ('https://[not-ipv6]/204', ProbeURLValidationError.invalidHost),
      ('https://example.com:/204', ProbeURLValidationError.invalidPort),
      ('https://example.com:0/204', ProbeURLValidationError.invalidPort),
      ('https://example.com:65536/204', ProbeURLValidationError.invalidPort),
      ('https://example.com:abc/204', ProbeURLValidationError.invalidPort),
      ('https://[::1]:0/204', ProbeURLValidationError.invalidPort),
      ('https://[::1]:65536/204', ProbeURLValidationError.invalidPort),
      ('https://[::1]abc/204', ProbeURLValidationError.invalidHost),
      ('https://a:b:c/204', ProbeURLValidationError.invalidHost),
      ('https://a]b/204', ProbeURLValidationError.invalidHost),
      ('https://a[b/204', ProbeURLValidationError.invalidHost),
    ];
    for (final (raw, expected) in cases) {
      expect(
        ProbeURLValidation.validate(raw),
        ProbeURLValidationResult.invalid(expected),
        reason: 'expected $raw to fail with $expected',
      );
    }
  });
}
