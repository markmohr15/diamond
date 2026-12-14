import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/events/pending_event.dart';
import 'package:diamond/src/game/game_controller.dart';
import 'package:diamond/src/game/game_session.dart';
import 'package:diamond/src/play/play_draft.dart';
import 'package:diamond/src/play/play_draft_controller.dart';
import 'package:diamond/src/play/play_journal_store.dart';
import 'package:diamond/src/rules/game_state.dart';
import 'package:diamond/src/rules/logical_order.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:diamond/src/rules/pitch_count_effect.dart';
import 'package:diamond/src/ui/call/pending_call.dart';
import 'package:diamond/src/ui/loop/outcome_step.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Which step of §11.1's loop is on screen.
///
/// [call], [actual], and [outcome] are the loop proper. [recordLast] is the
/// v0.39 location backfill for the pitch just committed, and [bailout] is
/// §11.2's bottom rung: outcome only, reached by two-finger swipe from any
/// entry step. A dropped third strike is **not** a step here (v0.46): it is
/// declared on the outcome sheet like any other outcome, and its two
/// questions are dialogs over that sheet rather than states of the loop.
enum PitchStep { call, actual, outcome, recordLast, bailout }

/// §11.3 v0.54's seal: the event undo may not reach past.
///
/// A plate appearance seals when the next one begins, and **stays** sealed.
/// That second half is the load-bearing one. An earlier draft put the floor
/// at "the start of the plate appearance containing the most recent action",
/// which bounds nothing — peel a plate appearance empty and the most recent
/// action moves into the previous one, taking the floor with it, all the way
/// back to the first pitch of the game. Freezing an event id instead cannot
/// walk backwards.
///
/// Session state, not stream state, and it cannot be otherwise: the call
/// lives in the draft and nothing is written until the outcome commits, so
/// "she started calling the next pitch" leaves no trace to project from. A
/// relaunch therefore starts with no seal — undo still cannot cross a
/// `batterId` change, so the exposure is one plate appearance, not the game.
final undoFloorProvider = NotifierProvider<UndoFloor, String?>(UndoFloor.new);

class UndoFloor extends Notifier<String?> {
  @override
  String? build() => null;

  /// Freezes the wall at [eventId]. Only ever moves **forward** — [order] is
  /// the visible stream, and a proposed floor earlier than the standing one
  /// is ignored, which is what makes sealing monotonic.
  void sealAt(String eventId, List<GameEvent> order) {
    final standing = state;
    if (standing != null) {
      final was = order.indexWhere((e) => e.id == standing);
      final now = order.indexWhere((e) => e.id == eventId);
      if (was >= 0 && now >= 0 && now <= was) return;
    }
    state = eventId;
  }
}

/// What the top bar's undo would take, as its label says it (DIA-021a) —
/// null when there is nothing it may reach, which disables the button.
///
/// A sealed plate appearance is the ordinary reason this goes null: the
/// scorer has started the next pitch, and what came before is history
/// (§11.3 v0.54). **An open play is the other** (§15.5 v0.60): the field has
/// its own Leave field, Start play over and Back one, and a second control
/// meaning one of them is the "which undo am I pressing?" problem again.
final undoLabelProvider = FutureProvider<String?>((ref) async {
  if (ref.watch(playDraftProvider).valueOrNull != null) return null;
  // Rebuilds when the fold moves, which is every append and every void.
  ref.watch(gameControllerProvider);
  // The seal has to be read *here* as well as in `undoLast`, not just there:
  // the floor is frozen when undo runs, but the button has to know before it
  // is pressed. One predicate, two readers.
  if (ref.watch(hasMovedOnProvider)) return null;
  final root = await ref
      .read(gameControllerProvider.notifier)
      .undoableRoot(floorEventId: ref.watch(undoFloorProvider));
  if (root == null) return null;
  // The same order the play log folds in, so the button and the log can
  // never disagree about what a play scored as.
  final visible = resolveVisibleLogicalOrder(
    await ref
        .read(eventStoreProvider)
        .readRawStream(ref.read(gameSessionProvider).gameId),
  );
  return undoLabelFor(root, visible);
});

/// The words on the undo button for the action rooted at [root]: **what
/// happened**, in scorebook terms (Mark, 2026-11-10) — UNDO SINGLE, UNDO FC,
/// UNDO K, UNDO WP.
///
/// A play's words come from official scoring rather than from the events
/// directly, so the button says what the play log says the play scored as.
/// The cases are exactly the roots `GameController` recognizes — a tag-out
/// between pitches is not one, so it has no label of its own.
String undoLabelFor(GameEvent root, List<GameEvent> visible) {
  switch (root.type) {
    case 'CountCorrection':
      return 'UNDO COUNT FIX';
    case 'RunnerAdvance':
      return switch (root.payload['reason']) {
        'wild_pitch' => 'UNDO WP',
        'passed_ball' => 'UNDO PB',
        'stolen_base' => 'UNDO STEAL',
        'defensive_indifference' => 'UNDO INDIFFERENCE',
        _ => 'UNDO',
      };
    case 'RunnerOut':
      return switch (root.payload['how']) {
        'caught_stealing' => 'UNDO CAUGHT STEALING',
        'picked_off' => 'UNDO PICKOFF',
        _ => 'UNDO',
      };
    case 'BallInPlay':
      return 'UNDO ${_playWords(root, foldOfficialScoring(visible))}';
    case 'PitchThrown':
      return 'UNDO ${_pitchWords(root, visible)}';
  }
  return 'UNDO';
}

/// A committed batted ball, by what it scored as.
String _playWords(GameEvent ballInPlay, OfficialScoring scoring) {
  final play = scoring.plays
      .where((p) => p.ballInPlay?.eventId == ballInPlay.id)
      .firstOrNull;
  if (play == null) return 'PLAY';
  if (play.outs.length >= 3) return 'TP';
  if (play.outs.length == 2) return 'DP';
  final outcome = play.plateAppearanceIndex >= 0
      ? scoring.batterOutcomes[play.plateAppearanceIndex]
      : null;
  switch (outcome?.scoring) {
    case 'single':
      return 'SINGLE';
    case 'double':
      return 'DOUBLE';
    case 'triple':
      return 'TRIPLE';
    case 'home_run':
      return 'HR';
    case 'fielders_choice':
      return 'FC';
    case 'sacrifice_fly':
      return 'SAC FLY';
    case 'sacrifice_bunt':
      return 'SAC BUNT';
    case 'reached_on_error':
      final touches = {for (final t in play.touches) t.eventId};
      final error = scoring.errors
          .where((e) => touches.contains(e.touchEventId))
          .firstOrNull;
      return error == null ? 'ERROR' : 'E${error.position}';
    case 'out':
      return _outWords(play);
  }
  return 'PLAY';
}

