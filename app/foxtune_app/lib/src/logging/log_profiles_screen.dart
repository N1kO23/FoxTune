import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:foxtune_ini/foxtune_ini.dart';

import '../connection/connection_controller.dart';
import '../connection/connection_state.dart';
import '../files/file_saving.dart';
import 'log_profiles.dart';

class LogProfilesScreen extends ConsumerWidget {
  const LogProfilesScreen({super.key});

  static Future<void> open(BuildContext context) => Navigator.of(context)
      .push(MaterialPageRoute<void>(builder: (_) => const LogProfilesScreen()));

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final connection = ref.watch(connectionProvider);
    final definition = connection is EcuConnected
        ? connection.definition
        : null;
    final state = ref.watch(logProfilesProvider);
    final profiles = state.value;
    return Scaffold(
      appBar: AppBar(
        title: const Text('Log profiles'),
        actions: [
          if (definition != null && profiles != null) ...[
            IconButton(
              tooltip: 'Import CSV',
              icon: const Icon(Icons.file_upload_outlined),
              onPressed: () => _import(context, ref, definition, profiles),
            ),
            IconButton(
              tooltip: 'New profile',
              icon: const Icon(Icons.add),
              onPressed: () => _edit(
                context,
                ref,
                definition,
                profiles,
                const LogProfile(name: ''),
              ),
            ),
          ],
        ],
      ),
      body: definition == null
          ? const Center(child: Text('Connect to an ECU with an INI first.'))
          : state.when(
              loading: () => const Center(child: CircularProgressIndicator()),
              error: (error, _) => Center(child: Text('$error')),
              data: (profiles) => ListView(
                children: [
                  ListTile(
                    leading: Icon(
                      profiles.active == null
                          ? Icons.radio_button_checked
                          : Icons.radio_button_off,
                    ),
                    title: const Text('All INI channels'),
                    subtitle: const Text('Uses the app’s Log rate setting'),
                    onTap: () => ref
                        .read(logProfilesProvider.notifier)
                        .save(LogProfiles(profiles: profiles.profiles)),
                  ),
                  for (final profile in profiles.profiles.values)
                    ListTile(
                      leading: Icon(
                        profiles.activeName == profile.name
                            ? Icons.radio_button_checked
                            : Icons.radio_button_off,
                      ),
                      title: Text(profile.name),
                      subtitle: Text(
                        '${profile.channelRates.length} enabled channels',
                      ),
                      onTap: () => ref
                          .read(logProfilesProvider.notifier)
                          .save(
                            LogProfiles(
                              profiles: profiles.profiles,
                              activeName: profile.name,
                            ),
                          ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (action) async {
                          switch (action) {
                            case 'edit':
                              await _edit(
                                context,
                                ref,
                                definition,
                                profiles,
                                profile,
                                previousName: profile.name,
                              );
                            case 'export':
                              await _export(context, ref, profile);
                            case 'delete':
                              await _delete(
                                context,
                                ref,
                                profiles,
                                profile.name,
                              );
                          }
                        },
                        itemBuilder: (_) => const [
                          PopupMenuItem(value: 'edit', child: Text('Edit')),
                          PopupMenuItem(
                            value: 'export',
                            child: Text('Export CSV'),
                          ),
                          PopupMenuItem(value: 'delete', child: Text('Delete')),
                        ],
                      ),
                    ),
                ],
              ),
            ),
    );
  }

  Future<void> _edit(
    BuildContext context,
    WidgetRef ref,
    IniDocument definition,
    LogProfiles profiles,
    LogProfile profile, {
    String? previousName,
  }) async {
    final result = await Navigator.of(context).push<LogProfile>(
      MaterialPageRoute(
        builder: (_) => _ProfileEditor(
          definition: definition,
          profile: profile,
          reservedNames: profiles.profiles.keys
              .where((name) => name != previousName)
              .toSet(),
        ),
      ),
    );
    if (result == null || !context.mounted) return;
    final updated = {...profiles.profiles};
    if (previousName != null) updated.remove(previousName);
    updated[result.name] = result;
    await ref
        .read(logProfilesProvider.notifier)
        .save(LogProfiles(profiles: updated, activeName: result.name));
  }

  Future<void> _import(
    BuildContext context,
    WidgetRef ref,
    IniDocument definition,
    LogProfiles profiles,
  ) async {
    try {
      final file = await ref
          .read(fileSavingProvider)
          .pickFile(
            dialogTitle: 'Import a log profile',
            extensions: const ['csv'],
          );
      if (file == null || !context.mounted) return;
      final name = file.name.substring(0, file.name.length - 4);
      await _edit(
        context,
        ref,
        definition,
        profiles,
        LogProfile.fromCsv(name, file.text),
      );
    } on Exception catch (error) {
      if (context.mounted) _message(context, '$error');
    }
  }

  Future<void> _export(
    BuildContext context,
    WidgetRef ref,
    LogProfile profile,
  ) async {
    try {
      final stem = profile.name.replaceAll(RegExp(r'[^A-Za-z0-9._-]+'), '_');
      await ref
          .read(fileSavingProvider)
          .saveText(
            dialogTitle: 'Export log profile',
            fileName: '$stem.csv',
            extension: 'csv',
            text: profile.toCsv(),
          );
    } on Exception catch (error) {
      if (context.mounted) _message(context, '$error');
    }
  }

  Future<void> _delete(
    BuildContext context,
    WidgetRef ref,
    LogProfiles profiles,
    String name,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Text('Delete "$name"?'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Delete'),
          ),
        ],
      ),
    );
    if (confirmed != true || !context.mounted) return;
    await ref
        .read(logProfilesProvider.notifier)
        .save(
          LogProfiles(
            profiles: {...profiles.profiles}..remove(name),
            activeName: profiles.activeName == name
                ? null
                : profiles.activeName,
          ),
        );
  }
}

