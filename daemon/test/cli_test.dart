import 'dart:io';

import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/system/macos/macos_layout.dart';
import 'package:verroudns_daemon/src/system/windows/windows_layout.dart';
import 'package:verroudns_daemon/verroudns_daemon.dart';

import 'support/engine_fakes.dart';

void main() {
  group('without engine', () {
    late StringBuffer out;
    late StringBuffer err;

    setUp(() {
      out = StringBuffer();
      err = StringBuffer();
    });

    test('version prints the version and the build mode', () async {
      final code = await runCli(['version'], out: out, err: err);

      expect(code, 0);
      expect(
        out.toString().trim(),
        'verroudns $kVerrouVersion ($kBuildModeLabel)',
      );
      expect(err.toString(), isEmpty);
    });

    test('a bad port is an error message, not a crash', () async {
      for (final command in ['status', 'update']) {
        out.clear();
        err.clear();
        final code = await runCli(
          ['--port', 'abc', command],
          out: out,
          err: err,
        );
        expect(code, 64, reason: command);
        expect(err.toString(), contains('port invalide'), reason: command);
      }
    }, skip: Platform.isLinux ? '« update » is not available' : null);

    test('no argument prints the usage and succeeds', () async {
      final code = await runCli([], out: out, err: err);

      expect(code, 0);
      expect(out.toString(), contains('Utilisation'));
    });

    group('client data folder on Windows', () {
      const env = {
        'LOCALAPPDATA': r'C:\Users\me\AppData\Local',
        'ProgramData': r'C:\ProgramData',
      };
      final installed = WindowsLayout.fromEnvironment(env).dataDir;

      test('is the installed engine folder when its token exists', () {
        expect(
          defaultClientDataDirectory(
            environment: env,
            operatingSystem: 'windows',
            exists: (f) => f.path.startsWith(installed),
          ),
          installed,
        );
      });

      test('is the user folder when nothing is installed', () {
        expect(
          defaultClientDataDirectory(
            environment: env,
            operatingSystem: 'windows',
            exists: (_) => false,
          ),
          'C:\\Users\\me\\AppData\\Local\\${dataFolderName()}',
        );
      });
    });

    test('install is refused without root on macOS, elsewhere than Windows '
        'and macOS', () async {
      if (Platform.isWindows) return;
      final code = await runCli(['install'], out: out, err: err);
      if (Platform.isMacOS) {
        // The tests never run as root: refused before any command.
        expect(code, 1);
        expect(err.toString(), contains('« sudo »'));
      } else {
        expect(code, exitUsage);
        expect(err.toString(), contains('Windows et macOS seulement'));
      }
    });

    test('run --service finds the installed folder without HOME (launchd)', () {
      expect(
        serviceDataDirectory(environment: const {}, operatingSystem: 'macos'),
        MacLayout().dataDir,
      );
    });

    group('client data folder on macOS', () {
      final installed = MacLayout().dataDir;

      test('is the installed engine folder when its token exists', () {
        expect(
          defaultClientDataDirectory(
            environment: const {'HOME': '/Users/me'},
            operatingSystem: 'macos',
            exists: (f) => f.path.startsWith(installed),
          ),
          installed,
        );
      });

      test('is the user folder when nothing is installed', () {
        expect(
          defaultClientDataDirectory(
            environment: const {'HOME': '/Users/me'},
            operatingSystem: 'macos',
            exists: (_) => false,
          ),
          '/Users/me/Library/Application Support/${dataFolderName()}',
        );
      });
    });

    test('an unknown command is a usage error', () async {
      final code = await runCli(['frobnicate'], out: out, err: err);

      expect(code, exitUsage);
      expect(err.toString(), contains('Arguments invalides'));
    });

    test('run refuses to touch the system before M5', () async {
      final code = await runCli(['run'], out: out, err: err);

      expect(code, exitUsage);
      expect(err.toString(), contains('--dry-run'));
    });

    test('run --dry-run refuses port 53', () async {
      final code = await runCli(
        ['run', '--dry-run', '--dns-port', '53'],
        out: out,
        err: err,
      );

      expect(code, exitUsage);
      expect(err.toString(), contains('jamais 53'));
    });

    test('run refuses an invalid --log-level', () async {
      final code = await runCli(
        ['run', '--dry-run', '--log-level', 'verbose'],
        out: out,
        err: err,
      );

      expect(code, exitUsage);
      expect(err.toString(), contains('niveau de journal invalide'));
    });

    test('run accepts valid --log-level values', () async {
      for (final level in const ['error', 'warn', 'info', 'debug']) {
        out.clear();
        err.clear();
        final code = await runCli(
          ['run', '--dry-run', '--dns-port', '53', '--log-level', level],
          out: out,
          err: err,
        );

        expect(code, exitUsage, reason: level);
        expect(err.toString(), contains('jamais 53'), reason: level);
      }
    });

    test('a client command without token says to start the engine', () async {
      final code = await runCli(
        ['--data-dir', 'does-not-exist', 'status'],
        out: out,
        err: err,
      );

      expect(code, exitUnavailable);
      expect(err.toString(), contains('client.token'));
    });
  });

  group('cli_format parsing', () {
    test('durations', () {
      expect(parseDuration('30s'), const Duration(seconds: 30));
      expect(parseDuration('10m'), const Duration(minutes: 10));
      expect(parseDuration('2h'), const Duration(hours: 2));
      expect(parseDuration('1d'), const Duration(days: 1));
      expect(() => parseDuration('10'), throwsFormatException);
    });

    test('instants need an explicit offset', () {
      expect(
        parseInstant('2026-12-02T18:30:00+01:00'),
        DateTime.utc(2026, 12, 2, 17, 30),
      );
      expect(() => parseInstant('2026-12-02T18:30:00'), throwsFormatException);
    });

    test('ranges: lists, intervals and midnight crossing', () {
      final schedule = parseRanges([
        'mon-wed=09:00-12:00',
        'sat,sun=22:00-02:00',
      ]);

      expect(schedule.days.keys, [
        Weekday.monday,
        Weekday.tuesday,
        Weekday.wednesday,
        Weekday.saturday,
        Weekday.sunday,
      ]);
      expect(schedule.days[Weekday.sunday]!.single.crossesMidnight, isTrue);
      expect(() => parseRanges(['fri-mon=09:00-10:00']), throwsFormatException);
      expect(() => parseRanges(['xyz=09:00-10:00']), throwsFormatException);
      expect(() => parseRanges(['mon']), throwsFormatException);
    });
  });

  group('M4 scenario through the CLI', () {
    late EngineHarness h;
    late ApiServer api;
    late int port;

    setUp(() async {
      h = await EngineHarness.create();
      api = await ApiServer.bind(
        engine: h.engine,
        token: 'tok',
        adminToken: 'admin',
        port: 0,
      );
      port = api.port;
      h.paths.clientToken.writeAsStringSync('tok');
    });

    tearDown(() async {
      await api.close();
      await h.dispose();
    });

    /// Runs the CLI against the test engine; returns (code, out, err).
    Future<(int, String, String)> cli(
      List<String> args, {
      Map<String, String> env = const {},
    }) async {
      final out = StringBuffer();
      final err = StringBuffer();
      final code = await runCli(
        ['--data-dir', h.dir.path, '--port', '$port', ...args],
        out: out,
        err: err,
        environment: env,
      );
      return (code, out.toString(), err.toString());
    }

    test('create, lock, see softenings refused, let the lock expire', () async {
      var (code, out, err) = await cli([
        'block',
        'add',
        '--id',
        'yt',
        '--template',
        'youtube',
        '--domain',
        'yt.be',
        '--range',
        'mon-fri=09:00-18:00',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Bloc créé'));
      expect(out, contains('lun 09:00–18:00'));

      (code, out, err) = await cli(['block', 'list']);
      expect(out, contains('yt'));
      expect(out, contains('[actif]'));

      (code, out, err) = await cli([
        'lock',
        'add',
        'yt',
        '--for',
        '5m',
        '--text',
        '20',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Bloc verrouillé'));
      expect(out, contains('texte de 20 caractères'));

      (code, out, err) = await cli([
        'block',
        'update',
        'yt',
        '--remove-domain',
        'yt.be',
        '--disable',
      ]);
      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.lockForbidsRemoval));
      expect(err, contains(ErrorCodes.lockForbidsDisable));

      (code, out, err) = await cli(['block', 'update', 'yt', '--always']);
      expect(code, 0, reason: err);

      (code, out, err) = await cli(['block', 'delete', 'yt']);
      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.lockForbidsDeletion));

      (code, out, err) = await cli([
        'lock',
        'extend',
        'yt',
        '--until',
        '2026-12-07T10:01:00Z',
      ]);
      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.lockForbidsShortening));

      (code, out, err) = await cli(['lock', 'extend', 'yt', '--for', '2m']);
      expect(code, 0, reason: err);

      (code, out, err) = await cli(['lock', 'extend', 'yt', '--for', '1h']);
      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.lockTooLong));

      h.advance(const Duration(minutes: 7));
      h.engine.refresh();

      (code, out, err) = await cli(['block', 'show', 'yt']);
      expect(out, contains('Verrou : aucun'));
      (code, out, err) = await cli(['block', 'delete', 'yt']);
      expect(code, 0, reason: err);
    });

    test('lock during the time ranges, freeze, scheduled lock and start, '
        'removal', () async {
      var (code, out, err) = await cli([
        'block',
        'add',
        '--id',
        'yt',
        '--name',
        'YouTube',
        '--domain',
        'youtube.com',
        '--range',
        'mon=10:05-10:08',
      ]);
      expect(code, 0, reason: err);

      (code, out, err) = await cli([
        'lock',
        'add',
        'yt',
        '--during-slots',
        '--freeze',
        '2m',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('verrouillé pendant les créneaux, gel 2 min'));
      expect(out, contains('Suspendu (modifiable)'));

      (code, out, err) = await cli([
        'lock',
        'add',
        'yt',
        '--during-slots',
        '--for',
        '5m',
      ]);
      expect(code, exitUsage);

      (code, out, err) = await cli(['lock', 'extend', 'yt', '--freeze', '0']);
      expect(code, 0, reason: err);
      expect(out, contains('Gel du verrou changé'));

      (code, out, err) = await cli(['lock', 'remove', 'yt']);
      expect(code, 0, reason: err);
      expect(out, contains('Verrou : aucun'));

      (code, out, err) = await cli([
        'lock',
        'add',
        'yt',
        '--for',
        '5m',
        '--at',
        '2026-12-07T10:03:00Z',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Verrou programmé'));
      (code, out, err) = await cli(['lock', 'remove', 'yt']);
      expect(code, 0, reason: err);

      (code, out, err) = await cli([
        'block',
        'update',
        'yt',
        '--disable',
        '--enable-at',
        '2026-12-07T11:00:00Z',
      ]);
      expect(code, 0, reason: err);
      expect(out, contains('Démarrage programmé'));
      (code, out, err) = await cli(['block', 'update', 'yt', '--cancel-start']);
      expect(code, 0, reason: err);
      expect(out, isNot(contains('Démarrage programmé')));
    });

    test('status and templates', () async {
      var (code, out, err) = await cli(['status']);
      expect(code, 0, reason: err);
      expect(out, contains('mode : normal'));
      expect(out, contains('Serveur DNS : Cloudflare joignable'));
      expect(out, contains('DryRun'));

      (code, out, err) = await cli(['template', 'list']);
      expect(out, contains('youtube'));
      expect(
        formatTemplates(builtInTemplates()),
        stringContainsInOrder([
          'Catégories', 'shopping', 'video', //
          'Sites et applications', 'instagram', 'youtube',
        ]),
      );
    });

    test('vpn show, set and cancel', () async {
      var (code, out, err) = await cli(['vpn', 'show']);
      expect(code, 0, reason: err);
      expect(out, contains('VPN autorisé : Surfshark'));
      expect(out, contains('none (Aucun)'));

      // No lock: at once.
      (code, out, err) = await cli(['vpn', 'set', 'mullvad']);
      expect(code, 0, reason: err);
      expect(out, contains('VPN autorisé : Mullvad'));
      expect(out, isNot(contains('en attente')));

      await cli(['block', 'add', '--id', 'yt', '--template', 'youtube']);
      await cli(['lock', 'add', 'yt', '--for', '10m']);
      (code, out, err) = await cli(['vpn', 'set', 'surfshark']);
      expect(code, 0, reason: err);
      expect(out, contains('VPN autorisé : Mullvad'));
      expect(out, contains('Changement en attente : Surfshark'));

      (code, out, err) = await cli(['vpn', 'cancel']);
      expect(code, 0, reason: err);
      expect(out, isNot(contains('en attente')));

      (code, out, err) = await cli(['vpn', 'cancel']);
      expect(code, exitRefused);
      expect(err, contains(ErrorCodes.vpnNothingPending));

      (code, out, err) = await cli(['vpn', 'set']);
      expect(code, exitUsage);
      (code, out, err) = await cli(['vpn', 'set', 'nope']);
      expect(code, exitRefused);
    });

    test('usage errors are explained', () async {
      final (code, _, err) = await cli(['block', 'show']);

      expect(code, exitUsage);
      expect(err, contains('identifiant'));
    });

    test('an unreachable engine is reported', () async {
      await api.close();

      final (code, _, err) = await cli(['status']);

      expect(code, exitUnavailable);
      expect(err, contains(ErrorCodes.daemonUnreachable));
    });
  });
}
