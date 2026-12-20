import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:verroudns_app/src/api/credentials.dart';
import 'package:verroudns_app/src/desktop/login_item.dart';
import 'package:verroudns_app/src/desktop/single_instance.dart';
import 'package:verroudns_app/src/desktop/tray.dart';
import 'package:verroudns_app/src/launch_options.dart';
import 'package:verroudns_app/src/state/providers.dart';
import 'package:verroudns_core/verroudns_core.dart';

import 'support/fakes.dart';

void main() {
  group('LaunchOptions', () {
    test('nothing given: shown, usual folders and port', () {
      final options = LaunchOptions.parse(const []);
      expect(options.startHidden, isFalse);
      expect(options.dataDir, isNull);
      expect(options.port, isNull);
    });

    test('reads --hidden, --data-dir and --port, ignores the rest', () {
      final options = LaunchOptions.parse(const [
        '-NSDocumentRevisionsDebugMode',
        'YES',
        '--hidden',
        '--data-dir',
        '/tmp/verrou',
        '--port=5000',
      ]);
      expect(options.startHidden, isTrue);
      expect(options.dataDir, '/tmp/verrou');
      expect(options.port, 5000);
    });

    test('the macOS login item starts hidden through the environment', () {
      expect(
        LaunchOptions.parse(
          const [],
          environment: const {'VERROUDNS_START_HIDDEN': '1'},
        ).startHidden,
        isTrue,
      );
    });
  });

  group('CredentialsSource', () {
    test('looks in the installed engine folder first, like the CLI', () {
      final source = CredentialsSource.forPlatform(
        operatingSystem: 'windows',
        environment: const {
          'ProgramData': r'C:\ProgramData',
          'LOCALAPPDATA': r'C:\Users\me\AppData\Local',
        },
      );
      expect(source.port, kApiPort);
      expect(source.candidateFiles, [
        'C:\\ProgramData\\$kFolder\\client.token',
        'C:\\Users\\me\\AppData\\Local\\$kFolder\\client.token',
      ]);
    });

    test('--data-dir and --port replace the usual ones', () {
      final source = CredentialsSource.forPlatform(
        operatingSystem: 'macos',
        environment: const {'HOME': '/Users/me'},
        dataDir: '/tmp/x',
        port: 5000,
      );
      expect(source.port, 5000);
      expect(source.candidateFiles, ['/tmp/x/client.token']);
    });

    test('takes the first file that holds a token', () {
      final files = {'/a': '', '/b': '  abc \n', '/c': 'other'};
      final source = CredentialsSource(
        port: 1,
        candidateFiles: const ['/missing', '/a', '/b', '/c'],
        readFile: (path) => files[path],
      );
      final credentials = source.read();
      expect(credentials.token, 'abc');
      expect(credentials.tokenPath, '/b');
      expect(credentials.toString(), isNot(contains('abc')));
    });
  });

  group('WindowsLoginItem', () {
    late List<List<String>> commands;
    late int exitCode;
    late String output;

    WindowsLoginItem item() => WindowsLoginItem(
      executable: r'C:\Apps\VerrouDNS\verroudns_app.exe',
      valueName: 'VerrouDNS-dev-app',
      run: (exe, args) async {
        commands.add([exe, ...args]);
        return ProcessResult(0, exitCode, output, 'erreur');
      },
    );

    setUp(() {
      commands = [];
      exitCode = 0;
      output = '';
    });

    test('writes the Run value of the user, hidden at start', () async {
      await item().enable();
      expect(commands.single, [
        'reg',
        'add',
        WindowsLoginItem.runKey,
        '/v',
        'VerrouDNS-dev-app',
        '/t',
        'REG_SZ',
        '/d',
        r'"C:\Apps\VerrouDNS\verroudns_app.exe" --hidden',
        '/f',
      ]);
      expect(WindowsLoginItem.runKey, startsWith('HKCU'));
    });

    test('is enabled when the value runs this executable', () async {
      const exe = r'C:\Apps\VerrouDNS\verroudns_app.exe';
      output = '    VerrouDNS-dev-app    REG_SZ    "$exe" --hidden';
      expect(await item().isEnabled(), isTrue);
      exitCode = 1;
      expect(await item().isEnabled(), isFalse);
    });

    test('disable deletes the value only when it exists', () async {
      exitCode = 1;
      await item().disable();
      expect(commands.single[1], 'query');

      commands.clear();
      exitCode = 0;
      output = r'C:\Apps\VerrouDNS\verroudns_app.exe';
      await item().disable();
      expect(commands.last, [
        'reg',
        'delete',
        WindowsLoginItem.runKey,
        '/v',
        'VerrouDNS-dev-app',
        '/f',
      ]);
    });

    test('a failure of reg is reported in French', () async {
      exitCode = 1;
      await expectLater(
        item().enable(),
        throwsA(
          isA<LoginItemException>().having(
            (e) => e.message,
            'message',
            contains('Impossible d’activer'),
          ),
        ),
      );
    });
  });

  group('MacLoginItem', () {
    late Directory home;

    setUp(() => home = Directory.systemTemp.createTempSync('verrou-home'));
    tearDown(() => home.deleteSync(recursive: true));

    MacLoginItem item() => MacLoginItem(
      home: home.path,
      executable: '/Applications/VerrouDNS.app/Contents/MacOS/VerrouDNS',
      label: 'com.verroudns.dev.app',
    );

    test('writes a LaunchAgent of the user that starts hidden', () async {
      expect(await item().isEnabled(), isFalse);
      await item().enable();

      final plist = File(
        '${home.path}/Library/LaunchAgents/com.verroudns.dev.app.plist',
      ).readAsStringSync();
      expect(plist, contains('<string>com.verroudns.dev.app</string>'));
      expect(
        plist,
        contains(
          '<string>/Applications/VerrouDNS.app/Contents/MacOS/VerrouDNS'
          '</string>',
        ),
      );
      expect(plist, contains('<string>--hidden</string>'));
      expect(plist, contains('<key>RunAtLoad</key>'));
      expect(await item().isEnabled(), isTrue);
    });

    test('disable removes it', () async {
      await item().enable();
      await item().disable();
      expect(await item().isEnabled(), isFalse);
      await item().disable();
    });
  });

  test('LoginItem.forPlatform: Windows and macOS only', () {
    expect(
      LoginItem.forPlatform(operatingSystem: 'windows', executable: 'x.exe'),
      isA<WindowsLoginItem>(),
    );
    expect(
      LoginItem.forPlatform(
        operatingSystem: 'macos',
        executable: '/x',
        environment: const {'HOME': '/Users/me'},
      ),
      isA<MacLoginItem>(),
    );
    expect(LoginItem.forPlatform(operatingSystem: 'linux'), isNull);
  });

  group('SingleInstance', () {
    Future<int> freePort() async {
      final socket = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = socket.port;
      await socket.close();
      return port;
    }

    test('a second launch shows the first one and stops', () async {
      final port = await freePort();
      final shown = Completer<void>();
      final first = await SingleInstance.acquire(
        port: port,
        onShowRequested: shown.complete,
      );
      addTearDown(() => first?.release());

      final second = await SingleInstance.acquire(
        port: port,
        onShowRequested: () => fail('the second one must not listen'),
      );

      expect(first, isNotNull);
      expect(second, isNull);
      await shown.future.timeout(const Duration(seconds: 5));
    });

    test(
      'a second launch made hidden stops without showing the first one',
      () async {
        final port = await freePort();
        var shown = false;
        final first = await SingleInstance.acquire(
          port: port,
          onShowRequested: () => shown = true,
        );
        addTearDown(() => first?.release());

        final second = await SingleInstance.acquire(
          port: port,
          hidden: true,
          onShowRequested: () => fail('the second one must not listen'),
        );

        expect(first, isNotNull);
        expect(second, isNull);
        // The first one has answered before the second returned.
        await Future<void>.delayed(const Duration(milliseconds: 100));
        expect(shown, isFalse);
      },
    );

    test('the app of another user on the same port neither answers nor is '
        'shown', () async {
      final port = await freePort();
      var shown = false;
      final first = await SingleInstance.acquire(
        port: port,
        user: 'aaaa',
        onShowRequested: () => shown = true,
      );
      addTearDown(() => first?.release());

      final second = await SingleInstance.acquire(
        port: port,
        user: 'bbbb',
        onShowRequested: () {},
      );

      expect(second, isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(shown, isFalse);
    });

    test('each user has a stable port of their own', () {
      final me = SingleInstance.currentUser(const {'HOME': '/Users/me'});
      final other = SingleInstance.currentUser(const {'HOME': '/Users/you'});
      expect(me, SingleInstance.currentUser(const {'HOME': '/Users/me'}));
      expect(me, isNot(other));
      expect(SingleInstance.portFor(me), isNot(SingleInstance.portFor(other)));
      expect(
        SingleInstance.currentUser(const {'USERPROFILE': r'C:\Users\me'}),
        isNot(me),
      );
    });

    test('a port held by another program does not stop the app', () async {
      final other = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(other.close);
      other.listen((socket) => socket.destroy());

      final instance = await SingleInstance.acquire(
        port: other.port,
        onShowRequested: () {},
      );

      expect(instance, isNotNull);
    });
  });

  group('trayStatusLine', () {
    test('says when the engine is unreachable', () {
      expect(
        trayStatusLine(
          StatusSnapshot(error: ApiError(ErrorCodes.daemonUnreachable, 'non')),
        ),
        'Moteur injoignable',
      );
      expect(trayStatusLine(const StatusSnapshot()), 'Connexion au moteur…');
    });

    test('gives the mode and the counts', () {
      expect(
        trayStatusLine(
          StatusSnapshot(
            status: engineStatus(activeBlockCount: 2, lockedBlockCount: 1),
          ),
        ),
        'Normal · 2 blocs actifs, 1 verrouillé',
      );
      expect(
        trayStatusLine(
          StatusSnapshot(status: engineStatus(activeBlockCount: 1)),
        ),
        'Normal · 1 bloc actif',
      );
    });
  });
}

/// Data folder name of the build the tests run in.
const kFolder = kVerrouDev ? 'VerrouDNS-dev' : 'VerrouDNS';
