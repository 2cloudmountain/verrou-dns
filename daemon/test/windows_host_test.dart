import 'package:test/test.dart';
import 'package:verroudns_daemon/src/system/windows/windows_api.dart';
import 'package:verroudns_daemon/src/system/windows/windows_host.dart';

import 'support/windows_fakes.dart';

/// Parsing of `netstat -ano` and `tasklist` output, as Windows 11 prints it.
void main() {
  const netstat = '''
Connexions actives

  Proto  Adresse locale         Adresse distante       État
  TCP    0.0.0.0:135            0.0.0.0:0              LISTENING       1896
  TCP    127.0.0.1:53           0.0.0.0:0              LISTENING       25584\r
  TCP    127.0.0.1:53           127.0.0.1:50211        ESTABLISHED     25584
  TCP    192.168.1.20:50000     1.1.1.1:53             SYN_SENT        999
  TCP    [::1]:53               [::]:0                 LISTENING       25584
  TCP    [::]:5353              [::]:0                 LISTENING       77
  UDP    0.0.0.0:5353           *:*                                    2976
  UDP    127.0.0.1:53           *:*                                    25584\r
  UDP    [::1]:53               *:*                                    25584
  UDP    [::]:53                *:*                                    4242
''';

  test('finds the listeners on port 53 of the loopback or of every address, '
      'TCP and UDP, and skips connections and other ports', () {
    expect(parsePort53Listeners(netstat), [
      (protocol: 'TCP', address: '127.0.0.1', pid: 25584),
      (protocol: 'TCP', address: '[::1]', pid: 25584),
      (protocol: 'UDP', address: '127.0.0.1', pid: 25584),
      (protocol: 'UDP', address: '[::1]', pid: 25584),
      (protocol: 'UDP', address: '[::]', pid: 4242),
    ]);
  });

  test('finds nobody when port 53 is free', () {
    expect(
      parsePort53Listeners('  TCP    0.0.0.0:135  0.0.0.0:0  x  1'),
      isEmpty,
    );
  });

  test('reads the image name of tasklist, or null when no process matched', () {
    expect(
      parseTasklistImage(
        '"verroudns.exe","25584","Services","0","9 000 Ko"\r\n',
      ),
      'verroudns.exe',
    );
    expect(
      parseTasklistImage(
        'Informations : aucune tâche en service ne correspond aux critères '
        'spécifiés.',
      ),
      isNull,
    );
  });

  test('names each listener once per process, sorted, TCP first', () async {
    final commands = FakeCommands()
      ..onRun = (executable, arguments) => switch (executable) {
        'netstat.exe' => const CommandResult(0, netstat, ''),
        _ when arguments[1] == 'PID eq 25584' => const CommandResult(
          0,
          '"verroudns.exe","25584","Services","0","9 000 Ko"',
          '',
        ),
        _ => const CommandResult(0, 'Informations : aucune tâche', ''),
      };

    expect(await port53Listeners(commands), [
      'TCP 127.0.0.1:53 : verroudns.exe (PID 25584)',
      'TCP [::1]:53 : verroudns.exe (PID 25584)',
      'UDP 127.0.0.1:53 : verroudns.exe (PID 25584)',
      'UDP [::1]:53 : verroudns.exe (PID 25584)',
      'UDP [::]:53 : ? (PID 4242)',
    ]);
    expect(
      commands.calls.where((c) => c.first == 'tasklist.exe'),
      hasLength(2),
    );
  });
}
