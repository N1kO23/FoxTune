import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:material_ui/material_ui.dart';

import '../dashboard/gauge_status.dart';
import 'tune_controller.dart';

/// Committing unsaved changes to the ECU.
///
/// Shared by the table editor and the settings screens, because a tuner who
/// has changed a trigger setting and a VE cell expects one Burn button to
/// mean the same thing in both places.
class BurnActions {
  const BurnActions._();

  /// Confirms, then writes, verifies and burns every changed page - and says
  /// so once the ECU has saved them, not before: until then, [StillSaving]
  /// asks to leave it switched on.
  static Future<void> confirmAndBurn(
    BuildContext context,
    WidgetRef ref,
    TuneState tune,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (_) => BurnDialog(pages: tune.dirtyPages.toList()..sort()),
    );
    if (confirmed != true || !context.mounted) return;

    final messenger = ScaffoldMessenger.of(context);
    try {
      final burn = await ref.read(tuneProvider.notifier).commitDirtyPages();
      final saved = await burn.saved;
      if (saved == false || !messenger.mounted) return;
      final burned = 'Burned ${burn.pages.length} page(s) to EEPROM.';
      messenger.showSnackBar(
        saved == true
            ? SnackBar(content: Text(burned))
            : SnackBar(
                content: Text(
                  '$burned This firmware does not say when it has finished '
                  'saving them: leave the ECU switched on for another 15 '
                  'seconds.',
                ),
                duration: const Duration(seconds: 8),
              ),
      );
    } on Object catch (error) {
      messenger.showSnackBar(
        SnackBar(
          backgroundColor: StatusPalette.critical,
          content: Text('$error'),
          duration: const Duration(seconds: 8),
        ),
      );
    }
  }
}

/// Says that the ECU is still saving what was burned, where the number of
/// changed pages stood before.
class StillSaving extends StatelessWidget {
  const StillSaving({super.key, required this.pages});

  /// How many pages it has yet to save.
  final int pages;

  @override
  Widget build(BuildContext context) => Tooltip(
    message:
        'The ECU has accepted the burn, and saves it in the background. '
        'Switched off before it is done, it loses some of the changes. '
        'Some ECUs wait until the engine has stopped.',
    child: Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(Icons.hourglass_top, size: 16, color: StatusPalette.warning),
        const SizedBox(width: 4),
        // On a narrow phone with large text, over two lines.
        Flexible(
          child: Text(
            'Saving $pages page(s): leave the ECU on',
            style: Theme.of(context).textTheme.labelSmall
                ?.copyWith(color: StatusPalette.warning),
          ),
        ),
      ],
    ),
  );
}

/// Confirmation before anything is made permanent.
class BurnDialog extends StatelessWidget {
  const BurnDialog({super.key, required this.pages});

  /// 1-based page numbers about to be written.
  final List<int> pages;

  @override
  Widget build(BuildContext context) => AlertDialog(
    icon: Icon(Icons.warning_amber_rounded, color: StatusPalette.warning),
    title: const Text('Burn changes to the ECU?'),
    content: Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Pages to be written: ${pages.join(", ")}'),
        const SizedBox(height: 12),
        const Text(
          'Each page is written to RAM, verified against the ECU\'s own '
          'CRC, and only burned to EEPROM if it matches. A restore point '
          'is saved before the first write of this session.',
        ),
        const SizedBox(height: 12),
        const Text(
          'Do not burn while the engine is running unless you know the '
          'change is safe.',
        ),
      ],
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(context).pop(false),
        child: const Text('Cancel'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(context).pop(true),
        child: const Text('Burn'),
      ),
    ],
  );
}
