import 'dart:io';
import 'dart:typed_data';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/document_sources.dart';
import 'local_vault.dart';
import 'provider_archive.dart';
import 'provider_archive_jobs.dart';

/// Owns portable encrypted archives imported into the app's local storage.
final class ManagedLocalFiles {
  const ManagedLocalFiles(this.vault);

  final LocalVault vault;

  Future<Directory> _directory(String id) async {
    if (!RegExp(r'^[0-9a-f]{32}$').hasMatch(id)) {
      throw ArgumentError.value(id, 'id', 'Invalid archive identifier');
    }
    final root = await vault.directory();
    return Directory('${root.path}/local-files/$id');
  }

  Future<bool> contains(String id) async => (await _directory(id)).exists();

  Future<void> store(ProviderArchiveArtifacts artifacts) async {
    final destination = await _directory(artifacts.manifest.objectId);
    await destination.parent.create(recursive: true);
    if (await destination.exists()) {
      throw const TvlException(TvlErrorCode.conflict, 'Archive already exists');
    }
    await artifacts.directory.rename(destination.path);
  }

  Future<void> remove(String id) async {
    final directory = await _directory(id);
    if (await directory.exists()) await directory.delete(recursive: true);
  }

  Future<ProviderArchiveArtifacts> open(String id, String password) async {
    final directory = await _directory(id);
    final sources = <_FileSource>[];
    try {
      await for (final entity in directory.list(followLinks: false)) {
        if (entity is File) {
          sources.add(_FileSource(entity, await entity.length()));
        }
      }
      final manifest = sources.singleWhere((file) => file.name == '$id.tvlm');
      return await ProviderArchiveJobs(vault).restore(
        password: password,
        manifest: manifest,
        fragments: sources.where((source) => source != manifest).toList(),
      );
    } finally {
      for (final source in sources) {
        await source.close();
      }
    }
  }

  Future<ProviderArchiveArtifacts> copy(
    ProviderArchiveArtifacts verified, {
    required String name,
    required String password,
  }) async {
    final source = _FileSource(
      verified.files.single,
      verified.manifest.size,
      name,
    );
    try {
      return await ProviderArchiveJobs(vault).encrypt(
        password: password,
        source: source,
        fragmentBytes: TvlArchive.defaultFragmentBytes,
      );
    } finally {
      await source.close();
    }
  }
}

final class _FileSource implements DocumentSource {
  _FileSource(this._file, this.size, [String? name])
    : name = name ?? _file.uri.pathSegments.last;

  final File _file;
  int _offset = 0;

  @override
  final int size;

  @override
  final String name;

  @override
  Future<Uint8List> read(int maxBytes) async {
    final reader = await _file.open();
    try {
      await reader.setPosition(_offset);
      final bytes = await reader.read(maxBytes);
      _offset += bytes.length;
      return bytes;
    } finally {
      await reader.close();
    }
  }

  @override
  Future<void> rewind() async => _offset = 0;

  @override
  Future<void> close() => rewind();
}
