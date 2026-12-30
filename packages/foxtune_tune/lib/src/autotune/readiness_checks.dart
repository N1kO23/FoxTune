/// Reasons a tune must not be autotuned that no filter can catch sample by
/// sample: they are about how the ECU is set up, not what the engine is doing.
///
/// Where a check needs firmware knowledge the definition does not spell out,
/// it is keyed on the setting's name - Speeduino's `egoType`, rusEFI's
/// `afr_*` - so a definition without that setting is simply not checked for
/// it, and one that has it is checked whichever firmware it came from.
library;

import 'package:foxtune_ini/foxtune_ini.dart';

import '../epicefi.dart';
import '../setting_view.dart';
import '../table_view.dart';
import '../tune_state.dart';
import '../value_resolver.dart';

/// epicEFI shares rusEFI's handshake. Only its main VE map, with a separate
/// target load and a percentage trim from bank one, has been checked.
bool hasEpicEfiMainMap(IniDocument definition) {
  final config = definition.veAnalyze;
  if (config == null || config.table != 'veTableTbl') return false;
  final table = definition.tableNamed(config.table);
  final target = definition.tableNamed(config.targetTable);
  if (table?.zBins != 'veTable' ||
      table?.xBins != (constant: 'veRpmBins', channel: 'RPMValue') ||
      table?.yBins != (constant: 'veLoadBins', channel: 'veTableYAxis') ||
      target?.zBins != 'lambdaTable' ||
      target?.xBins != (constant: 'lambdaRpmBins', channel: 'RPMValue') ||
      target?.yBins != (constant: 'lambdaLoadBins', channel: 'afrTableYAxis')) {
    return false;
  }

  final field = definition.constants.findField('lambdaTable')?.field;
  if (field is! IniArrayField) return false;
  final expected = switch (field.units.toLowerCase()) {
    'afr' => ('afrTableTbl', 'afrGasolineScale'),
    'lambda' => ('lambdaTableTbl', 'lambdaValue'),
    _ => null,
  };
  if ((config.targetTable, config.measuredChannel) != expected) return false;

  final outputs = definition.outputChannels;
  final ego = outputs.computedNamed(config.egoCorrectionChannel);
  final trim = outputs.channelNamed('stftCorrection1');
  if (trim is! IniScalarField ||
      trim.scale.literalValue != 100 ||
      trim.translate.literalValue != -1 ||
      ego?.expression.replaceAll(RegExp(r'\s+'), '') != '100+stftCorrection1') {
    return false;
  }
  final filters = {for (final f in config.channelFilters) f.channel};
  return filters.containsAll(
        const ['RPMValue', 'coolant', 'deltaTps', 'VBatt', 'TPSValue'],
      ) &&
      {
        ...filters,
        'veTableYAxis',
        'afrTableYAxis',
        'veValue',
        config.measuredChannel,
      }.every((name) => outputs.channelNamed(name) is IniScalarField) &&
      definition.constants.findField('ltft_correctionEnabled')?.field
          is IniBitsField;
}

/// The first reason [config] must not be autotuned on [tune], or `null`.
String? autotuneSetupProblem({
  required TuneState tune,
  required TuneValueResolver resolver,
  required IniVeAnalyze config,
  required TableView table,
  required TableView target,
}) =>
    _unreadableFilter(config) ??
    _sensorProblem(tune, resolver) ??
    _displayUnitAxes(tune, resolver, [table, target]) ??
    _longTermTrims(tune, resolver) ??
    _epicEfiTables(table, target);

