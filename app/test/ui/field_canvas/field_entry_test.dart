import 'package:diamond/src/events/database/app_database.dart';
import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/field/field_profile.dart';
import 'package:diamond/src/game/game_controller.dart';
import 'package:diamond/src/game/game_session.dart';
import 'package:diamond/src/play/play_draft.dart';
import 'package:diamond/src/play/play_draft_controller.dart';
import 'package:diamond/src/play/play_journal_store.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:diamond/src/rules/play_line.dart';
import 'package:diamond/src/ui/dialog/dialog_parts.dart';
import 'package:diamond/src/ui/field_canvas/field_dialog.dart';
import 'package:diamond/src/ui/field_canvas/field_entry_surface.dart';
import 'package:diamond/src/ui/field_canvas/field_geometry.dart';
import 'package:diamond/src/ui/field_canvas/field_painter.dart';
import 'package:diamond/src/ui/field_canvas/play_chain_strip.dart';
import 'package:diamond/src/ui/field_canvas/review_card.dart';
import 'package:diamond/src/ui/field_canvas/trajectory_row.dart';
import 'package:diamond/src/ui/loop/count_hud.dart';
import 'package:diamond/src/ui/loop/outcome_step.dart';
import 'package:diamond/src/ui/loop/pitch_chrome.dart';
import 'package:diamond/src/ui/loop/pitch_loop_page.dart';
import 'package:diamond/src/ui/loop/play_log_sheet.dart';
import 'package:diamond/src/ui/theme/derive_scheme.dart';
import 'package:diamond/src/ui/theme/team_colors.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../shown.dart';

