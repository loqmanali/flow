import 'dart:io';

import 'package:flow/src/deploy/services/ipa_artifact_service.dart';
import 'package:test/test.dart';

void main() {
  late Directory project;
  late File ipa;
  final baseline = DateTime.utc(2020);
  const metadata = {
    'CFBundleIdentifier': 'com.example.dev',
    'CFBundleShortVersionString': '2.2.1',
    'CFBundleVersion': '41',
  };

  setUp(() {
    project = Directory.systemTemp.createTempSync('flow_ipa_test_');
    File('${project.path}/pubspec.yaml')
      ..writeAsStringSync('name: example\nversion: 2.2.1+41\n')
      ..setLastModifiedSync(baseline);
    Directory('${project.path}/build/ios/ipa').createSync(recursive: true);
    ipa = File('${project.path}/build/ios/ipa/app.ipa');
  });
  tearDown(() => project.deleteSync(recursive: true));

  Future<String> validate({
    DateTime? started,
    Map<String, String> previous = const {},
    Map<String, dynamic> info = metadata,
    bool realMetadata = false,
  }) => IpaArtifactService.validate(
    projectDir: project.path,
    buildFlavor: 'dev',
    appIdentifier: 'com.example.dev',
    buildStartedAt: started,
    previousFiles: previous,
    readMetadata: realMetadata ? null : (_) async => info,
  );

  test('missing IPA stops the deployment', () async {
    await expectLater(
      validate(),
      throwsA(isA<Exception>().having((e) => '$e', 'reason', contains('IPA missing'))),
    );
  });
  test('empty IPA stops the deployment', () async {
    ipa.writeAsStringSync('');
    await expectLater(
      validate(),
      throwsA(isA<Exception>().having((e) => '$e', 'reason', contains('empty'))),
    );
  });
  test('pre-existing IPA cannot satisfy a new build', () async {
    ipa.writeAsStringSync('old');
    ipa.setLastModifiedSync(baseline);
    await expectLater(validate(started: DateTime.now()), throwsException);
  });
  test('unchanged IPA is rejected even within the same timestamp second', () async {
    ipa.writeAsStringSync('unchanged');
    final previous = IpaArtifactService.snapshot(projectDir: project.path);
    await expectLater(
      validate(started: ipa.lastModifiedSync(), previous: previous),
      throwsException,
    );
  });
  test('newly exported IPA is accepted', () async {
    final start = DateTime.now();
    ipa.writeAsStringSync('new');
    expect(await validate(started: start), ipa.path);
    expect(IpaArtifactService.requireValidatedPath(), ipa.path);
  });
  test('skip-build rejects IPA older than project inputs', () async {
    ipa.writeAsStringSync('old');
    ipa.setLastModifiedSync(baseline.subtract(const Duration(seconds: 1)));
    await expectLater(validate(), throwsException);
  });
  test('skip-build rejects source changes after export', () async {
    ipa.writeAsStringSync('old');
    ipa.setLastModifiedSync(baseline.add(const Duration(seconds: 1)));
    Directory('${project.path}/lib').createSync();
    File('${project.path}/lib/main.dart').writeAsStringSync('changed');
    await expectLater(validate(), throwsException);
  });
  test('skip-build accepts an artifact newer than unchanged inputs', () async {
    ipa.writeAsStringSync('new');
    expect(await validate(), ipa.path);
  });
  test('wrong version, build number and bundle identifier are rejected', () async {
    ipa.writeAsStringSync('new');
    for (final field in metadata.keys) {
      await expectLater(validate(info: {...metadata, field: 'wrong'}), throwsException);
    }
  });
  test('an invalid archive is rejected', () async {
    ipa.writeAsStringSync('not a zip');
    await expectLater(validate(realMetadata: true), throwsException);
  });
  test('reads the actual packaged plist from a valid IPA', () async {
    final app = Directory('${project.path}/Payload/Example.app')..createSync(recursive: true);
    File('${app.path}/Info.plist').writeAsStringSync('''<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.dev</string>
<key>CFBundleShortVersionString</key><string>2.2.1</string>
<key>CFBundleVersion</key><string>41</string>
</dict></plist>''');
    final result = await Process.run('/usr/bin/zip', [
      '-qr',
      ipa.path,
      'Payload',
    ], workingDirectory: project.path);
    expect(result.exitCode, 0);
    expect(await validate(realMetadata: true), ipa.path);
  }, skip: !Platform.isMacOS);
  test('changing or deleting a validated artifact blocks upload', () async {
    ipa.writeAsStringSync('new');
    await validate();
    ipa.writeAsStringSync('changed');
    expect(IpaArtifactService.requireValidatedPath, throwsException);
    await validate();
    ipa.deleteSync();
    expect(IpaArtifactService.requireValidatedPath, throwsException);
  });
}
