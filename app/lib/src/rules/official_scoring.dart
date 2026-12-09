import 'dart:math';

import 'package:diamond/src/events/generated/events.dart';
import 'package:diamond/src/field/field_profile.dart';
import 'package:diamond/src/rules/batted_ball.dart';
import 'package:diamond/src/rules/earned_runs.dart';
import 'package:diamond/src/rules/game_state.dart';
import 'package:diamond/src/rules/game_state_fold.dart';
import 'package:diamond/src/rules/pitch_count_effect.dart';
import 'package:diamond/src/rules/received.dart';

/// The §13.2 misplay vocabulary — the only touch types an official error
/// can ever be charged against, and the single definition the whole app
/// reads (the draft's amber rendering and leg reasons included).
///
/// `tag_missed` is one of them (v0.43): recording a missed tag *is* the
/// claim that she muffed it, and anything worth putting in the play-by-play
/// has to be chargeable. A runner who beats the tag on a great slide is not
/// a missed tag — she is simply safe, and nothing is recorded at all.
/// `deflected` stays out: the ball that hit her with no play to be made is
/// a physical fact, never fault.
const Set<TouchType> misplayTouchTypes = {
  TouchType.DROPPED,
  TouchType.BOBBLED,
  TouchType.BOOTED,
  TouchType.WILD_THROW,
  TouchType.MISSED_CATCH,
  TouchType.TAG_MISSED,
};

/// Failing to receive a *pitch* (§13.2) — one touch type, because receiving
/// a pitch is binary. Whether she got a glove on it or it went straight past
/// her changes nothing that is scored, and the scorer is never asked to say
/// which: the question at entry is "passed ball?", yes or no. `missed_catch`
/// is the spelling precisely because it claims less than `dropped`, which
/// would assert she had it and lost it.
///
/// A misplay of this type anchored to a `PitchThrown` rather than a
/// `BallInPlay` is a passed ball — its own statistic, and never an official
/// error; a wild pitch is the same moment with no touch recorded at all.
/// Two misplays that *can* anchor to a pitch stay chargeable: `wild_throw`,
/// because a throw is a thrown ball (the catcher who airmails first base on
/// a dropped third strike is still charged, §14 play #5), and `tag_missed`,
/// because muffing a tag on the batter-runner is a play on her rather than a
/// failure to receive.
const Set<TouchType> pitchReceivingTouchTypes = {TouchType.MISSED_CATCH};

/// Official-scoring category of a charged error, derived from the physical
/// touch type — never entered by the scorer (spec §13.1).
enum OfficialErrorKind {
  fielding('fielding'),
  throwing('throwing'),
  catching('catching'),

  /// Catcher's interference (§4.1 v0.43): an error by rule — E2 with no
  /// misplay touch behind it.
  interference('interference');

  const OfficialErrorKind(this.wire);

  /// The string form fixtures and serialized output use.
  final String wire;
}

/// Why the misplay had a consequence (§13.2's clause (b)) — which of the
/// three consequence tests charged this error.
enum OfficialErrorBasis {
  reached('reached'),
  advance('advance'),
  runnerSurvived('runner_survived'),
  prolongedAtBat('prolonged_at_bat');

  const OfficialErrorBasis(this.wire);

  /// The string form fixtures and serialized output use.
  final String wire;
}

/// One charged official error (projection output, spec §13.2).
class OfficialError {
  const OfficialError({
    required this.touchEventId,
    required this.position,
    required this.kind,
    required this.basis,
  });

  final String touchEventId;
  final int position;
  final OfficialErrorKind kind;
  final OfficialErrorBasis basis;
}

/// Which half of §13.2's WP/PB pair a pitch that got away was.
enum PitchGetawayKind {
  /// The pitcher's doing — the ball was so high, wide, or low that no
  /// catcher controls it with ordinary effort. Physically, an uncaught
  /// pitch with no catcher misplay touch against it.
  wildPitch('wild_pitch'),

  /// The catcher's doing — a pitch she should have held. Physically, an
  /// ordinary-effort catcher misplay touch against the pitch.
  passedBall('passed_ball');

  const PitchGetawayKind(this.wire);

  /// The string form fixtures and serialized output use.
  final String wire;
}

/// One pitch that got away and let somebody move (§13.2, rule 9.13).
///
/// Charged exactly once per pitch however many runners advance on it, and
/// never charged at all when nobody does — a ball in the dirt the catcher
/// blocks and keeps in front of her is not a wild pitch. This is the same
/// consequence test official errors use, applied to the battery instead of
/// the glove, and it is what §13.3's earned-run reconstruction reads when
/// it replays the inning "as if errors and passed balls hadn't happened."
class PitchGetaway {
  const PitchGetaway({
    required this.pitchEventId,
    required this.kind,
    required this.pitcherId,
    required this.advanceEventIds,
    this.touchEventId,
    this.position,
  });

  final String pitchEventId;
  final PitchGetawayKind kind;

  /// Charged to the pitcher on a wild pitch; carried on a passed ball too,
  /// since the run it lets in is still scored against her.
  final String pitcherId;

  /// Every advance this one pitch enabled — `N` runners, one charge.
  final List<String> advanceEventIds;

  /// The catcher's misplay touch, on a passed ball. Null on a wild pitch:
  /// the absence of a touch is precisely what makes it one.
  final String? touchEventId;

  /// The misplaying fielder on a passed ball (2 in every real game). Null
  /// on a wild pitch.
  final int? position;
}

/// One misplay for the development ledger (§13.1 layer 1) — logged whether
/// or not an official error was charged.
class MisplayRecord {
  const MisplayRecord({
    required this.touchEventId,
    required this.position,
    required this.touchType,
  });

  final String touchEventId;
  final int position;
  final TouchType touchType;

  /// Resolved judgment: the explicit flag if recorded, else the §13.2
  /// default (`booted`/`missed_catch`/`dropped` -> true), else null —
  /// "prompt the scorer", unresolved, and never charged while null.
}

/// The batter's official result for one plate appearance.
class BatterOutcome {
  const BatterOutcome({
    required this.batterId,
    required this.complete,
    required this.scoring,
    required this.hit,
    required this.rbi,
    required this.atBat,
    required this.sacrifice,
  });

  final String batterId;

  /// Whether the plate appearance finished — she reached, or she was retired.
  ///
  /// Explicit because the alternative was worse: [atBat] `false` used to mean
  /// both *"a completed PA that is not an at-bat"* (a walk, a sacrifice) and
  /// *"a PA that has not finished"*, which would give a correct AB and a wrong
  /// OBP — the nastier failure, because it looks plausible. The old `'batting'`
  /// sentinel smuggled the same fact through [scoring], a field that means
  /// something else.
  final bool complete;

  /// 'out', 'single'..'home_run', 'reached_on_error', or the wire form of
  /// a non-batted reach reason ('walk', 'dropped_third_strike', ...).
  ///
  /// Null exactly when [complete] is false: a batter still standing at the
  /// plate has no result yet.
  final String? scoring;

  final bool hit;
  final int rbi;

