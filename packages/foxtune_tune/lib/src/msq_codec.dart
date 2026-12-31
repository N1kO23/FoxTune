import 'dart:typed_data';

import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:xml/xml.dart';

import 'temperature_scale.dart';
import 'tune_state.dart';
import 'value_resolver.dart';

/// What happened while reading a `.msq`.
class MsqImportResult {
  const MsqImportResult({
    required this.signature,
    required this.applied,
    required this.skipped,
    required this.unknown,
    this.converted = const [],
    this.turnedRound = const [],
  });

  /// Signature declared by the file, if any.
  final String? signature;

  /// Constants that were written into the tune.
  final int applied;

  /// Constants this version could not convert, by name.
  ///
  /// Reported rather than silently ignored: a value that did not load is a
  /// setting the user thinks they have and does not.
  final List<String> skipped;

  /// Names in the file that the loaded definition does not declare.
  ///
  /// Usually a tune from a different firmware version.
  final List<String> unknown;

  /// Temperatures saved in the other scale from the one the loaded definition
  /// reads, converted on the way in, by name.
  ///
  /// A tune saved in Fahrenheit holds 212 where a Celsius definition means
  /// 100. Written as they stand, those values would be wrong by a factor and
  /// an offset - and nothing would say so, since both are in range. The file
  /// says which scale each value is in, so converting is not a guess.
  final List<String> converted;

  /// Arrays the file held with their rows in reverse, turned round on the way
  /// in, by name.
  ///
  /// FoxTune up to 0.3.2 saved an ECU's tune that way, and left an ECU holding
  /// a TunerStudio tune that way. Read as they stand, they would give tables
  /// and curves axes that run downwards, which no ECU can use.
  final List<String> turnedRound;

  bool get isClean => skipped.isEmpty && unknown.isEmpty;

  @override
  String toString() => 'MsqImportResult(applied: $applied, '
      'skipped: ${skipped.length}, unknown: ${unknown.length})';
}

/// Thrown when a `.msq` cannot be applied to the loaded tune.
class MsqException implements Exception {
  MsqException(this.message);

  final String message;

  @override
  String toString() => 'MsqException: $message';
}

/// Reads and writes TunerStudio `.msq` tune files.
///
/// The format is XML holding values in **engineering units**, not raw bytes:
/// a bits field is stored as its option label (`"Even fire"`), a scalar as a
/// decimal, and an array as whitespace-separated values laid out in rows.
/// Conversion therefore runs through the same scaling the editor uses,
/// including expression-based scales.
///
/// Arrays are written in the order the ECU stores them, as TunerStudio writes
/// them: `[16x8]` is 8 rows of 16, and the first row is the first 16 values on
/// the page. Reading is the same copy the other way, so neither has to know
/// which way an axis runs.
///
/// FoxTune up to 0.3.2 reversed the rows both ways. A file it saved from an
/// ECU still loads: its axes run downwards, which gives it away - see
/// [MsqImportResult.turnedRound].
abstract final class MsqCodec {
  /// Namespace TunerStudio writes on the root element.
  static const String namespace = 'http://www.msefi.com/:msq';

  /// File format version FoxTune writes.
  static const String fileFormat = '5.0';

  /// What a definition calls the values a setting has no option for.
  ///
  /// Many values share it, so it does not say which one a setting holds, and
  /// taking the first would change it. TunerStudio leaves nearly all such
  /// settings out of a file. FoxTune up to 0.3.2 did not, so the label is
  /// ignored in one.
  static const String _noOption = 'INVALID';

  /// Serialises [tune] as a `.msq` document.
  ///
  /// Written by hand rather than through an XML pretty-printer: the row layout
  /// inside a table's text is meaningful to anyone reading the file, and a
  /// pretty-printer collapses it onto one line.
  static String encode(
    TuneState tune, {
    String author = 'FoxTune',
    String tuneComment = '',
    DateTime? writeDate,
  }) {
    final definition = tune.definition;
    final resolver = TuneValueResolver(tune);
    final signature = definition.identity.signature ?? '';
    final out = StringBuffer()
      ..writeln('<?xml version="1.0" encoding="ISO-8859-1"?>')
      ..writeln('<msq xmlns="$namespace">')
      ..writeln('<bibliography author="${_attr(author)}" '
          'tuneComment="${_attr(tuneComment)}" '
          'writeDate="${_attr((writeDate ?? DateTime.now()).toString())}"/>')
      ..writeln('<versionInfo fileFormat="$fileFormat" '
          'firmwareInfo="${_attr(signature)}" '
          'nPages="${definition.constants.pageCount}" '
          'signature="${_attr(signature)}"/>');

    // PcVariables live in a page element with no number, matching TunerStudio.
    out.writeln('<page>');
    out.writeln('</page>');

    for (final page in definition.constants.pages) {
      final size = definition.constants.pageSizes[page.number - 1];
      out.writeln('<page number="${page.number}" size="$size">');
      for (final field in page.fields) {
        _writeField(out, 'constant', field, page.number, tune, resolver);
      }
      out.writeln('</page>');
    }

    out.writeln('</msq>');
    return out.toString();
  }

