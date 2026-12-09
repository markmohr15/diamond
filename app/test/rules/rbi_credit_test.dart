import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:flutter_test/flutter_test.dart';

import 'test_helpers.dart';

/// DIA-031: which runs credit the batter (§13 v0.78).
void main() {
  late EventBuilder b;
  setUp(() => b = EventBuilder());

  GameEvent pitch(Outcome outcome) =>
      b.pitch(id: 'p', batterId: 'b1', pitcherId: 'pit', outcome: outcome);

  GameEvent grounder() => b.ballInPlay(
    id: 'bip',
    pitchEventId: 'p',
    landing: FieldCoord(x: -40, y: 90),
  );

  /// The forced chain with the bases loaded, every leg for [reason].
  List<GameEvent> forcedIn(RunnerAdvanceReason reason) => [
    b.runnerAdvance(id: 'a3', runnerId: 'r3', from: 3, to: 4, reason: reason),
    b.runnerAdvance(id: 'a2', runnerId: 'r2', from: 2, to: 3, reason: reason),
    b.runnerAdvance(id: 'a1', runnerId: 'r1', from: 1, to: 2, reason: reason),
    b.runnerAdvance(id: 'ab', runnerId: 'b1', from: 0, to: 1, reason: reason),
  ];

  int rbiOf(List<GameEvent> events) =>
      foldOfficialScoring(events).outcomeFor('b1')!.rbi;

  group('a run forced home with the bases loaded is an RBI', () {
    test('on a walk', () {
      expect(
        rbiOf([pitch(Outcome.BALL), ...forcedIn(RunnerAdvanceReason.WALK)]),
        1,
      );
    });

    test('on a hit batter', () {
      expect(
        rbiOf([
          pitch(Outcome.HIT_BY_PITCH),
          ...forcedIn(RunnerAdvanceReason.HBP),
        ]),
        1,
      );
    });

    test("on catcher's interference — and it is a plate appearance, not an "
        'at-bat', () {
      final o = foldOfficialScoring([
        pitch(Outcome.CATCHER_INTERFERENCE),
        ...forcedIn(RunnerAdvanceReason.CATCHER_INTERFERENCE),
      ]).outcomeFor('b1')!;
      expect(o.rbi, 1);
      expect(o.complete, isTrue);
      expect(o.atBat, isFalse);
    });

    test('a walk with nobody forced home drives in nobody', () {
      expect(
        rbiOf([
          pitch(Outcome.BALL),
          b.runnerAdvance(
            id: 'a1',
            runnerId: 'r1',
            from: 1,
            to: 2,
            reason: RunnerAdvanceReason.WALK,
          ),
          b.runnerAdvance(
            id: 'ab',
            runnerId: 'b1',
            from: 0,
            to: 1,
            reason: RunnerAdvanceReason.WALK,
          ),
        ]),
        0,
      );
    });
  });

  group('runs on a ground ball', () {
    test("a fielder's choice that scores the runner from third is 1", () {
      expect(
        rbiOf([
          pitch(Outcome.IN_PLAY),
          grounder(),
          b.fielderTouch(
            id: 't5',
            anchorEventId: 'bip',
            position: 5,
            touchType: TouchType.FIELDED,
          ),
          b.runnerAdvance(
            id: 'score',
            runnerId: 'r3',
            from: 3,
            to: 4,
            reason: RunnerAdvanceReason.FIELDERS_CHOICE,
          ),
          b.runnerAdvance(
            id: 'ab',
            runnerId: 'b1',
            from: 0,
            to: 1,
            reason: RunnerAdvanceReason.FIELDERS_CHOICE,
          ),
        ]),
        1,
      );
    });

    test('a groundout that scores her is 1', () {
      expect(
        rbiOf([
          pitch(Outcome.IN_PLAY),
          grounder(),
          b.fielderTouch(
            id: 't6',
            anchorEventId: 'bip',
            position: 6,
            touchType: TouchType.FIELDED,
          ),
          b.fielderTouch(
            id: 't3',
            anchorEventId: 'bip',
            position: 3,
            touchType: TouchType.RECEIVED_THROW,
          ),
          b.runnerOut(
            id: 'o',
            runnerId: 'b1',
            atBase: 1,
            how: How.FORCE,
            putoutTouchId: 't3',
          ),
          b.runnerAdvance(
            id: 'score',
            runnerId: 'r3',
            from: 3,
            to: 4,
            reason: RunnerAdvanceReason.BATTED_BALL,
          ),
        ]),
        1,
      );
    });

    List<GameEvent> doublePlay({
      required How second,
      Trajectory trajectory = Trajectory.GROUND,
      TouchType first = TouchType.FIELDED,
    }) => [
      pitch(Outcome.IN_PLAY),
      b.ballInPlay(
        id: 'bip',
        pitchEventId: 'p',
        trajectory: trajectory,
        landing: FieldCoord(x: -40, y: 90),
      ),
      b.fielderTouch(
        id: 't6',
        anchorEventId: 'bip',
        position: 6,
        touchType: first,
      ),
      b.fielderTouch(
        id: 't4',
        anchorEventId: 'bip',
        position: 4,
        touchType: TouchType.RECEIVED_THROW,
      ),
      b.fielderTouch(
        id: 't3',
        anchorEventId: 'bip',
        position: 3,
        touchType: TouchType.RECEIVED_THROW,
      ),
      b.runnerOut(
        id: 'o1',
        runnerId: 'r1',
        atBase: 2,
        how: How.FORCE,
        putoutTouchId: 't4',
      ),
      b.runnerOut(
        id: 'o2',
        runnerId: 'b1',
        atBase: 1,
        how: second,
        putoutTouchId: 't3',
      ),
      b.runnerAdvance(
        id: 'score',
        runnerId: 'r3',
        from: 3,
        to: 4,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
    ];

    test('a double play that scores her is 0', () {
      final scoring = foldOfficialScoring(doublePlay(second: How.FORCE));
      expect(scoring.outcomeFor('b1')!.rbi, 0);
      // The run's own row agrees with the batter's total.
      expect(scoring.runs.single.rbi, isFalse);
    });

    test('a reverse force double play is 0 too: one force is enough', () {
      expect(rbiOf(doublePlay(second: How.TAG)), 0);
    });

    test('a dropped liner turned into a force double play is 0: the ball '
        'hit the ground, which is what the rule is about', () {
      expect(
        rbiOf(
          doublePlay(
            second: How.FORCE,
            trajectory: Trajectory.LINE,
            first: TouchType.DROPPED,
          ),
        ),
        0,
      );
    });

    test('a double play on a caught ball leaves the RBI alone (Mark, '
        '2026-12-09)', () {
      // A liner caught in center, R1 doubled off first, R3 tags and scores.
      expect(
        rbiOf([
          pitch(Outcome.IN_PLAY),
          b.ballInPlay(
            id: 'bip',
            pitchEventId: 'p',
            trajectory: Trajectory.LINE,
            landing: FieldCoord(x: 0, y: 230),
            landingIsCaught: true,
          ),
          b.fielderTouch(
            id: 't8',
            anchorEventId: 'bip',
            position: 8,
            touchType: TouchType.CAUGHT,
          ),
          b.runnerOut(
            id: 'o1',
            runnerId: 'b1',
            atBase: 1,
            how: How.FLY_OUT,
            putoutTouchId: 't8',
          ),
          b.fielderTouch(
            id: 't3',
            anchorEventId: 'bip',
            position: 3,
            touchType: TouchType.RECEIVED_THROW,
          ),
          b.runnerOut(
            id: 'o2',
            runnerId: 'r1',
            atBase: 1,
            how: How.TAG,
            putoutTouchId: 't3',
          ),
          b.runnerAdvance(
            id: 'score',
            runnerId: 'r3',
            from: 3,
            to: 4,
            reason: RunnerAdvanceReason.BATTED_BALL,
          ),
        ]),
        1,
      );
    });

    test('an error that scores her is 0', () {
      expect(
        rbiOf([
          pitch(Outcome.IN_PLAY),
          grounder(),
          b.fielderTouch(
            id: 't6',
            anchorEventId: 'bip',
            position: 6,
            touchType: TouchType.BOOTED,
          ),
          b.runnerAdvance(
            id: 'score',
            runnerId: 'r3',
            from: 3,
            to: 4,
            reason: RunnerAdvanceReason.ERROR,
            enabledByTouchId: 't6',
          ),
          b.runnerAdvance(
            id: 'ab',
            runnerId: 'b1',
            from: 0,
            to: 1,
            reason: RunnerAdvanceReason.ERROR,
            enabledByTouchId: 't6',
          ),
        ]),
        0,
      );
    });
  });

  test(
    'a sacrifice fly with an error, where she scores on the error, is 1',
    () {
      // Clause (2): dropped, and the scorer ruled it a sacrifice.
      final scoring = foldOfficialScoring([
        pitch(Outcome.IN_PLAY),
        b.make(
          id: 'bip',
          type: 'BallInPlay',
          payload: BallInPlay(
            pitchEventId: 'p',
            fair: true,
            trajectory: Trajectory.FLY,
            landing: FieldCoord(x: 0, y: 240),
            landingIsCaught: false,
            sacrifice: true,
          ).toJson(),
        ),
        b.fielderTouch(
          id: 't8',
          anchorEventId: 'bip',
          position: 8,
          touchType: TouchType.DROPPED,
        ),
        b.runnerAdvance(
          id: 'ab',
          runnerId: 'b1',
          from: 0,
          to: 1,
          reason: RunnerAdvanceReason.ERROR,
          enabledByTouchId: 't8',
        ),
        b.runnerAdvance(
          id: 'score',
          runnerId: 'r3',
          from: 3,
          to: 4,
          reason: RunnerAdvanceReason.ERROR,
          enabledByTouchId: 't8',
        ),
      ]);
      final o = scoring.outcomeFor('b1')!;
      expect(o.sacrifice, isTrue);
      expect(o.rbi, 1);
      expect(scoring.runs.single.derivedRbi, isTrue);
    },
  );

  test('two runs on a dropped sac fly credit only the first (Mark, '
      '2026-12-09)', () {
    final scoring = foldOfficialScoring([
      pitch(Outcome.IN_PLAY),
      b.make(
        id: 'bip',
        type: 'BallInPlay',
        payload: BallInPlay(
          pitchEventId: 'p',
          fair: true,
          trajectory: Trajectory.FLY,
          landing: FieldCoord(x: 0, y: 240),
          landingIsCaught: false,
          sacrifice: true,
        ).toJson(),
      ),
      b.fielderTouch(
        id: 't8',
        anchorEventId: 'bip',
        position: 8,
        touchType: TouchType.DROPPED,
      ),
      b.runnerAdvance(
        id: 'ab',
        runnerId: 'b1',
        from: 0,
        to: 1,
        reason: RunnerAdvanceReason.ERROR,
        enabledByTouchId: 't8',
      ),
      b.runnerAdvance(
        id: 'score3',
        runnerId: 'r3',
        from: 3,
        to: 4,
        reason: RunnerAdvanceReason.ERROR,
        enabledByTouchId: 't8',
      ),
      b.runnerAdvance(
        id: 'score2',
        runnerId: 'r2',
        from: 2,
        to: 4,
        reason: RunnerAdvanceReason.ERROR,
        enabledByTouchId: 't8',
      ),
    ]);
    expect(scoring.outcomeFor('b1')!.rbi, 1);
    final byRunner = {for (final r in scoring.runs) r.runnerId: r.rbi};
    expect(byRunner, {'r3': true, 'r2': false});
  });

  test('a pop fly an infielder catches can still be a sac fly, and its run '
      'an RBI', () {
    final o = foldOfficialScoring([
      pitch(Outcome.IN_PLAY),
      b.ballInPlay(
        id: 'bip',
        pitchEventId: 'p',
        trajectory: Trajectory.POPUP,
        landing: FieldCoord(x: -30, y: 110),
        landingIsCaught: true,
      ),
      b.fielderTouch(
        id: 't6',
        anchorEventId: 'bip',
        position: 6,
        touchType: TouchType.CAUGHT,
      ),
      b.runnerOut(
        id: 'o',
        runnerId: 'b1',
        atBase: 1,
        how: How.FLY_OUT,
        putoutTouchId: 't6',
      ),
      b.runnerAdvance(
        id: 'score',
        runnerId: 'r3',
        from: 3,
        to: 4,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
    ]).outcomeFor('b1')!;
    expect(o.scoring, 'sacrifice_fly');
    expect(o.rbi, 1);
  });

  group('obstruction is the scorer’s call (Mark, 2026-12-09)', () {
    GameEvent obstruction() => b.make(
      id: 'obs',
      type: 'RuleCall',
      payload: RuleCall(
        callType: CallType.OBSTRUCTION,
        againstPosition: 5,
        runnerId: 'r2',
      ).toJson(),
    );

    List<GameEvent> awardedHome() => [
      pitch(Outcome.IN_PLAY),
      b.ballInPlay(
        id: 'bip',
        pitchEventId: 'p',
        trajectory: Trajectory.LINE,
        landing: FieldCoord(x: -88, y: 172),
      ),
      b.fielderTouch(
        id: 't7',
        anchorEventId: 'bip',
        position: 7,
        touchType: TouchType.FIELDED,
      ),
      b.runnerAdvance(
        id: 'ab',
        runnerId: 'b1',
        from: 0,
        to: 1,
        reason: RunnerAdvanceReason.BATTED_BALL,
      ),
      obstruction(),
      b.runnerAdvance(
        id: 'score',
        runnerId: 'r2',
        from: 2,
        to: 4,
        reason: RunnerAdvanceReason.OBSTRUCTION,
      ),
    ];

    test('on her play, the run is asked: open, and no RBI until answered', () {
      final run = foldOfficialScoring(awardedHome()).runs.single;
      expect(run.rbiIsScorersCall, isTrue);
      expect(run.rbiOpen, isTrue);
      expect(run.rbi, isFalse);
    });

    test('her answer decides it, either way', () {
      for (final answer in [true, false]) {
        final scoring = foldOfficialScoring([
          ...awardedHome(),
          b.make(
            id: 'ov',
            type: 'RbiOverride',
            payload: RbiOverride(runEventId: 'score', rbi: answer).toJson(),
          ),
        ]);
        expect(scoring.runs.single.rbiOpen, isFalse);
        expect(scoring.outcomeFor('b1')!.rbi, answer ? 1 : 0);
      }
    });

    test('between pitches it is no RBI, and nothing is asked', () {
      final run = foldOfficialScoring([
        pitch(Outcome.BALL),
        obstruction(),
        b.runnerAdvance(
          id: 'score',
          runnerId: 'r2',
          from: 2,
          to: 4,
          reason: RunnerAdvanceReason.OBSTRUCTION,
        ),
      ]).runs.single;
      expect(run.rbiIsScorersCall, isFalse);
      expect(run.rbi, isFalse);
    });
  });
}