/// How the batter was retired on her own batted ball. A catch names the
/// ball's flight; a ground ball or a bunt put out at first is a groundout;
/// anything else — thrown out stretching, say — is just an out.
String _outWords(PlayRecord play) {
  final out = play.outs
      .where((o) => o.payload.runnerId == play.batterId)
      .firstOrNull;
  final trajectory = play.ballInPlay!.payload.trajectory;
  final how = out?.payload.how;
  if (how == How.FLY_OUT || how == How.INFIELD_FLY) {
    return switch (trajectory) {
      Trajectory.LINE => 'LINEOUT',
      Trajectory.POPUP || Trajectory.BUNT_AIR => 'POPOUT',
      _ => 'FLYOUT',
    };
  }
  final onTheGround =
      trajectory == Trajectory.GROUND || trajectory == Trajectory.BUNT;
  if (onTheGround && out?.payload.atBase == 1) return 'GROUNDOUT';
  return 'OUT';
}

/// A pitch by its outcome — and, when it ended the plate appearance, by the
/// way it ended it: ball four is a WALK, strike three a K.
String _pitchWords(GameEvent pitch, List<GameEvent> visible) {
  final thrown = PitchThrown.fromJson(pitch.payload);
  final index = visible.indexWhere((e) => e.id == pitch.id);
  var endedPa = index >= 0;
  for (var i = index + 1; i < visible.length && endedPa; i++) {
    if (visible[i].type != 'PitchThrown') continue;
    endedPa =
        PitchThrown.fromJson(visible[i].payload).batterId != thrown.batterId;
    break;
  }
  if (endedPa) {
    final scoring = foldOfficialScoring(visible);
    final play = scoring.plays
        .where((p) => p.pitchEventId == pitch.id)
        .firstOrNull;
    final outcome = play == null || play.plateAppearanceIndex < 0
        ? null
        : scoring.batterOutcomes[play.plateAppearanceIndex];
    if (outcome != null && outcome.complete) {
      switch (outcome.scoring) {
        case 'walk':
          return 'WALK';
        case 'out' when thrown.outcome != Outcome.IN_PLAY:
          return 'K';
        case 'dropped_third_strike':
          return 'D3K';
      }
    }
  }
  return switch (thrown.outcome) {
    Outcome.BALL || Outcome.BALL_INTENTIONAL => 'BALL',
    Outcome.CALLED_STRIKE ||
    Outcome.SWINGING_STRIKE ||
    Outcome.FOUL_TIP ||
    Outcome.STRIKE_UNSPECIFIED => 'STRIKE',
    Outcome.FOUL || Outcome.FOUL_BUNT => 'FOUL',
    Outcome.HIT_BY_PITCH => 'HBP',
    Outcome.CATCHER_INTERFERENCE => 'CI',
    Outcome.ILLEGAL_PITCH => 'ILLEGAL PITCH',
    Outcome.IN_PLAY => 'IN PLAY',
    Outcome.UNKNOWN => 'PITCH',
  };
}

/// Whether the scorer has left the finished plate appearance behind.
///
/// True only *between* plate appearances — while one is in progress there is
/// nothing finished to seal, and her own pitches stay undoable. "Moved on" is
/// **calling the next pitch**, the first type tap; or, when the call is
/// skipped, any action belonging to that pitch. Not a new signal: the
/// record-last-pitch offer already dies on exactly this, and says so in
/// `pitch_loop_page.dart` ("starting the next call IS moving on"). This
/// generalizes it to undo.
final hasMovedOnProvider = Provider<bool>((ref) {
  return hasMovedOn(
    currentBatterId: ref
        .watch(gameControllerProvider)
        .valueOrNull
        ?.currentBatterId,
    paInProgress: ref.watch(gameControllerProvider).valueOrNull != null,
    calledType: ref.watch(callDraftProvider).pitchTypeId,
    flow: ref.watch(pitchFlowProvider),
  );
});

/// The predicate itself, as a function rather than only a provider.
///
/// `PitchFlowController` cannot read [hasMovedOnProvider] — that provider
/// watches `pitchFlowProvider`, so reading it from inside the notifier is a
/// `CircularDependencyError`. Both callers share this instead, which is the
/// point: one definition, so the button and the seal can never disagree
/// about whether the scorer has moved on.
bool hasMovedOn({
  required String? currentBatterId,
  required bool paInProgress,
  required String? calledType,
  required PitchFlowState flow,
}) {
  if (!paInProgress || currentBatterId != null) return false;
  return calledType != null ||
      flow.step != PitchStep.call ||
      flow.actual != null ||
      flow.bounce != null;
}

/// The batter at the plate, or the one due up between plate appearances.
final dueBatterProvider = Provider<String?>((ref) {
  final gs = ref.watch(gameControllerProvider).valueOrNull;
  if (gs == null) return null;
  final team = gs.battingTeamId;
  return gs.currentBatterId ?? (team == null ? null : gs.batterDue(team));
});

/// The side a batter's last visible pitch recorded (`lastBatterSide`).
final lastBatterSideProvider = FutureProvider.family<BatterSide?, String>((
  ref,
  batterId,
) async {
  ref.watch(gameControllerProvider);
  final visible = await ref
      .read(eventStoreProvider)
      .readStream(ref.read(gameSessionProvider).gameId);
  return lastBatterSide(visible, batterId);
});

/// What the scorer set on the batter strip's BATS toggle, and for whom. It
/// stops applying the moment someone else is due, so a lefty's flip never
/// carries to the next batter.
final batterSideChoiceProvider =
    StateProvider<({String batterId, BatterSide side})?>((ref) => null);

/// Which box the batter stands in, read per pitch when `PitchThrown` is
/// written (§4: per pitch, for switch hitters).
///
/// The scorer's flip for this batter, else the side her last pitch this game
/// recorded, else Right. There is no roster yet (§19.3's *bats*); when there
/// is, it goes ahead of the last pitch (Mark, 2026-11-21).
final batterSideProvider = Provider<BatterSide>((ref) {
  final batter = ref.watch(dueBatterProvider);
  if (batter == null) return BatterSide.R;
  final choice = ref.watch(batterSideChoiceProvider);
  if (choice != null && choice.batterId == batter) return choice.side;
  return ref.watch(lastBatterSideProvider(batter)).valueOrNull ?? BatterSide.R;
});

