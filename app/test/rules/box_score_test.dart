import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/rules/box_score.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_helpers.dart';

/// The box score (DIA-009): what the inning fixture does not reach.
void main() {
  late EventBuilder b;
  setUp(() => b = EventBuilder());

  GameEvent half(String id, Half half, String team) =>
      b.inningHalfStart(id: id, inning: 1, half: half, battingTeamId: team);

  GameEvent single(String id, String batter, String pitcher) => b.pitch(
    id: id,
    batterId: batter,
    pitcherId: pitcher,
    outcome: Outcome.IN_PLAY,
  );

  test('each half keeps its own line, and the unfinished one says so', () {
    final box = foldBoxScore([
      half('h1', Half.TOP, 'opp'),
      single('p1', 'opp-1', 'own-p1'),
      b.ballInPlay(id: 'bip1', pitchEventId: 'p1'),
      b.runnerAdvance(
        id: 'a1',
        runnerId: 'opp-1',
        from: 0,
        to: 1,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
      for (final (i, r) in ['opp-2', 'opp-3', 'opp-4'].indexed)
        b.runnerOut(id: 'o$i', runnerId: r, atBase: 1, how: How.STRIKEOUT),
      half('h2', Half.BOTTOM, 'own'),
      single('p2', 'own-1', 'opp-p1'),
      b.ballInPlay(id: 'bip2', pitchEventId: 'p2'),
      b.runnerAdvance(
        id: 'a2',
        runnerId: 'own-1',
        from: 0,
        to: 1,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
    ]);

    final top = box.halfOf(1, Half.TOP)!;
    expect(top.hits, 1);
    expect(top.leftOnBase, 1);
    expect(top.complete, isTrue);

    final bottom = box.halfOf(1, Half.BOTTOM)!;
    expect(bottom.battingTeamId, 'own');
    expect(bottom.hits, 1);
    // Still being played: who is on now, not a total.
    expect(bottom.complete, isFalse);
    expect(bottom.leftOnBase, 1);
    expect(box.batter('own-1')!.teamId, 'own');
  });

  test('a batter still at the plate has no plate appearance yet', () {
    final box = foldBoxScore([
      half('h1', Half.TOP, 'opp'),
      b.pitch(
        id: 'p1',
        batterId: 'opp-1',
        pitcherId: 'own-p1',
        outcome: Outcome.BALL,
      ),
    ]);
    expect(box.batter('opp-1')?.plateAppearances ?? 0, 0);
  });

  test('a sac fly is a plate appearance and an RBI, never an at-bat', () {
    final box = foldBoxScore([
      half('h1', Half.TOP, 'opp'),
      single('p1', 'opp-1', 'own-p1'),
      b.ballInPlay(
        id: 'bip',
        pitchEventId: 'p1',
        trajectory: Trajectory.FLY,
        landing: FieldCoord(x: 0, y: 240),
        landingIsCaught: true,
      ),
      b.fielderTouch(
        id: 't8',
        anchorEventId: 'bip',
        position: 8,
        touchType: TouchType.CAUGHT,
      ),
      b.runnerOut(
        id: 'o',
        runnerId: 'opp-1',
        atBase: 1,
        how: How.FLY_OUT,
        putoutTouchId: 't8',
      ),
      b.runnerAdvance(
        id: 'score',
        runnerId: 'r3',
        from: 3,
        to: 4,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
    ]);
    final line = box.batter('opp-1')!;
    expect(line.plateAppearances, 1);
    expect(line.atBats, 0);
    expect(line.sacrificeFlies, 1);
    expect(line.rbi, 1);
    expect(box.batter('r3')!.runs, 1);
  });

  test('a third strike she reached first on is still a strikeout', () {
    final box = foldBoxScore([
      half('h1', Half.TOP, 'opp'),
      b.pitch(
        id: 'p1',
        batterId: 'opp-1',
        pitcherId: 'own-p1',
        outcome: Outcome.SWINGING_STRIKE,
      ),
      b.runnerAdvance(
        id: 'a',
        runnerId: 'opp-1',
        from: 0,
        to: 1,
        reason: RunnerAdvanceReason.DROPPED_THIRD_STRIKE,
      ),
    ]);
    final line = box.batter('opp-1')!;
    expect(line.strikeouts, 1);
    expect(line.plateAppearances, 1);
    expect(line.atBats, 1);
  });
}
