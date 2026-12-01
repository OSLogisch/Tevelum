import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:tvl_core/tvl_core.dart';

import 'local_vault.dart';

enum VaultIcon {
  shield,
  briefcase,
  archive,
  photos,
  cloud,
  folder,
  home,
  travel,
  music,
  video,
  book,
  code,
  star,
  documents,
}

typedef VaultEntry = ({LocalVault vault, String name, VaultIcon icon});

/// The original vault stays in place. Each additional vault owns its own
/// wrapper, catalog, transfer journal, and preferences directory.
final class VaultLibrary {
  const VaultLibrary(this.original);

  final LocalVault original;
  static final _id = RegExp(r'^[0-9a-f]{30}$');

  Future<Directory> _root() async =>
      Directory('${(await original.directory()).path}/vaults');

  Future<List<String>> additionalIds() async {
    final root = await _root();
    final type = await FileSystemEntity.type(root.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return const [];
    if (type != FileSystemEntityType.directory) {
      throw const TvlException(
        TvlErrorCode.ioFailure,
        'Invalid vault directory',
      );
    }
    final ids = <String>[];
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final id = entity.uri.pathSegments
          .where((segment) => segment.isNotEmpty)
          .last;
      if (_id.hasMatch(id) && await _additional(id).exists()) ids.add(id);
    }
    return ids..sort();
  }

  LocalVault _additional(String id) => LocalVault(
    id: id,
    directory: () async => Directory('${(await _root()).path}/$id'),
  );

  LocalVault newVault() {
    final random = Random.secure();
    final id = List.generate(
      15,
      (_) => random.nextInt(256),
    ).map((byte) => byte.toRadixString(16).padLeft(2, '0')).join();
    return _additional(id);
  }

  Future<List<VaultEntry>> entries() async => [
    if (await original.exists()) await _entry(original),
    for (final id in await additionalIds()) await _entry(_additional(id)),
  ];

  Future<VaultEntry> _entry(LocalVault vault) async {
    final display = await readDisplay(await vault.directory());
    final fallback = vault.id == null
        ? 'Standardtresor'
        : 'Tresor ${vault.id!.substring(0, 6)}';
    return (
      vault: vault,
      name: display?.name ?? fallback,
      icon: display?.icon ?? VaultIcon.shield,
    );
  }

  static Future<({String name, VaultIcon icon})?> readDisplay(
    Directory directory,
  ) async {
    final file = File('${directory.path}/vault-display.json');
    try {
      if (await file.length() <= 1024) {
        final decoded = jsonDecode(await file.readAsString());
        if (decoded case {'name': final String name, 'icon': final String icon}
            when name.trim().isNotEmpty &&
                name.runes.length <= 60 &&
                isTvlScalarText(name)) {
          return (
            name: name,
            icon:
                VaultIcon.values
                    .where((candidate) => candidate.name == icon)
                    .firstOrNull ??
                VaultIcon.shield,
          );
        }
      }
    } on FileSystemException {
      // There is no saved display name on an existing installation.
    } on FormatException {
      // The encrypted vault is still accessible if display settings are corrupt.
    }
    return null;
  }

  Future<void> rename(LocalVault vault, String name, VaultIcon icon) async {
    name = name.trim();
    if (name.isEmpty ||
        name.runes.length > 60 ||
        !isTvlScalarText(name) ||
        !await vault.exists()) {
      throw const TvlException(
        TvlErrorCode.conflict,
        'Invalid vault display settings',
      );
    }
    final root = await vault.directory();
    final stage = await root.createTemp('.vault-display-');
    try {
      final file = File('${stage.path}/vault-display.json');
      await file.writeAsString(
        jsonEncode({'name': name, 'icon': icon.name}),
        flush: true,
      );
      await file.rename('${root.path}/vault-display.json');
    } finally {
      await stage.delete(recursive: true);
    }
  }
}