/// The call as it stood when the pitch left the hand: what `PitchThrown`
/// records as intent (§10.1).
///
/// A snapshot, not a live reference to the call draft — the draft belongs to
/// the call screen and clears when the flow resets, while this has to survive
/// until commit. Always complete (v0.40): the checkmark that freezes it only
/// exists once a zone is chosen, so a half-made call is never captured — the
/// coach finishes it, replaces it, or skips.
@immutable
class CallIntent {
  const CallIntent({
    required this.pitchTypeId,
    required this.zoneId,
    this.code,
  });

  final String pitchTypeId;
  final String zoneId;

  /// What was yelled, for the rail's echo of the call (DIA-021c). Display
  /// only — `PitchThrown` records the call, not the code.
  final String? code;
}

/// §11.1 v0.39's "record last pitch": the in-play pitch that just committed
/// without a location, held so the loop's return can offer to fill it in.
///
/// Carries the original payload because a correction (§6) is a complete
/// replacement, not a patch — the corrected event is the old payload with
/// `actualLocation` set, appended with `corrects` pointing at [eventId].
@immutable
class RecordLastPitchOffer {
  const RecordLastPitchOffer({required this.eventId, required this.payload});

  final String eventId;
  final Map<String, dynamic> payload;
}

/// One pitch's accumulating entry, across the loop's steps.
///
/// Deliberately not an event (§10.3): nothing reaches the store until
/// [PitchFlowController.commitOutcome] writes the one `PitchThrown`.
@immutable
class PitchFlowState {
  const PitchFlowState({
    this.step = PitchStep.call,
    this.intent,
    this.actual,
    this.bounce,
    this.lastPitchOffer,
    this.getawayOffer,
    this.droppedThirdStrike,
    this.notRecorded,
  });

  final PitchStep step;

  /// Null when the call was skipped (§11.2's per-pitch Scorer mode).
  final CallIntent? intent;

  /// Mutually exclusive with [bounce], as on the event (§4.1).
  final ZoneCoord? actual;
  final BounceCoord? bounce;

  /// Set while an offer to locate the previous pitch stands (§11.1 v0.39).
  /// Survives the idle call screen and dies the moment the loop moves on —
  /// which is exactly "dismisses by simply proceeding."
  final RecordLastPitchOffer? lastPitchOffer;

  /// Set between declaring a dropped third strike and saying what happened
  /// to her (§11.3 v0.46) — the two steps of one decision, not an offer
  /// standing over an already-recorded strikeout. Nothing has been written
  /// for the batter yet, so there is nothing to void or dismiss.
  final DroppedThirdStrike? droppedThirdStrike;

  /// Set when the scorer marked a getaway and there are runners it could have
  /// moved (§13.2). The advance is a prompt, never automatic — see
  /// [PitchGetawayOffer].
  final PitchGetawayOffer? getawayOffer;

  /// Set when the scorer chose an outcome and the pitch could not be
  /// written (DIA-019 N). The page says why; the entry is back on the
  /// location step, intact, so re-placing the pitch or skipping location
  /// reopens the sheet. Cleared by whatever the scorer does next, since
  /// every step builds a fresh state.
  final PitchNotRecorded? notRecorded;
}

/// Why a pitch the scorer committed was not written. Both used to return
/// silently with the outcome sheet already closed, which left the flow on
/// the outcome step with no sheet and nothing that would bring one back.
enum PitchNotRecorded {
  /// The game has not finished loading, so there is nothing to attribute
  /// the pitch to.
  gameLoading,

  /// Nobody is up: no batter of record and none due, which means no lineup
  /// has been folded.
  noBatterDue,
}

/// A dropped third strike the scorer has declared, waiting on its ending.
/// Carries what the resolution needs: the pitch its touches anchor to —
/// there is no `BallInPlay`, nothing was hit — and who is running.
/// A pitch the scorer said got away, with runners aboard to be moved by it.
///
/// §11.3's rule is automatic where the rules leave no doubt and a prompt where
/// they don't, and this is squarely the second: a runner on third often holds
/// on a ball that only trickled away. So the advance is **one tap, not zero** —
/// and the correction is action-scoped undo rather than a confirmation dialog,
/// because confirming every common case costs more taps over a game than
/// undoing the rare wrong one.
class PitchGetawayOffer {
  const PitchGetawayOffer({
    required this.pitchEventId,
    required this.move,
    required this.occupied,
  });

  final String pitchEventId;
  final RunnerMove move;

  /// Occupied bases, lead runner first — the order the advances must be
  /// written in so no runner is ever momentarily on an occupied bag.
  final List<(int, String)> occupied;
}

class DroppedThirdStrike {
  const DroppedThirdStrike({
    required this.pitchEventId,
    required this.batterId,
  });

  final String pitchEventId;
  final String batterId;
}

/// §11.3's forced chain for a walk or HBP, lead runner first — ordered so no
/// placement overwrites a base another runner is still leaving.
///
/// Only *forced* runners move: the batter takes first; each runner advances
/// only while the chain of occupied bases behind them reaches first.
List<RunnerAdvance> forcedAdvances(
  BaseState bases,
  String batterId,
  RunnerAdvanceReason reason,
) {
  final first = bases.first;
  final second = bases.second;
  final third = bases.third;
  return [
    if (third != null && second != null && first != null)
      RunnerAdvance(runnerId: third, from: 3, to: 4, reason: reason),
    if (second != null && first != null)
      RunnerAdvance(runnerId: second, from: 2, to: 3, reason: reason),
    if (first != null)
      RunnerAdvance(runnerId: first, from: 1, to: 2, reason: reason),
    RunnerAdvance(runnerId: batterId, from: 0, to: 1, reason: reason),
  ];
}

/// §11.1's state machine: call → actual → outcome → commit → back to call.
///
/// **Outcome is its own step with its own surface, never entangled with
/// location entry.** That seam is deliberate and load-bearing: under §12.2's
/// duty split (v0.39) the caller's device runs call → actual and *stops* —
/// outcome is the scorer's bundle, entered on the primary. M2 cuts the loop
/// along exactly this boundary, so nothing on the call or actual surfaces may
/// ever grow a ball/strike button.
///
/// The controller holds no game state (§5): it reads counts and bases from
/// [gameControllerProvider]'s fold and writes events through it, nothing else.
class PitchFlowController extends Notifier<PitchFlowState> {
  @override
  PitchFlowState build() => const PitchFlowState();

