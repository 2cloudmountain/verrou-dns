// Signing key and signed releases of the locked update (decision 018).
//
//   dart run daemon/tool/release.dart key-create [--key <fichier>]
//   dart run daemon/tool/release.dart sign --mode dev|final --binary <exe>
//       --build <n> [--key <fichier>] [--out <dossier>]
//
// The owner's private key is a file encrypted with a password (PBKDF2 +
// AES-256-GCM), by default ~/.verroudns-release-key.json; the password is
// read from VERROU_RELEASE_KEY_PASSWORD or asked. It never goes into the
// repository or a log. Development releases are signed with
// daemon/tool/keys/dev-release-key.txt (on purpose in the repository: a
// development engine opens nothing more with it).
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:cryptography/cryptography.dart';
import 'package:verroudns_core/verroudns_core.dart';
import 'package:verroudns_daemon/src/system/file_hash.dart';
import 'package:verroudns_daemon/src/update/update_manager.dart';

const _usage = '''
Utilisation :
  dart run daemon/tool/release.dart key-create [--key <fichier>]
      Crée la clé de signature du propriétaire (chiffrée par un mot de passe)
      et affiche la clé publique à mettre dans kFinalReleasePublicKeys.
  dart run daemon/tool/release.dart sign --mode dev|final --binary <exe>
      --build <n> [--key <fichier>] [--out <dossier>]
      Prépare une version signée pour « verroudns update ».

Mot de passe : variable VERROU_RELEASE_KEY_PASSWORD, sinon demandé.''';

const _iterations = 310000;

Future<void> main(List<String> args) async {
  try {
    exitCode = await _main(args);
  } on _Fail catch (e) {
    stderr.writeln(e.message);
    exitCode = 1;
  }
}

Future<int> _main(List<String> args) async {
  final parser = ArgParser()
    ..addCommand('key-create', ArgParser()..addOption('key'))
    ..addCommand(
      'sign',
      ArgParser()
        ..addOption('mode', allowed: ['dev', 'final'], mandatory: true)
        ..addOption('binary', mandatory: true)
        ..addOption('build', mandatory: true)
        ..addOption('key')
        ..addOption('out'),
    );
  final ArgResults results;
  try {
    results = parser.parse(args);
  } on FormatException catch (e) {
    stderr
      ..writeln(e.message)
      ..writeln(_usage);
    return 64;
  }
  final command = results.command;
  switch (command?.name) {
    case 'key-create':
      return await _createKey(command!.option('key') ?? _defaultKeyPath());
    case 'sign':
      return await _sign(command!);
    default:
      stderr.writeln(_usage);
      return 64;
  }
}

String _defaultKeyPath() {
  final home =
      Platform.environment['USERPROFILE'] ?? Platform.environment['HOME'];
  if (home == null) throw const _Fail('Dossier personnel inconnu : --key.');
  return '$home${Platform.pathSeparator}.verroudns-release-key.json';
}

Future<int> _createKey(String path) async {
  final file = File(path);
  if (file.existsSync()) {
    throw _Fail(
      '$path existe déjà : refusé (écraser la clé rendrait impossible toute '
      'mise à jour des moteurs qui lui font confiance).',
    );
  }
  final password = _password(confirm: true);
  final pair = await Ed25519().newKeyPair();
  final seed = await pair.extractPrivateKeyBytes();
  final public = (await pair.extractPublicKey()).bytes;
  await file.writeAsString(
    const JsonEncoder.withIndent('  ')
        .convert(await _encrypt(seed, public, password)),
    flush: true,
  );
  stdout
    ..writeln('Clé créée : $path')
    ..writeln('Garde ce fichier ET son mot de passe : sans eux, plus de mise ')
    ..writeln('à jour possible sous verrou. Ne le mets jamais dans le dépôt.')
    ..writeln()
    ..writeln('Clé publique, à mettre dans kFinalReleasePublicKeys')
    ..writeln('(packages/core/lib/src/update/update_rules.dart) :')
    ..writeln('  [${public.join(', ')}],');
  return 0;
}

