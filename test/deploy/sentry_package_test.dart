import 'dart:io';

import 'package:flow/src/deploy/services/build_service.dart';
import 'package:test/test.dart';

void main() {
  test('missing package disables upload even when configured', () {
    expect(
      BuildService.shouldUploadSentrySymbols(
        enabled: true,
        sentryPropertiesExists: true,
        pluginInstalled: false,
      ),
      isFalse,
    );
    expect(
      BuildService.shouldUploadSentrySymbols(
        enabled: false,
        sentryPropertiesExists: true,
        pluginInstalled: true,
      ),
      isFalse,
    );
    expect(
      BuildService.shouldUploadSentrySymbols(
        enabled: true,
        sentryPropertiesExists: true,
        pluginInstalled: true,
      ),
      isTrue,
    );
  });
  test('checks the resolved package rather than just pubspec declarations', () {
    final dir = Directory.systemTemp.createTempSync('flow_sentry_');
    try {
      expect(BuildService.isSentryPluginInstalled(projectDir: dir.path), isFalse);
      Directory('${dir.path}/.dart_tool').createSync();
      final file = File('${dir.path}/.dart_tool/package_config.json');
      file.writeAsStringSync('{"packages": [{"name": "sentry_flutter"}]}');
      expect(BuildService.isSentryPluginInstalled(projectDir: dir.path), isFalse);
      file.writeAsStringSync('{"packages": [{"name": "sentry_dart_plugin"}]}');
      expect(BuildService.isSentryPluginInstalled(projectDir: dir.path), isTrue);
    } finally {
      dir.deleteSync(recursive: true);
    }
  });
}
