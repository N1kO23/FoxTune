@TestOn('vm')
library;

import 'dart:io';

import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_protocol/foxtune_protocol.dart';
import 'package:foxtune_protocol/testing.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:foxtune_tune/simulation.dart';
import 'package:test/test.dart';

void main() {
  final path = ['packages/foxtune_ini', '../foxtune_ini']
      .map((dir) => '$dir/test/fixtures/epicefi_autotune')
      .firstWhere((path) => File('$path.ini').existsSync());
  final ini = File('$path.ini').readAsStringSync();
  final msq = File('$path.msq').readAsStringSync();
  final afr = IniParser().parse(ini);
  final lambda = IniParser(defined: {'LAMBDA'}).parse(ini);

  TuneState load(IniDocument doc, [String? xml]) {
    final tune = TuneState.empty(doc);
    expect(MsqCodec.decode(xml ?? msq, tune).isClean, isTrue);
    tune.markClean();
    return tune;
  }

  ({VeAutotuner? tuner, AutotuneReadiness readiness}) arm(TuneState tune) =>
      VeAutotuner.create(
        tune: tune,
        permission: const WritePermission.granted(),
        settings: const AutotuneSettings(settlingTime: Duration.zero),
      );

  test('native bins and rows survive both MSQ displays, down to one VE step',
      () {
    final tune = load(afr);
    // Independent of the reader and writer agreeing with one another.
    expect(tune.page(1).sublist(0, 8), [232, 3, 184, 11, 20, 0, 68, 0]);
    expect(tune.page(1).sublist(8, 16), [137, 19, 114, 23, 91, 27, 68, 31]);
    expect(tune.page(1).sublist(22, 26), [146, 147, 135, 136]);
    final other = load(lambda, MsqCodec.encode(tune));
    expect(other.page(1), tune.page(1));
    expect(load(afr, MsqCodec.encode(other)).page(1), tune.page(1));
  });

  test('reads a previous FoxTune export with descending bins and rows', () {
    final xml = msq
        .replaceFirst(
            '<versionInfo ', '<versionInfo firmwareInfo="epicEFI test" ')
        .replaceAll('1000 3000', '3000 1000')
        .replaceAll('20 68', '68 20')
        .replaceFirst('50.01 60.02 70.03 80.04', '70.03 80.04 50.01 60.02')
        .replaceFirst('14.6 14.7 13.5 13.6', '13.5 13.6 14.6 14.7');
    expect(load(afr, xml).page(1), load(afr).page(1));
  });

  test('a broken or missing axis cannot reverse the other maps or arm', () {
    for (final bins in ['3000 1000', '0 0']) {
      final tune = load(afr, msq.replaceFirst('1000 3000', bins));
      expect(tune.page(1).sublist(4), load(afr).page(1).sublist(4));
      expect(arm(tune).readiness.reason, contains('ascending axes'));
    }
  });

  test('refuses mismatched firmware, other maps and incomplete definitions',
      () {
    expect(VeAutotuner.supportsDefinition(afr, signature: 'epicEFI other'),
        isFalse);
    for (final broken in [
      ini.replaceAll('veTableTbl', 'idleVeTableTbl'),
      ini.replaceFirst(
          'lambdaLoadBins, afrTableYAxis', 'lambdaLoadBins, veTableYAxis'),
      ini.replaceFirst(
          'afrTableTbl, afrGasolineScale', 'afrTableTbl, lambdaValue'),
      ini.replaceFirst('veValue = scalar', 'other = scalar'),
      ini.replaceFirst('stftCorrection1 = scalar', 'other = scalar'),
      ini.replaceFirst('100, -1', '1, 0'),
      ini.replaceFirst('100 + stftCorrection1', '100'),
      ini.replaceFirst('ltft_correctionEnabled = bits', 'other = bits'),
      ini.replaceFirst('filter = minClt', 'unrelated = minClt'),
    ]) {
      final doc = IniParser().parse(broken);
      expect(VeAutotuner.supportsDefinition(doc), isFalse);
      expect(arm(TuneState.empty(doc)).tuner, isNull);
    }
  });

  test('requires a checked sensor, no applied LTFT and plausible targets', () {
    final tune = load(afr);
    SettingView.of(tune, 'enableAemXSeries')!.setOptionIndex(0);
    expect(arm(tune).readiness.reason, contains('O2 sensor'));
    SettingView.of(tune, 'enableAemXSeries')!.setOptionIndex(1);
    SettingView.of(tune, 'ltft_correctionEnabled')!.setOptionIndex(1);
    expect(arm(tune).readiness.reason, contains('Long-term'));
    final wrongUnits = load(lambda, msq.replaceFirst('units="afr"', ''));
    expect(arm(wrongUnits).readiness.reason, contains('AFR or lambda'));
  });

  for (final doc in [afr, lambda]) {
    final channel = doc.veAnalyze!.measuredChannel;
    test('$channel arms on the simulated ECU and decodes a nonzero trim', () {
      final ecu = FakeRusEfi.fromDefinition(doc);
      TunedEngineSimulation(definition: doc, pages: ecu.pages).seedTune();
      final tune = TuneState.fromPages(doc, ecu.pages);
      expect(arm(tune).readiness.reason, isNull);
      final engine = EngineSimulation();
      final now = engine.conditionsAt(1);
      ecu.writeEngineSample(engine, now);
      final sample = RealtimeDecoder(doc.outputChannels).decode(ecu.realtime);
      final trim = engine.sampleAt(now)['egoCorrection']!;
      expect(trim, greaterThan(100));
      expect(sample['egoCorrectionForVeAnalyze'], closeTo(trim, 0.001));
    });

    // The target load selects 14.7, the VE load selects 80.04.
    final values = <String, double>{
      'RPMValue': 3000,
      'veTableYAxis': 68,
      'afrTableYAxis': 20,
      'veValue': 80.04,
      'VBatt': 13.5,
      'coolant': 85,
      'TPSValue': 30,
      'deltaTps': 0,
      'afrGasolineScale': 14.7,
      'lambdaValue': 1,
      'egoCorrectionForVeAnalyze': 105,
    };

    test('$channel applies trim once and waits for the new running VE', () {
      final tune = load(doc);
      final tuner = arm(tune).tuner!;
      AutotuneOutcome offer() =>
          tuner.offer((name) => values[name], DateTime.utc(2026));
      for (var i = 0; i < 5; i++) {
        expect(offer().ratio, closeTo(1.05, 1e-8));
      }
      expect(tuner.table.valueAt(1, 1), closeTo(81.64, 0.001));
      expect(offer().rejectedBy, VeAutotuner.runningVeFilter);
      expect(tuner.movedCells, 1);
    });

    test('$channel refuses missing filter inputs and invalid trim', () {
      final tune = load(doc);
      final tuner = arm(tune).tuner!;
      for (final missing in values.keys) {
        final sample = Map.of(values)..remove(missing);
        if (missing == 'lambdaValue' || missing == 'afrGasolineScale') {
          if (missing != channel) continue;
        }
        expect(tuner.offer((name) => sample[name], DateTime.utc(2026)).accepted,
            isFalse,
            reason: missing);
      }
      for (final trim in [0.0, -1.0, double.nan, double.infinity]) {
        final sample = {...values, 'egoCorrectionForVeAnalyze': trim};
        expect(tuner.offer((name) => sample[name], DateTime.utc(2026)).accepted,
            isFalse);
      }
      expect(tuner.cells, isEmpty);
      expect(tune.isDirty, isFalse);
    });

    test('$channel replays STFT into a preview and applies only the main cell',
        () {
      final tune = load(doc);
      final lines = [
        'Time\tRPM\tCLT\tTPS\tVBatt\tVE\tVE load\tTarget load\tSTFT\tdTPS\tLambda\tAFR',
        for (var i = 0; i < 12; i++)
          '${i / 10}\t3000\t85\t30\t13.5\t80.04\t68\t20\t5\t0\t1\t14.7',
      ];
      final replay =
          LogReplay.analyse(tune: tune, log: MslLog.parse(lines.join('\n')));
      expect(replay.blockedReason, isNull);
      expect(replay.used, 7);
      expect(replay.changes.keys.single, (row: 1, column: 1));
      expect(replay.changes.values.single, closeTo(5, 1e-8));
      expect(tune.isDirty, isFalse);
      final before = tune.copy();
      expect(LogReplay.applyTo(tune, replay), isTrue);
      expect(tune.page(1).sublist(0, 14), before.page(1).sublist(0, 14));
      expect(tune.page(1).sublist(16), before.page(1).sublist(16));
      expect(LogReplay.applyTo(tune, replay), isFalse);
    });
  }
}
