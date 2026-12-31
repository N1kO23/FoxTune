import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foxtune_app/src/branding/brand_theme.dart';
import 'package:foxtune_app/src/dashboard/dashboard_controller.dart';
import 'package:foxtune_app/src/tune/cursor_readout.dart';
import 'package:foxtune_app/src/tune/table_editor_screen.dart';
import 'package:foxtune_app/src/tune/table_grid.dart';
import 'package:foxtune_app/src/tune/tune_controller.dart';
import 'package:foxtune_app/src/tune/unsaved_burn.dart';
import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_protocol/foxtune_protocol.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:material_ui/material_ui.dart';

/// Supplies a ready-made tune instead of reading one from an ECU.
class _FakeTuneController extends TuneController {
  _FakeTuneController(this._tune);

  final TuneState _tune;

  @override
  Future<TuneState?> build() async => _tune;
}

/// Exercises the whole editor screen.
///
/// The grid alone was already covered, which is exactly why a layout fault in
/// the surrounding chrome could blank the entire screen unnoticed: a broken
/// child of the screen's Column takes the grid down with it.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late IniDocument doc;
  late TuneState tune;
  late String source;

  setUpAll(() async {
    source = await rootBundle.loadString('assets/speeduino.ini');
    doc = IniParser(defined: {'CELSIUS'}).parse(source);
  });

  setUp(() {
    tune = TuneState.empty(doc);
    // Give the VE table recognisable values so a rendered grid is obvious.
    final ve = TableView.of(tune, doc.tableNamed('veTable1Tbl')!)!;
    for (var r = 0; r < 16; r++) {
      for (var c = 0; c < 16; c++) {
        ve.setValueAt(r, c, (40 + r + c).toDouble());
      }
    }
    // Realistic axis bins. Without them every operating point maps to the
    // same cell, because the nearest-bin search has nothing to distinguish.
    final rpmBins = tune.locate('rpmBins')!;
    final loadBins = tune.locate('fuelLoadBins')!;
    for (var i = 0; i < 16; i++) {
      // rpmBins scales by 100, so raw 5..80 spans 500..8000 rpm.
      tune.writeRaw(rpmBins.page, rpmBins.field, 5 + i * 5, i);
      tune.writeRaw(loadBins.page, loadBins.field, 20 + i * 5, i);
    }
    tune.markClean();
  });

  /// A realtime sample placing the engine at [rpm] and [load].
  RealtimeSnapshot sampleAt({required int rpm, required int load}) {
    final channels = doc.outputChannels;
    final block = Uint8List(channels.blockSize!);
    final view = ByteData.sublistView(block);
    view.setUint16(channels.channelNamed('rpm')!.offset!, rpm, Endian.little);
    view.setInt16(
      channels.channelNamed('fuelLoad')!.offset!,
      load,
      Endian.little,
    );
    return RealtimeDecoder(
      channels,
      // fuelLoad scales by an expression that depends on this constant.
      constantResolver: (name) => name == 'algorithm' ? 0 : null,
    ).decode(block);
  }

  Future<void> pumpEditor(
    WidgetTester tester, {
    WritePermission permission = const WritePermission.granted(),
    Size size = const Size(1400, 1000),
    RealtimeSnapshot? live,
    Set<int> unsaved = const {},
  }) async {
    await tester.binding.setSurfaceSize(size);
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          tuneProvider.overrideWith(() => _FakeTuneController(tune)),
          writePermissionProvider.overrideWithValue(permission),
          realtimeMonitorProvider.overrideWithValue(null),
          realtimeProvider.overrideWith(
            (ref) => live == null
                ? const Stream<RealtimeSnapshot>.empty()
                : Stream<RealtimeSnapshot>.value(live),
          ),
          unsavedBurnProvider.overrideWithBuild((ref, _) => unsaved),
        ],
        child: MaterialApp(
          theme: brandTheme(Brightness.light),
          home: const Scaffold(body: TableEditorScreen()),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('renders the table grid without a layout fault', (tester) async {
    await pumpEditor(tester);

    // The regression this guards: a ParentDataWidget misuse in the edit bar
    // failed the whole Column's layout, leaving the grid blank in release
    // builds where the assertion is compiled out.
    expect(tester.takeException(), isNull);
    expect(find.byType(TableGrid), findsOneWidget);
  });

  testWidgets('shows real cell values from the tune', (tester) async {
    await pumpEditor(tester);

    // Row 0 column 0 was set to 40.
    expect(find.text('40'), findsWidgets);
    expect(find.text('70'), findsWidgets);
  });

  testWidgets('shows the table picker and edit actions', (tester) async {
    await pumpEditor(tester);

    expect(find.text('VE Table'), findsWidgets);
    expect(find.text('Write mode'), findsOneWidget);
    expect(find.text('Interpolate'), findsOneWidget);
    expect(find.text('Smooth'), findsOneWidget);
  });

  testWidgets('lays out at phone width without overflowing', (tester) async {
    await pumpEditor(tester, size: const Size(420, 900));
    // Guards the second fault found here: the table dropdown sized itself to
    // its widest title and overflowed the toolbar in portrait.
    expect(tester.takeException(), isNull);
    expect(find.byType(TableGrid), findsOneWidget);
  });

  testWidgets('says that the ECU is still saving, on a phone too', (
    tester,
  ) async {
    await pumpEditor(tester, size: const Size(390, 844), unsaved: {2, 5});
    final saving = find.text('Saving 2 page(s): leave the ECU on');
    expect(saving, findsOneWidget);

    // And no longer than that.
    ProviderScope.containerOf(tester.element(find.byType(TableEditorScreen)))
        .read(unsavedBurnProvider.notifier)
        .clear();
    await tester.pump();
    expect(saving, findsNothing);
  });

  testWidgets('can leave an unresolved table at phone width', (tester) async {
    final withBrokenTable = source.replaceFirst('[TableEditor]', '''
[TableEditor]
  table = brokenTable, brokenMap, "Unresolved example", 1
    xBins = missingX
    yBins = missingY
    zBins = missingZ
''');
    tune = TuneState.empty(
      IniParser(defined: {'CELSIUS'}).parse(withBrokenTable),
    );
    await pumpEditor(tester, size: const Size(420, 900));

    final picker = find.byType(DropdownButton<String>);
    expect(
      find.text('Table "Unresolved example" could not be resolved.'),
      findsOneWidget,
    );
    await tester.tap(picker);
    await tester.pumpAndSettle();
    await tester.tap(find.text('VE Table').last);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.byType(TableGrid), findsOneWidget);
  });

  testWidgets('edit actions are disabled when writing is refused', (
    tester,
  ) async {
    await pumpEditor(
      tester,
      permission: const WritePermission.refused('Write mode is off.'),
    );

    expect(tester.takeException(), isNull);
    final interpolate = tester.widget<OutlinedButton>(
      find.ancestor(
        of: find.text('Interpolate'),
        matching: find.byType(OutlinedButton),
      ),
    );
    expect(
      interpolate.onPressed,
      isNull,
      reason: 'read-only must not offer a working edit action',
    );
  });

  group('set value action', () {
    testWidgets('writes one typed value across the selection', (tester) async {
      await pumpEditor(tester);

      // Select by position rather than by text: cell values and axis bins
      // overlap in this table, so a text finder is ambiguous.
      final origin = tester.getTopLeft(find.byType(TableGrid));
      Offset at(int row, int column) =>
          origin +
          gridPointFor(
            row: row.toDouble(),
            column: column.toDouble(),
            rows: 16,
          );

      await tester.tapAt(at(0, 0));
      await tester.pump();
      await tester.longPressAt(at(0, 2));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Set…'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsOneWidget);

      await tester.enterText(find.byType(TextField), '77');
      await tester.tap(find.widgetWithText(FilledButton, 'Set'));
      await tester.pumpAndSettle();

      final ve = TableView.of(tune, doc.tableNamed('veTable1Tbl')!)!;
      expect(ve.valueAt(0, 0), 77);
      expect(ve.valueAt(0, 2), 77);
      expect(ve.valueAt(0, 1), 77);
      expect(tune.isDirty, isTrue);
    });

    testWidgets('is unavailable when writing is refused', (tester) async {
      await pumpEditor(
        tester,
        permission: const WritePermission.refused('Write mode is off.'),
      );

      final button = tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('Set…'),
          matching: find.byType(OutlinedButton),
        ),
      );
      expect(button.onPressed, isNull);
    });
  });

  group('per-table file menu', () {
    testWidgets('offers export and import for the open table', (tester) async {
      await pumpEditor(tester);

      await tester.tap(find.byIcon(Icons.folder_outlined));
      await tester.pumpAndSettle();

      expect(find.text('Export this table'), findsOneWidget);
      expect(find.text('Import into this table'), findsOneWidget);
      // The whole-tune actions stay alongside them.
      expect(find.text('Save tune as .msq'), findsOneWidget);
    });
  });

  group('live cell indicator', () {
    testWidgets('says so when there is no live data', (tester) async {
      await pumpEditor(tester);

      expect(find.byType(CursorReadout), findsOneWidget);
      expect(find.textContaining('No live position'), findsOneWidget);
    });

    testWidgets('reports the operating point once data arrives', (
      tester,
    ) async {
      await pumpEditor(tester, live: sampleAt(rpm: 3000, load: 60));

      // This is the regression that mattered: the VE table's load axis scales
      // by an expression, so before the decoder could resolve those the cursor
      // could never be placed at all.
      expect(find.textContaining('Operating at'), findsOneWidget);
      expect(find.textContaining('No live position'), findsNothing);
      expect(find.textContaining('cell R'), findsOneWidget);
    });

    testWidgets('places the cursor at the bins matching the engine', (
      tester,
    ) async {
      // Axis bins are 500..8000 rpm in 500 steps and 40..190 kPa in 10 steps,
      // so 6000 rpm / 90 kPa lands on a cell that can be named exactly. An
      // assertion on the precise cell catches an off-by-one or a transposed
      // axis, which "the cell changed" would not.
      await pumpEditor(tester, live: sampleAt(rpm: 6000, load: 90));

      expect(find.textContaining('6000'), findsWidgets);
      expect(find.text('   cell R6 C12'), findsOneWidget);
    });

    testWidgets('readout does not overflow at phone width', (tester) async {
      await pumpEditor(
        tester,
        size: const Size(420, 900),
        live: sampleAt(rpm: 6000, load: 90),
      );
      expect(tester.takeException(), isNull);
    });
  });
}