  /// §10.3's checkmark (v0.40): the coach confirmed the pending call was
  /// used. Freeze it as this pitch's intent and move to actual-location
  /// entry. Guarded rather than trusted — the checkmark only renders with a
  /// pending call, but a stale tap must not advance an empty flow. With no
  /// call to confirm, [skipCall] is the way forward.
  void pitchThrown() {
    final pending = ref.read(callDraftProvider).pending;
    if (pending == null) return;
    state = PitchFlowState(
      step: PitchStep.actual,
      intent: CallIntent(
        pitchTypeId: pending.pitchTypeId,
        zoneId: pending.zoneId,
        code: pending.code,
      ),
    );
  }

  /// §11.2's per-pitch Scorer mode: no call captured at all. Clears any
  /// half-made draft — skipping *is* the statement that this pitch has no
  /// recorded intent.
  void skipCall() {
    ref.read(callDraftProvider.notifier).clear();
    state = const PitchFlowState(step: PitchStep.actual);
  }

  void actualCommitted(ZoneCoord coord) {
    state = PitchFlowState(
      step: PitchStep.outcome,
      intent: state.intent,
      actual: coord,
    );
  }

  void bounceCommitted(BounceCoord coord) {
    state = PitchFlowState(
      step: PitchStep.outcome,
      intent: state.intent,
      bounce: coord,
    );
  }

  /// §11.2's skip-location affordance: on to the outcome with no location —
  /// a real choice under pressure, not a failure mode.
  void skipLocation() {
    state = PitchFlowState(step: PitchStep.outcome, intent: state.intent);
  }

  /// Back from the actual step: the rail's first stop (DIA-021c). The pending
  /// call is still on screen when we get there — it persists until the pitch
  /// result is entered (§10.3).
  void backToCall() {
    state = PitchFlowState(intent: state.intent);
  }

