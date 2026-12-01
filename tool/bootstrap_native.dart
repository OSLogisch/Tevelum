import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

Future<void> main(List<String> args) async {
  final root = Platform.script.resolve('../');
  try {
    final lockFile = File.fromUri(root.resolve('native/sources.lock.json'));
    final lock =
        jsonDecode(await lockFile.readAsString()) as Map<String, dynamic>;
    if (lock['version'] != 1) {
      throw const FormatException('Unsupported native source lock version.');
    }
    final platforms = lock['platforms'] as Map<String, dynamic>;
    final platform = args.length == 1 ? args.single : '';
    if (!platforms.containsKey(platform)) {
      stderr.writeln(
        'Usage: dart run tool/bootstrap_native.dart '
        '<${platforms.keys.join('|')}>',
      );
      exitCode = 64;
      return;
    }

    final sources = <String, _Source>{};
    for (final entry in lock['sources'] as List<dynamic>) {
      final source = _Source.fromJson(entry as Map<String, dynamic>);
      if (sources.containsKey(source.name)) {
        throw FormatException('Duplicate source: ${source.name}.');
      }
      sources[source.name] = source;
    }
    final names = (platforms[platform] as List<dynamic>).cast<String>();
    if (names.isEmpty ||
        names.toSet().length != names.length ||
        names.any((name) => !sources.containsKey(name))) {
      throw FormatException('Invalid source mapping for $platform.');
    }

    final archiveRoot = root.resolve('build/native/archives/');
    for (final name in names) {
      final source = sources[name]!;
      await source.ensureVerified(archiveRoot);
      stdout.writeln('Verified ${source.filename}');
    }
    stdout.writeln('Verified ${names.length} source archives for $platform.');
  } on Object catch (error) {
    stderr.writeln('Native source bootstrap failed: $error');
    exitCode = 1;
  }
}

final class _Source {
  _Source.fromJson(Map<String, dynamic> json)
    : name = json['name'] as String,
      filename = json['filename'] as String,
      url = Uri.parse(json['url'] as String),
      bytes = json['bytes'] as int,
      digest = json['sha256'] as String {
    if (!RegExp(
          r'^[a-zA-Z0-9_-][a-zA-Z0-9_.-]*\.tar\.gz$',
        ).hasMatch(filename) ||
        url.scheme != 'https' ||
        url.host.isEmpty ||
        url.userInfo.isNotEmpty ||
        bytes <= 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest)) {
      throw FormatException('Invalid native source lock entry: $name.');
    }
  }

  final String name;
  final String filename;
  final Uri url;
  final int bytes;
  final String digest;

  Future<void> ensureVerified(Uri archiveRoot) async {
    final directory = Directory.fromUri(archiveRoot.resolve('$digest/'));
    await directory.create(recursive: true);
    final cached = File.fromUri(directory.uri.resolve(filename));
    if (await cached.exists()) {
      await _verify(cached);
      return;
    }

    final temporaryDirectory = await directory.createTemp('download-');
    final download = File.fromUri(temporaryDirectory.uri.resolve(filename));
    try {
      var result = await _download(url, download, bytes);
      if (result.exitCode != 0 &&
          result.stdout.toString().trim() == '618' &&
          url.host == 'github.com' &&
          url.pathSegments.skip(2).take(2).join('/') == 'releases/download') {
        // An expired release-asset redirect needs a fresh request to GitHub.
        final retryUrl = url.replace(
          queryParameters: {
            ...url.queryParameters,
            'tevelum_retry': DateTime.now().microsecondsSinceEpoch.toString(),
          },
        );
        result = await _download(retryUrl, download, bytes);
      }
      if (result.exitCode != 0) {
        throw StateError('Download failed for $filename. ${result.stderr}');
      }

      await _verify(download);
      try {
        await download.rename(cached.path);
      } on FileSystemException {
        // Another invocation may have published the same verified archive.
        if (!await cached.exists()) rethrow;
        await _verify(cached);
      }
    } finally {
      await temporaryDirectory.delete(recursive: true);
    }
  }

  static Future<ProcessResult> _download(Uri url, File target, int bytes) =>
      Process.run(Platform.isWindows ? 'curl.exe' : 'curl', [
        '--disable',
        '--fail',
        '--silent',
        '--show-error',
        '--location',
        '--proto',
        '=https',
        '--proto-redir',
        '=https',
        '--connect-timeout',
        '20',
        '--max-time',
        '180',
        '--max-filesize',
        '$bytes',
        '--write-out',
        '%{http_code}',
        '--output',
        target.path,
        url.toString(),
      ]);

  Future<void> _verify(File file) async {
    if (await file.length() != bytes ||
        (await sha256.bind(file.openRead()).single).toString() != digest) {
      throw FormatException(
        'Size or SHA-256 mismatch for ${file.path}. '
        'Remove this file before retrying if it is in the archive cache.',
      );
    }
  }
}
