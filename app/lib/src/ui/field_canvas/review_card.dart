/// §15.5 v0.77, board 16D: the review card at the ✓.
///
/// It opens only when the play leaves a question open — §13.2's reach, the
/// sacrifice (§13.6) — and asks them together, instead of one dialog after
/// another. Each run's earned and RBI rulings are on it because they are on
/// the same play, but they never open it (Mark, 2026-11-25).
///
/// The answers are held here and applied to a copy of the draft, so the
/// sentences and the rulings on the card read as the play will be saved.
/// *Back to the field* leaves the draft as it was.
///
/// It confirms only when there is something on it to decide beyond its
/// questions — a run, with its earned and RBI rulings (Mark, 2026-12-02).
/// Then nothing is written until *Commit play*. Without one, the answer
/// that closes the last open question commits: a confirmation there asks
/// her to approve what she just said, and the play is undoable either way.
library;

import 'dart:async';

import 'package:diamond/src/game/game_controller.dart';
import 'package:diamond/src/play/play_draft.dart';
import 'package:diamond/src/play/play_draft_controller.dart';
import 'package:diamond/src/play/play_preview.dart';
import 'package:diamond/src/rules/official_scoring.dart';
import 'package:diamond/src/ui/dialog/dialog_parts.dart';
import 'package:diamond/src/ui/field_canvas/field_dialog.dart';
import 'package:diamond/src/ui/field_canvas/play_stream.dart';
import 'package:diamond/src/ui/theme/brand_metrics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

/// Keys the widget tests resolve against.
@visibleForTesting
const Key reviewCommitKey = Key('reviewCommit');
@visibleForTesting
const Key reviewBackKey = Key('reviewBack');
@visibleForTesting
Key reviewRunKey(int legKey, String answer) => Key('reviewRun-$legKey-$answer');

/// One answer to the batter's reach, as the draft transform it makes.
typedef ReachAnswer = ({
  String id,
  String label,
  bool misplay,
  PlayDraft Function(PlayDraft) apply,
});

/// Opens the card. [reach] is the reach question's answers, or null when it
/// is not open; [sacrificeLabel] names the sacrifice question for this play
/// (*Sacrifice fly?*). [sacrificeKey] and [reachKey] key the answers the way
/// the dialogs they replace were keyed; [runnerName] names a run's runner.
Future<void> showReviewCard(
  BuildContext context, {
  required String Function(String runnerId) runnerName,
  required String sacrificeLabel,
  required Key Function(String answer) sacrificeKey,
  required Key Function(String id) reachKey,
  List<ReachAnswer>? reach,
}) {
  return showFieldDialog<void>(
    context,
    title: 'Check the play',
    children: (_) => [
      _ReviewBody(
        reach: reach,
        runnerName: runnerName,
        sacrificeLabel: sacrificeLabel,
        sacrificeKey: sacrificeKey,
        reachKey: reachKey,
      ),
    ],
  );
}

class _ReviewBody extends ConsumerStatefulWidget {
  const _ReviewBody({
    required this.reach,
    required this.runnerName,
    required this.sacrificeLabel,
    required this.sacrificeKey,
    required this.reachKey,
  });

  final List<ReachAnswer>? reach;
  final String Function(String runnerId) runnerName;
  final String sacrificeLabel;
  final Key Function(String answer) sacrificeKey;
  final Key Function(String id) reachKey;

  @override
  ConsumerState<_ReviewBody> createState() => _ReviewBodyState();
}

class _ReviewBodyState extends ConsumerState<_ReviewBody> {
  String? _reachId;
  bool? _sacrifice;
  final _rulings = <int, RunRuling>{};

  /// The draft the card would commit: the field's, with every answer given
  /// here applied. Read fresh each build, so it can never drift from what
  /// the field holds.
  PlayDraft _answered(PlayDraft draft) {
    var next = draft;
    final reach = widget.reach;
    if (reach != null) {
      final chosen = reach.where((a) => a.id == _reachId).firstOrNull;
      if (chosen != null) next = chosen.apply(next);
    }
    if (_sacrifice != null) next = next.copyWith(sacrifice: _sacrifice);
    for (final MapEntry(:key, :value) in _rulings.entries) {
      next = next.withRunRuling(key, value);
    }
    return next;
  }

  /// Whether every open question on [answered] has an answer.
  bool _complete(PlayDraft answered, {required int outs}) =>
      (widget.reach == null || _reachId != null) &&
      (!answered.invitesSacrifice(outs: outs) || _sacrifice != null);