/// Both epicEFI displays store the same bytes. An AFR file read as lambda
/// can saturate the whole table at 255/147, inside the generic sanity check
/// but beyond epicEFI's 0.6 to 1.5 lambda range. Allow for one half step.
String? _epicEfiTables(TableView table, TableView target) {
  if (!isEpicEfi(table.tune.definition.identity.signature)) return null;
  for (final view in [table, target]) {
    // The editor can display descending bins in ascending order. The ECU
    // needs both axes ascending in memory, including after an MSQ import.
    if (view.xReversed ||
        view.yReversed ||
        !view.isXAxisAscending ||
        !view.isYAxisAscending ||
        view.xAt(0) == view.xAt(view.columns - 1) ||
        view.yAt(0) == view.yAt(view.rows - 1)) {
      return 'The epicEFI VE and target tables need ascending axes.';
    }
  }
  final scale = target.zUnits.toLowerCase() == 'afr' ? 14.7 : 1.0;
  final margin = target.zStep / 2;
  for (var row = 0; row < target.rows; row++) {
    for (var column = 0; column < target.columns; column++) {
      final value = target.valueAt(row, column);
      if (value == null ||
          !value.isFinite ||
          value < 0.6 * scale - margin ||
          value > 1.5 * scale + margin) {
        return 'The epicEFI target table has values outside 0.6 to 1.5 '
            'lambda. Check that the tune and definition agree on AFR or '
            'lambda before autotuning.';
      }
    }
  }
  return null;
}

/// Refuses a filter that was declared but could not be read.
///
/// One without an operator or a threshold never rejects anything, so running
/// with it would quietly drop a guard the definition asked for.
String? _unreadableFilter(IniVeAnalyze config) {
  for (final filter in config.channelFilters) {
    if (filter.channel.isEmpty ||
        filter.operator == null ||
        filter.value?.isFinite != true) {
      return 'The definition\'s "${filter.displayLabel}" filter could not be '
          'read, so it would never reject a sample. Autotuning stays off '
          'rather than run without it.';
    }
  }
  return null;
}

/// Refuses a sensor that cannot measure how far off target the mixture is.
///
/// A narrowband reports only rich or lean of stoichiometric, but the ECU still
/// publishes it on the same channel as a wideband. Tuning on it would produce
/// a table that is confidently wrong everywhere the engine is not meant to run
/// at stoich - which is everywhere that matters.
String? _sensorProblem(TuneState tune, TuneValueResolver resolver) {
  SettingView? setting(String name) =>
      SettingView.of(tune, name, resolver: resolver);

  // Speeduino says which kind of sensor it has.
  final egoType = setting('egoType');
  if (egoType != null && egoType.isEnumerated) {
    final label = egoType.optionLabel;
    if (label == null || label.toLowerCase().contains('wide')) return null;
    return 'The O2 sensor is set to "$label". Autotuning needs a wideband: a '
        'narrowband only reports rich or lean of stoichiometric, so its '
        'readings cannot say how far off a target the mixture is.';
  }

  // rusEFI does not: "Narrow Band" is one of its presets for the analog
  // input's calibration, not a type. A CAN wideband bypasses that input.
  if (_isOn(setting('enableAemXSeries'))) return null;

  final input = setting('afr_hwChannel');
  final v1 = setting('afr_v1')?.value;
  final afr1 = setting('afr_value1')?.value;
  final v2 = setting('afr_v2')?.value;
  final afr2 = setting('afr_value2')?.value;
  if (input == null ||
      v1 == null ||
      afr1 == null ||
      v2 == null ||
      afr2 == null) {
    if (isEpicEfi(tune.definition.identity.signature)) {
      return 'The epicEFI definition does not provide enough information '
          'to check the O2 sensor.';
    }
    // A definition that does not describe the sensor cannot be checked, and
    // refusing on that basis would block firmware this simply knows less
    // about.
    return null;
  }

  if (isEpicEfi(tune.definition.identity.signature) &&
      (input.optionLabel == null ||
          input.optionLabel == 'INVALID' ||
          ![v1, v2, afr1, afr2].every((v) => v.isFinite))) {
    return 'The epicEFI analog O2 input or its calibration is invalid.';
  }
  if (input.optionLabel?.toUpperCase() == 'NONE') {
    return 'No O2 sensor input is set up - neither a CAN wideband nor an '
        'analog input - so there is no mixture reading to tune against.';
  }

  if ((v2 - v1).abs() < 1e-3) {
    return 'The O2 sensor calibration gives the same voltage for both of its '
        'points, so it cannot be read.';
  }

  // Every wideband controller's output rises with AFR, by two or three AFR a
  // volt across 0-5 V. The Narrow Band preset falls - 15 at 0.1 V, 14 at
  // 0.9 V - because a narrowband's voltage rises as the mixture goes rich.
  final slope = (afr2 - afr1) / (v2 - v1);
  final points = '${_n(afr1)} AFR at ${_n(v1)} V, ${_n(afr2)} AFR at '
      '${_n(v2)} V';
  if (slope <= 0) {
    return 'The O2 sensor is calibrated as a narrowband ($points). Autotuning '
        'needs a wideband: a narrowband only reports rich or lean of '
        'stoichiometric, so its readings cannot say how far off a target the '
        'mixture is.';
  }
  if (slope < 1) {
    return 'The O2 sensor calibration ($points) spans too little for a '
        'wideband. Check it matches the controller before autotuning.';
  }
  return null;
}