  /// DIA-021b's *Discard pitch*, in each pitch screen's bottom bar: drop the
  /// call and anything located, and start this pitch over on an empty call
  /// screen. Nothing was written, so there is nothing to void. The
  /// record-last offer survives — it is about the pitch before this one.
  void discardPitch() {
    ref.read(callDraftProvider.notifier).clear();
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);
  }

  /// Dismissing the outcome sheet without a choice: back to the location
  /// step with everything gathered intact — nothing committed, nothing
  /// lost. The placed location stays on the canvas; re-placing or
  /// re-confirming reopens the sheet.
  void backToActual() {
    state = PitchFlowState(
      step: PitchStep.actual,
      intent: state.intent,
      actual: state.actual,
      bounce: state.bounce,
      lastPitchOffer: state.lastPitchOffer,
    );
  }

  /// The one write of the loop: `PitchThrown`, plus the strikeout's
  /// `RunnerOut` when the loop itself is sure of it (§11.3).
  /// [uncaughtThirdStrike] is the scorer declaring, with the pitch, that
  /// she is running — §11.3's equivalent of putting the ball in play. The
  /// automatic strikeout out is not written when it is set.
  ///
  /// Returns whether the pitch was written. When it was not, the flow goes
  /// back to the location step with the entry intact and says why
  /// ([PitchFlowState.notRecorded]) — never silently, which is what used to
  /// strand the scorer on a sheet that had already closed.
  Future<bool> commitOutcome(
    Outcome outcome, {
    bool uncaughtThirdStrike = false,
    BatterAction? batterAction,
    RunnerMove? onTheBases,
  }) async {
    final game = ref.read(gameControllerProvider.notifier);
    final gs = ref.read(gameControllerProvider).valueOrNull;
    if (gs == null) return _notRecorded(PitchNotRecorded.gameLoading);

    final session = ref.read(gameSessionProvider);
    final side = ref.read(batterSideProvider);
    // A batter is only ever due inside a half, so no batting team means no
    // batter: the same refusal either way.
    final battingTeam = gs.battingTeamId;
    if (battingTeam == null) {
      return _notRecorded(PitchNotRecorded.noBatterDue);
    }
    final batterId = gs.currentBatterId ?? gs.batterDue(battingTeam);
    if (batterId == null) return _notRecorded(PitchNotRecorded.noBatterDue);

    final intent = state.intent;
    final buntInPlay =
        outcome == Outcome.IN_PLAY && batterAction == BatterAction.BUNT;
    // The one crossing from the batter-relative call frame to the absolute
    // coordinate the event stores (§10.1): mirrored here, at write time.
    final zone = intent == null
        ? null
        : ref.read(teamCallConfigProvider).layout.byId(intent.zoneId);

    final payload = PitchThrown(
      batterId: batterId,
      batterSide: side,
      // The fielding team's pitcher (DIA-009b): ours in their half, theirs
      // in ours.
      pitcherId: session.pitcherFacing(battingTeam),
      intendedType: intent?.pitchTypeId,
      intendedZoneId: intent?.zoneId,
      intendedLocation: zone?.absoluteCentroid(side),
      actualLocation: state.actual,
      bounceLocation: state.bounce,
      outcome: outcome,
      // §4.1: what she was doing, orthogonal to what the pitch did. Absent is
      // the conventional posture and is the overwhelming majority.
      //
      // A bunt put in play is the exception (DIA-019 M): the batted ball's
      // trajectory says it — `bunt` or `bunt_air` — so storing it here too
      // would be a second copy that could disagree with the first, and
      // Bunt on this sheet would land differently from Bunt in the field's
      // trajectory row. The play opens knowing, instead.
      batterAction: buntInPlay ? null : batterAction,
    ).toJson();
    // Lead runner first, so the batch never puts a runner on an occupied bag.
    final occupied = <(int, String)>[
      if (gs.bases.third case final r?) (3, r),
      if (gs.bases.second case final r?) (2, r),
      if (gs.bases.first case final r?) (1, r),
    ];
    final event = await game.append(type: 'PitchThrown', payload: payload);

    // The call draft clears on every path out of here — the pitch happened,
    // so the call is spent whatever comes next.
    ref.read(callDraftProvider.notifier).clear();

    // Consequences (§11.3) — automatic where the rules leave no doubt,
    // a prompt where they don't. `unknown` never reaches any of them: no
    // known outcome, no consequence.
    DroppedThirdStrike? d3k;
    if (outcome != Outcome.UNKNOWN) {
      final effect = applyPitchCountEffect(gs.balls, gs.strikes, outcome);
      final struckOut = effect.endsPlateAppearance && effect.strikes >= 3;

      // Strike three: the loop records the out itself (§11.3). A real D3K —
      // uncaught, batter runs — is reversed with one action-scoped undo (the
      // pitch and this out, one unit) until DIA-008's resolution flow lands.
      // Arming that flow keys on the catch, not the pitch (§11.3 v0.41): a
      // blocked ball and a dropped clean strike are equally live, and the
      // catcher-misplay entry that detects the second is DIA-008's play
      // chain, so no per-outcome guard here could be honest.
      // §11.3 v0.46: an uncaught third strike is declared with the pitch,
      // not corrected afterwards — it is the equivalent of a ball put in
      // play (Mark), an outcome that opens a surface rather than a note on
      // a strikeout. Declaring it up front means the automatic out is
      // never written, so there is nothing to void and no phantom out in
      // the stream.
      if (struckOut && uncaughtThirdStrike) {
        d3k = DroppedThirdStrike(pitchEventId: event.id, batterId: batterId);
      } else if (struckOut) {
        await game.append(
          type: 'RunnerOut',
          payload: RunnerOut(
            runnerId: batterId,
            atBase: 1,
            how: How.STRIKEOUT,
          ).toJson(),
        );
      }

      // Walk / HBP: the forced chain auto-applies (§11.3 v0.41) — rulebook
      // arithmetic with nothing to decide, and the mistapped-outcome error a
      // confirm couldn't catch is what action-scoped undo is for. The chain
      // reads the *pre-advance* bases, which the fold hasn't moved (bases
      // only change on RunnerAdvance, never inferred from an outcome).
      final walked = effect.endsPlateAppearance && effect.balls >= 4;
      if (walked ||
          outcome == Outcome.HIT_BY_PITCH ||
          outcome == Outcome.CATCHER_INTERFERENCE) {
        // Catcher's interference carries its ⚖ (§4.5) ahead of the award —
        // the judicial fact the E2 derivation reads (§13.2 v0.43).
        if (outcome == Outcome.CATCHER_INTERFERENCE) {
          await game.append(
            type: 'RuleCall',
            payload: RuleCall(
              callType: CallType.INTERFERENCE_CATCHER,
              againstPosition: 2,
            ).toJson(),
          );
        }
        final reason = switch (outcome) {
          Outcome.HIT_BY_PITCH => RunnerAdvanceReason.HBP,
          Outcome.CATCHER_INTERFERENCE =>
            RunnerAdvanceReason.CATCHER_INTERFERENCE,
          _ => RunnerAdvanceReason.WALK,
        };
        for (final advance in forcedAdvances(gs.bases, batterId, reason)) {
          await game.append(type: 'RunnerAdvance', payload: advance.toJson());
        }
      }
    }

    // A steal with more than one runner aboard goes straight to the field
    // (DIA-019 K): "everybody up one" is right for a ball that got away and
    // wrong for a steal — first and third, the runner on third almost always
    // holds — and a prompt whose only answer is the field is not a question.
    // The catcher has the ball, so she is seeded holding it: caught stealing
    // is a throw from her.
    final steal =
        onTheBases == RunnerMove.stolenBase &&
        outcome != Outcome.IN_PLAY &&
        d3k == null;
    if (steal && occupied.length > 1) {
      await ref
          .read(playDraftProvider.notifier)
          .startBetweenPitches(pitchEventId: event.id);
    }

    // In play: open the field surface (§15.1, DIA-008) for the play that is
    // now unfolding. The draft owns the screen from here — the loop page
    // switches on its presence — and the flow state below still resets, so
    // the call surface (and the standing offer) is what commit/discard
    // returns to.
    if (outcome == Outcome.IN_PLAY) {
      await ref
          .read(playDraftProvider.notifier)
          .start(
            pitchEventId: event.id,
            batterId: batterId,
            bunted: buntInPlay,
          );
    }

    // Loop closes. A pitch that went unlocated gets the standing offer to fix
    // that (§11.1 v0.39) — it blocks nothing and dies the moment the loop
    // moves on.
    //
    // Two outcomes arm it, for one reason (v0.53): the scorer's attention
    // left the zone. On contact that is obvious; on an uncaught third strike
    // it is the same — the batter is running. Everything else does not
    // qualify, and arming this for *every* unlocated pitch would put the
    // affordance on nearly every call screen of a scorer who skips location
    // routinely.
    state = PitchFlowState(
      lastPitchOffer:
          (outcome == Outcome.IN_PLAY || d3k != null) &&
              state.actual == null &&
              state.bounce == null
          ? RecordLastPitchOffer(eventId: event.id, payload: payload)
          : null,
      droppedThirdStrike: d3k,
      // Only when somebody could have moved: rule 9.13 charges a getaway on
      // its consequence, so with the bases empty there is nothing to offer.
      getawayOffer:
          (onTheBases != null &&
              d3k == null &&
              occupied.isNotEmpty &&
              !(steal && occupied.length > 1))
          ? PitchGetawayOffer(
              pitchEventId: event.id,
              move: onTheBases,
              occupied: occupied,
            )
          : null,
    );
    return true;
  }

  /// Back to the location step with everything gathered, and the reason
  /// raised — the same place dismissing the sheet returns to.
  bool _notRecorded(PitchNotRecorded why) {
    state = PitchFlowState(
      step: PitchStep.actual,
      intent: state.intent,
      actual: state.actual,
      bounce: state.bounce,
      lastPitchOffer: state.lastPitchOffer,
      notRecorded: why,
    );
    return false;
  }

  /// The whole play, the overwhelming majority of the time: everybody up one.
  ///
  /// Written lead runner first so no runner is ever momentarily standing on an
  /// occupied bag, and as one batch so a single action-scoped undo takes the
  /// advances off without touching the pitch beneath them. A passed ball also
  /// mints the catcher's misplay touch and links every advance to it — §13.2's
  /// pair, the same shape the D3K resolution writes.
  Future<void> getawayAdvanceAll() async {
    final offer = state.getawayOffer;
    if (offer == null) return;
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);

    final passedBall = offer.move == RunnerMove.passedBall;
    // A steal is the advance alone: no `cause`, since the ball did not get
    // away, and no touch (§15.6's stolen base, written from the sheet).
    final reason = switch (offer.move) {
      RunnerMove.passedBall => 'passed_ball',
      RunnerMove.wildPitch => 'wild_pitch',
      RunnerMove.stolenBase => 'stolen_base',
    };
    await ref.read(gameControllerProvider.notifier).appendAllPending([
      if (passedBall)
        PendingEvent(
          type: 'FielderTouch',
          localKey: 'pb',
          payload: FielderTouch(
            anchorEventId: offer.pitchEventId,
            position: 2,
            touchType: TouchType.MISSED_CATCH,
          ).toJson(),
        ),
      for (final (base, runnerId) in offer.occupied)
        PendingEvent(
          type: 'RunnerAdvance',
          payload: {
            'runnerId': runnerId,
            'from': base,
            'to': base + 1,
            'reason': reason,
            if (passedBall) 'enabledByTouchId': localRef('pb'),
          },
        ),
    ]);
  }

  /// Anything else — she held, or somebody was thrown out. Opens §15.6's
  /// surface. After a getaway the ball is **loose**: a wild pitch's physics
  /// is the *absence* of a touch (§13.2), so there is nothing on the pitch
  /// to read and seeding the catcher would assert something that did not
  /// happen. After a steal the catcher has it — that is where a caught
  /// stealing's throw starts.
  Future<void> getawayToField() async {
    final offer = state.getawayOffer;
    if (offer == null) return;
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);
    await ref
        .read(playDraftProvider.notifier)
        .startBetweenPitches(
          pitchEventId: offer.pitchEventId,
          heldBy: offer.move == RunnerMove.stolenBase ? 2 : null,
        );
  }

  /// §11.3's D3K resolution, written as one batch and one undo unit.
  ///
  /// Nothing needs undoing first: declaring the dropped third strike with
  /// the pitch means the automatic strikeout out was never appended, so
  /// this only ever *adds* what happened. Clearing the state before the
  /// append is what keeps a second tap from writing the ending twice.
  Future<void> _resolveD3k(
    List<PendingEvent> Function(DroppedThirdStrike) build,
  ) async {
    final offer = state.droppedThirdStrike;
    if (offer == null) return;
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);
    await ref
        .read(gameControllerProvider.notifier)
        .appendAllPending(build(offer));
  }

  /// Thrown out at first — the everyday ending. She is out either way,
  /// which makes a bare strikeout look sufficient; it is not, because it
  /// credits nobody, and throwing runners out is most of what a catcher's
  /// line is made of. So the throw is recorded as a real chain and the out
  /// names who made it: putout 3, assist 2.
  Future<void> d3kOutOnThrow() => _resolveD3k(
    (offer) => [
      PendingEvent(
        type: 'FielderTouch',
        localKey: 'c',
        payload: FielderTouch(
          anchorEventId: offer.pitchEventId,
          position: 2,
          touchType: TouchType.FIELDED,
        ).toJson(),
      ),
      PendingEvent(
        type: 'FielderTouch',
        localKey: 'f',
        payload: FielderTouch(
          anchorEventId: offer.pitchEventId,
          position: 3,
          touchType: TouchType.RECEIVED_THROW,
        ).toJson(),
      ),
      PendingEvent(
        type: 'RunnerOut',
        payload: {
          'runnerId': offer.batterId,
          'atBase': 1,
          'how': 'strikeout_d3k_throw',
          'putoutTouchId': localRef('f'),
        },
      ),
    ],
  );

  /// Tagged by the catcher, who never had to throw.
  Future<void> d3kOutOnTag() => _resolveD3k(
    (offer) => [
      PendingEvent(
        type: 'FielderTouch',
        localKey: 'c',
        payload: FielderTouch(
          anchorEventId: offer.pitchEventId,
          position: 2,
          touchType: TouchType.TAG_APPLIED,
        ).toJson(),
      ),
      PendingEvent(
        type: 'RunnerOut',
        payload: {
          'runnerId': offer.batterId,
          'atBase': 1,
          'how': 'tag',
          'putoutTouchId': localRef('c'),
        },
      ),
    ],
  );

  /// Safe, and the ball was the pitcher's doing.
  ///
  /// `reason` stays `dropped_third_strike` — that is why she was *entitled* to
  /// run, and the batting line reads it — while `cause` says what happened to
  /// the ball (§13.2 v0.50). The two used to be one field, so this said only
  /// the first and the projection inferred the second from whether a touch
  /// existed.
  Future<void> d3kSafeWildPitch() => _resolveD3k(
    (offer) => [
      PendingEvent(
        type: 'RunnerAdvance',
        payload: {
          'runnerId': offer.batterId,
          'from': 0,
          'to': 1,
          'reason': 'dropped_third_strike',
          'cause': 'wild_pitch',
        },
      ),
    ],
  );

  /// Safe, and the catcher should have had it: the §13.2 pair.
  Future<void> d3kSafePassedBall() => _resolveD3k(
    (offer) => [
      PendingEvent(
        type: 'FielderTouch',
        localKey: 'pb',
        payload: FielderTouch(
          anchorEventId: offer.pitchEventId,
          position: 2,
          touchType: TouchType.MISSED_CATCH,
        ).toJson(),
      ),
      PendingEvent(
        type: 'RunnerAdvance',
        payload: {
          'runnerId': offer.batterId,
          'from': 0,
          'to': 1,
          'reason': 'dropped_third_strike',
          'cause': 'passed_ball',
          'enabledByTouchId': localRef('pb'),
        },
      ),
    ],
  );

  /// Anything else — play #5's throw into right field, a runner moving on
  /// the same ball. Opens the field, where a dropped third strike is just a
  /// pitch-anchored draft with the batter running (§15.6 v0.45): nothing on
  /// that surface is D3K-specific, so play #5 is entered with the ordinary
  /// play grammar.
  Future<void> d3kToField() async {
    final offer = state.droppedThirdStrike;
    if (offer == null) return;
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);
    await ref
        .read(playDraftProvider.notifier)
        .startBetweenPitches(
          pitchEventId: offer.pitchEventId,
          batterId: offer.batterId,
        );
  }

  /// Undo, with the scorer's own entry handed back (§11.3, DIA-019b).
  ///
  /// Mark: *"if we record a pitch, say a ball, and then click undo, we're
  /// undoing the location and the call as well. This is wrong."* He is right,
  /// and the reason is that the call, the location and the outcome ride into
  /// the store as **one** `PitchThrown`: voiding it is correct for the stream
  /// and throws away two answers the scorer never wanted to redo. Mistap
  /// "Ball" for "Called strike" and you re-enter the wristband code and the
  /// zone to fix a wrong button.
  ///
  /// So the void stands and the *entry* comes back: the loop lands on the
  /// **location** step with the call and the placed location intact, one
  /// long-press from the outcome sheet again.
  ///
  /// Not the outcome step, which is where this first landed (Mark, 2026-08-31)
  /// — the sheet is modal and its scrim covers the count HUD, so an undo that
  /// reopened it made the *next* undo untappable. Unlimited-depth
  /// action-scoped undo (§6, §11.3) is an existing property and the
  /// acceptance script peels three levels, so reopening the sheet would have
  /// traded a working behavior for this one. Landing on the canvas also shows
  /// the zone and the dot still sitting there, which answers "did it keep
  /// what I typed?" more directly than a sheet floating over them.
  ///
  /// **Everything automatic stays voided** (Mark): "if it happened
  /// automatically, then one undo should undo everything that happened
  /// automatically." A walk's forced chain and the strikeout's `RunnerOut`
  /// are already in the same undo unit and stay gone. Nothing she typed is
  /// automatic, and nothing automatic survives — the line falls in the same
  /// place from either side.
  ///
  /// The **call draft is deliberately not restored.** The wristband code is
  /// not on the event (only the type and the zone are), so rebuilding the
  /// draft would roll a *different* code and show the coach a number that was
  /// never on the band. [CallIntent] holds what the event actually knows, and
  /// that is what rides the recommit.
  Future<void> undoLast() async {
    // §15.5 v0.60: never with a play open. The field's own Leave field,
    // Start play over and Back one cover everything this used to do there,
    // and the button is disabled while a draft is up (`undoLabelProvider`);
    // this guard is for a caller that reaches it anyway.
    if (ref.read(playDraftProvider).valueOrNull != null) return;
    await _voidLastAndRestore(PitchStep.actual);
  }

  /// §15.5 v0.60's **Leave field**.
  ///
  /// On a batted ball it takes the play off the screen **and** voids the
  /// `in_play` pitch beneath it, but reopens that pitch's *result* — not its
  /// location — with the call and location still entered. Mark: *"Leave
  /// field should not take the pitch with it"*: the scorer who left the field
  /// was wrong about the result, not about where the ball went in.
  ///
  /// A between-pitch entry hangs off no outcome of its own, so there this
  /// closes the field and records nothing; the pitch before it stands. The
  /// field's bar only gets here between pitches with nothing entered, or
  /// after the scorer chose to discard an unfinished entry — a finished one
  /// is committed instead (§15.5 v0.63).
  Future<void> leaveField() async {
    final draft = ref.read(playDraftProvider).valueOrNull;
    if (draft == null) return;
    await ref.read(playDraftProvider.notifier).discard();
    if (!draft.battedBall) return;

    // *Its* pitch, not the last action (§15.5 v0.63): after undo reopened a
    // committed play, the last action can be a location backfilled onto
    // this very pitch, and undoing that would leave the pitch standing with
    // nothing on it.
    await _sealIfMovedOn();
    final before = await _visibleStream();
    final voided = await ref
        .read(gameControllerProvider.notifier)
        .voidPitch(draft.pitchEventId);
    if (voided == null) return;
    _sealAfterVoid(before);
    _handBack(voided, PitchStep.outcome);
  }

  /// Voids the last undo unit and hands back what it took: a pitch's call
  /// and location on [step], or a play reopened on the field.
  Future<void> _voidLastAndRestore(PitchStep step) async {
    final game = ref.read(gameControllerProvider.notifier);
    await _sealIfMovedOn();

    // Read the wall **before** voiding anything. Afterwards is too late: the
    // undo may have emptied the plate appearance, and a boundary computed
    // from the collapsed stream points at the *previous* batter — which is
    // the cascade the seal exists to stop, not the wall that stops it.
    final before = await _visibleStream();

    final voided = await game.undoLast(
      floorEventId: ref.read(undoFloorProvider),
    );
    if (voided == null) return;
    _sealAfterVoid(before);

    if (voided.type != 'PitchThrown') {
      await _reopenPlay(voided, before);
      return;
    }
    _handBack(voided, step);
  }

  void _sealAfterVoid(List<GameEvent> before) {
    if (before.isNotEmpty) {
      ref.read(undoFloorProvider.notifier).sealAt(_paFloorOf(before), before);
    }
  }

  /// The pitch's call and location, back on [step] (§11.3, DIA-019b).
  void _handBack(GameEvent voided, PitchStep step) {
    final pitch = PitchThrown.fromJson(voided.payload);
    final type = pitch.intendedType;
    final zone = pitch.intendedZoneId;
    state = PitchFlowState(
      step: step,
      // Both or neither: a call is a type *and* a zone (§10.3), and the
      // pitch that skipped the call has neither.
      intent: (type != null && zone != null)
          ? CallIntent(pitchTypeId: type, zoneId: zone)
          : null,
      actual: pitch.actualLocation,
      bounce: pitch.bounceLocation,
    );
  }

  /// Undoing a play hands it back to edit (§15.5 v0.63), the way undoing a
  /// pitch hands back its call and location. Mark: *"if I'm back on the
  /// pitch screen and I pick undo single, I think it should then take me
  /// back to the field"* — and a between-pitch entry the same way.
  ///
  /// The play comes back as the scorer entered it, from the copy kept at
  /// commit. Without one, a batted ball still reopens — empty, on its pitch
  /// — because an `in_play` pitch with no play on it is not a state the
  /// scorer should be left in; a between-pitch entry with no copy is simply
  /// gone, since nothing hangs off its absence.
  Future<void> _reopenPlay(GameEvent root, List<GameEvent> before) async {
    final play = ref.read(playDraftProvider.notifier);
    if (root.type == 'BallInPlay') {
      final pitchId = BallInPlay.fromJson(root.payload).pitchEventId;
      final kept = await play.reopenCommitted(
        (kept) => _isTheUndone(kept, root, (draft) {
          return draft.battedBall && draft.pitchEventId == pitchId;
        }),
      );
      if (kept != null) return;
      final pitch = before.where((e) => e.id == pitchId).firstOrNull;
      if (pitch == null) return;
      await play.start(
        pitchEventId: pitchId,
        batterId: PitchThrown.fromJson(pitch.payload).batterId,
      );
      return;
    }
    // A between-pitch entry hangs off the pitch before it (§15.6 v0.45).
    final index = before.indexWhere((e) => e.id == root.id);
    String? anchor;
    for (var i = index - 1; i >= 0; i--) {
      if (before[i].type == 'PitchThrown') {
        anchor = before[i].id;
        break;
      }
    }
    if (anchor == null) return;
    await play.reopenCommitted(
      (kept) => _isTheUndone(kept, root, (draft) {
        return !draft.battedBall && draft.pitchEventId == anchor;
      }),
    );
  }

  /// Whether [kept] is the copy of the entry undo just voided. Since v0.70
  /// the batch says so exactly: two between-pitch entries hanging off the
  /// same pitch are told apart by it, where the anchor alone took the
  /// newer one's copy for either. Copies and events from before v0.70 have
  /// no batch, and fall back to [byAnchor].
  bool _isTheUndone(
    KeptPlay kept,
    GameEvent root,
    bool Function(PlayDraft) byAnchor,
  ) {
    final batch = root.batchId;
    if (batch != null && kept.batchId != null) return kept.batchId == batch;
    return byAnchor(kept.draft);
  }

  Future<List<GameEvent>> _visibleStream() => ref
      .read(eventStoreProvider)
      .readStream(ref.read(gameSessionProvider).gameId);

  /// The last event of the plate appearance *before* the current one — the
  /// wall undo may not pass once frozen.
  String _paFloorOf(List<GameEvent> visible) {
    String? currentBatter;
    for (final event in visible.reversed) {
      if (event.type != 'PitchThrown') continue;
      currentBatter = PitchThrown.fromJson(event.payload).batterId;
      break;
    }
    if (currentBatter == null) return visible.last.id;
    for (var i = visible.length - 1; i >= 0; i--) {
      final event = visible[i];
      if (event.type != 'PitchThrown') continue;
      if (PitchThrown.fromJson(event.payload).batterId != currentBatter) {
        return event.id;
      }
    }
    // Nothing before her: the first plate appearance of the game has no wall
    // behind it, so anchor on the bootstrap rather than inventing one.
    return visible.first.id;
  }

  /// Freezes the wall once [hasMovedOnProvider] says the scorer has left the
  /// finished plate appearance behind. The button reads the same predicate
  /// to disable itself; this is where it becomes permanent.
  Future<void> _sealIfMovedOn() async {
    final gs = ref.read(gameControllerProvider).valueOrNull;
    final movedOn = hasMovedOn(
      currentBatterId: gs?.currentBatterId,
      paInProgress: gs != null,
      calledType: ref.read(callDraftProvider).pitchTypeId,
      flow: state,
    );
    if (!movedOn) return;
    final visible = await _visibleStream();
    if (visible.isEmpty) return;
    ref.read(undoFloorProvider.notifier).sealAt(visible.last.id, visible);
  }

  /// Take the standing offer (§11.1 v0.39): open location entry for the
  /// pitch that already committed.
  void takeLastPitchOffer() {
    final offer = state.lastPitchOffer;
    if (offer == null) return;
    state = PitchFlowState(step: PitchStep.recordLast, lastPitchOffer: offer);
  }

  /// Back out of location entry without deciding — the offer keeps standing.
  void cancelRecordLast() {
    state = PitchFlowState(lastPitchOffer: state.lastPitchOffer);
  }

  /// Decline for good: the pitch stays honestly unlocated (null means "not
  /// captured", §12.4 — never a fabricated coordinate).
  void dismissLastPitchOffer() {
    state = const PitchFlowState();
  }

  /// The backfill itself: a §6 correction — the committed payload with its
  /// location filled in, `corrects` pointing at the original. The stream
  /// shows the corrected pitch at the original's position; provenance shows
  /// when and by whom the location arrived.
  Future<void> recordLastLocation(ZoneCoord coord) =>
      _backfill('actualLocation', coord.toJson());

  /// The same correction for a pitch that bounced (§4.1's other field).
  ///
  /// The canvas offers the hinge because a dropped third strike is most often
  /// a ball in the dirt (v0.53) — an offer that could only record a frontal
  /// location would miss the case that motivates it.
  Future<void> recordLastBounce(BounceCoord coord) =>
      _backfill('bounceLocation', coord.toJson());

  /// §4.1's mutual exclusion holds here by construction rather than by check:
  /// the offer only arms when *both* location fields are null, so filling one
  /// in leaves the other null however the scorer answers.
  Future<void> _backfill(String field, Map<String, dynamic> json) async {
    final offer = state.lastPitchOffer;
    if (offer == null) return;
    final corrected = Map<String, dynamic>.from(offer.payload)..[field] = json;
    await ref
        .read(gameControllerProvider.notifier)
        .append(
          type: 'PitchThrown',
          payload: corrected,
          corrects: offer.eventId,
        );
    state = const PitchFlowState();
  }

  /// §11.2's two-finger bailout: drop the current pitch to the giant
  /// outcome-only row, keeping whatever was already gathered — a call or a
  /// location entered before the chaos still rides the commit.
  ///
  /// Inert on [PitchStep.recordLast]: there the pitch is already committed,
  /// and bailing would strand a §6 correction, not simplify entry.
  void bailout() {
    if (state.step == PitchStep.recordLast) {
      return;
    }
    // Bailing from the call step: the intent snapshot that [pitchThrown]
    // would have taken hasn't happened yet — take it here, so a call made
    // before the chaos still rides the commit.
    var intent = state.intent;
    if (state.step == PitchStep.call) {
      final pending = ref.read(callDraftProvider).pending;
      intent = pending == null
          ? null
          : CallIntent(
              pitchTypeId: pending.pitchTypeId,
              zoneId: pending.zoneId,
            );
    }
    state = PitchFlowState(
      step: PitchStep.bailout,
      intent: intent,
      actual: state.actual,
      bounce: state.bounce,
    );
  }

  /// §12.5's checkpoint: "the scoreboard says this — make it so."
  Future<void> correctCount({required int balls, required int strikes}) async {
    await ref
        .read(gameControllerProvider.notifier)
        .append(
          type: 'CountCorrection',
          payload: CountCorrection(balls: balls, strikes: strikes).toJson(),
        );
  }
}

final pitchFlowProvider = NotifierProvider<PitchFlowController, PitchFlowState>(
  PitchFlowController.new,
);
