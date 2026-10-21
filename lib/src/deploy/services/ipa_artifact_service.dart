import 'dart:convert';
import 'dart:io';

typedef IpaMetadataReader = Future<Map<String, dynamic>> Function(File file);

class IpaArtifactService {
  static String? validatedPath;
  static String? _validatedSignature;

  static Map<String, String> snapshot({String? projectDir}) => {
    for (final file in _files(projectDir ?? Directory.current.path)) file.path: _signature(file),
  };

  static Future<String> validate({
    required String buildFlavor,
    String? appIdentifier,
    DateTime? buildStartedAt,
    Map<String, String> previousFiles = const {},
    String dartDefineFromFile = '',
    String? projectDir,
    IpaMetadataReader? readMetadata,
  }) async {
    validatedPath = null;
    _validatedSignature = null;
    final root = projectDir ?? Directory.current.path;
    final files = _files(root)
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
    if (files.isEmpty) {
      throw Exception('IPA missing: export failed. Deployment stopped before any upload.');
    }
    final file = files.first;
    if (file.lengthSync() == 0) throw Exception('IPA is empty: ${file.path}. Deployment stopped.');
    final modified = file.lastModifiedSync();
    if (buildStartedAt != null) {
      // Filesystems can round mtimes to seconds. The snapshot also rejects an
      // unchanged pre-existing file in that same second.
      final start = DateTime.fromMillisecondsSinceEpoch(
        (buildStartedAt.millisecondsSinceEpoch ~/ 1000) * 1000,
      );
      if (modified.isBefore(start) || previousFiles[file.path] == _signature(file)) {
        throw Exception(
          'IPA is stale: no new export was produced by this build. Deployment stopped.',
        );
      }
    } else if (modified.isBefore(_latestInput(root, buildFlavor, dartDefineFromFile))) {
      throw Exception(
        'IPA is stale: project inputs changed after the export. Rebuild before --skip-build.',
      );
    }
    final metadata = await (readMetadata ?? _readMetadata)(file);
    final pubspec = File('$root/pubspec.yaml').readAsStringSync();
    final version = RegExp(r'^version:\s*([^\s#]+)', multiLine: true).firstMatch(pubspec)?.group(1);
    if (version == null) throw Exception('Cannot verify IPA: pubspec version missing.');
    final parts = version.split('+');
    if (parts.length != 2 ||
        metadata['CFBundleShortVersionString']?.toString() != parts[0] ||
        metadata['CFBundleVersion']?.toString() != parts[1]) {
      throw Exception('IPA version/build does not match pubspec $version. Deployment stopped.');
    }
    if (appIdentifier != null &&
        appIdentifier.isNotEmpty &&
        metadata['CFBundleIdentifier'] != appIdentifier) {
      throw Exception('IPA bundle identifier does not match $appIdentifier. Deployment stopped.');
    }
    validatedPath = file.absolute.path;
    _validatedSignature = _signature(file);
    return validatedPath!;
  }

  static String requireValidatedPath() {
    final path = validatedPath;
    if (path == null || !File(path).existsSync() || _signature(File(path)) != _validatedSignature) {
      throw Exception(
        'IPA has not been validated or changed since validation. Deployment stopped.',
      );
    }
    return path;
  }

  static List<File> _files(String root) {
    final dir = Directory('$root/build/ios/ipa');
    return dir.existsSync()
        ? dir.listSync().whereType<File>().where((file) => file.path.endsWith('.ipa')).toList()
        : [];
  }

  static String _signature(File file) {
    final stat = file.statSync();
    return '${stat.size}:${stat.modified.microsecondsSinceEpoch}:${stat.changed.microsecondsSinceEpoch}';
  }

  static DateTime _latestInput(String root, String flavor, String defines) {
    var latest = DateTime.fromMillisecondsSinceEpoch(0);
    void include(File file) {
      if (file.existsSync() && file.lastModifiedSync().isAfter(latest)) {
        latest = file.lastModifiedSync();
      }
    }

    for (final name in [
      'pubspec.yaml',
      'pubspec.lock',
      '.flow_deploy.json',
      '.env.$flavor',
      'tool/flavor.dart',
      'ios/Runner.xcodeproj/project.pbxproj',
      'ios/Podfile',
      'ios/Podfile.lock',
      if (defines.isNotEmpty) defines,
    ]) {
      include(File(name.startsWith('/') ? name : '$root/$name'));
    }
    for (final name in ['lib', 'assets', 'ios/Runner', 'ios/Flutter']) {
      final dir = Directory('$root/$name');
      if (dir.existsSync()) {
        for (final file in dir.listSync(recursive: true, followLinks: false).whereType<File>()) {
          // These are regenerated during every build and are not source inputs.
          if (file.path.endsWith('/Generated.xcconfig') ||
              file.path.endsWith('/flutter_export_environment.sh') ||
              file.path.contains('/ephemeral/')) {
            continue;
          }
          include(file);
        }
      }
    }
    return latest;
  }

  static Future<Map<String, dynamic>> _readMetadata(File file) async {
    final listing = await Process.run('/usr/bin/unzip', ['-Z1', file.path]);
    final entries =
        listing.stdout
            .toString()
            .split('\n')
            .where(
              (name) => RegExp(r'^Payload/[^/]+\.app/Info\.plist$').hasMatch(name),
            )
            .toList();
    if (listing.exitCode != 0 || entries.length != 1) {
      throw Exception('IPA is not a valid app archive.');
    }
    final plist = await Process.run('/usr/bin/unzip', [
      '-p',
      file.path,
      entries.single,
    ], stdoutEncoding: null);
    if (plist.exitCode != 0) throw Exception('Cannot read IPA Info.plist.');
    final temp = await Directory.systemTemp.createTemp('flow_ipa_');
    try {
      final plistFile = File('${temp.path}/Info.plist');
      await plistFile.writeAsBytes(plist.stdout as List<int>);
      final result = await Process.run('/usr/bin/plutil', [
        '-convert',
        'json',
        '-o',
        '-',
        plistFile.path,
      ]);
      if (result.exitCode != 0) throw Exception('Cannot parse IPA Info.plist.');
      return Map<String, dynamic>.from(jsonDecode(result.stdout as String) as Map);
    } finally {
      await temp.delete(recursive: true);
    }
  }
}