  /// Whether this plate appearance is charged as an at-bat. Walks, HBP,
  /// catcher's interference and obstruction awards are plate appearances
  /// but not at-bats (§13, v0.43) — the distinction batting average turns
  /// on. Sacrifices (§13.6) are the other exclusion.
  ///
  /// Computed explicitly on every path. It used to default to `true`, and
  /// that default is what hid the sacrifice bug: three of the four return
  /// paths never consulted the judgment at all, so any sacrifice where the
  /// batter reached base lost the credit and was charged an at-bat.
  final bool atBat;

  /// A sacrifice (§13.6), as a flag beside [hit] rather than a value competing
  /// for [scoring].
  ///
  /// The two facts are orthogonal and every consumer wants them separately: a
  /// sacrifice is a scoring judgment about the plate appearance, while
  /// `reached_on_error` is what happened to the batter, and a clause-(2) sac
  /// fly is **both**. One string cannot hold them, and the compounds multiply
  /// — sac fly plus error, sac bunt plus fielder's choice, sac bunt plus
  /// reached on error. Three flags and one string cover all of them.
  final bool sacrifice;
}

/// One run scored, and how it was ruled (§13.3, §13.5): each ruling as the
/// derivation made it, and the scorer's override where she made one.
///
/// Both are kept rather than only the answer. "Overridden by scorer, see
/// note" needs to know an override decided it, and the log shows the
/// derived ruling beside a scorer's, so she can see what she changed.
class ScoredRun {
  const ScoredRun({
    required this.eventId,
    required this.anchorId,
    required this.runnerId,
    required this.batterId,
    required this.derivedEarned,
    required this.earnedOverride,
    required this.derivedRbi,
    required this.rbiOverride,
    this.rbiIsScorersCall = false,
    this.earnedOverrideId,
    this.rbiOverrideId,
  });

  /// The scoring `RunnerAdvance{to: 4}` as it is visible now.
  final String eventId;

  /// Its correction root, which is what an override names (v0.76).
  final String anchorId;

  final String runnerId;

  /// Who was up when she scored: whose RBI it is, if it is one.
  final String batterId;

  final bool derivedEarned;
  final EarnedRunOverride? earnedOverride;
  final bool derivedRbi;
  final RbiOverride? rbiOverride;

  /// Whether this run's RBI is the scorer's ruling and no derivation's: a run
  /// that scores on obstruction during the batter's play (Mark, 2026-12-09).
  /// Whether she would have scored without it is a judgment the record cannot
  /// reach, so [derivedRbi] is only a placeholder here and the entry surface
  /// asks, with nothing selected, until [rbiOverride] answers.
  final bool rbiIsScorersCall;

  /// The correction root of the override event deciding each ruling, when
  /// one does: what a writer names to correct the override, or to void it
  /// and return the run to its derivation.
  final String? earnedOverrideId;
  final String? rbiOverrideId;

  bool get earned => earnedOverride?.earned ?? derivedEarned;
  bool get rbi => rbiOverride?.rbi ?? derivedRbi;

  /// A ruling that has to be asked and has not been answered yet.
  bool get rbiOpen => rbiIsScorersCall && rbiOverride == null;

  /// Whether either ruling is the scorer's rather than the derivation's.
  bool get edited => earnedOverride != null || rbiOverride != null;
}

/// Official scoring derived from a play/half-inning stream (spec §13):
/// errors, misplay ledger, batter results, putouts/assists, pitcher
/// strikeouts, and conditional unearned-run flags. Pure projection — the
/// scorer records physics; everything here is recomputable forever.
class OfficialScoring {
  const OfficialScoring({
    required this.errors,
    required this.misplays,
    required this.batterOutcomes,
    required this.putoutsByPosition,
    required this.assistsByPosition,
    required this.strikeoutsByPitcher,
    required this.pitchGetaways,
    required this.unearnedConditions,
    required this.plays,
    required this.runs,
  });

  final List<OfficialError> errors;
  final List<MisplayRecord> misplays;
  final List<BatterOutcome> batterOutcomes;
  final Map<int, int> putoutsByPosition;
  final Map<int, int> assistsByPosition;
  final Map<String, int> strikeoutsByPitcher;

  /// §13.2's wild pitches and passed balls, in stream order — one entry
  /// per pitch that got away and let somebody move.
  final List<PitchGetaway> pitchGetaways;

  /// The stream partitioned into happenings, in order (DIA-024). Pitches
  /// that were only pitches are not here — see [PlayRecord.isEmpty].
  final List<PlayRecord> plays;

  /// Every run scored, in stream order, with its earned and RBI rulings
  /// (§13.3, §13.5).
  final List<ScoredRun> runs;

  /// WP charged to each pitcher, the counterpart to [strikeoutsByPitcher].
  Map<String, int> get wildPitchesByPitcher {
    final counts = <String, int>{};
    for (final g in pitchGetaways) {
      if (g.kind != PitchGetawayKind.wildPitch) continue;
      counts.update(g.pitcherId, (v) => v + 1, ifAbsent: () => 1);
    }
    return counts;
  }

  /// PB charged to the catcher. Team-level rather than per-player: a
  /// passed ball is charged to whoever was catching, and `fielderId` has
  /// no writer yet (there is no roster for our own defense).
  int get passedBalls =>
      pitchGetaways.where((g) => g.kind == PitchGetawayKind.passedBall).length;

  /// runnerId -> conditional flag consumed by §13.3 and surfaced in the
  /// UI: 'unearned_if_scores' (reach enabled by a charged error) or
  /// 'unearned_if_scores_this_pa' (at-bat prolonged by a charged error).
  final Map<String, String> unearnedConditions;

  /// Test-only: not used by production code, only by test assertions.
  BatterOutcome? outcomeFor(String batterId) {
    for (final o in batterOutcomes) {
      if (o.batterId == batterId) return o;
    }
    return null;
  }
}

/// One plate appearance: a batter, and **the slice of the stream that
/// happened while she stood at the plate**.
///
/// The unit of official scoring is the plate appearance, not the batter
/// (§13). Before this existed, `_batterOutcome` was handed the whole game's
/// advances and outs plus a `batterId` and had to re-establish its own scope
/// at every read — six reads across two functions using three different
/// rules, three of which did no time scoping at all. A guard repeated at
/// every read site is a bug waiting for the site somebody forgets, and three
/// of the six had already forgotten.
///
/// Carrying the slice removes the question rather than answering it
/// repeatedly: out-of-scope events are not filtered out, they are *absent*,
/// and no call site can omit a guard it never has to write. `batterId`
/// becomes what it should always have been — a label for attributing the
/// finished line, and a way to tell the batter from the runners already
/// aboard — never a key for searching game-wide collections.
class _PlateAppearance {
  _PlateAppearance(this.batterId);

  final String batterId;

  /// Everything that happened while she was up, **by any runner** — a
  /// teammate's steal belongs to this PA as surely as her own single does,
  /// which is what makes RBI scoping fall out for free.
  final List<_AdvanceRecord> advances = [];
  final List<_OutRecord> outs = [];

  /// Her batted ball, if she put one in play, and the outs when she hit it.
  String? battedBallId;
  int? outsAtContact;
}

class _AdvanceRecord {
  _AdvanceRecord(
    this.eventId,
    this.payload,
    this.pitchAtTime, {
    required this.anchorId,
  });

  final String eventId;
  final RunnerAdvance payload;

