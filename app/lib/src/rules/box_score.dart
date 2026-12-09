/// The box score (§17.3, DIA-009): each half's line and each batter's.
///
/// A projection over the official-scoring projection, never beside it. Every
/// number here is a count of something [foldOfficialScoring] already decided
/// — a hit is a [BatterOutcome] it called a hit, a run is a [ScoredRun] — so
/// the box can never disagree with the play log or the run rows. What this
/// adds is only *which half* each of those belongs to, read from where the
/// event sits in the stream, and the bases at the end of each half for LOB.
library;

import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/rules/game_state_fold.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:flutter/foundation.dart';

/// One half-inning's line: R / H / E / LOB.
@immutable
class HalfLine {
  const HalfLine({
    required this.inning,
    required this.half,
    required this.battingTeamId,
    required this.runs,
    required this.hits,
    required this.errors,
    required this.leftOnBase,
    required this.complete,
  });

  final int inning;
  final Half half;
  final String battingTeamId;
  final int runs;
  final int hits;

  /// Errors charged while this half was being played: the **fielding**
  /// team's, which is how a box line reads.
  final int errors;

  /// Runners on base when the half ended. While [complete] is false this is
  /// who is on base now, not a total.
  final int leftOnBase;

  /// Whether the half is over (three outs, or an explicit `InningHalfEnd`).
  final bool complete;
}

/// One batter's totals across the game.
///
/// **Plate appearances and at-bats are separate totals** (§13 v0.43): AVG
/// divides by [atBats], and OBP's denominator is AB + BB + HBP + SF (§17.3
/// v0.78), so neither can stand in for the other. Only completed plate
/// appearances count; a half that ends with her still at the plate is not one.
@immutable
class BatterLine {
  const BatterLine({
    required this.batterId,
    required this.teamId,
    this.plateAppearances = 0,
    this.atBats = 0,
    this.runs = 0,
    this.hits = 0,
    this.rbi = 0,
    this.walks = 0,
    this.hitByPitch = 0,
    this.strikeouts = 0,
    this.sacrificeBunts = 0,
    this.sacrificeFlies = 0,
  });

  final String batterId;
  final String teamId;
  final int plateAppearances;
  final int atBats;
  final int runs;
  final int hits;
  final int rbi;
  final int walks;
  final int hitByPitch;

  /// Every third strike, including one she reached first on (§4.3's D3K is
  /// still a strikeout).
  final int strikeouts;
  final int sacrificeBunts;
  final int sacrificeFlies;

  BatterLine _plus({
    int plateAppearances = 0,
    int atBats = 0,
    int runs = 0,
    int hits = 0,
    int rbi = 0,
    int walks = 0,
    int hitByPitch = 0,
    int strikeouts = 0,
    int sacrificeBunts = 0,
    int sacrificeFlies = 0,
  }) => BatterLine(
    batterId: batterId,
    teamId: teamId,
    plateAppearances: this.plateAppearances + plateAppearances,
    atBats: this.atBats + atBats,
    runs: this.runs + runs,
    hits: this.hits + hits,
    rbi: this.rbi + rbi,
    walks: this.walks + walks,
    hitByPitch: this.hitByPitch + hitByPitch,
    strikeouts: this.strikeouts + strikeouts,
    sacrificeBunts: this.sacrificeBunts + sacrificeBunts,
    sacrificeFlies: this.sacrificeFlies + sacrificeFlies,
  );
}

@immutable
class BoxScore {
  const BoxScore({required this.halves, required this.batters});

  /// In the order they were played.
  final List<HalfLine> halves;

  /// In the order each batter first came up.
  final List<BatterLine> batters;

  HalfLine? halfOf(int inning, Half half) =>
      halves.where((h) => h.inning == inning && h.half == half).firstOrNull;

  BatterLine? batter(String batterId) =>
      batters.where((b) => b.batterId == batterId).firstOrNull;
}

const _strikeoutHows = {How.STRIKEOUT, How.STRIKEOUT_D3_K_THROW};

