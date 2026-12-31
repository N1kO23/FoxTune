import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:foxtune_tune/foxtune_tune.dart';

import '../connection/connection_controller.dart';

/// A burn the ECU has accepted, and may still be saving.
class Burn {
  const Burn({required this.pages, required this.saved});

  /// The pages burned, with any the ECU was still saving from a burn before.
  final Set<int> pages;

  /// Whether the ECU has saved them, once that is known.
  ///
  /// `true` when it says so, and `null` where it never says. `false` when it
  /// is no longer this burn's to tell: the connection ended first, or a later
  /// burn has taken the pages on.
  final Future<bool?> saved;
}

/// The pages burned to the connected ECU that it has not said it has saved.
///
/// It accepts a burn first and saves it after - see
/// [TuneWriter.waitUntilSaved] - and loses it if it is switched off between
/// the two.
final unsavedBurnProvider = NotifierProvider<UnsavedBurnController, Set<int>>(
  UnsavedBurnController.new,
);

class UnsavedBurnController extends Notifier<Set<int>> {
  @override
  Set<int> build() => const {};

  /// Counts [page] as unsaved: the ECU has accepted its burn.
  void add(int page) => state = {...state, page};

  /// Counts the pages as unsaved for as long as the ECU [writer] burned them
  /// to is still saving.
  Burn follow(TuneWriter writer) {
    final unsaved = state = {...state};
    return Burn(pages: unsaved, saved: _untilSaved(writer, unsaved));
  }

  Future<bool?> _untilSaved(TuneWriter writer, Set<int> unsaved) async {
    final connection = ref.read(connectionProvider.notifier);
    bool over() =>
        !ref.mounted ||
        !identical(state, unsaved) ||
        !identical(connection.client, writer.client);

    final saved = await writer.waitUntilSaved(stop: over);
    // Left as they are if the connection ended: `unburnedEditsGuardProvider`
    // is about to ask.
    if (saved == false || over()) return false;
    state = const {};
    return saved;
  }

  /// Forgets the pages, as the connection they were burned over has ended.
  void clear() => state = const {};
}
