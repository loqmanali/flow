import 'dart:io';

import 'package:flow/src/deploy/services/apple_preflight_service.dart';
import 'package:test/test.dart';

void main() {
  const config = <String, dynamic>{
    'app_identifier': 'com.example.dev',
    'team_id': 'TEAMID',
    'app_store_connect': {
      'key_id': 'KEY',
      'issuer_id': 'ISSUER',
      'key_filepath': '/tmp/key.p8',
    },
  };
  test('credentials are required before any command runs', () async {
    var called = false;
    await expectLater(
      ApplePreflightService.verifyAccess(
        iosConfig: {},
        commandRunner: (_) async {
          called = true;
          return ProcessResult(0, 0, '', '');
        },
      ),
      throwsException,
    );
    expect(called, isFalse);
  });
  test('success passes the intended team and app to the checker', () async {
    await ApplePreflightService.verifyAccess(
      iosConfig: config,
      commandRunner: (input) async {
        expect(input['app_identifier'], 'com.example.dev');
        expect(input['team_id'], 'TEAMID');
        expect(input['key_id'], 'KEY');
        return ProcessResult(0, 0, '', '');
      },
    );
  });
  test('agreement, signing and connectivity failures stop before build', () async {
    for (final reason in [
      'PLA update required',
      'No iOS Distribution certificate',
      'network timeout',
    ]) {
      await expectLater(
        ApplePreflightService.verifyAccess(
          iosConfig: config,
          commandRunner: (_) async => ProcessResult(0, 1, '', reason),
        ),
        throwsA(
          isA<Exception>().having(
            (e) => '$e',
            'reason',
            allOf(contains('before cleaning/building'), contains(reason)),
          ),
        ),
      );
    }
  });
  test('actual Ruby checker stops on a missing private API key', () async {
    await expectLater(
      ApplePreflightService.verifyAccess(
        iosConfig: {
          ...config,
          'app_store_connect': {
            ...config['app_store_connect'] as Map,
            'key_filepath': '/missing/key.p8',
          },
        },
      ),
      throwsA(isA<Exception>().having((e) => '$e', 'reason', contains('before cleaning/building'))),
    );
  }, skip: !Platform.isMacOS);

  group('signing style', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('preflight'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<Object?> styleFor(String? plistBody) async {
      final path = '${dir.path}/ExportOptions.plist';
      if (plistBody != null) File(path).writeAsStringSync(plistBody);
      Object? seen = 'unset';
      await ApplePreflightService.verifyAccess(
        iosConfig: {...config, 'export_options_plist': path},
        commandRunner: (input) async {
          seen = input['signing_style'];
          return ProcessResult(0, 0, '', '');
        },
      );
      return seen;
    }

    String plist(String style) =>
        '<dict><!-- c --><key>signingStyle</key>\n<string>$style</string></dict>';

    test('automatic is passed to the checker', () async {
      expect(await styleFor(plist('automatic')), 'automatic');
    });
    test('manual is passed to the checker', () async {
      expect(await styleFor(plist('manual')), 'manual');
    });
    test('missing plist or style stays null so the identity check is fatal', () async {
      expect(await styleFor(null), isNull);
      expect(await styleFor('<dict></dict>'), isNull);
    });
    test('flavor selects ios/ExportOptions-<flavor>.plist', () async {
      final previous = Directory.current;
      Directory.current = dir;
      addTearDown(() => Directory.current = previous);
      Directory('ios').createSync();
      File('ios/ExportOptions-dev.plist').writeAsStringSync(plist('automatic'));
      Object? seen;
      await ApplePreflightService.verifyAccess(
        iosConfig: config,
        buildFlavor: 'dev',
        commandRunner: (input) async {
          seen = input['signing_style'];
          return ProcessResult(0, 0, '', '');
        },
      );
      expect(seen, 'automatic');
    });
  });

  test('automatic signing note is surfaced as a warning, not a failure', () async {
    await ApplePreflightService.verifyAccess(
      iosConfig: config,
      commandRunner:
          (_) async => ProcessResult(
            0,
            0,
            ApplePreflightService.noLocalIdentityMarker,
            '',
          ),
    );
  });

  test('Ruby checker branches on signing_style', () {
    final ruby = ApplePreflightService.rubyCheck;
    expect(ruby, contains('!match && config["signing_style"] == "automatic"'));
    expect(ruby, contains('elsif !match\n    raise "No valid iOS Distribution'));
  });
}
