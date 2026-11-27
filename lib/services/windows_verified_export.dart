import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:tvl_core/tvl_core.dart';

import '../adapters/platform/windows_archive_files.dart';

/// Publishes a previously verified private file using a no-replace NT rename.
Future<void> exportVerifiedWindowsFile({
  required File source,
  required String destination,
  required String name,
}) => Isolate.run(() {
  TvlManifest.checkName(name);
  final files = WindowsArchiveFiles.open();
  final input = files.openInput(source.path);
  try {
    final target = files.openDestination(destination);
    try {
      final random = Random.secure();
      final suffix = List.generate(
        16,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final stage = files.createPrivateDirectory(target, '.tevelum-$suffix');
      final entries = <String>[];
      const temporary = 'export';
      try {
        final output = files.createFile(stage, temporary);
        entries.add(temporary);
        try {
          final reader = files.reader(input);
          try {
            final writer = files.writer(output);
            try {
              while (true) {
                final chunk = reader.read(TvlRecords.maxPlaintextBytes);
                if (chunk.isEmpty) break;
                writer.write(chunk);
              }
              files.flush(output);
            } finally {
              writer.dispose();
            }
          } finally {
            reader.dispose();
          }
        } finally {
          files.close(output, checked: true);
        }
        final verified = files.openForCommit(stage, temporary);
        try {
          files.publish(verified, target, name);
          entries.clear();
        } finally {
          files.close(verified);
        }
      } finally {
        try {
          files.discard(stage, entries);
        } finally {
          files.close(stage);
        }
      }
    } finally {
      files.close(target);
    }
  } finally {
    files.close(input);
  }
});
