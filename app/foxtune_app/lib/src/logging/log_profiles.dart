import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../connection/connection_controller.dart';
import '../connection/connection_state.dart';
import '../storage/json_store.dart';

class LogProfile {
  const LogProfile({
    required this.name,
    this.rates = defaultRates,
    this.groups = const {},
  });

  static const defaultRates = [10, 25, 50, 100];
  final String name;
  final List<int> rates;

  /// Channel names mapped to groups 1 through 4.
  final Map<String, int> groups;

  Map<String, int> get channelRates => {
    for (final entry in groups.entries)
      if (rates[entry.value - 1] > 0) entry.key: rates[entry.value - 1],
  };

  Map<String, Object> toJson() => {'rates': rates, 'groups': groups};

  static LogProfile? fromJson(String name, Object? json) {
    if (json is! Map || json['rates'] is! List || json['groups'] is! Map) {
      return null;
    }
    final rates = json['rates'] as List;
    if (rates.length != 4 ||
        rates.any((rate) => rate is! int || rate < 0 || rate > 250)) {
      return null;
    }
    return LogProfile(
      name: name,
      rates: rates.cast<int>(),
      groups: {
        for (final entry in (json['groups'] as Map).entries)
          if (entry.key is String &&
              entry.value is int &&
              entry.value >= 1 &&
              entry.value <= 4)
            entry.key as String: entry.value as int,
      },
    );
  }

  /// CSV uses INI channel identifiers, so labels can change across builds.
  /// A row with an empty channel sets the rate for an empty group.
  factory LogProfile.fromCsv(String name, String csv) {
    final rows = csv
        .replaceFirst(RegExp(r'^\uFEFF'), '')
        .split(RegExp(r'\r?\n'))
        .where((line) => line.trim().isNotEmpty)
        .toList();
    if (rows.isEmpty) throw const FormatException('The CSV is empty.');
    final separator = rows.first.contains(';') ? ';' : ',';
    List<String> cells(String row) => row
        .split(separator)
        .map((cell) => cell.trim().replaceAll(RegExp(r'^"|"$'), ''))
        .toList();
    final header = cells(rows.first)
        .map((cell) => cell.toLowerCase())
        .join(',');
    if (header != 'group,rate_hz,channel') {
      throw const FormatException('Expected columns group,rate_hz,channel.');
    }
    final rates = [...defaultRates];
    final seen = <int, int>{};
    final assignments = <String, int>{};
    for (var i = 1; i < rows.length; i++) {
      final parts = cells(rows[i]);
      final group = parts.length == 3 ? int.tryParse(parts[0]) : null;
      final rate = parts.length == 3 ? int.tryParse(parts[1]) : null;
      if (group == null ||
          group < 1 ||
          group > 4 ||
          rate == null ||
          rate < 0 ||
          rate > 250) {
        throw FormatException('Invalid group or rate on row ${i + 1}.');
      }
      if (seen.putIfAbsent(group, () => rate) != rate) {
        throw FormatException('Group $group has conflicting rates.');
      }
      rates[group - 1] = rate;
      final channel = parts[2];
      if (channel.isEmpty) continue;
      if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(channel) ||
          channel == 'time' ||
          assignments.containsKey(channel)) {
        throw FormatException('Invalid or duplicate channel on row ${i + 1}.');
      }
      assignments[channel] = group;
    }
    return LogProfile(name: name, rates: rates, groups: assignments);
  }

  String toCsv() => [
    'group,rate_hz,channel',
    for (var group = 1; group <= 4; group++) ...[
      '$group,${rates[group - 1]},',
      for (final entry in groups.entries)
        if (entry.value == group) '$group,${rates[group - 1]},${entry.key}',
    ],
    '',
  ].join('\n');
}

class LogProfiles {
  const LogProfiles({this.profiles = const {}, this.activeName});
  final Map<String, LogProfile> profiles;
  final String? activeName;
  LogProfile? get active => profiles[activeName];
}

final logProfilesProvider =
    AsyncNotifierProvider<LogProfilesController, LogProfiles>(
      LogProfilesController.new,
    );

class LogProfilesController extends AsyncNotifier<LogProfiles> {
  late String _path;

  @override
  Future<LogProfiles> build() async {
    final connection = ref.watch(connectionProvider);
    final signature = connection is EcuConnected
        ? connection.identification.signature
        : null;
    _path = 'log-profiles/${ecuFamily(signature)}.json';
    if (signature == null) return const LogProfiles();
    final json = await ref.read(jsonStoreProvider).read(_path);
    if (json is! Map) return const LogProfiles();
    final profiles = <String, LogProfile>{};
    final saved = json['profiles'];
    if (saved is Map) {
      for (final entry in saved.entries) {
        final name = entry.key;
        if (name is String) {
          final profile = LogProfile.fromJson(name, entry.value);
          if (profile != null) profiles[name] = profile;
        }
      }
    }
    final active = json['active'];
    return LogProfiles(
      profiles: profiles,
      activeName: active is String && profiles.containsKey(active)
          ? active
          : null,
    );
  }

  Future<void> save(LogProfiles profiles) async {
    state = AsyncData(profiles);
    await ref.read(jsonStoreProvider).write(_path, {
      'active': profiles.activeName,
      'profiles': profiles.profiles.map(
        (name, profile) => MapEntry(name, profile.toJson()),
      ),
    });
  }
}
