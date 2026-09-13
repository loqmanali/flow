import 'dart:convert';

import 'package:flow/src/deploy/flow_enums.dart';
import 'package:flow/src/deploy/services/firebase_service.dart';
import 'package:test/test.dart';

void main() {
  const appId = '1:472930512394:android:435aa21b992a71d31af9f3';
  const androidConfig = <String, dynamic>{
    'firebase_app_distribution': <String, dynamic>{
      'app_id': appId,
      'groups': 'qa-team',
    },
  };

  test('checks the signed-in account, target app, and distribution group', () async {
    final calls = <List<String>>[];

    await FirebaseService.verifyAccess(
      platform: DeployPlatform.android,
      resolvedIosConfig: const <String, dynamic>{},
      resolvedAndroidConfig: androidConfig,
      commandRunner: (arguments) async {
        calls.add(arguments);
        return switch (arguments.first) {
          'login:list' => const FirebaseCommandResult(
            exitCode: 0,
            stdout: 'Logged in as release@samnan.example\n',
            stderr: '',
          ),
          'apps:list' => FirebaseCommandResult(
            exitCode: 0,
            stdout: jsonEncode({
              'status': 'success',
              'result': [
                {'appId': appId},
              ],
            }),
            stderr: '',
          ),
          'appdistribution:groups:list' => FirebaseCommandResult(
            exitCode: 0,
            stdout: jsonEncode({
              'status': 'success',
              'result': {
                'groups': [
                  {'name': 'projects/472930512394/groups/qa-team'},
                ],
              },
            }),
            stderr: '',
          ),
          _ => throw StateError('Unexpected Firebase command: $arguments'),
        };
      },
    );

    expect(calls, [
      ['login:list'],
      ['apps:list', 'android', '--project', '472930512394', '--json', '--non-interactive'],
      [
        'appdistribution:groups:list',
        '--project',
        '472930512394',
        '--json',
        '--non-interactive',
      ],
    ]);
  });

  test('stops with the current account before building when project access fails', () async {
    expect(
      () => FirebaseService.verifyAccess(
        platform: DeployPlatform.android,
        resolvedIosConfig: const <String, dynamic>{},
        resolvedAndroidConfig: androidConfig,
        commandRunner: (arguments) async {
          if (arguments.first == 'login:list') {
            return const FirebaseCommandResult(
              exitCode: 0,
              stdout: 'Logged in as wrong@example.com\n',
              stderr: '',
            );
          }
          return const FirebaseCommandResult(
            exitCode: 1,
            stdout: '',
            stderr: 'HTTP Error: 403, The caller does not have permission',
          );
        },
      ),
      throwsA(
        isA<Exception>()
            .having((error) => error.toString(), 'account', contains('wrong@example.com'))
            .having((error) => error.toString(), 'project', contains('472930512394'))
            .having((error) => error.toString(), 'login command', contains('firebase login')),
      ),
    );
  });
}
