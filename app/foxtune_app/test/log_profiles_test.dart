import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:foxtune_app/src/connection/connection_controller.dart';
import 'package:foxtune_app/src/connection/connection_state.dart';
import 'package:foxtune_app/src/logging/log_profiles.dart';
import 'package:foxtune_app/src/logging/log_profiles_screen.dart';
import 'package:foxtune_app/src/storage/json_store.dart';
import 'package:foxtune_ini/foxtune_ini.dart';
import 'package:foxtune_protocol/foxtune_protocol.dart';
import 'package:foxtune_transport/foxtune_transport.dart';
import 'package:foxtune_tune/foxtune_tune.dart';

class _Connected extends ConnectionController {
  _Connected(this.definition);
  final IniDocument definition;

  @override
  EcuConnectionState build() => EcuConnected(
    port: const EcuPort(address: 'test'),
    identification: const EcuIdentification(
      signature: 'epicEFI test',
      version: 'test',
    ),
    signatureStatus: SignatureStatus.matched,
    expectedSignature: 'epicEFI test',
    definition: definition,
  );
}

void main() {
  testWidgets(
    'phone editor searches, assigns several channels and activates the profile',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(393, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final directory = Directory.systemTemp.createTempSync('profiles-ui');
      addTearDown(() => directory.deleteSync(recursive: true));
      final definition = IniParser().parse('''
[Datalog]
entry = time, "Time", float, "%.3f"
entry = pps1, "Pedal 1", float, "%.2f"
entry = pps2, "Pedal 2", float, "%.2f"
entry = rpm, "RPM", int, "%d"
''');
      final container = ProviderContainer(
        overrides: [
          connectionProvider.overrideWith(() => _Connected(definition)),
          jsonStoreProvider.overrideWithValue(JsonStore(() async => directory)),
        ],
      );
      addTearDown(container.dispose);
      await tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: const MaterialApp(home: LogProfilesScreen()),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('New profile'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.widgetWithText(TextFormField, 'Profile name'),
        'Pedal log',
      );
      await tester.enterText(
        find.widgetWithText(TextField, 'Search channels'),
        'pedal',
      );
      await tester.pumpAndSettle();
      expect(find.text('RPM'), findsNothing);
      await tester.tap(find.text('Select shown'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Assign to group 1'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Save profile'));
      await tester.pumpAndSettle();
      expect(container.read(logProfilesProvider).requireValue.active?.groups, {
        'pps1': 1,
        'pps2': 1,
      });
      expect(tester.takeException(), isNull);
    },
  );
  test('CSV preserves all four group rates and channel assignments', () {
    final profile = LogProfile.fromCsv(
      'Test',
      'group;rate_hz;channel\r\n1;10;slow\r\n2;25;\r\n3;0;disabled\r\n4;100;fast\r\n',
    );
    expect(profile.rates, [10, 25, 0, 100]);
    expect(profile.channelRates, {'slow': 10, 'fast': 100});
    expect(
      LogProfile.fromCsv(profile.name, profile.toCsv()).toJson(),
      profile.toJson(),
    );
    expect(
      () => LogProfile.fromCsv(
        'Invalid',
        'group,rate_hz,channel\n1,10,slow\n2,50,slow\n',
      ),
      throwsFormatException,
    );
  });

  test('one MSL holds slow values and records only assigned columns', () async {
    final definition = IniParser().parse('''
[OutputChannels]
ochBlockSize = 3
fast = scalar, U08, 0, "", 1, 0
slow = scalar, U08, 1, "", 1, 0
other = scalar, U08, 2, "", 1, 0
[Datalog]
entry = time, "Time", float, "%.3f"
entry = fast, "Fast", int, "%d"
entry = slow, "Slow", int, "%d"
entry = other, "Other", int, "%d"
''');
    final decoder = RealtimeDecoder(definition.outputChannels);
    final directory = await Directory.systemTemp.createTemp('profile-log');
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/test.msl');
    final epoch = DateTime.utc(2026);
    RealtimeSnapshot sample(int ms, int reading) => decoder.decode(
      Uint8List.fromList([reading, reading, reading]),
      timestamp: epoch.add(Duration(milliseconds: ms)),
    );
    final recorder = LogRecorder(
      definition: definition,
      channelRates: {'fast': 50, 'slow': 10},
    );
    await recorder.start(file, probe: sample(0, 0));
    for (var i = 0; i <= 105; i += 5) {
      recorder.add(sample(i, i));
    }
    await recorder.stop();
    final lines = await file.readAsLines();
    expect(lines[2], 'Time\tFast\tSlow');
    expect(lines.skip(4), [
      '0.000\t0\t0',
      '0.020\t20\t0',
      '0.040\t40\t0',
      '0.060\t60\t0',
      '0.080\t80\t0',
      '0.100\t100\t100',
    ]);
  });
}
