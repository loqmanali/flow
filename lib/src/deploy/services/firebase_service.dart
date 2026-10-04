import 'dart:convert';
import 'dart:io';
import '../flow_enums.dart';
import '../logger.dart';
import '../utils.dart';
import '../process_runner.dart';

typedef FirebaseCommandRunner =
    Future<FirebaseCommandResult> Function(
      List<String> arguments,
    );

class FirebaseCommandResult {
  const FirebaseCommandResult({
    required this.exitCode,
    required this.stdout,
    required this.stderr,
  });

  final int exitCode;
  final String stdout;
  final String stderr;
}

class FirebaseService {
  static Future<bool> isInstalled() async {
    try {
      await ProcessRunner.runCommand(
        'firebase',
        arguments: ['--version'],
        description: 'Checking Firebase CLI',
      );
      return true;
    } catch (e) {
      return false;
    }
  }

  static Future<void> initialize({
    required DeployMode mode,
    required DeployPlatform platform,
    required Map<String, dynamic> resolvedIosConfig,
    required Map<String, dynamic> resolvedAndroidConfig,
  }) async {
    final progress = logger.progress('Initializing Firebase CLI');

    if (mode != DeployMode.beta) {
      progress.fail();
      throw Exception(
        'Error: Firebase provider currently supports beta mode only. Use fastlane for update mode.',
      );
    }

    if (!await isInstalled()) {
      progress.fail();
      throw Exception(
        'Error: Firebase CLI is not installed. Install firebase-tools and authenticate before using --provider firebase.',
      );
    }

    switch (platform) {
      case DeployPlatform.all:
        _validateDistributionConfig(DeployPlatform.android, resolvedAndroidConfig);
        _validateDistributionConfig(DeployPlatform.ios, resolvedIosConfig);
        break;
      case DeployPlatform.android:
        _validateDistributionConfig(platform, resolvedAndroidConfig);
        break;
      case DeployPlatform.ios:
        _validateDistributionConfig(platform, resolvedIosConfig);
        break;
    }

    await verifyAccess(
      platform: platform,
      resolvedIosConfig: resolvedIosConfig,
      resolvedAndroidConfig: resolvedAndroidConfig,
    );

    progress.complete('Firebase CLI initialized');
  }

  /// Verifies Firebase authentication and target access before a costly build.
  ///
  /// Firebase App IDs embed the numeric project ID, so this deliberately checks
  /// that exact project instead of relying on `.firebaserc` or `firebase.json`.
  static Future<void> verifyAccess({
    required DeployPlatform platform,
    required Map<String, dynamic> resolvedIosConfig,
    required Map<String, dynamic> resolvedAndroidConfig,
    FirebaseCommandRunner? commandRunner,
  }) async {
    final runner = commandRunner ?? _runFirebaseCommand;
    final loginResult = await runner(['login:list']);
    final account = _activeAccount('${loginResult.stdout}\n${loginResult.stderr}');

    if (loginResult.exitCode != 0 || account == null) {
      throw Exception(
        'Firebase preflight stopped before build: no active Firebase account.\n'
        'Run `firebase login` (or `firebase login:add`) and retry.',
      );
    }

    logger.info('Firebase account: $account');

    switch (platform) {
      case DeployPlatform.all:
        await _verifyTargetAccess(
          targetPlatform: DeployPlatform.android,
          resolvedConfig: resolvedAndroidConfig,
          account: account,
          commandRunner: runner,
        );
        await _verifyTargetAccess(
          targetPlatform: DeployPlatform.ios,
          resolvedConfig: resolvedIosConfig,
          account: account,
          commandRunner: runner,
        );
        break;
      case DeployPlatform.android:
        await _verifyTargetAccess(
          targetPlatform: platform,
          resolvedConfig: resolvedAndroidConfig,
          account: account,
          commandRunner: runner,
        );
        break;
      case DeployPlatform.ios:
        await _verifyTargetAccess(
          targetPlatform: platform,
          resolvedConfig: resolvedIosConfig,
          account: account,
          commandRunner: runner,
        );
        break;
    }
  }

