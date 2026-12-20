import 'package:test/test.dart';
import 'package:verroudns_core/verroudns_core.dart';

/// Folder of the build the tests run in.
const _folder = kVerrouDev ? 'VerrouDNS-dev' : 'VerrouDNS';

void main() {
  group('clientDataDirectories', () {
    test('Windows: the installed engine folder first, then the user one', () {
      expect(
        clientDataDirectories(
          operatingSystem: 'windows',
          environment: const {
            'ProgramData': r'C:\ProgramData',
            'LOCALAPPDATA': r'C:\Users\me\AppData\Local',
          },
          dev: true,
        ),
        [
          r'C:\ProgramData\VerrouDNS-dev',
          r'C:\Users\me\AppData\Local\VerrouDNS-dev',
        ],
      );
    });

    test('Windows without environment: the default ProgramData only', () {
      expect(
        clientDataDirectories(
          operatingSystem: 'windows',
          environment: const {},
        ),
        ['C:\\ProgramData\\$_folder'],
      );
    });

    test('macOS: /Library first, then the home folder', () {
      expect(
        clientDataDirectories(
          operatingSystem: 'macos',
          environment: const {'HOME': '/Users/me'},
          dev: true,
        ),
        [
          '/Library/Application Support/VerrouDNS-dev',
          '/Users/me/Library/Application Support/VerrouDNS-dev',
        ],
      );
    });

    test('macOS without HOME: the installed folder only', () {
      expect(
        clientDataDirectories(
          operatingSystem: 'macos',
          environment: const {'HOME': ''},
        ),
        ['/Library/Application Support/$_folder'],
      );
    });

    test('other systems: the user folder of run --dry-run', () {
      expect(
        clientDataDirectories(
          operatingSystem: 'linux',
          environment: const {'HOME': '/home/me'},
          dev: true,
        ),
        ['/home/me/.local/share/VerrouDNS-dev'],
      );
      expect(
        clientDataDirectories(
          operatingSystem: 'linux',
          environment: const {'XDG_DATA_HOME': '/data', 'HOME': '/home/me'},
          dev: true,
        ),
        ['/data/VerrouDNS-dev'],
      );
    });
  });

  test('clientTokenPath uses the separator of the system', () {
    expect(
      clientTokenPath(r'C:\ProgramData\VerrouDNS', operatingSystem: 'windows'),
      r'C:\ProgramData\VerrouDNS\client.token',
    );
    expect(
      clientTokenPath('/Library/X', operatingSystem: 'macos'),
      '/Library/X/client.token',
    );
  });
}