  /// The advance's correction root, which is what a §13.5 override names
  /// (v0.76). This app's corrections always name the original in `corrects`
  /// (§6), so the visible version's `corrects`, or its own id when it was
  /// never corrected, is the root.
  final String anchorId;

  // No `batterAtTime` here, deliberately. It existed so that reads over the
  // whole game's advances could ask "did this happen in my plate
  // appearance" — the scope filter the partition removes. Deleting the field
  // is what keeps it removed: re-introducing that question means putting the
  // field back, which is a visible change rather than a quiet `continue`.

  /// The pitch this advance happened on, for §13.2's WP/PB derivation: a
  /// wild pitch has no touch to link back to, so the ball that got away
  /// can only be identified by which pitch was in the air.
  final String? pitchAtTime;
}

class _OutRecord {
  _OutRecord(this.eventId, this.payload, this.pitchAtTime);

  final String eventId;
  final RunnerOut payload;

  /// The pitch this out happened on. Advances have carried one since
  /// §13.2's WP/PB derivation needed it; outs need it for the same reason
  /// the log does — the pitch is what groups a happening together.
  final String? pitchAtTime;
}

class _TouchRecord {
  _TouchRecord(this.eventId, this.payload, this.batterAtTime);

  final String eventId;
  final FielderTouch payload;
  final String? batterAtTime;
}

/// One thing that happened, with everything the stream attributes to it
/// (DIA-024).
///
/// **The pitch is the grouping key**, for both kinds of happening. A batted
/// ball hangs off the pitch it was hit on, and §15.6 v0.45 has a
/// between-pitch entry hang off the pitch that already exists — so a steal,
/// a wild pitch and a ground ball are all "a pitch and what followed it",
/// and reading them in pitch order reads the half-inning in order.
///
/// Published rather than recomputed. The engine already partitions the
/// stream this way internally; a consumer that re-derived it would be
/// keeping a second copy of a subtle rule, which is the failure §21.5
/// forbids for the schema and that applies here for the same reason.
/// §17's stat filters want the same grouping.
class PlayRecord {
  const PlayRecord({
    required this.pitchEventId,
    required this.batterId,
    required this.plateAppearanceIndex,
    required this.inning,
    required this.half,
    required this.ballInPlay,
    required this.touches,
    required this.advances,
    required this.outs,
  });

  final String pitchEventId;

  /// Who was up. Carried so a consumer never has to ask the stream again.
  final String batterId;

  /// Which plate appearance this pitch belonged to — an index into
  /// [OfficialScoring.batterOutcomes], which is built from the same
  /// partition in the same order.
  ///
  /// Published for the same reason the grouping is: the boundary rule is
  /// subtle (a half-inning ending closes an open PA, and the batter who was
  /// up starts a new one rather than continuing), and a consumer matching
  /// outcomes by batter id would get it wrong the moment a lineup bats
  /// around.
  final int plateAppearanceIndex;

  /// When it happened, so a reader can scope to the half-inning in front of
  /// her rather than the whole game.
  final int inning;
  final Half? half;

  /// Her batted ball, when this pitch was put in play.
  final ({String eventId, BallInPlay payload})? ballInPlay;

  final List<({String eventId, FielderTouch payload})> touches;
  final List<({String eventId, RunnerAdvance payload})> advances;
  final List<({String eventId, RunnerOut payload})> outs;

  /// Whether anything followed the pitch. A called strike is a pitch and
  /// not a happening; nothing reading this wants a line for it.
  bool get isEmpty =>
      ballInPlay == null && advances.isEmpty && outs.isEmpty && touches.isEmpty;
}