  static Future<void> _verifyTargetAccess({
    required DeployPlatform targetPlatform,
    required Map<String, dynamic> resolvedConfig,
    required String account,
    required FirebaseCommandRunner commandRunner,
  }) async {
    final config = resolvedConfig['firebase_app_distribution'] as Map<String, dynamic>;
    final appId = config['app_id']!.toString().trim();
    final projectNumber = _projectNumberFromAppId(appId);
    final platformName = targetPlatform.name;
    final appsResult = await commandRunner([
      'apps:list',
      platformName,
      '--project',
      projectNumber,
      '--json',
      '--non-interactive',
    ]);

    if (appsResult.exitCode != 0) {
      throw _accessError(
        account: account,
        projectNumber: projectNumber,
        details: appsResult.stderr,
      );
    }

    final apps = _jsonResultList(appsResult.stdout, command: 'apps:list');
    final appExists = apps.any(
      (app) => app is Map<String, dynamic> && app['appId']?.toString() == appId,
    );
    if (!appExists) {
      throw Exception(
        'Firebase preflight stopped before build.\n'
        'Active account: $account\n'
        'App $appId is not registered in project $projectNumber.\n'
        'Fix firebase_app_distribution.app_id or switch Firebase accounts.',
      );
    }

    final configuredGroups =
        config['groups']
            ?.toString()
            .split(',')
            .map((group) => group.trim())
            .where((group) => group.isNotEmpty)
            .toSet() ??
        const <String>{};
    if (configuredGroups.isEmpty) return;

    final groupsResult = await commandRunner([
      'appdistribution:groups:list',
      '--project',
      projectNumber,
      '--json',
      '--non-interactive',
    ]);
    if (groupsResult.exitCode != 0) {
      throw _accessError(
        account: account,
        projectNumber: projectNumber,
        details: groupsResult.stderr,
      );
    }

    final decoded = _jsonMap(groupsResult.stdout, command: 'appdistribution:groups:list');
    final result = decoded['result'];
    final rawGroups = result is Map<String, dynamic> ? result['groups'] : null;
    final availableGroups =
        rawGroups is List
            ? rawGroups
                .whereType<Map<String, dynamic>>()
                .map((group) => group['name']?.toString().split('/').last ?? '')
                .where((group) => group.isNotEmpty)
                .toSet()
            : const <String>{};
    final missingGroups = configuredGroups.difference(availableGroups);
    if (missingGroups.isNotEmpty) {
      throw Exception(
        'Firebase preflight stopped before build.\n'
        'Distribution group(s) not found in project $projectNumber: '
        '${missingGroups.join(', ')}.',
      );
    }

    logger.detail(
      'Firebase access verified for $account ($platformName, project $projectNumber)',
    );
  }

  static Exception _accessError({
    required String account,
    required String projectNumber,
    required String details,
  }) {
    final detail = details.trim();
    return Exception(
      'Firebase preflight stopped before build.\n'
      'Active account: $account\n'
      'Cannot access Firebase project $projectNumber'
      '${detail.isEmpty ? '.' : ': $detail'}\n'
      'Switch an existing account with `firebase login:use`, or add the correct '
      'account with `firebase login:add`, then retry.',
    );
  }

  static String _projectNumberFromAppId(String appId) {
    final parts = appId.split(':');
    if (parts.length < 4 || parts.first != '1' || int.tryParse(parts[1]) == null) {
      throw Exception('Invalid Firebase App ID: $appId');
    }
    return parts[1];
  }

  static String? _activeAccount(String output) {
    return RegExp(r'Logged in as\s+(\S+)').firstMatch(output)?.group(1);
  }

  static List<dynamic> _jsonResultList(String source, {required String command}) {
    final decoded = _jsonMap(source, command: command);
    final result = decoded['result'];
    if (decoded['status'] != 'success' || result is! List) {
      throw Exception('Firebase preflight could not read $command output.');
    }
    return result;
  }

  static Map<String, dynamic> _jsonMap(String source, {required String command}) {
    try {
      final decoded = jsonDecode(source);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // The actionable error below includes the command, without echoing
      // potentially sensitive CLI output.
    }
    throw Exception('Firebase preflight could not parse $command output.');
  }

