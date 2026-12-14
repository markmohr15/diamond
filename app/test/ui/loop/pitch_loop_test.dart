import 'package:diamond/src/call/team_config.dart';
import 'package:diamond/src/events/database/app_database.dart';
import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/field/field_profile.dart';
import 'package:diamond/src/game/game_controller.dart';
import 'package:diamond/src/game/game_session.dart';
import 'package:diamond/src/play/play_draft_controller.dart';
import 'package:diamond/src/rules/game_state.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:diamond/src/ui/call/call_screen.dart';
import 'package:diamond/src/ui/call/pending_call.dart';
import 'package:diamond/src/ui/field_canvas/field_entry_surface.dart';
import 'package:diamond/src/ui/field_canvas/field_geometry.dart';
import 'package:diamond/src/ui/field_canvas/trajectory_row.dart';
import 'package:diamond/src/ui/loop/count_hud.dart';
import 'package:diamond/src/ui/loop/outcome_step.dart';
import 'package:diamond/src/ui/loop/pitch_chrome.dart';
import 'package:diamond/src/ui/loop/pitch_flow.dart';
import 'package:diamond/src/ui/loop/pitch_loop_page.dart';
import 'package:diamond/src/ui/theme/derive_scheme.dart';
import 'package:diamond/src/ui/theme/diamond_semantics.dart';
import 'package:diamond/src/ui/theme/team_colors.dart';
import 'package:diamond/src/ui/zone_canvas/zone_canvas.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../shown.dart';

