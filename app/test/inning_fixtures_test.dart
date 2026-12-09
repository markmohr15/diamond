import 'dart:convert';
import 'dart:io';

import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/rules/box_score.dart';
import 'package:diamond/src/rules/game_state_fold.dart';
import 'package:diamond/src/rules/logical_order.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fixture_support.dart';

/// Runs every half-inning in `fixtures/innings/` (DIA-009): a continuous
/// stream from its own `LineupSet` and `InningHalfStart`, with no `setup`
/// block — what only a whole inning can catch is the state carried from one
/// plate appearance to the next, so none of it is handed in.
///
/// Folded the way the app folds: voids and corrections resolved first
/// ([resolveVisibleLogicalOrder]), then every projection over the result.
void main() {
  final dir = Directory('../fixtures/innings');
  final files =
      dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.json'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));

  test('inning fixture directory is present and non-empty', () {
    expect(files, isNotEmpty, reason: 'no fixtures found at ${dir.path}');
  });

  for (final file in files) {
    final fixture = jsonDecode(file.readAsStringSync()) as Map<String, dynamic>;
    final id = fixture['id'] as String;

    test('$id: ${fixture['title']}', () {
      checkKnownKeys(id, fixture, const {
        'id',
        'title',
        'specRef',
        'events',
        'expect',
      });
      final visible = resolveVisibleLogicalOrder(
        wrapFixtureEvents(fixture['events'] as List<dynamic>),
      );
      final state = foldGameState(visible);
      final scoring = foldOfficialScoring(visible);
      final box = foldBoxScore(visible);

      final expects = fixture['expect'] as Map<String, dynamic>;
      checkKnownKeys(id, expects, const {
        'outs',
        'halfEnded',
        'runs',
        'batterDue',
        'halfLine',
        'batters',
        'plateAppearances',
        'note',
      });
      for (final MapEntry(:key, :value) in expects.entries) {
        switch (key) {
          case 'note':
            break;
          case 'outs':
            expect(state.outs, value, reason: '$id: outs');
          case 'halfEnded':
            expect(state.halfEnded, value, reason: '$id: halfEnded');
          case 'runs':
            for (final MapEntry(key: team, value: runs)
                in (value as Map<String, dynamic>).entries) {
              expect(state.runsByTeam[team], runs, reason: '$id: runs.$team');
              // The box's runs are counted from scored runs, the state's from
              // advances: two roads to one number.
              expect(
                box.halves
                    .where((h) => h.battingTeamId == team)
                    .fold(0, (sum, h) => sum + h.runs),
                runs,
                reason: '$id: box runs.$team',
              );
            }
          case 'batterDue':
            for (final MapEntry(key: team, value: batter)
                in (value as Map<String, dynamic>).entries) {
              expect(state.batterDue(team), batter, reason: '$id: due.$team');
            }
          case 'halfLine':
            final want = value as Map<String, dynamic>;
            final line = box.halfOf(
              want['inning'] as int,
              halfValues.map[want['half']]!,
            );
            expect(line, isNotNull, reason: '$id: halfLine missing');
            final got = <String, Object?>{
              'inning': line!.inning,
              'half': halfValues.reverse[line.half],
              'runs': line.runs,
              'hits': line.hits,
              'errors': line.errors,
              'leftOnBase': line.leftOnBase,
              'complete': line.complete,
            };
            checkKnownKeys('$id: halfLine', want, got.keys.toSet());
            for (final MapEntry(key: k, value: v) in want.entries) {
              expect(got[k], v, reason: '$id: halfLine.$k');
            }
          case 'batters':
            for (final MapEntry(key: batterId, value: want)
                in (value as Map<String, dynamic>).entries) {
              final line = box.batter(batterId);
              expect(line, isNotNull, reason: '$id: no box line for $batterId');
              final got = _batterFields(line!);
              final fields = want as Map<String, dynamic>;
              checkKnownKeys('$id: $batterId', fields, got.keys.toSet());
              for (final MapEntry(key: k, value: v) in fields.entries) {
                expect(got[k], v, reason: '$id: $batterId.$k');
              }
            }
          case 'plateAppearances':
            expect(
              scoring.batterOutcomes.where((o) => o.complete),
              hasLength(value as int),
              reason: '$id: plateAppearances',
            );
        }
      }
    });
  }
}

Map<String, int> _batterFields(BatterLine b) => {
  'plateAppearances': b.plateAppearances,
  'atBats': b.atBats,
  'runs': b.runs,
  'hits': b.hits,
  'rbi': b.rbi,
  'walks': b.walks,
  'hitByPitch': b.hitByPitch,
  'strikeouts': b.strikeouts,
  'sacrificeBunts': b.sacrificeBunts,
  'sacrificeFlies': b.sacrificeFlies,
};
