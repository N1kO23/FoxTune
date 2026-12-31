@TestOn('vm')
library;

import 'dart:io';

import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:test/test.dart';
import 'package:xml/xml.dart';

const _source = '''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 64
page = 1
  aScalar = scalar, U08, 0,  "S",  0.1, 0.0, 0.0, 25.5, 1
  aSigned = scalar, S08, 1,  "deg", 1.0, -40.0, -40.0, 70.0, 0
  mode    = bits,   U08, 2, [0:1], "TPS", "MAP", "IMAP", "OTHER"
  flag    = bits,   U08, 2, [2:2], "Off", "On"
  aList   = array,  U08, 3, [4],   "%", 1.0, 0.0, 0.0, 255.0, 0
  aTable  = array,  U08, 8, [3x3], "%", 1.0, 0.0, 0.0, 255.0, 0
  aWide   = array,  U08, 17, [4x2], "%", 1.0, 0.0, 0.0, 255.0, 0
''';

IniDocument get definition => IniParser().parse(_source);

TuneState populated() {
  final tune = TuneState.empty(definition);
  void write(String name, int value, [int index = 0]) {
    final f = tune.locate(name)!;
    tune.writeRaw(f.page, f.field, value, index);
  }

  write('aScalar', 123); // 12.3 s
  write('aSigned', 62); // 22 deg after translate -40
  // mode = MAP (1), flag = On (1) -> byte 2 = 0b101 = 5
  write('mode', 5);
  for (var i = 0; i < 4; i++) {
    write('aList', 10 * (i + 1), i);
  }
  for (var i = 0; i < 9; i++) {
    write('aTable', i + 1, i);
  }
  for (var i = 0; i < 8; i++) {
    write('aWide', 11 * (i + 1), i);
  }
  tune.markClean();
  return tune;
}