/// Derives [OfficialScoring] from the visible, logically-ordered stream.
/// [startingFrom] carries the pre-play count/outs context (fixture setups,
/// mid-inning starts); pass the same state given to [foldGameState].
///
/// Touch chains are grouped by `FielderTouch.anchorEventId` treated as
/// an *opaque* anchor key — it may reference a BallInPlay, a PitchThrown
/// (D3K sequences, §14 play 5), or a not-yet-modeled anchor like a pickoff
/// (§14 play 6). Chains never require the anchor to resolve.
OfficialScoring foldOfficialScoring(
  List<GameEvent> visibleLogicalOrder, {
  GameState startingFrom = GameState.initial,
}) {
  // Pass A: one event-ordered sweep collecting typed records plus the
  // per-event batter context ("whose play is this"). The batter of record
  // is the most recent pitch's batterId — deliberately NOT
  // GameState.currentBatterId, which nulls the moment a PA ends while the
  // resulting play (throws, outs, advances) is still unfolding.
  final ballInPlayById = <String, BallInPlay>{};
  // Which anchors are pitches rather than batted balls — the hinge §13.2
  // charges WP/PB on rather than an error.
  final pitchEventIds = <String>{};
  final pitcherOfPitch = <String, String>{};
  final batterOfPitch = <String, String>{};
  final paOfPitch = <String, int>{};
  final inningOfPitch = <String, ({int inning, Half? half})>{};
  final touches = <_TouchRecord>[];
  final advances = <_AdvanceRecord>[];
  final outs = <_OutRecord>[];

  // The most recent catcher's-interference ⚖, anchoring the E2 charge
  // (§4.1 v0.43): the award follows its call in the stream.
  String? latestCatcherInterferenceCallId;
  final callsById = <String, RuleCall>{};
  final strikeouts = <String, int>{};
  final earnedOverrides = <String, EarnedRunOverride>{};
  final rbiOverrides = <String, RbiOverride>{};
  // Each override's own correction root, so a writer can correct or void it.
  final overrideRootIds = <String, ({String? earned, String? rbi})>{};

  // The partition. A new plate appearance opens when the batter changes, and
  // an inning boundary closes whichever is open — without that second rule a
  // batter interrupted by a third out made on the bases would continue her
  // old PA next inning, when by rule she starts a fresh one and the
  // interrupted one was never a plate appearance at all.
  final plateAppearances = <_PlateAppearance>[];
  _PlateAppearance? openPa;

  var state = startingFrom;
  var batterOfRecord = startingFrom.currentBatterId;
  String? pitchOfRecord;

  for (final event in visibleLogicalOrder) {
    switch (event.type) {
      case 'PitchThrown':
        final pitch = PitchThrown.fromJson(event.payload);
        pitchEventIds.add(event.id);
        pitchOfRecord = event.id;
        pitcherOfPitch[event.id] = pitch.pitcherId;
        batterOfRecord = pitch.batterId;
        if (openPa == null || openPa.batterId != pitch.batterId) {
          openPa = _PlateAppearance(pitch.batterId);
          plateAppearances.add(openPa);
        }
        batterOfPitch[event.id] = pitch.batterId;
        paOfPitch[event.id] = plateAppearances.length - 1;
        inningOfPitch[event.id] = (inning: state.inning, half: state.half);
        if (pitch.outcome != Outcome.UNKNOWN) {
          // Count context comes from the running GameState fold, so this
          // stays correct across CountCorrection checkpoints.
          final effect = applyPitchCountEffect(
            state.balls,
            state.strikes,
            pitch.outcome,
          );
          if (effect.endsPlateAppearance && effect.strikesAdvanced) {
            strikeouts.update(pitch.pitcherId, (v) => v + 1, ifAbsent: () => 1);
          }
        }
      case 'BallInPlay':
        ballInPlayById[event.id] = BallInPlay.fromJson(event.payload);
        openPa
          ?..battedBallId = event.id
          ..outsAtContact = state.outs;
      case 'FielderTouch':
        touches.add(
          _TouchRecord(
            event.id,
            FielderTouch.fromJson(event.payload),
            batterOfRecord,
          ),
        );
      case 'RunnerAdvance':
        final advance = _AdvanceRecord(
          event.id,
          RunnerAdvance.fromJson(event.payload),
          pitchOfRecord,
          anchorId: event.corrects ?? event.id,
        );
        advances.add(advance);
        openPa?.advances.add(advance);
      case 'RunnerOut':
        final out = _OutRecord(
          event.id,
          RunnerOut.fromJson(event.payload),
          pitchOfRecord,
        );
        outs.add(out);
        openPa?.outs.add(out);
      case 'InningHalfStart':
      case 'InningHalfEnd':
        // Close the open PA. See the partition note above: the batter who was
        // up when the side was retired starts a new plate appearance, not a
        // continuation of the one that never finished.
        openPa = null;
      // §13.5: the latest visible override for a run wins. Visibility has
      // already dropped voided overrides and collapsed corrected ones, so
      // stream order is all that is left to decide.
      case 'EarnedRunOverride':
        final override = EarnedRunOverride.fromJson(event.payload);
        earnedOverrides[override.runEventId] = override;
        overrideRootIds[override.runEventId] = (
          earned: event.corrects ?? event.id,
          rbi: overrideRootIds[override.runEventId]?.rbi,
        );
      case 'RbiOverride':
        final override = RbiOverride.fromJson(event.payload);
        rbiOverrides[override.runEventId] = override;
        overrideRootIds[override.runEventId] = (
          earned: overrideRootIds[override.runEventId]?.earned,
          rbi: event.corrects ?? event.id,
        );
      case 'RuleCall':
        final call = RuleCall.fromJson(event.payload);
        if (call.callType == CallType.INTERFERENCE_CATCHER) {
          latestCatcherInterferenceCallId = event.id;
        }
        callsById[event.id] = call;
    }
    state = foldGameState([event], startingFrom: state);
  }

  // Pass B: misplay ledger, then §13.2 error charging (v0.56): the misplay
  // cost something. That is the whole test — rule 9.12 read literally.
  final misplays = <MisplayRecord>[];
  final errors = <OfficialError>[];

  for (final touch in touches) {
    final t = touch.payload;
    if (!misplayTouchTypes.contains(t.touchType)) continue;

    misplays.add(
      MisplayRecord(
        touchEventId: touch.eventId,
        position: t.position,
        touchType: t.touchType,
      ),
    );

    // §13.2: a passed ball is not an error — they are two separate
    // statistics. A pitch that gets away from the catcher is charged to
    // the battery as a WP/PB; only a play on a *batted or thrown* ball can
    // become an E. The misplay above still stands: the physical record is
    // layer 1 and does not depend on what official scoring makes of it.
    // The exemption is **the catcher, on a pitch**, and nothing else.
    //
    // Three conditions, each load-bearing. Anchored to a pitch is not enough:
    // §15.6 hangs *every* between-pitch entry off the pitch that already
    // exists, so a rundown's dropped exchange carries a pitch anchor too.
    // First-on-the-anchor is not enough either — a pickoff throw *is* the
    // first touch on its anchor, and a first baseman who misses one has
    // muffed a **throw**, which charges. And the catcher is the only fielder
    // who receives a pitch, so anyone else holding this touch type is
    // receiving something somebody threw. All three live in [receivedBy]
    // (DIA-025), which the error's kind reads as well.
    final received = _receivedAt(touch, touches, pitchEventIds);
    if (pitchReceivingTouchTypes.contains(t.touchType) &&
        received == Received.pitch) {
      continue;
    }

    final basis = _consequenceBasis(touch, advances, ballInPlayById);
    if (basis == null) continue; // misplay without consequence: no error

    errors.add(
      OfficialError(
        touchEventId: touch.eventId,
        position: t.position,
        kind: officialErrorKindOf(t.touchType, received: received),
        basis: basis,
      ),
    );
  }

  final pitchGetaways = _pitchGetaways(
    touches: touches,
    advances: advances,
    pitchEventIds: pitchEventIds,
    pitcherOfPitch: pitcherOfPitch,
  );

  // Catcher's interference is an error by rule (§4.1 v0.43): E2, charged
  // with no misplay touch behind it — anchored to the ⚖ when one was
  // recorded, else to the award itself.
  for (final advance in advances) {
    final a = advance.payload;
    if (a.reason == RunnerAdvanceReason.CATCHER_INTERFERENCE && a.from == 0) {
      errors.add(
        OfficialError(
          touchEventId: latestCatcherInterferenceCallId ?? advance.eventId,
          position: 2,
          kind: OfficialErrorKind.interference,
          basis: OfficialErrorBasis.reached,
        ),
      );
    }
  }

  // Obstruction on the batter-runner (§13.2 v0.43): she was awarded a base
  // she never earned, so the fielder who obstructed her is charged a
  // fielding error — the second error with no misplay touch behind it,
  // anchored to the ⚖ that named her.
  for (final advance in advances) {
    final a = advance.payload;
    if (a.reason != RunnerAdvanceReason.OBSTRUCTION || a.from != 0) continue;
    final callId = a.enabledByCallId;
    final against = callId == null ? null : callsById[callId]?.againstPosition;
    if (against == null) continue; // no fielder named: nothing to charge
    errors.add(
      OfficialError(
        touchEventId: callId!,
        position: against,
        kind: OfficialErrorKind.fielding,
        basis: OfficialErrorBasis.reached,
      ),
    );
  }

  final chargedTouchIds = {for (final e in errors) e.touchEventId};

  // Pass C: batter outcomes, RBIs, putouts/assists, unearned conditions —
  // everything that needs to know which errors were actually charged.
  final caughtByPa = [
    for (final pa in plateAppearances)
      touches.any(
        (t) =>
            t.payload.anchorEventId == pa.battedBallId &&
            t.payload.touchType == TouchType.CAUGHT,
      ),
  ];
  final sacrifices = [
    for (final (i, pa) in plateAppearances.indexed)
      _sacrificeFor(
        pa,
        battedBall: pa.battedBallId == null
            ? null
            : ballInPlayById[pa.battedBallId],
        caught: caughtByPa[i],
      ),
  ];
  // One RBI derivation per run, read by the batter's total and the run's own
  // row alike, so the two can never disagree.
  final rbiByRun = <String, ({bool derived, bool scorersCall})>{
    for (final (i, pa) in plateAppearances.indexed)
      for (final a in pa.advances)
        if (a.payload.to == 4)
          a.eventId: _rbiFor(
            a,
            pa,
            chargedTouchIds,
            battedPitchId: pa.battedBallId == null
                ? null
                : ballInPlayById[pa.battedBallId]?.pitchEventId,
            sacrifice: sacrifices[i],
            caught: caughtByPa[i],
          ),
  };
  final batterOutcomes = <BatterOutcome>[
    for (final (i, pa) in plateAppearances.indexed)
      _batterOutcome(
        pa,
        chargedTouchIds,
        rbiOverrides,
        rbiByRun,
        sacrifice: sacrifices[i],
      ),
  ];

  final putouts = <int, int>{};
  final assists = <int, int>{};
  final touchById = {for (final t in touches) t.eventId: t.payload};
  final battedBallOfPitch = {
    for (final bip in ballInPlayById.values) bip.pitchEventId: bip,
  };
  for (final out in outs) {
    final putoutTouch = touchById[out.payload.putoutTouchId];
    if (putoutTouch == null) {
      // An infield fly nobody touched: the batter is out by the call, and
      // the putout goes to the fielder who would have caught it — the
      // infielder closest to where it came down (Mark, 2026-10-23). Nobody
      // assists a ball nobody threw.
      final landing = battedBallOfPitch[out.pitchAtTime]?.landing;
      if (out.payload.how == How.INFIELD_FLY && landing != null) {
        putouts.update(
          closestInfielder(landing),
          (v) => v + 1,
          ifAbsent: () => 1,
        );
      }
      continue; // otherwise no touch data (e.g. strikeout)
    }
    putouts.update(putoutTouch.position, (v) => v + 1, ifAbsent: () => 1);
    // A ruling, not a play: the pitcher is credited with the putout and
    // nobody assists, whatever the ball did before the call (Mark,
    // 2026-10-23). A throw the scorer entered stays in the record; it just
    // earns nothing on this out.
    if (_putoutOnlyHows.contains(out.payload.how)) continue;
    final chain = putoutChain([
      for (final t in touches) (eventId: t.eventId, payload: t.payload),
    ], out.payload.putoutTouchId!);
    final credited = {...chain}..remove(putoutTouch.position);
    for (final position in credited) {
      assists.update(position, (v) => v + 1, ifAbsent: () => 1);
    }
  }

  final unearned = <String, String>{};
  for (final advance in advances) {
    final a = advance.payload;
    if (a.from == 0 && chargedTouchIds.contains(a.enabledByTouchId)) {
      unearned[a.runnerId] = 'unearned_if_scores';
    }
  }
  for (final error in errors) {
    if (error.basis != OfficialErrorBasis.prolongedAtBat) continue;
    final touch = touches.firstWhere((t) => t.eventId == error.touchEventId);
    final batter = touch.batterAtTime;
    if (batter != null && !unearned.containsKey(batter)) {
      unearned[batter] = 'unearned_if_scores_this_pa';
    }
  }

  // Pass D: the partition, in pitch order (DIA-024). Everything it needs
  // was collected above; this only groups what the passes already have, so
  // it cannot disagree with them.
  final bipByPitch = {
    for (final MapEntry(key: id, value: bip) in ballInPlayById.entries)
      bip.pitchEventId: (eventId: id, payload: bip),
  };
  final plays = <PlayRecord>[
    for (final pitchId in pitchEventIds)
      () {
        final bip = bipByPitch[pitchId];
        return PlayRecord(
          pitchEventId: pitchId,
          batterId: batterOfPitch[pitchId] ?? '',
          plateAppearanceIndex: paOfPitch[pitchId] ?? -1,
          inning: inningOfPitch[pitchId]?.inning ?? 1,
          half: inningOfPitch[pitchId]?.half,
          ballInPlay: bip,
          // A touch hangs off the ball in play when there was one, and off
          // the pitch itself when there was not (§15.6 v0.45).
          touches: [
            for (final t in touches)
              if (t.payload.anchorEventId == bip?.eventId ||
                  t.payload.anchorEventId == pitchId)
                (eventId: t.eventId, payload: t.payload),
          ],
          advances: [
            for (final a in advances)
              if (a.pitchAtTime == pitchId)
                (eventId: a.eventId, payload: a.payload),
          ],
          outs: [
            for (final o in outs)
              if (o.pitchAtTime == pitchId)
                (eventId: o.eventId, payload: o.payload),
          ],
        );
      }(),
  ];

  final scoring = OfficialScoring(
    errors: errors,
    misplays: misplays,
    batterOutcomes: batterOutcomes,
    putoutsByPosition: putouts,
    assistsByPosition: assists,
    strikeoutsByPitcher: strikeouts,
    pitchGetaways: pitchGetaways,
    unearnedConditions: unearned,
    plays: plays,
    runs: const [],
  );

  // §13.3 reads only the charged errors, which are final by now.
  final derivedEarned = reconstructEarnedRuns(
    visibleLogicalOrder,
    startingFrom: startingFrom,
    scoring: scoring,
  );
  final runs = [
    for (final pa in plateAppearances)
      for (final a in pa.advances)
        if (a.payload.to == 4)
          ScoredRun(
            eventId: a.eventId,
            anchorId: a.anchorId,
            runnerId: a.payload.runnerId,
            batterId: pa.batterId,
            derivedEarned: derivedEarned[a.eventId] == RunRuling.earned,
            earnedOverride: earnedOverrides[a.anchorId],
            earnedOverrideId: overrideRootIds[a.anchorId]?.earned,
            derivedRbi: rbiByRun[a.eventId]!.derived,
            rbiIsScorersCall: rbiByRun[a.eventId]!.scorersCall,
            rbiOverride: rbiOverrides[a.anchorId],
            rbiOverrideId: overrideRootIds[a.anchorId]?.rbi,
          ),
  ];

  return OfficialScoring(
    errors: errors,
    misplays: misplays,
    batterOutcomes: batterOutcomes,
    putoutsByPosition: putouts,
    assistsByPosition: assists,
    strikeoutsByPitcher: strikeouts,
    pitchGetaways: pitchGetaways,
    unearnedConditions: unearned,
    plays: plays,
    runs: runs,
  );
}

