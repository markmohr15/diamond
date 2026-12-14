import 'package:diamond/src/events/database/app_database.dart';
import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/events/pending_event.dart';
import 'package:diamond/src/game/game_controller.dart';
import 'package:diamond/src/game/game_session.dart';
import 'package:diamond/src/rules/game_state.dart';
import 'package:diamond/src/rules/game_state_fold.dart';
import 'package:diamond/src/rules/game_state_projector.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../rules/game_state_projector_test.dart' show expectSameState;

/// The inning flip (DIA-009b): the third out starts the next half, in the
/// same write, and undo takes the two back together.
void main() {
  late AppDatabase db;
  late ProviderContainer c;
  late GameController game;
  late GameSession session;

  setUp(() async {
    db = AppDatabase(NativeDatabase.memory());
    c = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWith((ref) => db)],
    );
    await c.read(gameControllerProvider.future);
    game = c.read(gameControllerProvider.notifier);
    session = c.read(gameSessionProvider);
  });
  tearDown(() async {
    c.dispose();
    await db.close();
  });

  GameState now() => c.read(gameControllerProvider).requireValue;
  Future<List<GameEvent>> visible() =>
      c.read(eventStoreProvider).readStream(session.gameId);

  /// One pitch to whoever is up, charged to the fielding team's pitcher —
  /// the pitch loop's own write.
  Future<GameEvent> pitch(Outcome outcome) {
    final gs = now();
    final batting = gs.battingTeamId!;
    return game.append(
      type: 'PitchThrown',
      payload: PitchThrown(
        batterId: gs.currentBatterId ?? gs.batterDue(batting)!,
        batterSide: BatterSide.R,
        pitcherId: session.pitcherFacing(batting),
        outcome: outcome,
      ).toJson(),
    );
  }

  /// Three called strikes and the loop's strikeout out: two single appends
  /// for the last pitch, exactly as `commitOutcome` writes them.
  Future<void> strikeOut() async {
    final gs = now();
    final batter = gs.currentBatterId ?? gs.batterDue(gs.battingTeamId!)!;
    for (var i = 0; i < 3; i++) {
      await pitch(Outcome.CALLED_STRIKE);
    }
    await game.append(
      type: 'RunnerOut',
      payload: RunnerOut(
        runnerId: batter,
        atBase: 1,
        how: How.STRIKEOUT,
      ).toJson(),
    );
  }

  test('the third out starts the bottom half: our order, their pitcher, '
      'a clean count', () async {
    for (var i = 0; i < 3; i++) {
      await strikeOut();
    }

    final gs = now();
    expect((gs.inning, gs.half, gs.battingTeamId), (1, Half.BOTTOM, 'own'));
    expect((gs.outs, gs.balls, gs.strikes), (0, 0, 0));
    expect(gs.halfEnded, isFalse);
    expect(gs.batterDue('own'), 'own-1');
    expect(session.pitcherFacing('own'), 'opp-p1');

    final flip = (await visible()).last;
    expect(flip.type, 'InningHalfStart');
    expect(flip.batchId, isNotNull, reason: 'what lets undo walk through it');
    final snapshot = InningHalfStart.fromJson(flip.payload).snapshot!;
    expect(snapshot.nextBatterIndexByTeam, {'opp': 3, 'own': 0});
    expect(snapshot.pitchCountByPitcher, {'own-p1': 9});
  });

  test('undo takes the third out back with its flip: top 1, two away, '
      'the same batter at 0-2', () async {
    for (var i = 0; i < 3; i++) {
      await strikeOut();
    }
    final root = await game.undoLast();

    expect(root?.type, 'PitchThrown');
    final gs = now();
    expect((gs.half, gs.battingTeamId, gs.outs), (Half.TOP, 'opp', 2));
    expect((gs.balls, gs.strikes), (0, 2));
    expect(gs.currentBatterId, 'opp-3');
    expect(
      (await visible()).where((e) => e.type == 'InningHalfStart'),
      hasLength(1),
      reason: 'only the bootstrap is left',
    );
  });

  test('a play that makes the third out carries the flip in its own batch, '
      'and one undo takes both, leaving the pitch', () async {
    await strikeOut();
    await strikeOut();
    final inPlay = await pitch(Outcome.IN_PLAY);
    final batch = await game.appendAllPending([
      PendingEvent(
        type: 'BallInPlay',
        localKey: 'bip',
        payload: BallInPlay(
          pitchEventId: inPlay.id,
          trajectory: Trajectory.FLY,
          fair: true,
          landing: FieldCoord(x: 0, y: 240),
          landingIsCaught: true,
        ).toJson(),
      ),
      PendingEvent(
        type: 'RunnerOut',
        payload: RunnerOut(
          runnerId: 'opp-3',
          atBase: 1,
          how: How.FLY_OUT,
        ).toJson(),
      ),
    ]);

    final flip = (await visible()).last;
    expect(flip.type, 'InningHalfStart');
    expect(flip.batchId, batch);
    expect(now().half, Half.BOTTOM);

    await game.undoLast();
    final gs = now();
    expect((gs.half, gs.outs), (Half.TOP, 2));
    expect((await visible()).last.id, inPlay.id);
  });

  test('two flips later the order resumes where each team left it, and '
      'pitch counts stay with each pitcher', () async {
    for (var i = 0; i < 6; i++) {
      await strikeOut();
    }

    final gs = now();
    expect((gs.inning, gs.half, gs.battingTeamId), (2, Half.TOP, 'opp'));
    expect(gs.batterDue('opp'), 'opp-4');
    expect(gs.batterDue('own'), 'own-4');
    expect(gs.pitchCountByPitcher, {'own-p1': 9, 'opp-p1': 9});
  });

  test('the snapshot path equals a full replay, with a CountCorrection on '
      'each side of a boundary', () async {
    // Top 1: an unknown pitch the scoreboard resolves (§12.5), so the
    // snapshot has an inferred effect to carry.
    await pitch(Outcome.UNKNOWN);
    await game.append(
      type: 'CountCorrection',
      payload: CountCorrection(balls: 0, strikes: 1).toJson(),
    );
    await pitch(Outcome.CALLED_STRIKE);
    await pitch(Outcome.CALLED_STRIKE);
    await game.append(
      type: 'RunnerOut',
      payload: RunnerOut(
        runnerId: 'opp-1',
        atBase: 1,
        how: How.STRIKEOUT,
      ).toJson(),
    );
    await strikeOut();
    await strikeOut();
    for (var i = 0; i < 3; i++) {
      await strikeOut();
    }

    // Top 2: a correction after both boundaries. It is a forward event,
    // not a correction of anything before them, so the snapshot stays
    // usable, and it must still agree with replay.
    await pitch(Outcome.UNKNOWN);
    await game.append(
      type: 'CountCorrection',
      payload: CountCorrection(balls: 1, strikes: 0).toJson(),
    );

    final viaSnapshot = await GameStateProjector(
      c.read(eventStoreProvider),
    ).project(session.gameId);
    final fromGenesis = foldGameState(await visible());
    expectSameState(viaSnapshot, fromGenesis);
    expect((fromGenesis.inning, fromGenesis.half), (2, Half.TOP));
    expect((fromGenesis.balls, fromGenesis.strikes), (1, 0));
    expect(fromGenesis.inferredPitchEffects, hasLength(2));
  });
}