/// Refuses a load axis shown in different units from its live reading.
///
/// rusEFI shows MAP bins in psi when its display is set to Imperial, while
/// the channel that says where the engine is on the axis stays in kPa. Every
/// reading would then be credited to cells far from where the engine was.
/// Detected from the definition rather than assumed: an axis whose scale
/// depends on `useMetricOnInterface`, and differs between its settings.
String? _displayUnitAxes(
  TuneState tune,
  TuneValueResolver resolver,
  List<TableView> tables,
) {
  const switchName = 'useMetricOnInterface';
  final located = tune.locate(switchName);
  final field = located?.field;
  if (field is! IniBitsField) return null;
  final metric = field.options.indexOf('Metric');
  if (metric < 0) return null;

  double? metricResolve(String name) =>
      name == switchName ? metric.toDouble() : resolver.resolve(name);

  for (final view in tables) {
    for (final axis in [view.xField, view.yField]) {
      for (final value in [axis.scale, axis.translate]) {
        if (value is! IniExpression) continue;
        final compiled = CompiledExpression.tryCompile(value.source);
        if (compiled == null || !compiled.references.contains(switchName)) {
          continue;
        }
        final shown = compiled.evaluate(resolver.resolve);
        final inMetric = compiled.evaluate(metricResolve);
        if (shown != inMetric) {
          final label = _dialogLabel(tune.definition, switchName);
          return 'An axis of "${view.table.title}" is shown in Imperial '
              'units while the ECU reports where the engine is on it in '
              'metric, so readings would be credited to the wrong cells. Set '
              '"$label" to Metric to autotune.';
        }
      }
    }
  }
  return null;
}

/// Refuses while long-term fuel trims are applied on top of the VE table.
///
/// The closed-loop trim autotuning reads does not include them, so the VE
/// table would be tuned to absorb them - and be wrong by that much, most
/// likely lean, as soon as they are reset.
String? _longTermTrims(TuneState tune, TuneValueResolver resolver) {
  const name = 'ltft_correctionEnabled';
  final setting = SettingView.of(tune, name, resolver: resolver);
  if (isEpicEfi(tune.definition.identity.signature) &&
      setting?.optionIndex == null) {
    return 'The epicEFI long-term fuel trim setting cannot be read.';
  }
  if (!_isOn(setting)) return null;
  return 'Long-term fuel trims are applied on top of the VE table, and '
      'autotuning cannot see them. Turn off '
      '"${_dialogLabel(tune.definition, name)}" to autotune.';
}

/// Whether [setting], an on/off bit, is on. One the definition lacks is not.
///
/// Read from the bit rather than its label, which is "yes" in rusEFI's
/// definition and "true" in epicEFI's.
bool _isOn(SettingView? setting) => (setting?.optionIndex ?? 0) != 0;

/// What the definition's settings screens call [constant].
String _dialogLabel(IniDocument definition, String constant) {
  for (final dialog in definition.dialogs) {
    for (final item in dialog.items) {
      if (item is IniDialogField &&
          item.constant == constant &&
          item.label.trim().isNotEmpty) {
        return item.label.trim();
      }
    }
  }
  return constant;
}

String _n(double value) =>
    value.toStringAsFixed(2).replaceFirst(RegExp(r'\.?0+$'), '');
