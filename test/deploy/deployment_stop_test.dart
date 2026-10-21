import 'dart:convert';
import 'dart:io';

import 'package:flow/src/deploy/services/build_service.dart';
import 'package:test/test.dart';

void main() {
  final flowRoot = Directory.current.path;
  late Directory project;
  setUp(() {
    project = Directory.systemTemp.createTempSync('flow_stop_test_');
    File('${project.path}/pubspec.yaml').writeAsStringSync(
      'name: simulated_app\nversion: 2.2.1+41\nenvironment:\n  sdk: ^3.7.2\n',
    );
  });
  tearDown(() {
    Directory.current = flowRoot;
    project.deleteSync(recursive: true);
  });

  test('CLI Apple failure occurs before provider init, clean, build or upload', () async {
    File('${project.path}/.flow_deploy.json').writeAsStringSync(
      jsonEncode({
        'ios': <String, dynamic>{},
        'android': <String, dynamic>{},
        'profiles': {
          'dev': {
            'mode': 'beta',
            'provider': 'mixed',
            'platform': 'all',
            'ios': {
              'app_identifier': 'com.example.dev',
              'app_store_connect': {
                'key_id': 'KEY',
                'issuer_id': 'ISSUER',
                'key_filepath': '/missing/key.p8',
              },
            },
          },
        },
      }),
    );
    final result = await Process.run(Platform.resolvedExecutable, [
      '--packages=$flowRoot/.dart_tool/package_config.json',
      '$flowRoot/bin/flow.dart',
      'deploy',
      'run',
      'dev',
      '--skip-version-increment',
    ], workingDirectory: project.path);
    expect(result.exitCode, isNot(0));
    final output = '${result.stdout}\n${result.stderr}';
    expect(output, contains('Apple preflight stopped before cleaning/building'));
    for (final operation in [
      'Checking Fastlane',
      'Checking Firebase',
      'Cleaning project',
      'Building',
      'Uploading',
    ]) {
      expect(output, isNot(contains(operation)));
    }
    expect(Directory('${project.path}/ios/fastlane').existsSync(), isFalse);
    expect(Directory('${project.path}/build').existsSync(), isFalse);
  }, skip: !Platform.isMacOS);

  test('CLI forwards preflight-only and leaves Android deployment untouched', () async {
    File('${project.path}/.flow_deploy.json').writeAsStringSync(
      jsonEncode({
        'ios': <String, dynamic>{},
        'android': <String, dynamic>{},
        'profiles': {
          'dev': {'mode': 'beta', 'provider': 'firebase', 'platform': 'android'},
        },
      }),
    );
    final result = await Process.run(Platform.resolvedExecutable, [
      '--packages=$flowRoot/.dart_tool/package_config.json',
      '$flowRoot/bin/flow.dart',
      'deploy',
      'run',
      'dev',
      '--preflight-only',
      '--skip-version-increment',
    ], workingDirectory: project.path);
    expect(result.exitCode, 0, reason: '${result.stdout} ${result.stderr}');
    final output = '${result.stdout} ${result.stderr}';
    expect(output, isNot(contains('Checking Firebase')));
    expect(output, isNot(contains('Apple preflight')));
    expect(Directory('${project.path}/build').existsSync(), isFalse);
  });

  test('Flutter success exit without a new IPA still fails the build', () async {
    Directory('${project.path}/tool').createSync();
    File('${project.path}/tool/flavor.dart').writeAsStringSync(
      "void main() { print('Simulated Flutter exit 0 after export error'); }\n",
    );
    Directory.current = project.path;
    await expectLater(
      BuildService.buildIOS(buildFlavor: 'dev'),
      throwsA(
        isA<Exception>().having((e) => '$e', 'reason', contains('IPA missing')),
      ),
    );
  });

  test('Flutter success exit cannot reuse an existing IPA', () async {
    Directory('${project.path}/tool').createSync();
    File('${project.path}/tool/flavor.dart').writeAsStringSync('void main() {}\n');
    Directory('${project.path}/build/ios/ipa').createSync(recursive: true);
    File('${project.path}/build/ios/ipa/old.ipa').writeAsStringSync('existing old artifact');
    Directory.current = project.path;
    await expectLater(
      BuildService.buildIOS(buildFlavor: 'dev'),
      throwsA(
        isA<Exception>().having((e) => '$e', 'reason', contains('stale')),
      ),
    );
  });
}