  static Future<FirebaseCommandResult> _runFirebaseCommand(
    List<String> arguments,
  ) async {
    final result = await Process.run(
      'firebase',
      arguments,
      workingDirectory: Directory.current.path,
      runInShell: true,
    );
    return FirebaseCommandResult(
      exitCode: result.exitCode,
      stdout: result.stdout.toString(),
      stderr: result.stderr.toString(),
    );
  }

  static void _validateDistributionConfig(
    DeployPlatform targetPlatform,
    Map<String, dynamic> resolvedConfig,
  ) {
    final config = resolvedConfig['firebase_app_distribution'] as Map<String, dynamic>?;

    if (config == null) {
      throw Exception(
        'Missing ${targetPlatform.name}.firebase_app_distribution in .flow_deploy.json',
      );
    }

    final appId = config['app_id']?.toString().trim() ?? '';
    final groups = config['groups']?.toString().trim() ?? '';
    final testers = config['testers']?.toString().trim() ?? '';

    if (appId.isEmpty) {
      throw Exception(
        'Missing ${targetPlatform.name}.firebase_app_distribution.app_id in .flow_deploy.json',
      );
    }

    if (groups.isEmpty && testers.isEmpty) {
      throw Exception(
        'Provide either ${targetPlatform.name}.firebase_app_distribution.groups or testers in .flow_deploy.json',
      );
    }
  }

  static Future<void> uploadToFirebaseAppDistribution({
    required DeployPlatform targetPlatform,
    required String buildFlavor,
    required Map<String, dynamic> resolvedIosConfig,
    required Map<String, dynamic> resolvedAndroidConfig,
  }) async {
    final resolvedConfig =
        targetPlatform == DeployPlatform.android ? resolvedAndroidConfig : resolvedIosConfig;

    final config = resolvedConfig['firebase_app_distribution'] as Map<String, dynamic>;
    final artifactPath = await _firebaseArtifactPath(targetPlatform, buildFlavor);
    final appId = config['app_id']!.toString().trim();
    final groups = config['groups']?.toString().trim() ?? '';
    final testers = config['testers']?.toString().trim() ?? '';
    final releaseNotes = _firebaseReleaseNotes(targetPlatform, resolvedConfig);

    final arguments = [
      'appdistribution:distribute',
      artifactPath,
      '--app',
      appId,
    ];

    if (groups.isNotEmpty) {
      arguments.addAll(['--groups', groups]);
    }

    if (testers.isNotEmpty) {
      arguments.addAll(['--testers', testers]);
    }

    if (releaseNotes.isNotEmpty) {
      arguments.addAll(['--release-notes', releaseNotes]);
    }

    await ProcessRunner.runCommand(
      'firebase',
      arguments: arguments,
      description: 'Uploading ${targetPlatform.name} build to Firebase App Distribution',
    );
  }

  static Future<String> _firebaseArtifactPath(
    DeployPlatform targetPlatform,
    String buildFlavor,
  ) async {
    switch (targetPlatform) {
      case DeployPlatform.android:
        final apkFile = File(Utils.androidApkPath(flavor: buildFlavor));
        if (!apkFile.existsSync()) {
          throw Exception('Android APK not found at ${apkFile.path}');
        }
        return apkFile.path;
      case DeployPlatform.ios:
        return Utils.iosIpaPath;
      case DeployPlatform.all:
        throw Exception('A concrete platform is required for Firebase upload');
    }
  }

  static String _firebaseReleaseNotes(
    DeployPlatform targetPlatform,
    Map<String, dynamic> resolvedConfig,
  ) {
    final config = resolvedConfig['firebase_app_distribution'] as Map<String, dynamic>?;
    final releaseNotes = config?['release_notes']?.toString().trim() ?? '';
    if (releaseNotes.isNotEmpty) return releaseNotes;

    final changelogSource = resolvedConfig['changelog'];
    if (changelogSource is Map<String, dynamic>) {
      for (final value in changelogSource.values) {
        final message = value?.toString().trim() ?? '';
        if (message.isNotEmpty) return message;
      }
    }

    return '';
  }
}