/// Advances that mean the pitch itself got away (§4.3). The dropped third
/// strike is one of them: the batter reaching on an uncaught strike three
/// is charged as a wild pitch or a passed ball like any other advance.

/// §13.2's WP/PB charge, per rule 9.13's consequence test: a pitch that gets
/// away counts only when it lets somebody move, and counts once however many
/// runners move on it.
///
/// **Which of the two it is comes from the scorer (§13.2 v0.49), and there is
/// no logic here for choosing.** This function reads the advance's reason and
/// does not second-guess it.
///
/// It used to take the answer from physics — an ordinary-effort catcher
/// misplay made it a passed ball, its absence made it a wild pitch — so a
/// `passed_ball`-labelled advance with no such touch was scored a **wild
/// pitch**, overruling the scorer who had just said otherwise. That is wrong
/// for a specific reason: the evidence is *optional to enter*. A
/// `missed_catch` touch on a pitch nobody fielded is an extra tap, and reading
/// its absence as meaning charged the pitcher whenever the scorer was busy,
/// which rules on the scorer's workload rather than on the play.
///
/// The catcher's misplay touch is still read, and still attributed on a passed
/// ball — but as **corroboration, never the decider**. Nothing reconciles the
/// label against it, and a disagreement between the two is not an error
/// condition.
List<PitchGetaway> _pitchGetaways({
  required List<_TouchRecord> touches,
  required List<_AdvanceRecord> advances,
  required Set<String> pitchEventIds,
  required Map<String, String> pitcherOfPitch,
}) {
  final touchById = {for (final t in touches) t.eventId: t};

  // The catcher misplay against each pitch, if any.
  final misplayOnPitch = <String, _TouchRecord>{};
  for (final touch in touches) {
    final t = touch.payload;
    if (!pitchReceivingTouchTypes.contains(t.touchType)) continue;
    if (!pitchEventIds.contains(t.anchorEventId)) continue;
    misplayOnPitch.putIfAbsent(t.anchorEventId, () => touch);
  }

  // Group the advances by the pitch that got away. A linked touch names
  // its own pitch; a wild pitch has none, so it falls back to whichever
  // pitch was in the air.
  final movedOn = <String, List<String>>{};
  final kindOnPitch = <String, PitchGetawayKind>{};
  for (final advance in advances) {
    final reason = advance.payload.reason;

    // `cause` when the scorer set it, else the reason when the reason *is* the
    // getaway. Nothing else counts — a reach with neither is a reach on an
    // error (see `enabledByTouchId`) or a runner who simply beat the throw,
    // and the old code inferred a wild pitch from exactly that silence.
    final kind = switch (advance.payload.cause) {
      Cause.WILD_PITCH => PitchGetawayKind.wildPitch,
      Cause.PASSED_BALL => PitchGetawayKind.passedBall,
      null => switch (reason) {
        RunnerAdvanceReason.WILD_PITCH => PitchGetawayKind.wildPitch,
        RunnerAdvanceReason.PASSED_BALL => PitchGetawayKind.passedBall,
        _ => null,
      },
    };
    if (kind == null) continue;
    final linked = touchById[advance.payload.enabledByTouchId];

    final pitchId =
        (linked != null && pitchEventIds.contains(linked.payload.anchorEventId))
        ? linked.payload.anchorEventId
        : advance.pitchAtTime;
    if (pitchId == null) continue;
    movedOn.putIfAbsent(pitchId, () => []).add(advance.eventId);
    // One charge per pitch (rule 9.13), so the first labelled advance on it
    // settles the kind. Two advances on one pitch disagreeing about which it
    // was is a contradiction the scorer authored, not one to adjudicate here.
    // One charge per pitch (rule 9.13), so the first labelled advance on it
    // settles the kind.
    kindOnPitch.putIfAbsent(pitchId, () => kind);
  }

  return [
    for (final MapEntry(key: pitchId, value: advanceIds) in movedOn.entries)
      if (pitcherOfPitch[pitchId] case final pitcherId?)
        if (kindOnPitch[pitchId] case final kind?)
          PitchGetaway(
            pitchEventId: pitchId,
            kind: kind,
            pitcherId: pitcherId,
            advanceEventIds: advanceIds,
            // Attribution, not adjudication: name the catcher when the scorer
            // recorded her misplay, and leave it null when she did not. A
            // passed ball with nobody named is still a passed ball.
            touchEventId: kind == PitchGetawayKind.passedBall
                ? misplayOnPitch[pitchId]?.eventId
                : null,
            position: kind == PitchGetawayKind.passedBall
                ? misplayOnPitch[pitchId]?.payload.position
                : null,
          ),
  ];
}

