@TestOn('linux')
library;

import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tevelum/features/cloud/cloud_dialogs.dart';
import 'package:tevelum/features/cloud/cloud_files.dart';
import 'package:tevelum/features/cloud/cloud_gallery.dart';
import 'package:tevelum/features/cloud/cloud_style.dart';
import 'package:tevelum/features/cloud/cloud_vault_cards.dart';
import 'package:tevelum/features/cloud/cloud_workspace.dart';
import 'package:tevelum/features/settings/storage_group_dialog.dart';
import 'package:tevelum/services/cloud_metadata.dart';
import 'package:tevelum/services/cloud_sync.dart';
import 'package:tevelum/services/cloud_tree.dart';
import 'package:tevelum/services/cloud_vault_session.dart';
import 'package:tevelum/services/cloud_vault_store.dart';
import 'package:tevelum/services/local_vault.dart';
import 'package:tevelum/services/storage_transport.dart';
import 'package:tevelum/services/telegram_workspace.dart';
import 'package:tvl_core/tvl_core.dart';

const _scope = (accountId: 1, chatId: -100123);
const _topic = (scope: _scope, topicId: 3);
const _mediaId = '00000000000000000000000000000001';
const _archiveId = '00000000000000000000000000000002';
const _rawId = '00000000000000000000000000000003';
const _imageId = '00000000000000000000000000000004';
const _capture = String.fromEnvironment('TEVELUM_CAPTURE_DIRECTORY');
const _record = CloudVaultRecord(
  id: 'fixture',
  name: 'Projektablage',
  icon: 0,
  color: 0xffdcff37,
  topic: _topic,
  quickAccess: true,
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() async {
    await Future.wait([
      (FontLoader(
        'Inter',
      )..addFont(rootBundle.load('assets/fonts/Inter.ttf'))).load(),
      (FontLoader(
        'MaterialIcons',
      )..addFont(rootBundle.load('fonts/MaterialIcons-Regular.otf'))).load(),
    ]);
  });

  testWidgets('vault cards show per-vault actions and status at iPhone width', (
    tester,
  ) async {
    CloudVaultRecord? pressed;
    await _pump(
      tester,
      CloudVaultCards(
        records: const [
          _record,
          CloudVaultRecord(
            id: 'another',
            name: 'Teamarchiv',
            icon: 2,
            color: 0xff68b5fc,
            topic: _topic,
          ),
          CloudVaultRecord(
            id: 'open',
            name: 'Bildsammlung',
            icon: 3,
            color: 0xffc880f4,
            topic: _topic,
          ),
        ],
        unlocked: const {'open'},
        onOpen: (record) => pressed = record,
        onFaceId: (record) => pressed = record,
        onAdd: () {},
        onSettings: () {},
        onQuickAccess: (_) {},
        onRefresh: () async {},
      ),
    );
    expect(find.text('Gesperrt'), findsNWidgets(2));
    expect(find.text('Entsperrt'), findsOneWidget);
    expect(find.text('Passwort'), findsNWidgets(2));
    expect(find.text('Face ID'), findsNWidgets(2));
    await _snapshot(tester, 'tresore');
    await tester.tap(find.text('Face ID').first);
    expect(pressed, _record);
  });

  testWidgets('vault creation and recovery use distinct action buttons', (
    tester,
  ) async {
    CloudVaultAction? selected;
    await _pump(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            selected = await showCloudVaultActions(context, hasLegacy: true);
          },
          child: const Text('Tresor hinzufügen'),
        ),
      ),
    );
    await tester.tap(find.text('Tresor hinzufügen'));
    await tester.pumpAndSettle();
    expect(
      find.widgetWithText(FilledButton, 'Tresor erstellen'),
      findsOneWidget,
    );
    expect(
      find.widgetWithText(OutlinedButton, 'Tresor wiederherstellen'),
      findsOneWidget,
    );

    final create = find.widgetWithText(FilledButton, 'Tresor erstellen');
    final recover = find.widgetWithText(
      OutlinedButton,
      'Tresor wiederherstellen',
    );
    expect(tester.getSize(create).height, tester.getSize(recover).height);
    expect(find.byIcon(Icons.chevron_right_rounded), findsNWidgets(3));
    await _snapshot(tester, 'tresor-hinzufuegen');
    await tester.tap(find.text('Tresor wiederherstellen'));
    await tester.pumpAndSettle();
    expect(selected, CloudVaultAction.recover);
  });

  testWidgets('selects an existing private forum without creating a group', (
    tester,
  ) async {
    final storage = _FixtureStorage();
    StorageGroupChoice? selected;
    await _pump(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            selected = await showDialog<StorageGroupChoice>(
              context: context,
              builder: (_) => StorageGroupDialog(
                storage: storage,
                canConfirm: () => true,
                offerNewGroup: true,
              ),
            );
          },
          child: const Text('Gruppenauswahl'),
        ),
      ),
    );
    await tester.tap(find.text('Gruppenauswahl'));
    await tester.pumpAndSettle();
    expect(find.text('Neue private Gruppe erstellen'), findsOneWidget);
    await _snapshot(tester, 'telegram-gruppenauswahl');
    await tester.tap(find.text('Privates Forum'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Auswählen'));
    await tester.pumpAndSettle();
    expect(selected?.existing, _topic.scope);
    expect(storage.groupCreates, 0);

    await tester.tap(find.text('Gruppenauswahl'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Neue private Gruppe erstellen'));
    await tester.pumpAndSettle();
    expect(selected, isNotNull);
    expect(selected?.existing, isNull);
    expect(storage.groupCreates, 0);
  });

  testWidgets('folder navigation, filtering and view mode preserve scope', (
    tester,
  ) async {
    final session = await tester.runAsync(_session);
    addTearDown(session!.close);
    await _pump(
      tester,
      CloudFiles(
        session: session,
        record: _record,
        local: const LocalVault(),
        onBack: () {},
        onLock: () {},
        onEdit: () {},
        connected: true,
      ),
    );
    expect(find.text('Mediendaten'), findsOneWidget);
    await _snapshot(tester, 'ordner');
    await tester.tap(find.text('Mediendaten'));
    await tester.pumpAndSettle();
    expect(find.text('Aufnahme.jpg'), findsOneWidget);
    await tester.tap(find.byTooltip('Raster'));
    await tester.pumpAndSettle();
    expect(find.text('Aufnahme.jpg'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'unpassend');
    await tester.pumpAndSettle();
    expect(find.text('Aufnahme.jpg'), findsNothing);
    await tester.enterText(find.byType(TextField), 'Aufnahme');
    await tester.pumpAndSettle();
    expect(find.text('Aufnahme.jpg'), findsOneWidget);
  });

  testWidgets(
    'Files exposes sync, offline uploads, multi-selection and trash',
    (tester) async {
      final session = (await tester.runAsync(_session))!;
      addTearDown(session.close);
      session.tree.apply(
        CloudChange(2, 'trash-fixture', [
          CloudEdit.put(
            const CloudEntry(
              id: _rawId,
              name: 'Rohdaten',
              topicId: 9,
              trashed: true,
            ),
            expected: 1,
          ),
        ]),
      );
      await _pump(
        tester,
        CloudFiles(
          session: session,
          record: _record,
          local: const LocalVault(),
          onBack: () {},
          onLock: () {},
          onEdit: () {},
          connected: false,
        ),
      );
      expect(find.byTooltip('Synchronisieren'), findsOneWidget);
      expect(find.text('Upload vorbereiten'), findsOneWidget);
      expect(find.text('Rohdaten'), findsNothing);
      await tester.longPress(find.text('Mediendaten'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Korrespondenz'));
      await tester.pumpAndSettle();
      expect(find.text('2 ausgewählt'), findsOneWidget);
      expect(find.byTooltip('Kopieren'), findsOneWidget);
      expect(find.byTooltip('Verschieben'), findsOneWidget);
      await tester.tap(find.byTooltip('Auswahl aufheben'));
      await tester.tap(find.byTooltip('Tresoroptionen'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Papierkorb'));
      await tester.pumpAndSettle();
      expect(find.text('Rohdaten'), findsOneWidget);
      expect(find.text('Mediendaten'), findsNothing);
      await tester.tap(find.byTooltip('Optionen für Rohdaten'));
      await tester.pumpAndSettle();
      expect(find.text('Wiederherstellen'), findsOneWidget);
      expect(find.text('Endgültig löschen'), findsOneWidget);
      expect(
        tester
            .widget<PopupMenuItem<dynamic>>(
              find.ancestor(
                of: find.text('Endgültig löschen'),
                matching: find.byWidgetPredicate(
                  (widget) => widget is PopupMenuItem,
                ),
              ),
            )
            .enabled,
        isFalse,
      );
    },
  );

  testWidgets('file actions queue offline and show persistent pending state', (
    tester,
  ) async {
    final directory = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('cloud-files-ui-'),
    ))!;
    final session = (await tester.runAsync(
      () => _session(directory: directory, connected: false),
    ))!;
    addTearDown(() async {
      await session.close();
      await directory.delete(recursive: true);
    });
    await _pump(
      tester,
      CloudFiles(
        session: session,
        record: _record,
        local: const LocalVault(),
        onBack: () {},
        onLock: () {},
        onEdit: () {},
        connected: false,
      ),
    );
    await tester.longPress(find.text('Mediendaten'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Korrespondenz'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('In den Papierkorb'));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(session.pendingCount, 1);
    expect(find.text('Mediendaten'), findsOneWidget);
    expect(
      find.text('Vorgang für die nächste Synchronisierung gespeichert.'),
      findsOneWidget,
    );
    await tester.tap(find.byTooltip('Tresoroptionen'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Wartende Vorgänge'));
    await tester.pumpAndSettle();
    expect(find.text('1 Vorgang wartet auf Synchronisierung.'), findsOneWidget);
  });

  testWidgets('the permanent sync control requests metadata', (tester) async {
    final transport = _FixtureStorage();
    final session = (await tester.runAsync(
      () => _session(transport: transport),
    ))!;
    addTearDown(session.close);
    await _pump(
      tester,
      CloudFiles(
        session: session,
        record: _record,
        local: const LocalVault(),
        onBack: () {},
        onLock: () {},
        onEdit: () {},
        connected: true,
      ),
    );
    expect(transport.metadataCalls, 0);
    await tester.runAsync(() async {
      await tester.tap(find.byTooltip('Synchronisieren'));
      await Future<void>.delayed(Duration.zero);
    });
    await tester.pumpAndSettle();
    expect(transport.metadataCalls, greaterThan(0));
    expect(find.text('Mediendaten'), findsOneWidget);
    expect(
      find.text('Die Dateioperation konnte nicht bestätigt werden.'),
      findsNothing,
    );
  });

  testWidgets(
    'gallery renders grouped sources and editor allows selecting an existing folder',
    (tester) async {
      final session = await tester.runAsync(_session);
      addTearDown(session!.close);
      await _pump(
        tester,
        CloudGalleryPane(
          session: session,
          vault: _record,
          otherVaults: const [],
          selected: 'gallery',
          onSelect: (_) {},
          onVault: (_) {},
        ),
      );
      expect(find.text('3. November 2026'), findsOneWidget);
      expect(find.text('Aufnahme.jpg'), findsOneWidget);
      await _snapshot(tester, 'galerie');
      await tester.tap(find.byTooltip('Neue Galerie'));
      await tester.pumpAndSettle();
      expect(find.text('Quellordner'), findsOneWidget);
      await _snapshot(tester, 'galerie-erstellen');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the gallery tab reveals no gallery content while locked', (
    tester,
  ) async {
    final temporary = await tester.runAsync(
      () => Directory.systemTemp.createTemp('tevelum-gallery-lock-'),
    );
    addTearDown(() => temporary!.delete(recursive: true));
    final telegram = TelegramWorkspace(liveApproved: true);
    addTearDown(telegram.auth.dispose);
    await _pump(
      tester,
      CloudWorkspace(
        local: LocalVault(directory: () async => temporary!),
        telegram: telegram,
        offline: true,
      ),
    );
    await tester.tap(find.text('Galerie').last);
    await tester.pumpAndSettle();
    expect(find.text('Galerie entsperren'), findsOneWidget);
    expect(find.text('Aufnahme.jpg'), findsNothing);
    expect(find.byTooltip('Neue Galerie'), findsNothing);
    await tester.tap(find.text('Einstellungen').last);
    await tester.pumpAndSettle();
    expect(find.text('Telegram-Verbindung'), findsOneWidget);
    expect(find.text('Bisheriger TVL-Tresor'), findsOneWidget);
    expect(find.text('Offline arbeiten'), findsNothing);
    expect(find.text('Speichergruppe auswählen'), findsNothing);
    await _snapshot(tester, 'einstellungen');
  });
}

Future<CloudVaultSession> _session({
  Directory? directory,
  bool connected = true,
  _FixtureStorage? transport,
}) async {
  final sodium = await LocalVault.openSodium();
  final master = TvlVaultCrypto(sodium).createMasterKey();
  final storage = connected ? transport ?? _FixtureStorage() : null;
  final codec = CloudMetadataCodec(
    sodium,
    chatId: _topic.scope.chatId,
    topicId: _topic.topicId,
  );
  try {
    final catalog = directory == null
        ? null
        : CloudCatalog.open(
            '${directory.path}/vault.db',
            sodium: sodium,
            masterKey: master,
            installationId: Uint8List(16),
          );
    final sync = CloudSync(storage, _topic, codec, catalog: catalog);
    final session = CloudVaultSession(
      storage,
      sync,
      codec,
      master,
      ownsCatalog: catalog != null,
    );
    session.tree.apply(
      CloudChange(
        1,
        'fixture',
        [
          CloudEdit.put(
            const CloudEntry(id: _mediaId, name: 'Mediendaten', topicId: 7),
          ),
          CloudEdit.put(
            const CloudEntry(id: _archiveId, name: 'Korrespondenz', topicId: 8),
          ),
          CloudEdit.put(
            const CloudEntry(id: _rawId, name: 'Rohdaten', topicId: 9),
          ),
          CloudEdit.put(
            CloudEntry(
              id: _imageId,
              name: 'Aufnahme.jpg',
              parentId: _mediaId,
              file: (
                topicId: 7,
                manifestMessageId: 200,
                thumbnailMessageId: null,
                size: 331472,
                mimeType: 'image/jpeg',
                addedAt: DateTime.utc(2026, 11, 3, 13),
              ),
            ),
          ),
        ],
        profile: (
          expected: null,
          value: CloudVaultProfile(
            name: _record.name,
            icon: _record.icon,
            color: _record.color,
            galleries: const [
              (
                id: 'gallery',
                name: 'Aufnahmen',
                icon: 3,
                color: 0xffdcff37,
                folderId: _mediaId,
              ),
            ],
          ),
        ),
      ),
    );
    return session;
  } finally {
    master.dispose();
  }
}

Future<void> _pump(WidgetTester tester, Widget child) async {
  tester.view.physicalSize = const Size(393, 852);
  tester.view.devicePixelRatio = 1;
  tester.view.padding = const FakeViewPadding(top: 32, bottom: 14);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPadding);
  await tester.pumpWidget(
    RepaintBoundary(
      key: const ValueKey('capture'),
      child: MaterialApp(
        theme: cloudTheme(),
        debugShowCheckedModeBanner: false,
        home: child is CloudWorkspace
            ? child
            : Scaffold(
                body: CloudBackdrop(
                  child: SafeArea(bottom: false, child: child),
                ),
                bottomNavigationBar: CloudNavigationBar(
                  selection: child is CloudGalleryPane ? 1 : 0,
                  onSelected: (_) {},
                ),
              ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _snapshot(WidgetTester tester, String filename) async {
  if (_capture.isEmpty) return;
  final render = tester.renderObject<RenderRepaintBoundary>(
    find.byKey(const ValueKey('capture')),
  );
  await tester.runAsync(() async {
    final image = await render.toImage();
    try {
      final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
      final directory = await Directory(_capture).create(recursive: true);
      await File.fromUri(
        directory.uri.resolve('$filename.png'),
      ).writeAsBytes(bytes!.buffer.asUint8List());
    } finally {
      image.dispose();
    }
  });
}

final class _FixtureStorage
    implements StorageTransport, CloudMetadataHistory, CloudGroupProvisioning {
  int groupCreates = 0;
  int metadataCalls = 0;

  static const _group = StorageGroup(
    scope: _scope,
    title: 'Privates Forum',
    memberCount: 1,
    autoDelete: Duration.zero,
    canSendDocuments: true,
    canCreateTopics: true,
    canManageTopics: true,
    canDeleteMessages: true,
  );

  @override
  Future<StoragePage<StorageGroup, StorageGroupCursor>> listGroups({
    StorageGroupCursor? cursor,
  }) async => const StoragePage([_group], null);

  @override
  Future<StorageGroup> inspectGroup(StorageScope scope) async => _group;

  @override
  Future<StorageGroup> createStorageGroup(String title) async {
    groupCreates++;
    return _group;
  }

  @override
  Future<StoragePage<StorageDocument, int>> listMetadata(
    StorageTopicRef topic, {
    int? before,
  }) async {
    metadataCalls++;
    return const StoragePage([], null);
  }

  @override
  Future<StoragePage<StorageTopic, StorageTopicCursor>> listTopics(
    StorageScope scope, {
    StorageTopicCursor? cursor,
  }) async => StoragePage([
    for (final (id, name) in const [
      (7, 'Mediendaten'),
      (8, 'Korrespondenz'),
      (9, 'Rohdaten'),
    ])
      StorageTopic(
        ref: (scope: scope, topicId: id),
        name: name,
        isGeneral: false,
        isClosed: false,
        isHidden: false,
        isOwned: true,
      ),
  ], null);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