void main() {
  late ProviderContainer container;

  setUp(() {
    container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) {
          final db = AppDatabase(NativeDatabase.memory());
          ref.onDispose(db.close);
          return db;
        }),
      ],
    );
  });
  tearDown(() => container.dispose());

  Future<void> pumpLoop(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: buildTheme(
            deriveScheme(
              accentSeed: StubTeamColors.ownTeam.primary!,
              brightness: Brightness.light,
            ),
          ),
          home: const PitchLoopPage(),
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  /// The visible stream, most recent last.
  Future<List<GameEvent>> stream() {
    final session = container.read(gameSessionProvider);
    return container.read(eventStoreProvider).readStream(session.gameId);
  }

  Future<PitchThrown> lastPitch() async {
    final events = await stream();
    final event = events.lastWhere((e) => e.type == 'PitchThrown');
    return PitchThrown.fromJson(event.payload);
  }

  /// Taps the (only) zone canvas at [coord] — a call-step zone tap.
  Future<void> tapCanvasAt(WidgetTester tester, ZoneCoord coord) async {
    final area = find.byKey(zoneCanvasDrawingAreaKey);
    final topLeft = tester.getTopLeft(area);
    await tester.tapAt(
      topLeft + localFromZoneCoord(coord, tester.getSize(area)),
    );
    await tester.pumpAndSettle();
  }

  /// Long-press-and-release at [coord] — the actual-step commit gesture.
  Future<void> placeActualAt(WidgetTester tester, ZoneCoord coord) async {
    final area = find.byKey(zoneCanvasDrawingAreaKey);
    final topLeft = tester.getTopLeft(area);
    final gesture = await tester.startGesture(
      topLeft + localFromZoneCoord(coord, tester.getSize(area)),
    );
    await tester.pump(zoneCanvasArmDuration + const Duration(milliseconds: 50));
    await gesture.up();
    await tester.pumpAndSettle();
  }

  Future<void> tapText(WidgetTester tester, String label) async {
    await tester.tap(find.text(label));
    await tester.pumpAndSettle();
  }

  Future<void> tapKey(WidgetTester tester, Key key) async {
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  /// Score a minimal ball in play and commit it — trajectory plus a landing
  /// is all `PlayDraft.committable` asks of a batted ball.
  ///
  /// This is now the only way off the field surface that keeps the pitch: ✕
  /// restarts the play rather than abandoning it (v0.54), and undoing out
  /// takes the pitch with it.
  Future<void> commitMinimalPlay(WidgetTester tester) async {
    await tapKey(tester, trajectoryKey(Trajectory.GROUND));
    final canvas = find.byKey(fieldCanvasKey);
    await tester.tapAt(
      tester.getTopLeft(canvas) +
          FieldGeometry(
            profile: FieldProfile.fastpitch12U,
            size: tester.getSize(canvas),
          ).toPx(FieldCoord(x: 0, y: 120)),
    );
    await tester.pumpAndSettle();
    await tapKey(tester, fieldCommitKey);
  }

  group('the full loop, §11.1 in order', () {
    testWidgets('call → actual → outcome → commit, and back to the call '
        'screen with the count advanced', (tester) async {
      await pumpLoop(tester);

      // CALL: two taps, then the pitch happens.
      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5)); // c2r2, dead center
      await tester.tap(find.byKey(callScreenPitchThrownKey));
      await tester.pumpAndSettle();

      // ACTUAL: the call surface is gone; this canvas is location entry.
      expect(find.byType(CallScreen), findsNothing);
      expect(find.text('Skip location'), findsOneWidget);
      await placeActualAt(tester, ZoneCoord(x: 0.4, y: 0.3));

      // OUTCOME: five primaries at fixed positions, whatever the location
      // was (§11.1 v0.51). Nothing here consults it.
      expect(find.byKey(outcomeKey(Outcome.CALLED_STRIKE)), findsOneWidget);
      expect(find.text('In play'), findsOneWidget);
      await tester.tap(find.byKey(outcomeKey(Outcome.CALLED_STRIKE)));
      await tester.pumpAndSettle();

      // Back on CALL with the whole arsenal, count advanced, one event.
      expect(find.byType(CallScreen), findsOneWidget);
      expect(find.text('Rise'), findsOneWidget);
      expect(find.text('0-1', findRichText: true), findsOneWidget);

      final pitch = await lastPitch();
      expect(pitch.outcome, Outcome.CALLED_STRIKE);
      expect(pitch.intendedType, 'ff');
      expect(pitch.intendedZoneId, 'c2r2');
      expect(pitch.intendedLocation!.x, closeTo(0, 1e-9));
      expect(pitch.intendedLocation!.y, closeTo(0.5, 1e-9));
      expect(pitch.actualLocation!.x, closeTo(0.4, 0.05));
      expect(pitch.actualLocation!.y, closeTo(0.3, 0.05));
      expect(pitch.bounceLocation, isNull);
      expect(pitch.batterId, 'opp-1');
      expect(pitch.pitcherId, 'own-p1');
    });

    testWidgets('the checkmark appears only once a call is complete — a '
        'half-made call has nothing to confirm (§10.3 v0.40)', (tester) async {
      await pumpLoop(tester);
      expect(find.byKey(callScreenPitchThrownKey), findsNothing);

      await tapText(tester, 'Fastball');
      expect(find.byKey(callScreenPitchThrownKey), findsNothing);

      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5));
      expect(find.byKey(callScreenPitchThrownKey), findsOneWidget);
      // Still on the call step: the checkmark confirms, it doesn't auto-fire.
      expect(find.byType(CallScreen), findsOneWidget);
    });

    testWidgets("the rail's first stop goes back from the location step to "
        'the call screen with the pending call still up (§10.3, DIA-021c)', (
      tester,
    ) async {
      await pumpLoop(tester);

      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5));
      final code = tester.widget<Text>(find.byKey(callScreenCodeKey)).data;
      await tester.tap(find.byKey(callScreenPitchThrownKey));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(railCallKey));
      await tester.pumpAndSettle();

      expect(find.byType(CallScreen), findsOneWidget);
      expect(
        tester.widget<Text>(find.byKey(callScreenCodeKey)).data,
        code,
        reason: 'the pending call persists until the pitch result is entered',
      );
      expect(
        await stream(),
        hasLength(3),
        reason:
            'bootstrap only (two lineups, top 1) — '
            'nothing committed',
      );
    });
  });

  group('skipping (§11.2, per-pitch ladder)', () {
    testWidgets('skip call → skip location → outcome: the pitch records with '
        'no intent and no location', (tester) async {
      await pumpLoop(tester);

      await tapText(tester, 'Jump here — no call');
      expect(find.text('Skip location'), findsOneWidget);
      await tapText(tester, 'Skip location');

      // The same five primaries as always: with nothing captured, the sheet
      // is identical, which is the point of ranking by frequency.
      expect(find.byKey(outcomeKey(Outcome.BALL)), findsOneWidget);
      await tapText(tester, 'Ball');

      final pitch = await lastPitch();
      expect(pitch.outcome, Outcome.BALL);
      expect(pitch.intendedType, isNull);
      expect(pitch.actualLocation, isNull);
      expect(find.text('1-0', findRichText: true), findsOneWidget);
    });
  });

  group('the batter-action modifier (§4.1)', () {
    testWidgets('a bunt rides along with the outcome, on one event', (
      tester,
    ) async {
      // Posture and outcome are two facts about one pitch, so they are one
      // tap-then-tap on one surface and one `PitchThrown` — never a modifier
      // committed separately, which could disagree about which pitch it
      // described.
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, batterActionKey(BatterAction.BUNT));
      await tapText(tester, 'Foul');

      final pitch = await lastPitch();
      expect(pitch.batterAction, BatterAction.BUNT);
      expect(pitch.outcome, Outcome.FOUL);
    });

    testWidgets('absent unless she is asked to be, and toggles off', (
      tester,
    ) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      // On, then off: a mis-tap is corrected before committing rather than by
      // undoing the pitch.
      await tapKey(tester, batterActionKey(BatterAction.SLAP));
      await tapKey(tester, batterActionKey(BatterAction.SLAP));
      await tapText(tester, 'Ball');

      expect((await lastPitch()).batterAction, isNull);
    });

    testWidgets('it does not carry to the next pitch', (tester) async {
      // Posture is a per-pitch observation. Sticking would record a bunt she
      // never showed.
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, batterActionKey(BatterAction.SLASH));
      await tapText(tester, 'Ball');

      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');
      expect((await lastPitch()).batterAction, isNull);
    });
  });

  group('the getaway consequence (§13.2, §11.3)', () {
    Future<void> runnerOnSecond(WidgetTester tester) async {
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r2',
              from: 0,
              to: 2,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
    }

    testWidgets('nothing is offered with the bases empty', (tester) async {
      // Rule 9.13 charges a getaway on its *consequence*. Empty bases, no
      // consequence, no question — and no chip to mis-tap either.
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      expect(find.byKey(runnerMoveKey(RunnerMove.wildPitch)), findsNothing);
    });

    testWidgets('all runners up one, in a single tap', (tester) async {
      await pumpLoop(tester);
      await runnerOnSecond(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.wildPitch));
      await tapText(tester, 'Ball');
      await tapKey(tester, getawayAdvanceAllKey);

      final advance = (await stream())
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .last;
      expect(advance.runnerId, 'r2');
      expect((advance.from, advance.to), (2, 3));
      expect(advance.reason, RunnerAdvanceReason.WILD_PITCH);
      expect(container.read(gameControllerProvider).value!.bases.third, 'r2');
    });

    testWidgets('one runner is "the runner", and her base is named', (
      tester,
    ) async {
      await pumpLoop(tester);
      await runnerOnSecond(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.wildPitch));
      await tapText(tester, 'Ball');
      expect(find.text('Wild pitch — what did the runner do?'), findsOneWidget);
      expect(find.text('Took third'), findsOneWidget);
    });

    testWidgets('more than one is "the runners", all up one', (tester) async {
      await pumpLoop(tester);
      await runnerOnSecond(tester);
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r1',
              from: 0,
              to: 1,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.passedBall));
      await tapText(tester, 'Ball');
      expect(
        find.text('Passed ball — what did the runners do?'),
        findsOneWidget,
      );
      expect(find.text('All runners up one'), findsOneWidget);
    });

    testWidgets("a passed ball writes §13.2's pair, linked", (tester) async {
      // The catcher's misplay and the advance it enabled — the same shape the
      // D3K resolution writes, reused rather than reinvented.
      await pumpLoop(tester);
      await runnerOnSecond(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.passedBall));
      await tapText(tester, 'Ball');
      await tapKey(tester, getawayAdvanceAllKey);

      final events = await stream();
      final touch = events
          .where((e) => e.type == 'FielderTouch')
          .map((e) => FielderTouch.fromJson(e.payload))
          .single;
      expect(touch.position, 2);
      expect(touch.touchType, TouchType.MISSED_CATCH);

      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(
        advance.payload['enabledByTouchId'],
        events.firstWhere((e) => e.type == 'FielderTouch').id,
      );
      final scoring = foldOfficialScoring(events);
      expect(scoring.passedBalls, 1);
      expect(scoring.errors, isEmpty, reason: 'a PB is never an error');
    });

    testWidgets('going to the field seeds the ball loose, not to the catcher', (
      tester,
    ) async {
      // A wild pitch's physics is the *absence* of a touch (§13.2), so seeding
      // her would assert something that did not happen.
      await pumpLoop(tester);
      await runnerOnSecond(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.wildPitch));
      await tapText(tester, 'Ball');
      await tapKey(tester, getawayToFieldKey);

      expect(
        container.read(playDraftProvider).value!.holderPosition,
        isNull,
        reason: 'nobody has it — that is what got away means',
      );
    });
  });

  group('stolen base beside the getaways, on the bases (DIA-019 K)', () {
    Future<void> runnersOn(
      WidgetTester tester,
      List<(String, int)> runners,
    ) async {
      for (final (id, base) in runners) {
        await container
            .read(gameControllerProvider.notifier)
            .append(
              type: 'RunnerAdvance',
              payload: RunnerAdvance(
                runnerId: id,
                from: 0,
                to: base,
                reason: RunnerAdvanceReason.BATTED_BALL,
              ).toJson(),
            );
      }
      await tester.pumpAndSettle();
    }

    bool lit(WidgetTester tester, RunnerMove move) =>
        tester.widget<FilterChip>(find.byKey(runnerMoveKey(move))).selected;

    testWidgets('one answer: a steal and a getaway exclude each other', (
      tester,
    ) async {
      await pumpLoop(tester);
      await runnersOn(tester, [('r1', 1)]);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      expect(find.text('ON THE BASES'), findsOneWidget);
      expect(find.text('GOT AWAY'), findsNothing);

      await tapKey(tester, runnerMoveKey(RunnerMove.wildPitch));
      await tapKey(tester, runnerMoveKey(RunnerMove.stolenBase));
      expect(lit(tester, RunnerMove.stolenBase), isTrue);
      expect(lit(tester, RunnerMove.wildPitch), isFalse);
    });

    testWidgets('one runner: stole second in one tap — the advance alone, '
        'no cause, no touch', (tester) async {
      await pumpLoop(tester);
      await runnersOn(tester, [('r1', 1)]);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.stolenBase));
      await tapText(tester, 'Ball');
      expect(find.text('Stole second'), findsOneWidget);
      await tapKey(tester, getawayAdvanceAllKey);

      final events = await stream();
      final advance = events
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .last;
      expect(advance.runnerId, 'r1');
      expect((advance.from, advance.to), (1, 2));
      expect(advance.reason, RunnerAdvanceReason.STOLEN_BASE);
      expect(advance.cause, isNull);
      expect(events.where((e) => e.type == 'FielderTouch'), isEmpty);
      expect((await lastPitch()).outcome, Outcome.BALL);
      expect(container.read(gameControllerProvider).value!.bases.second, 'r1');
    });

    testWidgets('one runner, to the field: the catcher has the ball, which '
        'is where caught stealing starts', (tester) async {
      await pumpLoop(tester);
      await runnersOn(tester, [('r1', 1)]);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.stolenBase));
      await tapText(tester, 'Ball');
      await tapKey(tester, getawayToFieldKey);

      final draft = container.read(playDraftProvider).value!;
      expect(draft.battedBall, isFalse);
      expect(draft.holderPosition, 2);
    });

    testWidgets('first and third: no "everybody up one" — straight to the '
        'field, catcher holding', (tester) async {
      await pumpLoop(tester);
      await runnersOn(tester, [('r3', 3), ('r1', 1)]);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, runnerMoveKey(RunnerMove.stolenBase));
      await tapText(tester, 'Ball');

      expect(find.byKey(getawayAdvanceAllKey), findsNothing);
      final draft = container.read(playDraftProvider).value!;
      expect(draft.battedBall, isFalse);
      expect(draft.holderPosition, 2);
      expect(
        (await stream()).where((e) => e.type == 'RunnerAdvance'),
        hasLength(2),
        reason: 'only the setup: nothing is presumed',
      );
    });
  });

  group('a pitch that cannot be recorded says so (DIA-019 N)', () {
    /// Mark's simulator, 2026-10-27: a stream that has an inning but no
    /// lineup, so nobody is due. Written before the game loads, so the
    /// first-launch seed never fires.
    Future<void> noLineup(WidgetTester tester) async {
      final session = container.read(gameSessionProvider);
      await container
          .read(eventStoreProvider)
          .append(
            GameEvent(
              id: 'half',
              gameId: session.gameId,
              seq: 0,
              deviceId: 'test',
              createdBy: 'test',
              wallClock: DateTime.utc(2026, 10, 27),
              type: 'InningHalfStart',
              payload: InningHalfStart(
                inning: 1,
                half: Half.TOP,
                battingTeamId: session.opponentTeamId,
              ).toJson(),
            ),
          );
      await pumpLoop(tester);
    }

    testWidgets('no batter due: the scorer is told, nothing is written, and '
        'the pitch is still placed', (tester) async {
      await noLineup(tester);
      await tapText(tester, 'Jump here — no call');
      await placeActualAt(tester, ZoneCoord(x: 0.1, y: 0.5));
      await tapText(tester, 'Ball');

      expect(find.text("This pitch wasn't recorded"), findsOneWidget);
      expect(
        find.text('No batter is due — the lineup is missing.'),
        findsOneWidget,
      );
      expect((await stream()).where((e) => e.type == 'PitchThrown'), isEmpty);
      final flow = container.read(pitchFlowProvider);
      expect(flow.step, PitchStep.actual);
      expect(flow.actual?.x, closeTo(0.1, 0.02));

      // The way out: OK, then the sheet comes back — this is what was
      // stuck.
      await tapText(tester, 'OK');
      await tapText(tester, 'Skip location');
      expect(find.text('Called strike'), findsOneWidget);
    });

    testWidgets('a dropped third strike that cannot be recorded asks '
        'nothing about the batter', (tester) async {
      await noLineup(tester);
      final recorded = await container
          .read(pitchFlowProvider.notifier)
          .commitOutcome(Outcome.SWINGING_STRIKE, uncaughtThirdStrike: true);
      await tester.pumpAndSettle();

      expect(recorded, isFalse);
      expect(container.read(pitchFlowProvider).droppedThirdStrike, isNull);
      expect(find.text('What happened to the batter?'), findsNothing);
      expect(find.text("This pitch wasn't recorded"), findsOneWidget);
    });
  });

  group('strikeout (§11.3 automatic state)', () {
    Future<void> skipToOutcome(WidgetTester tester) async {
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
    }

    testWidgets('strike three records the out itself: RunnerOut appended, '
        'outs up, next batter due', (tester) async {
      await pumpLoop(tester);

      for (final outcome in ['Called strike', 'Swinging strike', 'Foul tip']) {
        await skipToOutcome(tester);
        await tapText(tester, outcome);
      }

      final events = await stream();
      final last = events.last;
      expect(last.type, 'RunnerOut');
      final out = RunnerOut.fromJson(last.payload);
      expect(out.how, How.STRIKEOUT);
      expect(out.runnerId, 'opp-1');

      expect(find.text('1 out'), findsOneWidget);
      // next batter's count
      expect(find.text('0-0', findRichText: true), findsOneWidget);
      final gs = container.read(gameControllerProvider).requireValue;
      expect(gs.batterDue('opp'), 'opp-2');
    });

    testWidgets('the strikeout and its pitch are one undo unit (§11.3) — '
        'which is what a real D3K is reversed with until the resolution '
        'flow lands', (tester) async {
      await pumpLoop(tester);
      await skipToOutcome(tester);
      await tapText(tester, 'Called strike');
      await skipToOutcome(tester);
      await tapText(tester, 'Swinging strike');
      await skipToOutcome(tester);
      await tapText(tester, 'Swinging strike');

      final events = await stream();
      final out = RunnerOut.fromJson(events.last.payload);
      expect(out.how, How.STRIKEOUT);
      expect(find.text('1 out'), findsOneWidget);

      // The escape hatch until DIA-008: one action-scoped undo.
      await tester.tap(find.byKey(countHudUndoKey));
      await tester.pumpAndSettle();
      expect(find.text('0 outs'), findsOneWidget);
      expect(find.text('0-2', findRichText: true), findsOneWidget);
    });
  });

  group('unknown and the uncertain count (§12.5)', () {
    testWidgets('an unknown outcome tints the HUD and says so', (tester) async {
      await pumpLoop(tester);

      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Unknown');

      final hud = tester.widget<Container>(find.byKey(countHudKey));
      final element = tester.element(find.byKey(countHudKey));
      final semantics = DiamondSemantics.of(element);
      final scheme = Theme.of(element).colorScheme;

      // A wash, not a fill (§23.2): the field moved off its resting color but
      // did not become the saturated reservation, which at this size would be
      // a wall of chroma the eye stops reading after two innings.
      expect(hud.color, isNot(scheme.surfaceContainerHigh));
      expect(hud.color, isNot(semantics.uncertainty));

      // §23.1.7: the state is never signalled by color alone.
      expect(find.byKey(countHudUnsureKey), findsOneWidget);

      // The count itself did not move — unknown never guesses (§12.5).
      expect(find.text('0-0', findRichText: true), findsOneWidget);
    });
  });

  group('undo hands back what the scorer typed (§11.3, DIA-019b)', () {
    /// A full pitch: a real call, a placed location, an outcome.
    Future<void> calledPitch(WidgetTester tester, String outcome) async {
      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5)); // c2r2
      await tapKey(tester, callScreenPitchThrownKey);
      await placeActualAt(tester, ZoneCoord(x: -0.2, y: 0.1));
      await tapText(tester, outcome);
    }

    testWidgets('the call and the location survive it — only the wrong '
        'answer has to be given again', (tester) async {
      await pumpLoop(tester);
      await calledPitch(tester, 'Ball');
      final wrong = await lastPitch();

      await tapKey(tester, countHudUndoKey);
      // The location step, with everything still on the canvas — one
      // long-press from the sheet again.
      await placeActualAt(tester, ZoneCoord(x: -0.2, y: 0.1));
      await tapText(tester, 'Called strike');

      final fixed = await lastPitch();
      expect(fixed.outcome, Outcome.CALLED_STRIKE);
      expect(fixed.intendedType, wrong.intendedType);
      expect(fixed.intendedZoneId, wrong.intendedZoneId);
      expect(fixed.intendedLocation?.x, wrong.intendedLocation?.x);
    });

    testWidgets('a second undo still works: the count HUD is reachable, so '
        'depth is not the price of keeping the entry', (tester) async {
      await pumpLoop(tester);
      await calledPitch(tester, 'Ball');
      await calledPitch(tester, 'Ball');
      expect(find.text('2-0', findRichText: true), findsOneWidget);

      await tapKey(tester, countHudUndoKey);
      await tapKey(tester, countHudUndoKey);
      expect(find.text('0-0', findRichText: true), findsOneWidget);
    });

    testWidgets('everything automatic stays voided: a walk goes back with '
        'its forced advance, not without it', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 4; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Ball');
      }
      var gs = container.read(gameControllerProvider).requireValue;
      expect(gs.bases.first, isNotNull, reason: 'the walk placed her');

      await tapKey(tester, countHudUndoKey);
      gs = container.read(gameControllerProvider).requireValue;
      expect(gs.bases.first, isNull, reason: 'one undo, one unit');
      expect((gs.balls, gs.strikes), (3, 0));
    });

    testWidgets('a pitch that skipped the call comes back with no call — '
        'a zone without a type is not a call (§10.3)', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await placeActualAt(tester, ZoneCoord(x: 0.1, y: 0.2));
      await tapText(tester, 'Ball');

      await tapKey(tester, countHudUndoKey);
      await placeActualAt(tester, ZoneCoord(x: 0.1, y: 0.2));
      await tapText(tester, 'Called strike');

      final pitch = await lastPitch();
      expect(pitch.intendedType, isNull);
      expect(pitch.intendedZoneId, isNull);
      expect(pitch.actualLocation, isNotNull);
    });

    testWidgets('undoing a play reopens it on the field, even after its '
        'location was backfilled (§15.5 v0.63)', (tester) async {
      await pumpLoop(tester);
      // In play with no location, then take the standing offer — that
      // backfill is a correction, not a new pitch.
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'In play');
      await commitMinimalPlay(tester);
      await tapKey(tester, recordLastPitchKey);
      await placeActualAt(tester, ZoneCoord(x: 0.4, y: 0.2));
      expect((await lastPitch()).actualLocation, isNotNull);

      // A correction is shown at the *original's* position, so the last
      // visible action is the committed play — that comes off first, and
      // comes back on the field.
      await tapKey(tester, countHudUndoKey);
      final reopened = container.read(playDraftProvider).valueOrNull;
      expect(reopened, isNotNull, reason: 'the play is back to edit');
      expect(
        (await stream()).where((e) => e.type == 'BallInPlay'),
        isEmpty,
        reason: 'and gone from the stream until it is committed again',
      );

      // Leave field removes its own pitch, backfill and all, and reopens
      // the result with the backfilled location kept.
      await tapKey(tester, fieldLeaveKey);
      await tapKey(tester, leaveDiscardKey);
      expect(
        (await stream()).where((e) => e.type == 'PitchThrown'),
        isEmpty,
        reason: 'no in-play pitch left standing with nothing on it',
      );
      final flow = container.read(pitchFlowProvider);
      expect(flow.step, PitchStep.outcome);
      expect(flow.actual?.x, closeTo(0.4, 1e-9));
    });
  });

  group('undo stops at the plate appearance (§11.3 v0.54)', () {
    /// One taken pitch, no call, no location.
    Future<void> pitch(WidgetTester tester, String outcome) async {
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, outcome);
    }

    /// Three strikes: the plate appearance ends and the next batter is due.
    Future<void> strikeOut(WidgetTester tester) async {
      for (var i = 0; i < 3; i++) {
        await pitch(tester, 'Called strike');
      }
    }

    bool undoEnabled(WidgetTester tester) =>
        isShown(tester, countHudUndoKey) &&
        tester
                .widget<ButtonStyleButton>(find.byKey(countHudUndoKey))
                .onPressed !=
            null;

    testWidgets('the finished plate appearance is still undoable until the '
        'scorer moves on — the strikeout she just mistapped', (tester) async {
      await pumpLoop(tester);
      await strikeOut(tester);

      expect(undoEnabled(tester), isTrue);
      await tapKey(tester, countHudUndoKey);
      final gs = container.read(gameControllerProvider).requireValue;
      expect((gs.balls, gs.strikes), (0, 2), reason: 'strike three came off');
    });

    testWidgets('calling the next pitch seals it: the first type tap is '
        'moving on, and undo stops offering the last batter', (tester) async {
      await pumpLoop(tester);
      await strikeOut(tester);

      // The signal the record-last-pitch offer already uses.
      await tapText(tester, 'Fastball');
      await tester.pumpAndSettle();

      expect(undoEnabled(tester), isFalse);
      final gs = container.read(gameControllerProvider).requireValue;
      expect(gs.outs, 1, reason: 'the strikeout stands');
    });

    testWidgets('undo cannot walk out of the current plate appearance into '
        'the one before it, however many taps', (tester) async {
      await pumpLoop(tester);
      await strikeOut(tester); // batter 1 down
      await pitch(tester, 'Called strike'); // batter 2, one strike

      // Peel batter 2's plate appearance empty, then keep tapping.
      await tapKey(tester, countHudUndoKey);
      for (var i = 0; i < 3; i++) {
        if (undoEnabled(tester)) await tapKey(tester, countHudUndoKey);
      }

      final gs = container.read(gameControllerProvider).requireValue;
      expect(
        gs.outs,
        1,
        reason: "batter 1's strikeout is sealed behind the boundary",
      );
      expect(undoEnabled(tester), isFalse);
    });

    testWidgets('the seal does not lift when a plate appearance is emptied '
        '— the wall is frozen, not recomputed', (tester) async {
      await pumpLoop(tester);
      await strikeOut(tester);
      await pitch(tester, 'Ball'); // batter 2's only pitch

      await tapKey(tester, countHudUndoKey); // batter 2 now has nothing
      expect(
        undoEnabled(tester),
        isFalse,
        reason: 'recomputing the boundary here would offer batter 1',
      );
    });
  });

  group("the field's own controls (§15.5 v0.60)", () {
    /// An in-play pitch with a real call and location, onto the field with
    /// the trajectory answered — the state where a step exists to undo.
    Future<void> toFieldWith(WidgetTester tester, Trajectory trajectory) async {
      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5)); // c2r2
      await tapKey(tester, callScreenPitchThrownKey);
      await placeActualAt(tester, ZoneCoord(x: -0.2, y: 0.1));
      await tapText(tester, 'In play');
      await tapKey(tester, trajectoryKey(trajectory));
    }

    VoidCallback? pressed(WidgetTester tester, Key key) =>
        tester.widget<ButtonStyleButton>(find.byKey(key)).onPressed;

    testWidgets('the top-bar undo is not on screen while a play is open '
        '(§23.1 v0.63)', (tester) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      expect(isShown(tester, countHudUndoKey), isFalse);
      expect(pressed(tester, countHudUndoKey), isNull);
    });

    testWidgets('the field bar shows only what can act', (tester) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      // The trajectory is the opening step, so there is one to take back,
      // but nothing is committable yet.
      expect(isShown(tester, fieldLeaveKey), isTrue);
      expect(isShown(tester, fieldBackOneKey), isTrue);
      expect(isShown(tester, fieldStartOverKey), isTrue);
      expect(isShown(tester, fieldCommitKey), isFalse);

      await tapKey(tester, fieldStartOverKey);
      expect(isShown(tester, fieldBackOneKey), isFalse);
      expect(isShown(tester, fieldStartOverKey), isFalse);
      expect(
        isShown(tester, fieldLeaveKey),
        isTrue,
        reason: 'always a way out',
      );
    });

    testWidgets('Back one names the step it removes and stops at the '
        'opening', (tester) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      expect(
        find.descendant(
          of: find.byKey(fieldBackOneKey),
          matching: find.text('Grounder'),
        ),
        findsOneWidget,
      );
      await tapKey(tester, fieldBackOneKey);
      expect(find.text('How was it hit?'), findsOneWidget);
      await tester.tapAt(const Offset(20, 20)); // wave the modal off
      await tester.pumpAndSettle();

      expect(
        isShown(tester, fieldBackOneKey),
        isFalse,
        reason: 'a run of step-backs never turns into leaving the field',
      );
      expect(container.read(playDraftProvider).valueOrNull, isNotNull);
    });

    testWidgets('Start play over keeps the field and brings the first '
        'question back — the pitch is never stranded', (tester) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      await tapKey(tester, fieldStartOverKey);

      final draft = container.read(playDraftProvider).valueOrNull;
      expect(draft, isNotNull, reason: 'still on the field');
      expect(draft!.trajectory, isNull, reason: 'and back at the start');
      expect(find.text('How was it hit?'), findsOneWidget);
      final events = await stream();
      expect(events.where((e) => e.type == 'PitchThrown'), hasLength(1));
    });

    testWidgets('Leave field asks first, and Keep this play keeps it', (
      tester,
    ) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      await tapKey(tester, fieldLeaveKey);
      expect(find.text("Back to pitch 1's result?"), findsOneWidget);
      await tapKey(tester, leaveKeepKey);

      expect(container.read(playDraftProvider).valueOrNull, isNotNull);
      final events = await stream();
      expect(events.where((e) => e.type == 'PitchThrown'), hasLength(1));
    });

    testWidgets("Leave field returns to the pitch's result with the call and "
        'location kept, not to the location canvas', (tester) async {
      await pumpLoop(tester);
      await toFieldWith(tester, Trajectory.GROUND);

      await tapKey(tester, fieldLeaveKey);
      await tapKey(tester, leaveDiscardKey);

      expect(container.read(playDraftProvider).valueOrNull, isNull);
      expect(
        (await stream()).where((e) => e.type == 'PitchThrown'),
        isEmpty,
        reason: 'the in-play pitch came off with the play',
      );
      expect(
        container.read(pitchFlowProvider).step,
        PitchStep.outcome,
        reason: 'on the result, not the location canvas',
      );

      // And the entry survived: choosing again recommits the same call and
      // the same location.
      await tapText(tester, 'Foul');
      final pitch = await lastPitch();
      expect(pitch.outcome, Outcome.FOUL);
      expect(pitch.intendedZoneId, 'c2r2');
      expect(pitch.actualLocation?.x, closeTo(-0.2, 1e-9));
    });

    testWidgets('Leave field out of a between-pitch entry closes the field '
        'and leaves the previous pitch alone', (tester) async {
      await pumpLoop(tester);
      // A committed pitch to sit behind the idle field.
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');
      await tapKey(tester, openIdleFieldKey);
      expect(container.read(playDraftProvider).valueOrNull, isNotNull);
      expect(find.text('Back to the call'), findsOneWidget);

      await tapKey(tester, fieldLeaveKey);

      expect(container.read(playDraftProvider).valueOrNull, isNull);
      final events = await stream();
      expect(
        events.where((e) => e.type == 'PitchThrown'),
        hasLength(1),
        reason: 'closing the field is the whole of taking that back',
      );
      expect(
        container.read(gameControllerProvider).requireValue.balls,
        1,
        reason: 'the ball she recorded still stands',
      );
    });
  });

  group('undo from the HUD', () {
    testWidgets('one tap voids the last pitch and the count walks back', (
      tester,
    ) async {
      await pumpLoop(tester);

      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');
      expect(find.text('1-0', findRichText: true), findsOneWidget);

      await tester.tap(find.byKey(countHudUndoKey));
      await tester.pumpAndSettle();
      expect(find.text('0-0', findRichText: true), findsOneWidget);
    });

    testWidgets('the button names what it will take (DIA-021a)', (
      tester,
    ) async {
      await pumpLoop(tester);
      expect(
        isShown(tester, countHudUndoKey),
        isFalse,
        reason: 'nothing to take, so not on screen (§23.1 v0.63)',
      );

      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');
      expect(find.text('UNDO BALL'), findsOneWidget);

      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Called strike');
      expect(find.text('UNDO STRIKE'), findsOneWidget);
    });
  });

  group('walk auto-applies (§11.3 v0.41)', () {
    testWidgets('ball four places the batter with no confirmation and '
        'returns straight to the call screen', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 4; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Ball');
      }

      expect(find.byType(CallScreen), findsOneWidget);
      final events = await stream();
      final advance = RunnerAdvance.fromJson(events.last.payload);
      expect(advance.reason, RunnerAdvanceReason.WALK);
      expect((advance.runnerId, advance.from, advance.to), ('opp-1', 0, 1));
      final gs = container.read(gameControllerProvider).requireValue;
      expect(gs.bases.first, 'opp-1');
      expect(gs.batterDue('opp'), 'opp-2');
    });

    testWidgets('one undo tap reverses the whole walk — ball four AND its '
        'forced advance, one action-scoped unit (§6)', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 4; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Ball');
      }
      expect(
        container.read(gameControllerProvider).requireValue.bases.first,
        'opp-1',
      );

      await tester.tap(find.byKey(countHudUndoKey));
      await tester.pumpAndSettle();

      final gs = container.read(gameControllerProvider).requireValue;
      expect(gs.bases.first, isNull);
      expect((gs.balls, gs.strikes), (3, 0));
      expect(find.text('3-0', findRichText: true), findsOneWidget);
    });
  });

  group('bailout (§11.2 v0.41)', () {
    Future<void> twoFingerSwipeDown(WidgetTester tester) async {
      final center =
          tester.getCenter(find.byKey(countHudKey)) + const Offset(0, 200);
      final one = await tester.startGesture(
        center - const Offset(60, 0),
        pointer: 7,
      );
      final two = await tester.startGesture(
        center + const Offset(60, 0),
        pointer: 8,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await one.moveBy(const Offset(0, 90));
      await two.moveBy(const Offset(0, 90));
      await tester.pump();
      await one.up();
      await two.up();
      await tester.pumpAndSettle();
    }

    testWidgets('two-finger swipe drops to the giant row from the call '
        'step', (tester) async {
      await pumpLoop(tester);
      await twoFingerSwipeDown(tester);

      for (final label in ['BALL', 'STRIKE', 'FOUL', 'IN PLAY']) {
        expect(find.text(label), findsOneWidget);
      }
    });

    testWidgets('STRIKE records strike_unspecified — the count advanced, '
        'the kind honestly unknown (§4.1)', (tester) async {
      await pumpLoop(tester);
      await twoFingerSwipeDown(tester);
      await tapText(tester, 'STRIKE');

      expect((await lastPitch()).outcome, Outcome.STRIKE_UNSPECIFIED);
      expect(find.text('0-1', findRichText: true), findsOneWidget);
      expect(
        find.byType(CallScreen),
        findsOneWidget,
        reason:
            'bailout is '
            'per-pitch: the next pitch starts back at the top of the ladder',
      );
    });

    testWidgets('at two strikes, STRIKE is strike three — the field showed '
        'the at-bat ended — and the K consequence fires', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 2; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Called strike');
      }

      await twoFingerSwipeDown(tester);
      await tapText(tester, 'STRIKE');

      final events = await stream();
      expect(events.last.type, 'RunnerOut');
      expect(find.text('1 out'), findsOneWidget);
      expect(find.text('0-0', findRichText: true), findsOneWidget);
    });

    testWidgets('at two strikes, FOUL stays a no-op — she is still in the '
        'box', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 2; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Called strike');
      }

      await twoFingerSwipeDown(tester);
      await tapText(tester, 'FOUL');

      expect(find.text('0-2', findRichText: true), findsOneWidget);
      expect(find.text('0 outs'), findsOneWidget);
    });

    testWidgets('a call gathered before the chaos still rides the bailout '
        'commit', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5));

      await twoFingerSwipeDown(tester);
      await tapText(tester, 'BALL');

      final pitch = await lastPitch();
      expect(pitch.outcome, Outcome.BALL);
      expect(pitch.intendedType, 'ff');
      expect(pitch.intendedZoneId, 'c2r2');
    });
  });

  group("catcher's interference (§4.1 v0.43)", () {
    testWidgets('one tap on the outcome dialog: dead ball, PA over, batter '
        'awarded first, ⚖ emitted — and never the field surface', (
      tester,
    ) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, "Catcher's interference");

      // Straight back to the call screen: no play canvas for a dead ball.
      expect(find.byType(CallScreen), findsOneWidget);
      expect(find.text('0-0', findRichText: true), findsOneWidget);

      final events = await stream();
      expect(events.map((e) => e.type).toList().sublist(events.length - 3), [
        'PitchThrown',
        'RuleCall',
        'RunnerAdvance',
      ]);
      expect(events.last.payload['reason'], 'catcher_interference');
      expect(events.last.payload['to'], 1);

      final gs = container.read(gameControllerProvider).requireValue;
      expect(gs.bases.first, 'opp-1');
      expect(gs.batterDue('opp'), 'opp-2');

      // One undo reverses the whole award: pitch, ⚖, and advance.
      await container.read(gameControllerProvider.notifier).undoLast();
      final after = container.read(gameControllerProvider).requireValue;
      expect(after.bases.first, isNull);
      expect(after.batterDue('opp'), 'opp-1');
    });
  });

  group('the outcome sheet', () {
    testWidgets('the five primaries are in the same places whatever the '
        'location was', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');

      // In the zone. The sheet used to promote "Called strike" to a confirm
      // button here — its most confident case and its worst one, since a
      // pitch *in* the zone is more often swung at than taken.
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: 0.5));
      final inZone = [
        for (final outcome in [
          Outcome.BALL,
          Outcome.CALLED_STRIKE,
          Outcome.SWINGING_STRIKE,
          Outcome.FOUL,
        ])
          tester.getCenter(find.byKey(outcomeKey(outcome))).dy,
      ];
      // In play is the fifth primary and sits below the other four (5A).
      final inPlay = tester.getCenter(find.byKey(outcomeInPlayKey)).dy;
      expect(inPlay, greaterThan(inZone.last));
      expect(
        tester.getSize(find.byKey(outcomeInPlayKey)).height,
        tester.getSize(find.byKey(outcomeKey(Outcome.BALL))).height,
        reason: 'equal prominence — no primary outranks another',
      );

      // Out of the zone: byte-for-byte the same layout.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      await placeActualAt(tester, ZoneCoord(x: 1.7, y: 0.5));
      final outOfZone = [
        for (final outcome in [
          Outcome.BALL,
          Outcome.CALLED_STRIKE,
          Outcome.SWINGING_STRIKE,
          Outcome.FOUL,
        ])
          tester.getCenter(find.byKey(outcomeKey(outcome))).dy,
      ];
      expect(outOfZone, inZone, reason: 'location does not reorder the sheet');

      await tester.tap(find.byKey(outcomeInPlayKey));
      await tester.pumpAndSettle();
      expect((await lastPitch()).outcome, Outcome.IN_PLAY);
    });

    testWidgets('dismissing it returns to the location step with nothing '
        'committed — the choice still takes a tap', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: 0.6));
      expect(find.byKey(outcomeInPlayKey), findsOneWidget);

      // Tap the scrim above the sheet.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();

      expect(find.byKey(outcomeInPlayKey), findsNothing);
      expect(find.text('Skip location'), findsOneWidget);
      expect(
        await stream(),
        hasLength(3),
        reason: 'bootstrap only (two lineups, top 1) — nothing committed',
      );

      // Re-confirming from the canvas reopens the sheet and commits.
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: 0.6));
      await tapText(tester, 'Ball');
      expect(find.text('1-0', findRichText: true), findsOneWidget);
    });
  });

  group('record last pitch (§11.1 v0.39)', () {
    // An in-play pitch opens the field surface (§15.1, DIA-008a); the offer
    // belongs to the loop's *return*, so these tests discard the play to get
    // back — the offer must survive the whole field-entry detour.
    Future<void> inPlayUnlocated(WidgetTester tester) async {
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapText(tester, 'In play');
      await commitMinimalPlay(tester);
    }

    testWidgets('no offer when the in-play pitch was located — there is '
        'nothing to fill in', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: 0.6));
      await tapText(tester, 'In play');
      await commitMinimalPlay(tester);

      expect(find.byKey(recordLastPitchKey), findsNothing);
    });

    testWidgets('X declines for good: the pitch stays honestly unlocated', (
      tester,
    ) async {
      await pumpLoop(tester);
      await inPlayUnlocated(tester);
      expect(find.byKey(recordLastPitchKey), findsOneWidget);

      await tester.tap(find.byKey(dismissLastPitchKey));
      await tester.pumpAndSettle();
      expect(find.byKey(recordLastPitchKey), findsNothing);

      final pitch = await lastPitch();
      expect(pitch.actualLocation, isNull);
    });

    testWidgets('the offer dies when the loop moves on — dismissal by '
        'proceeding, no tap spent on it', (tester) async {
      await pumpLoop(tester);
      await inPlayUnlocated(tester);
      expect(find.byKey(recordLastPitchKey), findsOneWidget);

      await tapText(tester, 'Jump here — no call'); // next pitch is underway
      expect(find.byKey(recordLastPitchKey), findsNothing);
    });

    testWidgets('starting the next call also removes it — the first type '
        'tap is already the choice to move on', (tester) async {
      await pumpLoop(tester);
      await inPlayUnlocated(tester);
      expect(find.byKey(recordLastPitchKey), findsOneWidget);

      await tapText(tester, 'Fastball');
      expect(find.byKey(recordLastPitchKey), findsNothing);
    });

    testWidgets('cancel backs out of location entry with the offer still '
        'standing', (tester) async {
      await pumpLoop(tester);
      await inPlayUnlocated(tester);
      await tester.tap(find.byKey(recordLastPitchKey));
      await tester.pumpAndSettle();

      await tapText(tester, 'Cancel');
      expect(find.byKey(recordLastPitchKey), findsOneWidget);
      final pitch = await lastPitch();
      expect(pitch.actualLocation, isNull, reason: 'nothing committed');
    });
  });

  group('record last pitch after a D3K (§11.1 v0.53)', () {
    /// Two called strikes, then a third pitch taken to the outcome sheet with
    /// **no location entered** and declared an uncaught third strike. The
    /// pitch commits here; what follows is only how the D3K ended.
    Future<void> d3kUnlocated(WidgetTester tester) async {
      for (var i = 0; i < 2; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Called strike');
      }
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kSwingingKey);
    }

    /// Capturing a bounce is **two** gestures, not one: a release in the dirt
    /// band hinges the canvas to the top-down plane, and a second release
    /// there places the depth. Both are needed, which is why this asserts the
    /// hinge in between — reaching the ground plane at all is what proves
    /// `onCommitBounce` is wired on this step.
    Future<void> placeBounceAt(WidgetTester tester, double fx) async {
      final area = find.byKey(zoneCanvasDrawingAreaKey);
      final topLeft = tester.getTopLeft(area);
      final size = tester.getSize(area);

      Future<void> longPressAt(double fy) async {
        final gesture = await tester.startGesture(
          topLeft + Offset(size.width * fx, size.height * fy),
        );
        await tester.pump(
          zoneCanvasArmDuration + const Duration(milliseconds: 50),
        );
        await gesture.up();
        await tester.pumpAndSettle();
      }

      await longPressAt(0.97);
      expect(find.text('IN THE DIRT'), findsOneWidget);
      await longPressAt(0.1);
    }

    // The four endings each reset the flow, and each has to carry the offer
    // through. They are separate resets in `pitch_flow`, so one test per
    // ending rather than one test and a loop over keys.
    for (final (name, key) in [
      ('out on the throw', d3kOutThrowKey),
      ('out on the tag', d3kOutTagKey),
      ('safe, wild pitch', d3kSafeWpKey),
      ('safe, passed ball', d3kSafePbKey),
    ]) {
      testWidgets('the offer stands after $name', (tester) async {
        await pumpLoop(tester);
        await d3kUnlocated(tester);
        await tapKey(tester, key);

        expect(find.byKey(recordLastPitchKey), findsOneWidget);
      });
    }

    testWidgets('and it survives the detour to the field — the longest way '
        'back to the loop', (tester) async {
      await pumpLoop(tester);
      await d3kUnlocated(tester);
      await tapKey(tester, d3kFieldKey);
      // A D3K opens a pitch-anchored draft, so Leave field closes it and
      // records nothing.
      await tapKey(tester, fieldLeaveKey);

      expect(find.byKey(recordLastPitchKey), findsOneWidget);
    });

    testWidgets('no offer when the D3K pitch was located — the guard against '
        'arming this for every pitch', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 2; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Called strike');
      }
      await tapText(tester, 'Jump here — no call');
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: -0.3));
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kSwingingKey);
      await tapKey(tester, d3kSafeWpKey);

      expect(find.byKey(recordLastPitchKey), findsNothing);
    });

    testWidgets('taking it corrects the committed pitch (§6) rather than '
        'writing a second one', (tester) async {
      await pumpLoop(tester);
      await d3kUnlocated(tester);
      await tapKey(tester, d3kSafeWpKey);
      await tapKey(tester, recordLastPitchKey);
      await placeActualAt(tester, ZoneCoord(x: 0.2, y: 0.4));

      final pitch = await lastPitch();
      expect(pitch.actualLocation, isNotNull);
      expect(pitch.bounceLocation, isNull);

      final visible = await stream();
      expect(
        visible.where((e) => e.type == 'PitchThrown'),
        hasLength(3),
        reason: 'a correction replaces in place — three pitches, not four',
      );
    });

    testWidgets('the bounce hinge is available here: a third strike in the '
        'dirt is the case that motivates the offer', (tester) async {
      await pumpLoop(tester);
      await d3kUnlocated(tester);
      await tapKey(tester, d3kSafeWpKey);
      await tapKey(tester, recordLastPitchKey);
      await placeBounceAt(tester, 0.55);

      final pitch = await lastPitch();
      expect(pitch.bounceLocation, isNotNull);
      expect(
        pitch.actualLocation,
        isNull,
        reason: '§4.1: the two are mutually exclusive',
      );
    });
  });

  group('forcedAdvances (§11.3)', () {
    const reason = RunnerAdvanceReason.WALK;

    test('bases empty: only the batter moves', () {
      final advances = forcedAdvances(BaseState.empty, 'b1', reason);
      expect(advances, hasLength(1));
      expect((advances.single.runnerId, advances.single.to), ('b1', 1));
    });

    test('runner on first is forced; runner on third alone is not', () {
      final advances = forcedAdvances(
        const BaseState(first: 'r1', third: 'r3'),
        'b1',
        reason,
      );
      expect(advances.map((a) => a.runnerId).toList(), ['r1', 'b1']);
      expect(advances.first.to, 2);
    });

    test('bases loaded: everyone forced, lead runner first so no placement '
        'overwrites an occupant', () {
      final advances = forcedAdvances(
        const BaseState(first: 'r1', second: 'r2', third: 'r3'),
        'b1',
        reason,
      );
      expect(advances.map((a) => a.runnerId).toList(), [
        'r3',
        'r2',
        'r1',
        'b1',
      ]);
      expect(advances.first.to, 4); // the forced-in run
    });
  });

  group('without wristbands (§10.2): a call but no code', () {
    setUp(() {
      container.dispose();
      container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) {
            final db = AppDatabase(NativeDatabase.memory());
            ref.onDispose(db.close);
            return db;
          }),
          teamCallConfigProvider.overrideWithValue(
            StubTeamCallConfig.noWristbandConfig(),
          ),
        ],
      );
    });

    testWidgets('the checkmark stands alone in the code slot and still '
        'advances the loop with full intent', (tester) async {
      await pumpLoop(tester);

      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5)); // coarse: c2r2
      expect(find.byKey(callScreenCodeKey), findsNothing);
      expect(find.byKey(callScreenPitchThrownKey), findsOneWidget);

      await tester.tap(find.byKey(callScreenPitchThrownKey));
      await tester.pumpAndSettle();
      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');

      final pitch = await lastPitch();
      expect(pitch.intendedType, 'ff');
      expect(pitch.intendedZoneId, 'c2r2');
      expect(pitch.intendedLocation!.x, closeTo(0, 1e-9));
      expect(pitch.intendedLocation!.y, closeTo(0.5, 1e-9));
    });
  });

  group('the dropped third strike (§11.3 v0.46)', () {
    /// Two called strikes, then open the outcome sheet on the third pitch.
    Future<void> toThirdStrikeSheet(WidgetTester tester) async {
      for (var i = 0; i < 2; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Called strike');
      }
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
    }

    testWidgets('it lives on the outcome sheet, beside In play — an outcome '
        'that opens a surface, not a note on a strikeout', (tester) async {
      await pumpLoop(tester);
      await toThirdStrikeSheet(tester);
      expect(find.byKey(outcomeD3kKey), findsOneWidget);
    });

    testWidgets('absent at one strike, and absent when the rules prevent her '
        'running', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Jump here — no call');
      await tapText(tester, 'Skip location');
      expect(find.byKey(outcomeD3kKey), findsNothing, reason: '0 strikes');
      await tapText(tester, 'Called strike');

      // Put a runner on first: now she may not run with fewer than two out.
      for (var i = 0; i < 4; i++) {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, 'Ball');
      }
      await toThirdStrikeSheet(tester);
      expect(find.byKey(outcomeD3kKey), findsNothing);
    });

    testWidgets('out at first: no out is ever written and then voided — it '
        'is recorded once, as 2-3', (tester) async {
      await pumpLoop(tester);
      await toThirdStrikeSheet(tester);
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kSwingingKey);
      await tapKey(tester, d3kOutThrowKey);

      final events = await stream();
      expect(
        events.where((e) => e.type == 'VoidEvent'),
        isEmpty,
        reason: 'declaring it up front leaves nothing to undo',
      );
      expect(container.read(gameControllerProvider).value!.outs, 1);
      final out = RunnerOut.fromJson(
        events.lastWhere((e) => e.type == 'RunnerOut').payload,
      );
      expect(out.how, How.STRIKEOUT_D3_K_THROW);
      final scoring = foldOfficialScoring(events);
      expect(scoring.putoutsByPosition, {3: 1});
      expect(scoring.assistsByPosition, {2: 1});
      expect(scoring.strikeoutsByPitcher.values.single, 1);
    });

    testWidgets('safe on a passed ball: the §13.2 pair, no out, no error', (
      tester,
    ) async {
      await pumpLoop(tester);
      await toThirdStrikeSheet(tester);
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kCalledKey);
      await tapKey(tester, d3kSafePbKey);

      final state = container.read(gameControllerProvider).value!;
      expect(state.outs, 0);
      expect(state.bases.first, isNotNull);
      final scoring = foldOfficialScoring(await stream());
      expect(scoring.passedBalls, 1);
      expect(scoring.errors, isEmpty);
      expect(scoring.strikeoutsByPitcher.values.single, 1);
    });

    testWidgets('the strike kind is kept: a called third strike stays called', (
      tester,
    ) async {
      await pumpLoop(tester);
      await toThirdStrikeSheet(tester);
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kCalledKey);
      await tapKey(tester, d3kSafeWpKey);

      final pitch = PitchThrown.fromJson(
        (await stream()).lastWhere((e) => e.type == 'PitchThrown').payload,
      );
      expect(pitch.outcome, Outcome.CALLED_STRIKE);
    });

    testWidgets('backing out of the strike-kind question records nothing', (
      tester,
    ) async {
      await pumpLoop(tester);
      final before = (await stream()).length;
      await toThirdStrikeSheet(tester);
      await tapKey(tester, outcomeD3kKey);
      // Dismiss the dialog by tapping the barrier.
      await tester.tapAt(const Offset(5, 5));
      await tester.pumpAndSettle();
      expect((await stream()).length, before + 2, reason: 'the two strikes');
    });
  });

  group('the rail and the batter strip (DIA-021)', () {
    String status(WidgetTester tester) =>
        tester.widget<Text>(find.byKey(railStatusKey)).data!;

    testWidgets('two stops, the second live from the start, and no Skip call '
        '— jumping drops the call and opens the zone', (tester) async {
      await pumpLoop(tester);

      expect(find.text('Skip call'), findsNothing);
      expect(find.textContaining('Yell it, then'), findsOneWidget);
      expect(status(tester), 'PITCH 1 · CALL');

      await tapText(tester, 'Fastball');
      await tapText(tester, 'Jump here — no call');

      expect(find.byType(CallScreen), findsNothing);
      expect(container.read(pitchFlowProvider).step, PitchStep.actual);
      expect(container.read(pitchFlowProvider).intent, isNull);
      expect(container.read(callDraftProvider).hasType, isFalse);
      expect(find.text('No call'), findsOneWidget);
      expect(status(tester), 'PITCH 1 · RECORD');

      await tapText(tester, 'Skip location');
      await tapText(tester, 'Ball');
      expect((await lastPitch()).intendedZoneId, isNull);
    });

    testWidgets('the pitch number counts this plate appearance, and starts '
        'over for the next batter', (tester) async {
      await pumpLoop(tester);
      Future<void> pitch(String outcome) async {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, outcome);
      }

      await pitch('Ball');
      await pitch('Foul');
      expect(status(tester), 'PITCH 3 · CALL');

      await pitch('Called strike');
      await pitch('Called strike');
      expect(status(tester), 'PITCH 1 · CALL', reason: 'a strikeout ends it');
    });

    testWidgets('once the ✓ freezes the call, the first stop echoes it in '
        'words', (tester) async {
      await pumpLoop(tester);
      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5));
      final code = tester.widget<Text>(find.byKey(callScreenCodeKey)).data;
      await tapKey(tester, callScreenPitchThrownKey);

      expect(find.text('Fastball · Middle · #$code'), findsOneWidget);
    });

    testWidgets('Discard pitch on the location step drops the call and '
        'writes nothing (DIA-021b)', (tester) async {
      await pumpLoop(tester);
      final before = (await stream()).length;

      await tapText(tester, 'Fastball');
      await tapCanvasAt(tester, ZoneCoord(x: 0, y: 0.5));
      await tapKey(tester, callScreenPitchThrownKey);
      await tapText(tester, 'Discard pitch');

      expect(find.byType(CallScreen), findsOneWidget);
      expect(container.read(callDraftProvider).hasType, isFalse);
      expect(container.read(pitchFlowProvider).intent, isNull);
      expect(find.text('Discard pitch'), findsNothing, reason: 'nothing left');
      expect((await stream()).length, before);
    });

    testWidgets('BATS writes the side each pitch records, and the next batter '
        'does not inherit a flip', (tester) async {
      await pumpLoop(tester);
      await tapKey(tester, batsLeftKey);

      Future<void> pitch(String outcome) async {
        await tapText(tester, 'Jump here — no call');
        await tapText(tester, 'Skip location');
        await tapText(tester, outcome);
      }

      await pitch('Ball');
      expect((await lastPitch()).batterSide, BatterSide.L);
      for (var i = 0; i < 3; i++) {
        await pitch('Called strike');
      }

      expect(container.read(batterSideProvider), BatterSide.R);
      await pitch('Ball');
      final next = await lastPitch();
      expect(next.batterId, 'opp-2');
      expect(next.batterSide, BatterSide.R);
    });

    test(
      'a batter back up starts on the side her last pitch recorded',
      () async {
        await container.read(gameControllerProvider.future);
        final game = container.read(gameControllerProvider.notifier);
        await game.append(
          type: 'PitchThrown',
          payload: PitchThrown(
            pitcherId: 'p',
            batterId: 'opp-1',
            batterSide: BatterSide.L,
            outcome: Outcome.IN_PLAY,
          ).toJson(),
        );
        expect(container.read(dueBatterProvider), 'opp-2');
        expect(container.read(batterSideProvider), BatterSide.R);

        expect(
          await container.read(lastBatterSideProvider('opp-1').future),
          BatterSide.L,
        );
        expect(
          await container.read(lastBatterSideProvider('opp-2').future),
          isNull,
          reason: 'no pitch yet, so the strip falls back to Right',
        );

        // Around the order once: she is due again, and starts on Left.
        for (var n = 2; n <= 9; n++) {
          await game.append(
            type: 'PitchThrown',
            payload: PitchThrown(
              pitcherId: 'p',
              batterId: 'opp-$n',
              batterSide: BatterSide.R,
              outcome: Outcome.IN_PLAY,
            ).toJson(),
          );
        }
        expect(container.read(dueBatterProvider), 'opp-1');
        await container.read(lastBatterSideProvider('opp-1').future);
        expect(container.read(batterSideProvider), BatterSide.L);
      },
    );

    testWidgets('FIELD is on the strip between pitches and gone once a pitch '
        'is underway', (tester) async {
      await pumpLoop(tester);
      expect(find.byKey(openIdleFieldKey), findsOneWidget);
      await tapText(tester, 'Jump here — no call');
      expect(find.byKey(openIdleFieldKey), findsNothing);
    });
  });
}