  static void _writeField(
    StringBuffer out,
    String elementName,
    IniField field,
    int page,
    TuneState tune,
    TuneValueResolver resolver,
  ) {
    switch (field) {
      case IniBitsField():
        final value = tune.readBits(page, field);
        if (value == null) return;
        final label = field.labelFor(value);
        if (label == _noOption) return;
        // Bits are stored as the quoted option label, not as a number.
        final text = label == null ? '"$value"' : '"$label"';
        out.writeln('<$elementName name="${_attr(field.name)}">'
            '${_text(text)}</$elementName>');

      case IniScalarField():
        final raw = tune.readRaw(page, field);
        final scale = resolver.valueOf(field.scale);
        final translate = resolver.valueOf(field.translate);
        if (raw == null || scale == null || translate == null) return;
        final digits = field.digits ?? 0;
        final value = _number(raw, field.type, digits, scale, translate);
        out.writeln('<$elementName digits="$digits" '
            'name="${_attr(field.name)}"'
            '${field.units.isEmpty ? '' : ' units="${_attr(field.units)}"'}>'
            '$value</$elementName>');

      case IniArrayField():
        final scale = resolver.valueOf(field.scale);
        final translate = resolver.valueOf(field.translate);
        if (scale == null || translate == null) return;

        final digits = field.digits ?? 0;
        // `[16x8]` is 16 columns by 8 rows; a list is a single column.
        final columns = field.isTable ? field.shape.first : 1;
        final rows = field.shape.last;

        out.writeln('<$elementName cols="$columns" digits="$digits" '
            'name="${_attr(field.name)}" rows="$rows"'
            '${field.units.isEmpty ? '' : ' units="${_attr(field.units)}"'}>');
        for (var r = 0; r < rows; r++) {
          out.write('        ');
          for (var c = 0; c < columns; c++) {
            final raw = tune.readRaw(page, field, r * columns + c);
            out
              ..write(raw == null
                  ? 0.0.toStringAsFixed(digits)
                  : _number(raw, field.type, digits, scale, translate))
              ..write(' ');
          }
          out.writeln();
        }
        out.writeln('      </$elementName>');
    }
  }

  /// [raw] in engineering units, to [digits] decimals or as many more as it
  /// takes to read the same [raw] back: the very same float, or a whole number
  /// to within a hundredth.
  ///
  /// [digits] is how many the definition shows, which can be fewer than the
  /// value has: Speeduino's 52.5 % of boost duty shows as 53. And rusEFI gives
  /// those of its target table as a formula, which reads as none, so 14.7 AFR
  /// would be saved as 15. TunerStudio writes values out in full too.
  static String _number(
      num raw, IniDataType type, int digits, double scale, double translate) {
    final value = scaledFromRaw(raw, scale, translate);
    // A scale with nothing to work it out from, such as `{ 0.1 / stoich }`
    // before stoich is set, leaves no value to keep.
    if (!value.isFinite || scale == 0) return value.toStringAsFixed(digits);

    for (var decimals = digits; decimals <= 20; decimals++) {
      final text = value.toStringAsFixed(decimals);
      final back = rawFromScaled(double.parse(text), scale, translate);
      if (type.isFloat ? _asFloat32(back) == raw : (back - raw).abs() < 0.01) {
        return text;
      }
    }
    return '$value';
  }

  /// [value] as an `F32` stores it.
  static double _asFloat32(double value) => (Float32List(1)..[0] = value).first;