  /// Records a reach or sacrifice answer. On a card with no run to review,
  /// the answer that closes the last question commits the play.
  void _answer(VoidCallback change) {
    setState(change);
    final draft = ref.read(playDraftProvider).valueOrNull;
    final visible = ref.read(visibleStreamProvider).valueOrNull;
    final fold = ref.read(gameControllerProvider).valueOrNull;
    if (draft == null || visible == null || fold == null) return;
    final answered = _answered(draft);
    if (!_complete(answered, outs: fold.outs)) return;
    if (previewRuns(visible, answered, before: fold.bases).isNotEmpty) return;
    Navigator.pop(context);
    unawaited(_commit(answered));
  }

  @override
  Widget build(BuildContext context) {
    final draft = ref.watch(playDraftProvider).valueOrNull;
    final visible = ref.watch(visibleStreamProvider).valueOrNull;
    final fold = ref.watch(gameControllerProvider).valueOrNull;
    if (draft == null || visible == null || fold == null) {
      return const SizedBox.shrink();
    }
    final answered = _answered(draft);
    final theme = Theme.of(context);
    final text = theme.textTheme;

    final reach = widget.reach;
    final asksSacrifice = answered.invitesSacrifice(outs: fold.outs);
    final runs = previewRuns(visible, answered, before: fold.bases);
    // An RBI that is hers to rule (obstruction) is a question like the
    // others: the card waits for it.
    final complete =
        _complete(answered, outs: fold.outs) &&
        !runs.values.any((r) => r.rbiOpen);
    final sentence = previewPlayLine(
      visible,
      answered,
      before: fold.bases,
      outs: fold.outs,
      evenIfAsking: true,
    );

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Said only where it is true: without a run, answering commits.
        if (runs.isNotEmpty)
          Text(
            'Nothing is saved until you commit it.',
            style: text.bodyLarge?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        if (sentence != null) ...[
          const DialogSection('What happened'),
          Text(sentence, style: text.bodyLarge),
        ],
        if (reach != null) ...[
          const DialogSection('Batter safe at 1st — how?'),
          AnswerGrid(
            children: [
              for (final answer in reach)
                AnswerButton(
                  key: widget.reachKey(answer.id),
                  label: answer.label,
                  selected: _reachId == answer.id,
                  tone: answer.misplay ? AnswerTone.misplay : AnswerTone.ink,
                  onPressed: () => _answer(() => _reachId = answer.id),
                ),
            ],
          ),
        ],
        if (asksSacrifice) ...[
          DialogSection(widget.sacrificeLabel),
          AnswerGrid(
            children: [
              AnswerButton(
                key: widget.sacrificeKey('yes'),
                label: 'Yes',
                selected: _sacrifice ?? false,
                onPressed: () => _answer(() => _sacrifice = true),
              ),
              AnswerButton(
                key: widget.sacrificeKey('no'),
                label: 'No',
                selected: _sacrifice == false,
                onPressed: () => _answer(() => _sacrifice = false),
              ),
            ],
          ),
        ],
        for (final MapEntry(key: legKey, value: run) in runs.entries) ...[
          DialogSection(
            run.rbiIsScorersCall
                ? '${widget.runnerName(run.runnerId)} scored on obstruction: '
                      'earned, and an RBI? Your call'
                : '${widget.runnerName(run.runnerId)} scored: earned, and an '
                      'RBI?',
          ),
          RunRulingsAnswers(
            run: run,
            keyOf: (answer) => reviewRunKey(legKey, answer),
            onChanged: (ruling) => setState(() => _rulings[legKey] = ruling),
          ),
        ],
        Padding(
          padding: const EdgeInsets.only(top: BrandMetrics.spaceLg),
          child: Row(
            children: [
              QuietAction(
                key: reviewBackKey,
                icon: Icons.arrow_back,
                label: 'Back to the field',
                onPressed: () => Navigator.pop(context),
              ),
              const Spacer(),
              // Only with a run to review. Hidden, not disabled (§23.1),
              // and its space kept: it appears once every open question
              // has an answer.
              if (runs.isNotEmpty)
                Visibility(
                  visible: complete,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: FilledButton.icon(
                    key: reviewCommitKey,
                    onPressed: complete
                        ? () {
                            Navigator.pop(context);
                            unawaited(_commit(answered));
                          }
                        : null,
                    icon: const Icon(Icons.check),
                    label: const Text('Commit play'),
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }

  /// The card's answers as one step, so Back one takes them back together,
  /// then the ✓.
  Future<void> _commit(PlayDraft answered) async {
    final controller = ref.read(playDraftProvider.notifier);
    await controller.applyAnswers(answered);
    await controller.commit();
  }
}

/// A run's two rulings, Diamond's call beside the scorer's (§13.5 v0.77,
/// §23.7) — on the run's menu and on the review card alike.
///
/// The answer that agrees with the derivation is stored as nothing, so
/// choosing Diamond's answer *is* taking the override back, and the draft
/// never holds a ruling that restates the projection.
///
/// A run whose RBI is the scorer's call (obstruction, §13 v0.78) has no
/// Diamond's answer: the pair starts with nothing selected, and whichever
/// she picks is stored, *No* included, because it is her ruling.
class RunRulingsAnswers extends StatelessWidget {
  const RunRulingsAnswers({
    required this.run,
    required this.keyOf,
    required this.onChanged,
    super.key,
  });

  final ScoredRun run;

  /// The key for each answer: `earned`, `unearned`, `rbi`, `no_rbi`,
  /// `use_diamonds_call`.
  final Key Function(String answer) keyOf;
  final ValueChanged<RunRuling> onChanged;

  @override
  Widget build(BuildContext context) {
    final asked = run.rbiIsScorersCall;
    RunRuling ruling({bool? earned, bool? rbi}) {
      final e = earned ?? run.earned;
      if (asked) {
        return RunRuling(
          earned: e == run.derivedEarned ? null : e,
          rbi: rbi ?? run.rbiOverride?.rbi,
        );
      }
      final r = rbi ?? run.rbi;
      return RunRuling(
        earned: e == run.derivedEarned ? null : e,
        rbi: r == run.derivedRbi ? null : r,
      );
    }

    Widget asks(String id, String label, {required bool value}) {
      final selected = run.rbiOverride?.rbi == value;
      return AnswerButton(
        key: keyOf(id),
        label: label,
        selected: selected,
        tone: AnswerTone.yours,
        tag: selected ? CallTag.yours : null,
        onPressed: () => onChanged(ruling(rbi: value)),
      );
    }

    Widget answer(
      String id,
      String label, {
      required bool value,
      required bool current,
      required bool derived,
      required RunRuling Function() choose,
    }) {
      final selected = current == value;
      return AnswerButton(
        key: keyOf(id),
        label: label,
        selected: selected,
        tone: derived == value ? AnswerTone.ink : AnswerTone.yours,
        tag: derived == value
            ? CallTag.diamond
            : (selected ? CallTag.yours : null),
        onPressed: () => onChanged(choose()),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        AnswerGrid(
          children: [
            answer(
              'earned',
              'Earned',
              value: true,
              current: run.earned,
              derived: run.derivedEarned,
              choose: () => ruling(earned: true),
            ),
            answer(
              'unearned',
              'Unearned',
              value: false,
              current: run.earned,
              derived: run.derivedEarned,
              choose: () => ruling(earned: false),
            ),
          ],
        ),
        const SizedBox(height: BrandMetrics.spaceSm),
        AnswerGrid(
          children: asked
              ? [
                  asks('rbi', 'RBI', value: true),
                  asks('no_rbi', 'No RBI', value: false),
                ]
              : [
                  answer(
                    'rbi',
                    'RBI',
                    value: true,
                    current: run.rbi,
                    derived: run.derivedRbi,
                    choose: () => ruling(rbi: true),
                  ),
                  answer(
                    'no_rbi',
                    'No RBI',
                    value: false,
                    current: run.rbi,
                    derived: run.derivedRbi,
                    choose: () => ruling(rbi: false),
                  ),
                ],
        ),
        // Only where Diamond has a call to go back to: an asked RBI keeps
        // her answer, and taking it back would only reopen the question.
        if (run.earnedOverride != null || (run.rbiOverride != null && !asked))
          Align(
            alignment: Alignment.centerLeft,
            child: QuietAction(
              key: keyOf('use_diamonds_call'),
              label: "Use Diamond's call",
              accent: true,
              onPressed: () => onChanged(
                RunRuling(rbi: asked ? run.rbiOverride?.rbi : null),
              ),
            ),
          ),
      ],
    );
  }
}