Future<int> _sign(ArgResults command) async {
  final mode = command.option('mode')!;
  final build = int.tryParse(command.option('build')!);
  if (build == null || build < 0) throw const _Fail('--build : un entier ≥ 0.');
  final binary = File(command.option('binary')!);
  if (!binary.existsSync()) throw _Fail('Binaire absent : ${binary.path}');

  final SimpleKeyPair pair;
  if (mode == 'dev') {
    final root = File.fromUri(Platform.script).parent.path;
    final seed = base64.decode(
      File(
        '$root${Platform.pathSeparator}keys${Platform.pathSeparator}'
        'dev-release-key.txt',
      ).readAsStringSync().trim(),
    );
    pair = await Ed25519().newKeyPairFromSeed(seed);
  } else {
    final keyFile = File(command.option('key') ?? _defaultKeyPath());
    if (!keyFile.existsSync()) {
      throw _Fail('Clé absente : ${keyFile.path} (voir « key-create »).');
    }
    pair = await _decrypt(
      asJsonMap(jsonDecode(keyFile.readAsStringSync()), keyFile.path),
      _password(confirm: false),
    );
  }

  final exeName = _installedName(mode);
  final out = Directory(
    command.option('out') ?? 'build${Platform.pathSeparator}release-$mode',
  );
  await _clear(out, binary);
  await out.create(recursive: true);
  final copied = File('${out.path}${Platform.pathSeparator}$exeName');
  await binary.copy(copied.path);
  final hash = await sha256Of(copied);
  final manifest = ReleaseManifest(
    version: ReleaseVersion.parse(kVerrouVersion, build),
    buildMode: mode,
    platform: releasePlatform(),
    stateSchemaReads: EngineState.readableSchemaVersions,
    stateSchemaWrites: EngineState.schemaVersion,
    apiVersion: kApiVersion,
    files: {exeName: hash!},
  );
  final bytes = manifest.encode();
  final signature = await Ed25519().sign(bytes, keyPair: pair);
  final sep = Platform.pathSeparator;
  await File('${out.path}$sep$kReleaseManifestFileName').writeAsBytes(bytes);
  await File('${out.path}$sep$kReleaseSignatureFileName')
      .writeAsString('${base64.encode(signature.bytes)}\n');
  stdout
    ..writeln(
      'Version signée : ${manifest.version} ($mode, ${manifest.platform})',
    )
    ..writeln('Dossier : ${out.absolute.path}')
    ..writeln('Installer : verroudns update "${out.absolute.path}"');
  return 0;
}

/// Empties [out], only when it is an earlier release and nothing else: it
/// may be any folder given with `--out`.
Future<void> _clear(Directory out, File binary) async {
  if (!out.existsSync()) return;
  final entries = out.listSync();
  final sep = Platform.pathSeparator;
  final isRelease = File('${out.path}$sep$kReleaseManifestFileName')
      .existsSync();
  final holdsBinary =
      out.resolveSymbolicLinksSync() ==
      binary.parent.resolveSymbolicLinksSync();
  if (entries.isNotEmpty && (!isRelease || holdsBinary)) {
    throw _Fail(
      '${out.path} contient autre chose qu’une version signée : refusé '
      '(son contenu serait effacé). Choisis un dossier vide avec --out.',
    );
  }
  await out.delete(recursive: true);
}

/// Name of the binary in an installed engine (see the layouts).
String _installedName(String mode) => Platform.isWindows
    ? 'verroudns.exe'
    : (mode == 'dev' ? 'verroudns-dev' : 'verroudns');

String _password({required bool confirm}) {
  final fromEnv = Platform.environment['VERROU_RELEASE_KEY_PASSWORD'];
  if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
  String ask(String prompt) {
    stdout.write(prompt);
    stdin.echoMode = false;
    try {
      return stdin.readLineSync() ?? '';
    } finally {
      stdin.echoMode = true;
      stdout.writeln();
    }
  }

  final password = ask('Mot de passe de la clé : ');
  if (password.length < 12) {
    throw const _Fail('Mot de passe trop court (12 caractères au moins).');
  }
  if (confirm && ask('Encore une fois : ') != password) {
    throw const _Fail('Les deux mots de passe diffèrent.');
  }
  return password;
}

Future<JsonMap> _encrypt(
  List<int> seed,
  List<int> public,
  String password,
) async {
  final salt = _random(16);
  final key = await _derive(password, salt);
  final box = await AesGcm.with256bits().encrypt(seed, secretKey: key);
  return {
    'format': 'verroudns-release-key/1',
    'kdf': 'pbkdf2-hmac-sha256',
    'iterations': _iterations,
    'salt': base64.encode(salt),
    'nonce': base64.encode(box.nonce),
    'cipherText': base64.encode(box.cipherText),
    'mac': base64.encode(box.mac.bytes),
    'publicKey': base64.encode(public),
  };
}

Future<SimpleKeyPair> _decrypt(JsonMap json, String password) async {
  if (json['format'] != 'verroudns-release-key/1') {
    throw const _Fail('Fichier de clé inconnu.');
  }
  final key = await _derive(
    password,
    base64.decode(json['salt']! as String),
    iterations: json['iterations']! as int,
  );
  final List<int> seed;
  try {
    seed = await AesGcm.with256bits().decrypt(
      SecretBox(
        base64.decode(json['cipherText']! as String),
        nonce: base64.decode(json['nonce']! as String),
        mac: Mac(base64.decode(json['mac']! as String)),
      ),
      secretKey: key,
    );
  } on SecretBoxAuthenticationError {
    throw const _Fail('Mot de passe faux (ou fichier de clé abîmé).');
  }
  final pair = await Ed25519().newKeyPairFromSeed(seed);
  final public = (await pair.extractPublicKey()).bytes;
  if (base64.encode(public) != json['publicKey']) {
    throw const _Fail('Clé publique incohérente : fichier de clé abîmé.');
  }
  return pair;
}

Future<SecretKey> _derive(
  String password,
  List<int> salt, {
  int iterations = _iterations,
}) => Pbkdf2(
  macAlgorithm: Hmac.sha256(),
  iterations: iterations,
  bits: 256,
).deriveKeyFromPassword(password: password, nonce: salt);

Uint8List _random(int length) {
  final random = Random.secure();
  return Uint8List.fromList([
    for (var i = 0; i < length; i++) random.nextInt(256),
  ]);
}

final class _Fail implements Exception {
  const _Fail(this.message);

  final String message;
}