/// [receivedBy] for a touch in the stream: the touches before it on the same
/// play, and whether that play hangs off a pitch.
Received _receivedAt(
  _TouchRecord touch,
  List<_TouchRecord> touches,
  Set<String> pitchEventIds,
) {
  final anchor = touch.payload.anchorEventId;
  return receivedBy(
    position: touch.payload.position,
    anchorIsPitch: pitchEventIds.contains(anchor),
    earlier: [
      for (final earlier in touches.takeWhile(
        (e) => e.eventId != touch.eventId,
      ))
        if (earlier.payload.anchorEventId == anchor)
          (
            position: earlier.payload.position,
            touchType: earlier.payload.touchType,
          ),
    ],
  );
}

/// Which kind of official error a misplay touch charges (§13.2). Public
/// because the entry surface names the error the scorer is charging — "on
/// the throwing error" — and that naming must come from the same mapping
/// the projection charges by, never a second copy of it.
///
/// A dropped or missed ball is a **catching** error only when she was
/// receiving a throw (or a pitch); on a batted or loose ball it is a
/// **fielding** error (§13.2 v0.64). Mark, 2026-11-11, on an RF who missed
/// a fly: *"fielding error on RF"*.
OfficialErrorKind officialErrorKindOf(
  TouchType type, {
  required Received received,
}) {
  switch (type) {
    case TouchType.BOOTED:
    case TouchType.BOBBLED:
    // A muffed tag is a fielding error: she had the ball and failed to
    // apply it (§13.2 v0.43).
    case TouchType.TAG_MISSED:
      return OfficialErrorKind.fielding;
    case TouchType.WILD_THROW:
      return OfficialErrorKind.throwing;
    case TouchType.DROPPED:
    case TouchType.MISSED_CATCH:
      return received == Received.liveBall
          ? OfficialErrorKind.fielding
          : OfficialErrorKind.catching;
    // ignore: no_default_cases - the misplay set is filtered before this.
    default:
      throw ArgumentError('not a misplay touch type: $type');
  }
}

/// §13.2 clause (b): did the misplay have a consequence? The first
/// `enabledByTouchId`-linked advance decides the basis (reach, ordinary
/// advance, or a from==to rundown survival); with no linked advance, a
/// dropped foul ball prolonged the at-bat.
OfficialErrorBasis? _consequenceBasis(
  _TouchRecord touch,
  List<_AdvanceRecord> advances,
  Map<String, BallInPlay> ballInPlayById,
) {
  for (final advance in advances) {
    final a = advance.payload;
    if (a.enabledByTouchId != touch.eventId) continue;
    if (a.from == 0) return OfficialErrorBasis.reached;
    if (a.from == a.to) return OfficialErrorBasis.runnerSurvived;
    return OfficialErrorBasis.advance;
  }
  if (touch.payload.touchType == TouchType.DROPPED) {
    final anchor = ballInPlayById[touch.payload.anchorEventId];
    if (anchor != null && !anchor.fair) {
      return OfficialErrorBasis.prolongedAtBat;
    }
  }
  return null;
}

/// The infielder whose spot is closest to [landing] — who is credited with
/// an infield fly nobody touched, and so who its line names. Standard spots,
/// because alignment is not recorded until M2 (§16.4): until then a shifted
/// infield can credit the wrong fielder, which is the known cost of deriving
/// this rather than asking. M1 is fastpitch 12U throughout.
int closestInfielder(FieldCoord landing) {
  final spots = standardFielderSpots(FieldProfile.fastpitch12U);
  double distance(int position) {
    final spot = spots[position]!;
    final dx = spot.x - landing.x;
    final dy = spot.y - landing.y;
    return dx * dx + dy * dy;
  }

  return [
    for (var position = 1; position <= 6; position++) position,
  ].reduce((a, b) => distance(b) < distance(a) ? b : a);
}