  /// Escapes a value for use inside a double-quoted attribute.
  static String _attr(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;');

  /// Escapes a value for use as element text.
  static String _text(String value) => value
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');

  /// The signature a `.msq` was saved for, or `null` where it declares none.
  ///
  /// Which definition a tune needs has to be known before there is a
  /// [TuneState] to read it into. Throws [MsqException] for a file that is
  /// not a `.msq` at all.
  static String? signatureOf(String xml) => _signatureIn(_root(xml))?.trim();

  static XmlElement _root(String xml) {
    final XmlDocument document;
    try {
      document = XmlDocument.parse(xml);
    } on XmlException catch (e) {
      throw MsqException('Not a valid XML document: ${e.message}');
    }

    final root = document.rootElement;
    if (root.name.local != 'msq') {
      throw MsqException(
          'Root element is <${root.name.local}>, expected <msq>');
    }
    return root;
  }

  static String? _signatureIn(XmlElement root) =>
      root.findElements('versionInfo').firstOrNull?.getAttribute('signature');

  /// Reads a `.msq` into [into].
  ///
  /// Values are matched to the loaded definition **by name**, so a tune saved
  /// from a different firmware version loads whatever still applies and reports
  /// the rest rather than shifting everything by an offset.
  ///
  /// Set [requireSignatureMatch] to refuse a file whose signature differs.
  static MsqImportResult decode(
    String xml,
    TuneState into, {
    bool requireSignatureMatch = true,
  }) {
    final root = _root(xml);
    final signature = _signatureIn(root);

    final expected = into.definition.identity.signature;
    if (requireSignatureMatch) {
      if (signature == null) {
        throw MsqException('The file declares no signature.');
      }
      if (expected != null && signature.trim() != expected) {
        throw MsqException(
            'This tune is for "$signature" but the loaded definition is for '
            '"$expected". Loading it would put values at the wrong offsets.');
      }
    }

    final resolver = TuneValueResolver(into);
    var applied = 0;
    final skipped = <String>[];
    final unknown = <String>[];
    final converted = <String>[];
    final turnedRound = <String>[];

    final constants = [
      for (final element in root.descendantElements)
        if (element.name.local == 'constant' &&
            _labelIn(element.innerText) != _noOption)
          element,
    ];
    final located = {
      for (final element in constants)
        element: into.locate(element.getAttribute('name') ?? ''),
    };
    final isReversed = _reversedIn(constants, into);

    // A formula can scale a value by other settings, and those have to be this
    // file's by then, not whatever the tune held before. TunerStudio lists them
    // first, but rusEFI's own tools sort by name, which puts `cltFuelCorrBins`
    // ahead of the `useMetricOnInterface` that scales it. So what no setting
    // scales goes in first.
    //
    // And again at the end, as a definition can give the same bytes two names.
    // The copy a setting scales can be out of date: a public Speeduino tune has
    // 1.5 in its `lambdaTable` where its `afrTable` has 14.7.
    final scaled = <XmlElement>[], unscaled = <XmlElement>[];
    located.forEach((element, at) {
      if (at != null) {
        (_isScaledBySettings(at.field) ? scaled : unscaled).add(element);
      }
    });
    final loaded = <XmlElement>{};
    for (final element in [...unscaled, ...scaled, ...unscaled]) {
      final at = located[element]!;
      final done = _applyField(
        into,
        at.page,
        at.field,
        element.innerText,
        resolver,
        _temperatureConversion(element.getAttribute('units'), at.field),
        rowsReversed: isReversed(at),
      );
      if (done) loaded.add(element);
    }

    for (final element in constants) {
      final name = element.getAttribute('name');
      if (name == null) continue;

      final at = located[element];
      if (at == null) {
        unknown.add(name);
      } else if (!loaded.contains(element)) {
        skipped.add(name);
      } else {
        applied++;
        final units = element.getAttribute('units');
        if (_temperatureConversion(units, at.field) != null) {
          converted.add(name);
        }
        if (isReversed(at)) turnedRound.add(name);
      }
    }

    return MsqImportResult(
      signature: signature,
      applied: applied,
      skipped: skipped,
      unknown: unknown,
      converted: converted,
      turnedRound: turnedRound,
    );
  }

  /// Whether it takes other settings to scale [field].
  static bool _isScaledBySettings(IniField field) {
    // A formula can be a constant too: rusEFI writes 0.1 as `{1/10}`.
    bool hasSettings(IniScalarValue value) =>
        value is IniExpression &&
        CompiledExpression.tryCompile(value.source)?.references.isEmpty != true;
    return switch (field) {
      IniScalarField(:final scale, :final translate) ||
      IniArrayField(:final scale, :final translate) =>
        hasSettings(scale) || hasSettings(translate),
      IniBitsField() => false,
    };
  }

  /// Tells which arrays [constants] list with their rows in reverse, as
  /// FoxTune up to 0.3.2 saved and loaded them.
  ///
  /// The axes say so. An ECU needs them to rise, so a table whose axes both
  /// fall is the wrong way round, and so is a curve whose axis does. Each goes
  /// by itself, because an ECU can hold both kinds: put its VE table right by
  /// hand, and the others are still in reverse.
  ///
  /// One axis of a table falling says nothing, nor does a curve's that falls
  /// only here and there. Tunes hold leftovers in tables they don't use: of 108
  /// public ones, none from FoxTune, 63 had an axis like that, but in none did
  /// both axes of a table fall, or a curve's all the way. So what is unclear,
  /// and what has no axis at all, goes the way most of the others do.
  static bool Function(({int page, IniField field}) array) _reversedIn(
      List<XmlElement> constants, TuneState into) {
    final text = {
      for (final element in constants)
        element.getAttribute('name'): element.innerText,
    };

    /// 1 for an axis that rises, -1 for one that falls, 0 for neither.
    int wayOf(String axis, {bool atEveryStep = false}) {
      final values = _numbersIn(text[axis] ?? '') ?? const [];
      if (values.length < 2) return 0;
      final way = values.last.compareTo(values.first).sign;
      for (var i = 1; atEveryStep && i < values.length; i++) {
        if (values[i].compareTo(values[i - 1]).sign != way) return 0;
      }
      return way;
    }

    // Kept by where an array is stored, as a definition can give the same bytes
    // two names: Speeduino's mixture targets are an AFR table and a lambda one.
    final reversed = <(int, int?), bool>{};
    void note(List<String> arrays, int way) {
      if (way == 0) return;
      for (final name in arrays) {
        if (into.locate(name) case (:final page, :final field)?) {
          reversed[(page, field.offset)] = way < 0;
        }
      }
    }

    for (final table in into.definition.tables) {
      final x = table.xBins.constant, y = table.yBins.constant;
      final way = wayOf(x);
      if (way == wayOf(y)) note([x, y, table.zBins], way);
    }
    for (final curve in into.definition.curves) {
      final x = curve.xBins.constant;
      note([x, curve.yBins.constant], wayOf(x, atEveryStep: true));
    }
    final most = reversed.values.where((isReversed) => isReversed).length * 2 >
        reversed.length;

    return (array) =>
        array.field is IniArrayField &&
        (reversed[(array.page, array.field.offset)] ?? most);
  }

  /// [values], read from a file that lists [field]'s rows in reverse, in the
  /// order the ECU stores them.
  ///
  /// The versions that saved them took `[16x8]` for 16 rows of 8, so that is
  /// what makes up a row here.
  static List<double> _turnRound(List<double> values, IniArrayField field) {
    final width = field.isTable ? field.shape[1] : 1;
    return [
      for (var r = field.shape[0] - 1; r >= 0; r--)
        ...values.getRange(r * width, (r + 1) * width),
    ];
  }

  /// The option named in a setting's [text].
  static String _labelIn(String text) => text.trim().replaceAll('"', '');

  /// The numbers in an array's [text], or `null` if it holds anything else.
  static List<double>? _numbersIn(String text) {
    final numbers = <double>[];
    for (final word in text.split(RegExp(r'\s+'))) {
      if (word.isEmpty) continue;
      final number = double.tryParse(word);
      if (number == null) return null;
      numbers.add(number);
    }
    return numbers;
  }

  /// How to bring a value saved in [savedUnits] into [field]'s units, where
  /// the two are different temperature scales; `null` where nothing needs
  /// converting.
  static double Function(double)? _temperatureConversion(
      String? savedUnits, IniField field) {
    final units = switch (field) {
      IniScalarField(:final units) || IniArrayField(:final units) => units,
      IniBitsField() => null,
    };
    if (savedUnits == null || units == null) return null;
    final from = TemperatureScale.of(savedUnits);
    final to = TemperatureScale.of(units);
    if (from == null || to == null || from == to) return null;
    return from == TemperatureScale.celsius
        ? (value) => value * 1.8 + 32
        : (value) => (value - 32) / 1.8;
  }

  static bool _applyField(TuneState tune, int page, IniField field, String text,
      TuneValueResolver resolver, double Function(double)? convert,
      {required bool rowsReversed}) {
    switch (field) {
      case IniBitsField():
        final label = _labelIn(text);
        var index = field.options.indexOf(label);
        if (index < 0) {
          // Some writers store the numeric value instead of the label.
          final numeric = int.tryParse(label);
          if (numeric == null) return false;
          index = numeric;
        }
        // Preserve the neighbouring bits packed into the same byte.
        tune.writeBits(page, field, index);
        return true;

      case IniScalarField():
        final saved = double.tryParse(text.trim());
        if (saved == null) return false;
        final value = convert == null ? saved : convert(saved);
        final scale = resolver.valueOf(field.scale);
        final translate = resolver.valueOf(field.translate);
        if (scale == null || translate == null || scale == 0) return false;
        tune.writeRaw(page, field, rawFromScaled(value, scale, translate));
        return true;

      case IniArrayField():
        final scale = resolver.valueOf(field.scale);
        final translate = resolver.valueOf(field.translate);
        if (scale == null || translate == null || scale == 0) return false;

        var values = _numbersIn(text);
        if (values == null || values.length != field.length) return false;
        if (rowsReversed) values = _turnRound(values, field);

        for (final (index, saved) in values.indexed) {
          final value = convert == null ? saved : convert(saved);
          tune.writeRaw(
            page,
            field,
            rawFromScaled(value, scale, translate),
            index,
          );
        }
        return true;
    }
  }
}
