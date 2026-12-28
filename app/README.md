# app/ — Flutter desktop app (Windows + macOS)

Client of the engine's local API (`/v1/…`), using the DTOs of `packages/core`. The app never touches the system or the state: blocking goes on without it. The app's texts are in French for now.

## Run (development)
Requirements: Flutter stable 3.50 (Dart 3.14), Visual Studio C++ (Windows) or Xcode (macOS), `flutter pub get` at the repository root.

```bash
dart run tool/build.dart dev               # at the root
./build/verroudns-dev run --dry-run        # engine with no system effect (terminal 1)
cd app && flutter run -d windows --dart-define=VERROU_DEV=true   # or -d macos (terminal 2)
```

The app and the engine must both be dev builds (or both final builds): same port and same folder for `client.token`.

Optional arguments (like the CLI): `--data-dir <folder>`, `--port <port>`, and `--hidden` (launch at login: only the tray icon shows). With `flutter run`: `--dart-entrypoint-args=--data-dir=<folder>`.

## Layout
- `lib/src/api/`: HTTP and WebSocket client, token lookup (isolated layer, `VerrouApi` and `EngineEventsConnection` interfaces).
- `lib/src/state/`: state (Riverpod).
- `lib/src/ui/`: screens (status, blocks, export and import, editor, locking, challenge, settings).
- `lib/src/desktop/`: window, tray icon, single instance, launch at login, open and save panels (`file_selector`).
- `windows/runner/`, `macos/Runner/`: native channel `verroudns/window` (show, hide, quit).

## Tests
```bash
flutter test          # in app/ (or dart run tool/check.dart at the root)
```
Against a real `run --dry-run` engine: `dart run tool/app_e2e.dart` at the root (the whole app, on Windows or macOS, without changing anything on the system).