/// The fielders who handled the ball on the way to the putout touch
/// [putoutTouchId], in order and ending with the putout's own: the 8-4-5
/// of a scorebook. One list for both readers, so the play line and the box
/// score cannot disagree about who handled it. The box credits an assist to
/// everyone here but the putout's fielder.
///
/// Only touches on the putout's own ball count, and a fielder's touches in
/// a row merge: fielding a throw and tagging with it is one name. A
/// misplay restarts the chain (v0.71): a throw that sailed is not what put
/// her out, so neither it nor anything before it assists. The fielder who
/// booted it and recovered starts the new chain with the recovery. Empty
/// when the putout touch is not among [touches].
List<int> putoutChain(
  Iterable<({String eventId, FielderTouch payload})> touches,
  String putoutTouchId,
) {
  final putout = touches.where((t) => t.eventId == putoutTouchId).firstOrNull;
  if (putout == null) return const [];
  final chain = <int>[];
  for (final t in touches) {
    final p = t.payload;
    final isPutout = t.eventId == putoutTouchId;
    if (!isPutout) {
      if (p.anchorEventId != putout.payload.anchorEventId) continue;
      if (misplayTouchTypes.contains(p.touchType)) {
        chain.clear();
        continue;
      }
    }
    if (chain.lastOrNull != p.position) chain.add(p.position);
    if (isPutout) break;
  }
  return chain;
}

/// Outs that credit the putout alone (DIA-019 H): leaving early and the
/// look-back rule are dead-ball rulings, so no fielder assisted them.
const _putoutOnlyHows = {How.LEFT_EARLY, How.LOOK_BACK_RULE};

const _hitByBase = {1: 'single', 2: 'double', 3: 'triple', 4: 'home_run'};

/// Reasons whose runs credit the batter an RBI (§13 v0.78): the ball she put
/// in play, the ground-rule award that is a hit by another name, a fielder's
/// choice, and the awards that force a run home with the bases loaded — a
/// walk, a hit batter, catcher's interference. Only a runner forced home ever
/// scores with one of those three reasons, so *bases loaded* needs no check
/// of its own.
///
/// Obstruction is not here and is not excluded either: whether she would have
/// scored without it is the scorer's ruling ([ScoredRun.rbiIsScorersCall]).
const _rbiReasons = {
  RunnerAdvanceReason.BATTED_BALL,
  RunnerAdvanceReason.GROUND_RULE,
  RunnerAdvanceReason.FIELDERS_CHOICE,
  RunnerAdvanceReason.WALK,
  RunnerAdvanceReason.HBP,
  RunnerAdvanceReason.CATCHER_INTERFERENCE,
};

const _nonBattedReachReasons = {
  RunnerAdvanceReason.WALK,
  RunnerAdvanceReason.HBP,
  RunnerAdvanceReason.DROPPED_THIRD_STRIKE,
  RunnerAdvanceReason.FIELDERS_CHOICE,
  RunnerAdvanceReason.CATCHER_INTERFERENCE,
  // v0.43: a batter-runner awarded first on obstruction did not hit her
  // way there. Rare — obstruction usually happens at the other bases,
  // which never reaches this derivation — but it is not a single.
  RunnerAdvanceReason.OBSTRUCTION,
};

/// Reaches that are plate appearances but not at-bats (§13 v0.43).
const _nonAtBatReachReasons = {
  RunnerAdvanceReason.WALK,
  RunnerAdvanceReason.HBP,
  RunnerAdvanceReason.CATCHER_INTERFERENCE,
  RunnerAdvanceReason.OBSTRUCTION,
};

/// §13.6 (v0.43): was this plate appearance a sacrifice? The bunt is the
/// scorer's judgment, stored on the batted ball because nothing physical
/// distinguishes it. The fly *derives*: any ball caught in the air (fly,
/// pop-up, or line drive), fewer than two outs, the batter retired, a
/// runner scoring from third on the ball —
/// and no error anywhere on the play, since a run that needed a misplay was
/// not the sacrifice's doing. An explicit flag overrides the derivation
/// either way.
String? _sacrificeFor(
  _PlateAppearance pa, {
  required BallInPlay? battedBall,
  required bool caught,
}) {
  if (battedBall == null) return null;
  final bunt = isBunt(battedBall.trajectory);
  // Scoped by construction: `pa.outs` holds only what happened while she was
  // up, so this can no longer report a batter retired three innings ago.
  final wasOut = pa.outs.any((o) => o.payload.runnerId == pa.batterId);

  // No sacrifice exists with two out, by rule — checked before the flag, so
  // no stored judgment can claim one however the event was written (§13.6
  // v0.57).
  if ((pa.outsAtContact ?? 0) >= 2) return null;

  final judged = battedBall.sacrifice;
  if (judged ?? false) return bunt ? 'sacrifice_bunt' : 'sacrifice_fly';
  // Judged *not* a sacrifice, or a bunt nobody judged: no derivation
  // exists for a bunt, so it stands as an ordinary at-bat.
  if (judged != null || bunt) return null;

  // Any ball caught in the air qualifies — a line drive included, which is
  // the rulebook's wording and the same set the entry surface treats as
  // airborne.
  final airborne = isAirborne(battedBall.trajectory);
  // Clause (1) derives silently: the ball is caught and a runner scores.
  // Clause (2) — dropped, and a runner scores who could have scored had it
  // been caught — is the scorer's judgment and arrives above, through
  // `battedBall.sacrifice`. It reaches here only if the entry surface asked
  // (`PlayDraft.invitesSacrifice`), which is why widening that is half of
  // this fix.
  //
  // Caught by *anyone* in flight, not only where it first came down:
  // `landingIsCaught` says the first touch was the catch, so a liner off the
  // third baseman's glove and caught by the shortstop failed it — and was
  // never asked either, since it was not dropped (DIA-019 J).
  if (!airborne || !caught) return null;
  if (!wasOut) return null;

  // `anyChargedError` used to guard here and was wrong even for clause (1): a
  // runner tags and scores, the throw home gets away, another runner takes a
  // base — still a sacrifice fly, and still an error. What the rule excludes
  // is a run that *needed* the error, and the `batted_ball` reason below is
  // that test: a leg linked to a misplay is recorded as `error` (§13.6).
  //
  // The condition is that a runner scores after the catch, not that she
  // started on third. A runner tagging from second on a deep fly is legal and
  // happens; the old name encoded the wrong assumption in the vocabulary.
  final runnerScored = pa.advances.any(
    (a) =>
        a.payload.runnerId != pa.batterId &&
        a.payload.to == 4 &&
        a.payload.reason == RunnerAdvanceReason.BATTED_BALL,
  );
  return runnerScored ? 'sacrifice_fly' : null;
}

