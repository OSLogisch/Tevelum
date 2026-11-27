import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:sodium/sodium.dart';
import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_archive_inputs.dart';

typedef ProviderArchiveArtifacts = ({
  Directory directory,
  List<File> files,
  TvlManifest manifest,
});

/// Private, verified staging for providers without an atomic commit. The
/// caller owns the source leases and explicitly exports the returned files.
final class ProviderArchive {
  const ProviderArchive(this._archive, this._sodium, this._privateCache);

  final TvlArchive _archive;
  final Sodium _sodium;
  final Directory _privateCache;

  Future<ProviderArchiveArtifacts> encrypt(
    SecureKey master,
    DocumentSource source, {
    int fragmentBytes = TvlArchive.defaultFragmentBytes,
  }) => _stage((stage) async {
    final files = <File>[];
    final manifest = await _archive.encrypt(
      masterKey: master,
      name: source.name,
      size: source.size,
      read: source.read,
      fragmentBytes: fragmentBytes,
      write: (name, bytes) async {
        final file = _file(stage, name);
        await _write(file, bytes);
        files.add(file);
      },
    );
    return (
      directory: stage,
      files: List<File>.unmodifiable(files),
      manifest: manifest,
    );
  });

  Future<ProviderArchiveArtifacts> restore(
    SecureKey master,
    DocumentSource manifestSource,
    List<DocumentSource> fragments,
  ) => _stage((stage) async {
    final inputs = <String, DocumentSource>{
      'manifest': manifestSource,
      for (final (index, fragment) in fragments.indexed) '$index': fragment,
    };
    final provider = LocalArchiveInputs(
      (id) async => _ProviderInput(inputs[id]!),
      _sodium,
    );
    final manifest = await _archive.readManifest(
      provider.read('manifest'),
      master,
    );
    final index = await provider.index(manifest, inputs.keys.skip(1));
    final file = _file(stage, manifest.name);
    await file.create(exclusive: true);
    final output = await file.open(mode: FileMode.writeOnly);
    try {
      await _archive.restore(
        masterKey: master,
        manifest: manifest,
        open: (part) => provider.select(index[part.number]!, part),
        stage: (chunk) => output.writeFrom(chunk),
      );
      await output.flush();
    } finally {
      await output.close();
    }
    return (directory: stage, files: [file], manifest: manifest);
  });

  Future<ProviderArchiveArtifacts> _stage(
    Future<ProviderArchiveArtifacts> Function(Directory) operation,
  ) async {
    final directory = await _privateCache.createTemp('tvl-stage-');
    try {
      return await operation(directory);
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  static File _file(Directory destination, String name) {
    TvlManifest.checkName(name);
    return File('${destination.path}${Platform.pathSeparator}$name');
  }

  static Future<void> _write(File file, Stream<Uint8List> bytes) async {
    await file.create(exclusive: true);
    final output = await file.open(mode: FileMode.writeOnly);
    try {
      await for (final chunk in bytes) {
        await output.writeFrom(chunk);
      }
      await output.flush();
    } finally {
      await output.close();
    }
  }
}

final class _ProviderInput implements LocalArchiveInput {
  const _ProviderInput(this._source);

  final DocumentSource _source;

  @override
  Future<Uint8List> read(int bytes) async {
    final result = BytesBuilder(copy: false);
    while (result.length < bytes) {
      final chunk = await _source.read(
        min(bytes - result.length, TvlRecords.maxPlaintextBytes),
      );
      if (chunk.isEmpty) break;
      if (chunk.length > bytes - result.length) {
        throw const TvlException(
          TvlErrorCode.ioFailure,
          'Invalid provider read',
        );
      }
      result.add(chunk);
    }
    return result.takeBytes();
  }

  @override
  Future<void> rewind() => _source.rewind();

  @override
  Future<void> close() => rewind();
}
