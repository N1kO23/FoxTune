@TestOn('vm')
library;

import 'dart:io';

import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_protocol/foxtune_protocol.dart';
import 'package:foxtune_protocol/io.dart';
import 'package:foxtune_protocol/testing.dart';
import 'package:foxtune_tune/foxtune_tune.dart';
import 'package:test/test.dart';

/// Waiting for an ECU to save what was burned, on the firmwares' own
/// definitions: which channel tells, and where it lies, is theirs to say.
void main() {
  String fixture(String name) => [
        File('packages/foxtune_ini/test/fixtures/$name'),
        File('../foxtune_ini/test/fixtures/$name'),
      ].firstWhere((f) => f.existsSync()).readAsStringSync();

  /// Starts [ecu], and a writer connected to it with an empty tune.
  Future<TuneWriter> connect(FakeTsEcu ecu, IniDocument definition) async {
    final link = await SocketEcuLink.connect('127.0.0.1', await ecu.start());
    final client = EcuClient(link)..useDefinition(definition);
    addTearDown(() async {
      await client.close();
      await link.close();
      await ecu.stop();
    });
    return TuneWriter(
      client: client,
      tune: TuneState.empty(definition),
      permission: const WritePermission.granted(),
    );
  }

  group('a Speeduino', () {
    late IniDocument definition;
    late FakeSpeeduino ecu;
    late TuneWriter writer;

    Future<void> start(String source) async {
      definition = IniParser(defined: {'CELSIUS'}).parse(source);
      ecu = FakeSpeeduino(
        signature: definition.identity.signature!,
        pageSizes: definition.constants.pageSizes,
        realtimeBlockSize: definition.outputChannels.blockSize!,
        blockingFactor: definition.constants.blockingFactor!,
        channels: definition.outputChannels,
      );
      writer = await connect(ecu, definition);
    }

    test('is waited for until it has saved the last page', () async {
      await start(fixture('speeduino.ini'));
      ecu.saveTime = const Duration(milliseconds: 600);

      await writer.commitPage(1);
      await writer.commitPage(2);
      expect(ecu.isSaving, isTrue, reason: 'a burn is answered before that');

      expect(await writer.waitUntilSaved(stop: () => false), isTrue);
      expect(ecu.isSaving, isFalse);
    });

    test('that does not answer is asked again', () async {
      await start(fixture('speeduino.ini'));
      await writer.commitPage(1);
      // More than one request puts up with.
      ecu.busyRepliesRemaining = 10;

      expect(await writer.waitUntilSaved(stop: () => false), isTrue);
      expect(ecu.busyRepliesRemaining, 0);
    });

    test('is waited for no longer than wanted', () async {
      await start(fixture('speeduino.ini'));
      ecu.saveTime = const Duration(minutes: 1);
      await writer.commitPage(1);

      var asked = 0;
      final saved = await writer.waitUntilSaved(stop: () => ++asked > 3);

      expect(saved, isFalse);
      expect(ecu.isSaving, isTrue);
    });

    test('that cannot tell is not waited for', () async {
      // As the definitions before 202207 were.
      final channel = RegExp(r'^\s*burnPending\s*=.*$', multiLine: true);
      final source = fixture('speeduino.ini');
      expect(channel.allMatches(source), hasLength(1));
      await start(source.replaceFirst(channel, ''));
      ecu.saveTime = const Duration(minutes: 1);
      await writer.commitPage(1);

      expect(await writer.waitUntilSaved(stop: () => false), isNull);
    });
  });

  test('a rusEFI is not taken at its word before it starts to save', () async {
    // For two seconds after a burn it says nothing of it: that it has nothing
    // left to save means nothing yet. epicEFI is the same, but for the name.
    final source = fixture('rusefi_uaefi.ini');
    await Future.wait([
      for (final channel in ['needBurn', 'needFlashBurn'])
        () async {
          final definition =
              IniParser().parse(source.replaceAll('needBurn', channel));
          final ecu = FakeRusEfi.fromDefinition(definition)
            ..saveDelay = const Duration(seconds: 2)
            ..saveTime = const Duration(milliseconds: 1500);
          final writer = await connect(ecu, definition);
          // Of several pages, which can take a while, the last one counts.
          await writer.commitPage(1);
          await Future<void>.delayed(const Duration(milliseconds: 1500));
          await writer.commitPage(1);

          expect(await writer.waitUntilSaved(stop: () => false), isTrue);
          expect(ecu.isSaving, isFalse, reason: channel);
        }(),
    ]);
  });
}
