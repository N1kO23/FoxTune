/// Parser for `[VeAnalyze]`, the definition's description of VE autotuning.
///
/// Stateful in the same way the section is: a `veAnalyzeMap` line opens the
/// description and the `filter` lines after it belong to it.
library;

import 'model/analyze.dart';
import 'tokenizer.dart';

/// Builds an [IniVeAnalyze] from `[VeAnalyze]` lines.
class AnalyzeCollector {
  String? _table;
  String _targetTable = '';
  String _measuredChannel = '';
  String _egoChannel = '';
  String? _activeCondition;
  List<String> _lambdaTargetTables = const [];
  final List<IniAnalyzeFilter> _filters = [];
  bool _complete = false;

  /// The parsed section, or `null` when the file declares none.
  IniVeAnalyze? get result {
    final table = _table;
    if (table == null || table.isEmpty) return null;
    return IniVeAnalyze(
      table: table,
      targetTable: _targetTable,
      measuredChannel: _measuredChannel,
      egoCorrectionChannel: _egoChannel,
      activeCondition: _activeCondition,
      lambdaTargetTables: List.unmodifiable(_lambdaTargetTables),
      filters: List.unmodifiable(_filters),
    );
  }

  /// Feeds one `key = value` line.
  void add(String key, String value) {
    if (_complete) return;
    switch (key) {
      case 'veAnalyzeMap':
        // The first declaration counts. The `#if LAMBDA` branch not in use is
        // already gone, so any that follow name other tables a tuner could
        // pick: epicEFI lists its main VE table, then its switched, MAF and
        // idle ones.
        if (_table?.isNotEmpty ?? false) {
          // A run of adjacent declarations can share one trailing block.
          // Once the first map has its own block, later filters and targets
          // belong to other maps, even when their names are the same.
          _complete = _filters.isNotEmpty || _lambdaTargetTables.isNotEmpty;
          return;
        }
        final tokens = splitTopLevel(value);
        _table = tokens.isNotEmpty ? unquote(tokens[0]) : null;
        _targetTable = tokens.length > 1 ? unquote(tokens[1]) : '';
        _measuredChannel = tokens.length > 2 ? unquote(tokens[2]) : '';
        _egoChannel = tokens.length > 3 ? unquote(tokens[3]) : '';
        _activeCondition = tokens.length > 4 && isBraceGroup(tokens[4])
            ? braceContents(tokens[4])
            : null;

      case 'lambdaTargetTables':
        _lambdaTargetTables = [
          for (final token in splitTopLevel(value))
            if (unquote(token).isNotEmpty) unquote(token),
        ];

      case 'filter':
        final filter = parseFilter(value);
        if (filter != null) _filters.add(filter);
    }
  }

  /// Parses `id[, "Label", channel, op, value[, value2], flag]`.
  ///
  /// The trailing arguments are read by shape rather than by position: the
  /// shipped definition writes both a six- and a seven-argument form, with
  /// `[VeAnalyze]` leaving an empty slot where `[WueAnalyze]` leaves none.
  /// Counting from the left would read the boolean as a threshold on half the
  /// lines in the file.
  static IniAnalyzeFilter? parseFilter(String value) {
    var tokens = splitTopLevel(value);
    if (tokens.isEmpty) return null;

    // rusEFI's definition runs the channel and the operator together on some
    // lines - `deltaTps		>		, 50` - with no comma between them. Read as
    // written, the threshold lands where the operator belongs and the filter
    // never rejects anything, so the pair is split back apart.
    if (tokens.length > 3 && IniFilterOperator.tryParse(tokens[3]) == null) {
      final joined = _channelAndOperator.firstMatch(unquote(tokens[2]).trim());
      if (joined != null) {
        tokens = [
          tokens[0],
          tokens[1],
          joined.group(1)!,
          joined.group(2)!,
          ...tokens.skip(3),
        ];
      }
    }

    final id = unquote(tokens.first);
    if (id.isEmpty) return null;

    // A standard filter is a bare name; the host builds it from the table's
    // own axes and the sensor's plausible range.
    if (tokens.length == 1) {
      return IniAnalyzeFilter(id: id, label: '');
    }

    final label = tokens.length > 1 ? unquote(tokens[1]) : '';
    final channel = tokens.length > 2 ? unquote(tokens[2]) : '';
    final operator =
        tokens.length > 3 ? IniFilterOperator.tryParse(tokens[3]) : null;

    var flag = false;
    final numbers = <double>[];
    for (final token in tokens.skip(4)) {
      final text = unquote(token).trim().toLowerCase();
      if (text.isEmpty) continue;
      if (text == 'true' || text == 'false') {
        flag = text == 'true';
        continue;
      }
      final parsed = double.tryParse(text);
      if (parsed != null) numbers.add(parsed);
    }

    return IniAnalyzeFilter(
      id: id,
      label: label,
      channel: channel,
      operator: operator,
      value: numbers.isNotEmpty ? numbers[0] : null,
      value2: numbers.length > 1 ? numbers[1] : null,
      flag: flag,
    );
  }

  /// A channel name followed by an operator, e.g. `deltaTps   >`.
  static final _channelAndOperator = RegExp(r'^([A-Za-z_]\w*)\s*([<>=&])$');
}
