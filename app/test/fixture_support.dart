/// Shared by the play fixtures (`fixtures/plays/`) and the inning fixtures
/// (`fixtures/innings/`): both are language-neutral payload lists, wrapped
/// the same way, and both refuse an expectation the runner does not assert.
library;

import 'package:diamond/src/events/generated/events.dart';
import 'package:flutter_test/flutter_test.dart';

/// Wraps fixture payloads in envelopes, keeping each fixture's own event ids,
/// in file order.
List<GameEvent> wrapFixtureEvents(List<dynamic> raw) {
  final base = DateTime.utc(2026, 4, 2);
  return [
    for (final (i, e) in raw.cast<Map<String, dynamic>>().indexed)
      GameEvent(
        id: e['id'] as String,
        gameId: 'fixture',
        seq: i,
        deviceId: 'fixture-device',
        createdBy: 'fixture-scorer',
        wallClock: base.add(Duration(seconds: i)),
        type: e['type'] as String,
        payload: e['payload'] as Map<String, dynamic>,
      ),
  ];
}

/// Fails on any key the runner does not know, so an expectation can never
/// silently no-op.
void checkKnownKeys(
  String context,
  Map<String, dynamic> map,
  Set<String> known,
) {
  final unknown = map.keys.where((k) => !known.contains(k)).toList();
  expect(
    unknown,
    isEmpty,
    reason:
        '$context: unknown keys $unknown — teach the runner to assert '
        'them; unasserted expectations must fail loudly',
  );
}
