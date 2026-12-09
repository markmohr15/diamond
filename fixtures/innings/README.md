# Inning fixtures (spec §14, v0.79)

Whole half-innings, language-neutral, beside the single plays in `../plays/`. Both the Dart
projection engine and any server-side validation must pass every one, always.

Unlike a play fixture, an inning has **no `setup` block**. It starts from its own `LineupSet` and
`InningHalfStart`, because what only a continuous inning can catch is the state carried from one
plate appearance to the next: the batting order wrapping, an undo mid-inning, a count correction,
and the half's line.

- `events`: ordered payloads with their own ids, wrapped into envelopes in file order. They are
  folded the way the app folds: voids (`VoidEvent`) and corrections are resolved first.
- `expect`: assertions after folding. Every key must be one the runner asserts.
  - `outs`, `halfEnded`: the game state at the end.
  - `runs`: runs by team. Also checked against the box score's half lines.
  - `batterDue`: who is due up next, by team (§4.4).
  - `halfLine`: one half's R / H / E / LOB and whether it is over (§17.3).
  - `batters`: fragments of each batter's box line (PA, AB, R, H, RBI, BB, HBP, K, SAC, SF).
  - `plateAppearances`: how many completed.
  - `note`: documentation.

Runner: `app/test/inning_fixtures_test.dart`.
