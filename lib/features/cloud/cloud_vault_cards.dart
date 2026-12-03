import 'package:flutter/material.dart';

import '../../services/cloud_vault_store.dart';
import 'cloud_style.dart';

class CloudVaultCards extends StatelessWidget {
  const CloudVaultCards({
    super.key,
    required this.records,
    required this.unlocked,
    required this.onOpen,
    required this.onFaceId,
    required this.onAdd,
    required this.onSettings,
    required this.onRefresh,
    this.onQuickAccess,
    this.onGroup,
    this.notice,
    this.busy = false,
  });

  final List<CloudVaultRecord> records;
  final Set<String> unlocked;
  final ValueChanged<CloudVaultRecord> onOpen;
  final ValueChanged<CloudVaultRecord> onFaceId;
  final ValueChanged<CloudVaultRecord>? onQuickAccess;
  final ValueChanged<CloudVaultRecord>? onGroup;
  final VoidCallback onAdd;
  final VoidCallback onSettings;
  final Future<void> Function() onRefresh;
  final String? notice;
  final bool busy;

  @override
  Widget build(BuildContext context) => RefreshIndicator(
    onRefresh: onRefresh,
    child: ListView(
      physics: const AlwaysScrollableScrollPhysics(),
      padding: const EdgeInsets.fromLTRB(14, 18, 14, 24),
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const CloudBrand(),
              const SizedBox(height: 18),
              Row(
                children: [
                  const Expanded(
                    child: Text(
                      'Tresore',
                      style: TextStyle(
                        fontSize: 36,
                        fontWeight: FontWeight.w800,
                      ),
                    ),
                  ),
                  IconButton.outlined(
                    tooltip: 'Einstellungen',
                    onPressed: onSettings,
                    icon: const Icon(Icons.settings_outlined),
                  ),
                ],
              ),
              const Text(
                'Deine verschlüsselten Cloud-Speicher',
                style: TextStyle(fontSize: 16, color: cloudMuted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 24),
        if (busy) const LinearProgressIndicator(),
        if (notice != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: Semantics(liveRegion: true, child: Text(notice!)),
          ),
        for (final record in records)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: _VaultCard(
              record: record,
              unlocked: unlocked.contains(record.id),
              onOpen: busy ? null : () => onOpen(record),
              onFaceId: busy ? null : () => onFaceId(record),
              onGroup: onGroup == null || busy ? null : () => onGroup!(record),
              onQuickAccess: onQuickAccess == null || busy
                  ? null
                  : () => onQuickAccess!(record),
            ),
          ),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: CustomPaint(
            painter: const _DashedBorder(),
            child: TextButton.icon(
              onPressed: busy ? null : onAdd,
              icon: const Icon(Icons.add, size: 26),
              label: const Text(
                'Tresor hinzufügen',
                style: TextStyle(fontWeight: FontWeight.w700, fontSize: 16),
              ),
              style: const ButtonStyle(
                minimumSize: WidgetStatePropertyAll(Size.fromHeight(57)),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}

class _VaultCard extends StatelessWidget {
  const _VaultCard({
    required this.record,
    required this.unlocked,
    required this.onOpen,
    required this.onFaceId,
    required this.onQuickAccess,
    required this.onGroup,
  });

  final CloudVaultRecord record;
  final bool unlocked;
  final VoidCallback? onOpen;
  final VoidCallback? onFaceId;
  final VoidCallback? onQuickAccess;
  final VoidCallback? onGroup;

  @override
  Widget build(BuildContext context) {
    final color = Color(record.color);
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: cloudLine),
        gradient: RadialGradient(
          center: const Alignment(-1, -1),
          radius: 0.67,
          colors: [color.withValues(alpha: 0.29), const Color(0xff09090a)],
        ),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          children: [
            InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: unlocked ? onOpen : null,
              child: Row(
                children: [
                  CloudGlyph(cloudIcon(record.icon), color),
                  const SizedBox(width: 15),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          record.name,
                          style: const TextStyle(
                            fontSize: 23,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Row(
                          children: [
                            Icon(
                              unlocked
                                  ? Icons.lock_open_outlined
                                  : Icons.lock_outline,
                              size: 17,
                              color: cloudMuted,
                            ),
                            const SizedBox(width: 6),
                            Text(
                              unlocked ? 'Entsperrt' : 'Gesperrt',
                              style: const TextStyle(color: cloudMuted),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                  if (onQuickAccess != null || onGroup != null)
                    PopupMenuButton<String>(
                      tooltip: 'Tresoroptionen',
                      icon: const Icon(Icons.more_horiz),
                      onSelected: (value) =>
                          (value == 'group' ? onGroup : onQuickAccess)?.call(),
                      itemBuilder: (_) => [
                        if (onGroup != null)
                          const PopupMenuItem(
                            value: 'group',
                            child: Text('Zugeordnete Telegram-Gruppe'),
                          ),
                        if (onQuickAccess != null)
                          PopupMenuItem(
                            value: 'biometric',
                            child: Text(
                              record.quickAccess
                                  ? 'Face ID entfernen'
                                  : 'Face ID einrichten',
                            ),
                          ),
                      ],
                    ),
                ],
              ),
            ),
            const SizedBox(height: 13),
            if (unlocked)
              SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: onOpen,
                  icon: const Icon(Icons.folder_open_rounded),
                  label: const Text('Öffnen'),
                ),
              )
            else
              Row(
                children: [
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: onOpen,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: Colors.white,
                        backgroundColor: cloudPanel,
                      ),
                      icon: const Icon(Icons.key_outlined, size: 21),
                      label: const Text('Passwort'),
                    ),
                  ),
                  const SizedBox(width: 9),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: onFaceId,
                      style: FilledButton.styleFrom(
                        backgroundColor: color,
                        foregroundColor: cloudInk(color),
                      ),
                      icon: const Icon(
                        Icons.face_retouching_natural_outlined,
                        size: 21,
                      ),
                      label: const Text('Face ID'),
                    ),
                  ),
                ],
              ),
          ],
        ),
      ),
    );
  }
}

class _DashedBorder extends CustomPainter {
  const _DashedBorder();

  @override
  void paint(Canvas canvas, Size size) {
    final outline = Path()
      ..addRRect(
        RRect.fromRectAndRadius(
          (Offset.zero & size).deflate(0.6),
          const Radius.circular(18),
        ),
      );
    final paint = Paint()
      ..color = cloudAccent.withValues(alpha: 0.46)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    for (final perimeter in outline.computeMetrics()) {
      for (var distance = 0.0; distance < perimeter.length; distance += 8) {
        canvas.drawPath(perimeter.extractPath(distance, distance + 5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedBorder oldDelegate) => false;
}
