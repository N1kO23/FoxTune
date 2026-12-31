import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foxtune_app/src/tune/burn_actions.dart';
import 'package:foxtune_app/src/tune/tune_controller.dart';
import 'package:foxtune_app/src/tune/unsaved_burn.dart';
import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:material_ui/material_ui.dart';

/// Burns two pages, which the ECU has saved when the test says so.
class _BurnedTune extends TuneController {
  _BurnedTune(this._tune, this._saved);

  final TuneState _tune;
  final Future<bool?> _saved;

  @override
  Future<TuneState?> build() async => _tune;

  @override
  Future<Burn> commitDirtyPages() async =>
      Burn(pages: const {2, 5}, saved: _saved);
}

void main() {
  /// Burns, up to where the ECU has accepted the pages.
  Future<Completer<bool?>> burn(WidgetTester tester) async {
    final saved = Completer<bool?>();
    final tune = TuneState.empty(
      IniParser().parse('''
[Constants]
nPages   = 1
pageSize = 8
'''),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          tuneProvider.overrideWith(() => _BurnedTune(tune, saved.future)),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: Consumer(
              builder: (context, ref, _) => TextButton(
                onPressed: () => BurnActions.confirmAndBurn(context, ref, tune),
                child: const Text('Burn to ECU'),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Burn to ECU'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Burn'));
    await tester.pumpAndSettle();
    return saved;
  }

  testWidgets('says the pages are burned once the ECU has saved them', (
    tester,
  ) async {
    final saved = await burn(tester);
    // However long that takes.
    await tester.pump(const Duration(minutes: 1));
    expect(find.byType(SnackBar), findsNothing);

    saved.complete(true);
    await tester.pumpAndSettle();
    expect(find.text('Burned 2 page(s) to EEPROM.'), findsOneWidget);
  });

  testWidgets('says so when the ECU cannot tell', (tester) async {
    final saved = await burn(tester);

    saved.complete(null);
    await tester.pumpAndSettle();
    expect(
      find.textContaining('does not say when it has finished'),
      findsOneWidget,
    );
  });

  testWidgets('does not call them burned if it never heard', (tester) async {
    final saved = await burn(tester);

    saved.complete(false);
    await tester.pumpAndSettle();
    expect(find.byType(SnackBar), findsNothing);
  });
}
