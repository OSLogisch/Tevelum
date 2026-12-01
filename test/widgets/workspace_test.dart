import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/adapters/platform/device_secret_store.dart';
import 'package:tevelum/adapters/sqlite/catalog_repository.dart';
import 'package:tevelum/adapters/sqlite/gallery_cache.dart';
import 'package:tevelum/app/tevelum_app.dart';
import 'package:tevelum/app/tevelum_design.dart';
import 'package:tevelum/features/files/gallery_thumbnail.dart';
import 'package:tevelum/services/local_catalog.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/telegram_workspace.dart';
import 'package:tevelum/services/vault_library.dart';
import 'package:tvl_core/tvl_core.dart';

void main() {
  testWidgets('opens local actions without a Telegram profile', (tester) async {
    await tester.pumpWidget(const TevelumApp());

    expect(find.text('Lokalen Tresor erstellen'), findsOneWidget);
    expect(find.text('Tresor wiederherstellen'), findsOneWidget);
    expect(find.textContaining('Telegram-API'), findsOneWidget);

    await tester.tap(find.text('Telegram verbinden'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Telegram-Verbindung'));
    await tester.pumpAndSettle();
    expect(find.text('Kein Telegram-Profil eingerichtet'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();

    await tester.tap(find.text('Über Tevelum'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Telegram-API'), findsOneWidget);
    expect(find.textContaining('unabhängige App'), findsOneWidget);
  });

  testWidgets('switches to a separately named vault', (tester) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp(),
    ))!;
    addTearDown(() => root.delete(recursive: true));
    final original = LocalVault(directory: () async => root);
    final library = VaultLibrary(original);
    final second = library.newVault();
    await tester.runAsync(() async {
      await original.create(
        (await original.prepare('first passphrase')).wrapper,
      );
      await second.create((await second.prepare('second passphrase')).wrapper);
      await library.rename(second, 'Urlaubsarchiv', VaultIcon.photos);
      expect(await original.directory(), root);
      expect((await second.directory()).path, isNot(root.path));
    });
    await tester.runAsync(() async {
      await tester.pumpWidget(TevelumApp(vault: original));
      await _waitFor(tester, 'Standardtresor');
    });
    await tester.tap(find.byTooltip('Tresore verwalten'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.widgetWithText(CheckedPopupMenuItem<int>, 'Urlaubsarchiv'),
    );
    await tester.pumpAndSettle();
    expect(find.text('Urlaubsarchiv'), findsOneWidget);
    expect(
      find.descendant(
        of: find.widgetWithText(PopupMenuButton<int>, 'Urlaubsarchiv'),
        matching: find.byIcon(Icons.photo_library_outlined),
      ),
      findsOneWidget,
    );
    expect(find.text('Standardtresor'), findsNothing);
  }, skip: !Platform.isLinux);

  testWidgets(
    'keeps offline iPhone file sections bounded when switching empty vaults',
    (tester) async {
      const password = 'synthetic layout passphrase';
      final vault = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tevelum-layout-');
        addTearDown(() => root.delete(recursive: true));
        final vault = LocalVault(directory: () async => root);
        final library = VaultLibrary(vault);
        final other = library.newVault();
        await vault.create((await vault.prepare(password)).wrapper);
        await other.create((await other.prepare(password)).wrapper);
        await library.rename(other, 'Zweiter Tresor', VaultIcon.shield);
        return vault;
      }))!;
      final telegram = TelegramWorkspace(
        liveApproved: true,
        secrets: const _GalleryGroup('unused'),
      );
      addTearDown(telegram.auth.dispose);
      tester.view.physicalSize = const Size(320, 460);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          TevelumApp(vault: vault, telegram: telegram, offline: true),
        );
        await _waitFor(tester, 'Standardtresor');
      });

      Future<void> unlock() async {
        final button = find.text('Tresor entsperren');
        await tester.ensureVisible(button);
        await tester.tap(button);
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(TextField), password);
        await tester.runAsync(() async {
          await tester.tap(find.text('Entsperren'));
          await _waitFor(tester, 'Keine Einträge');
        });
        await tester.pumpAndSettle();
      }

      await unlock();
      final empty = find.text('Keine Einträge');
      final topics = find.text('Telegram-Themen');
      final list = find.byType(ListView).first;
      await tester.ensureVisible(topics);
      await tester.pumpAndSettle();
      Finder panelFor(Finder content) =>
          find.ancestor(of: content, matching: find.byType(TevelumPanel));
      final emptyPanel = tester.getRect(panelFor(empty));
      final topicsPanel = tester.getRect(panelFor(topics));
      expect(topicsPanel.top - emptyPanel.bottom, 12);
      expect(topicsPanel.height, lessThan(80));
      expect(
        find.text('Wähle in den Einstellungen eine Telegram-Speichergruppe.'),
        findsNothing,
      );
      await tester.drag(list, const Offset(0, 400));
      await tester.pumpAndSettle();
      expect(find.text('Cloud offline').hitTestable(), findsOneWidget);
      await tester.tap(find.byTooltip('Tresore verwalten'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Zweiter Tresor'));
        await tester.pumpAndSettle();
      });
      expect(find.text('Keine Einträge'), findsNothing);
      await unlock();
      await tester.drag(list, const Offset(0, 400));
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('Tresore verwalten'));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Standardtresor'));
        await _waitFor(tester, 'Keine Einträge');
      });
      expect(find.text('Tresor entsperren'), findsNothing);
      expect(tester.takeException(), isNull);
      await tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
    skip: !Platform.isLinux,
  );

  testWidgets('uses a rail at wider widths', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1024, 768));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const TevelumApp());

    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.byType(NavigationBar), findsNothing);
  });

  testWidgets(
    'opens the storage dialog on a compact iOS layout',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      await tester.pumpWidget(const TevelumApp());
      final navigation = tester.widget<NavigationBar>(
        find.byType(NavigationBar),
      );
      expect(
        navigation.destinations.cast<NavigationDestination>().map(
          (destination) => destination.label,
        ),
        ['Dateien', 'Galerie', 'Transfers', 'Einstellungen'],
      );
      await tester.tap(find.text('Telegram verbinden'));
      await tester.pumpAndSettle();
      final storage = find.widgetWithText(ListTile, 'Speicher');
      await tester.ensureVisible(storage);
      await tester.tap(storage);
      await tester.pumpAndSettle();
      expect(find.text('Lokale App-Daten'), findsOneWidget);
      expect(find.text('App- und Wiederherstellungscache'), findsOneWidget);
      expect(find.text('Cache leeren'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
  );

  testWidgets(
    'gallery tab previews images from a chosen vault folder',
    (tester) async {
      const password = 'synthetic passphrase';
      final setup = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp('tevelum-gallery-');
        addTearDown(() => root.delete(recursive: true));
        final original = LocalVault(directory: () async => root);
        await original.create((await original.prepare(password)).wrapper);
        final library = VaultLibrary(original);
        final photos = library.newVault();
        final setup = await photos.prepare(password);
        await photos.create(setup.wrapper);
        await library.rename(photos, 'Fototresor', VaultIcon.photos);
        final catalog = await LocalCatalog.unlock(photos, password);
        final sodium = await LocalVault.openSodium();
        final key = TvlVaultCrypto(sodium).unwrap(setup.wrapper, password);
        try {
          await catalog.createFolder('Seeaufnahmen');
          final folder = (await catalog.children(
            CatalogItemKind.folder,
          )).single;
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder);
          canvas.drawColor(const Color(0xffbdd94e), ui.BlendMode.src);
          final picture = recorder.endRecording();
          final image = await picture.toImage(8, 8);
          final png = (await image.toByteData(
            format: ui.ImageByteFormat.png,
          ))!.buffer.asUint8List();
          image.dispose();
          picture.dispose();
          var readOffset = 0;
          final manifest =
              await TvlArchive(
                sodium,
                TvlCodec(sodium, LocalVault.sodiumLibrary()),
              ).encrypt(
                masterKey: key,
                name: 'See.png',
                mime: 'image/png',
                size: png.length,
                read: (limit) async {
                  final start = readOffset;
                  final end = (start + limit).clamp(start, png.length);
                  readOffset = end;
                  return png.sublist(start, end);
                },
                write: (_, bytes) => bytes.drain<void>(),
              );
          final thumbnail = await buildGalleryThumbnail(manifest, (
            source,
          ) async {
            source.setAll(0, png);
            return png.length;
          });
          expect(thumbnail, isNotNull);
          await catalog.putFile(
            manifest,
            parent: folder.id,
            thumbnail: thumbnail,
            telegramSource: (
              topic: (scope: (accountId: 42, chatId: -12), topicId: 3),
              messageId: 10,
            ),
          );
        } finally {
          key.dispose();
          await catalog.close();
        }
        return (original: original, photos: photos);
      }))!;
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final workspace = TelegramWorkspace(
        liveApproved: true,
        secrets: _GalleryGroup('a1${setup.photos.id!}'),
      );
      addTearDown(workspace.auth.dispose);
      await tester.runAsync(() async {
        await tester.pumpWidget(
          TevelumApp(vault: setup.original, telegram: workspace),
        );
        await _waitForFinder(
          tester,
          find.widgetWithText(PopupMenuButton<int>, 'Standardtresor'),
        );
      });
      await tester.tap(find.text('Galerie').last);
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Fototresor').last);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Tresor für Galerie öffnen'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), password);
      await tester.runAsync(() async {
        await tester.tap(find.text('Entsperren'));
        await _waitFor(tester, 'Quellordner');
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Quellordner'));
        await _waitFor(tester, 'Seeaufnahmen');
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Seeaufnahmen'));
        final enabled = find.byWidgetPredicate(
          (widget) =>
              widget is FilledButton &&
              widget.onPressed != null &&
              widget.child is Text &&
              (widget.child as Text).data == 'Als Quelle verwenden',
        );
        await _waitForFinder(tester, enabled);
        await tester.tap(enabled);
        await _waitFor(tester, 'See.png');
        await _waitForFinder(tester, find.byType(RawImage));
      });
      try {
        expect(tester.widget<RawImage>(find.byType(RawImage)).image!.width, 8);
        await tester.runAsync(() async {
          expect(await clearGalleryCache([setup.photos]), isTrue);
          await _waitForFinder(tester, find.byIcon(Icons.image_outlined));
        });
        expect(find.byType(RawImage), findsNothing);
        expect(find.text('See.png'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));
      }
    },
    variant: const TargetPlatformVariant({TargetPlatform.iOS}),
    skip: !Platform.isLinux,
  );

  testWidgets('changes the accent color from settings', (tester) async {
    await tester.pumpWidget(const TevelumApp());
    await tester.tap(find.text('Telegram verbinden'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Limette'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Violett').last);
    await tester.pumpAndSettle();

    final theme = Theme.of(tester.element(find.text('Akzentfarbe')));
    expect(theme.brightness, Brightness.dark);
    expect(theme.scaffoldBackgroundColor, Colors.black);
    expect(theme.textTheme.bodyMedium?.fontFamily, 'Inter');
    expect(theme.colorScheme.primary, const Color(0xffd9bbff));
  });

  testWidgets(
    'keeps the unlocked catalog and search across window widths',
    (tester) async {
      const password = 'synthetic passphrase';
      final vault = (await tester.runAsync(() async {
        final root = await Directory.systemTemp.createTemp(
          'tevelum-split-view-',
        );
        addTearDown(() async {
          try {
            await root.delete(recursive: true);
          } on PathNotFoundException {
            // The catalog worker can remove a SQLite sidecar during disposal.
            if (await root.exists()) await root.delete(recursive: true);
          }
        });
        final vault = LocalVault(directory: () async => root);
        await vault.create((await vault.prepare(password)).wrapper);
        return vault;
      }))!;
      await tester.binding.setSurfaceSize(const Size(540, 850));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.runAsync(() async {
        await tester.pumpWidget(TevelumApp(vault: vault));
        await _waitFor(tester, 'Lokaler Tresor');
      });
      await tester.tap(find.text('Lokaler Tresor'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), password);
      await tester.runAsync(() async {
        await tester.tap(find.text('Entsperren'));
        await _waitFor(tester, 'Keine Einträge');
      });
      await tester.pumpAndSettle();
      final search = find.widgetWithText(
        TextField,
        'Dateien und Ordner suchen',
      );
      await tester.enterText(search, 'Projekt');

      for (final width in [800.0, 1100.0, 540.0]) {
        await tester.binding.setSurfaceSize(Size(width, 850));
        await tester.pumpAndSettle();
        expect(find.text('Gesperrt'), findsNothing);
        expect(tester.widget<TextField>(search).controller!.text, 'Projekt');
        expect(
          find.byType(NavigationRail),
          width < 720 ? findsNothing : findsOneWidget,
        );
      }
      await tester.runAsync(() => tester.pumpWidget(const SizedBox.shrink()));
    },
    skip: !Platform.isLinux,
  );
}

Future<void> _waitFor(WidgetTester tester, String label) =>
    _waitForFinder(tester, find.text(label));

Future<void> _waitForFinder(WidgetTester tester, Finder item) async {
  final timeout = Stopwatch()..start();
  while (item.evaluate().isEmpty &&
      timeout.elapsed < const Duration(seconds: 10)) {
    await Future<void>.delayed(const Duration(milliseconds: 20));
    await tester.pump();
  }
  expect(item, findsOneWidget);
}

final class _GalleryGroup implements DeviceSecretStore {
  const _GalleryGroup(this.scope);
  final String scope;

  @override
  Future<Uint8List?> read(DeviceSecretId id) async {
    if (id.scope != scope) return null;
    return (ByteData(16)
          ..setInt64(0, 42, Endian.little)
          ..setInt64(8, -12, Endian.little))
        .buffer
        .asUint8List();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