/// Folds the box score from a visible, logically ordered stream — the same
/// input every projection takes.
BoxScore foldBoxScore(List<GameEvent> visibleLogicalOrder) {
  final scoring = foldOfficialScoring(visibleLogicalOrder);

  // Which half each event belongs to: the latest `InningHalfStart` before it.
  // Anything ahead of the first one (the lineup) belongs to no half.
  final starts = <({int index, InningHalfStart payload})>[];
  final halfOfEvent = <String, int>{};
  for (final (i, event) in visibleLogicalOrder.indexed) {
    if (event.type == 'InningHalfStart') {
      starts.add((index: i, payload: InningHalfStart.fromJson(event.payload)));
    }
    if (starts.isNotEmpty) halfOfEvent[event.id] = starts.length - 1;
  }

  final runs = List.filled(starts.length, 0);
  final hits = List.filled(starts.length, 0);
  final errors = List.filled(starts.length, 0);

  for (final run in scoring.runs) {
    final h = halfOfEvent[run.eventId];
    if (h != null) runs[h]++;
  }
  for (final error in scoring.errors) {
    final h = halfOfEvent[error.touchEventId];
    if (h != null) errors[h]++;
  }

  // A plate appearance's half and its batted ball's outs come from its
  // plays; batter outcomes and plate appearances share one index.
  final playsByPa = <int, List<PlayRecord>>{};
  for (final play in scoring.plays) {
    playsByPa.putIfAbsent(play.plateAppearanceIndex, () => []).add(play);
  }

  final batters = <String, BatterLine>{};
  for (final (pa, outcome) in scoring.batterOutcomes.indexed) {
    final plays = playsByPa[pa] ?? const <PlayRecord>[];
    final h = plays.isEmpty ? null : halfOfEvent[plays.first.pitchEventId];
    if (h == null) continue;
    final teamId = starts[h].payload.battingTeamId;
    final line = batters.putIfAbsent(
      outcome.batterId,
      () => BatterLine(batterId: outcome.batterId, teamId: teamId),
    );
    if (outcome.hit) hits[h]++;
    if (!outcome.complete) continue;

    final struckOut =
        outcome.scoring == 'dropped_third_strike' ||
        plays.any(
          (p) => p.outs.any(
            (o) =>
                o.payload.runnerId == outcome.batterId &&
                _strikeoutHows.contains(o.payload.how),
          ),
        );
    batters[outcome.batterId] = line._plus(
      plateAppearances: 1,
      atBats: outcome.atBat ? 1 : 0,
      hits: outcome.hit ? 1 : 0,
      rbi: outcome.rbi,
      walks: outcome.scoring == 'walk' ? 1 : 0,
      hitByPitch: outcome.scoring == 'hbp' ? 1 : 0,
      strikeouts: struckOut ? 1 : 0,
      sacrificeBunts: outcome.scoring == 'sacrifice_bunt' ? 1 : 0,
      sacrificeFlies: outcome.scoring == 'sacrifice_fly' ? 1 : 0,
    );
  }

  // A run belongs to the runner who scored it, whether or not she has a
  // plate appearance of her own in the box yet.
  for (final run in scoring.runs) {
    final h = halfOfEvent[run.eventId];
    if (h == null) continue;
    final line = batters.putIfAbsent(
      run.runnerId,
      () => BatterLine(
        batterId: run.runnerId,
        teamId: starts[h].payload.battingTeamId,
      ),
    );
    batters[run.runnerId] = line._plus(runs: 1);
  }

  final halves = [
    for (final (h, start) in starts.indexed)
      () {
        final end = h + 1 < starts.length
            ? starts[h + 1].index
            : visibleLogicalOrder.length;
        final state = foldGameState(visibleLogicalOrder.sublist(0, end));
        final bases = state.bases;
        return HalfLine(
          inning: start.payload.inning,
          half: start.payload.half,
          battingTeamId: start.payload.battingTeamId,
          runs: runs[h],
          hits: hits[h],
          errors: errors[h],
          leftOnBase: [
            bases.first,
            bases.second,
            bases.third,
          ].whereType<String>().length,
          complete: state.halfEnded,
        );
      }(),
  ];

  return BoxScore(halves: halves, batters: batters.values.toList());
}