void _message(BuildContext context, String message) =>
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text(message)));

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({
    required this.definition,
    required this.profile,
    required this.reservedNames,
  });
  final IniDocument definition;
  final LogProfile profile;
  final Set<String> reservedNames;

  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor> {
  late String _name = widget.profile.name;
  late final _rates = [...widget.profile.rates];
  late final _assignments = {...widget.profile.groups};
  late final Map<String, String> _labels = {
    for (final entry in widget.definition.datalog)
      if (entry.channel != 'time') entry.channel: entry.label,
  };
  final _marked = <String>{};
  int _group = 1;
  String _query = '';
  bool _onlyGroup = false;

  void _save() {
    final name = _name.trim();
    if (name.isEmpty || widget.reservedNames.contains(name)) {
      _message(context, 'Enter a unique profile name.');
      return;
    }
    if (_rates.any((rate) => rate < 0 || rate > 250)) {
      _message(context, 'Set each rate to a whole number from 0 to 250 Hz.');
      return;
    }
    final profile = LogProfile(name: name, rates: _rates, groups: _assignments);
    if (!profile.channelRates.keys.any(_labels.containsKey)) {
      _message(
        context,
        'Assign at least one available channel to an enabled group.',
      );
      return;
    }
    Navigator.pop(context, profile);
  }

  @override
  Widget build(BuildContext context) {
    final channels = {..._labels.keys, ..._assignments.keys}
        .where(
          (channel) =>
              (!_onlyGroup || _assignments[channel] == _group) &&
              '$channel ${_labels[channel] ?? ''}'.toLowerCase().contains(
                _query,
              ),
        )
        .toList();
    return Scaffold(
      appBar: AppBar(
        title: const Text('Edit log profile'),
        actions: [
          TextButton(onPressed: _save, child: const Text('Save profile')),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Column(
                children: [
                  TextFormField(
                    initialValue: _name,
                    decoration: const InputDecoration(
                      labelText: 'Profile name',
                    ),
                    onChanged: (value) => _name = value,
                  ),
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButton<int>(
                          isExpanded: true,
                          value: _group,
                          items: [
                            for (var group = 1; group <= 4; group++)
                              DropdownMenuItem(
                                value: group,
                                child: Text(
                                  'Group $group · ${_assignments.values.where((g) => g == group).length}',
                                ),
                              ),
                          ],
                          onChanged: (group) => setState(() {
                            _group = group!;
                            _marked.clear();
                          }),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextFormField(
                          key: ValueKey(_group),
                          initialValue: _rates[_group - 1].toString(),
                          keyboardType: TextInputType.number,
                          decoration: const InputDecoration(
                            labelText: 'Hz (0 = off)',
                          ),
                          onChanged: (value) =>
                              _rates[_group - 1] = int.tryParse(value) ?? -1,
                        ),
                      ),
                    ],
                  ),
                  TextField(
                    decoration: const InputDecoration(
                      prefixIcon: Icon(Icons.search),
                      labelText: 'Search channels',
                    ),
                    onChanged: (value) =>
                        setState(() => _query = value.trim().toLowerCase()),
                  ),
                  Wrap(
                    spacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      FilterChip(
                        label: const Text('This group'),
                        selected: _onlyGroup,
                        onSelected: (value) =>
                            setState(() => _onlyGroup = value),
                      ),
                      TextButton(
                        onPressed: channels.isEmpty
                            ? null
                            : () => setState(() => _marked.addAll(channels)),
                        child: const Text('Select shown'),
                      ),
                      TextButton(
                        onPressed: _marked.isEmpty
                            ? null
                            : () => setState(_marked.clear),
                        child: const Text('Clear selection'),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView.builder(
                itemCount: channels.length,
                itemBuilder: (context, index) {
                  final channel = channels[index];
                  final group = _assignments[channel];
                  return CheckboxListTile(
                    dense: true,
                    key: ValueKey(channel),
                    title: Text(_labels[channel] ?? channel),
                    subtitle: Text(
                      [
                        if (_labels[channel] != channel &&
                            _labels.containsKey(channel))
                          channel,
                        if (!_labels.containsKey(channel))
                          'Unavailable in this INI',
                        if (group != null) 'Group $group',
                      ].join(' · '),
                    ),
                    value: _marked.contains(channel),
                    onChanged: (checked) => setState(() {
                      if (checked == true) {
                        _marked.add(channel);
                      } else {
                        _marked.remove(channel);
                      }
                    }),
                  );
                },
              ),
            ),
            Wrap(
              spacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text('${_marked.length} selected'),
                FilledButton(
                  onPressed: _marked.isEmpty
                      ? null
                      : () => setState(() {
                          for (final channel in _marked) {
                            _assignments[channel] = _group;
                          }
                          _marked.clear();
                        }),
                  child: Text('Assign to group $_group'),
                ),
                TextButton(
                  onPressed: _marked.isEmpty
                      ? null
                      : () => setState(() {
                          for (final channel in _marked) {
                            _assignments.remove(channel);
                          }
                          _marked.clear();
                        }),
                  child: const Text('Unassign'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