void main() {
  group('encode', () {
    late XmlDocument doc;

    setUpAll(() => doc = XmlDocument.parse(MsqCodec.encode(populated())));

    test('writes the expected document shape', () {
      expect(doc.rootElement.name.local, 'msq');
      expect(doc.rootElement.getAttribute('xmlns'), MsqCodec.namespace);
      expect(doc.findAllElements('bibliography'), hasLength(1));
      expect(doc.findAllElements('versionInfo'), hasLength(1));
    });

    test('records the signature so a mismatch can be caught on load', () {
      final version = doc.findAllElements('versionInfo').single;
      expect(version.getAttribute('signature'), 'speeduino 202504-dev');
      expect(version.getAttribute('nPages'), '1');
      expect(version.getAttribute('fileFormat'), MsqCodec.fileFormat);
    });

    test('writes the page with its number and size', () {
      final page = doc
          .findAllElements('page')
          .firstWhere((p) => p.getAttribute('number') != null);
      expect(page.getAttribute('number'), '1');
      expect(page.getAttribute('size'), '64');
    });

    XmlElement constant(String name) => doc
        .findAllElements('constant')
        .firstWhere((e) => e.getAttribute('name') == name);

    test('writes scalars in engineering units to the declared precision', () {
      expect(constant('aScalar').innerText.trim(), '12.3');
      expect(constant('aScalar').getAttribute('units'), 'S');
      expect(constant('aScalar').getAttribute('digits'), '1');
    });

    test('applies translate to signed values', () {
      expect(constant('aSigned').innerText.trim(), '22');
    });

    test('writes bits as their quoted option label', () {
      expect(constant('mode').innerText.trim(), '"MAP"');
      expect(constant('flag').innerText.trim(), '"On"');
    });

    /// The lines of [element]'s text, split into values.
    List<List<String>> linesOf(XmlElement element) => [
          for (final line in element.innerText.trim().split('\n'))
            line.trim().split(RegExp(r'\s+')),
        ];

    test('writes a 1D array one value per row, first stored first', () {
      final list = constant('aList');
      expect(list.getAttribute('cols'), '1');
      expect(list.getAttribute('rows'), '4');
      expect(linesOf(list), [
        ['10'],
        ['20'],
        ['30'],
        ['40'],
      ]);
    });

    test('writes a 2D table in the order the ECU stores it', () {
      final table = constant('aTable');
      expect(table.getAttribute('cols'), '3');
      expect(table.getAttribute('rows'), '3');
      expect(linesOf(table), [
        ['1', '2', '3'],
        ['4', '5', '6'],
        ['7', '8', '9'],
      ]);
    });

    test('takes the first dimension as the columns, as TunerStudio does', () {
      // rusEFI's injector dead times are [8x2], and TunerStudio writes them
      // as cols="8" rows="2".
      final wide = constant('aWide');
      expect(wide.getAttribute('cols'), '4');
      expect(wide.getAttribute('rows'), '2');
      expect(linesOf(wide), [
        ['11', '22', '33', '44'],
        ['55', '66', '77', '88'],
      ]);
    });
  });

  group('round trip', () {
    test('restores every value exactly', () {
      final original = populated();
      final xml = MsqCodec.encode(original);

      final restored = TuneState.empty(definition);
      final result = MsqCodec.decode(xml, restored);

      expect(result.applied, greaterThan(0));
      expect(result.skipped, isEmpty);
      expect(result.unknown, isEmpty);
      expect(restored.page(1), original.page(1),
          reason: 'a round trip must be byte-identical');
    });

    test('survives a second round trip unchanged', () {
      final original = populated();
      final once = TuneState.empty(definition);
      MsqCodec.decode(MsqCodec.encode(original), once);
      final twice = TuneState.empty(definition);
      MsqCodec.decode(MsqCodec.encode(once), twice);

      expect(twice.page(1), once.page(1));
    });

    test('preserves neighbouring bits packed into the same byte', () {
      // mode and flag share byte 2; loading one must not clear the other.
      final original = populated();
      final restored = TuneState.empty(definition);
      MsqCodec.decode(MsqCodec.encode(original), restored);

      expect(restored.page(1)[2], original.page(1)[2]);
    });

    test('marks the tune dirty, since it now differs from the ECU', () {
      final restored = TuneState.empty(definition);
      MsqCodec.decode(MsqCodec.encode(populated()), restored);
      expect(restored.isDirty, isTrue);
    });
  });

  group('decode safety', () {
    test('refuses a tune for a different firmware', () {
      // Loading it would put values at the wrong offsets.
      final xml = MsqCodec.encode(populated())
          .replaceAll('speeduino 202504-dev', 'speeduino 202207');
      expect(() => MsqCodec.decode(xml, TuneState.empty(definition)),
          throwsA(isA<MsqException>()));
    });

    test('can be told to load a mismatched tune anyway', () {
      final xml = MsqCodec.encode(populated())
          .replaceAll('speeduino 202504-dev', 'speeduino 202207');
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(xml, tune, requireSignatureMatch: false);
      expect(result.signature, 'speeduino 202207');
      expect(result.applied, greaterThan(0));
    });

    test('rejects a file with no signature when matching is required', () {
      final xml = MsqCodec.encode(populated())
          .replaceAll('signature="speeduino 202504-dev"', '');
      expect(() => MsqCodec.decode(xml, TuneState.empty(definition)),
          throwsA(isA<MsqException>()));
    });

    test('reports names the definition does not declare', () {
      final xml = MsqCodec.encode(populated()).replaceFirst(
          '<constant digits="1" name="aScalar"',
          '<constant digits="1" name="notAThing"');
      final result = MsqCodec.decode(xml, TuneState.empty(definition));
      expect(result.unknown, contains('notAThing'));
      expect(result.isClean, isFalse);
    });

    test('rejects a non-XML document', () {
      expect(() => MsqCodec.decode('not xml', TuneState.empty(definition)),
          throwsA(isA<MsqException>()));
    });

    test('rejects XML that is not an msq', () {
      expect(
        () => MsqCodec.decode('<other/>', TuneState.empty(definition)),
        throwsA(isA<MsqException>()),
      );
    });

    test('skips an array whose length does not match the definition', () {
      // A wrong-length table means the firmware layout differs; writing what
      // arrived would scatter values across the page.
      final xml = MsqCodec.encode(populated())
          .replaceFirst(RegExp(r'7 8 9 *\n'), '7 8 9 10\n');
      final result = MsqCodec.decode(xml, TuneState.empty(definition));
      expect(result.skipped, contains('aTable'));
    });
  });

  group('array order', () {
    // A round trip cannot catch a wrong order: reversing the rows on the way
    // out and again on the way in restores every byte. Nor can a TableView,
    // which shows an axis ascending however it is stored. So these compare the
    // page itself with files laid out by TunerStudio and by FoxTune 0.3.2.
    final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 32
page = 1
  veTable  = array, U08, 0,  [4x2], "%",   1.0,   0.0,   0.0,   255.0, 0
  rpmBins  = array, U08, 8,  [4],   "RPM", 100.0, 0.0,   100.0, 25500.0, 0
  loadBins = array, U08, 12, [2],   "kPa", 2.0,   0.0,   0.0,   510.0, 0
  wueBins  = array, U08, 14, [3],   "C",   1.0,   -40.0, -40.0, 215.0, 0
  wueRates = array, U08, 17, [3],   "%",   1.0,   0.0,   0.0,   255.0, 0
  pins     = array, U08, 20, [4],   "",    1.0,   0.0,   0.0,   255.0, 0
[TableEditor]
  table = veTbl, veMap, "VE", 1
    xBins = rpmBins, rpm
    yBins = loadBins, map
    zBins = veTable
[CurveEditor]
  curve = wueCurve, "Warmup"
    columnLabel = "Coolant", "WUE"
    xAxis = -40, 120, 4
    yAxis = 0, 255, 4
    xBins = wueBins, coolant
    yBins = wueRates
''');

    /// The page as an ECU holds it: both axes rising, the lowest load's row
    /// first.
    const page = [
      ...[40, 45, 50, 55], // VE at 20 kPa
      ...[60, 70, 80, 90], // VE at 100 kPa
      ...[5, 15, 30, 60], // 500 to 6000 rpm
      ...[10, 50], // 20 and 100 kPa
      ...[0, 60, 110], // -40, 20 and 70 C
      ...[180, 130, 100],
      ...[3, 0, 9, 1],
    ];

    String msq(String author, String constants) =>
        '''<?xml version="1.0" encoding="ISO-8859-1"?>
<msq xmlns="http://www.msefi.com/:msq">
<bibliography author="$author" tuneComment="" writeDate=""/>
<versionInfo fileFormat="5.0" nPages="1" signature="speeduino 202504-dev"/>
<page number="0" size="32">
$constants
</page>
</msq>''';

    /// [page] as TunerStudio saves it.
    final fromTunerStudio = msq('TunerStudio MS Ultra', '''
<constant cols="4" digits="0" name="veTable" rows="2" units="%">
         40.0 45.0 50.0 55.0
         60.0 70.0 80.0 90.0
      </constant>
<constant cols="1" digits="0" name="rpmBins" rows="4" units="RPM">
         500.0
         1500.0
         3000.0
         6000.0
      </constant>
<constant cols="1" digits="0" name="loadBins" rows="2" units="kPa">
         20.0
         100.0
      </constant>
<constant cols="1" digits="0" name="wueBins" rows="3" units="C">
         -40.0
         20.0
         70.0
      </constant>
<constant cols="1" digits="0" name="wueRates" rows="3" units="%">
         180.0
         130.0
         100.0
      </constant>
<constant cols="1" digits="0" name="pins" rows="4">
         3.0
         0.0
         9.0
         1.0
      </constant>''');

    /// [page] as FoxTune 0.3.2 saved it: rows in reverse, and the table's
    /// taken as 4 of 2.
    final fromOldFoxTune = msq('FoxTune', '''
<constant cols="2" digits="0" name="veTable" rows="4" units="%">
        80 90
        60 70
        50 55
        40 45
      </constant>
<constant cols="1" digits="0" name="rpmBins" rows="4" units="RPM">
        6000
        3000
        1500
        500
      </constant>
<constant cols="1" digits="0" name="loadBins" rows="2" units="kPa">
        100
        20
      </constant>
<constant cols="1" digits="0" name="wueBins" rows="3" units="C">
        70
        20
        -40
      </constant>
<constant cols="1" digits="0" name="wueRates" rows="3" units="%">
        100
        130
        180
      </constant>
<constant cols="1" digits="0" name="pins" rows="4">
        1
        9
        0
        3
      </constant>''');

    List<int> stored(TuneState tune) => tune.page(1).sublist(0, page.length);

    TuneState holding(List<int> bytes) {
      final tune = TuneState.empty(definition);
      for (final field in definition.constants.pages.single.fields) {
        field as IniArrayField;
        for (var i = 0; i < field.length; i++) {
          tune.writeRaw(1, field, bytes[field.offset! + i], i);
        }
      }
      return tune;
    }

    test('a TunerStudio tune lands on the page as the ECU stores it', () {
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(fromTunerStudio, tune);
      expect(result.isClean, isTrue);
      expect(stored(tune), page);
      expect(result.turnedRound, isEmpty);
    });

    test('a saved tune lists every value where TunerStudio would', () {
      Map<String, Object> arrays(String xml) => {
            for (final e in XmlDocument.parse(xml).findAllElements('constant'))
              e.getAttribute('name')!: (
                cols: e.getAttribute('cols'),
                rows: e.getAttribute('rows'),
                lines: [
                  for (final line in e.innerText.trim().split('\n'))
                    line.trim().split(' ').map(double.parse).join(' '),
                ].join('\n'),
              ),
          };
      expect(arrays(MsqCodec.encode(holding(page))), arrays(fromTunerStudio));
    });

    test('a file FoxTune 0.3.2 saved is turned round', () {
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(fromOldFoxTune, tune);
      expect(result.isClean, isTrue);
      expect(stored(tune), page);
      expect(result.turnedRound, hasLength(6));
    });

    test('each table goes by its own axes, whatever the others do', () {
      // An ECU can hold both kinds. Somebody whose tune FoxTune 0.3.2 burned in
      // reverse may have put the VE table right by hand and left the rest, or
      // the file it came from may not have had every table.
      const ve = [40, 45, 50, 55, 60, 70, 80, 90];
      const veReversed = [80, 90, 60, 70, 50, 55, 40, 45];
      const warmupReversed = [110, 60, 0, 100, 130, 180];
      for (final (bytes, wanted, turned) in [
        (
          [...veReversed, 60, 30, 15, 5, 50, 10, ...page.sublist(14, 20)] +
              [1, 9, 0, 3],
          page,
          ['veTable', 'rpmBins', 'loadBins', 'pins'],
        ),
        (
          [...page.sublist(0, 14), ...warmupReversed, ...page.sublist(20)],
          page,
          ['wueBins', 'wueRates'],
        ),
        (
          // A real tune's axis ends 5400, 5300, 5200 rpm: there is a use for
          // bins past the limiter, but not for all of them. It still rises.
          [...veReversed, 58, 59, 30, 5, 50, 10] + page.sublist(14),
          [...ve, 5, 30, 59, 58, 10, 50] + page.sublist(14),
          ['veTable', 'rpmBins', 'loadBins', 'pins'],
        ),
      ]) {
        final tune = TuneState.empty(definition);
        final result = MsqCodec.decode(MsqCodec.encode(holding(bytes)), tune);
        expect(stored(tune).sublist(0, 20), wanted.sublist(0, 20),
            reason: 'turning $turned');
        expect(result.turnedRound, turned);
      }
    });

    test('leftovers in a table nobody uses are not taken for one in reverse',
        () {
      // Real tunes have them: one axis of a table falls, or a curve's that
      // starts high and stays at nothing. Neither came from FoxTune.
      for (final leftovers in [
        [...page.sublist(0, 8), 166, 163, 161, 159, ...page.sublist(12)],
        [...page.sublist(0, 14), 100, 40, 40, ...page.sublist(17)],
      ]) {
        final tune = TuneState.empty(definition);
        final result =
            MsqCodec.decode(MsqCodec.encode(holding(leftovers)), tune);
        expect(result.turnedRound, isEmpty);
        expect(stored(tune), leftovers);
      }
    });

    test('two names for the same bytes go the same way', () {
      // Speeduino gives its mixture targets as AFR and again as lambda, and
      // only one of them is the table's. By itself, the other would go the way
      // the curves do.
      final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 17
page = 1
  stoich      = scalar, U08, 0, ":1", 0.1, 0.0, 0.0, 25.5, 1
  lambdaTable = array, U08, 1,          [2x2], "Lambda", { 0.1 / stoich }, 0.0, 0.0, 2.0,  3
  afrTable    = array, U08, lastOffset, [2x2], "AFR",    0.1,              0.0, 7.0, 25.5, 1
  rpmBins     = array, U08, 5,  [2], "RPM", 100.0, 0.0, 100.0, 25500.0, 0
  loadBins    = array, U08, 7,  [2], "kPa", 2.0,   0.0, 0.0,   510.0,   0
  wueBins     = array, U08, 9,  [2], "C",   1.0, -40.0, -40.0, 215.0,   0
  aseBins     = array, U08, 11, [2], "C",   1.0, -40.0, -40.0, 215.0,   0
  dwellBins   = array, U08, 13, [2], "V",   0.1,   0.0, 0.0,   25.5,    1
  fanBins     = array, U08, 15, [2], "C",   1.0, -40.0, -40.0, 215.0,   0
[TableEditor]
  table = afrTbl, afrMap, "AFR", 1
    xBins = rpmBins, rpm
    yBins = loadBins, map
    zBins = afrTable
[CurveEditor]
  curve = wueCurve, "Warmup"
    xBins = wueBins, coolant
    yBins = wueBins
  curve = aseCurve, "After start"
    xBins = aseBins, coolant
    yBins = aseBins
  curve = dwellCurve, "Dwell"
    xBins = dwellBins, batteryVoltage
    yBins = dwellBins
  curve = fanCurve, "Fan"
    xBins = fanBins, coolant
    yBins = fanBins
''');
      List<int> bytes({required bool curvesFall}) => [
            147, // stoich
            ...[147, 140, 130, 125], // targets, lowest load first
            ...[10, 60],
            ...[10, 50],
            for (var i = 0; i < 4; i++) ...curvesFall ? [90, 20] : [20, 90],
          ];
      final onEcu = TuneState.empty(definition)
        ..setPage(1, bytes(curvesFall: true));
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(MsqCodec.encode(onEcu), tune);
      expect(tune.page(1), bytes(curvesFall: false));
      expect(
          result.turnedRound, ['wueBins', 'aseBins', 'dwellBins', 'fanBins']);
    });

    test('a tune with no axes to go by is taken as it stands', () {
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(
        msq(
            'FoxTune',
            '<constant cols="1" name="pins" rows="4">'
                '9 5 2 1</constant>'),
        tune,
      );
      expect(result.turnedRound, isEmpty);
      expect(stored(tune).sublist(20), [9, 5, 2, 1]);
    });

    test('an ECU holding its rows in reverse is put right by a save and a load',
        () {
      // What burning a TunerStudio tune from FoxTune 0.3.2 left behind.
      final reversed = holding(const [
        ...[80, 90, 60, 70, 50, 55, 40, 45],
        ...[60, 30, 15, 5],
        ...[50, 10],
        ...[110, 60, 0],
        ...[100, 130, 180],
        ...[1, 9, 0, 3],
      ]);
      final tune = TuneState.empty(definition);
      final result = MsqCodec.decode(MsqCodec.encode(reversed), tune);
      expect(result.turnedRound, hasLength(6));
      expect(stored(tune), page);
    });
  });

  group('decimals', () {
    // A definition says how many to show, which can be fewer than a value has.
    final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 32
page = 1
  asLambda = bits,   U08, 0, [0:0], "AFR", "Lambda"
  halves   = scalar, U08, 1, "%", 0.5, 0.0, 0.0, 100.0, 0
  shown    = scalar, U08, 2, "s", 0.1, 0.0, 0.0, 25.5, 2
  filter   = scalar, F32, 4, "", 1.0, 0.0, 0.0, 100.0, 0
  targets  = array,  U08, 8, [3], "", { asLambda ? 1/147 : 1/10 }, 0, 0, 25, { asLambda ? 2 : 1 }
''');

    TuneState holding(Map<String, List<num>> raw) {
      final tune = TuneState.empty(definition);
      raw.forEach((name, values) {
        final at = tune.locate(name)!;
        for (final (i, value) in values.indexed) {
          tune.writeRaw(at.page, at.field, value, i);
        }
      });
      return tune;
    }

    List<String> written(TuneState tune, String name) =>
        XmlDocument.parse(MsqCodec.encode(tune))
            .findAllElements('constant')
            .firstWhere((e) => e.getAttribute('name') == name)
            .innerText
            .trim()
            .split(RegExp(r'\s+'));

    test('are written as far as the value needs them', () {
      final tune = holding({
        'halves': [105],
        'shown': [123],
        'filter': [0.01],
        'targets': [147, 130, 125],
      });
      expect(written(tune, 'halves'), ['52.5']);
      expect(written(tune, 'filter'), ['0.01']);
      // Digits given as a formula read as none.
      expect(written(tune, 'targets'), ['14.7', '13', '12.5']);
      expect(written(tune, 'shown'), ['12.30'],
          reason: 'never fewer than the definition shows');

      tune.writeBits(1, tune.locate('asLambda')!.field as IniBitsField, 1);
      expect(written(tune, 'targets'), ['1', '0.8844', '0.8503']);
    });

    test('declared by mistake neither stop a save nor a display', () {
      // As in epicEFI's definitions of March to August 2026.
      final tune = TuneState.empty(IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 8
page = 1
  canId = scalar, U16, 0, "", 1,, 0, 0, 65535, 0
'''));
      final at = tune.locate('canId')!;
      tune.writeRaw(at.page, at.field, 1536);
      expect(written(tune, 'canId'), ['1536']);
      expect(SettingView.of(tune, 'canId')!.displayText, '1536');
    });

    test('are enough to load every value back as it was', () {
      for (final asLambda in [0, 1]) {
        for (var raw = 0; raw < 256; raw++) {
          final tune = holding({
            'asLambda': [asLambda],
            'halves': [raw],
            'shown': [raw],
            'filter': [raw / 7],
            'targets': [raw, 255 - raw, raw ~/ 2],
          });
          final restored = TuneState.empty(definition);
          MsqCodec.decode(MsqCodec.encode(tune), restored);
          expect(restored.page(1), tune.page(1), reason: 'raw $raw');
        }
      }
    });
  });

  group('against the real definition', () {
    late IniDocument real;

    setUpAll(() {
      final candidates = [
        File('packages/foxtune_ini/test/fixtures/speeduino.ini'),
        File('../foxtune_ini/test/fixtures/speeduino.ini'),
      ];
      final fixture = candidates.firstWhere((f) => f.existsSync());
      real = IniParser(defined: {'CELSIUS'}).parse(fixture.readAsStringSync());
    });

    test('round-trips a full 15-page Speeduino tune', () {
      final original = TuneState.empty(real);
      // Put recognisable data in the VE table and spark table.
      final ve = TableView.of(original, real.tableNamed('veTable1Tbl')!)!;
      final spark = TableView.of(original, real.tableNamed('sparkTbl')!)!;
      for (var r = 0; r < 16; r++) {
        for (var c = 0; c < 16; c++) {
          ve.setValueAt(r, c, (40 + r * 2 + c).toDouble());
          spark.setValueAt(r, c, (-10 + r + c).toDouble());
        }
      }

      final xml = MsqCodec.encode(original);
      final restored = TuneState.empty(real);
      final result = MsqCodec.decode(xml, restored);

      expect(result.unknown, isEmpty);
      final restoredVe =
          TableView.of(restored, real.tableNamed('veTable1Tbl')!)!;
      expect(restoredVe.valueAt(0, 0), ve.valueAt(0, 0));
      expect(restoredVe.valueAt(15, 15), ve.valueAt(15, 15));
      expect(restoredVe.toGrid(), ve.toGrid());

      final restoredSpark =
          TableView.of(restored, real.tableNamed('sparkTbl')!)!;
      expect(restoredSpark.toGrid(), spark.toGrid());
    });

    test('a TunerStudio tune stores its axes rising, as the ECU needs them',
        () {
      // Speeduino looks a cell up on the assumption that they do; with them
      // falling it reads the same corner of the table at every speed and load.
      List<num> spread(num low, num high) =>
          [for (var i = 0; i < 16; i++) low + (high - low) * i ~/ 15];
      final rpm = spread(500, 8000);
      final load = spread(20, 200).map((v) => v ~/ 2 * 2).toList();
      String array(String name, int cols, List<num> values) =>
          '<constant cols="$cols" digits="0" name="$name" rows="16">'
          '${values.map((v) => '${v.toDouble()} ').join()}</constant>';

      final tune = TuneState.empty(real);
      final result = MsqCodec.decode('''
<msq xmlns="http://www.msefi.com/:msq">
<versionInfo fileFormat="5.0" signature="${real.identity.signature}"/>
<page number="1">
${array('veTable', 16, [for (var i = 0; i < 256; i++) i])}
${array('rpmBins', 1, rpm)}
${array('fuelLoadBins', 1, load)}
</page>
</msq>''', tune);

      expect(result.applied, 3);
      final page = tune.locate('veTable')!.page;
      expect(tune.page(page).sublist(0, 288), [
        for (var i = 0; i < 256; i++) i,
        for (final v in rpm) v ~/ 100,
        for (final v in load) v ~/ 2,
      ]);
    });

    test('produces a document TunerStudio would recognise', () {
      final xml = MsqCodec.encode(TuneState.empty(real));
      final doc = XmlDocument.parse(xml);

      expect(doc.rootElement.name.local, 'msq');
      expect(doc.findAllElements('page').length, greaterThanOrEqualTo(15));
      expect(
          doc.findAllElements('versionInfo').single.getAttribute('signature'),
          startsWith('speeduino '));
    });
  });

  test('an option called INVALID is neither saved nor loaded', () {
    // Speeduino lists the inputs of its programmable outputs as numbers and
    // again as options, where an unused one, 255, is among many INVALID ones.
    final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 8
page = 1
  inputs = array, U08, 0, [2], "", 1.0, 0.0, 0.0, 255.0, 0
  input0 = bits,  U08, 0, [0:2], "seconds", "INVALID", "RPM", "INVALID", "INVALID", "INVALID", "INVALID", "INVALID"
  input1 = bits,  U08, 1, [0:2], "seconds", "INVALID", "RPM", "INVALID", "INVALID", "INVALID", "INVALID", "INVALID"
''');
    final tune = TuneState.empty(definition);
    final inputs = tune.locate('inputs')!;
    tune.writeRaw(inputs.page, inputs.field, 2, 0);
    tune.writeRaw(inputs.page, inputs.field, 7, 1);

    final saved = MsqCodec.encode(tune);
    expect(saved, contains('<constant name="input0">"RPM"</constant>'));
    expect(saved, isNot(contains('INVALID')), reason: 'as TunerStudio does');

    // FoxTune up to 0.3.2 did save the label, which every such value shares.
    final old = saved.replaceFirst(
        '</constant>\n</page>',
        '</constant>\n'
            '<constant name="input1">"INVALID"</constant>\n</page>');
    expect(old, contains('INVALID'));
    for (final xml in [saved, old]) {
      final restored = TuneState.empty(definition);
      expect(MsqCodec.decode(xml, restored).isClean, isTrue);
      expect(restored.page(1).sublist(0, 2), [2, 7]);
    }
  });

  test('an option the definition numbers is stored and saved as that number',
      () {
    // rusEFI's SENT inputs. By their place in the list, the second would be
    // stored as pin 1 and no file from TunerStudio would match any of them.
    final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 8
page = 1
  pin = bits, U16, 0, [0:8], 0="NONE",79="C6 CAM 2 / HALL2",80="C7 HALL3"
''');
    final tune = TuneState.empty(definition);
    final pin = SettingView.of(tune, 'pin')!;
    pin.setOptionIndex(pin.options.indexOf('C6 CAM 2 / HALL2'));
    expect(tune.page(1).first, 79);
    expect(pin.isSelectable(1), isFalse);

    final xml = MsqCodec.encode(tune);
    expect(xml, contains('<constant name="pin">"C6 CAM 2 / HALL2"</constant>'));
    final restored = TuneState.empty(definition);
    expect(MsqCodec.decode(xml, restored).isClean, isTrue);
    expect(restored.page(1).first, 79);
  });

  test('of two names for the same bytes, the one no setting scales counts', () {
    // Speeduino's mixture targets are there as lambda and again as AFR. In a
    // real tune the lambda copy had been worked out for another fuel, and said
    // 1.5 for a target of 14.7 AFR: taken for the target, that is 22 to 1.
    // rusEFI gives the scale of its AFR copy as a formula, but a constant one.
    for (final afrScale in ['0.1', '{1/10}']) {
      final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 16
page = 1
  stoich      = scalar, U08, 0, ":1", 0.1, 0.0, 0.0, 25.5, 1
  lambdaTable = array, U08, 1,          [2x2], "Lambda", { 0.1 / stoich }, 0.0, 0.0, 2.0,  3
  afrTable    = array, U08, lastOffset, [2x2], "AFR",    $afrScale,        0.0, 7.0, 25.5, 1
''');
      const stoich = '<constant name="stoich">14.7</constant>';
      const lambda = '<constant cols="2" name="lambdaTable" rows="2">'
          '1.5 1.5 1.5 1.5</constant>';
      const afr = '<constant cols="2" name="afrTable" rows="2">'
          '14.7 14.7 14.7 14.7</constant>';
      for (final constants in [
        [stoich, lambda, afr],
        [afr, lambda, stoich],
      ]) {
        final tune = TuneState.empty(definition);
        final result = MsqCodec.decode(
          '<msq><versionInfo signature="speeduino 202504-dev"/>'
          '<page>${constants.join()}</page></msq>',
          tune,
        );
        expect(tune.page(1).sublist(0, 5), [147, 147, 147, 147, 147],
            reason: 'scale $afrScale, $constants');
        expect(result.applied, 3);
      }
    }
  });

  test('a value is scaled by the file\'s own settings, wherever they are', () {
    // TunerStudio lists settings first. rusEFI's own tools sort by name, which
    // puts the temperatures ahead of the setting that says what they are in.
    final definition = IniParser().parse('''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 16
page = 1
  useMetric = bits,   U08, 0, [0:0], "Imperial", "Metric"
  cltBins   = array,  S16, 2, [3], "", { useMetric ? 1 : 1.8 }, { useMetric ? 0 : 17.77777 }, -40, 250, 0
''');
    const setting = '<constant name="useMetric">"Metric"</constant>';
    const bins = '<constant cols="1" name="cltBins" rows="3">'
        '-30.0 20.0 90.0</constant>';

    for (final constants in ['$setting$bins', '$bins$setting']) {
      final tune = TuneState.empty(definition);
      MsqCodec.decode(
        '<msq><versionInfo signature="speeduino 202504-dev"/>'
        '<page>$constants</page></msq>',
        tune,
      );
      final at = tune.locate('cltBins')!;
      expect(
        [for (var i = 0; i < 3; i++) tune.readRaw(at.page, at.field, i)],
        [-30, 20, 90],
        reason: constants,
      );
    }
  });

  group('temperatures saved in the other scale', () {
    const source = '''
[MegaTune]
signature = "speeduino 202504-dev"
[Constants]
endianness = little
nPages     = 1
pageSize   = 16
page = 1
  minClt  = scalar, U08, 0,  "C",   1.0, -40.0, -40.0, 215.0, 0
  cltBins = array,  U08, 1, [4], "C", 1.0, -40.0, -40.0, 215.0, 0
  advance = scalar, U08, 5,  "deg", 1.0,   0.0,   0.0,  60.0, 0
''';
    final celsius = IniParser().parse(source);

    String msq(String constants) =>
        '''<?xml version="1.0" encoding="ISO-8859-1"?>
<msq xmlns="http://www.msefi.com/:msq">
<versionInfo fileFormat="5.0" signature="speeduino 202504-dev"/>
<page number="0">
$constants
</page>
</msq>''';

    /// [name]'s [count] values, lowest first. Each is a byte, offset by
    /// [translate] - every temperature here by 40, so it can go below zero.
    List<num> valuesOf(
      TuneState tune,
      String name,
      int count, {
      num translate = -40,
    }) {
      final located = tune.locate(name)!;
      return [
        for (var i = 0; i < count; i++)
          tune.readRaw(located.page, located.field, i)! + translate,
      ]..sort();
    }

    test('are converted on the way in, and said to be', () {
      final tune = TuneState.empty(celsius);
      final result = MsqCodec.decode(
        msq('''
<constant digits="0" name="minClt" units="F">140</constant>
<constant cols="1" digits="0" name="cltBins" rows="4" units="&#176;F">
  32 50 68 212
</constant>
<constant digits="0" name="advance" units="deg">20</constant>'''),
        tune,
      );

      expect(result.applied, 3);
      expect(result.converted, ['minClt', 'cltBins']);
      expect(result.isClean, isTrue);
      expect(valuesOf(tune, 'minClt', 1), [60]);
      expect(valuesOf(tune, 'cltBins', 4), [0, 10, 20, 100]);
      // Degrees of timing are no temperature.
      expect(valuesOf(tune, 'advance', 1, translate: 0), [20]);
    });

    test('in the same scale are left as they are', () {
      final tune = TuneState.empty(celsius);
      final result = MsqCodec.decode(
        msq('<constant digits="0" name="minClt" units="C">60</constant>'),
        tune,
      );
      expect(result.converted, isEmpty);
      expect(valuesOf(tune, 'minClt', 1), [60]);
    });

    test('with no units said are taken as they stand', () {
      final tune = TuneState.empty(celsius);
      final result = MsqCodec.decode(
        msq('<constant digits="0" name="minClt">60</constant>'),
        tune,
      );
      expect(result.converted, isEmpty);
      expect(valuesOf(tune, 'minClt', 1), [60]);
    });
  });
}