/// Whether a run counts as an RBI by the derivation alone (§13 v0.78), and
/// whether the derivation has no say because the ruling is the scorer's.
///
/// A run scoring in this plate appearance for one of [_rbiReasons], that a
/// charged error did not gift, credits the batter — with two exceptions
/// either way:
/// - **The sacrifice fly credits its first run even on an error** (Mark,
///   2026-11-24 and 2026-12-09): the first runner to score on the ball the
///   batter flew out on, or on the dropped one the scorer ruled a sacrifice,
///   was driven in by the fly. Only the first: *"could never assume multiple
///   runs on a dropped fly ball."* Any other run on it is judged as usual.
/// - **A double play on a ball that hit the ground credits nothing** (rule
///   9.04(b)): not caught in the air, and two or more outs on it, at least
///   one of them a force. Usually a grounder, but a dropped liner that
///   leaves the force on is the same play. A batter thrown out at first is a
///   force, so 6-4-3 and the reverse force double play are both covered. A
///   double play on a *caught* ball has no bearing on the RBI (Mark,
///   2026-12-09).
({bool derived, bool scorersCall}) _rbiFor(
  _AdvanceRecord a,
  _PlateAppearance pa,
  Set<String> chargedTouchIds, {
  required String? battedPitchId,
  required String? sacrifice,
  required bool caught,
}) {
  final onHerBall = battedPitchId != null && a.pitchAtTime == battedPitchId;
  final reason = a.payload.reason;

  // The pitch that ended her plate appearance: her batted ball, or the award
  // that put her on. An obstruction run between pitches is no RBI and is not
  // asked; one on her play is hers to rule.
  final herReach = pa.advances
      .where((r) => r.payload.runnerId == pa.batterId && r.payload.from == 0)
      .firstOrNull;
  final onHerPlay =
      onHerBall || (herReach != null && a.pitchAtTime == herReach.pitchAtTime);
  if (reason == RunnerAdvanceReason.OBSTRUCTION) {
    return (derived: false, scorersCall: onHerPlay);
  }

  if (sacrifice == 'sacrifice_fly' && onHerBall) {
    final first = pa.advances
        .where(
          (r) =>
              r.payload.to == 4 &&
              r.payload.runnerId != pa.batterId &&
              r.pitchAtTime == battedPitchId,
        )
        .firstOrNull;
    if (first?.eventId == a.eventId) {
      return (derived: true, scorersCall: false);
    }
  }
  if (chargedTouchIds.contains(a.payload.enabledByTouchId)) {
    return (derived: false, scorersCall: false);
  }
  if (!_rbiReasons.contains(reason)) {
    return (derived: false, scorersCall: false);
  }
  if (onHerBall && !caught) {
    final outs = [
      for (final o in pa.outs)
        if (o.pitchAtTime == battedPitchId) o,
    ];
    if (outs.length >= 2 && outs.any((o) => o.payload.how == How.FORCE)) {
      return (derived: false, scorersCall: false);
    }
  }
  return (derived: true, scorersCall: false);
}

BatterOutcome _batterOutcome(
  _PlateAppearance pa,
  Set<String> chargedTouchIds,
  Map<String, RbiOverride> rbiOverrides,
  Map<String, ({bool derived, bool scorersCall})> rbiByRun, {
  String? sacrifice,
}) {
  final batterId = pa.batterId;
  // A who-filter, not a scope-filter: it asks which of *this* PA's advances
  // are the batter's own, which is a real question about the play. The
  // when-filters this function used to carry are gone — the slice answers
  // them.
  final own = [
    for (final a in pa.advances)
      if (a.payload.runnerId == batterId) a,
  ];
  final reach = own.where((a) => a.payload.from == 0).firstOrNull;

  // RBIs: one per run scoring in this plate appearance that counts, which
  // the scorer's override decides where there is one (§13.5) and the
  // derivation decides everywhere else.
  var rbi = 0;
  for (final a in pa.advances) {
    if (a.payload.to != 4) continue;
    final counts =
        rbiOverrides[a.anchorId]?.rbi ?? rbiByRun[a.eventId]!.derived;
    if (counts) rbi++;
  }

  // Shared facts, resolved once above the branching. `sacrifice` used to be
  // consulted in the `reach == null` arm alone, so a sacrifice where the
  // batter reached base — a clause-(2) sac fly, a sac bunt beaten out on an
  // error or a fielder's choice — lost the credit and was charged an at-bat.
  final isSacrifice = sacrifice != null;
  final wasOut = pa.outs.any((o) => o.payload.runnerId == batterId);

  // Neither reached nor retired: the plate appearance never finished. Either
  // she is still up, or a third out on the bases ended the inning under her,
  // and by rule that is not a plate appearance at all.
  if (reach == null && !wasOut) {
    return BatterOutcome(
      batterId: batterId,
      complete: false,
      scoring: null,
      hit: false,
      rbi: rbi,
      atBat: false,
      sacrifice: false,
    );
  }

  if (reach == null) {
    return BatterOutcome(
      batterId: batterId,
      complete: true,
      scoring: sacrifice ?? 'out',
      hit: false,
      rbi: rbi,
      // A sacrifice is a plate appearance, never an at-bat (§13.6).
      atBat: !isSacrifice,
      sacrifice: isSacrifice,
    );
  }

  final reason = reach.payload.reason;
  if (_nonBattedReachReasons.contains(reason)) {
    return BatterOutcome(
      batterId: batterId,
      complete: true,
      scoring: runnerAdvanceReasonValues.reverse[reason],
      hit: false,
      rbi: rbi,
      atBat: !_nonAtBatReachReasons.contains(reason) && !isSacrifice,
      sacrifice: isSacrifice,
    );
  }

  // Hit vs. error (§13.2): the judgment is the link the scorer made. If the
  // reach was enabled by a *charged* error the batter reached on it; a
  // misplay she linked nothing to means the reach was a hit.
  // Reached on an error: either the enabling touch was charged, or the
  // scorer said `error` with nothing to link — an advance that claims an
  // error is not a hit just because its cause went unrecorded.
  if (chargedTouchIds.contains(reach.payload.enabledByTouchId) ||
      (reason == RunnerAdvanceReason.ERROR &&
          reach.payload.enabledByTouchId == null)) {
    return BatterOutcome(
      batterId: batterId,
      complete: true,
      // Both facts are true and neither is discarded: what she did is
      // `reached_on_error`, and whether it was a sacrifice rides beside it.
      // This is the clause-(2) sac fly, and the reason `sacrifice` is a flag.
      scoring: 'reached_on_error',
      hit: false,
      rbi: rbi,
      atBat: !isSacrifice,
      sacrifice: isSacrifice,
    );
  }

  // Hit base: the farthest the batter got *on the hit itself* (v0.43). A
  // leg with any enabler — a throw, a misplay, a ⚖ — or a non-batted
  // reason is movement after or apart from the hit and never raises the
  // rank: "took second on the throw" is a single plus an advance, not a
  // double.
  var base = reach.payload.to;
  for (final a in own) {
    if (a.payload.from == 0) continue;
    if (a.payload.enabledByTouchId != null) continue;
    if (a.payload.reason != RunnerAdvanceReason.BATTED_BALL) continue;
    if (a.payload.to > base) base = a.payload.to;
  }
  // Out stretching (v0.71): tagged out going into a base, she was safe at
  // the one before it — to be tagged at third she had passed second. That
  // is physics the record leaves unsaid, not a ruling, so it counts toward
  // the hit, unless a leg of hers already reaches that base: then the leg
  // says how she got there, and "took second on the throw" still caps the
  // hit as above. A tag only — an appeal or interference out says nothing
  // about which bases she passed.
  final farthest = own.fold(0, (held, a) => max(held, a.payload.to));
  for (final out in pa.outs) {
    if (out.payload.runnerId != batterId) continue;
    if (out.payload.how != How.TAG) continue;
    final passed = out.payload.atBase - 1;
    if (passed > farthest && passed > base) base = passed;
  }
  return BatterOutcome(
    batterId: batterId,
    complete: true,
    scoring: _hitByBase[base],
    hit: true,
    rbi: rbi,
    atBat: true,
    // A hit is never a sacrifice by rule — beating out a bunt is a hit, not a
    // sacrifice bunt — so the judgment does not carry onto this path even if
    // the scorer offered one.
    sacrifice: false,
  );
}