/// DIA-008a/b acceptance under §15.1 v0.43's grammar: the trajectory modal
/// first; the ball's path drawn (two taps, streak) or implied by the live
/// fielder drag with its what-happened popup; the batter runs on contact;
/// SAFE/OUT resolution at the approached base; the chain strip's chips; the
/// §15.4.2 prompt; atomic ✓ (§15.5); the journal restore; and the committed
/// play as one undo unit.
void main() {
  // One database across containers, so the restore tests can relaunch "the
  // app" (a fresh container) against surviving storage.
  late AppDatabase db;
  late ProviderContainer container;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    container = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWith((ref) => db)],
    );
  });
  tearDown(() async {
    container.dispose();
    await db.close();
  });

  /// A second launch of the app over the same database.
  ProviderContainer relaunch() {
    final next = ProviderContainer(
      overrides: [appDatabaseProvider.overrideWith((ref) => db)],
    );
    addTearDown(next.dispose);
    return next;
  }

  Future<void> pumpLoop(WidgetTester tester, {ProviderContainer? into}) async {
    tester.view.physicalSize = const Size(1200, 1600);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: into ?? container,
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

  Future<List<GameEvent>> stream({ProviderContainer? from}) {
    final c = from ?? container;
    final session = c.read(gameSessionProvider);
    return c.read(eventStoreProvider).readStream(session.gameId);
  }

  /// Fastest path to the field surface: skip call, skip location, "In play".
  /// Arrives with the trajectory modal open (§15.1 v0.43).
  Future<void> reachFieldSurface(WidgetTester tester) async {
    await tester.tap(find.text('Jump here — no call'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Skip location'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('In play'));
    await tester.pumpAndSettle();
    expect(find.byKey(fieldCanvasKey), findsOneWidget);
  }

  /// The rendered canvas's geometry, for aiming taps at world coordinates.
  FieldGeometry canvasGeometry(WidgetTester tester) => FieldGeometry(
    profile: FieldProfile.fastpitch12U,
    size: tester.getSize(find.byKey(fieldCanvasKey)),
  );

  Offset canvasTopLeft(WidgetTester tester) =>
      tester.getTopLeft(find.byKey(fieldCanvasKey));

  Offset worldPx(WidgetTester tester, FieldCoord world) =>
      canvasTopLeft(tester) + canvasGeometry(tester).toPx(world);

  Future<void> tapKey(WidgetTester tester, Key key) async {
    await tester.tap(find.byKey(key));
    await tester.pumpAndSettle();
  }

  Future<void> tapWorld(WidgetTester tester, FieldCoord world) async {
    await tester.tapAt(worldPx(tester, world));
    await tester.pumpAndSettle();
  }

  Future<void> drag(WidgetTester tester, Offset from, Offset to) async {
    final gesture = await tester.startGesture(from);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.moveTo(to);
    await tester.pump(const Duration(milliseconds: 50));
    await gesture.up();
    await tester.pumpAndSettle();
  }

  FieldCoord standardSpot(int position) =>
      standardFielderSpots(FieldProfile.fastpitch12U)[position]!;

  /// Drags [position] from her standard spot to where she made the play.
  Future<void> dragFielder(
    WidgetTester tester,
    int position,
    FieldCoord to,
  ) async {
    await drag(
      tester,
      worldPx(tester, standardSpot(position)),
      worldPx(tester, to),
    );
  }

  /// A throw: from the holder's current spot to the receiver's spot.
  Future<void> dragBall(
    WidgetTester tester,
    FieldCoord from,
    FieldCoord to,
  ) async {
    await drag(tester, worldPx(tester, from), worldPx(tester, to));
  }

  /// Drags the token at [fromBase] and releases it on [target] at [toBase]:
  /// the SAFE pill, the OUT pill, or the base itself (also safe).
  /// [originFrom] names the base the play found her on when she is still
  /// in motion (the walk-up), since the token renders partway up the line.
  Future<void> dragToken(
    WidgetTester tester,
    int fromBase,
    int toBase, {
    String target = 'safe',
    int? originFrom,
  }) async {
    final geometry = canvasGeometry(tester);
    final release = switch (target) {
      'out' => geometry.outAffordanceCenter(toBase),
      'safe' => geometry.safeAffordanceCenter(toBase),
      _ => toBase == 4 ? geometry.plate : geometry.baseCenter(toBase),
    };
    // A runner a batted ball found on base and nothing has moved stands
    // off her bag (§15.1 v0.73); nobody's leg ends where she stands.
    final draft = container.read(playDraftProvider).valueOrNull;
    final leading =
        (originFrom == null || originFrom == fromBase) &&
        draft != null &&
        draft.battedBall &&
        !draft.entries.any((e) => e is LegEntry && e.to == fromBase);
    await drag(
      tester,
      canvasTopLeft(tester) +
          geometry.runnerTokenCenter(
            base: fromBase,
            origin: originFrom,
            inMotion: originFrom != null,
            leading: leading,
          ),
      canvasTopLeft(tester) + release,
    );
  }

  /// Taps the pending force play's SAFE or OUT pill at [base].
  Future<void> tapPill(
    WidgetTester tester,
    int base, {
    bool out = false,
  }) async {
    final geometry = canvasGeometry(tester);
    final center = out
        ? geometry.outAffordanceCenter(base)
        : geometry.safeAffordanceCenter(base);
    await tester.tapAt(canvasTopLeft(tester) + center);
    await tester.pumpAndSettle();
  }

  /// Runs a fixture's gesture script asserting the DIA-008 tap budget: the
  /// list length IS the field-gesture count the ticket documents.
  Future<void> runGestures(
    int budget,
    List<Future<void> Function()> gestures,
  ) async {
    expect(gestures, hasLength(budget), reason: 'ticket tap budget');
    for (final gesture in gestures) {
      await gesture();
    }
  }

  group('reaching the field surface (§11.1: in_play → FIELD)', () {
    testWidgets('the trajectory modal opens with the surface; canvas '
        'touches bring it back until answered (§15.1 v0.43)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      expect(find.text('How was it hit?'), findsOneWidget);

      // Wave it away; the canvas just re-asks.
      await tester.tapAt(const Offset(20, 20));
      await tester.pumpAndSettle();
      expect(find.text('How was it hit?'), findsNothing);
      expect(
        tester.widget<FilledButton>(find.byKey(fieldCommitKey)).onPressed,
        isNull,
      );

      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      expect(find.text('How was it hit?'), findsOneWidget);

      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      expect(find.text('How was it hit?'), findsNothing);
      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      expect(find.text('128 ft'), findsOneWidget);
    });
  });

  group('the drawn path (§15.1 v0.43: two taps, the streak)', () {
    testWidgets('first tap = first bounce, second = where it ended up; '
        'later taps adjust the end', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));

      await tapWorld(tester, FieldCoord(x: -60, y: 140));
      expect(find.text('152 ft'), findsOneWidget); // √(60²+140²)

      await tapWorld(tester, FieldCoord(x: -70, y: 160));
      final label = tester.widget<Text>(find.byKey(fieldDistanceKey)).data!;
      expect(label, '152 ft → 175 ft');

      await tapWorld(tester, FieldCoord(x: -75, y: 165));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.landing.x, closeTo(-60, 2));
      expect(ball.landing.y, closeTo(140, 2));
      expect(ball.endedAt!.x, closeTo(-75, 2));
      expect(ball.endedAt!.y, closeTo(165, 2));
      expect(ball.trajectory, Trajectory.GROUND);
    });

    testWidgets('a landing on the fence spline suggests off-the-wall '
        '(§15.1)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));

      expect(find.byKey(offWallChipKey), findsNothing);
      await tapWorld(tester, FieldCoord(x: 0, y: 208));
      expect(find.byKey(offWallChipKey), findsOneWidget);

      await tapKey(tester, offWallChipKey);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.offWall, isTrue);
    });
  });

  group(
    'the fielder drag (§15.1 v0.43: play implied, popup disambiguates)',
    () {
      testWidgets('drag 8 to the ball, Caught: the walk-up voids and the fly '
          'out records itself — four gestures, done', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);

        await runGestures(4, [
          () => tapKey(tester, trajectoryKey(Trajectory.FLY)),
          () => dragFielder(tester, 8, FieldCoord(x: 30, y: 160)),
          () => tapKey(tester, fielderPlayKey('caught')),
          () => tapKey(tester, fieldCommitKey),
        ]);

        final events = await stream();
        expect(events.map((e) => e.type), isNot(contains('RunnerAdvance')));
        final ball = BallInPlay.fromJson(
          events.lastWhere((e) => e.type == 'BallInPlay').payload,
        );
        expect(ball.landing.x, closeTo(30, 2));
        expect(ball.landingIsCaught, isTrue);

        final touchEvent = events.lastWhere((e) => e.type == 'FielderTouch');
        final touch = FielderTouch.fromJson(touchEvent.payload);
        expect(touch.touchType, TouchType.CAUGHT);
        expect(touch.position, 8);
        expect(touch.location!.x, closeTo(30, 2));

        final out = events.lastWhere((e) => e.type == 'RunnerOut');
        expect(out.payload['how'], 'fly_out');
        expect(out.payload['putoutTouchId'], touchEvent.id);
        expect(container.read(gameControllerProvider).value!.outs, 1);
      });

      testWidgets('ground ball popup offers the ground menu; Missed records '
          'a touch, and her reach asks hit or error (DIA-025)', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.GROUND));

        await dragFielder(tester, 4, FieldCoord(x: 30, y: 95));
        for (final label in [
          'Fielded',
          'Bobbled',
          'Booted',
          'Missed',
          'Deflected',
        ]) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        expect(find.byKey(fielderPlayKey('caught')), findsNothing);
        await tapKey(tester, fielderPlayKey('missed_catch'));
        await tapKey(tester, fieldCommitKey);

        // A misplay opened the play, so the ✓ asks what put her on.
        expect(find.text('BATTER SAFE AT 1ST — HOW?'), findsOneWidget);
        await tapKey(tester, safeChipKey('error-fielding-4'));

        final events = await stream();
        final touch = FielderTouch.fromJson(
          events.lastWhere((e) => e.type == 'FielderTouch').payload,
        );
        expect(touch.position, 4);
        expect(touch.touchType, TouchType.MISSED_CATCH);
        final scoring = foldOfficialScoring(events);
        expect(scoring.batterOutcomes.single.scoring, 'reached_on_error');
        expect(scoring.errors.single.position, 4);
        expect(scoring.errors.single.kind, OfficialErrorKind.fielding);
      });

      testWidgets('a missed grounder can still be a hit: the scorer says so '
          'at the ✓, and nothing is charged', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.GROUND));
        await dragFielder(tester, 6, FieldCoord(x: -40, y: 90));
        await tapKey(tester, fielderPlayKey('missed_catch'));
        await tapKey(tester, fieldCommitKey);
        await tapKey(tester, safeChipKey('hit'));

        final scoring = foldOfficialScoring(await stream());
        expect(scoring.batterOutcomes.single.scoring, 'single');
        expect(scoring.errors, isEmpty);
      });

      testWidgets('after Misplayed the CF picks it up — no throw from the RF '
          'is invented (v0.64)', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.POPUP));
        await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
        await tapKey(tester, fielderPlayKey('booted')); // Misplayed
        await dragFielder(tester, 8, FieldCoord(x: 50, y: 128));
        await tapKey(tester, fielderPlayKey('fielded'));
        await tapWorld(tester, standardSpot(6)); // CF throws to second

        final touches = [
          for (final e
              in container.read(playDraftProvider).valueOrNull!.entries)
            if (e is TouchEntry) (e.position, e.touchType),
        ];
        expect(touches, [
          (9, TouchType.BOOTED),
          (8, TouchType.FIELDED),
          (6, TouchType.RECEIVED_THROW),
        ]);
      });

      testWidgets('after Misplayed, an RF who did recover it is a tap: '
          'Fielded, where the ball lies', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.POPUP));
        await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
        await tapKey(tester, fielderPlayKey('booted')); // Misplayed
        await tapWorld(tester, FieldCoord(x: 40, y: 115)); // tap the RF
        await tapKey(tester, fielderPlayKey('fielded'));
        await tapWorld(tester, standardSpot(6)); // and she throws to SS

        final touches = [
          for (final e
              in container.read(playDraftProvider).valueOrNull!.entries)
            if (e is TouchEntry) (e.position, e.touchType),
        ];
        expect(touches, [
          (9, TouchType.BOOTED),
          (9, TouchType.FIELDED),
          (6, TouchType.RECEIVED_THROW),
        ]);
      });

      testWidgets('a grounder booted in the infield still leaves the ball at '
          'her feet: the next tap is her throw', (tester) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.GROUND));
        await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
        await tapKey(tester, fielderPlayKey('booted'));
        await tapWorld(tester, standardSpot(3));

        final touches = [
          for (final e
              in container.read(playDraftProvider).valueOrNull!.entries)
            if (e is TouchEntry) (e.position, e.touchType),
        ];
        expect(touches, [
          (6, TouchType.BOOTED),
          (6, TouchType.FIELDED), // her pickup, minted by the throw
          (3, TouchType.RECEIVED_THROW),
        ]);
      });

      testWidgets('a ball in the air offers Caught, Missed catch, Misplayed, '
          'Fielded — and once it is down, Fielded or Misplayed', (
        tester,
      ) async {
        await pumpLoop(tester);
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryKey(Trajectory.POPUP));

        await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
        for (final label in [
          'Caught',
          'Missed catch',
          'Misplayed',
          'Fielded',
        ]) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        expect(find.text('Missed'), findsNothing);
        expect(find.text('Deflected'), findsNothing);
        await tapKey(tester, fielderPlayKey('booted'));

        // Misplayed leaves the ball loose (v0.64), so the CF coming over is
        // playing a ball that is already down — no tap on the RF needed.
        await dragFielder(tester, 8, FieldCoord(x: 50, y: 125));
        expect(find.text('Caught'), findsNothing);
        expect(find.text('Missed catch'), findsNothing);
        expect(find.text('Fielded'), findsOneWidget);
        expect(find.text('Misplayed'), findsOneWidget);
      });
    },
  );

  group('throws (§15.1 v0.43: tap while the ball is held)', () {
    testWidgets('with the ball secured, tapping another fielder throws to '
        'her — received_throw at her spot, ball route drawn', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('fielded'));

      await tapWorld(tester, standardSpot(3)); // the throw, one tap
      // No popup: a throw is not a new play on the ball. The force play's
      // SAFE/OUT pair is up instead — she beat it.
      expect(find.byKey(fielderPlayKey('fielded')), findsNothing);
      // v0.56: SAFE asks the same question the drag does, and a throw on
      // the chain puts "the throw was wild" and "dropped the throw" on the
      // menu — so the routine answer is a tap rather than a collapse.
      await tapPill(tester, 1);
      await tapKey(tester, safeChipKey('hit'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches, hasLength(2));
      expect(touches.last.payload['touchType'], 'received_throw');
      expect(touches.last.payload['position'], 3);
      final location = touches.last.payload['location'] as Map<String, dynamic>;
      expect(location['x'] as double, closeTo(standardSpot(3).x, 2));
    });

    testWidgets('Deflected on a grounder: it hit her and caromed away — a '
        'touch, no error, and the ball is loose (§13.2)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));

      await dragFielder(tester, 5, FieldCoord(x: -55, y: 85));
      expect(find.text('Deflected'), findsOneWidget);
      await tapKey(tester, fielderPlayKey('deflected'));

      // Loose, so the next fielder is playing the ball, not receiving it.
      await tapWorld(tester, standardSpot(6));
      expect(find.byKey(fielderPlayKey('fielded')), findsOneWidget);
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches, hasLength(2));
      expect(touches.first.payload['touchType'], 'deflected');
      expect(touches.first.payload['position'], 5);
      // Her reach stands as a hit: a deflection is not a misplay, so it
      // never claims the batter's provisional reach (§13.2).
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);
      expect(advance.to, 1);
    });

    testWidgets('Deflected is not offered in the air', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      expect(find.text('Deflected'), findsNothing);
      expect(find.text('Caught'), findsOneWidget);
    });

    testWidgets('the simple 6-3: field it, throw to first, OUT — five '
        'gestures, no runner dragging at all', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);

      await runGestures(5, [
        () => tapKey(tester, trajectoryKey(Trajectory.GROUND)),
        () => dragFielder(tester, 6, FieldCoord(x: -40, y: 90)),
        () => tapKey(tester, fielderPlayKey('fielded')),
        () => tapWorld(tester, standardSpot(3)), // the throw
        () => tapPill(tester, 1, out: true), // the force play, resolved
      ]);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final tail = events.sublist(events.length - 4);
      expect(tail.map((e) => e.type), [
        'BallInPlay',
        'FielderTouch',
        'FielderTouch',
        'RunnerOut',
      ]);
      expect(tail[1].payload['touchType'], 'fielded');
      expect(tail[2].payload['touchType'], 'received_throw');
      expect(tail[3].payload['how'], 'force');
      expect(tail[3].payload['putoutTouchId'], tail[2].id);
      expect(container.read(gameControllerProvider).value!.outs, 1);
      expect(container.read(gameControllerProvider).value!.bases.first, isNull);
    });

    testWidgets('a drop leaves the ball at her feet; one tap on her says it '
        'caromed, and then the next fielder is picking it up', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 10, y: 150));
      await tapKey(tester, fielderPlayKey('dropped'));

      // A drop leaves the ball at her feet, so Diamond shows CF holding it
      // and the next fielder tapped would be receiving a throw. It caromed
      // away instead — one tap on CF says so, and the ball is loose again
      // (§15.1 v0.56). That gesture is the whole escape hatch for a
      // possession Diamond inferred wrongly.
      await tapWorld(tester, FieldCoord(x: 10, y: 150)); // where she stands
      // LF coming over is now a pickup, not a reception — the popup asks,
      // and it no longer offers to catch a ball that is already down.
      await tapWorld(tester, standardSpot(7));
      expect(find.text('Caught'), findsNothing);
      expect(find.byKey(fielderPlayKey('fielded')), findsOneWidget);
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapKey(tester, fieldCommitKey);
      // The drop opened the play, so the ✓ asks what it cost before it
      // commits, and the answer names the charge (§13.2 v0.56).
      await tapKey(tester, safeChipKey('error-fielding-8'));

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches, hasLength(2));
      expect(touches.last.payload['touchType'], 'fielded');
      expect(touches.last.payload['position'], 7);
    });
  });

  group('the play log (DIA-024b)', () {
    testWidgets('a committed play is readable from the top bar, in the '
        "scorer's own words", (tester) async {
      await pumpLoop(tester);
      // Empty before anything is scored, and it says so rather than
      // opening a blank box.
      await tapKey(tester, countHudLogKey);
      expect(find.byKey(playLogEmptyKey), findsOneWidget);
      await tapKey(tester, playLogCloseKey);

      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('booted'));
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-fielding-6'));

      // The point of the whole ticket: what she just entered, said back to
      // her, without leaving the loop or reading the database.
      await tapKey(tester, countHudLogKey);
      expect(find.byKey(playLogKey), findsOneWidget);
      expect(
        find.textContaining('On a fielding error by the SS'),
        findsOneWidget,
      );
      await tapKey(tester, playLogCloseKey);

      // A second play, to pin the order. A scorebook reads top to bottom
      // because the state carries forward — backwards, a runner scores
      // above the advance that put her in position to (Mark, 2026-10-12).
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      await tapKey(tester, fieldCommitKey);

      await tapKey(tester, countHudLogKey);
      final rendered = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byKey(playLogKey),
              matching: find.byType(Text),
            ),
          )
          .map((t) => t.data)
          .whereType<String>()
          .toList();
      expect(rendered, hasLength(2));
      expect(rendered.first, contains('On a fielding error by the SS'));
      expect(rendered.last, contains('singled to left-center'));
    });

    testWidgets("a run's rulings show under its play, read-only, and an "
        'override reads as edited (§13.5, DIA-010)', (tester) async {
      await pumpLoop(tester);
      final game = container.read(gameControllerProvider.notifier);
      final pitch = await game.append(
        type: 'PitchThrown',
        payload: PitchThrown(
          pitcherId: 'p1',
          batterId: 'b1',
          batterSide: BatterSide.R,
          outcome: Outcome.IN_PLAY,
        ).toJson(),
      );
      await game.append(
        type: 'BallInPlay',
        payload: BallInPlay(
          pitchEventId: pitch.id,
          fair: true,
          trajectory: Trajectory.LINE,
          landing: FieldCoord(x: -45, y: 120),
          landingIsCaught: false,
        ).toJson(),
      );
      final run = await game.append(
        type: 'RunnerAdvance',
        payload: RunnerAdvance(
          runnerId: 'r3',
          from: 3,
          to: 4,
          reason: RunnerAdvanceReason.BATTED_BALL,
        ).toJson(),
      );
      await game.append(
        type: 'RunnerAdvance',
        payload: RunnerAdvance(
          runnerId: 'b1',
          from: 0,
          to: 1,
          reason: RunnerAdvanceReason.BATTED_BALL,
        ).toJson(),
      );
      await tester.pumpAndSettle();

      // Derived: a clean single scores her, earned, and the RBI is b1's.
      await tapKey(tester, countHudLogKey);
      expect(
        find.text('r3 · earned · RBI b1', findRichText: true),
        findsOneWidget,
      );
      // Nothing to tap: the log reads rulings, it does not enter them.
      expect(
        find.ancestor(
          of: find.byKey(playLogRunKey(run.id)),
          matching: find.byType(InkWell),
        ),
        findsNothing,
      );
      await tapKey(tester, playLogCloseKey);

      // An override, as the play's entry will write it, reads as edited.
      await game.append(
        type: 'EarnedRunOverride',
        payload: EarnedRunOverride(runEventId: run.id, earned: false).toJson(),
      );
      await tester.pumpAndSettle();
      await tapKey(tester, countHudLogKey);
      expect(
        find.text('r3 · unearned · RBI b1 · edited', findRichText: true),
        findsOneWidget,
      );
    });
  });

  group('beyond the fence (§16.3)', () {
    testWidgets('a fair landing past the fence asks "Home run?" — Yes '
        'scores everyone aboard', (tester) async {
      await pumpLoop(tester);
      // A runner on first, so the home run is a two-run shot.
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
      await reachFieldSurface(tester);

      await runGestures(4, [
        () => tapKey(tester, trajectoryKey(Trajectory.FLY)),
        () => tapWorld(tester, FieldCoord(x: 0, y: 220)), // past the 210 CF
        () => tapKey(tester, beyondFenceKey('yes')),
        () => tapKey(tester, fieldCommitKey),
      ]);

      final events = await stream();
      final advances = events
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .toList();
      // The setup advance, then the two scoring legs — lead runner first.
      expect(advances.sublist(1).map((a) => (a.runnerId, a.from, a.to)), [
        ('r1', 1, 4),
        ('opp-1', 0, 4),
      ]);
      expect(
        advances
            .sublist(1)
            .every((a) => a.reason == RunnerAdvanceReason.BATTED_BALL),
        isTrue,
      );

      final state = container.read(gameControllerProvider).value!;
      expect(state.runsByTeam['opp'], 2);
      expect(state.bases.first, isNull);
      expect(state.bases.second, isNull);
      expect(state.bases.third, isNull);
      expect(state.outs, 0);
    });

    testWidgets('a landing inside the fence never asks', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: 0, y: 180));
      expect(find.text('Home run?'), findsNothing);
    });

    testWidgets('No proceeds as a normal play — the landing stands and the '
        'walk-up is untouched', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: 0, y: 220));
      await tapKey(tester, beyondFenceKey('no'));
      await tapKey(tester, fieldCommitKey);

      final committed = await stream();
      final ball = BallInPlay.fromJson(
        committed.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.landing.y, closeTo(220, 2));
      final walkUp = RunnerAdvance.fromJson(committed.last.payload);
      expect(walkUp.to, 1, reason: 'the ordinary walk-up, nothing awarded');
      expect(
        container.read(gameControllerProvider).value!.runsByTeam['opp'] ?? 0,
        0,
      );
    });

    testWidgets('landed in the park, ended up over the fence: asks '
        '"Ground rule double?" — Yes awards two bases apiece', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: 0, y: 170)); // lands in the park
      expect(find.text('Home run?'), findsNothing);

      await tapWorld(tester, FieldCoord(x: 0, y: 220)); // bounces over
      expect(find.text('Ground rule double?'), findsOneWidget);
      await tapKey(tester, beyondFenceKey('yes'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advance = RunnerAdvance.fromJson(events.last.payload);
      expect(advance.runnerId, 'opp-1');
      expect(advance.to, 2);
      expect(advance.reason, RunnerAdvanceReason.GROUND_RULE);
      expect(
        container.read(gameControllerProvider).value!.bases.second,
        'opp-1',
      );
    });
  });

  group('the ball decides what can happen next (§15.1 v0.43)', () {
    testWidgets('once it has been touched it is a ball on the ground: no '
        'catching it, whatever it was off the bat', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      expect(find.text('Caught'), findsOneWidget);
      await tapKey(tester, fielderPlayKey('dropped'));

      await tapWorld(tester, FieldCoord(x: 20, y: 170)); // CF does not have it
      await tapWorld(tester, standardSpot(9));
      expect(find.text('Caught'), findsNothing);
      expect(find.text('Fielded'), findsOneWidget);
      // Mark, 2026-09-04: outfielders can't deflect, they can only miss.
      expect(find.text('Deflected'), findsNothing);
    });

    testWidgets('a liner caroms: deflected off the pitcher, still in the '
        'air, caught by the shortstop for the out', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));

      await dragFielder(tester, 1, FieldCoord(x: 2, y: 44));
      expect(find.text('Deflected'), findsOneWidget);
      await tapKey(tester, fielderPlayKey('deflected'));

      // Off the glove and still up: the shortstop can catch it.
      await tapWorld(tester, standardSpot(6));
      expect(find.text('Caught'), findsOneWidget);
      await tapKey(tester, fielderPlayKey('caught'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches.map((e) => e.payload['touchType']), [
        'deflected',
        'caught',
      ]);
      // The catch retires her wherever it happened — but the ball was not
      // caught where it came down, so the wire field stays honest.
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.landingIsCaught, isFalse);
      final out = events.lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'fly_out');
      expect(out.payload['putoutTouchId'], touches.last.id);
      expect(events.map((e) => e.type), isNot(contains('RunnerAdvance')));
    });

    testWidgets('a fly ball is never deflected — one fielder touching it '
        'and another catching it is two fielders on one ball', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      await dragFielder(tester, 5, FieldCoord(x: -30, y: 50));
      expect(find.text('Caught'), findsOneWidget);
      expect(find.text('Deflected'), findsNothing);
    });

    testWidgets('dropping a runner on the base she already occupies is not '
        'a move — no from==to leg, and she settles', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));

      // She is walking up to first; drag her onto first.
      await dragToken(tester, 1, 1, originFrom: 0);
      expect(find.text('Safe at 1B — how?'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advances = events
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .toList();
      expect(advances, hasLength(1), reason: 'the walk-up, and only that');
      expect(advances.single.from, 0);
      expect(advances.single.to, 1);
      expect(
        container.read(gameControllerProvider).value!.bases.first,
        'opp-1',
      );
    });
  });

  group('the batter runs on contact (§15.1 v0.43)', () {
    testWidgets('a clean single is trajectory + tap + ✓ — the walk-up '
        'commits by itself and the loop returns', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);

      await runGestures(3, [
        () => tapKey(tester, trajectoryKey(Trajectory.LINE)),
        () => tapWorld(tester, FieldCoord(x: 110, y: 150)), // inside the yard
        () => tapKey(tester, fieldCommitKey),
      ]);

      expect(find.byKey(fieldCanvasKey), findsNothing);
      expect(find.text('Jump here — no call'), findsOneWidget);

      final events = await stream();
      final types = events.map((e) => e.type).toList();
      expect(types.sublist(types.length - 3), [
        'PitchThrown',
        'BallInPlay',
        'RunnerAdvance',
      ]);
      final advance = RunnerAdvance.fromJson(events.last.payload);
      expect(advance.runnerId, 'opp-1');
      expect(advance.from, 0);
      expect(advance.to, 1);
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);

      final state = container.read(gameControllerProvider).value!;
      expect(state.bases.first, 'opp-1');

      // The journal is spent (§15.5); the standing offer survives the play
      // (§11.1 v0.39).
      final session = container.read(gameSessionProvider);
      expect(
        await container.read(playJournalStoreProvider).load(session.gameId),
        isNull,
      );
      expect(find.byKey(recordLastPitchKey), findsOneWidget);
    });

    testWidgets('with first occupied the walk-up cascades — the whole chain '
        'moves with zero drags', (tester) async {
      await pumpLoop(tester);

      // Walk opp-1 aboard: four skipped-entry balls (§11.3 auto-applies the
      // forced advance).
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.text('Jump here — no call'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip location'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ball'));
        await tester.pumpAndSettle();
      }

      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: 60, y: 110));
      await tapKey(tester, fieldCommitKey);

      final state = container.read(gameControllerProvider).value!;
      expect(state.bases.first, 'opp-2');
      expect(state.bases.second, 'opp-1');

      final events = await stream();
      final advances = events
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .toList();
      expect(advances, hasLength(3)); // the walk, then the play's two
      expect(advances.sublist(1).map((a) => (a.runnerId, a.from, a.to)), [
        ('opp-2', 0, 1),
        ('opp-1', 1, 2),
      ]);
    });

    testWidgets('one undo voids the committed play as a unit, leaving the '
        'pitch (§11.3 action scope)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: 110, y: 150));
      await tapKey(tester, fieldCommitKey);

      await container.read(gameControllerProvider.notifier).undoLast();
      final types = (await stream()).map((e) => e.type).toList();
      expect(types, isNot(contains('BallInPlay')));
      expect(types, isNot(contains('RunnerAdvance')));
      expect(types, contains('PitchThrown'));
    });
  });

  group('fixtures through the UI (DIA-008 accept)', () {
    testWidgets('play 01 — dropped liner, out anyway: 6 field gestures', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      final spot = FieldCoord(x: -45, y: 120);

      // Six, not eight (v0.56): a drop leaves the ball at her feet, so the
      // scorer no longer tells Diamond she picked it up — throwing it is
      // the proof, and the recovery touch is minted there.
      await runGestures(6, [
        () => tapKey(tester, trajectoryKey(Trajectory.LINE)),
        () => dragFielder(tester, 6, spot), // she goes to the ball
        () => tapKey(tester, fielderPlayKey('dropped')),
        () => tapWorld(tester, standardSpot(3)), // tap 1B = the throw
        // The throw arrived at first with the batter heading there: the
        // SAFE/OUT pair is up at the bag — OUT resolves the force play.
        () => tapPill(tester, 1, out: true),
        () => tapKey(tester, fieldCommitKey),
      ]);

      final events = await stream();
      final tail = events.sublist(events.length - 5);
      expect(tail.map((e) => e.type), [
        'BallInPlay',
        'FielderTouch',
        'FielderTouch',
        'FielderTouch',
        'RunnerOut',
      ]);
      expect(tail[0].payload['landingIsCaught'], isFalse);
      final landing = tail[0].payload['landing'] as Map<String, dynamic>;
      expect(landing['x'] as double, closeTo(-45, 2));
      expect(tail[1].payload['touchType'], 'dropped');
      expect(tail[1].payload['position'], 6);
      expect(tail[1].payload['anchorEventId'], tail[0].id);
      expect(tail[2].payload['touchType'], 'fielded');
      expect(tail[3].payload['touchType'], 'received_throw');
      expect(tail[3].payload['position'], 3);
      expect(tail[4].payload['how'], 'force');
      expect(tail[4].payload['putoutTouchId'], tail[3].id);
      expect(container.read(gameControllerProvider).value!.outs, 1);
    });

    testWidgets('play 02 — boot then throw-away, batter to third: 12 field '
        'gestures', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      final spot = FieldCoord(x: -50, y: 95);

      // Eleven. v0.56 stopped the boot from claiming her reach, and this
      // play carries *two* errors — the boot put her on first, the throw
      // gave her second and third — so the scorer names each on the leg it
      // caused instead of the app picking one misplay for all three bases.
      // Those two taps are the point of the ticket. Against them, the boot
      // no longer needs a "she picked it up" tap, and marking the throw
      // wild takes the reception off rather than leaving 1B credited with
      // catching a ball that sailed past her.
      //
      // Still eleven with v0.77's review card (16D): it scores no run, so
      // there is nothing on it to confirm, and the answer commits.
      await runGestures(11, [
        () => tapKey(tester, trajectoryKey(Trajectory.GROUND)),
        () => dragFielder(tester, 6, spot),
        () => tapKey(tester, fielderPlayKey('booted')),
        () => tapWorld(tester, standardSpot(3)), // the throw to first
        // Key 3: the throw minted her recovery (key 2) and then the
        // reception, so the reception is the node after it.
        () => tapKey(tester, chainNodeKey(3)),
        () => tapKey(tester, chainChipKey('throw_was_wild')),
        () => dragToken(tester, 1, 3, originFrom: 0),
        () => tapKey(tester, safeChipKey('error-throwing-6')),
        () => tapKey(tester, safeChipKey('earned-0')), // she earned none
        () => tapKey(tester, fieldCommitKey), // ✓ asks who put her on first
        () => tapKey(tester, safeChipKey('error-fielding-6')),
      ]);

      final events = await stream();
      final tail = events.sublist(events.length - 5);
      expect(tail.map((e) => e.type), [
        'BallInPlay',
        'FielderTouch',
        'RunnerAdvance',
        'FielderTouch',
        'RunnerAdvance',
      ]);
      expect(tail[1].payload['touchType'], 'booted');
      expect(tail[2].payload['reason'], 'error');
      expect(tail[2].payload['enabledByTouchId'], tail[1].id);
      expect(tail[2].payload['from'], 0);
      expect(tail[2].payload['to'], 1);
      expect(tail[3].payload['touchType'], 'wild_throw');
      expect(tail[4].payload['reason'], 'wild_throw');
      expect(tail[4].payload['enabledByTouchId'], tail[3].id);
      expect(tail[4].payload['from'], 1);
      expect(tail[4].payload['to'], 3);
      expect(
        container.read(gameControllerProvider).value!.bases.third,
        'opp-1',
      );
    });

    testWidgets('play 03 — single, R3 scores, batter out stretching 9-6: '
        '7 field gestures', (tester) async {
      await pumpLoop(tester);
      // Setup: a runner on third (the play found her there).
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r3',
              from: 0,
              to: 3,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);
      final spot = FieldCoord(x: 110, y: 180);

      // Seven: with fielder's choice off the runner menu (v0.56 — it is how
      // the *batter* reaches first, never a runner's answer), scoring R3 on
      // a clean single has one possible answer and costs no tap; and a tag
      // is the only way she can be out at second, so that costs none either
      // (v0.71).
      await runGestures(7, [
        () => tapKey(tester, trajectoryKey(Trajectory.LINE)),
        () => dragFielder(tester, 9, spot),
        () => tapKey(tester, fielderPlayKey('fielded')),
        () => dragToken(tester, 3, 4, target: 'base'), // R3 home
        () => dragBall(tester, spot, standardSpot(6)), // the 9-6 throw
        () => dragToken(tester, 1, 2, target: 'out', originFrom: 0),
        () => tapKey(tester, fieldCommitKey),
      ]);

      final events = await stream();
      final tail = events.sublist(events.length - 8);
      expect(tail.map((e) => e.type), [
        'PitchThrown',
        'BallInPlay',
        'RunnerAdvance', // the batter's walk-up, clean → batted_ball
        'FielderTouch', // 9 fielded, located at the play
        'RunnerAdvance', // r3 scores
        'FielderTouch', // 6 received_throw
        'FielderTouch', // 6 tag_applied (auto)
        'RunnerOut', // tag at second
      ]);
      expect(tail[2].payload['runnerId'], 'opp-1');
      expect(tail[2].payload['to'], 1);
      expect(tail[2].payload['reason'], 'batted_ball');
      expect(tail[3].payload['touchType'], 'fielded');
      expect(tail[3].payload['position'], 9);
      final location = tail[3].payload['location'] as Map<String, dynamic>;
      expect(location['x'] as double, closeTo(110, 2));
      expect(tail[4].payload['runnerId'], 'r3');
      expect(tail[4].payload['to'], 4);
      expect(tail[5].payload['touchType'], 'received_throw');
      expect(tail[6].payload['touchType'], 'tag_applied');
      expect(tail[6].payload['position'], 6);
      expect(tail[7].payload['how'], 'tag');
      expect(tail[7].payload['atBase'], 2);
      expect(tail[7].payload['putoutTouchId'], tail[6].id);

      final state = container.read(gameControllerProvider).value!;
      expect(state.outs, 1);
      expect(state.runsByTeam['opp'], 1);
      expect(state.bases.first, isNull);
    });
  });

  group('the OUT menu offers only possible outs (§4.3)', () {
    /// Puts [runnerId] on [base] before the play, as the fold sees it.
    Future<void> placeRunner(String runnerId, int base) async {
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: runnerId,
              from: 0,
              to: base,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
    }

    testWidgets('runner from second with first empty is forced nowhere: '
        'thrown out at home, she was tagged', (tester) async {
      await pumpLoop(tester);
      await placeRunner('r2', 2); // the leadoff double
      await tester.pumpAndSettle();
      await reachFieldSurface(tester); // the single behind her

      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: 60, y: 150));
      await dragToken(tester, 2, 4, target: 'out');

      // No force, so a tag is the only answer and nothing is asked.
      expect(find.text('Force'), findsNothing);
      expect(find.text('Out at home — how?'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final out = (await stream()).lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'tag');
      expect(out.payload['atBase'], 4);
    });

    testWidgets('bases loaded, the runner from third IS forced at home', (
      tester,
    ) async {
      await pumpLoop(tester);
      await placeRunner('r1', 1);
      await placeRunner('r2', 2);
      await placeRunner('r3', 3);
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);

      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: 0, y: 60));
      await dragToken(tester, 4, 4, target: 'out', originFrom: 3);

      expect(find.text('Force'), findsOneWidget);
      await tapKey(tester, outChipKey('force'));
      await tapKey(tester, fieldCommitKey);

      final out = (await stream()).lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'force');
      expect(out.payload['runnerId'], 'r3');
    });

    testWidgets('a catch removes every force — the runner owes a retouch, '
        'not an advance', (tester) async {
      await pumpLoop(tester);
      await placeRunner('r1', 1);
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);

      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      await tapKey(tester, fielderPlayKey('caught'));

      await dragToken(tester, 1, 1, target: 'out');
      expect(find.text('Force'), findsNothing);
      expect(find.text("Didn't tag up"), findsOneWidget);
    });

    testWidgets('fly out belongs to the batter; the appeal does not', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      await tapKey(tester, fielderPlayKey('dropped')); // she can still run

      await dragToken(tester, 1, 2, target: 'out', originFrom: 0);
      // Nothing was caught, and second is not next: a tag is the only way
      // she can be out, so it is applied without asking (v0.71).
      expect(find.text('Out at 2B — how?'), findsNothing);
      expect(find.text('Fly out'), findsNothing);
      await tapKey(tester, fieldCommitKey);
      final out = (await stream()).lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'tag');
      expect(out.payload['atBase'], 2);
    });

    testWidgets('a batter tagged out stretching to third on a ball that '
        'fell in is not asked how (v0.71)', (tester) async {
      // Mark, 2026-11-19: "it asked me how she was out when there was only
      // one option - tag."
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: 47, y: 173));
      await dragToken(tester, 1, 3, target: 'out', originFrom: 0);
      expect(find.text('Out at 3B — how?'), findsNothing);
      await tapKey(tester, fieldCommitKey);
      final out = (await stream()).lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'tag');
      expect(out.payload['atBase'], 3);
    });
  });

  group('the catch and its appeal (§15.1 v0.43)', () {
    testWidgets('a caught fly returns runners to their bases; the OUT '
        'dialog then offers the tag-up appeal', (tester) async {
      await pumpLoop(tester);
      // A runner on second, so there is somebody to double off.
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
      await reachFieldSurface(tester);

      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      await tapKey(tester, fielderPlayKey('caught'));

      // She never tagged: the throw goes to second, then she's doubled off.
      await tapWorld(tester, standardSpot(6));
      await dragToken(tester, 2, 2, target: 'out');
      expect(find.text("Didn't tag up"), findsOneWidget);
      await tapKey(tester, outChipKey('appeal'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final outs = events.where((e) => e.type == 'RunnerOut').toList();
      expect(outs, hasLength(2));
      expect(outs.first.payload['how'], 'fly_out');
      expect(outs.last.payload['runnerId'], 'r2');
      expect(outs.last.payload['how'], 'appeal');
      expect(outs.last.payload['atBase'], 2);
      // The putout goes to whoever held the ball at the bag.
      final received = events.lastWhere(
        (e) =>
            e.type == 'FielderTouch' &&
            e.payload['touchType'] == 'received_throw',
      );
      expect(outs.last.payload['putoutTouchId'], received.id);
      expect(container.read(gameControllerProvider).value!.outs, 2);
    });

    testWidgets('with two away the catch is the third out: no OUT pill, no '
        'appeal, no fourth out (§4.4)', (tester) async {
      await pumpLoop(tester);
      final game = container.read(gameControllerProvider.notifier);
      for (final id in ['x1', 'x2']) {
        await game.append(
          type: 'RunnerOut',
          payload: RunnerOut(runnerId: id, atBase: 1, how: How.FORCE).toJson(),
        );
      }
      await game.append(
        type: 'RunnerAdvance',
        payload: RunnerAdvance(
          runnerId: 'r2',
          from: 0,
          to: 2,
          reason: RunnerAdvanceReason.BATTED_BALL,
        ).toJson(),
      );
      await tester.pumpAndSettle();
      expect(container.read(gameControllerProvider).value!.outs, 2);

      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      await tapKey(tester, fielderPlayKey('caught')); // the third out

      // The half is over: dragging the runner onto OUT does nothing.
      await dragToken(tester, 2, 2, target: 'out');
      expect(find.text("Didn't tag up"), findsNothing);
      expect(find.text('Tag'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      // The third out flipped the half (DIA-009b), so the stream is what
      // still shows there were three and never a fourth.
      final state = container.read(gameControllerProvider).value!;
      expect((state.half, state.outs), (Half.BOTTOM, 0));
      final outs = (await stream()).where((e) => e.type == 'RunnerOut');
      expect(outs, hasLength(3), reason: 'never a fourth');
    });

    testWidgets('with one away the appeal still stands — doubled off for '
        'the third out', (tester) async {
      await pumpLoop(tester);
      final game = container.read(gameControllerProvider.notifier);
      await game.append(
        type: 'RunnerOut',
        payload: RunnerOut(runnerId: 'x1', atBase: 1, how: How.FORCE).toJson(),
      );
      await game.append(
        type: 'RunnerAdvance',
        payload: RunnerAdvance(
          runnerId: 'r2',
          from: 0,
          to: 2,
          reason: RunnerAdvanceReason.BATTED_BALL,
        ).toJson(),
      );
      await tester.pumpAndSettle();

      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 20, y: 170));
      await tapKey(tester, fielderPlayKey('caught')); // the second out

      await dragToken(tester, 2, 2, target: 'out');
      expect(find.text("Didn't tag up"), findsOneWidget);
      await tapKey(tester, outChipKey('appeal'));
      await tapKey(tester, fieldCommitKey);

      final state = container.read(gameControllerProvider).value!;
      expect((state.half, state.outs), (Half.BOTTOM, 0));
      final outs = (await stream()).where((e) => e.type == 'RunnerOut');
      expect(outs, hasLength(3));
    });

    testWidgets('with no catch, the appeal is not offered', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await dragToken(tester, 1, 2, target: 'out', originFrom: 0);
      expect(find.text("Didn't tag up"), findsNothing);
      // Tag was the lone answer, so there was no dialog to offer it in.
      expect(find.text('Out at 2B — how?'), findsNothing);
    });
  });

  group('the SAFE menu after a catch (§15.1 v0.43)', () {
    Future<void> flyBallWithRunnerOnThird(WidgetTester tester) async {
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r3',
              from: 0,
              to: 3,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 10, y: 200));
      await tapKey(tester, fielderPlayKey('caught'));
    }

    testWidgets('a runner tagging home on a caught fly with no throw is not '
        'asked at all — one possible answer is not a question', (tester) async {
      await pumpLoop(tester);
      await flyBallWithRunnerOnThird(tester);

      await dragToken(tester, 3, 4, target: 'base');
      // No popup: nothing else could have moved her.
      expect(find.text('On the hit'), findsNothing);
      expect(find.text("Fielder's choice"), findsNothing);
      expect(find.text('Obstruction'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.runnerId, 'r3');
      expect(advance.from, 3);
      expect(advance.to, 4);
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);
      // Which is exactly the shape §13.6 reads as a sacrifice fly.
      expect(
        container.read(gameControllerProvider).value!.runsByTeam['opp'],
        1,
      );
    });

    testWidgets('with a throw it asks, and says tagged up rather than "on '
        'the hit" — nothing was hit anywhere', (tester) async {
      await pumpLoop(tester);
      await flyBallWithRunnerOnThird(tester);
      await tapWorld(tester, standardSpot(2)); // the throw home

      await dragToken(tester, 3, 4, target: 'base');
      expect(find.text('Tagged up'), findsOneWidget);
      expect(find.text('On the hit'), findsNothing);
      // v0.56: "on the throw" is the batter's answer alone — on her leg the
      // enabler caps hit rank, and on a runner's it rules nothing. What a
      // throw does put on a runner's menu is the two ways it can go bad.
      expect(find.text('On the throw'), findsNothing);
      expect(find.text('The throw was wild'), findsOneWidget);
      expect(find.text("Fielder's choice"), findsNothing);
      await tapKey(tester, safeChipKey('hit'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);
    });

    testWidgets('"On the throw" needs a throw, not merely a touch', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -40, y: 90));
      await tapKey(tester, fielderPlayKey('fielded'));

      await dragToken(tester, 1, 2, originFrom: 0);
      // Nobody threw and nothing was misplayed, so *double* is the only
      // answer left — and one possible answer is not a question (v0.56
      // took fielder's choice off this menu, which is what leaves one).
      expect(find.text('On the throw'), findsNothing);
      expect(find.text('Double'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.to, 2);
      expect(advance.enabledByTouchId, isNull);
    });
  });

  group('the SAFE menu offers only answers with a cause (§13.2)', () {
    testWidgets('"On an error" is absent until a misplay exists to link', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded')); // clean

      await dragToken(tester, 1, 2, originFrom: 0);
      expect(find.text('On an error'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final advance = RunnerAdvance.fromJson(events.last.payload);
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);
    });

    testWidgets('with a misplay on the chain it is offered, and links to it', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));

      await dragToken(tester, 1, 2, originFrom: 0);
      // With one misplay the split is on this dialog (DIA-025): the hit,
      // the hit and an error, or all of it on the boot. Mark: *"I need
      // Single + error and don't have it."*
      expect(find.text('Double'), findsOneWidget);
      expect(find.text('Single and an error'), findsOneWidget);
      expect(find.text('2 base error'), findsOneWidget);
      expect(find.text('On the fielding error'), findsNothing);
      // None of them earned, so both legs link to the boot.
      await tapKey(tester, safeChipKey('split-0'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.firstWhere((e) => e.type == 'FielderTouch');
      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(advance.payload['enabledByTouchId'], touch.id);
      expect(advance.payload['reason'], 'error');
    });

    testWidgets('the earned breakdown splits the dragged leg: a double, then '
        'third on the boot (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));

      await dragToken(tester, 1, 3, originFrom: 0);
      // Mark's wording: the hit she earned, then the error that gave her
      // the rest. One base given reads "and an error"; two reads "2 base".
      expect(find.text('Triple'), findsOneWidget);
      expect(find.text('Double and an error'), findsOneWidget);
      expect(find.text('Single, 2 base error'), findsOneWidget);
      expect(find.text('3 base error'), findsOneWidget);
      await tapKey(tester, safeChipKey('split-2'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.firstWhere((e) => e.type == 'FielderTouch');
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      // Three legs, because three separate things are true: she earned
      // first, she earned second, and the boot gave her third.
      expect(legs, hasLength(3));
      expect(legs.map((e) => (e.payload['from'], e.payload['to'])), [
        (0, 1),
        (1, 2),
        (2, 3),
      ]);
      expect(legs[0].payload['enabledByTouchId'], isNull);
      expect(legs[1].payload['enabledByTouchId'], isNull);
      expect(legs[2].payload['enabledByTouchId'], touch.id);
      expect(legs[2].payload['reason'], 'error');
    });

    testWidgets('two misplays: earning nothing is two errors, not one of '
        'three bases (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      final spot = FieldCoord(x: -50, y: 95);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, spot);
      await tapKey(tester, fielderPlayKey('booted')); // key 1
      // The throw mints her recovery (key 2) and the reception (key 3);
      // marking it wild retypes the recovery and takes the reception off.
      await tapWorld(tester, standardSpot(3));
      await tapKey(tester, chainNodeKey(3));
      await tapKey(tester, chainChipKey('throw_was_wild'));

      await dragToken(tester, 1, 3, originFrom: 0);
      // Both errors are on offer by name; the throw is what gave her these
      // bases, so that is the one charged for them.
      expect(find.text('On the fielding error'), findsOneWidget);
      expect(find.text('On the throwing error'), findsOneWidget);
      await tapKey(tester, safeChipKey('error-throwing-6'));
      // The play reads as two errors — "reached first on a fielding error by
      // SS; reached third on a two base throwing error by SS" — so earning
      // nothing here says nothing about the reach, and a "3 base error" chip
      // would state a count that was never one error.
      expect(find.text('None of it earned'), findsOneWidget);
      expect(find.text('3 base error'), findsNothing);
      await tapKey(tester, safeChipKey('earned-0'));
      // The reach is still open on purpose: the ✓ asks who put her on first.
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-fielding-6'));

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      final boot = touches.first;
      final wild = touches.last;
      expect(boot.payload['touchType'], 'booted');
      expect(wild.payload['touchType'], 'wild_throw');
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      expect(legs, hasLength(2));
      // Each base is charged to the misplay that actually gave it.
      expect(legs[0].payload['enabledByTouchId'], boot.id);
      expect((legs[0].payload['from'], legs[0].payload['to']), (0, 1));
      expect(legs[1].payload['enabledByTouchId'], wild.id);
      expect((legs[1].payload['from'], legs[1].payload['to']), (1, 3));
    });

    testWidgets("Mark's popup, settled on first then sent to second: Double "
        'or Single and an error, one tap, no second dialog (DIA-025)', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
      await tapKey(tester, fielderPlayKey('booted')); // Misplayed

      // She earned first: settled in place, the reach answered as a hit.
      await dragToken(tester, 1, 1, originFrom: 0);
      await tapKey(tester, safeChipKey('hit'));

      // Then second, on the RF's misplay.
      await dragToken(tester, 1, 2);
      expect(find.text('Double'), findsOneWidget);
      expect(find.text('Single and an error'), findsOneWidget);
      expect(find.text('2 base error'), findsNothing, reason: 'she earned 1B');
      await tapKey(tester, safeChipKey('split-1'));
      expect(find.text('How much did she earn?'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final scoring = foldOfficialScoring(await stream());
      expect(scoring.batterOutcomes.single.scoring, 'single');
      expect(scoring.errors.single.position, 9);
      expect(scoring.errors.single.kind, OfficialErrorKind.fielding);
    });

    testWidgets('SCORES AS says what the ✓ would save, and says nothing '
        'until it can save (DIA-018b-2)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      expect(isShown(tester, fieldScoresAsKey), isFalse);

      await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
      await tapKey(tester, fielderPlayKey('booted')); // Misplayed
      await dragToken(tester, 1, 2, originFrom: 0);
      await tapKey(tester, safeChipKey('split-1'));

      expect(isShown(tester, fieldScoresAsKey), isTrue);
      final said = tester.widget<Text>(find.byKey(fieldScoresAsKey)).data!;
      expect(said, contains('singled to right-center'));
      expect(said, contains('On a fielding error by the RF'));
      expect(said, contains('advanced to second'));
    });

    testWidgets("Mark's popup, dragged straight to second: Single and an "
        'error is on the first dialog (DIA-025)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      await dragFielder(tester, 9, FieldCoord(x: 40, y: 115));
      await tapKey(tester, fielderPlayKey('booted')); // Misplayed

      await dragToken(tester, 1, 2, originFrom: 0);
      expect(find.text('Double'), findsOneWidget);
      expect(find.text('Single and an error'), findsOneWidget);
      expect(find.text('2 base error'), findsOneWidget);
      await tapKey(tester, safeChipKey('split-1'));
      // The chip answered the reach too, so the ✓ has nothing left to ask.
      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsNothing);

      final scoring = foldOfficialScoring(await stream());
      expect(scoring.batterOutcomes.single.scoring, 'single');
      expect(scoring.errors.single.position, 9);
    });

    testWidgets('two misplays, settled on first, sent one base: the error '
        'is named, and the one possible split is not asked (DIA-025)', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));
      // It got by her, and the LF boots it too.
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await dragFielder(tester, 7, FieldCoord(x: -110, y: 170));
      await tapKey(tester, fielderPlayKey('booted'));

      await dragToken(tester, 1, 1, originFrom: 0);
      await tapKey(tester, safeChipKey('hit'));
      await dragToken(tester, 1, 2);
      // Two misplays: the error is still named first.
      expect(find.text("On SS's fielding error"), findsOneWidget);
      await tapKey(tester, safeChipKey('error-fielding-7'));
      expect(find.text('How much did she earn?'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final lf = events.lastWhere((e) => e.type == 'FielderTouch');
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      expect(legs.map((e) => (e.payload['from'], e.payload['to'])), [
        (0, 1),
        (1, 2),
      ]);
      expect(legs[0].payload['enabledByTouchId'], isNull);
      expect(legs[1].payload['enabledByTouchId'], lf.id);
    });

    testWidgets('the breakdown is offered after the reach is settled too, '
        'and stops at the base she stands on (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      final spot = FieldCoord(x: -50, y: 95);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, spot);
      await tapKey(tester, fielderPlayKey('booted'));
      await tapWorld(tester, standardSpot(3)); // the throw to first
      // She beat it out: the reach is settled as a hit, right here.
      await tapPill(tester, 1);
      await tapKey(tester, safeChipKey('hit'));

      // Now she takes third on the same boot. The breakdown still opens —
      // dividing those bases is a question whether or not the reach was
      // open — but "she earned none of it" is gone, because she has already
      // been credited the single it would contradict.
      // No originFrom: she is standing on first now, not running to it.
      await dragToken(tester, 1, 3);
      expect(find.text('Double and an error'), findsOneWidget);
      expect(find.text('Single, 2 base error'), findsOneWidget);
      expect(find.text('3 base error'), findsNothing);
      expect(find.text('None of it earned'), findsNothing);

      await tapKey(tester, safeChipKey('split-2'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final boot = events.firstWhere((e) => e.type == 'FielderTouch');
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      expect(legs.map((e) => (e.payload['from'], e.payload['to'])), [
        (0, 1),
        (1, 2),
        (2, 3),
      ]);
      expect(legs[0].payload['enabledByTouchId'], isNull); // the single
      expect(legs[1].payload['enabledByTouchId'], isNull); // earned second
      expect(legs[2].payload['enabledByTouchId'], boot.id); // third on the boot
    });

    testWidgets('a runner already aboard gets no breakdown — she has no hit '
        'to divide (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));

      // The batter's walk-up already forced R1 to second, so she is running
      // there; the boot then sends her on to third. Naming the error is the
      // whole answer — no "double and an error" ladder, which would describe
      // a hit she never took.
      await dragToken(tester, 2, 3, originFrom: 1);
      await tapKey(tester, safeChipKey('error-fielding-6'));
      expect(find.text('How much did she earn?'), findsNothing);

      // The batter's own reach is still open, so the ✓ asks it — hers is
      // the only hit on the play to divide.
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-fielding-6'));

      final events = await stream();
      final boot = events.firstWhere((e) => e.type == 'FielderTouch');
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      // Last, not first: the setup advance that put her on first is in the
      // stream too.
      final r1Leg = legs.lastWhere((e) => e.payload['runnerId'] == 'r1');
      // One leg, linked whole: no split, no hit rank invented for her.
      expect((r1Leg.payload['from'], r1Leg.payload['to']), (2, 3));
      expect(r1Leg.payload['enabledByTouchId'], boot.id);
    });

    testWidgets('SAFE on the force play asks what the boot cost — it no '
        'longer settles her silently (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));
      await tapWorld(tester, standardSpot(3)); // the throw to first

      // Affirming alone would commit a plain unattributed reach, which
      // derives a *hit* — the boot swallowed in the other direction.
      await tapPill(tester, 1);
      expect(find.text('Safe at 1B — how?'), findsOneWidget);
      await tapKey(tester, safeChipKey('error-fielding-6'));
      // Answered here, so the ✓ has nothing left to ask and commits.
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final boot = events.firstWhere((e) => e.type == 'FielderTouch');
      expect(boot.payload['touchType'], 'booted');
      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(advance.payload['enabledByTouchId'], boot.id);
      expect(advance.payload['reason'], 'error');
    });

    testWidgets('answering Single leaves the hit standing and charges the '
        'boot nothing (§13.2 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted'));

      // Nobody touched her, so the ✓ is where the question surfaces.
      await tapKey(tester, fieldCommitKey);
      expect(find.text('BATTER SAFE AT 1ST — HOW?'), findsOneWidget);
      await tapKey(tester, safeChipKey('hit'));

      final events = await stream();
      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(advance.payload['enabledByTouchId'], isNull);
      expect(advance.payload['reason'], 'batted_ball');
      // The misplay stays on the record; it simply cost nothing.
      final touch = events.firstWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['touchType'], 'booted');
    });
  });

  group('the ball and the fielder are one fact (§15.1)', () {
    testWidgets('tapping a fielder puts her on the ball, not at her post', (
      tester,
    ) async {
      // Trace a ball into the left-field corner, then tap the left fielder.
      // She fielded it *there* — her touch used to record her standing spot,
      // a place the ball had never been, and that location is the one
      // official scoring reads.
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -60, y: 120));
      await tapWorld(tester, FieldCoord(x: -110, y: 150));

      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[7]!,
      );
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events
          .map(
            (e) => e.type == 'FielderTouch'
                ? FielderTouch.fromJson(e.payload)
                : null,
          )
          .whereType<FielderTouch>()
          .single;
      expect(touch.position, 7);
      expect(touch.location, isNotNull);
      expect(touch.location!.x, closeTo(-110, 2));
      expect(touch.location!.y, closeTo(150, 2));
    });
  });

  group('the sacrifice judgment, asked at the ✓ (§13.6, DIA-019 J)', () {
    Future<void> runnerOn(WidgetTester tester, String id, int base) async {
      await pumpLoop(tester);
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
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);
    }

    Future<BallInPlay> committedBall() async => BallInPlay.fromJson(
      (await stream()).lastWhere((e) => e.type == 'BallInPlay').payload,
    );

    testWidgets('a bunt that moved the walk-up runner asks at the ✓, though '
        'nobody touched her', (tester) async {
      await runnerOn(tester, 'r1', 1);
      await tapKey(tester, trajectoryBuntKey);
      await tapKey(tester, trajectoryKey(Trajectory.BUNT));
      await tapWorld(tester, FieldCoord(x: -18, y: 24));

      // She is thrown out at first; the runner she moved stands at second.
      await tapWorld(tester, standardSpot(5));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3));
      await tapPill(tester, 1, out: true);
      await tapKey(tester, fieldCommitKey);

      expect(find.text('SACRIFICE BUNT?'), findsOneWidget);
      await tapKey(tester, sacrificeAnswerKey('yes'));

      final ball = await committedBall();
      expect(ball.sacrifice, isTrue);
      expect(ball.trajectory, Trajectory.BUNT);
    });

    testWidgets('answering No commits an ordinary at-bat', (tester) async {
      await runnerOn(tester, 'r1', 1);
      await tapKey(tester, trajectoryBuntKey);
      await tapKey(tester, trajectoryKey(Trajectory.BUNT));
      await tapWorld(tester, FieldCoord(x: -18, y: 24));
      await tapWorld(tester, standardSpot(5));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3));
      await tapPill(tester, 1, out: true);
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, sacrificeAnswerKey('no'));

      expect((await committedBall()).sacrifice, isNull);
    });

    testWidgets('with two out a bunt that moves a runner is never asked — '
        'no sacrifice exists then', (tester) async {
      await pumpLoop(tester);
      final game = container.read(gameControllerProvider.notifier);
      for (final id in ['x1', 'x2']) {
        await game.append(
          type: 'RunnerOut',
          payload: RunnerOut(runnerId: id, atBase: 1, how: How.TAG).toJson(),
        );
      }
      await game.append(
        type: 'RunnerAdvance',
        payload: RunnerAdvance(
          runnerId: 'r1',
          from: 0,
          to: 1,
          reason: RunnerAdvanceReason.BATTED_BALL,
        ).toJson(),
      );
      await tester.pumpAndSettle();
      expect(container.read(gameControllerProvider).value!.outs, 2);
      await reachFieldSurface(tester);

      await tapKey(tester, trajectoryBuntKey);
      await tapKey(tester, trajectoryKey(Trajectory.BUNT));
      await tapWorld(tester, FieldCoord(x: -18, y: 24));
      await tapKey(tester, fieldCommitKey);

      expect(find.text('Check the play'), findsNothing);
      expect((await committedBall()).sacrifice, isNull);
    });

    testWidgets('no runner moved, no question — a bunt for a hit is just a '
        'bunt', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryBuntKey);
      await tapKey(tester, trajectoryKey(Trajectory.BUNT));
      await tapWorld(tester, FieldCoord(x: -18, y: 24));
      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsNothing);
      expect(
        await stream(),
        contains(predicate<GameEvent>((e) => e.type == 'BallInPlay')),
      );
    });

    testWidgets('a dropped fly a runner scores on asks "Sacrifice fly?", '
        'after the reach', (tester) async {
      await runnerOn(tester, 'r3', 3);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: -60, y: 190));
      await tapWorld(tester, standardSpot(7));
      await tapKey(tester, fielderPlayKey('dropped'));
      await dragToken(tester, 3, 4, originFrom: 3);
      await tapKey(tester, safeChipKey('hit'));
      await tapKey(tester, fieldCommitKey);

      // The reach is the ✓'s first question; the sacrifice follows it.
      expect(find.text('BATTER SAFE AT 1ST — HOW?'), findsOneWidget);
      await tapKey(tester, safeChipKey('error-fielding-7'));
      expect(find.text('SACRIFICE FLY?'), findsOneWidget);
      await tapKey(tester, sacrificeAnswerKey('yes'));
      // R3 scored, so the card has a run to review and waits for Commit.
      expect((await stream()).where((e) => e.type == 'BallInPlay'), isEmpty);
      await tapKey(tester, reviewCommitKey);

      final ball = await committedBall();
      expect(ball.sacrifice, isTrue);
      // She reached on the error and is still credited the sacrifice: the
      // credit is a flag beside the result, not a result of its own.
      final outcome = foldOfficialScoring(await stream()).batterOutcomes.last;
      expect(outcome.sacrifice, isTrue);
      expect(outcome.atBat, isFalse);
    });

    testWidgets('a fly that falls in clean does not ask — a run on a hit is '
        'never a sacrifice', (tester) async {
      await runnerOn(tester, 'r3', 3);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: -60, y: 190));
      // Nobody touched it, so "on the play" is the only answer and is not
      // asked.
      await dragToken(tester, 3, 4, originFrom: 3);
      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsNothing);
    });
  });

  group("a run's rulings, entered with the play (§13.5 v0.77, 16A)", () {
    /// R3 aboard, a line drive that falls in clean, and R3 dragged home —
    /// a run Diamond derives earned, with an RBI.
    Future<void> runScores(WidgetTester tester) async {
      await pumpLoop(tester);
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r3',
              from: 0,
              to: 3,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      await dragToken(tester, 3, 4, originFrom: 3);
    }

    testWidgets("the run's row reads its rulings, and its menu writes the "
        'override in the play batch, which undo takes whole', (tester) async {
      await runScores(tester);
      expect(find.text('R3 scored'), findsOneWidget);
      expect(find.text('earned · RBI', findRichText: true), findsOneWidget);

      await tester.tap(find.text('R3 scored'));
      await tester.pumpAndSettle();
      // Diamond's call is labeled on both questions.
      expect(find.text("DIAMOND'S CALL"), findsNWidgets(2));
      await tapKey(tester, chainChipKey('no_rbi'));
      expect(
        find.text('earned · no RBI · your call', findRichText: true),
        findsOneWidget,
      );

      await tapKey(tester, fieldCommitKey);
      final events = await stream();
      final run = events.lastWhere(
        (e) => e.type == 'RunnerAdvance' && e.payload['to'] == 4,
      );
      final rbi = events.singleWhere((e) => e.type == 'RbiOverride');
      expect(rbi.payload['runEventId'], run.id);
      expect(rbi.payload['rbi'], isFalse);
      expect(rbi.batchId, run.batchId);
      expect(events.where((e) => e.type == 'EarnedRunOverride'), isEmpty);
      final scored = foldOfficialScoring(events).runs.single;
      expect(scored.derivedRbi, isTrue);
      expect(scored.rbi, isFalse);

      // Undo takes the play, its rulings with it: an override at the end of
      // the batch must not stop the walk back.
      await container.read(gameControllerProvider.notifier).undoLast();
      final after = await stream();
      expect(after.where((e) => e.type == 'RbiOverride'), isEmpty);
      expect(after.where((e) => e.type == 'BallInPlay'), isEmpty);
    });

    testWidgets("Use Diamond's call takes the answer back, and nothing is "
        'written', (tester) async {
      await runScores(tester);
      await tester.tap(find.text('R3 scored'));
      await tester.pumpAndSettle();
      await tapKey(tester, chainChipKey('no_rbi'));

      await tester.tap(find.text('R3 scored'));
      await tester.pumpAndSettle();
      await tapKey(tester, chainChipKey('use_diamonds_call'));
      expect(find.text('earned · RBI', findRichText: true), findsOneWidget);

      await tapKey(tester, fieldCommitKey);
      final events = await stream();
      expect(events.where((e) => e.type == 'RbiOverride'), isEmpty);
    });
  });

  group("an RBI on obstruction is the scorer's call (§13 v0.78, DIA-031)", () {
    /// R2 aboard, a liner to left, and R2 sent home and then marked as
    /// obstructed on the way: the run Diamond cannot rule on.
    Future<void> obstructedHome(WidgetTester tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -88, y: 172));
      await dragToken(tester, 2, 4, originFrom: 2);
      await tester.tap(find.text('R2 scored'));
      await tester.pumpAndSettle();
      await tapKey(tester, chainChipKey('obstruction'));
      await tapKey(tester, positionPickKey(5));
    }

    Finder runAnswer(String answer) => find.byWidgetPredicate(
      (w) =>
          w.key is ValueKey<String> &&
          (w.key! as ValueKey<String>).value.startsWith('reviewRun-') &&
          (w.key! as ValueKey<String>).value.endsWith('-$answer'),
    );

    testWidgets('the ✓ asks with nothing selected, and waits for the answer', (
      tester,
    ) async {
      await obstructedHome(tester);
      // Not "no RBI": nothing has been ruled yet.
      expect(find.textContaining('RBI?', findRichText: true), findsOneWidget);

      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsOneWidget);
      expect(find.textContaining('SCORED ON OBSTRUCTION'), findsOneWidget);
      final commit = find.ancestor(
        of: find.byKey(reviewCommitKey),
        matching: find.byType(Visibility),
      );
      expect(tester.widget<Visibility>(commit).visible, isFalse);
      expect(
        tester.widget<AnswerButton>(runAnswer('no_rbi')).selected,
        isFalse,
      );
      expect(tester.widget<AnswerButton>(runAnswer('rbi')).selected, isFalse);

      await tester.tap(runAnswer('no_rbi'));
      await tester.pumpAndSettle();
      expect(tester.widget<Visibility>(commit).visible, isTrue);
      await tapKey(tester, reviewCommitKey);

      // *No* is stored too: it is her ruling, not the derivation's.
      final events = await stream();
      final override = events.singleWhere((e) => e.type == 'RbiOverride');
      expect(override.payload['rbi'], isFalse);
      final run = foldOfficialScoring(events).runs.single;
      expect(run.rbiOpen, isFalse);
      expect(run.rbi, isFalse);
    });

    testWidgets('answered from the run row, the ✓ has nothing left to ask', (
      tester,
    ) async {
      await obstructedHome(tester);
      await tester.tap(find.text('R2 scored'));
      await tester.pumpAndSettle();
      await tapKey(tester, chainChipKey('rbi'));
      expect(find.text('earned · RBI', findRichText: true), findsNothing);
      expect(
        find.textContaining('RBI · your call', findRichText: true),
        findsOneWidget,
      );

      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsNothing);
      final events = await stream();
      expect(
        events.singleWhere((e) => e.type == 'RbiOverride').payload['rbi'],
        isTrue,
      );
      expect(foldOfficialScoring(events).batterOutcomes.last.rbi, 1);
    });
  });

  group('the review card at the ✓ (§15.5 v0.77, 16D)', () {
    Future<void> missedGrounder(WidgetTester tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -40, y: 90));
      await tapKey(tester, fielderPlayKey('missed_catch'));
      await tapKey(tester, fieldCommitKey);
    }

    bool commitShown(WidgetTester tester) => tester
        .widget<Visibility>(
          find.ancestor(
            of: find.byKey(reviewCommitKey),
            matching: find.byType(Visibility),
          ),
        )
        .visible;

    testWidgets('with no run on it, the last answer commits the play, and '
        'one undo takes it back', (tester) async {
      await missedGrounder(tester);
      expect(find.text('Check the play'), findsOneWidget);
      // Nothing to review beyond the question, so nothing to confirm.
      expect(find.byKey(reviewCommitKey), findsNothing);
      expect(find.text('Nothing is saved until you commit it.'), findsNothing);
      expect((await stream()).where((e) => e.type == 'BallInPlay'), isEmpty);

      await tapKey(tester, safeChipKey('hit'));
      expect(find.text('Check the play'), findsNothing);
      expect(
        (await stream()).where((e) => e.type == 'BallInPlay'),
        hasLength(1),
      );

      await container.read(gameControllerProvider.notifier).undoLast();
      expect((await stream()).where((e) => e.type == 'BallInPlay'), isEmpty);
    });

    testWidgets('with a run on it, Commit appears once every question is '
        'answered, and Back to the field leaves the play as it was', (
      tester,
    ) async {
      await pumpLoop(tester);
      await container
          .read(gameControllerProvider.notifier)
          .append(
            type: 'RunnerAdvance',
            payload: RunnerAdvance(
              runnerId: 'r3',
              from: 0,
              to: 3,
              reason: RunnerAdvanceReason.BATTED_BALL,
            ).toJson(),
          );
      await tester.pumpAndSettle();
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: -60, y: 190));
      await tapWorld(tester, standardSpot(7));
      await tapKey(tester, fielderPlayKey('dropped'));
      await dragToken(tester, 3, 4, originFrom: 3);
      await tapKey(tester, safeChipKey('hit'));
      await tapKey(tester, fieldCommitKey);

      expect(
        find.text('Nothing is saved until you commit it.'),
        findsOneWidget,
      );
      // Nothing preselected: the reach is asked, not defaulted.
      expect(commitShown(tester), isFalse);
      await tapKey(tester, safeChipKey('error-fielding-7'));
      expect(commitShown(tester), isFalse); // the sacrifice is still open
      await tapKey(tester, sacrificeAnswerKey('yes'));
      expect(commitShown(tester), isTrue);
      await tapKey(tester, reviewBackKey);

      // Nothing written, and the draft still has its question open.
      expect((await stream()).where((e) => e.type == 'BallInPlay'), isEmpty);
      expect(
        container.read(playDraftProvider).valueOrNull!.reachNeedsAnswer,
        isTrue,
      );
    });
  });

  group('a bunt says ground or air, and lands the same either way '
      '(DIA-019 M)', () {
    Future<void> runnerOnFirst(WidgetTester tester) async {
      await pumpLoop(tester);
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
    }

    /// Mark's simulator play, 2026-10-27: R1 on, a bunt fielded by the
    /// third baseman, the batter out at first and R1 moved to second.
    /// [fromSheet] says Bunt on the outcome sheet; otherwise it is said in
    /// the field's trajectory row.
    Future<(BatterAction?, Trajectory, bool?)> sacBunt(
      WidgetTester tester, {
      required bool fromSheet,
    }) async {
      await runnerOnFirst(tester);
      if (fromSheet) {
        await tester.tap(find.text('Jump here — no call'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip location'));
        await tester.pumpAndSettle();
        await tapKey(tester, batterActionKey(BatterAction.BUNT));
        await tester.tap(find.text('In play'));
        await tester.pumpAndSettle();
        // The five-option question was answered on the sheet: only the
        // half it could not answer is asked, and there is nothing to go
        // back to.
        expect(find.byKey(trajectoryKey(Trajectory.GROUND)), findsNothing);
        expect(find.byKey(trajectoryBuntKey), findsNothing);
        expect(find.byKey(trajectoryBackKey), findsNothing);
      } else {
        await reachFieldSurface(tester);
        await tapKey(tester, trajectoryBuntKey);
      }
      await tapKey(tester, trajectoryKey(Trajectory.BUNT));
      await tapWorld(tester, FieldCoord(x: -18, y: 24));
      await tapWorld(tester, standardSpot(5));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3));
      await tapPill(tester, 1, out: true);
      await tapKey(tester, fieldCommitKey);
      expect(find.text('SACRIFICE BUNT?'), findsOneWidget);
      await tapKey(tester, sacrificeAnswerKey('yes'));

      final events = await stream();
      final pitch = PitchThrown.fromJson(
        events.lastWhere((e) => e.type == 'PitchThrown').payload,
      );
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      return (pitch.batterAction, ball.trajectory, ball.sacrifice);
    }

    testWidgets('Bunt on the outcome sheet asks only ground or air, and the '
        'sacrifice is asked', (tester) async {
      expect(await sacBunt(tester, fromSheet: true), (
        null,
        Trajectory.BUNT,
        true,
      ));
    });

    testWidgets('Bunt from the trajectory row records exactly the same', (
      tester,
    ) async {
      expect(await sacBunt(tester, fromSheet: false), (
        null,
        Trajectory.BUNT,
        true,
      ));
    });

    testWidgets('an air bunt can be caught: a fly out, popped out bunting', (
      tester,
    ) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryBuntKey);
      await tapKey(tester, trajectoryKey(Trajectory.BUNT_AIR));
      await tapWorld(tester, FieldCoord(x: 0, y: 22));
      await tapWorld(tester, standardSpot(1));
      expect(find.byKey(fielderPlayKey('caught')), findsOneWidget);
      await tapKey(tester, fielderPlayKey('caught'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final out = RunnerOut.fromJson(
        events.lastWhere((e) => e.type == 'RunnerOut').payload,
      );
      expect(out.how, How.FLY_OUT);
      expect(
        playLines(foldOfficialScoring(events)).last.text,
        startsWith('opp-1 popped out bunting to P'),
      );
    });

    testWidgets('chosen from the row, the pair can go back to the five '
        'options', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryBuntKey);
      expect(find.byKey(trajectoryKey(Trajectory.GROUND)), findsNothing);
      await tapKey(tester, trajectoryBackKey);
      expect(find.byKey(trajectoryKey(Trajectory.GROUND)), findsOneWidget);
    });

    testWidgets('the way back is labeled, since a tablet shows no tooltip '
        '(DIA-018b-4)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryBuntKey);
      expect(find.text('Not a bunt'), findsOneWidget);
    });
  });

  group('the strip says what happened (§15.2 v0.77, 16A)', () {
    testWidgets('every step and runner reads in words, and is its own '
        'control', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3)); // the throw

      // A play on the ball, then a reception, then the batter's run — in
      // words, with no "+" chips beside them (§15.3 v0.77).
      expect(find.text('fielded'), findsOneWidget);
      expect(find.text('took the throw'), findsOneWidget);
      expect(find.text('Batter safe at 1st'), findsOneWidget);
      expect(find.textContaining('+ '), findsNothing);

      await tester.tap(find.text('fielded'));
      await tester.pumpAndSettle();
      expect(find.text('SS · step 1'), findsOneWidget);
    });
  });

  group('the locked path and the reset (§15.1 v0.43)', () {
    testWidgets('once anything hangs off the path, open-field taps stop '
        'changing it; ↺ starts the play over', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -60, y: 140));
      expect(find.text('152 ft'), findsOneWidget);

      // A fielder plays it: the path is now load-bearing.
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));

      // Open-field taps no longer touch the streak.
      await tapWorld(tester, FieldCoord(x: -85, y: 190));
      expect(find.text('152 ft'), findsOneWidget);

      // Start play over wipes the play — trajectory question and all — and
      // the path draws fresh (§15.5 v0.60).
      await tapKey(tester, fieldStartOverKey);
      expect(find.text('How was it hit?'), findsOneWidget);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await tapWorld(tester, FieldCoord(x: 30, y: 160));
      expect(find.text('163 ft'), findsOneWidget); // √(30²+160²)

      await tapKey(tester, fieldCommitKey);
      final events = await stream();
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.trajectory, Trajectory.FLY);
      expect(ball.landing.x, closeTo(30, 2));
      expect(events.map((e) => e.type), isNot(contains('FielderTouch')));
    });

    testWidgets('re-dragging a fielder who already played the ball adjusts '
        'her play — one touch, moved, never two', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.FLY));
      await dragFielder(tester, 8, FieldCoord(x: 30, y: 160));
      await tapKey(tester, fielderPlayKey('caught'));

      // Second thought: she actually caught it deeper toward the gap. The
      // re-drag moves her and the play — no popup, no second touch.
      await drag(
        tester,
        worldPx(tester, FieldCoord(x: 30, y: 160)),
        worldPx(tester, FieldCoord(x: 55, y: 175)),
      );
      expect(find.byKey(fielderPlayKey('caught')), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches, hasLength(1));
      final location =
          touches.single.payload['location'] as Map<String, dynamic>;
      expect(location['x'] as double, closeTo(55, 2));
      final ball = BallInPlay.fromJson(
        events.lastWhere((e) => e.type == 'BallInPlay').payload,
      );
      expect(ball.landing.x, closeTo(55, 2), reason: 'assumed landing moves');
    });
  });

  group('chips and prompts (§15.3–15.4)', () {
    testWidgets('a throw to first never guesses at a drop: SAFE offers the '
        'vocabulary and volunteers nothing', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3)); // the throw

      // Nothing is volunteered: no chip suggests a drop before she is
      // asked about, which is §15.4's withdrawn first-base prompt staying
      // withdrawn.
      expect(find.textContaining('rop'), findsNothing);
      await tapPill(tester, 1);
      // v0.56: SAFE asks the same question the drag does, and the routine
      // answer leads. "Dropped the throw" is *offered* here — that is the
      // point, since it was previously reachable only from the chain strip
      // — but offering an answer is not guessing at one, and taking the
      // hit leaves the record exactly as it was before.
      expect(find.text('Dropped the throw'), findsOneWidget);
      await tapKey(tester, safeChipKey('hit'));
      expect(find.textContaining('rop'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['touchType'], 'received_throw');
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.reason, RunnerAdvanceReason.BATTED_BALL);
      expect(advance.to, 1);
    });

    testWidgets("bases empty, a throw to first: no fielder's choice, since "
        'nobody was there to choose (DIA-019 H)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3)); // the throw
      await tapPill(tester, 1);

      expect(find.text('Safe at 1B — how?'), findsOneWidget);
      expect(find.text("Fielder's choice"), findsNothing);
      expect(find.text('Single'), findsOneWidget);
    });

    testWidgets('"Dropped the throw" is a drop: it fell at her feet, and '
        'the error is hers (DIA-019 H)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(3)); // the throw
      await tapPill(tester, 1);
      await tapKey(tester, safeChipKey('dropped_throw'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['touchType'], 'dropped');
      expect(touch.payload['position'], 3);
      final scoring = foldOfficialScoring(events);
      expect(scoring.errors.single.position, 3);
      expect(scoring.errors.single.kind, OfficialErrorKind.catching);
    });

    testWidgets('the drop is still one tap when it happened — on the node '
        'that took the throw', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded')); // key 1
      await tapWorld(tester, standardSpot(3)); // key 2, the throw
      await tapPill(tester, 1); // safe
      await tapKey(tester, safeChipKey('hit'));

      // A reception offers both: dropped leaves the ball at her feet,
      // missed puts it past her (DIA-019 H).
      await tapKey(tester, chainNodeKey(2));
      expect(find.byKey(chainChipKey('missed_catch')), findsOneWidget);
      expect(find.byKey(chainChipKey('wild_throw')), findsNothing);
      await tapKey(tester, chainChipKey('dropped'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['touchType'], 'dropped');
      expect(touch.payload['position'], 3);
    });

    testWidgets('dropping a runner where the walk-up put her asks nothing '
        'when there is no error to record (Mark, 2026-11-18)', (tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));

      // The walk-up pushed R1 to second; nobody threw and nobody erred.
      await dragToken(tester, 2, 2, target: 'base', originFrom: 1);
      expect(find.byType(Dialog), findsNothing);
      expect(
        container.read(playDraftProvider).value!.isProvisional('r1'),
        isFalse,
        reason: 'she stands on the bag now',
      );
    });

    testWidgets('dropping a runner where the walk-up already put her still '
        'asks what settled her (§15.1 v0.56)', (tester) async {
      await pumpLoop(tester);
      for (final (id, base) in [('r1', 1), ('r2', 2), ('r3', 3)]) {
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(2)); // the throw home

      // The walk-up already shows R3 at the plate, so this is the ordinary
      // gesture rather than an edge case — and before v0.56 it settled her
      // silently as batted-ball movement.
      await dragToken(tester, 4, 4, target: 'base', originFrom: 3);
      expect(find.text('On the play'), findsOneWidget);
      expect(find.text('The throw was wild'), findsOneWidget);
      await tapKey(tester, safeChipKey('wild_throw'));

      // Same for the batter dropped on first: it used to settle her reach
      // *and* leave the ✓ with nothing to ask.
      await dragToken(tester, 1, 1, target: 'base', originFrom: 0);
      expect(find.text('Safe at 1B — how?'), findsOneWidget);
      expect(find.text("Fielder's choice"), findsOneWidget);
      await tapKey(tester, safeChipKey('fc'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final legs = events.where((e) => e.type == 'RunnerAdvance').toList();
      final wild = events.firstWhere(
        (e) =>
            e.type == 'FielderTouch' && e.payload['touchType'] == 'wild_throw',
      );
      final scored = legs.lastWhere((e) => e.payload['runnerId'] == 'r3');
      expect(scored.payload['to'], 4);
      expect(scored.payload['enabledByTouchId'], wild.id);
      final reach = legs.lastWhere((e) => e.payload['from'] == 0);
      expect(reach.payload['reason'], 'fielders_choice');
    });

    testWidgets('an out on a runner the batter pushed up a base is a '
        "fielder's choice, asked of nobody (§15.1 v0.56)", (tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(4)); // the throw to second
      // R1 retired there — pushed up exactly one base by the batter's reach.
      await dragToken(tester, 2, 2, target: 'out', originFrom: 1);
      await tapKey(tester, outChipKey('force'));

      // Retiring the runner the batter's contact pushed up *is* the defense
      // choosing her over the batter, so nothing is asked.
      await tapKey(tester, fieldCommitKey);
      expect(find.text('Check the play'), findsNothing);

      final events = await stream();
      final reach = events.firstWhere(
        (e) =>
            e.type == 'RunnerAdvance' &&
            e.payload['from'] == 0 &&
            e.payload['runnerId'] != 'r1',
      );
      expect(reach.payload['reason'], 'fielders_choice');
      expect(reach.payload['enabledByTouchId'], isNull);
    });

    testWidgets('an out does not drop the ball: after a force at third the '
        'third baseman still holds it, so the catcher is a throw', (
      tester,
    ) async {
      await pumpLoop(tester);
      for (final (id, base) in [('r1', 1), ('r2', 2), ('r3', 3)]) {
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -60, y: 80));
      await tapWorld(tester, standardSpot(5));
      await tapKey(tester, fielderPlayKey('fielded'));
      await dragToken(tester, 3, 3, target: 'out', originFrom: 2);
      await tapKey(tester, outChipKey('force'));
      // Recording the out leaves possession alone, so the catcher is a
      // throw and no what-happened popup is raised.
      await tapWorld(tester, standardSpot(2));
      expect(find.textContaining('What happened at'), findsNothing);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      expect(touches.map((e) => e.payload['touchType']), [
        'fielded',
        'received_throw',
      ]);
      expect(touches.map((e) => e.payload['position']), [5, 2]);
    });

    testWidgets('bases loaded, throw home, the throw was wild: enterable '
        'from the SAFE pill, no trip to the chain strip (§15.1 v0.56)', (
      tester,
    ) async {
      await pumpLoop(tester);
      for (final (id, base) in [('r1', 1), ('r2', 2), ('r3', 3)]) {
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(2)); // the throw home

      // The force play at the plate. Before v0.56 SAFE settled R3 silently
      // as batted-ball movement: an earned run, an RBI, and no error, with
      // the throw's story reachable only from the chain strip.
      await tapPill(tester, 4);
      await tapKey(tester, safeChipKey('wild_throw'));
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-throwing-6'));
      await tapKey(tester, reviewCommitKey);

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      // SS threw it away; the catcher is not credited with receiving it.
      expect(touches.map((e) => e.payload['touchType']), ['wild_throw']);
      expect(touches.single.payload['position'], 6);
      final home = events.lastWhere(
        (e) => e.type == 'RunnerAdvance' && e.payload['runnerId'] == 'r3',
      );
      expect(home.payload['to'], 4);
      expect(home.payload['enabledByTouchId'], touches.single.id);
      // A leg off a wild throw keeps that as its reason (§14 play-02 does
      // the same); the charge comes from the link, not the word.
      expect(home.payload['reason'], 'wild_throw');
    });

    testWidgets('marking a throw wild takes the reception off — nobody '
        'receives a wild throw (§15.3 v0.56)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded')); // key 1
      await tapWorld(tester, standardSpot(3)); // key 2, the throw
      expect(find.byKey(chainNodeKey(2)), findsOneWidget);

      await tapKey(tester, chainNodeKey(2));
      await tapKey(tester, chainChipKey('throw_was_wild'));
      // The reception is gone from the chain, not merely retyped.
      expect(find.byKey(chainNodeKey(2)), findsNothing);

      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-throwing-6'));

      final events = await stream();
      final touches = events.where((e) => e.type == 'FielderTouch').toList();
      // One touch by one fielder: her pickup *became* the wild throw (the
      // chip retypes the thrower, which is what §14 play-02's own encoding
      // shows), and 1B is not credited with catching a ball that sailed
      // past her.
      expect(touches, hasLength(1));
      expect(touches.single.payload['touchType'], 'wild_throw');
      expect(touches.single.payload['position'], 6);
    });

    testWidgets('arrival quality on a receiving node: underline info, '
        'never official scoring (§15.3)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded')); // entry key 1
      await tapWorld(tester, standardSpot(3)); // tap = throw, key 2
      await tapPill(tester, 1); // SAFE — the throw's story comes next
      await tapKey(tester, safeChipKey('hit'));

      await tapKey(tester, chainNodeKey(2));
      await tapKey(tester, chainChipKey('short_hop'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['receivedQuality'], 'short_hop');
      expect(touch.payload['touchType'], 'received_throw');
    });

    testWidgets('fixture 02 variant, v0.56: the boot she beat out is the '
        'link left unmade, not a switch flipped', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('booted')); // key 1
      // There is no ordinary-effort switch on the node any more: the whole
      // judgment is which answer she gives here.
      await tapKey(tester, fieldCommitKey);
      expect(find.text('Ordinary effort?'), findsNothing);
      await tapKey(tester, safeChipKey('hit'));

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      expect(touch.payload['touchType'], 'booted');
      expect(touch.payload.containsKey('ordinaryEffort'), isFalse);
      // The misplay is on the record and charges nothing, because she says
      // she beat it out — the pair the flag could never express.
      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(advance.payload['enabledByTouchId'], isNull);
      expect(advance.payload['reason'], 'batted_ball');
    });

    testWidgets('a ⚖ on the runner consequence: obstruction inserts before '
        'the advance and links it (§15.3 v0.43)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      await dragToken(tester, 1, 2, originFrom: 0); // batter 1B → 2B
      // Not on the first-pass menu: a ⚖ is a correction, found on the node.
      expect(find.text('Obstruction'), findsNothing);

      // Key 2: answering the drag settles her reach as well (a double is a
      // two-base hit, so she earned first by definition), and that reach
      // leg is minted before this one.
      await tapKey(tester, chainNodeKey(2)); // the leg she just took
      await tapKey(tester, chainChipKey('obstruction'));
      // The call names a fielder — obstruction is charged to her (§13.2).
      expect(find.text('Obstructed by?'), findsOneWidget);
      await tapKey(tester, positionPickKey(6));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final types = events.map((e) => e.type).toList();
      expect(types, containsAllInOrder(['RuleCall', 'RunnerAdvance']));
      final call = events.lastWhere((e) => e.type == 'RuleCall');
      expect(call.payload['callType'], 'obstruction');
      expect(call.payload['againstPosition'], 6);
      final advance = events.lastWhere((e) => e.type == 'RunnerAdvance');
      expect(advance.payload['reason'], 'obstruction');
      expect(advance.payload['to'], 2);
      // The link survives commit, not just the reason it implies.
      expect(advance.payload['enabledByCallId'], call.id);
    });
  });

  group('the drag says what it means (DIA-018d)', () {
    /// A runner on first and a grounder fielded by the shortstop: she has
    /// the ball, r1 is running to second, the batter to first.
    Future<void> shortstopHasIt(WidgetTester tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      // One tap on her: with no landing yet, a tap on the fielder is the
      // play itself (§15.1), and her popup opens. A second tap here used to
      // land inside the old dialog by accident of its shape.
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
    }

    Future<List<String>> outShape() async {
      final events = await stream();
      final touches = {
        for (final e in events)
          if (e.type == 'FielderTouch') e.id: FielderTouch.fromJson(e.payload),
      };
      return [
        for (final e
            in events.reversed
                .takeWhile((e) => e.type != 'BallInPlay')
                .toList()
                .reversed)
          if (e.type == 'FielderTouch')
            'touch ${touches[e.id]!.position} '
                '${touchTypeValues.reverse[touches[e.id]!.touchType]}'
          else if (e.type == 'RunnerOut')
            () {
              final out = RunnerOut.fromJson(e.payload);
              final by = touches[out.putoutTouchId]?.position;
              return 'out ${out.runnerId} at ${out.atBase} '
                  '${howValues.reverse[out.how]} by $by';
            }(),
      ];
    }

    const forceAtSecond = ['touch 6 fielded', 'out r1 at 2 force by 6'];

    testWidgets('the holder dragged onto OUT records the force herself', (
      tester,
    ) async {
      await shortstopHasIt(tester);
      final geometry = canvasGeometry(tester);
      await drag(
        tester,
        worldPx(tester, standardSpot(6)),
        canvasTopLeft(tester) + geometry.outAffordanceCenter(2),
      );
      expect(find.text('Out at 2B — how?'), findsOneWidget);
      await tapKey(tester, outChipKey('force'));
      // She ran to the bag: a throw she makes next starts from there.
      final draft = container.read(playDraftProvider).valueOrNull!;
      expect(
        coversBase(FieldProfile.fastpitch12U, draft.movedFielders[6]!, 2),
        isTrue,
      );
      await tapKey(tester, fieldCommitKey);
      expect(await outShape(), forceAtSecond);
    });

    testWidgets('dragging the runner onto OUT records the same events', (
      tester,
    ) async {
      await shortstopHasIt(tester);
      await dragToken(tester, 2, 2, target: 'out', originFrom: 1);
      await tapKey(tester, outChipKey('force'));
      await tapKey(tester, fieldCommitKey);
      expect(await outShape(), forceAtSecond);
    });

    testWidgets('no runner near the base, no OUT for the fielder', (
      tester,
    ) async {
      await shortstopHasIt(tester);
      final geometry = canvasGeometry(tester);
      // Nobody is on third or running there.
      await drag(
        tester,
        worldPx(tester, standardSpot(6)),
        canvasTopLeft(tester) + geometry.outAffordanceCenter(3),
      );
      expect(find.text('Out at 3B — how?'), findsNothing);
      final draft = container.read(playDraftProvider).valueOrNull!;
      expect(draft.entries.whereType<OutEntry>(), isEmpty);
    });

    testWidgets('a drag onto OUT keeps the ball with her', (tester) async {
      await shortstopHasIt(tester);
      final geometry = canvasGeometry(tester);
      await drag(
        tester,
        worldPx(tester, standardSpot(6)),
        canvasTopLeft(tester) + geometry.outAffordanceCenter(2),
      );
      await tapKey(tester, outChipKey('force'));
      expect(container.read(playDraftProvider).valueOrNull!.holderPosition, 6);
    });

    testWidgets('a pull under the touch slop is a tap: it gives up the ball '
        'and records no out (DIA-018, 2026-09-04)', (tester) async {
      // Only a tap may give up the ball. A pull this short never shows the
      // pills, so it cannot be mistaken for an out either way.
      await shortstopHasIt(tester);
      final from = worldPx(tester, standardSpot(6));
      await drag(tester, from, from + const Offset(8, 0));
      final draft = container.read(playDraftProvider).valueOrNull!;
      expect(draft.entries.whereType<OutEntry>(), isEmpty);
      expect(draft.holderPosition, isNull);
    });

    /// The shortstop, ball in hand, pressed and pulled onto 2B's OUT pill.
    Future<TestGesture> holdShortstopOnOut(WidgetTester tester) async {
      final geometry = canvasGeometry(tester);
      final gesture = await tester.startGesture(
        worldPx(tester, standardSpot(6)),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(
        canvasTopLeft(tester) + geometry.outAffordanceCenter(2),
      );
      return gesture;
    }

    testWidgets('held two seconds, the pill hides and the release is not '
        'an out', (tester) async {
      await shortstopHasIt(tester);
      final gesture = await holdShortstopOnOut(tester);
      await tester.pump(const Duration(milliseconds: 2100));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsNothing);
      final draft = container.read(playDraftProvider).valueOrNull!;
      expect(draft.entries.whereType<OutEntry>(), isEmpty);
      // Her play is where she was dropped, the space the pill gave up.
      final touch = draft.entries.whereType<TouchEntry>().single;
      expect(touch.location, isNot(standardSpot(6)));
    });

    testWidgets('let go before the hold completes, and the pill is '
        'recorded', (tester) async {
      await shortstopHasIt(tester);
      final gesture = await holdShortstopOnOut(tester);
      await tester.pump(const Duration(milliseconds: 1500));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsOneWidget);
    });

    testWidgets('dragging away from the base brings a hidden pill back', (
      tester,
    ) async {
      await shortstopHasIt(tester);
      final geometry = canvasGeometry(tester);
      final out = canvasTopLeft(tester) + geometry.outAffordanceCenter(2);
      final gesture = await holdShortstopOnOut(tester);
      await tester.pump(const Duration(milliseconds: 2100)); // hidden
      await gesture.moveTo(canvasTopLeft(tester) + geometry.plate);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(out);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsOneWidget);
    });

    testWidgets("a runner's pills never hide: held three seconds on OUT, "
        'she is still out (Mark, 2026-11-19)', (tester) async {
      await shortstopHasIt(tester);
      final geometry = canvasGeometry(tester);
      final gesture = await tester.startGesture(
        canvasTopLeft(tester) +
            geometry.runnerTokenCenter(base: 2, origin: 1, inMotion: true),
      );
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(
        canvasTopLeft(tester) + geometry.outAffordanceCenter(2),
      );
      await tester.pump(const Duration(seconds: 3));
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsOneWidget);
    });
  });

  group('a tap on the receiver asks how the throw arrived (§15.1 v0.72)', () {
    /// Bases empty, a grounder to short, and her throw to second — where
    /// nobody is running, so no force play comes up.
    Future<void> secondBasemanHasTheThrow(WidgetTester tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, standardSpot(4)); // the throw
    }

    PlayDraft draft() => container.read(playDraftProvider).valueOrNull!;

    testWidgets('her menu opens, and the ball stays with her', (tester) async {
      await secondBasemanHasTheThrow(tester);
      expect(draft().holderPosition, 4);
      await tapWorld(tester, standardSpot(4));
      expect(find.textContaining('2B · step'), findsOneWidget);
      expect(find.byKey(chainChipKey('throw_was_wild')), findsOneWidget);
      expect(draft().holderPosition, 4);
    });

    testWidgets('Dropped leaves it at her feet: the next tap is her throw', (
      tester,
    ) async {
      await secondBasemanHasTheThrow(tester);
      await tapWorld(tester, standardSpot(4));
      await tapKey(tester, chainChipKey('dropped'));
      expect(draft().holderPosition, 4);
      await tapWorld(tester, standardSpot(5));
      expect(find.byKey(fielderPlayKey('fielded')), findsNothing);
      expect(draft().holderPosition, 5);
    });

    testWidgets('Missed catch makes it loose: the next fielder plays the '
        'ball', (tester) async {
      await secondBasemanHasTheThrow(tester);
      await tapWorld(tester, standardSpot(4));
      await tapKey(tester, chainChipKey('missed_catch'));
      expect(draft().holderPosition, isNull);
      await tapWorld(tester, standardSpot(8));
      expect(find.byKey(fielderPlayKey('fielded')), findsOneWidget);
    });

    testWidgets('a fielder who fielded it herself still gives it up on a '
        'tap', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('fielded'));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      expect(find.textContaining('SS · step'), findsNothing);
      expect(draft().holderPosition, isNull);
    });
  });

  group('a throw asks about the runner behind the base (§15.1 v0.73)', () {
    /// Puts r2 on second, then a grounder fielded by the shortstop: nothing
    /// forces r2, so no leg is presumed for her.
    Future<void> grounderWithRunnerOnSecond(WidgetTester tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('fielded'));
    }

    PlayDraft draft() => container.read(playDraftProvider).valueOrNull!;

    testWidgets("Mark's play: short to third raises SAFE/OUT for the runner "
        'from second, and OUT is a tag with no question', (tester) async {
      await grounderWithRunnerOnSecond(tester);
      expect(draft().hasLeg('r2'), isFalse);
      await tapWorld(tester, standardSpot(5)); // the throw, by the bag
      await tapPill(tester, 3, out: true);
      expect(find.text('Out at 3B — how?'), findsNothing);
      final out = draft().entries.whereType<OutEntry>().single;
      expect((out.runnerId, out.atBase, out.how), ('r2', 3, How.TAG));
    });

    testWidgets('SAFE is the drag to third: her leg, and why', (tester) async {
      await grounderWithRunnerOnSecond(tester);
      await tapWorld(tester, standardSpot(5));
      await tapPill(tester, 3);
      expect(find.text('Safe at 3B — how?'), findsOneWidget);
      await tapKey(tester, safeChipKey('hit'));
      final leg = draft().entries.whereType<LegEntry>().singleWhere(
        (l) => l.runnerId == 'r2',
      );
      expect((leg.from, leg.to), (2, 3));
    });

    testWidgets('left alone, the runner nothing forced commits where she '
        'stood', (tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -45, y: 120));
      await tapKey(tester, fieldCommitKey);
      final advances = (await stream())
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .where((a) => a.runnerId == 'r2' && a.from == 2);
      expect(advances, isEmpty);
      expect(container.read(gameControllerProvider).value!.bases.second, 'r2');
    });

    testWidgets('between pitches the same throw asks the ruling: nothing '
        'is preselected (v0.69)', (tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.text('Jump here — no call'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip location'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ball'));
        await tester.pumpAndSettle();
      }
      await tapKey(tester, openIdleFieldKey);
      // The catcher, holding it by seed, throws to the shortstop at second.
      await dragFielder(
        tester,
        6,
        baseCoordinate(FieldProfile.fastpitch12U, 2),
      );
      await tapPill(tester, 2, out: true);
      expect(find.text('Out at 2B — how?'), findsOneWidget);
      expect(find.byKey(outChipKey('caught_stealing')), findsOneWidget);
      expect(draft().entries.whereType<OutEntry>(), isEmpty);
    });
  });

  group('the holder and a runner off her bag make a tag (DIA-029)', () {
    /// r2 on second, a grounder fielded by the shortstop: r2 is not forced,
    /// so she leads off her bag.
    Future<void> shortstopHasItRunnerOnSecond(WidgetTester tester) async {
      await pumpLoop(tester);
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
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -50, y: 95));
      await tapKey(tester, fielderPlayKey('fielded'));
    }

    PlayDraft draft() => container.read(playDraftProvider).valueOrNull!;

    FieldPainter painter(WidgetTester tester) =>
        tester.widget<CustomPaint>(find.byKey(fieldCanvasKey)).painter!
            as FieldPainter;

    Offset r2At(WidgetTester tester) =>
        canvasTopLeft(tester) +
        canvasGeometry(
          tester,
        ).runnerTokenCenter(base: 2, origin: 2, leading: true);

    Offset shortstopAt(WidgetTester tester) =>
        worldPx(tester, draft().movedFielders[6] ?? standardSpot(6));

    /// Starts a drag at [from] and holds it over [to].
    Future<TestGesture> hold(
      WidgetTester tester,
      Offset from,
      Offset to,
    ) async {
      final gesture = await tester.startGesture(from);
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.moveTo(to);
      await tester.pump();
      return gesture;
    }

    Future<List<String>> outs() async => [
      for (final e in await stream())
        if (e.type == 'RunnerOut')
          () {
            final out = RunnerOut.fromJson(e.payload);
            return '${out.runnerId} at ${out.atBase} '
                '${howValues.reverse[out.how]}';
          }(),
    ];

    testWidgets('the shortstop over the runner turns her into OUT, and the '
        'release tags her: the putout is hers', (tester) async {
      await shortstopHasItRunnerOnSecond(tester);
      final gesture = await hold(tester, shortstopAt(tester), r2At(tester));
      final target = painter(tester).tagTarget;
      expect(target?.coversRunnerId, 'r2');
      expect(target?.base, 2);
      // The runner beats the base: no base pills while she is the target.
      expect(painter(tester).holderDragBase, isNull);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsNothing);
      // She stands where she made the tag.
      expect(draft().movedFielders[6], isNotNull);
      await tapKey(tester, fieldCommitKey);
      expect(await outs(), ['r2 at 2 tag']);
      expect(foldOfficialScoring(await stream()).putoutsByPosition, {6: 1});
    });

    testWidgets('the runner dragged onto the shortstop records the same tag', (
      tester,
    ) async {
      await shortstopHasItRunnerOnSecond(tester);
      final gesture = await hold(tester, r2At(tester), shortstopAt(tester));
      final target = painter(tester).tagTarget;
      expect(target, isNotNull);
      expect(target!.coversRunnerId, isNull); // it stands in for her
      await gesture.up();
      await tester.pumpAndSettle();
      await tapKey(tester, fieldCommitKey);
      expect(await outs(), ['r2 at 2 tag']);
      expect(foldOfficialScoring(await stream()).putoutsByPosition, {6: 1});
    });

    testWidgets('held two seconds over the runner, the shortstop is just '
        'moved: no out', (tester) async {
      await shortstopHasItRunnerOnSecond(tester);
      final gesture = await hold(tester, shortstopAt(tester), r2At(tester));
      await tester.pump(const Duration(milliseconds: 2100));
      expect(painter(tester).tagTarget, isNull);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(find.text('Out at 2B — how?'), findsNothing);
      expect(draft().entries.whereType<OutEntry>(), isEmpty);
    });

    testWidgets('held two seconds on the shortstop, the runner is an '
        'ordinary drop: away from a base she springs back', (tester) async {
      await shortstopHasItRunnerOnSecond(tester);
      final gesture = await hold(tester, r2At(tester), shortstopAt(tester));
      await tester.pump(const Duration(milliseconds: 2100));
      expect(painter(tester).tagTarget, isNull);
      await gesture.up();
      await tester.pumpAndSettle();
      expect(draft().entries.whereType<OutEntry>(), isEmpty);
      expect(draft().hasLeg('r2'), isFalse);
    });

    testWidgets('leaving the runner and coming back brings the target back', (
      tester,
    ) async {
      await shortstopHasItRunnerOnSecond(tester);
      final gesture = await hold(tester, shortstopAt(tester), r2At(tester));
      await tester.pump(const Duration(milliseconds: 2100));
      await gesture.moveTo(
        canvasTopLeft(tester) + canvasGeometry(tester).plate,
      );
      await tester.pump();
      await gesture.moveTo(r2At(tester));
      await tester.pump();
      expect(painter(tester).tagTarget?.coversRunnerId, 'r2');
      await gesture.up();
      await tester.pumpAndSettle();
    });

    testWidgets('a runner standing on her bag is no target', (tester) async {
      await shortstopHasItRunnerOnSecond(tester);
      // The scorer settles her at third: now she stands on that bag.
      // Nobody threw, so *On the play* is the lone answer and applies.
      await dragToken(tester, 2, 3, target: 'base');
      expect(draft().hasLeg('r2'), isTrue);
      final geometry = canvasGeometry(tester);
      final gesture = await hold(
        tester,
        shortstopAt(tester),
        canvasTopLeft(tester) + geometry.runnerTokenCenter(base: 3),
      );
      expect(painter(tester).tagTarget, isNull);
      await gesture.up();
      await tester.pumpAndSettle();
    });
  });

  group("infield fly, on the ball's landing node (§15.3, DIA-019 H2)", () {
    Future<void> runnersOnFirstAndSecond(WidgetTester tester) async {
      await pumpLoop(tester);
      for (final (id, base) in [('r1', 1), ('r2', 2)]) {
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
      await reachFieldSurface(tester);
    }

    testWidgets('a pop-up nobody touches: the batter is out by the call, '
        'the runners hold, and short gets the putout', (tester) async {
      await runnersOnFirstAndSecond(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      await tapWorld(tester, FieldCoord(x: -25, y: 95));

      await tapKey(tester, chainBallNodeKey);
      await tapKey(tester, chainChipKey('infield_fly'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final call = events.lastWhere((e) => e.type == 'RuleCall');
      expect(call.payload['callType'], 'infield_fly');
      final out = RunnerOut.fromJson(
        events.lastWhere((e) => e.type == 'RunnerOut').payload,
      );
      expect(out.how, How.INFIELD_FLY);
      expect(out.enabledByCallId, call.id);
      expect(out.putoutTouchId, isNull);

      final state = container.read(gameControllerProvider).value!;
      expect(state.outs, 1);
      expect(state.bases.first, 'r1');
      expect(state.bases.second, 'r2');
      expect(foldOfficialScoring(events).putoutsByPosition, {6: 1});
    });

    testWidgets('a liner is never an infield fly: the ball menu has '
        'only how it was hit', (tester) async {
      await runnersOnFirstAndSecond(tester);
      await tapKey(tester, trajectoryKey(Trajectory.LINE));
      await tapWorld(tester, FieldCoord(x: -25, y: 95));
      await tapKey(tester, chainBallNodeKey);
      expect(find.text('How was it hit?'), findsOneWidget);
      expect(find.byKey(chainChipKey('infield_fly')), findsNothing);
    });

    testWidgets('when one is legal, the ball menu offers it under its own '
        'label (§23.7)', (tester) async {
      await runnersOnFirstAndSecond(tester);
      await tapKey(tester, trajectoryKey(Trajectory.POPUP));
      await tapWorld(tester, FieldCoord(x: -25, y: 95));
      await tapKey(tester, chainBallNodeKey);
      expect(find.text('A CALL ON THE BALL'), findsOneWidget);
      expect(find.byKey(chainChipKey('infield_fly')), findsOneWidget);
    });
  });

  group('interference is the out-flavored ⚖ (§15.1 v0.43)', () {
    testWidgets('OUT popup: Interference inserts the call and the how '
        'becomes interference', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await dragToken(tester, 1, 2, target: 'out', originFrom: 0);
      expect(find.text('Interference'), findsNothing);

      await tapKey(tester, chainNodeKey(1)); // the out just recorded
      await tapKey(tester, chainChipKey('interference_runner'));
      expect(find.text('Interfered with?'), findsOneWidget);
      await tapKey(tester, positionPickKey(4));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      expect(
        events.map((e) => e.type).toList(),
        containsAllInOrder(['RuleCall', 'RunnerOut']),
      );
      final call = events.lastWhere((e) => e.type == 'RuleCall');
      expect(call.payload['callType'], 'interference_runner');
      expect(call.payload['againstPosition'], 4);
      final out = events.lastWhere((e) => e.type == 'RunnerOut');
      expect(out.payload['how'], 'interference');
      expect(out.payload['atBase'], 2);
      expect(out.payload['enabledByCallId'], call.id);
    });
  });

  group('discard and restore (§15.5)', () {
    testWidgets('Start play over keeps the play open and never strands the '
        'pitch', (tester) async {
      // An `in_play` pitch with no play recorded is an incomplete record, so
      // starting over restarts the play in place (Mark, 2026-09-01), and
      // only Leave field takes the pitch — reopening its result (§15.5).
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: 0, y: 100));
      await tapKey(tester, fieldStartOverKey);

      expect(find.byKey(fieldCanvasKey), findsOneWidget, reason: 'still here');
      expect(find.text('How was it hit?'), findsOneWidget);
      final types = (await stream()).map((e) => e.type).toList();
      expect(types, contains('PitchThrown'));
      expect(
        types,
        isNot(contains('BallInPlay')),
        reason: '§15.5: nothing enters the stream until commit',
      );
    });

    testWidgets('kill mid-play, relaunch: trajectory, ball, chain, and '
        'moved fielders restore (DIA-008 accept)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await dragFielder(tester, 6, FieldCoord(x: -45, y: 120));
      await tapKey(tester, fielderPlayKey('booted'));

      // "Kill the app": tear the widget tree down and relaunch on a fresh
      // container — only the database survives, exactly like a real death.
      // (The first container is merely abandoned; tearDown disposes it.)
      await tester.pumpWidget(const SizedBox());

      final second = relaunch();
      await pumpLoop(tester, into: second);

      expect(find.byKey(fieldCanvasKey), findsOneWidget);
      expect(find.text('128 ft'), findsOneWidget); // the assumed landing
      // The header chip, and the ball's step on the strip.
      expect(find.text('Grounder'), findsNWidgets(2));
      // Restored with a trajectory: no modal re-asks.
      expect(find.text('How was it hit?'), findsNothing);
      expect(find.byKey(chainNodeKey(1)), findsOneWidget); // the boot node

      // And the restored draft still commits, location and reach intact —
      // the ✓ asking what the boot cost, since the draft came back with the
      // question still open (§13.2 v0.56).
      await tapKey(tester, fieldCommitKey);
      await tapKey(tester, safeChipKey('error-fielding-6'));
      final events = await stream(from: second);
      expect(events.last.type, 'RunnerAdvance'); // the claimed reach
      expect(events.last.payload['reason'], 'error');
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      final location = touch.payload['location'] as Map<String, dynamic>;
      expect(location['x'] as double, closeTo(-45, 2));
    });
  });

  group('the idle field (§15.6 v0.42) — between-pitch runner events', () {
    /// Walk opp-1 aboard, then open the field with nothing in play.
    Future<void> runnerOnFirstThenField(WidgetTester tester) async {
      await pumpLoop(tester);
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.text('Jump here — no call'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip location'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Ball'));
        await tester.pumpAndSettle();
      }
      await tapKey(tester, openIdleFieldKey);
    }

    testWidgets('a steal: open field, drag, chip, commit', (tester) async {
      await runnerOnFirstThenField(tester);
      expect(find.byKey(fieldIdleLabelKey), findsOneWidget);
      // No batted ball, so no trajectory — but the same ✓ a play commits
      // with, because a between-pitch entry accumulates a chain too.
      expect(find.byKey(trajectoryEditKey), findsNothing);
      expect(find.byKey(fieldCommitKey), findsOneWidget);

      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('stolen_base'));
      await tapKey(tester, fieldCommitKey);

      final advances = (await stream())
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .toList();
      final steal = advances.last;
      expect(steal.runnerId, 'opp-1');
      expect((steal.from, steal.to), (1, 2));
      expect(steal.reason, RunnerAdvanceReason.STOLEN_BASE);
      expect(
        container.read(gameControllerProvider).value!.bases.second,
        'opp-1',
      );
    });

    testWidgets("undo reopens the entry with its steps: Mark's steal, then "
        'caught stealing at third, and Back one takes back the out', (
      tester,
    ) async {
      await runnerOnFirstThenField(tester);
      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('stolen_base'));
      await dragToken(tester, 2, 3, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));
      await tapKey(tester, fieldCommitKey);
      expect(container.read(playDraftProvider).valueOrNull, isNull);

      await tapKey(tester, countHudUndoKey);
      final reopened = container.read(playDraftProvider).valueOrNull;
      expect(reopened?.entries, hasLength(2), reason: 'back as entered');
      expect(isShown(tester, fieldBackOneKey), isTrue);
      expect(isShown(tester, fieldStartOverKey), isTrue);

      await tapKey(tester, fieldBackOneKey);
      final back = container.read(playDraftProvider).valueOrNull!;
      expect(back.entries.single, isA<LegEntry>(), reason: 'the steal stays');
      await tapKey(tester, fieldCommitKey);
      final events = await stream();
      expect(
        events.where((e) => e.type == 'RunnerOut'),
        isEmpty,
        reason: 'the visible stream drops the voided out',
      );
      // v0.70: undo voided the steal with the out, so committing again
      // saves it once — before, the steal stood and was saved twice.
      expect(
        events.where(
          (e) =>
              e.type == 'RunnerAdvance' && e.payload['reason'] == 'stolen_base',
        ),
        hasLength(1),
      );
    });

    group('undo takes the whole entry, and Back one only goes back '
        '(§6, §15.5 v0.70)', () {
      Iterable<GameEvent> betweenPitchLegs(List<GameEvent> events) =>
          events.where(
            (e) => e.type == 'RunnerAdvance' && e.payload['reason'] != 'walk',
          );

      /// Two walks: opp-1 forced to second, opp-2 on first.
      Future<void> twoRunnersThenField(WidgetTester tester) async {
        await pumpLoop(tester);
        for (var i = 0; i < 8; i++) {
          await tester.tap(find.text('Jump here — no call'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Skip location'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Ball'));
          await tester.pumpAndSettle();
        }
        await tapKey(tester, openIdleFieldKey);
      }

      testWidgets("Mark's entry: a steal and a wild pitch, one ✓, one undo "
          'takes both and reopens both', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('wild_pitch'));
        await tapKey(tester, fieldCommitKey);
        expect(betweenPitchLegs(await stream()), hasLength(2));

        await tapKey(tester, countHudUndoKey);
        expect(betweenPitchLegs(await stream()), isEmpty);
        expect(
          container.read(playDraftProvider).valueOrNull?.entries,
          hasLength(2),
          reason: 'what was voided is what comes back',
        );
      });

      testWidgets('two runners on one passed ball: one undo takes the touch '
          'and both advances', (tester) async {
        await twoRunnersThenField(tester);
        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('passed_ball'));
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('passed_ball'));
        await tapKey(tester, fieldCommitKey);

        await tapKey(tester, countHudUndoKey);
        final events = await stream();
        expect(betweenPitchLegs(events), isEmpty);
        expect(events.where((e) => e.type == 'FielderTouch'), isEmpty);
      });

      testWidgets('two entries off the same pitch undo one at a time, and '
          'each reopens as itself', (tester) async {
        await twoRunnersThenField(tester);
        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await tapKey(tester, fieldCommitKey);
        await tapKey(tester, openIdleFieldKey);
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await tapKey(tester, fieldCommitKey);

        await tapKey(tester, countHudUndoKey);
        final legs = betweenPitchLegs(await stream()).toList();
        expect(legs, hasLength(1), reason: 'the first entry stands');
        expect(legs.single.payload['to'], 3);
        final reopened = container.read(playDraftProvider).valueOrNull!;
        final leg = reopened.entries.whereType<LegEntry>().single;
        expect(
          (leg.from, leg.to),
          (1, 2),
          reason: 'the second entry, not the first',
        );
      });

      testWidgets('after undo, Start play over and Leave field leave nothing '
          'saved', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('wild_pitch'));
        await tapKey(tester, fieldCommitKey);

        await tapKey(tester, countHudUndoKey);
        await tapKey(tester, fieldStartOverKey);
        expect(container.read(playDraftProvider).valueOrNull?.entries, isEmpty);
        await tapKey(tester, fieldLeaveKey);
        expect(container.read(playDraftProvider).valueOrNull, isNull);
        expect(betweenPitchLegs(await stream()), isEmpty);
      });

      testWidgets('removing the last part, Back one takes the part before it '
          'and never puts the removed one back', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('wild_pitch'));
        final wildPitch = container
            .read(playDraftProvider)
            .valueOrNull!
            .entries
            .last
            .key;

        await tapKey(tester, chainNodeKey(wildPitch));
        await tapKey(tester, chainRemoveKey);
        expect(
          container.read(playDraftProvider).valueOrNull!.entries,
          hasLength(1),
        );
        expect(isShown(tester, fieldBackOneKey), isTrue);
        expect(find.textContaining('Removing'), findsNothing);

        await tapKey(tester, fieldBackOneKey);
        expect(
          container.read(playDraftProvider).valueOrNull!.entries,
          isEmpty,
          reason: 'the steal went; the wild pitch did not come back',
        );
      });
    });

    group('between pitches every release asks, with nothing preselected '
        '(§15.6 v0.69)', () {
      List<RunnerAdvance> advances(List<GameEvent> events) => events
          .where((e) => e.type == 'RunnerAdvance')
          .map((e) => RunnerAdvance.fromJson(e.payload))
          .toList();
      bool anySelected(WidgetTester tester) => tester
          .widgetList<ChoiceChip>(find.byType(ChoiceChip))
          .any((chip) => chip.selected);

      testWidgets('a steal asks why: the reasons, and nothing answered for '
          'her', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'base');
        expect(find.text('Safe at 2B — how?'), findsOneWidget);
        for (final id in [
          'stolen_base',
          'wild_pitch',
          'passed_ball',
          'defensive_indifference',
        ]) {
          expect(find.byKey(safeChipKey(id)), findsOneWidget, reason: id);
        }
        expect(
          find.byKey(safeChipKey('error')),
          findsNothing,
          reason: 'no misplay to point at',
        );
        expect(
          container.read(playDraftProvider).value!.entries,
          isEmpty,
          reason: 'nothing recorded until she answers',
        );

        await tapKey(tester, safeChipKey('wild_pitch'));
        await tapKey(tester, fieldCommitKey);
        final moved = advances(await stream()).last;
        expect((moved.from, moved.to), (1, 2));
        expect(moved.reason, RunnerAdvanceReason.WILD_PITCH);
      });

      testWidgets('two runners on one passed ball share one missed catch', (
        tester,
      ) async {
        await pumpLoop(tester);
        // Two walks: opp-1 forced to second, opp-2 on first.
        for (var i = 0; i < 8; i++) {
          await tester.tap(find.text('Jump here — no call'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Skip location'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Ball'));
          await tester.pumpAndSettle();
        }
        await tapKey(tester, openIdleFieldKey);

        await dragToken(tester, 2, 3, target: 'base');
        await tapKey(tester, safeChipKey('passed_ball'));
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('passed_ball'));
        await tapKey(tester, fieldCommitKey);

        final events = await stream();
        final touches = events.where((e) => e.type == 'FielderTouch').toList();
        expect(touches, hasLength(1));
        final moved = advances(
          events,
        ).where((a) => a.reason == RunnerAdvanceReason.PASSED_BALL).toList();
        expect(moved, hasLength(2));
        expect(moved.map((a) => a.enabledByTouchId).toSet(), {
          touches.single.id,
        });
      });

      testWidgets('an out asks how, nothing preselected, and there is no Tag', (
        tester,
      ) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'out');
        expect(find.text('Out at 2B — how?'), findsOneWidget);
        expect(anySelected(tester), isFalse);
        expect(find.byKey(outChipKey('tag')), findsNothing);
        for (final id in [
          'caught_stealing',
          'picked_off',
          'left_early',
          'look_back',
        ]) {
          expect(find.byKey(outChipKey(id)), findsOneWidget, reason: id);
        }

        await tapKey(tester, outChipKey('caught_stealing'));
        await tapKey(tester, fieldCommitKey);
        final out = RunnerOut.fromJson(
          (await stream()).lastWhere((e) => e.type == 'RunnerOut').payload,
        );
        expect(out.how, How.CAUGHT_STEALING);
      });

      testWidgets('Left early credits the pitcher', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'out');
        await tapKey(tester, outChipKey('left_early'));
        await tapKey(tester, fieldCommitKey);

        final events = await stream();
        final out = RunnerOut.fromJson(
          events.lastWhere((e) => e.type == 'RunnerOut').payload,
        );
        expect(out.how, How.LEFT_EARLY);
        expect(foldOfficialScoring(events).putoutsByPosition, {1: 1});
      });

      testWidgets('dropped back on her own base, she never moved: nothing '
          'is asked and nothing is recorded', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 1, target: 'base', originFrom: 1);
        expect(find.byType(Dialog), findsNothing);
        expect(find.byKey(safeChipKey('stolen_base')), findsNothing);
        expect(container.read(playDraftProvider).value!.entries, isEmpty);
      });

      testWidgets("Mark's play, out first: a steal, then caught stealing at "
          'third before the throw, reads 2-5 (v0.68)', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'base');
        await tapKey(tester, safeChipKey('stolen_base'));
        await dragToken(tester, 2, 3, target: 'out');
        await tapKey(tester, outChipKey('caught_stealing'));
        // The throw after the out: the catcher, holding it by seed, to the
        // 3B at her spot by the bag.
        await tapWorld(
          tester,
          standardFielderSpots(FieldProfile.fastpitch12U)[5]!,
        );
        await tapKey(tester, fieldCommitKey);

        final events = await stream();
        final out = RunnerOut.fromJson(
          events.lastWhere((e) => e.type == 'RunnerOut').payload,
        );
        expect(out.how, How.CAUGHT_STEALING);
        expect(out.putoutTouchId, isNotNull);
        final scoring = foldOfficialScoring(events);
        expect(scoring.putoutsByPosition, {5: 1});
        expect(scoring.assistsByPosition, {2: 1});
      });

      testWidgets('a pickoff entered before the throw over reads 2-3', (
        tester,
      ) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 1, target: 'out', originFrom: 1);
        await tapKey(tester, outChipKey('picked_off'));
        await tapWorld(
          tester,
          standardFielderSpots(FieldProfile.fastpitch12U)[3]!,
        );
        await tapKey(tester, fieldCommitKey);

        final events = await stream();
        final out = RunnerOut.fromJson(
          events.lastWhere((e) => e.type == 'RunnerOut').payload,
        );
        expect(out.how, How.PICKED_OFF);
        final scoring = foldOfficialScoring(events);
        expect(scoring.putoutsByPosition, {3: 1});
        expect(scoring.assistsByPosition, {2: 1});
      });
    });

    testWidgets('a pickoff: the throw over, and she does not get back', (
      tester,
    ) async {
      // "Picked off" has been on the OUT menu since DIA-008d and had **zero**
      // test coverage — untested rather than unbuilt, which is the worse of
      // the two to not know about.
      //
      // Consequence-free attempts are deliberately out of scope (Mark,
      // 2026-08-27): a throw over that the runner dives back into safely
      // records nothing, which is why `PickoffAttempt` was never needed.
      await runnerOnFirstThenField(tester);
      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[3]!,
      );
      await dragToken(tester, 1, 1, target: 'out', originFrom: 1);
      await tapKey(tester, outChipKey('picked_off'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final out = events
          .where((e) => e.type == 'RunnerOut')
          .map((e) => RunnerOut.fromJson(e.payload))
          .single;
      expect(out.how, How.PICKED_OFF);
      expect(out.runnerId, 'opp-1');
      expect(container.read(gameControllerProvider).value!.outs, 1);
      expect(
        container.read(gameControllerProvider).value!.bases.first,
        isNull,
        reason: 'she is off the base she was picked off',
      );
    });

    testWidgets('caught stealing carries the throw: 2-6 putout and assist', (
      tester,
    ) async {
      await runnerOnFirstThenField(tester);
      // The catcher has the ball, so tapping the shortstop throws to her.
      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[6]!,
      );
      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events
          .where((e) => e.type == 'FielderTouch')
          .map((e) => FielderTouch.fromJson(e.payload))
          .toList();
      expect(touches.map((t) => t.position), [2, 6]);
      expect(touches.first.touchType, TouchType.FIELDED);
      expect(touches.last.touchType, TouchType.RECEIVED_THROW);

      final scoring = foldOfficialScoring(events);
      expect(scoring.putoutsByPosition, {6: 1});
      expect(scoring.assistsByPosition, {2: 1});
      expect(container.read(gameControllerProvider).value!.outs, 1);
    });

    testWidgets('a fielder drags to where she made the play, and the touch '
        'records it (§4.2)', (tester) async {
      await runnerOnFirstThenField(tester);
      final geometry = canvasGeometry(tester);
      // The shortstop covers second — she is not at her standard spot.
      final bag = geometry.baseCoord(2);
      await drag(
        tester,
        canvasTopLeft(tester) +
            geometry.toPx(standardFielderSpots(geometry.profile)[6]!),
        canvasTopLeft(tester) + geometry.toPx(bag),
      );
      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));
      await tapKey(tester, fieldCommitKey);

      final touch = FielderTouch.fromJson(
        (await stream()).lastWhere((e) => e.type == 'FielderTouch').payload,
      );
      expect(touch.position, 6);
      expect(touch.location, isNotNull);
      // Where she took it, not where she starts the inning.
      expect(touch.location!.x, closeTo(bag.x, 6));
      expect(touch.location!.y, closeTo(bag.y, 6));
    });

    testWidgets('a passed ball emits the §13.2 pair, linked', (tester) async {
      await runnerOnFirstThenField(tester);
      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('passed_ball'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touch = events.lastWhere((e) => e.type == 'FielderTouch');
      final payload = FielderTouch.fromJson(touch.payload);
      expect(payload.position, 2);
      expect(payload.touchType, TouchType.MISSED_CATCH);
      // Anchored to the pitch, not a BallInPlay — there is no batted ball.
      final lastPitch = events.lastWhere((e) => e.type == 'PitchThrown');
      expect(payload.anchorEventId, lastPitch.id);

      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.reason, RunnerAdvanceReason.PASSED_BALL);
      expect(advance.enabledByTouchId, touch.id);

      final scoring = foldOfficialScoring(events);
      expect(scoring.passedBalls, 1);
      expect(scoring.errors, isEmpty, reason: 'a PB is never an error');
    });

    testWidgets('the catcher never had it: 1B off the backstop, throw home '
        'records 3-2 with no phantom assist', (tester) async {
      await runnerOnFirstThenField(tester);
      final geometry = canvasGeometry(tester);
      Offset px(FieldCoord c) => canvasTopLeft(tester) + geometry.toPx(c);
      final spots = standardFielderSpots(geometry.profile);

      // The line says who has it, and how to say she doesn't.
      expect(
        tester.widget<Text>(find.byKey(fieldIdleLabelKey)).data,
        contains('Catcher has the ball'),
      );
      // Tap the catcher: she never had it, the ball got past her.
      await tester.tapAt(px(spots[2]!));
      await tester.pumpAndSettle();
      expect(
        tester.widget<Text>(find.byKey(fieldIdleLabelKey)).data,
        contains('loose'),
      );

      // The first baseman runs it down behind the plate, then throws home.
      final backstop = FieldCoord(x: 20, y: -14);
      await drag(tester, px(spots[3]!), px(backstop));
      // A loose ball asks what happened, in either state of the screen.
      await tapKey(tester, fielderPlayKey('picked_up'));
      await tester.tapAt(px(spots[2]!));
      await tester.pumpAndSettle();

      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events
          .where((e) => e.type == 'FielderTouch')
          .map((e) => FielderTouch.fromJson(e.payload))
          .toList();
      // 3-2, not 2-3-2: the catcher is credited only for what she did.
      expect(touches.map((t) => t.position), [3, 2]);
      expect(touches.first.touchType, TouchType.FIELDED);
      expect(touches.last.touchType, TouchType.RECEIVED_THROW);
      expect(touches.first.location!.y, lessThan(0), reason: 'behind home');

      final scoring = foldOfficialScoring(events);
      expect(scoring.putoutsByPosition, {2: 1});
      expect(scoring.assistsByPosition, {3: 1});
    });

    testWidgets('CS at third, but a missed tag: she is safe and the error '
        'is charged — the chain is why this is enterable', (tester) async {
      await runnerOnFirstThenField(tester);
      final geometry = canvasGeometry(tester);
      // Catcher throws to third; the third baseman muffs the tag.
      await tester.tapAt(
        canvasTopLeft(tester) +
            geometry.toPx(standardFielderSpots(geometry.profile)[5]!),
      );
      await tester.pumpAndSettle();
      // Retype her touch to a missed tag — the chain strip's chip, the same
      // one a play uses.
      await tapKey(tester, chainNodeKey(1));
      await tapKey(tester, chainChipKey('tag_missed'));

      await dragToken(tester, 1, 3);
      await tapKey(tester, safeChipKey('error'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final scoring = foldOfficialScoring(events);
      // A muffed tag is a fielding error (§13.2 v0.43) once it has a
      // consequence, and the consequence is that she is standing on third.
      expect(scoring.errors.single.position, 5);
      expect(
        container.read(gameControllerProvider).value!.bases.third,
        'opp-1',
      );
      expect(container.read(gameControllerProvider).value!.outs, 0);
    });

    for (final (id, how) in [
      ('left_early', How.LEFT_EARLY),
      ('look_back', How.LOOK_BACK_RULE),
    ]) {
      testWidgets('$id: an out between pitches, putout to the pitcher '
          '(DIA-019 H)', (tester) async {
        await runnerOnFirstThenField(tester);
        await dragToken(tester, 1, 2, target: 'out');
        await tapKey(tester, outChipKey(id));
        await tapKey(tester, fieldCommitKey);

        final events = await stream();
        final out = RunnerOut.fromJson(
          events.lastWhere((e) => e.type == 'RunnerOut').payload,
        );
        expect(out.how, how);
        // She has the ball in the circle, so the touch is real; nobody
        // threw, so nobody assists.
        final scoring = foldOfficialScoring(events);
        expect(scoring.putoutsByPosition, {1: 1});
        expect(scoring.assistsByPosition, isEmpty);
        expect(container.read(gameControllerProvider).value!.outs, 1);
        expect(
          container.read(gameControllerProvider).value!.bases.first,
          isNull,
        );
      });
    }

    testWidgets("an out's sheet between pitches never offers a force "
        '(DIA-019 H)', (tester) async {
      await runnerOnFirstThenField(tester);
      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[6]!,
      );
      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));

      final draft = container.read(playDraftProvider).value!;
      final out = draft.entries.whereType<OutEntry>().single;
      await tapKey(tester, chainNodeKey(out.key));
      expect(find.byKey(chainChipKey('caught_stealing')), findsOneWidget);
      expect(find.byKey(chainChipKey('force')), findsNothing);
      expect(find.byKey(chainChipKey('fly_out')), findsNothing);
      expect(find.byKey(chainChipKey('left_early')), findsOneWidget);
    });

    testWidgets('retyping an out to left early credits the pitcher, and '
        'retyping it back returns the putout (DIA-019 H)', (tester) async {
      await runnerOnFirstThenField(tester);
      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[6]!,
      );
      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));

      int outKey() => container
          .read(playDraftProvider)
          .value!
          .entries
          .whereType<OutEntry>()
          .single
          .key;
      int? putoutPosition() {
        final draft = container.read(playDraftProvider).value!;
        final out = draft.entries.whereType<OutEntry>().single;
        final touch = draft.entryByKey(out.putoutKey ?? -1);
        return touch is TouchEntry ? touch.position : null;
      }

      expect(putoutPosition(), 6);
      await tapKey(tester, chainNodeKey(outKey()));
      await tapKey(tester, chainChipKey('left_early'));
      expect(putoutPosition(), 1);

      await tapKey(tester, chainNodeKey(outKey()));
      await tapKey(tester, chainChipKey('caught_stealing'));
      expect(putoutPosition(), 6);
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final touches = events
          .where((e) => e.type == 'FielderTouch')
          .map((e) => FielderTouch.fromJson(e.payload));
      expect(touches.map((t) => t.position), [2, 6]);
      expect(foldOfficialScoring(events).putoutsByPosition, {6: 1});
    });

    testWidgets('caught stealing retyped to left early: the throw stays on '
        'the record and assists nobody (DIA-019 H)', (tester) async {
      await runnerOnFirstThenField(tester);
      await tapWorld(
        tester,
        standardFielderSpots(FieldProfile.fastpitch12U)[6]!,
      );
      await dragToken(tester, 1, 2, target: 'out');
      await tapKey(tester, outChipKey('caught_stealing'));
      final out = container
          .read(playDraftProvider)
          .value!
          .entries
          .whereType<OutEntry>()
          .single;
      await tapKey(tester, chainNodeKey(out.key));
      await tapKey(tester, chainChipKey('left_early'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      final scoring = foldOfficialScoring(events);
      expect(scoring.putoutsByPosition, {1: 1});
      expect(scoring.assistsByPosition, isEmpty);
    });

    testWidgets('a batted ball offers neither — both are dead ball, no '
        'pitch (DIA-019 H)', (tester) async {
      await pumpLoop(tester);
      await reachFieldSurface(tester);
      await tapKey(tester, trajectoryKey(Trajectory.GROUND));
      await tapWorld(tester, FieldCoord(x: -50, y: 95));
      await tapWorld(tester, standardSpot(6));
      await tapKey(tester, fielderPlayKey('fielded'));
      await dragToken(tester, 1, 1, target: 'out', originFrom: 0);
      expect(find.byKey(outChipKey('tag')), findsOneWidget);
      expect(find.byKey(outChipKey('left_early')), findsNothing);
      expect(find.byKey(outChipKey('look_back')), findsNothing);
    });

    testWidgets('a wild pitch is the advance alone — no touch is minted', (
      tester,
    ) async {
      await runnerOnFirstThenField(tester);
      final touchesBefore = (await stream())
          .where((e) => e.type == 'FielderTouch')
          .length;

      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('wild_pitch'));
      await tapKey(tester, fieldCommitKey);

      final events = await stream();
      // §13.2: a wild pitch is an uncaught pitch with NO catcher touch —
      // the absence is what makes it one, so minting a touch here would
      // silently convert it into a passed ball.
      expect(
        events.where((e) => e.type == 'FielderTouch'),
        hasLength(touchesBefore),
      );
      final advance = RunnerAdvance.fromJson(
        events.lastWhere((e) => e.type == 'RunnerAdvance').payload,
      );
      expect(advance.reason, RunnerAdvanceReason.WILD_PITCH);
      expect(advance.enabledByTouchId, isNull);

      final scoring = foldOfficialScoring(events);
      expect(scoring.passedBalls, 0);
      expect(scoring.wildPitchesByPitcher, {'own-p1': 1});
    });

    testWidgets('one undo reverses the steal and never the pitch before it', (
      tester,
    ) async {
      await runnerOnFirstThenField(tester);
      final before = (await stream()).length;

      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('stolen_base'));
      await tapKey(tester, fieldCommitKey);
      expect((await stream()).length, before + 1);

      await container.read(gameControllerProvider.notifier).undoLast();
      await tester.pumpAndSettle();

      final after = await stream();
      expect(after.length, before, reason: 'exactly the steal came off');
      // The walk that put her on first is untouched: still on first, and
      // the four pitches still stand.
      expect(
        container.read(gameControllerProvider).value!.bases.first,
        'opp-1',
      );
      expect(after.where((e) => e.type == 'PitchThrown'), hasLength(4));
    });

    testWidgets('Leave field keeps a finished steal: leaving means done '
        '(§15.5 v0.63)', (tester) async {
      await runnerOnFirstThenField(tester);
      final before = (await stream()).length;

      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('stolen_base'));
      expect(find.text('Back to the call · keeps the steal'), findsOneWidget);
      await tapKey(tester, fieldLeaveKey);

      expect(container.read(playDraftProvider).valueOrNull, isNull);
      final after = await stream();
      expect(after.length, before + 1, reason: 'the steal was recorded');
      expect(
        RunnerAdvance.fromJson(after.last.payload).reason,
        RunnerAdvanceReason.STOLEN_BASE,
      );
    });

    testWidgets('undoing a committed steal brings it back on the field '
        '(§15.5 v0.63)', (tester) async {
      await runnerOnFirstThenField(tester);
      await dragToken(tester, 1, 2, target: 'base');
      await tapKey(tester, safeChipKey('stolen_base'));
      await tapKey(tester, fieldCommitKey);
      expect(find.text('UNDO STEAL'), findsOneWidget);

      await tapKey(tester, countHudUndoKey);

      final draft = container.read(playDraftProvider).valueOrNull;
      expect(draft, isNotNull, reason: 'back on the field');
      expect(draft!.battedBall, isFalse);
      expect(draft.entries, isNotEmpty, reason: 'with the steal as entered');
      expect(find.text('Back to the call · keeps the steal'), findsOneWidget);
    });

    testWidgets('an unfinished entry asks before it is thrown away', (
      tester,
    ) async {
      await runnerOnFirstThenField(tester);
      final before = (await stream()).length;

      // Tapping the catcher says the pitch got by her: a step, but nothing
      // the ✓ could commit yet.
      await tapWorld(tester, standardSpot(2));
      await tapKey(tester, fieldLeaveKey);
      expect(find.text("This entry isn't finished"), findsOneWidget);

      await tapKey(tester, leaveKeepKey);
      expect(container.read(playDraftProvider).valueOrNull, isNotNull);

      await tapKey(tester, fieldLeaveKey);
      await tapKey(tester, leaveDiscardKey);
      expect(container.read(playDraftProvider).valueOrNull, isNull);
      expect((await stream()).length, before, reason: 'nothing recorded');
    });
  });

  group('play #5 through the UI (DIA-008 accept)', () {
    testWidgets('D3K, wild throw to first: batter to 2nd, R1 to 3rd, a '
        'strikeout with no out', (tester) async {
      await pumpLoop(tester);

      Future<void> pitch(String outcome) async {
        await tester.tap(find.text('Jump here — no call'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Skip location'));
        await tester.pumpAndSettle();
        await tester.tap(find.text(outcome));
        await tester.pumpAndSettle();
      }

      // Two away, then a runner on first — play #5's setup.
      for (var k = 0; k < 2; k++) {
        for (var i = 0; i < 3; i++) {
          await pitch('Called strike');
        }
      }
      for (var i = 0; i < 4; i++) {
        await pitch('Ball');
      }
      expect(container.read(gameControllerProvider).value!.outs, 2);

      // Strike three she is entitled to run on: two are out. It is declared
      // on the outcome sheet, beside In play — the automatic strikeout is
      // never written, so there is nothing to void.
      for (var i = 0; i < 2; i++) {
        await pitch('Called strike');
      }
      await tester.tap(find.text('Jump here — no call'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Skip location'));
      await tester.pumpAndSettle();
      await tapKey(tester, outcomeD3kKey);
      await tapKey(tester, d3kSwingingKey);
      await tapKey(tester, d3kFieldKey);

      // The field opens with her already running to first, catcher holding.
      final geometry = canvasGeometry(tester);
      expect(find.byKey(fieldIdleLabelKey), findsOneWidget);

      // Catcher throws to first, and airmails it.
      await tester.tapAt(
        canvasTopLeft(tester) +
            geometry.toPx(standardFielderSpots(geometry.profile)[3]!),
      );
      await tester.pumpAndSettle();
      // Said on the node that received it, and charged to the catcher who
      // threw it — the retype menu no longer offers *Wild throw* at all
      // (DIA-019 H).
      await tapKey(tester, chainNodeKey(3));
      await tapKey(tester, chainChipKey('throw_was_wild'));
      // v0.56: nothing further is needed to make this chargeable. The throw
      // charges because a runner advanced on it, full stop — until v0.56 it
      // defaulted to "unresolved" and charged nobody unless the scorer found
      // a switch, which meant real throwing errors went unrecorded.

      // The throw arriving at first with her running raises the force
      // question at the bag: she beat it, because it sailed.
      await tapPill(tester, 1);

      // Both runners then take the extra base on the same throw. The lead
      // runner first — runners never pass one another, so moving the
      // trailing one first would push her along too (§15.1's cascade).
      await dragToken(tester, 2, 3, originFrom: 1);
      await tapKey(tester, safeChipKey('error'));
      await dragToken(tester, 1, 2);
      await tapKey(tester, safeChipKey('error'));
      await tapKey(tester, fieldCommitKey);

      final state = container.read(gameControllerProvider).value!;
      expect(state.outs, 2, reason: 'a strikeout with no out recorded');
      expect(state.bases.second, isNotNull);
      expect(state.bases.third, isNotNull);

      final scoring = foldOfficialScoring(await stream());
      expect(scoring.errors.single.position, 2);
      expect(scoring.errors.single.kind, OfficialErrorKind.throwing);
      expect(scoring.strikeoutsByPitcher.values.single, 3);
    });
  });
}
