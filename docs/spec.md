# Diamond — Event Taxonomy & Pitch Entry Spec (v0.79)

**Status:** Draft for review — v0.79 adds the box score — each half's R / H / E / LOB and each batter's line, counted from the official-scoring projection — and inning fixtures, whole half-innings folded from their own lineup (§14, §17.3). v0.78 credits an RBI for a run forced home by a walk, a hit batter or catcher's interference, and for a run on a fielder's choice; credits none on a double play on a ball that hit the ground; credits the sacrifice fly's first run even on an error; makes an obstruction run's RBI the scorer's ruling, asked at the ✓; and defines OBP (§13.7, §15.5, §17.3). v0.77 redraws the play chain strip as buttons that say what happened, puts every option in the tapped step's own menu in place of the "+" chip, enters a run's earned and RBI rulings from its row, asks the ✓'s questions on one review card, and gives every dialog one language (§13.5, §15.2–§15.5, §23.7). Full history: `docs/spec-history.md`.
**Scope:** The complete catalog of game events, their payloads, coordinate systems, and the correction model. This document is the foundation of the data layer; every stat, heat map, spray chart, and scouting report is a projection over this event stream.

---

## 1. Core Principles

1. **Append-only.** Events are never mutated or deleted. Mistakes are fixed with correction events (§6). This gives us free undo, a full audit trail, and clean multi-device sync.
2. **Atomic events, not plays.** A "play" (e.g., 6-4-3 double play) is not a single record — it's a sequence of atomic events (BallInPlay → FielderTouch ×3 → RunnerOut ×2). This is what makes weird plays representable. If it happened on the field, it can be entered.
3. **Store raw, derive everything.** The count, outs, score, runners on base, batting order position — all derived by folding over the event stream. Never stored in an event payload (with a narrow exception for snapshot events, §7).
4. **Sport-agnostic core, configured for one sport.** The taxonomy names no sport, and that is deliberate — it is what keeps a second one a configuration problem rather than a rewrite. **Diamond is fastpitch softball only as of v0.55** (Mark, 2026-09-03): baseball does not call pitches the way fastpitch does, so it is a different product with a different design, and carrying an unbuilt second sport cost real config surface for an option nobody was exercising. Rule differences (courtesy runners, DP/Flex, illegal pitches, run rules) live in a per-game `RuleSet` (§4.4, DIA-017), whose axes are now **level and association** rather than sport. Baseball returns, if it returns, as a ruleset plus the config rows this version removed — not as a change to the event model.

## 2. Event Envelope

Every event shares this wrapper:

```typescript
interface GameEvent<T extends EventPayload> {
  id: string;            // UUIDv7 (time-ordered, generated on device)
  gameId: string;
  seq: number;           // monotonic per-device sequence number
  deviceId: string;      // for sync conflict resolution
  createdBy: string;     // userId of the scorer
  wallClock: string;     // ISO 8601, device local time
  type: EventType;       // discriminant
  payload: T;
  corrects?: string;     // id of event this supersedes (§6)
  voided?: boolean;      // set only via VoidEvent projection (§6)
}
```

Ordering across devices is resolved by `(wallClock, deviceId, seq)` — good enough because in v1 a single device is the source of truth for scoring; secondary devices contribute annotation events only (see Open Question #5).

## 3. Coordinate Systems

### 3.1 Strike Zone (`ZoneCoord`)

Catcher's perspective (matches how coaches think and how every scouting chart is drawn).

```typescript
interface ZoneCoord {
  x: number;  // -1.0 (inside to RHB... see note) to +1.0; 0 = middle of plate
  y: number;  // 0.0 = bottom of zone, 1.0 = top of zone
}
```

- Normalized to the *batter's* zone, not absolute inches — so heat maps compare across batters of different heights. The zone rectangle is x ∈ [-1, 1], y ∈ [0, 1]; values outside that range are valid and represent pitches out of the zone (e.g., y = -0.4 is below the knees but still airborne, x = 1.8 is well outside).
- **Handedness note:** x is stored in absolute terms (negative = third-base side, positive = first-base side, catcher's view). Projections flip to "inside/outside" using the batter's handedness at render time. Storing absolute and deriving relative avoids corruption when a switch-hitter's side is corrected later.
- **The axes have different scales, and neither is universal.** `x` normalizes against the plate's 17″ width: one x-unit is 8.5″ for everyone. `y` normalizes against this batter's zone height. The frontal-plane render ratio is therefore `8.5″ / zoneHeight` px-per-x-unit per px-per-y-unit — 0.354 at the 12U profile, 0.425 at 10U — and is per batter, never a constant (§11.4).
- **`y_ground`** — the ground plane — sits at `y = −(zoneBottomHeight / zoneHeight)`. It is the boundary below which a pitch cannot still be airborne, and is used as such by §11.1's hinge and §11.4's dirt band.
- **Canonical profiles.** These are the inputs; every geometric quantity elsewhere in the spec is computed from them, never transcribed from a rounded figure in prose:

| Profile | Zone bottom | Zone top | Height | Axis ratio | `y_ground` |
| --- | --- | --- | --- | --- | --- |
| Fastpitch 10U (~52″) | 14.0″ | 34.0″ | 20.0″ | 0.425 | −0.700 |
| **Fastpitch 12U (~58″)** — M1 default | **15.5″** | **39.5″** | **24.0″** | **0.354** | **−0.646** |
| Fastpitch HS (~66″) | 17.5″ | 41.0″ | 23.5″ | 0.362 | −0.745 |

  Until per-batter zone heights land, ship the 12U row as the placeholder and derive per batter thereafter.
  **Planned, not contested:** batter height becomes settable, and the *default* row is chosen by **age level** rather than being hardcoded to 12U. Everything derived from a profile — `y_ground`, the axis ratio, the top-down plane's depth extent, and the batter silhouette (§11.4) — is expressed as a function of these two numbers precisely so that drops in without a second geometry pass.

- **Rounded figures in prose are display, not source.** `y_ground` at 12U is −0.6458 and is written "≈ −0.65" for readability. Tests assert against the value computed from the canonical inputs, never against the rounded text.
- Zone dimensions are a `RuleSet` concern for *rendering* the zone overlay; the normalized coordinates themselves name no sport and no level. That separation is what makes the removal of the second sport (v0.55) a deletion of rows rather than a change to the coordinate system.

### 3.2 Field (`FieldCoord`)

```typescript
interface FieldCoord {
  x: number;  // FEET. Home plate = (0,0). y-axis points at second base / dead center.
  y: number;  // Polar-friendly: bearing θ = atan2(x, y), distance r = √(x²+y²).
              // Negative θ = third-base side. θ beyond ±45° is foul territory.
}
```

- **Absolute feet, not normalized** (revised in v0.6). Because every game carries a `FieldProfile` (§16), "how far was that ball hit" is a real number — 187 feet is 187 feet. The entry canvas renders to the game's actual field, so a tap on the warning track *means* the warning track.
- **Cross-park comparability is derived, not stored:** projections compute `fenceRelativeDepth = r / fenceDistanceAt(θ)` using the game's fence model (§16.2). This beats the old CF-normalization — a 200-foot fly ball is a fence-scraper down the line and a routine out to center, and normalizing along the actual bearing captures that.
- **Foul territory is first-class.** No clamping at ±45°. A foul pop caught behind first base and a foul ball ripped just wide of the third-base bag are both real data points (foul tendencies are scouting gold — a hitter fouling everything off to the opposite field is late).

### 3.3 Pitch Bounce (`BounceCoord`)

For a pitch that hits the dirt before reaching the plate — a physically distinct question from "how low," which `ZoneCoord.y` already answers for pitches that arrive in the air.

```typescript
interface BounceCoord {
  x: number;       // SAME normalized lateral axis as ZoneCoord.x (absolute, catcher's view)
  depth?: number;  // FEET from the front edge of the plate; positive = toward the pitcher
                   // (bounced out front), 0 = front edge, negative = past the back edge
                   // (skipped). Sign convention stated here on purpose.
                   // OPTIONAL — absent = "in the dirt, depth unknown" (§11.1).
}
```

- **Absolute feet, not normalized** — unlike `ZoneCoord.y`, which is normalized because the strike zone varies with batter height, ground geometry doesn't: the plate is 17 inches for everyone, and a bounce four feet out front is four feet out front regardless of who's standing in the box. This makes `depth` directly comparable across batters, pitchers, and games with no transformation.
- **`x` is shared with `ZoneCoord`, not re-derived.** `ZoneCoord.x` is already normalized against the fixed 17″ plate width, not batter height (only `y` varies by batter), so the two coordinate spaces register on the same lateral axis — "she misses arm-side and in the dirt" is one query across both, and a dirt strip renders in lateral register with the zone above it.
- Two planes, not a 3D position: `ZoneCoord` is the frontal plane (lateral × height) a pitch is tapped into when it reaches the plate in the air; `BounceCoord` is the top-down plane (lateral × depth) a pitch is tapped into when it hits the dirt first. They share the lateral axis and nothing else — no perspective projection, no inferred 3D point.
- **`depth` is optional; `x` is not.** §11.1's hinge is reached by a release in the dirt band, which always yields a lateral position, and the second placement that sets depth can be skipped (§11.2's ladder). A `BounceCoord` with `x` alone is therefore a real observation — "she was in the dirt, arm-side" — not a partial record, and is stored as such rather than being padded with a fabricated depth (Core Principle #3). **Absent is never 0**: `depth: 0` means the ball hit the plate's front edge, which is a measurement. Both consumers that don't need depth read fine without it — §4.1's conventional `y_ground` coordinate needs only `x`, and §17.4 needs only that a bounce happened.

## 4. Event Catalog

### 4.1 Pitch Events

The heart of the app. One `PitchThrown` per pitch, always.

```typescript
interface PitchThrown {
  pitcherId: string;
  batterId: string;
  batterSide: 'L' | 'R';         // recorded per-pitch (switch hitters)
  intendedType?: PitchTypeId;     // the call
  intendedLocation?: ZoneCoord;   // the call — where the coach/catcher wanted it
  actualType?: PitchTypeId;       // what was actually thrown (may differ from call)
  actualLocation?: ZoneCoord;     // where it crossed the plate — required only when
                                  //   location capture is ON (§12.4); null = not captured,
                                  //   or the pitch bounced first (see bounceLocation)
  bounceLocation?: BounceCoord;   // set when the pitch hit the dirt before reaching the
                                  //   plate (§3.3, §11.1's dirt-band hinge). Mutually
                                  //   exclusive with an observed actualLocation — a pitch
                                  //   either arrives in the air or bounces first, never both.
  velocity?: number;              // mph, optional (radar gun)
  batterAction?:                  // observed offensive posture on THIS pitch, orthogonal
    'bunt'                        //   to outcome: squared to bunt;
    | 'slap'                      //   running-slap footwork (fastpitch; RuleSet-gated);
    | 'slash';                    //   showed bunt → full swing (butcher boy).
                                  // Absent = conventional AB posture. This records what
                                  //   the batter DID, never what was called (§20.5 non-goal
                                  //   stands: no offense-call tracking).
                                  // Narrowed from five in v0.52: showed_bunt/pulled_bunt and
                                  //   slap/fake_slap each carried two axes — what she
                                  //   intended, and whether she OFFERED — and the second
                                  //   derives from the outcome (squared with
                                  //   ball/called_strike = no offer; foul_bunt/in_play =
                                  //   offered), so storing it stored a derived fact that
                                  //   could contradict its own source (§13).
                                  // 'bunt' with outcome in_play is NOT stored here
                                  //   (v0.58): the batted ball's trajectory
                                  //   ('bunt' | 'bunt_air') says it, so Bunt on the
                                  //   outcome sheet and Bunt in the field's
                                  //   trajectory row record the same stream.
  outcome: PitchOutcome;
}

type PitchOutcome =
  | 'ball'
  | 'called_strike'
  | 'swinging_strike'
  | 'strike_unspecified'         // v0.41, bailout's word (§11.2): a strike of unknown
                                 //   kind — called, swinging, or possibly an uncaught
                                 //   foul; the count advanced and the scorer doesn't
                                 //   know how. Full count effect, strike three at two
                                 //   strikes; excluded from swing/contact analytics.
                                 //   At two strikes FOUL vs STRIKE is a read of whether
                                 //   the at-bat ended — which the field shows — not a
                                 //   judgment about the pitch.
  | 'foul'                       // may link to BallInPlay for foul coordinates
  | 'foul_tip'                   // caught by catcher = strike, distinct from foul
  | 'foul_bunt'                  // strike three on 2-strike bunt foul
  | 'in_play'                    // always followed by a BallInPlay event
  | 'hit_by_pitch'
  | 'catcher_interference'       // v0.43: dead ball, no count effect, PA ends,
                                 //   batter awarded first (HBP's pattern); E2
                                 //   by rule at derivation (§13.2)
  | 'ball_intentional'
  | 'illegal_pitch'              // softball: ball + runners advance (RuleSet-driven)
  | 'unknown';                   // a pitch happened; result not captured (§12.5)

// Pitch types are team-configurable, not a hardcoded enum:
interface PitchTypeDef {
  id: PitchTypeId;
  label: string;        // "Rise", "Drop", "Change", "Screw", "FB", "Slider"...
  color: string;        // for charts
}
```

Design notes:

- **Intended vs. actual is the killer feature.** `intendedLocation` + `actualLocation` gives you a *command* metric no consumer app has: per-pitch command classification (§17.4) by pitch type, pitcher, count, and inning. `intendedType` vs `actualType` catches crossed-up signals and "she can't land the drop ball today."
- Both intended fields are optional so scoring doesn't stall when nobody's calling pitches (opponent scouting mode: you don't know their calls).
- Non-swing dead-ball weirdness (batter interference on the swing, and the like) is handled by follow-up events, not more outcome variants. **Catcher's interference graduated to an outcome variant in v0.43**: it is structurally identical to `hit_by_pitch` — dead ball, no count effect, plate appearance over, batter awarded first with the forced chain — and it lives on the outcome surface where the scorer actually calls it. The loop emits its ⚖ (`RuleCall{interference_catcher, againstPosition: 2}`) ahead of the award, and derivation charges **E2 by rule** (§13.2) — the one official error with no misplay touch behind it. The principle stands for everything else on the list.
- **`bounceLocation` without `actualLocation` isn't a data gap.** Per Core Principle #3, the event never fabricates a `ZoneCoord` to fill the hole — projections derive a conventional below-zone coordinate (shared `x`, a fixed low `y`) from `bounceLocation` at read time, same treatment as §12.5's inferred pitches. That conventional `y` is **`y_ground` (§3.1)** — the ball was at ground level when it crossed the plate's vertical plane, so the honest convention is the one the geometry already defines rather than an arbitrary low number. Treatment: included in coarse analytics (chase %, "how often is she in the dirt") so dirt pitches don't silently vanish from heat maps, marked as derived and never used as the basis of a command judgment, since that `y` is a convention, not an observation. Command classification reads `bounceLocation` directly instead (§17.4: bounced ⇒ uncompetitive, direction `down`).

### 4.2 Batted Ball Events

```typescript
interface BallInPlay {
  pitchEventId: string;          // links to the PitchThrown
  fair: boolean;                 // foul balls with coordinates welcome (§3.2)
  trajectory: 'ground' | 'line' | 'fly' | 'popup' | 'bunt' | 'bunt_air';
                                 // 'bunt' is on the ground; 'bunt_air' is a bunt
                                 //   in the air (v0.58) — airborne like a pop-up,
                                 //   so it can be caught, and a bunt for §13.6.
  contactQuality?: 'weak' | 'average' | 'hard';   // scorer judgment, optional
  landing: FieldCoord;           // FIRST contact: where it landed, hit the wall,
                                 //   or met a glove — the spray-chart point
  endedAt?: FieldCoord;          // where the ball came to rest, when it moved after
                                 //   landing (gap shot rolling to the wall). Absent ⇒
                                 //   it stopped where it landed. No fielder implied:
                                 //   when one reaches it, her touch carries the
                                 //   location. Roll analysis uses endedAt ?? landing.
  offWall?: boolean;             // hit the fence on the fly — auto-suggested when the
                                 //   landing tap sits on the §16.2 fence spline
  landingIsCaught: boolean;      // caught in the air at that coordinate
}

interface FielderTouch {
  anchorEventId: string;
  fielderId?: string;            // our team: player; opponent: optional
  position: 1|2|3|4|5|6|7|8|9|10; // 10 = softball/LL 4th outfielder if used
  touchType:
    | 'fielded'                  // clean pickup of a batted ball
    | 'caught'                   // clean catch in the air
    | 'received_throw'           // clean catch of a throw
    | 'deflected'                // touched, changed direction, played by someone else
    | 'dropped'                  // failed catch — batted ball OR throw — ball was in the glove/reachable
    | 'bobbled'                  // momentary misplay, ball stays with the fielder
    | 'booted'                   // ball on the ground misplayed through/off the fielder — incl. an
                                 //   air ball misplayed after it landed (v0.64, *Misplayed*)
    | 'wild_throw'               // authored a throw that was offline/away
    | 'missed_catch'             // a catchable ball got past her untouched — a throw, a pitch, or
                                 //   (v0.64) a ground ball (*Missed*)
    | 'tag_applied'
    | 'tag_missed';
  receivedQuality?:              // on received_throw / missed_catch / dropped-of-a-throw:
    'clean' | 'short_hop'        //   how the throw ARRIVED. Default 'clean'. Purely
    | 'high' | 'wide';           //   developmental — never affects official scoring (§13);
                                 //   a scooped short hop is still a clean play in the book,
                                 //   but the thrower's Throw Map (§22.1) records the bounce
                                 //   and the receiver's card records the scoop.
  location?: FieldCoord;         // where the touch happened, optional
}
```

Design notes:

- The classic "6-4-3" is three `FielderTouch` events (SS fielded, 2B received_throw, 1B received_throw) plus two `RunnerOut` events. Any sequence is expressible — the 9-3 putout at first, the 2-6-2 rundown, all of it.
- **Touch types describe physics, not scoring.** There is deliberately no `error_*` touch type — whether a misplay is an official error is *derived* (§13), because "SS dropped the liner but threw the runner out anyway" contains a misplay worth tracking and zero official errors. The scorer records what happened; projections argue about the rulebook.
- Foul ball entry flow: outcome `foul` on the pitch → optional quick tap on the field for `BallInPlay { fair: false }`. One extra tap, skippable when the game is moving fast.

### 4.3 Runner Events

```typescript
interface RunnerAdvance {
  runnerId: string;
  from: 0 | 1 | 2 | 3;           // 0 = batter's box
  to: 1 | 2 | 3 | 4;             // 4 = scored
  reason: 'batted_ball' | 'walk' | 'hbp' | 'stolen_base' | 'wild_pitch'
        | 'passed_ball'  | 'illegal_pitch' | 'error' | 'fielders_choice'
        | 'defensive_indifference' | 'dropped_third_strike' | 'catcher_interference'
        | 'obstruction' | 'wild_throw' | 'ground_rule';
  cause?: 'wild_pitch' | 'passed_ball';
                                 // what happened to the *ball*, when `reason`
                                 //   says only why she was entitled to move
                                 //   (§13.2 v0.50). The case that needs it is
                                 //   the dropped third strike. Absent = the
                                 //   ball did not get away: she reached on an
                                 //   error (see enabledByTouchId) or beat the
                                 //   throw. Never inferred.
  enabledByTouchId?: string;     // the FielderTouch (misplay or otherwise) that
                                 //   enabled this advance — "took second on the
                                 //   throw" links to the wild_throw touch
}

interface RunnerOut {
  runnerId: string;
  atBase: 1 | 2 | 3 | 4;
  how: 'force' | 'tag' | 'caught_stealing' | 'picked_off' | 'fly_out'
     | 'strikeout' | 'strikeout_d3k_throw' | 'appeal' | 'interference'
     | 'batted_ball_contact' | 'left_early' | 'look_back_rule'   // softball
     | 'abandoned' | 'infield_fly' | 'batter_out_of_box';
  putoutTouchId?: string;        // the FielderTouch credited with the putout
}
```

### 4.4 Administrative Events

```typescript
type AdminEvent =
  | GameStart          // teams, rosters, RuleSet, FieldProfile (§16), weather
  | LineupSet          // initial batting order + positions, per team
  | BattingOrderAdjusted // mid-game order surgery: remove (reason: injury | ejection |
                        //   departed | entry_error), insert, or reorder. Vacated-slot
                        //   policy comes from RuleSet: 'skip' | 'auto_out' | 'prompt'
                        //   (sanctioning bodies differ; scrimmages allow anything).
                        //   Batter-due projection honors the adjusted order from its seq.
  | DefensiveAlignmentSet  // fielder starting coordinates; sticky until changed (§16.4)
  | InningHalfStart    // derived state checkpoint boundary
  | InningHalfEnd      // explicit half-inning close, INCLUDING before 3 outs:
                        //   reason: 'three_outs' (implied/auto) | 'run_cap' | 'time_limit'
                        //   | 'walkoff' | 'mercy' | 'coach_agreement' | 'suspended' | 'other'.
                        //   Projection treats as authoritative; per-inning run caps in
                        //   RuleSet can auto-suggest it when the cap is reached.
  | Substitution       // playerIn, playerOut, batting slot; RuleSet validates
                       //   re-entry (softball starters may re-enter once)
  | DPFlexChange       // softball DP/Flex state transitions
  | CourtesyRunner     // for pitcher/catcher, RuleSet-gated
  | PositionChange     // defensive shuffle, no batting order change
  | PitchingChange     // convenience wrapper over PositionChange for projections
  | GameSuspended | GameResumed | GameEnd
  | DeviceRegistered    // device joins the game session: deviceId, deviceName
                        //   ("Mark's iPad"), userId, role (§12.2) — provenance anchor
  | RoleChanged         // primary/secondary transfer or capability grant (§12.2)
  | CaptureSettingsChanged  // toggles pitch-calling / location capture mid-game (§12.4)
  | CountCorrection     // authoritative count checkpoint: { balls, strikes } (§12.5)
  | EarnedRunOverride   // scorer judgment overriding §13.3's earned/unearned
                        //   derivation for one scored run: { runEventId, earned,
                        //   note? } (§13.5)
  | RbiOverride         // scorer judgment overriding RBI credit for one scored
                        //   run: { runEventId, rbi, note? } (§13.5)
  | ScorerNote;         // free-text or tagged note pinned to the last event —
                        //   "squared up the rise ball", "limping after that AB"
```

`ScorerNote` with a tag vocabulary (configurable) is the seed of the scouting report narrative layer — cheap to enter, valuable to aggregate.

### 4.5 Rule Call Events

Umpire rulings are first-class events — the judicial sibling of the physical `FielderTouch`. Runner consequences link to them the same way advances link to misplays.

```typescript
interface RuleCall {
  callType:
    | 'interference_batter'      // e.g., contact with catcher's throw
    | 'interference_runner'      // contact with fielder making a play / batted ball
    | 'interference_catcher'     // catcher's interference — batter awarded first
    | 'interference_spectator'
    | 'obstruction'              // fielder impedes runner without the ball
    | 'infield_fly'
    | 'ground_rule'              // ball out of play / lodged — awarded bases
    | 'dead_ball_award'          // overthrow out of play, HBP awards, etc.
    | 'look_back_violation'      // softball
    | 'illegal_pitch_ruling'     // when it carries base awards beyond the ball
    | 'umpire_reversal';         // call changed after conference — see note
  againstPosition?: number;      // fielder involved (obstruction, CI)
  runnerId?: string;             // runner involved (interference, LBR)
  location?: FieldCoord;
  note?: string;
}
```

- `RunnerAdvance` and `RunnerOut` gain an optional `enabledByCallId` alongside `enabledByTouchId` — "awarded second on the obstruction" links to the call exactly as "took second on the throw" links to the wild throw.
- `umpire_reversal` exists because it happens and because a correction chain (§6) on the affected events, anchored to the reversal call, preserves both what was originally ruled and why the book changed — provenance for the "wait, why does the book say that?" conversation next week.

## 5. What Is Deliberately NOT an Event

Count, outs, score, runners, batting order position, pitch count, times through the order — all **projections**. The projection engine folds the event stream into a `GameState` snapshot, and every one of these is a pure function of the stream. This is the invariant that makes corrections work: fix the event, replay, and every downstream number is automatically right.

## 6. Corrections & Undo

- **Undo (last event):** append `VoidEvent { targetId }`. The UI's undo button voids the most recent non-void event. Instant, and **bounded at the plate appearance (v0.54)** — see §11.3. Unlimited depth was the original promise and it was the wrong one: every hazard in editing history (a count that shifts under later pitches, a plate appearance that ended earlier than recorded, pitches belonging to a different batter) needs undo to reach across a plate-appearance boundary, and nothing needs it to. Reaching further back is an explicit edit, not a repeated tap.
- **One action, one batch (v0.70).** Everything a scorer action appends atomically — a committed play, a between-pitch entry, a D3K ending — carries the same envelope `batchId`, and undo voids the whole batch. A batch holding an action root (§11.3) is the whole action: a steal and the wild pitch that took her a base further, or two runners moving up on one passed ball, go with one tap, and the entry before it hanging off the same pitch does not. A batch of consequences only, like a D3K ending, still goes with the pitch it belongs to. The play undo reopens on the field is matched to the batch it voided, so what comes back is exactly what came off. Events written before v0.70 have no batch and undo as they always did.
- **Edit (any event):** append a replacement event with `corrects: <originalId>`. Projections use the latest version in a correction chain.
- **Insert (missed event):** rare, but real ("we missed the stolen base two pitches ago"). Appended with an `effectiveAfter: <eventId>` ordering hint. The UI for this can be v1.1 — but the data model supports it from day one so we never migrate for it.

## 7. Snapshots (Performance)

Replaying 250+ events per game is fast, but `InningHalfStart` events carry an optional embedded `GameState` snapshot as a checkpoint, so mid-game app restarts and multi-game stat queries don't replay from zero. Snapshots are cache, never truth — always reproducible from the stream.

## 8. Projections Roadmap (consumers of this taxonomy)

| Projection | Key inputs |
| --- | --- |
| Live scorebook / box score | all events |
| Pitch location heat maps (by pitcher, type, count, batter side) | PitchThrown |
| **Command classification** (executed / competitive / uncompetitive + direction, §17.4) | PitchThrown |
| Spray charts incl. foul tendencies | BallInPlay |
| Batter heat maps (swing %, whiff %, contact quality by zone) | PitchThrown + BallInPlay |
| Count-state tendencies (first-pitch swing %, 2-strike approach) | PitchThrown |
| Catcher framing/blocking proxy, D3K exposure | PitchThrown |
| Scouting report generator (narrative, via Claude API) | everything + ScorerNotes |

## 9. Open Questions (for Mark)

1. ~~**Pitch calling as a separate flow?**~~ **RESOLVED (v0.2):** Diamond *is* the calling mechanism. Coach taps the call, Diamond produces the three-digit wristband code, coach yells it. Single device, call-first ordering. Second-device `PitchCalled` deferred to v2. See §10–11. *(v0.39: still true that Diamond is the calling mechanism, but split duty is now the design center at full capture — §12.2's duty bundles. Single-device call-first ordering remains as combined mode.)*
2. **Velocity:** worth a quick-entry field in the pitch flow, or a distraction? (Radar data could also be batch-imported later.)
3. **Fielder touch granularity for opponents:** when scouting the other team, do you want full fielding sequences, or just position numbers with no player identity?
4. **Trajectory granularity:** is ground/line/fly/popup/bunt enough, or do you want launch-angle-ish buckets (e.g., low line vs. high line)?
5. ~~**Multi-device roles in v1:**~~ **RESOLVED (v0.3):** flexible one- or two-device operation with a primary/secondary model, full per-event provenance, and per-capability capture toggles. See §12.
6. **Tag vocabulary for ScorerNote:** want to draft the starter set now (e.g., `chased`, `late`, `early`, `squared_up`, `bad_baserunning`, `great_play`)?
7. ~~**Call-entry interaction for the freeform path (§10.1 v0.18):**~~ **RESOLVED (v0.38):** the coach picks a zone off the grid; there is no sub-zone nudge on the call side. A nudged coordinate has no code — §10.2 keys codes to (pitch type × call zone) — so refining intent past the zone would record a target the pitcher was never told, then grade them against it in §17.4. Situational variation in what a zone *means* ("down and away" as the black on 0-0, off the corner on 1-2) is read off `actualLocation` against the count, not captured as intent. Freeform capture remains for contexts with no call at all: solo scoring, verbal calling, observation mode (§19.5).
8. ~~**Scenery cap and batter's-box legibility (§11.4 v0.26–v0.28):**~~ **RESOLVED (v0.31):** the cap was protecting grid legibility, which a distance fade protects without truncating the ground furniture. Ground is drawn to its natural extent and bounded by contrast instead; the inner and front chalk lines both render, and the boxes read as boxes. Fade endpoints tune with the fidelity treatments (§11.4), not as a separate question.
9. **Should the ground perspective tilt per batter handedness (§11.4)?** The canvas renders at azimuth 0 — camera directly behind the plate — so the plate is a symmetric trapezoid with no tilt. Broadcast reference footage is shot off-axis, which reads more naturally, and a batter does stand on one side, so the symmetric view is a mild fiction. Against: an off-axis camera breaks the exact lateral registration §11.4 requires and tests for, and the zone grid stays orthographic regardless — so only the ground furniture would tilt, risking a visible mismatch between the grid and the dirt beneath it. **Shelved: not required for v1 or Milestone 1, and explicitly out of scope for DIA-011.** Settle it on a real tablet if it ever matters, not on paper.
10. **Accent seeds that collide with the semantic reservations (§23.2).** Amber and red carry meaning (§12.5, §13); some teams' actual colors sit squarely in that band. Three candidate resolutions, none obviously right: shift the accent out of the reserved band at derivation time (honest signal, but the coach's team color renders "wrong," which they notice immediately and read as a bug); keep the seed exact and lean on the non-color cues §23.1.7 already requires (§15.3's underline convention sets the precedent, but adjacency is still confusable at a glance in sunlight); or constrain the picker so the reserved band is unofferable (simple, never surprising afterward, but it tells a coach their team color is unavailable, which is a hard thing for the app to say). **Settle on a real tablet with a real team's real color.** Not blocking DIA-012, which builds the plumbing and a placeholder palette; blocking whichever ticket ships the picker.

---

## 10. Pitch Calling & Wristband Codes

Diamond replaces the laminated call sheet: the coach taps the call, Diamond displays the three-digit code, the coach yells it, the pitcher (and catcher) look it up on their wristband cards. The intended-pitch data is captured as a byproduct of calling the game — zero added workload.

### 10.1 Call Zones

Coaches call *zones*, not coordinates. Each team configures a **call-zone layout**:

```typescript
interface CallZone {
  id: string;
  label: string;          // "Up-In", "Low-Away", "Chase-High", "Bury-Down", ...
  centroid: ZoneCoord;    // canonical target; classification reference (§17.4)
  bounds: ZoneRect;       // hit region on the calling grid; also the "executed"
                          //   region for command classification (§17.4). Whether
                          //   this is a strike call or a chase call is DERIVED from
                          //   where it sits (centroid outside the zone rect ⇒ chase),
                          //   never stored — see below.
}
```

- **Canonical cells (v0.38).** Call zones are not authored as free rectangles. The plate and its surround are partitioned once, canonically, into a **5×5 grid of 25 cells**: the 3×3 strike-zone grid (§3.1), whose outer ring is the zone's edges — the black — plus one off-the-plate stop beyond it in each direction, corners included. Each axis reads *off-in, in, middle, out, off-out* laterally and *off-low, low, middle, high, off-high* vertically. The corners are what make "too low and too far away" a callable pitch rather than an unnamed gap; most teams will never separate them, and the one that wants them shouldn't have to redraw the model to get them.
- **Ring cells are unbounded in extent but nominal in target.** A ring cell's `bounds` run outward without limit — the partition cannot have a hole, since containment (§17.4) must resolve every point however far off the plate — but its centroid is placed as though the cell had the **same dimensions as an in-zone cell**, sitting immediately beyond the zone edge. The geometric centroid of an unbounded region is undefined, so the target is necessarily nominal; equal dimensions is the simplest choice and the closest to what "off the plate that way" means. The target is therefore *half* a cell beyond the edge, since it sits in that cell's middle: at the 12U canonical profile, ≈2.8″ outside the plate edge laterally (half of a 5.67″ column) and ≈4″ past the knee and armpit vertically (half of an 8″ row), putting off-high ≈43.5″ up and off-low ≈11.5″ up. Figures rounded for display; compute from §3.1. The lateral figure is tight — a chase 2.8″ off the black is very hittable — and is a starting place to be revisited against practice rather than a derived constant.
- **A team's layout is a grouping of those cells, never an independent set.** A 10U team groups an entire edge into one "chase high"; a 14U team leaves those cells separate. `bounds` is *derived* from the grouping, which makes overlapping zones and uncovered gaps unrepresentable rather than merely invalid — and containment classification (§17.4) depends on exactly that, since freeform intent and observation mode both need any point to resolve to one zone.
- **Zones are batter-relative; coordinates are absolute.** A zone's identity, label, and codes are stated from the batter's point of view — "Up-In" is inside to whoever is batting — because the wristband decides it: a code has to mean one thing to the pitcher reading it, and *inside* is that thing. `ZoneCoord` stays absolute in the catcher's view (§3.1), so a relative zone is mirrored to an absolute `intendedLocation` when the pitch is written, using that batter's side. Two consequences follow. `intendedZoneId` aggregates cleanly across a lineup, so §17.4's command rubric compares like with like instead of mixing inside-to-a-lefty with away-to-a-righty. And because the call grid is drawn on the entry canvas itself (§11.4), **nothing mirrors**: the geometry stays absolute and fixed, and it is only the *label* that resolves — "In" sits at negative x for a right-handed batter and positive for a left-handed one. The never-mirror rule (§11.4, v0.36) is preserved rather than excepted.
- **Grouping is also what keeps intent comparable over time.** A player's history follows them (§22) across age groups whose vocabularies differ. Because every layout groups the same 25 cells, any two roll up to a common frame; independently authored rectangles would not.
- **The callable set is per pitch type, and the coach alone decides it.** The layout defines which zones exist; each pitch type carries its own subset of them. Diamond has no opinion about which locations suit which pitch — a high drop and a low rise are real calls a coach may want, and every one of the 25 cells is available to every pitch type. The default is that all of them are callable for all types; narrowing is always the coach's act, never the app's inference. The matrix is sparse in practice, which is what keeps the card printable — cell count is the sum over calls of their code counts, not the cross product — but nothing enforces sparsity. The call screen offers exactly what the active card can express and never more, since a code the coach can yell must be a code the pitcher can look up; editing a type's zones invalidates the card and requires a regenerate (§10.2).
- **There is no such thing as a waste pitch.** A pitch deliberately thrown off the plate is doing a job — drawing a chase, changing eye level, burying a drop ball on 0-2 — and executing one is execution, not waste. The distinction is load-bearing: it decides whether the pitch counts as a hit target or a miss (§17.4).
- **Chase intent needs no flag — the call's position states it.** A zone whose `centroid` falls outside the strike-zone rect (§3.1) is by definition a call for a ball; one inside is a call for a strike. Nobody calls a location inside the zone hoping for a ball, or outside it hoping for a strike, so a stored `objective` field would be redundant state that can silently contradict the geometry the moment a team redraws a zone. Derived, it can't (Core Principle #3). Centroid, not bounds, decides straddling zones on the corners.
- `PitchThrown.intendedLocation` stores the zone's `centroid`; a new optional field `intendedZoneId` stores the zone identity so projections can aggregate by call zone directly, and so command classification can read the zone's `bounds` (§17.4).
- **Freeform intent capture (v0.18).** The zone-grid flow above is one producer of `intendedLocation`/`intendedZoneId`, not the only one. Contexts without a wristband-code call — solo scoring, a coach calling verbally, observation mode (§19.5) where the opponent's zone layout isn't yours to know — may instead capture `intendedLocation` as a raw freeform tap on the same canvas, leaving `intendedZoneId` null. Both fields are already optional/unconstrained, so no schema change is required. Because `intendedLocation` is no longer guaranteed to equal a zone's stored centroid, projections must not resolve intent by looking up a centroid via `intendedZoneId`. Command classification instead resolves *any* intent point back to a call zone by containment (§17.4) — a freeform tap almost always lands inside one, since the layout covers out-of-zone space too — so one rubric serves both producers.

### 10.2 Code System

```typescript
interface WristbandCard {
  id: string;
  teamId: string;
  label: string;              // "vs Millard South 7/26", "Card C"
  createdAt: string;
  pitchEntries: CodeEntry[];      // digit-row grid — "539" = row 5, column 39
  offenseEntries?: CodeEntry[];   // letter-row grid — "B14" (§20.5); print-only
  active: boolean;
}

interface CodeEntry {
  code: string;               // spoken form = grid coordinate (row + column label)
  pitchTypeId?: PitchTypeId;  // pitch entries: type + zone
  callZoneId?: string;
  playId?: string;            // offense entries (§20.5)
                              // all refs null = decoy cell
}
```

- **k codes per call** (default k = 4): every (pitch type × call zone) combination gets multiple codes, randomly assigned. When the coach taps a call, Diamond picks among that call's codes — pseudo-randomly, but never repeating the code just used for the same call. The same "rise, up-in" is 539 one pitch and 217 three pitches later. This is the sign-stealing defense, and it's *better* than a static laminated sheet, where pattern-hunting parents in the stands are a real thing.
- **k is per call, not per card (v0.38, direction).** Calls are not thrown equally often — a coach may call a fastball down-and-away thirty times a game and a rise up-and-in twice — and a code's job is to keep the *frequent* calls from becoming recognizable. Spending the same number of cells on both wastes the card where it matters and under-defends where it counts, so a call's code count should follow how often the team expects to call it. Uniform k is the starting default and the simplest thing a coach can be shown; varying it is the generator's job, and the allocation belongs with wristband setup rather than here. Two consequences to carry forward: card size is the **sum over calls of their code counts** (uniform k makes that the type's zone count × k), and the three-digit format caps the whole card at 9 rows × 90 columns = 810 cells, which the generator must enforce rather than silently emitting four-digit codes.
- **Grid coordinates, randomized contents** (revised v0.10 after studying real-world systems). Cards are read as coordinates — first digit = row (1–9), remaining digits = column label — because lookup must be O(1): a ten-year-old finds row 5, column 39 in two seconds, while scanning a flat list of random numbers between pitches is misery. The security lives in the *contents*: cell assignments are randomized per card, the same call occupies its k cells at unrelated coordinates, and digits carry zero pitch meaning. Letter rows are a supported card option ("C-14") for teams that prefer them.
- **Rotation:** cards regenerate per opponent (or on demand mid-tournament if the coach suspects a leak). Old cards are retained read-only — historical `PitchThrown` events don't reference codes at all (only type + zone), so rotation never touches game data.
- **Print/export:** Diamond generates a PDF of wristband inserts — the standard grid sized for common wristband window dimensions (configurable), pitcher and catcher copies, plus a large-print dugout backup. Kill feature for adoption: coaches currently make these in Excel and hate it.
- **Decoys (optional toggle):** pad the card with codes that map to no call, and let the coach yell a decoy with a tap-and-hold. v1.1 candidate; card schema supports it (`CodeEntry.pitchTypeId: null`).

### 10.3 Calling UI

The call screen is two taps: **pitch type** (button row, team's configured arsenal) then **zone** (the grid). Type precedes zone because the zone vocabulary depends on the type (§10.1). The grid's geometry is **fixed and never re-flows** between types — only which cells are callable changes. Muscle memory across 120 pitches is worth more than larger targets. On the second tap, the code renders **huge** — 120pt+, readable at arm's length in sunlight — with the call echoed underneath in small text ("Rise · Up-In · #539"). A re-roll gesture (swipe the code) picks a different code for the same call without re-tapping.

**One accent, and no per-type color (v0.38).** The type row is not color-coded. §23.1.2 allows exactly one accent live at a time, and it belongs to the *selected* type (§23.1.3 — the accent goes to the datum); types are told apart by label and position. Color-coding pitch types is a plausible **review**-surface treatment — reading an at-bat or a game back with types distinguished — where it is categorical encoding in a chart rather than a second accent, and §23.4 makes that a different surface with different rules. It is not a calling-screen treatment.

**No chase-specific gesture (v0.38).** Earlier text gave tap-and-hold the meaning "off the plate that way, don't care exactly where," resolving to the chase zone in that direction. Under §10.1's canonical 25 cells every off-plate location is directly tappable, and a hold could only ever resolve to a cell that is already callable — a code the coach can yell must be a code the pitcher can look up — so the gesture had become a shortcut to a tap. It was also undefined on the center cell, which has no outward direction. Removed.

The pending call persists on screen until the pitch result is entered, then the flow returns to the call screen for the next pitch. Shake-off reality: if the coach changes the call, tapping a new type/zone simply replaces the pending call — nothing is committed to the event stream until the pitch actually happens.

**The checkmark is the pitch-happened signal (v0.40).** Beside the code — or alone in the code's slot for a team calling verbally, which has a pending call but no code to sit next to (§10.2) — a checkmark confirms the call was used and advances the loop to actual-location entry (§11.1). It exists because the transition needs an observable act: nothing else on the surface can tell "the pitch is in the air" from "the coach is still deciding," and a free-standing button below the canvas read as page chrome where the checkmark sits with the artifact it confirms. It appears only once a pending call exists — a half-made call has nothing to confirm, so the coach finishes it, replaces it, or takes §11.2's skip.

**Whose screen this is (v0.39).** The call screen is designed as its operator's *whole job*. At full capture depth that operator is the caller on a secondary device (§12.2's duty bundles); in combined single-operator play it is the scorer, with the ladder (§11.2) and toggles (§12.4) shedding load elsewhere. Nothing about the screen differs between the two — same two taps, same code — only who is holding it.

## 11. Per-Pitch Entry Flow

The loop that runs 120+ times a game. Tap budget per pitch, full mode: **5** (type, zone → code; ✓ pitch thrown; actual location; outcome). The fifth tap is v0.40's honesty about the seam between calling and recording: the pitch *happening* is not something Diamond can observe, so the coach confirms it — the checkmark beside the code (§10.3), which doubles as "this call was the one used."

### 11.1 The Loop

```
┌─► [CALL]    tap type → tap zone → CODE DISPLAYED (yell it)
│   [PITCH HAPPENS]  ✓ beside the code confirms it → on to ACTUAL
│   [ACTUAL]  one tap on the zone canvas = actualLocation; a release in
│             the dirt band hinges the view to a top-down plate plane —
│             a second tap there = bounceLocation (§3.3)
│   [OUTCOME] one tap: five fixed outcomes (ball, called strike,
│             swinging strike, foul, in play) + an everything-else row
│   ├── ball/strike/foul ──────────────► back to CALL (count advances)
│   ├── foul (optional +1 tap) ─► quick field tap for foul coordinates
│   └── in_play ─► [FIELD] trajectory (5 buttons) → ball path, drawn
│                  or implied by the fielder drag (§15.1 v0.43)
│                  → fielding sequence entry → runner resolution
│                  (no location yet? the return offers "record last
│                  pitch" — both orders, see the v0.39 bullet below)
└───────────────────────────────────────◄ back to CALL, next batter/pitch
```

- **Five fixed outcomes, ranked by frequency (v0.61).** The outcome step leads with the five outcomes that account for nearly every pitch — `ball`, `called_strike`, `swinging_strike`, `foul`, `in_play` — at equal prominence and always in that order. **`in_play` takes a full-width row of its own below the other four** (v0.43): it opens the whole field surface, so it lives in the same place every time. An everything-else row below carries the rest of the set (HBP, catcher's interference, illegal pitch, foul tip, foul bunt, intentional ball, `strike_unspecified`, `unknown`). **There is no suggestion.** Earlier text had Diamond propose `ball` or `called_strike` from the tap location and lead the surface with it. A location cannot tell a called strike from a swinging one, and a pitch in the zone is more often swung at than taken, so the suggestion's most confident case promoted the wrong button. Location is still captured and used everywhere else; it no longer ranks the sheet. One tap is always required, because the ump's call is the truth, not the location.
- **Unlocated pitches, both orders — and backfill at any time (v0.39, extended v0.53):** on contact the scorer's attention leaves the zone — location-first is often impossible, but implying a skip would throw away the times it isn't. Both orders exist in the loop: the actual-location step stays for the scorer who caught it, and the outcome row is reachable without it — tap `in_play`, score the whole play, and on the loop's return an affordance offers **"record last pitch."** **Two outcomes arm it (v0.53), for one reason: the scorer’s attention left the zone.** On contact that is obvious; on an **uncaught third strike** it is the same fact — the batter is running, and the eye follows her and the ball, not the plate. Nothing else qualifies: arming this for every unlocated pitch would put the affordance on nearly every call screen of a scorer who skips location routinely, which is how a standing offer becomes chrome. The backfill canvas carries the **bounce hinge** in both cases, because the ordinary dropped third strike is a ball in the dirt — an offer that could only record a frontal location would miss the case that motivates it. Maybe the scorer takes it, maybe not; it blocks nothing and dismisses by moving on. The offer never expires: a pitch missing its location can be given one at any time — from the pitch summary between innings, or from the game stream after the game, where someone with the video up can chart every ball in play at leisure (§12.3). All of it is one mechanism: a correction (§6) to the committed `PitchThrown`, the same post-hoc pattern as the batter-action chips — the pitch commits promptly with `actualLocation` null, nothing is held open, and provenance shows exactly when and by whom each location arrived. Coverage denominators (§12.4) simply rise as the gaps fill.
- **Between-pitch runner events:** the call screen (and every idle loop surface) carries a field affordance opening §15.6's idle field — steals, caught stealings, pickoffs, WP/PB advances — without disturbing any pitch in progress.
- **Batter-action chips:** a small optional row on the outcome step — `bunt` / `slap` / `slash` (§4.1, narrowed from five in v0.52) — one tap when the batter showed something, untouched otherwise (absent = conventional posture). Also settable post-hoc from the pitch summary, since "wait, was she squared?" is a between-pitches realization. Sticky suggestion: if the previous pitch of the AB carried an action, the row pre-highlights it for quick repeat.
- **Fielding sequence entry:** the deepest sub-flow, specified in full in §15 (v0.43 grammar: trajectory first, ball path drawn or implied by the fielder drag, throw drags, Safe/Out runner resolution) — with every GameChanger-broken play as a test case (§14).
- **Dirt-band hinge (§3.3, composition in §11.4):** the zone canvas extends below the zone rect into a visually distinct dirt band — everything below **`y_ground` (§3.1)**, and only that. Ground drawn in front of the plate projects above the ground line and is scenery, not trigger (§11.4); the two regions are different shapes, and drawn ground spans the boundary. This boundary is derived, not tuned: above the ground line a pitch can still be in the air, below it a pitch cannot, so the physically meaningful line and the interaction trigger are the same line. The band is still a *visual* target (the coach aims at dirt, not at a number), but where the dirt starts is no longer a layout preference, and the golden tests assert its position rather than approving a look. A release inside that band hinges the canvas to a top-down plate/dirt plane sharing `ZoneCoord`'s lateral axis; a second tap there sets `bounceLocation`'s depth. The swap happens **on release, not on arm** — the entire press-drag-preview stays in the frontal plane, so the existing arm-low-drag-up-to-correct grammar keeps working (coordinate spaces never change mid-gesture); only a release landing in the dirt band triggers the hinge, and the second placement is its own independent gesture. Skipping the second placement and using the skip-location affordance (§11.2) records "in the dirt, depth unknown" — a `BounceCoord` carrying `x` and no `depth` (§3.3) — with no separate tap-vs-drag heuristic needed. In that plane the two controls narrow to match: Cancel becomes **Back to zone** (un-hinges, commits nothing) and skip becomes **Depth unknown**.

### 11.2 The Mode Ladder (degradation under pressure)

| Mode | Captures | When |
| --- | --- | --- |
| **Full** (default) | call + actual + outcome + batted ball detail | normal game flow |
| **Scorer** | actual + outcome (skip call — e.g., opponent at bat, or catcher calling her own game) | opponent half-innings, tempo spikes |
| **Bailout** | outcome only — one giant BALL / STRIKE / FOUL / IN-PLAY row (v0.41); STRIKE records `strike_unspecified` (§4.1) | chaos: conferences, injuries, arguments |

- Mode is *per-tap-sequence*, not a settings toggle: the actual-location canvas has a persistent "skip location" affordance, and a two-finger swipe drops to bailout for the current pitch. The ladder exists to protect the one invariant that matters: **the count and game state are never wrong.** Heat maps survive 15% missing locations; a scorebook that disagrees with the umpire kills the app's credibility permanently. The ladder degrades one operator's pitch; the duty split (§12.2) is the other axis entirely — at full capture depth two operators are the design center, and a solo operator attempting full capture should expect to live on this ladder.
- Opponent half-innings default to Scorer mode with the batted-ball flow emphasized (their spray data is the scouting payload) — no calling UI shown.

### 11.3 State the Loop Manages Automatically

Batter advance (from lineup projection), count reset, inning flip, pitcher's pitch count, forced advances on walks and HBP (v0.41: auto-generated **and auto-applied** — no confirmation; the forced chain is rulebook arithmetic with nothing to decide, and the realistic error, a mistapped outcome, is one confirm couldn't catch and undo does), courtesy-runner prompts when the pitcher/catcher reaches base (RuleSet-gated), and D3K arming (uncaught third strike with first base open / two outs → Diamond prompts the runner resolution instead of assuming the out). Undo is always one tap, top-level, **action-scoped** (v0.41): one tap voids the last *action*, meaning the last scorer-authored root event (a `PitchThrown`, a `CountCorrection`, a committed play) together with everything the loop auto-appended for it, so a bases-loaded walk reverses as one unit, not five. **Its depth is bounded at the plate appearance (v0.54):** a plate appearance **seals when the next one begins, and stays sealed**, and undo reaches anything unsealed. "Begins" is *calling the next pitch* — the first type tap — or, when the call is skipped, any action belonging to that pitch; the same signal that already dismisses the "record last pitch" offer, since starting the next call is what moving on looks like. Staying sealed is the load-bearing half: a floor defined as "the current plate appearance" bounds nothing, because peeling one empty moves the floor into the previous one and so on to the first pitch of the game. So the wall is a frozen point, not a recomputed one. When everything is sealed the button **is not on screen** (v0.63, §23.1), rather than declining silently; v0.54 had it disable. Undo is for taking back what you just did; reaching into a finished batter is an edit (§6), deliberately a different gesture.

**D3K arming is the scorer's, not the pitch's (v0.46).** The resolution is offered on **every third strike the batter was entitled to run on** — first base open, or two already out (`uncaughtThirdStrikeLive`, read from the state *before* the strikeout is folded, since with two away the strikeout is the third out and the answer flips). Nothing about the pitch gates it: a passed ball on a letter-high fastball lets her run exactly as a ball in the dirt does, and only the scorer knows which happened. Where the rules prevent her running at all the offer is **hidden**, not grayed — that is the one case with no judgment in it.

**It is declared with the pitch, not corrected after it.** A dropped third strike is the equivalent of a ball put in play: an outcome that opens a surface, not a note on a strikeout. So it lives on §11.1's outcome sheet beside **In play**, shown only at two strikes with the batter entitled to run, and labeled **Dropped 3rd strike** — the less precise word, because it is the one scorers use and already the wire word (§4.3). Choosing it asks which strike it was (called or swinging: the swing data matters most on exactly the pitches likeliest to have been offered at, so `strike_unspecified` would be a poor trade for one tap), then what happened to her. The automatic strikeout out is **never written**, so nothing is voided and no phantom out reaches the stream.

Four one-tap endings, plus the field for everything else. **Out at first** → `FielderTouch{2, fielded}` + `FielderTouch{3, received_throw}` + `RunnerOut{atBase: 1, how: strikeout_d3k_throw}`, putout to 3 and assist to 2 — credit the bare recorded strikeout never carried. **Out (tag)** → `FielderTouch{2, tag_applied}` + `RunnerOut{atBase: 1, how: tag}`. **Safe (wild pitch)** → `RunnerAdvance{0→1, dropped_third_strike}` alone. **Safe (passed ball)** → `FielderTouch{2, missed_catch}` anchored to the pitch, then the same advance linked via `enabledByTouchId`. The Safe pair is §13 working as designed — a passed ball is recorded as physics, a wild pitch is the absence of one, never a ruling. **Go to field** opens §15.6's surface with the batter walked up: a D3K is a pitch-anchored draft (v0.45) with a runner entitled to first, so play #5's throw into right field is entered with the ordinary play grammar and nothing D3K-specific.

---

### 11.4 Pitch Canvas Composition

The canvas is not a bare rectangle. Both planes are anchored by home plate, because the plate is what tells a coach at a glance what she is looking at, which way is inside, and where the dirt begins. Composition is specified here; §18.7's design language governs how it's drawn.

**Frontal plane (default view).** Catcher's perspective, matching the spatial arrangement coaches already know from broadcast K-zone graphics:

- **Home plate anchors the bottom**, drawn in perspective — 17″ edge toward the pitcher (up-screen), point toward the catcher (down-screen) — and foreshortened. Foreshortening is not applied as a ratio; it falls out of the pinhole ground projection specified below.
- **Lateral registration is exact, not decorative.** `ZoneCoord.x` is normalized against the fixed 17″ plate width (§3.3), so `x = ±1` must align with the plate's 17″ edge. The zone rect sits directly above the plate it describes; a pitch tapped at the zone's right edge is visibly over the plate's right edge. Note the consequence of perspective: because the plate's near side corners are ~8.5″ closer to the camera, they project slightly *wider* than `x = ±1`. Registration is asserted against the 17″ edge specifically, never against the plate's widest visible point.
- **Batter's boxes flank the plate** as outlines, both always drawn and neither filled or shaded (v0.36). The occupied side is shown by the batter silhouette below and by nothing else — two competing cues for one fact is worse than one. The canvas itself never mirrors, since `x` is absolute (§3.1): only the silhouette moves. At true scale the boxes run off-frame laterally; what must be on-canvas is the 6″ gap, the inner line, and the front corner (below).
- **The zone rect carries the call grid** when calling is on (§10.1's layout), and extends above and below it for out-of-zone airborne pitches — enough room that shin-high, ankle-high, and eye-level are comfortably distinguishable.
- **The 3×3 is always drawn; the surrounding sixteen are conditional (v0.38).** The strike zone and its nine cells render at all times, on the calling surface and the actual-location surface alike — they are the frame every location is read against, and a canvas without them has no scale. The sixteen cells around them are drawn **only while a pitch is being called, and only those the selected pitch can actually be called to** (§10.1's per-type callable set): they are the available *choices*, so they appear when there is a choice to make and go when there is not. On the actual-location surface they are not drawn at all. They remain **implied** — containment still resolves a pitch anywhere on or beyond the canvas into exactly one of them (§17.4), so nothing is lost by leaving them unpainted. Drawing all sixteen unconditionally fails twice over: it claims every location is available when most are not, and it spends ink on a surface whose whole job is to receive one tap.
- **A callable zone draws as one swatch the size of a strike-zone cell**, centered on its target (§10.1's nominal bounds) — never one mark per member cell. A grouped zone is a single call with a single code, so painting its cells separately shows several targets where there is one, and a layout with three grouped chase zones lights most of the canvas, which reads as "everything is available" and tells the coach nothing. The swatch is the indicator, not the hit region: the zone still owns everything its cells cover, so a tap far off the plate lands correctly even though the mark beside the plate is small.
- **The zone rect and the call grid stay orthographic.** Perspective belongs to the ground furniture — plate, dirt, boxes, catcher — and stops at the zone. `ZoneCoord` is a plain affine mapping and §10.1's `bounds` are rectangles in that space; perspective on the grid would make cells unequal tap targets and break tap-equals-coordinate.
- **The dirt band** is everything below `y_ground` (§3.1) — the hinge trigger (§11.1). Its top edge is derived; its depth below the ground line is a layout call, needing only to comfortably contain the foreshortened plate plus a tappable margin. It is *not* the same region as "where ground is drawn": ground in front of the plate projects **above** the ground line and is scenery, not trigger. See the ground rule below.

**Canvas geometry.** The frontal plane is a scale drawing. Values are in `ZoneCoord` units, quoted for the canonical 12U profile (§3.1); every one moves with the profile.

**The projection.** Ground furniture is drawn through a pinhole projection — camera at height `H`, horizontal distance `d` to the plate's 17″ far edge, azimuth 0 — anchored so that ground at `u = d` maps to `y_ground`. Everything else follows:

| Quantity | Formula | Value at H = 4 ft, d = 20 ft |
| --- | --- | --- |
| Plate on-screen depth ÷ width | `H / (d − 17″)` | **0.215** |
| Near-corner splay | `d / (d − 8.5″)` | 3.7% |
| Horizon | `y_ground + H / zoneHeight` | y = +1.354 |
| Ground at distance `u` | `y_horizon − (y_horizon − y_ground)·d / u` | — |

`d − 17″` is the plate's near point, which is closer to the camera than the 17″ edge `d` measures to.

**Azimuth 0 is a constraint, not an incidental parameter.** An off-axis camera projects the 17″ edge's two corners at different distances from center, so `x = ±1` no longer maps symmetrically onto it and the exact-registration requirement above breaks. That is why the plate renders as a symmetric trapezoid with no tilt, even though broadcast reference footage is shot off-axis. Whether the ground furniture should tilt per batter handedness is Open Question #9.

Two further constraints apply, and they are **coupled** — satisfying one does not satisfy the other:

- **Ratio band 0.15–0.25** ⇒ `0.15 (d − 17″) ≤ H ≤ 0.25 (d − 17″)`. At H = 4 ft this is d ∈ [17.4 ft, 28.1 ft].
- **Splay ≤ 5%** ⇒ d ≥ 14.9 ft.

At H = 4 ft the ratio band binds first: d = 15 ft is not a legal camera despite satisfying the splay rule, rendering at 0.294. Anything selecting a camera, including test fixtures, checks both.

**Anchoring puts the plate's front edge on `y_ground`**, and that identity holds independently of `H` and `d`.

| Canvas quantity | Value | Derivation |
| --- | --- | --- |
| Axis scale ratio | **0.354** at 12U | `8.5″ / zoneHeight`; per-profile, never a literal (§3.1) |
| Ground line `y_ground` | **−0.646** | §3.1's canonical inputs |
| Plate on-screen depth | 0.152 y-units | 0.215 × (17″ / 24″) |
| Plate point at | y = −0.798 | `y_ground` − plate depth |
| Lateral range | **x ∈ [−4.0, +4.0]** | contains where the batter stands (x ≈ 2.4–4.3 at 12U), not merely the chalk |
| Vertical range | **y ∈ [−1.05, +1.50]** | ½ zone height above the zone; dirt margin below the plate point |
| Resulting canvas | ≈ 68″ × 61″, **≈ 1.11 : 1** | slightly landscape; the call grid is drawn *on* this canvas (v0.38), so the rest of the tablet carries the screen's furniture instead |

**Ground is bounded by contrast, not by extent.** Ground in front of the plate projects upward and compresses: at the default camera, 1 ft in front reaches y = −0.55, 2 ft reaches −0.46, 5 ft reaches −0.25. It is drawn to its natural extent — the region in front of the plate is where a bounced pitch physically lands, and it renders as dirt — and **fades with distance**, reaching neutral before it sits behind the zone rect. What §18.7 protects is grid legibility against a busy backdrop; a fade satisfies that without truncating the ground furniture drawn on it. Fade endpoints are a fidelity call, tuned with the two treatments below.

Drawn ground therefore spans the ground line, and **the trigger region is not identified by looking like dirt.** The landmark for the boundary is the plate's 17″ front edge, which by construction lies exactly on it, reinforced by the tonal step where the fade meets full-tone ground. That step is inherent in the fade and is *not* drawn as a rule across the canvas — an explicit full-width line reads as an arbitrary graphic, and the boundary is legible without it. Re-check that judgement when the hinge lands, since that is when the boundary starts carrying interaction weight. Everything drawn above the line renders behind the marker layer.

**The top stops where information stops.** +1.5 is half a zone height above the zone — ≈ 12″ over the letters, upper-face level at 12U. Higher than that carries nothing for scouting or development: a foot over the head and two inches over the head are the same observation, and §17.4 buckets both as uncompetitive-high. Such pitches stay recordable, just unresolved, landing on the top edge. Shoulder height (y ≈ 1.31) stays resolved, since an elevated fastball is a location rather than a miss. Trimming here buys vertical room for the count HUD and outcome row — see the note below on which dimension binds.

**The lateral range contains where the batter stands.** Reaching the chalk is not the requirement; a pitch may be recorded anywhere on the canvas, including at the batter, and the silhouette (below) simply lays over part of it. A 12U stance puts her body center ≈ 26–30″ off plate center — x ≈ 3.1–3.5, spanning roughly x ∈ [2.4, 4.3] — so ±4.0 leaves capture room on both sides of her. What this spends is horizontal room, which competes with the rest of the screen; that is why it stops at ±4.0 and not ±6.0, where the entire 36″ box would fit but its outer ~20″ is chalk nobody stands in. The range also has to contain the ring cells of §10.1's call grid, which it does with room to spare — the ring's nominal targets sit at x ≈ ±1.33.

**What the frame costs depends on which dimension binds, and the two extents are not interchangeable.** The zone's on-screen size is set by the binding dimension alone:

- **Height-bound** (canvas given the full screen height): zone px = `panelHeight / verticalExtent`. Lateral range does not enter, so widening is free and trimming the top *enlarges* the zone.
- **Width-bound** (canvas given a width budget so a call column fits): zone px = `panelWidth × 2 / lateralExtent`, scaled by 17″/24″ for height. Vertical extent does not enter, so trimming the top is free and widening is what costs.

Worked at 1180 × 760 usable, leaving ~450 for the call column: ±4.0 with the top at +1.5 gives a 730 × 657 panel and a 182 × 258 zone. The earlier ±1.9 / +1.80 frame gave 189 × 267 — so reaching the batter and the full box cost ~4% of zone size and ~400 px of width, not tap precision. Do not generalise either bullet into "widening is free"; check which dimension binds first.

**The ground plane above the line is invertible, and is deliberately not used that way.** `u = k / (y_horizon − y)` recovers a distance from any tap on drawn ground, so a tap 4 ft in front of the plate does correspond to a real bounce depth. It is not read as one: the same pixel is also a legitimate airborne location (y = −0.40 is both ground 2.8 ft out and a pitch 5.9″ off the dirt at the plate), and the airborne reading is overwhelmingly the common case. Taps above `y_ground` are airborne; bounce depth is captured only through the hinge and the top-down plane (§3.3, §11.1).

At the default camera the horizon sits at y = +1.354 — inside the canvas, above the zone rect. The fade reaches neutral well below it; no horizon is drawn.

The ground plane's projection is **not** isotropic with the frontal plane above it. The two planes share the lateral axis and nothing else (§3.3): depth comes only from the top-down plane after the hinge, and nothing infers a depth from where a tap landed inside the frontal plane's dirt band.

**Batter's box dimensions are a `RuleSet` concern**, like zone dimensions (§3.1) — never an `if (softball)` branch:

| | Box | Offset from plate | Fore/aft of plate center |
| --- | --- | --- | --- |
| Fastpitch softball | 36″ × 84″ | 6″ | 48″ / 36″ |

Chalk is **3″** wide and the rulebook's 6″ is measured to its **inner (plate-side) edge**, so at the plate's depth the inner line spans x ∈ [1.706, 2.059] — both edges comfortably on-canvas at ±4.0, so the band reads as a line rather than clipping into a wedge.

**The inner and front lines render; the back and outer lines do not.** The inner line and the front line are what a coach reads position against; the back line toward the catcher and the outer line toward the dugout carry no locating information and run off-frame at true scale. Chalk is clipped only by the box's own extent and the canvas edge, and fades with the ground it is painted on.

At the default camera the inner line is laterally on-canvas from `u ≈ 0.426 d` — nearer than the box's own back line, so nothing clips laterally and the near end is instead bounded by the canvas bottom at `u ≈ 199.7″`. The visible run is therefore **≈ 80″ of an 84″ box**, y ∈ [−1.05, −0.363], turning a corner into ≈ 25″ of the 36″ front line before leaving frame. Each box reads as a box receding out of view, as in the reference K-zone, where the boxes are frame-cut the same way.

**Top-down plane (after the hinge).** Deliberately unmistakable at a glance — if the two views could be confused, the hinge design fails:

- **Plate from directly above**, true pentagon, no perspective; the 17″ edge is the `depth = 0` line and the hinge seam.
- **True scale, and the same px-per-x as the frontal plane.** The plate is literally the same width in both views, which is the strongest available cue that the planes register.
- **The depth range is derived from those two constraints, not chosen.** Sharing px-per-x fixes px-per-inch; isotropy then makes the drawing rect's shape fix how many inches fit vertically. Both planes occupy the same rect, so the top-down plane covers exactly the frontal plane's own vertical extent in inches — `verticalExtent × zoneHeight` = **61.2″ = 5.10 ft** at 12U. (An earlier draft quoted −1 ft…+5 ft, 72″, at ≈ 0.94 : 1; that assumed a taller rect than the frontal plane actually occupies and was never achievable alongside px-per-x parity. Corrected in v0.35.) Note the range moves with the batter's zone height, since the rect's aspect does — the rect is the same rect, only what fills it changes.
- **Only the anchor is free**, and it splits the range at **−2.5 ft … +2.60 ft**. The aft extent is fixed at 30″ *in inches*, not as a fraction: it holds the plate's whole 17″ pentagon plus 13″ of catcher-side room, and the plate is 17″ for every batter (§3.3), so the profile-dependent part is absorbed by the fore side instead. A short hop landing just behind the front edge is a common bounce, not an edge case — it is why `depth`'s sign convention exists.
- **Depth grows up-screen** toward the pitcher, matching the frontal plane's sense of "away from the catcher." Negative depth — a short hop between the plate and the catcher, or a ball skipped past the back edge — extends below the plate toward her. Bounces past either end land unresolved on the edge, the same treatment the frontal plane's +1.5 top gives an eye-level pitch.
- **The plate's point is what tells you which way is front**, in both planes and with no label, ruler or line weight doing the work. Both views are the catcher's: we are behind home looking out at the field, and the plate's point aims back at us. That is why the top-down plane needs no catcher drawn, no signed depth labels, and no emphasis on the `depth = 0` line — the plate has already said it, more legibly than any of them could. The `depth = 0` gridline is therefore drawn exactly like every other gridline.
- **A foot ruler, not bands.** Earlier drafts labeled 0–2 ft / 2–4 ft / 4 ft+; those assumed the un-achievable range above, and `depth` is a continuous float that is never bucketed in storage anyway (§3.3). A gridline every foot describes the axis with less ink and no invented thresholds. Labels are unsigned ("1 ft", "2 ft") on both sides: the plate sits between them, so which side runs toward the catcher is not something a label has to carry.
- **Batter's boxes flank the plate**, unshaded as in the frontal plane, and the lateral axis stays in register with the frontal plane above it. **Inner and front lines render; back and outer do not** — the same rule the frontal plane follows, and whether the front line is *visible* falls out of `RuleSet` rather than being special-cased: fastpitch's box runs 4.0 ft out front and off the top of this canvas, so the front line is simply not drawn, while a shallower box would terminate in view and close itself. No catcher is drawn (v0.35): there is no rulebook position for one, so any mark would be invented, and nothing needs one to say which way is behind — see the orientation note below.

**Controls live outside the canvas.** Cancel, skip-location, and any mode affordance must sit in a strip outside the drawing area, not overlaid on it. Overlaid on the dirt band they occupy the hinge trigger region — a live hit-target conflict, not a cosmetic one — and the problem compounds after the hinge, since the same controls have to exist in the top-down plane where the dirt is the entire canvas.

**Fidelity is an open question, settled by field test — not by argument.** The composition matches a broadcast K-zone; how richly it should be *rendered* is genuinely contested and both positions have merit:

- **For richness:** visual craft signals a serious product. A canvas that looks thrown together undermines trust in everything behind it, and "serviceable" is the failure bar (§18.7). Broadcast and video-game K-zones look authoritative for a reason.
- **For restraint:** the entry canvas is used ~120 times a game, in sunlight, on a clock. Every decorated pixel competes with the tap markers and grid that carry the actual information.

The likely resolution, to be validated rather than assumed: a **dimensional, materially real plate and dirt** — chalk with weight, texture, honest shading — on a **neutral background**, since the contrast cost lives in a busy backdrop behind the grid, not in the plate in front of it. Note also that what reads as "serious" in a reference image is mostly *precision* — correct plate perspective, confident proportions, exact lateral registration (above) — not photographic detail; craft and busyness are separable. The geometry table above is not part of the fidelity question: it applies identically to both treatments, and getting it right is most of what makes either look intentional.

**The shadow batter is paint, never a hit target.** Wherever it ships, it renders behind the marker layer and takes no pointer events: a pitch may be recorded anywhere on the canvas, including at the batter's body, so a silhouette that swallowed taps would make the region it occupies uncapturable — the opposite of why the lateral range was widened to contain her.

**The batter silhouette is built and derived from the batter's zone (v0.36), and is off by default.** It is a location cue — a coach picks a call and reads an actual against a body, not against an empty rectangle — and a calibration instrument besides, since the zone rect visibly spanning knee to armpit is a proof no table can give. Earlier drafts kept it off the entry canvas on the grounds that `y ∈ [0,1]` is *this batter's* zone and a fixed-size silhouette is honest only for a batter of the height it was drawn at. That objection is answered rather than overridden: the silhouette is **derived from the zone profile**, with the knee at `y = 0` and the armpit at `y = 1` — definitionally the zone's own edges — so it tracks the rect for every batter by construction and cannot drift from it. Stature follows from the profile (58″ at 12U), and everything else is human proportion expressed as a fraction of it. It renders in the **frontal plane only**: its job is the vertical read, which the top-down plane has no axis for. The head is frame-cut by the +1.5 top at upper-face level, which is that trim working as designed. **What is not yet good enough is the drawing** — the figure is built from uniform-width strokes and does not read convincingly as a batter — so it is hidden pending DIA-013, and the entry canvas carries no occupied-side cue in the meantime. Visibility is a parameter rather than a constant, because a future practice state (bullpens with no batter in the box) wants the same switch driven by a user setting.

**Fidelity is per-surface.** Review and scouting screens (§18) are used at leisure, indoors, with markers already placed — full richness is right there and is where a coach forms their impression of the product. The entry canvas is the one surface where decoration competes with a job. Build both fidelities of the entry canvas behind the same coordinate mapping and compare them on a real tablet in daylight (DIA-011 golden tests).

---

## 12. Device Roles, Sync & Provenance

### 12.1 Why This Is Tractable

The two-device design rests on one rule: **device streams are disjoint.** No two devices ever author the same class of event, so merging is a pure set union — conflicts are structurally impossible. This is the CRDT easy case; no conflict-resolution UI, no last-write-wins gambling.

### 12.2 Roles

```typescript
type DeviceRole = 'primary' | 'secondary';

interface DeviceCapabilities {          // what a secondary is granted
  pitchCalling: boolean;               // emit PitchCalled events
  pitchObservation: boolean;           // emit PitchObserved events (v0.39)
  scorerNotes: boolean;                // emit ScorerNote events
  liveView: boolean;                   // read-only game state (always true)
}
```

- **Primary** — exactly one per game. The authoritative scorer: the only device that may emit game-state events (pitches, batted balls, runners, substitutions, corrections). Owns count/outs/score integrity.
- **Secondary** — zero or more. Emits only annotation-stream events per its granted capabilities. Diamond works identically with the secondary absent — the primary's calling UI (§10.3) simply stays enabled.
- **Session join:** primary creates the game and displays a QR code; secondary scans to join, emitting `DeviceRegistered`. **Role transfer** ("my tablet is dying") is an explicit two-tap handshake emitting `RoleChanged` — never automatic, so there is always exactly one authoritative device and no split-brain scoring.

**Duty bundles follow attention, and split is the design center (v0.39).** Calling pitches is a full-attention job: read the count and the batter, choose, yell the code, watch the glove. So is scoring a 9-3-2-5-1. One person cannot do both at full capture depth, and the design stops pretending otherwise: the canonical full-capture arrangement is **caller + scorer** — the caller on a secondary emitting annotation events, the scorer on the primary owning game state. Combined single-operator mode remains fully supported and is the honest fit for lighter capture — a scorer with `pitchCalling` off (§12.4), or a caller-scorer with `battedBallDetail` off riding §11.2's ladder — but it is the compromise, not the norm the UI optimizes for.

The seam falls where attention falls. The caller's eyes are on the glove at plate-crossing for *every* pitch — including the ones the scorer physically cannot locate, because contact snapped their attention to the play. So the caller's bundle is everything read at the plate: the call, the actual location, and the actual type when the pitcher crossed up the sign. The scorer's bundle is everything after: outcome, batted ball, fielding, runners.

**`PitchObserved`** (annotation stream; enters `schema/` with M2's sync work, like `PitchCalled` — a sketch here, not a schema change): the caller's read of the pitch that crossed: `{ actualLocation?: ZoneCoord, bounceLocation?: BounceCoord, actualType?: PitchTypeId }`, with the same location/bounce mutual exclusion as `PitchThrown` (§4.1). Paired to its `PitchThrown` by time adjacency, exactly as `PitchCalled` is (§12.6). Projections read `PitchThrown.actualLocation` first and a paired `PitchObserved` second; granting the capability flips the primary's location capture off (`CaptureSettingsChanged`), so overlap is configuration-prevented — and where it happens anyway, the primary is authoritative and the audit view shows both.

### 12.3 Provenance & Audit

Every event already carries `deviceId` + `createdBy` (§2); `DeviceRegistered` gives those IDs human names. Requirements:

- **Event inspector:** any datum on any screen — a pitch on a heat map, a run in the box score — is traceable to its underlying events, each showing author, device, wall-clock time, and correction chain. "Did I enter that or did my assistant?" is a tap, not a mystery. For a `PitchThrown` missing a location, the inspector offers entering one — emitting the same §6 correction the in-loop "record last pitch" affordance does (§11.1).
- **Game audit view:** the full event stream, filterable by author/device/type, corrections shown inline as chains. Doubles as the debugging view during development.
- Correction events record their own author — so "Mark corrected Sarah's entry in the 4th" is visible history.

### 12.4 Capture Toggles

Not every game gets the full treatment. Capture is configured at `GameStart` and changeable any time mid-game (emits `CaptureSettingsChanged`, so the audit trail shows exactly when capture depth changed):

```typescript
interface CaptureSettings {
  pitchCalling: boolean;        // show the call screen at all
  pitchLocationOurs: boolean;   // capture actualLocation when we pitch
  pitchLocationTheirs: boolean; // capture actualLocation when they pitch
  battedBallDetail: boolean;    // full landing/trajectory flow vs. outcome-only
  defensiveAlignment: boolean;  // pre-pitch fielder positioning (§16.4)
}
```

- Toggling location capture OFF removes the zone-canvas step entirely — outcome buttons come first. The per-pitch skip affordance (§11.2) still exists when capture is ON; the toggle is for "this whole game, we're not doing that."
- Projections handle sparse data by design: heat maps aggregate whatever locations exist; command classification requires both intended and actual and simply shows coverage ("41 of 87 pitches charted") so nobody mistakes sparse for complete.
- With a secondary granted `pitchObservation` (§12.2), `pitchLocationOurs` describes *who* captures location as much as whether — the grant moves the duty rather than duplicating it.

### 12.5 The `unknown` Outcome & Count Checkpoints

Reality: the scorer looks up and the count changed. Two mechanisms keep the book honest:

- **`outcome: 'unknown'`** — "a pitch happened, I don't know what it was." Keeps pitch count accurate but leaves the ball/strike count ambiguous, so the projection marks derived count **uncertain** (rendered with a visual flag, e.g., amber count display).
- **`CountCorrection { balls, strikes }`** — an authoritative checkpoint: "the scoreboard says 2-1, make it so." Entered via long-press on the count display → set the count → done. The projection treats it as an override from that point forward and clears the uncertainty flag. Retroactively, unknown pitches between the last certain state and the checkpoint are resolved by replaying candidate histories through the real count logic (aggregate arithmetic is insufficient — a known foul's count effect depends on the strike count at that exact moment), at two conservative tiers:
  - **Per-pitch:** an unknown pitch is assigned an inferred count effect only when exactly one candidate history explains the checkpoint. Inference never ties a result to a specific pitch — and to that pitch's recorded call/location data — unless it is unique in this sense; unresolved pitches keep `outcome: 'unknown'` forever.
  - **Aggregate:** when several histories match but all agree on the *multiset* of effects (2 unknowns + checkpoint at 2-1 from 1-0 = one ball and one strike, in either order), that multiset is creditable to the span as a whole — and to a pitcher only if every matching history implies the same per-pitcher multiset (mid-AB pitching changes make this non-automatic). Aggregate-tier derivation is deferred until a stat actually consumes it; the stream permanently retains everything needed to derive it later.

  Inferred effects at either tier are derived projection outputs, never synthetic events — marked as inferred, excluded from pitch-quality analytics, included in pitch counts.
- This is deliberately a narrow exception to §5's "derive everything": corrections of *reality-capture gaps* get checkpoint events (`CountCorrection` now; `BaseStateCorrection` reserved for the same pattern if field testing demands it). The projection remains a pure fold — checkpoints are just events with override semantics.

### 12.6 Transport Ladder

The sync engine is **transport-agnostic**: its only job is "exchange event batches I have that you don't" (per-device sequence vectors make gap detection trivial). Transports are pluggable pipes beneath it, attempted in order:

| Transport | When | Notes |
| --- | --- | --- |
| **Cloud relay** | any cellular/wifi on either device | ships first; reuses the post-game sync backend; store-and-forward, ~200 bytes/event |
| **Local network (websocket)** | shared wifi or a $30 battery travel router in the gear bag | trivial code; the pragmatic dead-zone answer |
| **BLE peer-to-peer** | true dead zones, no gear | custom GATT service (the only cross-platform iOS↔Android path); own milestone with real field testing — pairing UX, sleep/reconnect, iOS background modes |

Disconnection is a non-event: both devices keep working, events buffer locally, reconciliation is automatic on reconnect, and the primary's game-state integrity never depends on the link. The secondary's live view degrades to "last synced 40s ago" with a staleness indicator rather than lying with a stale count. Call→pitch linking tolerates late arrival: if a `PitchCalled` shows up after its `PitchThrown`, the projection pairs them by time adjacency.

### 12.7 Build Sequencing

v1 ships single-device (primary only) with capture toggles and count checkpoints — those matter even solo. Two-device over cloud relay is the first post-v1 milestone; local-network transport follows cheaply; BLE is scheduled when there's field-testing bandwidth to do it right. Sequencing note (v0.39): §12.2's duty split makes two-device sync what makes calling *usable* at full capture depth — it is the calling feature's completion, not an enhancement.

---

## 13. The Error Model

**The core insight: GameChanger's error handling is bad because it asks the scorer to be the official scorer in real time.** Diamond asks the scorer to be a *witness* — record the physics — and derives the official scoring afterward, where it can be reviewed and recomputed. This section is the contract between those two layers.

### 13.1 Three Layers, Cleanly Separated

| Layer | Lives in | Examples |
| --- | --- | --- |
| **Physical record** | FielderTouch types, RunnerAdvance/Out links | dropped, booted, wild_throw; "runner took third *on that throw*" |
| **Judgment** | the scorer's attribution: which advance a misplay caused (§13.2) | "she reached because of the boot" vs. "she had the single anyway" |
| **Official scoring** | projection output, never entered *(narrow exception: §13.5)* | E5, hit vs. E, earned vs. unearned runs, 6-3 |

The scorer's in-game workload is layer 1 plus, when a misplay leaves it open, one tap saying how far the batter earned. Layer 3 is free.

### 13.2 How Official Errors Are Derived

The box-score projection charges an error to a misplay touch (`dropped`/`booted`/`bobbled`/`wild_throw`/`missed_catch`/`tag_missed` — v0.43 adds the last: a muffed tag is a fielding error, while `deflected` is never a candidate) when the misplay **cost** something: a batter reached who'd otherwise be out, any runner advanced or survived (via `enabledByTouchId` links), or an at-bat was prolonged (dropped foul fly). That is rule 9.12 read literally — prolonging an at-bat or the life of a runner — and as of v0.56 it is the whole test. A dropped liner recovered in time to record the out anyway → misplay logged, no error charged. Both facts survive: the official book stays clean and the SS's development report still shows the drop.

**`ordinaryEffort` is gone (v0.56).** It was a boolean on the misplay touch — inferred by default, overridable by long-press — asking whether ordinary effort would have made the play. Mark, 2026-09-02: *"ordinary effort sounded good to me, because as a coach, you often are saying 'is that a play we normally should make?' But that's a different question than error/hit, so I think we need to get rid of ordinary effort and just let scorers make hit/error judgments."* It was also neither of §13.1's first two layers. Nobody observes ordinary effort, so it is not physics; and it is not the ruling either, but a *proxy* for the ruling — the scorer translated the judgment she actually held ("that's a hit") into a different question for the app to translate back, which is the one thing §13 did not intend to have. It was redundant with the touch vocabulary as well: `dropped` means she had it and lost it, `missed_catch` that she never handled it, and *you cannot drop what you could not reach* — so recording the misplay type already asserted what the flag re-asserted. The misplay types stay; only the flag goes. And one boolean structurally cannot say what scorers say: a clean single followed by a boot that lets her take second is **a hit and an error**, and the flag had no way to express it.

**Fielding or catching is a fact about the play, not the touch (v0.64).** A dropped or missed ball is a **catching** error only when she was receiving a throw or a pitch; on a batted or loose ball it is a **fielding** error. What she was receiving is derived from the chain, never stored in the touch type, where it could disagree with the chain after an edit: she was taking a **throw** when the fielder before her on the play had the ball (her touch was `fielded`, `caught`, `received_throw`, `bobbled`, or a tag); between pitches, anyone but the catcher who plays the ball first is taking a throw, since a pickoff's thrower is never recorded; the catcher first on a pitch is taking the **pitch**; anything else is the **live ball**. So the CF picking up a ball the RF let past her is not taking the RF's throw. One function in the rules engine answers this, and the error's kind, the entry surface's *On the fielding error* chip, and any future receiving stat all read it. Play #4's dropped foul pop is therefore E5 *fielding*; Play #6's dropped rundown exchange stays *catching*.

**A misplay is still required.** No boot, no muff, no bad throw — no error. Mark: *"we need some kind of misplay on a batted ball to even bring up an error."* Touchless errors — failure to cover, failure to cut off — are not modeled; the two by-rule charges below (catcher's interference, obstruction on the batter-runner) are the only errors with no misplay touch behind them.

**Hit vs. error — the judgment call GameChanger buries in a maze of play-type menus — is asked as *how far did she earn?*** The data model already answers it, because a multi-base advance is stored as separate legs, each independently attributable:

| the scorer's answer | 0→1 | 1→2 |
| --- | --- | --- |
| Single, second on the error | unattributed | → the misplay |
| Double | unattributed | unattributed |
| Two-base error | → the misplay | → the misplay |

It degenerates correctly at first base — earned one is a single, earned none is a reach on an error — so the first-base case is the same question rather than a special case. **Diamond never attributes an advance to a misplay on its own** (v0.56): the link is a scorer act, always — she names not only that it was an error but *which* error, since a play with a boot and a wild throw on it offers two answers and no derivation can choose between them — which is what makes the charge her determination rather than the app's (Mark, 2026-09-03: *"we want scorers making error determinations, not Diamond"*). A misplay nobody linked to anything charges nothing and survives in the development record — and the spray chart doesn't care either way, because the ball landed where it landed.

**Wild pitch vs. passed ball (v0.49) is the scorer's call, always — the one place §13 does not derive.** The scorer says which it was, on the advance's `wild_pitch` / `passed_ball` reason (§4.3); the projection reads that and does not second-guess it. Diamond has **no logic** for choosing between them.

This is a deliberate exception, and it is narrow for a reason worth stating. Everywhere else in §13 the physical record is *complete by construction* — a fielder touched the ball or she did not — so a ruling can be derived from it. Here the evidence is **optional to enter**: `bounceLocation` is an extra tap, a `missed_catch` touch on a pitch nobody fielded is an extra tap, and a scorer working at game speed may enter neither. A derivation reading absence as meaning would then charge the **pitcher** whenever the scorer was busy, which is a ruling about the scorer's workload rather than about the play. Asking is cheaper than inferring from evidence that may not exist.

It is also not the kind of judgment §13 was built to remove. Charging an error follows mechanically from what the scorer recorded: a misplay, and the movement she attributed to it. Wild pitch versus passed ball is a question about *which of two players let the ball get away* — a low-and-away pitch that handcuffs a catcher is a genuine judgment in real time, and the only reliable observer is the person watching it. So the scorer declaring it **is** recording an observation, not issuing a ruling: §13's principle is intact, and this is what that principle asks for rather than an exemption from it.

`bounceLocation` and any `missed_catch` touch are still recorded when the scorer enters them, and still feed the pitching book, the heat maps, and §13.2's error model. They are **corroboration, never the decider** — nothing reconciles the label against them, and a disagreement between the two is not an error condition.

**The dropped third strike needs a second field, because `reason` answers a different question (v0.50).** `RunnerAdvance.reason` conflates two things that usually coincide: *why the runner was entitled to move* and *what happened to the ball*. On a runner's advance they are one fact — `wild_pitch` says both. On a batter reaching an uncaught third strike they come apart: her entitlement is `dropped_third_strike` and must stay so, since that is what makes her line a strikeout-and-a-reach rather than a hit, while the ball's story is separately a wild pitch, a passed ball, or neither. So the advance carries **`cause`** (`wild_pitch` | `passed_ball`, absent = neither), and the projection reads `cause` when present and `reason` when the reason *is* the getaway.

Absent `cause` is not silence, it is an answer: she reached on an **error** — which `enabledByTouchId` already names, the catcher blocking strike three, keeping it in front of her, then throwing it away — or she simply **beat the throw**, and nobody is charged anything. Before v0.50 the engine read that absence as a wild pitch, because there was nowhere to say otherwise; charging the pitcher for a batter's speed is the failure this field exists to end. Error stays on the link rather than joining the enum: it is already recorded twice, as the link and as the charge, and a third home could disagree with both.

A passed ball still feeds §13.3's earned-run reconstruction, which replays innings "as if errors and passed balls hadn't happened"; it simply arrives from the label now instead of from a touch. This is what the D3K prompt's Safe pair (§11.3) writes.

**Obstruction on the batter-runner (v0.43)** is not a hit, not an at-bat, and charges a **fielding error to the fielder who obstructed her** — she was awarded a base she never earned. The ⚖ therefore names that fielder (`RuleCall.againstPosition`), and the award links back to the call (`RunnerAdvance.enabledByCallId`), so the charge is reconstructible rather than implied by a reason string. Obstruction on a runner already aboard charges nothing: she was going there anyway.

**At-bats are plate appearances minus the awards and the sacrifices (v0.43).** `BatterOutcome.atBat` is false for walks, HBP, catcher's interference, obstruction awards, and both sacrifices — the distinction batting average turns on.

### 13.6 Sacrifices (v0.43)

The two sacrifices need opposite treatment, because only one of them is visible in the physical record.

- **The sacrifice fly derives.** Any ball caught in the air by anyone — fly, pop-up, or line drive, including one deflected first and caught by somebody else (v0.57) — with fewer than two outs, the batter retired, and a runner scoring on the batted ball. Every condition is in the stream already, so the scorer enters nothing. **The error condition is about the run, not the play (v0.57):** a run that needed a misplay was not bought by her out — her leg links to it and is recorded as `error`, so it does not count — but an error elsewhere on the play does not cancel the sacrifice. A runner tags and scores, the throw home gets away, another runner takes a base: still a sacrifice fly, and still an error. **The dropped fly is the exception, and is asked (v0.57).** The rule's second clause credits a sac fly when the fly is *dropped* and a runner scores who, in the scorer's judgment, would have scored had it been caught — judgment, so the record cannot settle it. It is asked only when the touch that ended the ball's flight was a drop: a fly that falls in clean is a hit, and a run scored on a hit is never a sacrifice.
- **The sacrifice bunt cannot derive, so it is asked.** Nothing physical separates bunting to move the runner from bunting for a hit — the difference is entirely intent, which is why it is the one judgment §13 stores as a flag — the only one, since v0.56 deleted `ordinaryEffort`. It is stored on the batted ball (`BallInPlay.sacrifice`), and asked exactly when the question is live: a bunt — on the ground or in the air (v0.58) — that moved a runner up.

An explicit `sacrifice` flag overrides the derivation in both directions, so a scorer can deny a sac fly the projection inferred, or claim one it missed — **except with two out (v0.57)**, when neither sacrifice exists by rule: her out ends the inning, so she gave nothing up to move anyone. The derivation checks the outs at contact before it reads the flag, so no stored judgment can claim one, and the ✓ never asks then. Both sacrifices are plate appearances and neither is an at-bat.

**Both questions are asked at the ✓ (v0.57)**, after §13.2's reach question and before the commit: *Sacrifice bunt?* or *Sacrifice fly?*, yes or no, named for the play. Not on a standing chip — §15.3 already keeps baserunning judgments off standing buttons, and the old chip read "Sacrifice bunt" on a dropped fly — and not on the runner either, although the judgment is about what her advance was worth: the runner it turns on is usually the walk-up nobody touched (§15.1), so a question attached to her would go unasked on the ordinary sacrifice. One place, reached however the play was entered. The cost is one tap on the plays that raise it, the same trade §13.2's reach question already makes.

**Catcher's interference (v0.43)** is one of two official errors charged with no misplay touch behind it: an `outcome: catcher_interference` award derives **E2 by rule** — kind `interference`, anchored to the ⚖ the loop emits with the award. Hit rank is likewise refined in v0.43: a batter leg with *any* enabler (a clean throw included) or a non-batted reason never raises the hit base — "took second on the throw" is a single plus an advance, not a double. **Out stretching (v0.71):** a batter tagged out going into a base was safe at the one before it — tagged at third, she had passed second — so that base counts toward the hit unless a leg of hers already reaches it, in which case the leg says how she got there and caps the hit as above. A tag only; an appeal or interference out says nothing about the bases she passed. **The putout chain (v0.71)** is the fielders who handled the ball on the way to the putout, in order. A misplay restarts it: nothing before a throw that sailed or a ball that was dropped assists. The box credits an assist to everyone in it but the putout's fielder; the play line names the last three, so two throws at most. **A batter's leg past her hit is said (v0.71)**, right after the hit and with *on the throw* when a clean throw enabled it: "singled" says first and no more, so a single who took second on the throw and was thrown out at third reads *singled to right, advanced to second on the throw, out advancing to third*.

**Mental errors** (threw to the wrong base, held the ball too long) are officially not errors and Diamond doesn't pretend otherwise — but they're exactly what `ScorerNote` tags are for (`wrong_base`, `late_decision`), and the development projection surfaces them alongside physical misplays.

### 13.3 The Payoff: Earned Runs Actually Work

Earned-run determination requires reconstructing the inning as if errors and passed balls hadn't happened — which is impossible to do well when errors are mangled at entry, and is why GC's ER numbers are folklore. Diamond's projection replays the inning's event stream, removes error-enabled advances and error-prolonged at-bats, and determines which runs still score. Fully automatic, fully explainable (the event inspector shows *why* a run is unearned), and recomputable when an attribution gets changed Tuesday night.

The reconstruction is **per half-inning** (v0.76): each half starts from its own outs and an empty base chain, so the three reconstructed outs that make every later run unearned never carry into the next half, and neither does a runner's taint.

### 13.4 Multi-Misplay Plays

Nothing special is needed — that's the point. Booted grounder, then the recovery throw sails into the fence, batter ends up on third: `booted(SS)` → `wild_throw(SS)` → advances linked to each touch respectively. Two misplays, one fielder, correctly two errors — or one, if the scorer says the batter earned first and only the throw gave her more. The "Little League home run" is the same pattern with more links. Entry is just taps in sequence on the position diamond; attribution is the scorer's answer to the SAFE popup — it never defaults to a misplay (v0.56) — and is adjustable afterwards by tapping the advance arrow then the enabling touch.

### 13.5 Scoring Overrides

§13.3's reconstruction covers the mechanically derivable cases, but earned-run and RBI rulings sometimes come down to a judgment call the rule book leaves to the official scorer's discretion — no amount of physical-record modeling reaches those, because there's nothing left to derive; a human has to decide. Rather than special-case those scenarios into the reconstruction algorithm (each one bends the "removes error-enabled advances" logic differently, and the list is open-ended), Diamond gives the scorer the same override pattern already established for the count (§12.5's `CountCorrection`): a narrow, explicit exception to "derive everything" (§1.3), entered as an event, not a mutation.

- **`EarnedRunOverride { runEventId, earned: boolean, note? }`** — `runEventId` is the id of the scoring `RunnerAdvance{to: 4}` event. The projection uses the latest visible override for a given `runEventId` in place of the §13.3 derivation; with no override, derivation is untouched. Like every other event, it's flippable via the standard `corrects` chain and undoable via `VoidEvent` — no separate "clear override" mechanism needed.
- **`RbiOverride { runEventId, rbi: boolean, note? }`** — same anchor and mechanics, for RBI credit on that specific run. Per-run rather than per-batter-total: a multi-run play can need one run's credit corrected without disturbing the others (a real official-scoring pattern — e.g. a run controversially ruled non-RBI on a play that still drove in a teammate).

Both are deliberately **narrow**: they override one specific run's ruling, not a batter's whole line or a box-score total, and they carry forward the same guarantees as §13.1's derived layers — recomputable, explainable (the event inspector shows "overridden by scorer, see note" the same way it shows "unearned because E6"), and reversible. This is not a general-purpose box-score editor; a projection output that needs routine hand-correction is a sign the derivation itself is wrong and should be fixed, not routed around. These events exist for the genuine edge the rule book hands to judgment, not as an escape hatch from building the derivation correctly.

**The anchor and where it is entered (v0.76).**
- **`rbi` is a boolean**, not a count: *does this run count as an RBI.* One run is at most one RBI, a multi-run play is several runs each with its own answer, and a count would go stale the moment a correction removed a run it was counting.
- **`runEventId` names the run's correction root**: the original `RunnerAdvance`, which every correction of it names in `corrects` (§6). So an override follows its run through corrections. If the run is voided, or corrected so it no longer scores, the override applies to nothing; it stays in the stream and applies again if an undo brings the run back. An override naming anything else is ignored.
- **It is entered with its play**, from the run's row on the play chain strip (§15.2), and written in the play's own batch (§6), so undoing the play takes it too. Mark, 2026-11-24: *"you have to leave the play to enter the play. that makes no sense."* **The run's menu (v0.77)** asks two questions, *Earned* and *RBI*, each a pair of answers with Diamond's derivation selected and labeled *Diamond's call*. Choosing the other answer writes the override and labels it *Your call* in the accent; *Use Diamond's call* takes it back, by dropping it from the draft before the commit (§23.7). The row shows the run's rulings in words, *unearned · no RBI*, so the scorer sees them without opening anything, and they never stop the commit (§15.5).
- **The play log shows each run's rulings and edits nothing**: earned or unearned, RBI or not, and *edited* when an override decides it. Changing a ruling after the play is committed is deferred (*"maybe we allow editing in the play log down the road but that can't be the default"*); until then, the play is undone and re-entered.

### 13.7 RBI Credit (v0.78)

A run credits the batter when it scores in her plate appearance and nothing below takes the credit away. DIA-031; ruled by Mark on 2026-11-24 and 2026-12-09.

- **It counts** when the run scores on the ball she put in play (her own home run included), a ground-rule award, a fielder's choice, or an out that scores the runner, such as a groundout with the runner on third.
- **A run forced home with the bases loaded counts**: on a walk, a hit batter, or catcher's interference. Only a runner forced home scores on one of those awards, so *bases loaded* needs no rule of its own. Mark had first ruled catcher's interference out as "just an error on the catcher"; it is charged as one **and** credits the RBI.
- **It does not count** when a charged error gifted the run, on a wild pitch, passed ball, stolen base or defensive indifference, or on a **double play on a ball that hit the ground**: not caught in the air, two or more outs on it, at least one a force. Usually a grounder, but a dropped liner that leaves the force on is the same play. A batter thrown out at first is a force out, so the regular and the reverse force double play are both covered. **A double play on a caught ball has no bearing on the RBI** (Mark, 2026-12-09): an outfield liner with a runner doubled off while the runner from third scores still credits it.
- **The sacrifice fly's first run counts even on an error** (Mark, 2026-11-24). When the plate appearance is a sacrifice fly — clause (1), or the scorer's clause (2) on a dropped fly (§13.6) — the first runner to score on that ball credits the batter. Only the first (Mark, 2026-12-09): *"could never assume multiple runs on a dropped fly ball."* Any other run on it is judged by the rules above. A pop fly an infielder catches can be a sacrifice fly too.
- **Obstruction is the scorer's ruling** (Mark, 2026-12-09): *"on a play with obstruction, that has to be the scorer's judgment."* Whether she would have scored anyway is past what the record holds. A run that scores on obstruction during the batter's play is asked at the ✓ with nothing selected (§15.5), and her answer is stored as an `RbiOverride` either way, *No* included. Until she answers, the run's row reads *RBI?*. Obstruction between pitches credits nothing and is not asked.

This is a derivation and not an override case (§13.5): a ruling every bases-loaded walk would need corrected by hand is a derivation that is wrong.

---

## 14. Acceptance Play Suite

Every play here is a design target, an entry-flow walkthrough, and — verbatim — a test fixture for the rules engine. Format: the physical sequence, the event encoding, and the expected projection outputs.

**Inning fixtures (v0.79).** `fixtures/innings/` holds whole half-innings beside the plays. Each starts from its own `LineupSet` and `InningHalfStart` and has no `setup` block, because what only a continuous inning can catch is the state carried from one plate appearance to the next: the batting order wrapping, an undo (`VoidEvent`) mid-inning, a `CountCorrection`, and the half's line. They are folded the way the app folds, voids and corrections resolved first, and they pass at all times, like the plays.

### Play #1 — Dropped liner, out recorded anyway *(Mark's founding grievance)*

Line drive to SS; she drops it, recovers, throws the batter out at first.

- **Events:** `BallInPlay{line, landing≈6}` → `FielderTouch{6, dropped}` → `FielderTouch{6, fielded}` → `FielderTouch{3, received_throw}` → `RunnerOut{batter, at 1, force, putout→3's touch}`
- **Box score:** 6-3 groundout... rendered as L6-3 style putout; **no error** (no consequence). **Development view:** SS charged a dropped catchable liner. **GC status:** unrecordable.

### Play #2 — Boot, then throw away, batter to third

Ground ball booted by SS; recovery throw sails past first into dead territory... or live and batter takes third.

- **Events:** `BallInPlay{ground, ≈6}` → `FielderTouch{6, booted}` → `RunnerAdvance{batter, 0→1, error, ←boot}` → `FielderTouch{6, wild_throw}` → `RunnerAdvance{batter, 1→3, wild_throw, ←throw}`
- **Box:** E6 (fielding) + E6 (throwing), 0-for-1, no hit. Run scoring later by this runner: unearned. **If the scorer says she earned first** — leaving the 0→1 leg unattributed — the same physical record scores a single plus E6 throwing, with the advance to third on the error. The judgment is the link, not a flag (v0.56).

### Play #3 — Single, runner thrown out stretching, trail runner advances on the cutoff throw

Clean single to RF; batter tries for second, thrown out 9-6 tag; meanwhile R3 scored, and the *throw* let nothing else happen — variant: throw gets away, batter safe.

- **Events:** `BallInPlay{line, RF}` → `FielderTouch{9, fielded}` → `RunnerAdvance{R3, 3→4, batted_ball}` → `FielderTouch{6, received_throw}` → `FielderTouch{6, tag_applied}` → `RunnerOut{batter, at 2, tag, ←6}`
- **Box:** single, batter out 9-6, RBI. Hit and an out on the same play — a combination GC's templates fight.

### Play #4 — Dropped foul pop, at-bat continues

2-1 count, foul pop near the dugout, 3B camps under it and drops it.

- **Events:** `PitchThrown{outcome: foul}` → `BallInPlay{fair: false, popup}` → `FielderTouch{5, dropped}`
- **Box:** E5 charged (at-bat prolonged), count now 2-2, **same batter still hitting.** If she then homers, the run is unearned. GC: no clean way to charge this while continuing the at-bat.

### Play #5 — D3K, throw away, everybody moves

Two outs, R1. Strike three in the dirt, batter runs; catcher's throw to first is wild; batter safe at second, R1 to third.

- **Events:** `PitchThrown{swinging_strike}` → `RunnerAdvance{batter, 0→1, dropped_third_strike}` → `FielderTouch{2, wild_throw}` → `RunnerAdvance{batter, 1→2, wild_throw, ←throw}` → `RunnerAdvance{R1, 1→3, wild_throw, ←throw}`
- **Box:** K for the pitcher (yes, a strikeout with no out), E2, runners at 2nd/3rd. Pitcher's K/inning ledger and the earned-run reconstruction both handle it.

### Play #6 — Rundown with a dropped exchange

R1 picked off; 3-6-3-4, second baseman drops the last exchange, runner dives back safe.

- **Events:** `FielderTouch{3, wild?no—received}` sequence: `{3 fielded(pickoff throw received... modeled as received_throw)}` → `{6 received_throw}` → `{3 received_throw}` → `{4 missed_catch}` → `RunnerAdvance{R1, back to 1, error, ←4}` *(a from==to "advance" records surviving the rundown on the misplay)*
- **Box:** E4 only if the runner would otherwise have been out — OE flag carries it; pickoff attempt logged for the pitcher/catcher ledger either way.

*(Suite grows with every play Mark supplies; each entry ships as a rules-engine test fixture.)*

---

## 15. Field Entry UI — Drag, Throw, Modify

The interaction model keeps what GC got right — dragging the ball around the field *is* the natural grammar for a play — and fixes the part that's broken: there was never a place to say "and something else happened right here."

### 15.1 The Canvas (v0.43)

The play canvas shows the field with fielders at their positions. Entry order is fixed and load-bearing: **the trajectory comes first** — `ground` / `line` / `fly` / `popup` / `bunt`, where *Bunt* opens a second pair, *on the ground* (`bunt`) or *in the air* (`bunt_air`), because a bunt still has to say whether it can be caught (v0.58); when the outcome sheet already said Bunt, the field skips the five and asks only that pair — asked in a centered modal that opens with the surface (every popup on this surface is a centered dialog, sized to its content, in §23.7's language) — because the batted-ball type drives every later option: the what-happened popup's contents, the caught-vs-fielded readings, the fly-out inference. Until it's answered, any canvas touch just brings the question back.

**The batter runs on contact.** The surface opens with the batter-runner already walked up to first (the forced cascade applied — runners never pass each other), because a ball in play means she's running. Presumed movement **renders in motion — a third of the way up the line** — never parked on the next base: the canvas shows runners running, and the difference between "she's going there" and "she got there" stays visible until the scorer answers. **A runner nothing forced stands off her bag (v0.73)** — a sixth of the way toward the next base, short of running — so she and the base read as two things. Nothing is presumed for her: left alone, she commits where she stood. Mark, 2026-11-19: *"This clears up any confusion as far as base or runner if they are separate. On a force, we imply that they move up a base. With no force, we leave them where they are if the user doesn't move them."* A resolved runner stands on her base. The presumption resolves, never lingers: a **caught first touch** voids it — the unattributed walk-up comes off and the batter is out in the air, putout to the catch; an **out marked at the base a runner's last leg reached** absorbs that leg into the out (no phantom advance ever commits); and **a misplay raises the hit-vs-error question rather than answering it** (v0.56): the presumed reach stays unattributed until the scorer says how far the batter earned. She is asked in the one place she has not already answered — the SAFE popup when the batter is dragged past first, the force play's SAFE pill when a throw settles her at first, and the ✓ when nobody touched her at all. Only the reach is ever in question; every base beyond it was answered by its own popup when she was dragged there.

**The scorer names the error, and the answers are one chip per misplay she could charge it to** — *on the fielding error*, *on the throwing error* — rather than a single *on an error* the engine then attributes for her. This is the last guess in hit-vs-error, and it is not a guess that can be made well: *boot, recover, throw it away* and *field it clean, throw it away* put the batter on first off different mistakes, and a rule reading the **first** misplay charges the boot on the first play while a rule reading the **latest** charges the throw on a play where the boot is what beat her. The physical records are the same; only the scorer knows. So she says. The kind comes from §13.2's own mapping, which is what stops a chip naming one error while the box score charges another, and the fielder is named only when two of a kind would read alike.

**With one misplay on the play, the breakdown sits on the SAFE dialog itself (v0.64).** Dragged to second, the batter is offered *Double · Single and an error · 2 base error*; at third, *Triple · Double and an error · Single, 2 base error · 3 base error*. Mark, 2026-11-12: *"I need Single + error and don't have it"*. Until v0.64 the split was one dialog deeper, behind an *On the fielding error* chip that read as *reached on error*, in exactly the play where the answer is most common. **One possible split is not a question**: settled on first and sent one base on the error, she can only have a single and an error, so it is applied without asking. **With two or more misplays the breakdown is its own dialog**, opened by naming the error, because the split is then per error and every split for every misplay in one row would be a menu rather than an answer. It is asked whether or not the reach is still open, since dividing the bases is a question either way, and it stops at the base she is already standing on: once she has been credited the single, *she earned none of it* is an answer contradicting one she has given. It is also the **batter's** question alone — it divides bases between a hit and an error, and a runner already aboard has no hit to divide, so her advance links whole. Where **two** misplays are in play, earning nothing says nothing about the reach, since first may well have come from the other one; the chip reads *none of it earned* and the ✓ asks who put her on. That is play #2 exactly: the boot gave first, the throw gave second and third, and the play reads as two errors rather than one of three bases. Claiming the reach automatically was wrong in both directions. It destroyed the clean single that a later boot only added to, and it could not be taken back, because the chain offered re-attribution to another touch but no way to *clear* a link — and on a one-touch play there was nothing else to point at.

**The ball's location, two ways — drawn or implied:**

- **Draw the path (two taps):** first tap = where the ball first hit ground, wall, or glove (`landing`, the spray-chart point); second tap = where it ended up (`endedAt`). The path renders as an accent streak with live distances ("128 ft → 152 ft"). Routine balls skip the second tap — the next action simply proceeds and `endedAt` stays absent; a later open-field tap adjusts the streak's end. A landing on the fence spline auto-suggests `offWall`.
- **Fielder's choice is the batter's answer alone (v0.56).** Mark: it is how the batter reaches first when the defense elects to throw somewhere other than first, so it is never an answer about a runner already aboard — and at the plate it was nonsense. It comes off the SAFE menu entirely and lives on the batter's reach question, where **an out on a runner the batter's contact pushed decides it without asking**: a runner retired at the base she started from, or one beyond it, *is* the defense choosing her over the batter. Two bases is a different play — first to third on a ball through the infield is a runner going on her own, and the batter standing on first got there on the hit — so that one is asked. Wherever **anybody threw**, *fielder's choice* joins *single* as an offered answer — any throw, not one demonstrably taken away from first. Where the throw was going is not recorded, and marking a throw wild deletes the reception that used to imply it, so keying on that made the answer set depend on whether a different answer had eaten its own evidence: bases loaded, grounder to short, throw home and away, and the menu offered *single* alone. The test is the scorer's in any case — a single if there was no play to be made, a fielder's choice if they could have retired somebody elsewhere — which is a judgment rather than something the record settles.

- **The reach question runs on every play and usually costs nothing (v0.56).** It asks whenever the batter is still standing on her walk-up and was not retired, and it collapses when only one answer is possible — a clean single applies itself. The scorer is asked exactly when the record leaves the answer open: a misplay to charge, a throw that could have gone bad, a defensive play elsewhere.

- **Every way of settling a runner asks the same question (v0.56).** The force play's pill, a drag to a new base, and a drop on the base she is already standing on are three gestures for one event, and the last two were silent. The third is not an edge case: the walk-up already displays every forced runner at her next base, so dropping her where she stands *is* the ordinary gesture. Settling the batter that way also nulled her presumed reach, leaving the ✓ nothing to ask, so a whole play could commit without a single question. Answering SAFE settles *why* she is safe, not only that she is.

- **A runner's plain answer is *on the play* (v0.56).** She was offered *on the hit* and *on the throw*, which are the same answer for her: linking her leg to a clean throw changes no ruling, because the enabler only caps **hit rank**, and hit rank is the batter's affair. *On the throw* stays on the batter's menu, where it is the difference between a double and a single plus an advance. Two of its answers **write** the misplay they name rather than pointing at one that exists: *the throw was wild* retypes the thrower and takes the reception off (nobody receives a wild throw), *dropped the throw* retypes the reception, and both link her advance to what they wrote — §13.2's pair, the shape §15.6's passed-ball chip already uses. Without them a clean chain had no way to say a throw went bad, since the error answers only offer misplays already recorded.

- **Play the fielder (drag + popup):** drag the fielder to where she made the play — wherever she is dropped is where the ball went. Her release point becomes the assumed `landing` (when no path was drawn) *and* the touch's own `location` (§4.2); she renders at that spot for the rest of the play (render-only — per-play repositioning is not §16.4 alignment data). A **what-happened popup** then disambiguates, options driven by where the ball was (v0.64): in the air — *Caught / Missed catch / Misplayed / Fielded*; on the ground — *Fielded / Bobbled / Booted / Missed / Deflected*, where **deflected** is the ball that hit her and caromed away with no play to be made: a physical fact §13.2 never charges, and the ball stays loose. **Deflected is infield-only (v0.56)** — Mark: *"outfielders can't deflect, they can only miss"*; a ball off an outfielder is a play she did not make, not a carom another fielder is standing there to take. And it is *fielded*, not "picked up", wherever the ball is still a batted ball: you field a batted ball and pick up a **loose** one, which is why §15.6's between-pitch popup keeps the other word.

**What separates the two misplays in the air is whether the ball had landed (v0.64).** *Missed catch* (`dropped`) is a ball she should have caught and did not; whether it touched her glove does not matter — Mark: *"if you miss a flyball or popup you should catch, rather it hit your glove or not is immaterial."* *Misplayed* (`booted`) is a ball that fell in and that she then failed to field. That is physics the scorer saw, and it is the same fact that usually separates *reached on error* from *single and an error*. An air ball keeps this short menu after it lands — *Fielded* or *Misplayed*. **A ground ball keeps the finer split**, because there it is real: *"missing a ball is different than bobbling it and both are candidates for errors, but not necessarily so for either."* Every misplay is a *candidate*: the batter's reach asks hit or error at the ✓, and an extra base is charged only when the scorer links it **On an error**. Labels carry no "it".

**A boot or a drop leaves the ball at her feet (v0.56)**, so she is shown holding it and the next fielder tapped is receiving a throw. Mark: *"when we boot a ball, we don't pick it up"* — the scorer should not have to say she did, so the recovery touch is **minted** at the moment a throw proves she had it, exactly as §15.6 already mints one for the seeded catcher. The committed chain is unchanged; one dialog disappears. `missed_catch` and `wild_throw` are not treated this way: there the ball is genuinely past somebody.

**Except Misplayed (v0.64).** A ball misplayed after it fell in from the air — `booted` on an airborne trajectory — leaves the ball **loose**, not at her feet. In the outfield it has usually gone past her, and guessing she held it turned the CF coming over into a throw from the RF that nobody made, with nothing on screen to say so (Mark, 2026-11-13). Between two wrong guesses, this one fails loudly: the next fielder dragged gets a popup asking what she did, and an outfielder who did recover it gets a **tap**, which answers *Fielded* where the ball lies (a re-drag would move her misplay instead). A grounder's boot and a missed catch keep the ball at her feet, where the misplayer is the one who usually throws it.

**Possession is Diamond's belief, and one tap corrects it.** Tapping the fielder shown holding the ball says she does not have it; the ball goes loose and the next fielder tapped is making a play on it. That is how a boot caroming to somebody else is entered, and it is the same gesture §15.6 always had for the seeded catcher — before v0.56 it cleared only that seed, so it silently did nothing whenever possession had been inferred from a touch. **Except a throw she caught (v0.72).** A caught throw cannot carom away, so a tap on its receiver is about how the throw arrived: it opens her node's menu (§15.3) — *Dropped*, *Missed catch*, *The throw was wild*, *Short hop*, *High*, *Wide* — and the ball stays with her. The answer is what moves it: *Dropped* leaves it at her feet like a boot, *Missed catch* and *The throw was wild* make it loose. Mark, 2026-11-19: after a throw, tapping the receiver *"would like to open the menu that lets us say the throw was bad or it was dropped… then from there, we can possibly infer that it's loose."* A fielder who fielded the ball herself still gives it up on a tap — her menu would only retype her own touch, which her node already does. **Missed records a touch (v0.64).** Until v0.64 *Missed it* recorded nothing — she never touched the ball, so officially nothing happened — and that made a ball through her legs, or a fly she should have had, impossible to charge: the scorer could see the error and the record had nowhere to put it. On a ground ball it is now `missed_catch`; in the air it is *Missed catch*. Only a loose **pitch** between pitches still has a *Missed* that records nothing (§15.6). A **tap** on a fielder is the zero-distance drag: she played it where she stands.

**The rest of the play:**

- **Who has the ball is drawn three ways at once, none of them motion (v0.60).** The holder's token fills with the accent, gains a heavy ink ring and grows one size — a step of about a fifth over the other fielders' tokens, at whatever size the surface draws them (v0.62; 14A shows it as 64 against 54), with the ball seated in its rim and an ink *HAS BALL* tag beneath it. On the field that fill belongs to the holder alone: fielders who are merely in the play are filled only in the chain strip (§15.2). A **loose** ball is a different object, not a weaker one: the ball in a dashed ground ring with a dashed *LOOSE* tag, the token beside it left neutral and its label kept clear. When the ball lies at a fielder's feet it sits over her token's lower edge, so *the ball is here* and *she has it* stay distinct even at zero separation, which is where they were confused. Solid against dashed and filled against neutral are differences of value, not hue, so they survive glare and grayscale. A reserved possession hue was rejected, since it would be a second accent. So was a pulse: the idle field is up between every pitch, and continuous animation is a battery cost a weekend tournament cannot carry.
- **A throw is one tap.** While the ball is held, tapping any other fielder throws to her — `received_throw` at her spot; dragging her instead places the reception where she's dropped. After a drop, a boot, or a throw away the ball is *loose*: the next fielder interaction is a play on the ball (the what-happened popup), never a reception. The ball's whole route — off the bat, then touch to touch — draws as dashed accent segments, so every tap visibly moves the ball from one spot to the next. **A throw arriving at a base with a runner provisionally heading there pops the SAFE/OUT pair at that bag** — the force play is the question, asked where it happened; one tap resolves it (OUT absorbs the walk-up into the putout; SAFE stands, and §15.4.2's prompt takes it from there if the throw beat her). **So does a runner standing on the base before it (v0.73)**, forced or not: a grounder to short with a runner on second, thrown to third, asks about her without her being moved first. Nothing moved her, so each pill is the drag to that base and asks what the drag asks — SAFE records her leg and its reason, OUT its *how*, a lone answer applied and a between-pitch ruling asked (v0.69). **A tag is the holder and the runner, one dropped on the other (v0.74).** Drag the fielder with the ball over a runner off her bag — running, or leading — or drag that runner onto her, and whichever is under the finger becomes the OUT pill; letting go records the out, the putout hers, at the base the runner was heading to or the bag she was leading off. Over a runner the runner owns the gesture, ahead of any base's pills. Held two seconds, the pill hides without a word, and the release just puts the fielder there (Mark, 2026-11-19), or drops the runner as an ordinary drag. A runner standing on a bag is no target: she is there because the scorer put her there. The pair never appears from a runner tap alone: runner-resolution targets require an actual drag, or a throw that puts the question. **Either order is the same play** (v0.66). A force, an appeal, a caught stealing or a pickoff (v0.68) is made by whoever has the ball *at the base*. Marking the out before the throw credits the fielder still holding it. If she is away from the bag (more than 15 feet, the radius the force prompt uses), the putout is open. The next throw caught at that base takes it, and the out moves to just after the catch, so a 5-4 entered out-first reads 5-4, not 5 unassisted. An open putout nobody claims stays with the holder: the SS who fields it and runs to the bag herself made it alone. **Between pitches the catcher holds the ball by seed, with no touch to credit** (v0.68), so a caught stealing or pickoff marked before the throw has no putout at all until the catch at the bag claims it; the throw that proves she had the ball also mints her pickup, and the claim looks past it. A bare tag on a batted ball is never reopened, because the tag says who applied it.
- **Drag a runner** toward a base and two targets appear at that base — **SAFE** and **OUT** (the GameChanger interaction, kept because it was right); release on one, and a classified popup says what happened. The pair **stacks** — SAFE on top, OUT beneath — so two targets never sit side by side under one thumb: just off the bag in foul ground beside first and third, straddling the bag at second (safe toward the outfield) and at home (safe toward the mound, out behind the plate). Whichever pill the runner is over **lights up** as she is dragged onto it, and it is the same one the release resolves to — the answer is nearest-wins, so the midline between the two is the boundary and the canvas never shows one call while committing another. The vocabularies are disjoint by rule: a runner can only be *safe* on obstruction and only *out* on interference, so **SAFE** offers only what could actually have moved her: *the hit itself* (Single/Double/Triple/Home run for the batter — the only option that raises hit rank — "On the hit" for runners, or **"Tagged up"** once the ball has been caught, since nothing was hit anywhere she could run on) / *On the throw*, offered only when somebody actually threw / *On an error*, only when a misplay exists to link / *Fielder's choice*, gone once the batter is out in the air. **When exactly one answer is possible the surface does not ask** — a runner tagging home on a routine fly costs the gesture that moved her and nothing more. Meanwhile **OUT** likewise offers only the outs that were physically possible, likeliest first — a **force** needs the runner headed for the very next base *and* the chain of occupied bases behind her (a runner from second with first empty is forced nowhere: thrown out at home, she was tagged), a **catch removes every force** since nobody is compelled to advance once the batter is out in the air, **fly out** is the batter's alone, and **Didn't tag up** (§4.3's `appeal`, putout to whoever holds the ball at the bag) is a runner's alone and only against a catch — plus *Interference* (⚖ + `how: interference`). **One possible out is applied without asking, as on SAFE (v0.71):** a batter tagged going into third on a ball that fell in could be out no other way. **At three outs the OUT half of every pill goes away** (§4.4): the fold flags `halfEnded` and the surface stops offering outs, so a fourth can't be recorded — which is also why the appeal disappears with two away, since the catch itself was the third out. The base itself reads as safe, and releasing a runner on the base she already occupies is an affirmation rather than a move: she settles there, with no `from == to` leg minted (§4.3 reserves that shape for surviving a rundown). Automatic movement — the walk-up, cascade pushes — never asks.
- Runner advance arrows still re-attribute from the chain (§13.4) when the popup's answer needs correcting.

### 15.2 The Play Chain Strip

As the sequence builds, a horizontal strip above the canvas renders it as steps, with runner consequences hanging beneath the step that caused them. This strip is the play's visible event log — and every step is a live control.

**Every part of the strip is a button that says what happened (v0.77).** Mark, 2026-11-24: *"the text is really small. it's kind of weird and unclear what it does. you can't even tell that these events are clickable."* So:

- **A step reads as a fielder and a verb**, *1 · SS · booted*, at body size or larger on a raised button at least 64 px tall, with a chevron saying it opens. A misplay fills the step with Rosin (§23.2); a clean step is outlined. The ball leads the strip as its own step, *Grounder · to short*.
- **A runner consequence reads in words**, *Jones safe at 1st*, *Ortiz to 3rd*, on a row under the step it hangs from. A run's row carries its rulings, *Simmons scored · unearned · no RBI* (§13.5). No arrows, no ⌂, no code: a symbol the scorer has to translate is a symbol she can misread, and ⚾ and ⌂ were not in the bundled fonts.
- **The strip scrolls sideways** when a play outgrows it, and keeps the newest step in view.
- **The sentence form is tabled.** Board 16B read the play back as the play log's sentences, with tappable words. It was not chosen, because the words are small targets that move as the text reflows, and the sentences speak in rulings (*fielding error*) where the scorer records physics (*booted*). It is not ruled out either: Mark wants to use the strip without it first. The sentences stay where §15.5 already puts them, above the ✓.

### 15.3 The Step's Menu — "something else happened here"

**Tapping a step opens its menu (v0.77)**, a §23.7 dialog scoped to what makes sense *at that point in the sequence*, with what is recorded now already selected. Until v0.77 every node carried a small dashed **"+" chip** beside it, and the chips were the only thing on the strip that looked like it did anything, at the smallest type on the screen. They are gone: the step itself is the control, and the rarer options sit in its menu under a section label rather than behind a second tap. The menus offer:

- **On a touch node:** the misplay set — `dropped`, `booted`, `bobbled`, `wild_throw` (converts the following drag's meaning), `missed_catch`, `tag_missed`. A **receiving** node also offers *"the throw was wild"*, which retypes the **thrower** — the throw arrives badly, so the finger goes to the node that just appeared, while the charge belongs to whoever authored it — and **takes the reception off (v0.56)**: nobody receives a wild throw, and leaving the node committed a `received_throw` by a fielder who never touched the ball. A throw she *did* catch after a scramble is a `received_throw` with arrival quality `wide`, which the same sheet records. On a **receiving** node (`received_throw` and friends), the same chip also offers throw-arrival quality: `short hop` / `high` / `wide` — one tap, recorded as `receivedQuality`, zero effect on official scoring. Selecting a misplay recolors the node (misplays render amber; non-clean arrivals render with a subtle underline, not amber — they're information, not fault); a misplay that left the batter's reach unresolved raises §13.2's question — which error, and how much she earned — wherever she is next settled, at the ✓ if nowhere else.
- **On a runner consequence (v0.43):** the `RuleCall` set — obstruction, interference variants, ground rule, dead-ball award. These are baserunning facts, so they live on the runner-consequence chips' menus — never on a standing button, and **never among the first-pass SAFE/OUT answers either**: a call this rare offered on every play is noise, so it is found where it is looked for. Selecting one inserts a call node (rendered ⚖) into the chain just before that consequence, links it (an advance re-attributes to the call; an out's `how` becomes `interference`), and asks which fielder it was against, since obstruction is charged to her (§13.2).
- **On the ball's landing node:** infield fly, fair/foul dispute → `umpire_reversal`, spectator interference.

- **On a run's row:** earned and RBI (§13.5).

One mechanic, uniformly placed, covering errors *and* the weird stuff — no modes, no menu maze. The common case costs zero extra taps; the exceptional case costs exactly one tap plus one selection, at the exact spot in the play where it happened.

### 15.4 When the Misplay Gets Entered — Three Moments

1. **In the moment:** tap the chip mid-sequence as described. Fastest when the scorer saw it clearly.
2. **Prompted:** Diamond notices when the physics genuinely don't add up and asks — as a single dismissible chip suggestion, never a blocking dialog. The bar is *contradiction*, not suspicion. **The first-base variant is withdrawn in v0.43**: "the throw arrived and she's safe" is not a contradiction, it is an infield single, and Diamond has no timing model that can tell one from the other — asking would mean guessing at a misplay on every bang-bang play, and worse, asking it against the batter-runner's *presumed* advance (§15.1's walk-up), which is not a ruling the scorer ever made. A misplay stays one tap away on the node that took the throw. Chain ends at a fielder with no out and no advance-attribution → "bobble?" remains the shape of a real prompt: there, the record is genuinely incomplete.

**v0.56 keeps the withdrawal and drops its consolation.** v0.43 answered the first-base case with *"a misplay stays one tap away on the node that took the throw"*, and in the field that tap was not found: the SAFE pill settled the runner silently, so a throw that went bad could only be said from the chain strip, and a scorer who did not know to go there got an earned run and no error with nothing on screen to say a question had gone unasked (Mark, 2026-09-04, bases loaded, throw home). So **the SAFE answer now carries the vocabulary** — *the throw was wild*, *dropped the throw* — offered wherever the scorer settles a runner, on the pill as on the drag. Diamond still volunteers nothing: the routine answer leads, and offering an answer is not guessing at one. What is withdrawn is the *prompt*, not the words.

**v0.56 draws the line precisely.** Diamond still never asks *whether* there was a misplay — that is the withdrawn first-base variant, and it would be guessing. It does ask what a misplay **the scorer already entered** cost, which is not suspicion but an unanswered question about evidence she put on the chain herself. That one blocks at the ✓ rather than suggesting, because committing it unanswered would guess in exactly the way §11.2 forbids.
3. **Post-hoc:** every committed play stays editable from the play summary strip (and the audit view). Long-press → the same canvas + chain reopens. This is where hit-vs-error judgments get revised between innings or after the game — by re-attributing the advance, not by flipping a flag (v0.56) — emitting correction events (§6) with full provenance.

The design bet: moments 2 and 3 carry most of the load. **v0.56 moves hit-vs-error off that bet**: it is asked once, at entry, where the scorer already holds the opinion, and moment 3 revises it rather than settling it for the first time. In-game, the scorer's job is drags and taps that mirror what her eyes saw; adjudication is deferrable by construction, because the physical record is complete without it.

### 15.5 Commit & Undo

Nothing enters the event stream until the play is committed (tap the ✓ when the chain matches reality, or auto-commit when the next pitch's call screen is invoked with a consistent base/out state).

**The field carries its own controls, and every one says what it does (v0.60).** Tooltips do not appear on touch, so a bare ↺ beside a bare ✕ cannot be told apart before it is pressed — v0.54 moved that pair into the top bar and left it bare, and the scorer still could not find the restart that already existed. The top bar belongs to the **game**; a bar along the bottom of the field belongs to **this play**, and it holds four labeled controls in two groups. The two that throw work away sit at the left, as far from the ✓ as the bar allows; the two that move the play forward sit under the thumb:

- **Leave field** is labeled with where it goes — *Back to pitch 4's result*. It voids the `in_play` pitch (§6) and reopens that pitch's outcome step with its call and location still entered, so the scorer chooses the result again; a wrong *In play*, or a wrong *Bunt* on the outcome sheet, is corrected here. Nothing is left half-recorded, and nothing the scorer entered before the result is lost. With anything on the chain it asks once first — *Keep this play* / *Discard play* — and the question says what is kept as well as what is lost; with an empty chain it goes straight back.
- **Start play over** clears the chain and every runner move and brings the trajectory question back to the front. The field stays up. It means "I got this play wrong, let me redo it."
- **Back one** steps back a single entry and names the one it will remove — *SS catch*. It works on snapshots of the immutable draft, so there is no inverse operation per action. It stops at the trajectory question: leaving the field is Leave field's job, never the end of a run of Back ones. **Back one only goes backward (v0.70).** Removing a part from the chain strip takes it out of the saved steps too, so Back one never puts back what was just removed. Mark: after taking off the most recent part, the next option should be the part before it, not a redo. A step that only added the removed part is no step at all and drops out.
- **Commit play ✓**, with the result in words above it, *SCORES AS b1 singled to right-center. On a fielding error by the RF, b1 advanced to second.*, so the scorer reads what she is about to save (v0.65). It is the play log's own sentence for the uncommitted play, not a second grammar, so it says only what happened: runners who stayed put get no clause. It is hidden until the play can be committed, and its space is kept. **When the play leaves a question open, the ✓ opens one review card (v0.77)** instead of asking in a row of dialogs: the play's sentences, then every open question together — §13.2's reach question, the sacrifice (§13.6), and the RBI on a run that scored on obstruction (§13.7, v0.78) — with nothing selected, since each is a ruling she makes, and *Back to the field*. **It confirms only when it has a run on it**: then *Commit play* sits beside *Back to the field* and appears once every question is answered, because the run's rulings are something more to decide. Without a run, the answer that closes the last question commits — a confirmation there would ask her to approve what she just said, and the play is undoable either way (Mark, 2026-12-02, *"we don't want to have to confirm a simple groundout to SS"*). Each run's earned and RBI rulings appear on the card when it opens, since they are on the same play, but **they never open it**: Mark, 2026-11-25, *"correct on when 16D appears"*. A play with nothing open commits on the ✓, as before.

Only Leave field is always there. The other three appear when they can act (v0.63, §23.1): Start play over and Back one once there is a step to take back, Commit play once the play can be committed. Each keeps its space while hidden, so the bar never rearranges under the scorer's thumb.

**The game's undo is off while a play is open.** It is not on screen there (v0.63, §23.1); v0.60 left it grayed with *off while a play is open* beneath it. Before v0.54 the top-bar undo silently reached past the surface, voiding the pitch underneath and leaving the draft anchored to an event that no longer existed. Making it do what Leave field does would give two buttons one meaning, which is the "which undo am I pressing?" problem again. Hiding it matches §11.3, where an undo that cannot act leaves the screen rather than declining silently.

**The undo names what it would take back, in scorebook words (v0.63).** Not the pitch's number — *what happened*: a committed play by what official scoring says it scored as (*UNDO SINGLE*, *UNDO FC*, *UNDO E6*, *UNDO GROUNDOUT*, *UNDO DP*, *UNDO SAC FLY*), a pitch by its outcome (*UNDO BALL*, *UNDO STRIKE*, *UNDO FOUL*) or by the way it ended the plate appearance (*UNDO WALK*, *UNDO K*), and a between-pitch entry by its reason, with wild pitch and passed ball abbreviated (*UNDO WP*, *UNDO PB*, *UNDO STEAL*). The words come from §13's projection rather than from the events, so the button and the play log can never disagree about what a play was.

**Undoing a play hands it back to edit (v0.63)**, the way undoing a pitch hands back its call and location (§11.3). *UNDO SINGLE* voids the play and reopens the field on the same pitch with the play as the scorer entered it — every touch, throw and runner — so she corrects it and commits again rather than re-entering it; a between-pitch entry (*UNDO STEAL*) comes back the same way. The entered copy is kept beside the stream at commit, an editing aid and never something a projection reads. Without one — a play committed before this existed — a batted ball still reopens, empty, on its pitch, because an `in_play` pitch with no play on it is not a state to leave the scorer in. Leave field on a reopened play removes **its own** pitch together with any §6 correction to it, not the last action: once a play can be reopened, the last action may be a location backfilled onto that very pitch, and undoing only that would strand the pitch.

A between-pitch entry (§15.6) has no result to return to, and nothing in it has to be concretely entered the way a batted ball does, so there **Leave field means done (v0.63)**: with nothing entered it closes the field; with a finished entry it keeps it — labeled *Back to the call · keeps the steal* — and returns to the call; with an entry too unfinished to commit it asks, *Finish it* / *Discard it*, rather than committing half of it or throwing it away. Mark: *"if you enter a steal and then say leave field, doesn't that assume you wanted the steal entered?"* Start play over clears what was entered. Commit emits the whole event sequence atomically — `BallInPlay`, touches, calls, runner events — so undo (§6) of a play voids it as a unit, and a half-entered play never corrupts game state on a crash or a dead battery: uncommitted canvas state is journaled locally and restored on relaunch.

### 15.6 The Idle Field — Between-Pitch Runner Events (v0.42)

The field canvas is not only a batted-ball surface. A field affordance on the call screen (and every idle loop surface) opens the same canvas with **no ball in play**: defense at their current spots, runners at their bases, count HUD still up. Two jobs live here:

- **Seeing the field.** The coach can look at the defense and the base state any time. Alignment drag (§16.4) will land on exactly this surface when it ships (M2); until then fielders render at profile-scaled standard spots.
- **Between-pitch runner events.** Drag a runner to a base → `RunnerAdvance`, and the SAFE dialog asks why: `stolen_base`, `wild_pitch`, `passed_ball`, `defensive_indifference`, plus `on an error` when a misplay is there to point at. Drag a runner to the out affordance at a base → `RunnerOut`, and the OUT dialog asks how: `caught_stealing`, `picked_off`, `left_early`, `look_back_rule`. **Nothing is pre-selected and nothing is recorded until she answers** (v0.69). Each answer credits a different player — a steal the runner, a wild pitch the pitcher, a passed ball the catcher, and a run scored on a passed ball is unearned — and in youth ball the steal is not dominant enough to default. A default that is usually right is silently wrong the rest of the time; a question costs one tap. **There is no bare tag** (v0.67): between pitches a tag is *how* she was caught stealing or picked off, not a third way out. Dropping a runner back on the base she occupies records nothing between pitches, since she never moved. **This is a play draft with a different anchor (v0.45)** — a play hangs its chain off the `BallInPlay` it mints, a between-pitch entry hangs it off the pitch that already exists — so the chain strip, every §15.3 chip, and §15.5's ✓ all apply here unchanged. That is the point: a caught stealing where a missed tag makes the runner safe is entered exactly the way a batted ball with an error on it is, and official scoring reads one shape rather than two. The catcher holds the ball by seed (true after every pitch); tapping her says the pitch got past her, and the next fielder is then making a play on a loose ball rather than receiving a throw (§15.1).

Two consistency rules carry over from the rest of the spec:

- **The Safe pair (§13.2, §11.3):** `passed_ball` is physics, never a ruling — the chip emits `FielderTouch{2, missed_catch}` anchored to the most recent pitch plus the advance linked via `enabledByTouchId`; `wild_pitch` is the advance alone. A second runner advancing in the same between-pitch window on the same passed ball links to the already-emitted touch — one PB, one touch, N advances.
- **Undo (§11.3):** each between-pitch entry — the PB pair included — is one scorer action: a single tap voids it whole, and it never rides along with the preceding pitch's undo unit.

A steal noticed late ("we missed the stolen base two pitches ago") is not this surface's job — that's §6's insert with `effectiveAfter`, from the stream view.

---

## 16. Field Profiles & Defensive Alignment

### 16.1 The Profile & the Defaults Hierarchy

```typescript
interface FieldProfile {
  id: string;
  label: string;                  // "Seymour Smith Field 3", "12U Default"
  source: 'builtin' | 'team' | 'game';
  fence: {                        // feet, the five poles of the fence model
    lfLine: number;               // left-field foul pole      (θ = −45°)
    lfGap: number;                // left-center gap           (θ = −22.5°)
    cf: number;                   // dead center               (θ = 0°)
    rfGap: number;                // right-center gap          (θ = +22.5°)
    rfLine: number;               // right-field foul pole     (θ = +45°)
  };
  basePath: number;               // 60 / 65 / 70 / 90 ft
  pitchingDistance: number;       // 35 / 40 / 43 / 46 / 50 / 60.5 ft
  backstop?: number;              // ft behind the plate; affects foul-territory render
}
```

Resolution order at `GameStart`: **per-game override → team profile pick → builtin(sport, age group)**. Teams keep a **profile library, not a single default**: multiple named profiles ("Our 12U field", "Playing up — 14U", "Seymour Smith Field 3"), one marked default, all one tap at game creation. This is for the extremely common playing-up dynamic — same roster, different pitching distance and base paths depending on the tournament — and *every* dimension is per-profile: the five fence poles, `basePath`, `pitchingDistance`, backstop. A coach at an unfamiliar park adjusts the numbers once, names it, and it's in the library forever.

**Builtin presets** — draft values, to be finalized with real sanctioning-body specs before ship (⚠ verify):

| Preset | Fence (line/gap/CF) | Base path | Pitching |
| --- | --- | --- | --- |
| Fastpitch 10U | 180 / 190 / 200 | 60 | 35 |
| Fastpitch 12U | 190 / 200 / 210 | 60 | 40 |
| Fastpitch 14U+ / HS | 200 / 210 / 220 | 60 | 43 |

(Symmetric defaults; real parks aren't, which is exactly why the five numbers are editable.)

### 16.2 The Fence Model

The fence is a smooth curve interpolated through the five points (monotone cubic spline over θ ∈ [−45°, +45°] → r). This gives `fenceDistanceAt(θ)` for any bearing — used for rendering the outfield wall, deriving `fenceRelativeDepth` (§3.2), classifying wall-ball/over-the-fence taps, and drawing an honest warning track. Five points is enough to capture the classic asymmetric park; a v2 `customVertices` escape hatch is reserved in the schema for the truly weird ones.

### 16.3 Rendering & Entry Scale

The field canvas renders **to scale from the profile**: the infield diamond from `basePath`, the circle/mound from `pitchingDistance`, the fence from the spline. Consequences:

- A batted-ball tap is a real coordinate in feet — Diamond shows the distance live during the tap ("214 ft") so the scorer can sanity-check against what they saw.
- Ball-flight sanity: the canvas *knows* where the fence is on this field today, so it asks — once, plainly, Yes or No (v0.43). A fair landing tapped **beyond the fence** asks **"Home run?"**; a ball that landed in the park and whose end point is tapped **beyond the fence** asks **"Ground rule double?"** — the bounced-over ball, which is the only shape a ground-rule double has. Yes awards the bases: four apiece for a home run (the batter's own leg derives `home_run`, every run an RBI, §13), two apiece for the ground-rule double (the batter's reach deriving `double`). The award replaces whatever runner movement the draft held and supersedes the opening walk-up entirely — nothing is provisional afterward — while `offWall` comes off (a ball that went over never hit the wall) and touches survive, since a fielder can play it at the fence and still watch it go. **No proceeds as an ordinary play**, landing and all. The render margin past the fence is sized to make that band a real tap target.
- The same swing shows up honestly across parks: absolute feet on the per-game view, fence-relative depth on aggregated spray charts.

### 16.4 Pre-Pitch Defensive Alignment

`DefensiveAlignmentSet` records each fielder's starting coordinate (`position → FieldCoord`). **Sticky semantics:** emitted when alignment changes, not per pitch — every `PitchThrown` implicitly inherits the current alignment via projection join, so the event stream stays lean while every pitch still knows where the defense stood.

- **Entry:** on the field canvas, drag fielders from their standard spots (profile-scaled defaults per position). Team-defined **alignment presets** — "slapper defense," "bunt corners in," "no-doubles" — apply with one tap and can be tweaked after applying. Preset library lives at the team level.
- **Capture-toggle gated** (§12.4: `defensiveAlignment: boolean`) — like pitch locations, this is depth you turn on when you have the bandwidth, most naturally when charting your own defense or scouting a specific opponent.
- **The analytics payoff, in ascending order of ambition:** (1) spray charts overlaid with where the defense actually stood — "the gap shot was a positioning miss, not a range miss"; (2) fielder range read directly: landing coordinate minus starting coordinate on balls in their sector; (3) opponent alignment scouting — record *their* alignment against *your* hitters, and the scouting report can say "they play their corners deep on Emma; bunt."

---

## 17. Stats & The Filter Model

### 17.1 The Architectural Free Lunch

Every stat in Diamond is a **pure function over a set of events**. That single fact makes filtering a solved problem before it starts: a filter is just the selection of which events feed the fold. GC's filters are limited because their stats are precomputed rows keyed by game; when the row doesn't exist for your question, the answer doesn't either. Diamond's answer to "OBP over the last three weekends, vs. left-handed pitching, with runners on" is the same code path as season AVG — a different event selection, the same fold.

```
stat(filterSelect(allEvents)) → number
```

### 17.2 Filter Dimensions

**Scope filters** (select games):

- **Game(s)** — multi-select
- **Date range** — any start/end; presets: last 7/30 days, this month, custom
- **Tournament/Event** — games carry an optional `tournamentId`; coaches think in tournaments, and "how did we hit at state?" should be one tap, not a date-picker exercise
- **Season** — team-defined date-range container with a name
- **Opponent**, **home/away**
- **Game type** — from a team-configurable taxonomy seeded with: league, tournament, exhibition/friendly, scrimmage, showcase (regional vocabularies differ; teams add their own). Each type carries a `countsTowardStats` default (scrimmage: off) — overridable per game, and every stat view can toggle excluded types back in.
- **Tags** — freeform, multiple per game ("bracket play", "vs. lefty starter", "rain-shortened"). Filterable individually or in combination; tag vocabulary auto-completes from the team's history.

**Split filters** (select events within games — the Diamond-only tier):

- vs. batter/pitcher handedness · by count state (ahead/behind/even/2-strike/3-ball) · by pitch type · runners on / RISP / bases empty · by inning · times-through-the-order · by call zone · by batter action (showed bunt / slap / etc.)

**Saved filters:** any combination is nameable and pinnable ("Fall vs. Elite teams", "2-strike ABs"). A saved filter + a stat view is a bookmark — the coach's dashboard is just pinned bookmarks.

### 17.3 The Catalog

**Tier 1 — table stakes (GC parity, correctly computed):**

| Domain | Stats |
| --- | --- |
| Batting | G, PA, AB, H, 2B, 3B, HR, R, RBI, BB, HBP, K, SB, CS, SAC, SF, AVG, OBP, SLG, OPS |
| Pitching | G, GS, IP, BF, H, R, **ER (per §13.3 — actually right)**, BB, HBP, K, W/L/SV, ERA, WHIP, K/BB, pitch count, pitches/inning |
| Fielding | PO, A, E, FPCT, DP |
| Catching | SB allowed, CS, CS%, PB |

**The box score (v0.79)** is a projection over the official-scoring projection (§13), never beside it: every number counts something §13 already decided — a hit is a batter outcome it called a hit, a run is a scored run — so the box can never disagree with the play log or a run's row. What it adds is only *which half* each belongs to, from where the event sits in the stream.
- **Each half's line: R / H / E / LOB.** E is the errors charged while the half was played, which are the fielding team's, as a box line reads. LOB is the runners on base when the half ended; while the half is still being played it is who is on now, and the line says it is not complete.
- **Each batter's line:** PA, AB, R, H, RBI, BB, HBP, K, SAC, SF. **Plate appearances and at-bats are separate totals**, since AVG divides by one and OBP by a sum the other is only part of. Only completed plate appearances count. A third strike she reached first on is still a strikeout.
- Where it renders is a design question (the half-inning card, Turn 17); the projection comes first.

**On-base percentage (v0.78)** is **(H + BB + HBP) / (AB + BB + HBP + SF)**. A sacrifice bunt counts in neither part, and neither does a reach on catcher's interference or obstruction: each is a plate appearance but not an at-bat, and it neither raises nor lowers OBP (Mark, 2026-12-09). Nothing computes OBP yet; this is the definition that work starts from.

Softball rendering nuances via `RuleSet`: 7-inning ERA normalization, tie games, run-rule finals annotated.

**Tier 2 — pitch-level (impossible without Diamond's data):**

| Domain | Stats |
| --- | --- |
| Plate discipline | swing %, chase % (swings out of zone), whiff %, contact %, first-pitch swing %, pitches/PA |
| Batted ball | GB/LD/FB/PU %, hard-hit % (contactQuality), avg distance, pull/center/oppo %, foul-ball direction tendencies |
| Pitcher command | strike %, first-pitch strike %, **execution rate / uncompetitive rate by pitch type (§17.4)**, miss-direction bias, zone % by count, called-strike edge % |
| Pitch mix | usage % by type, by count, by batter side; velocity if captured |
| Catcher | blocks per D3K opportunity, D3K conversion against |
| Defense | misplays (charged-or-not, §13), range (landing − start, §16.4) |

Tier 2 stats degrade gracefully with capture gaps (§12.4): each shows its denominator coverage ("41 of 87 pitches located") so sparse never masquerades as complete.

### 17.4 Command Classification

**Why not miss distance.** Intent is a region, not a point. `intendedLocation` is a call zone's centroid or a finger-tap standing in for one (§10.1) — either way the real target is inches wide, before any tap error on a moving object. The honest error bar on any single miss is inches, so "average miss: 7.2 in" is false precision wearing an authoritative face. Diamond therefore classifies command into buckets wider than the noise, and reports direction separately.

**The three buckets**, judged against the call, not against the strike zone alone:

| Bucket | Meaning |
| --- | --- |
| **Executed** | hit the target region |
| **Competitive miss** | missed the target, but the pitch still plays — in the zone or on its edges; a hitter has to respect it |
| **Uncompetitive** | no realistic strike and no realistic chase — nobody is swinging |

**One rubric, via zone resolution** (§10.1). The target region is always a call zone's `bounds`, resolved in this order:

1. `intendedZoneId` is set (grid call) → that zone.
2. `intendedZoneId` is null (freeform tap) → the zone whose `bounds` contain `intendedLocation`. Because the layout covers out-of-zone space as well as the strike zone, a freeform tap lands inside a zone nearly every time — the coach pointing at "low and away off the plate" is pointing at a region that exists.
3. No zone contains the point (a tap well outside everything) → nearest zone by centroid, **marked as inferred** wherever the resolution changes a bucket.

Executed = `actualLocation` inside the resolved zone's `bounds`. Freeform capture is therefore no coarser than grid capture in the common case; the honest gap is only at step 3, and it announces itself.

The team's own layout serves as the measuring grid even when charting an opponent's pitcher (§19.5) — it's a yardstick, not a claim about what they called.

**Miss direction** is reported alongside and stays coarse: arm-side / glove-side / up / down, handedness-resolved per §3.1 so "arm-side" means the same thing for every pitcher. Direction survives noise that magnitude doesn't — "she misses arm-side late in games" is a real observation at this resolution.

**Chase-call inversion.** When the resolved zone is a chase call — its centroid sits outside the strike-zone rect, derived not stored (§10.1) — the rubric inverts: burying the 0-2 drop ball or running one off the outside corner *is* execution, and catching too much plate is the miss — a chase pitch that leaks over the plate is the dangerous outcome, and gets classified as such. Because resolution (above) yields a zone for freeform taps too, this is determined the same way for both producers; no guessing is required. Nothing in the data model changes — this is entirely projection.

**Bounced pitches** (§3.3) are read from `bounceLocation` directly — no cross-plane magnitude is computed, because none is needed. Against a strike call, a bounce is uncompetitive with direction `down`. Against a chase call meant to be buried, it is execution: the pitch did exactly what it was asked to do. Bounce depth stays where it's genuinely informative: catcher blocking difficulty (§17.3), and how far short a developing drop ball is finishing.

**Reported as:** execution rate and uncompetitive rate, sliceable by pitch type, count state, inning, and time through the order (§17.2) — "fine through four, then uncompetitive on 30% of drop balls" is a pitch-count conversation; "uncompetitive rate spikes when behind" is a confidence conversation. Neither needs an inch.

**Thresholds are tunable, forever.** Bucket boundaries live in projection config, not in events, so field-testing what "competitive" means recomputes every game ever charted. Ship with defaults, expect to revise them, never migrate data to do it.

### 17.5 Performance Model

Per-game aggregate snapshots are cached at `GameEnd` (and invalidated by corrections). Scope filters fold cached per-game aggregates — a season of date-range queries is summing ~40 small structs. Split filters that cut *within* games replay events, but a game is only ~250 events; a full season replay is <10⁴ events, trivially interactive on-device. No server round-trip required for any stat view: the stats engine runs entirely on the local store, which is what "works at a field with no signal" demands anyway.

---

## 18. The Scouting View

### 18.1 The Opponent Book & the Hitter Card

Every opposing team accumulates a **book**: everything ever charted against them, with the full §17 filter model available (a book filtered to "this season" or "last two tournaments" is one tap). The unit of the book is the **hitter card** — one glanceable panel per player:

```
┌──────────────────────────────────────────────┐
│ #7 M. Rodriguez  ·  R/R        🚩 (2 notes)  │
│ .412 / .458 / .647  ·  24 PA charted         │
│ ┌─────────┐  ┌─────────┐   1st-pitch swing % │
│ │  ZONE   │  │  SPRAY  │   chase %  ·  K %   │
│ │ heatmap │  │  chart  │   GB/FB  ·  pull %  │
│ └─────────┘  └─────────┘   [tendency chips]  │
└──────────────────────────────────────────────┘
```

- Slash line + PA-charted count (the honesty denominator, always visible), the zone heat map, the spray thumbnail, and 4–6 headline tendencies rendered as chips: `1st-pitch swinger` · `chases up` · `dead pull` · `slapper` · `won't swing 3-1`. Chips are derived from thresholds on Tier 2 stats, not hand-entered.
- Tap the card → full-screen detail: large heat map with metric switching (§18.3), full spray chart with filters, count-state breakdowns, every note and every AB against, pitch by pitch.

### 18.2 Lineup Order & the Due-Batter Deck

The book's default sort is jersey/alpha — until the opposing `LineupSet` is entered (from the pregame card exchange), at which point **the deck reorders 1–9 in their batting order**, subs appended below. Pregame prep is then literally reading the deck top to bottom.

In-game, the deck becomes live: the projection knows who's due, so the deck auto-advances — current batter's card front and center, on-deck peeking. On a secondary device (§12.2) this is the assistant's whole job done for them; on the primary it's one swipe away from the call screen.

### 18.3 Zone Heat Maps

- **Metrics, switchable:** pitches seen · swing % · whiff % · contact quality · batting results (per-zone AVG-style) — each answers a different pregame question ("where does she chase?" vs. "where does she do damage?").
- Rendered from `ZoneCoord` via kernel density over the normalized zone, batter-handedness oriented (inside/outside labeled per §3.1's flip rule), zone rectangle overlaid.
- **Sparse-data honesty:** below a per-metric threshold (default n=15 pitches), Diamond renders discrete dots, not a smoothed surface — a KDE over six pitches is a lie with good color grading. The n is always displayed on the map.

### 18.4 Batted-Ball Profile

The spray chart (fence-relative rendering per §3.2, foul territory included) plus the distribution row: GB/LD/FB/PU %, pull/center/oppo %, hard-hit %, bunt/slap frequency. Overlay toggle for defensive-alignment data when captured (§16.4) — "here's where they hit it, here's where we stood." The profile drives one derived artifact worth calling out: a **suggested positioning overlay** (v1.1) — translucent fielder ghosts at spray-weighted positions, coach's judgment always on top.

### 18.5 Notes & Flags

Two note layers, both surfaced through the card's 🚩 flag:

- **`PlayerNote`** — persistent, player-scoped, cross-game: "took us deep twice last fall," "watch the delayed steal." CRUD from the card; carries author + date (provenance, as everywhere).
- **`ScorerNote` aggregation** — in-game notes (§4.4) tagged to this player, rolled up chronologically.

The flag renders only when notes exist; a count badge distinguishes one from many. In the due-batter deck, flagged players' notes surface as a banner on the card — the "you wrote this to your future self for a reason" principle.

### 18.6 In-Game Integration: The Call-Screen Underlay

The scouting payoff at the moment of maximum leverage: on the calling grid (§10.3), a toggleable **translucent underlay of the current batter's heat map** — default metric: damage (results). The coach is picking a zone *on top of the hitter's cold map*. Off by default to keep the call screen stark; one tap on the batter's name toggles it. This single feature is the answer to "why chart opponents at all," made visceral.

### 18.7 Design Language

Moved to **§23**, which is app-wide rather than scouting-scoped. Retained here as a pointer because tickets cite "§18.7 review pass" in their acceptance criteria.

---

## 19. Accounts, Onboarding, Navigation & Observation Mode

### 19.1 Auth & Sessions — the Offline Posture

- **Providers:** Sign in with Apple + Google, plus email/password. (Apple is contractually required on iOS the moment any social login is offered, so it's not optional.) **Facebook: deferred** — the coach demographic is covered by Apple/Google, and FB login adds app-review and SDK maintenance burden with no v1 payoff. Revisit only on user demand.
- **Session policy: log in once, approximately forever.** Long-lived refresh tokens with sliding expiry (90+ days, renewed on any online use). The threat model is a stolen tablet reading softball stats — calibrate accordingly.
- **The hard rule: auth never blocks the game.** Token refresh happens opportunistically online; offline, the app runs fully on the local store indefinitely — scoring, stats, scouting, everything. Expired-token-while-offline is a sync-deferral, not a lockout. A re-auth prompt may appear when connectivity returns, *after* buffered events are safely journaled. There is no screen in Diamond where "can't reach the server" prevents recording a pitch.

### 19.2 Onboarding & Team Setup

`Sign up → Create/Join team → sport → age group → zip code → done.`

- Age group + sport selects the builtin `FieldProfile` preset and `RuleSet` (§16.1) — the new coach never sees a fence-distance form unless they go looking.
- **Zip-seeded fields:** a curated, shippable dataset of parks/complexes per metro (name + field profiles). Entering a zip surfaces "fields near you" as one-tap picks at game creation. This is deliberately a *seeded dataset*, not a live API dependency — which makes the demo trivially reliable (seed the demo zips richly) and works offline. User-created field profiles append to the team's local list; a community-contributed park database is the obvious v2, gated on moderation.
- **Join flows:** team invite via link/QR (assistant coaches join with role permissions: admin/scorer/viewer). One account can belong to many teams (the coach-of-two-teams and the coach-who-moved cases), with a team switcher at the root.

### 19.3 Roster & Position Learning

Player record: **name, number, bats (L/R/S), throws** — and positions are **optional**, with a three-tier resolution when the lineup card wants a suggestion:

1. **Explicit** — positions entered on the player (ordered by preference), if any.
2. **Learned** — derived from actual game history: `LineupSet`, `PositionChange`, and `DefensiveAlignmentSet` events tell Diamond who actually plays where and how often. Surfaced as suggestions with their evidence ("6 of last 8 games at SS").
3. **Blank** — no data, no guess; the card just asks.

Explicit always outranks learned; learned suggestions never silently fill a lineup — they pre-populate, coach confirms. Lineup building itself: drag-order the batting card, tap-assign positions with conflict highlighting (two SS, nobody catching), softball DP/Flex slots rendered per `RuleSet`, saved lineup templates ("Saturday lineup," "Bracket play").

### 19.4 Navigation Skeleton

```
Auth
 └─ Team Switcher (if >1)
     └─ TEAM HOME ──────────────────────────────┐
         ├─ Games        (schedule · live · past → game detail/audit/replay)
         ├─ Stats        (§17: catalog × filters × saved bookmarks)
         ├─ The Book     (§18: own-team development view + opponent books)
         ├─ Roster       (players · lineup templates · wristband cards §10.2)
         └─ Settings     (team defaults: FieldProfile, RuleSet, capture,
                          pitch types, call zones, members & roles)
New Game → opponent (search existing book / create) → field (zip picks)
         → lineup → capture settings → [SCORE §11/§15]
Observe  → §19.5
```

Own-team scouting lives in The Book as the **development view** — same card/heat-map/spray machinery pointed inward, plus misplay and ScorerNote rollups (§13, §4.4).

### 19.5 Observation Mode — Charting Games You're Not In

The sample-size multiplier: chart a future opponent while they play *someone else* (bracket adjacency, early tournament rounds, the field next door).

- **An `ObservationSession` is a lightweight game variant:** observer team = your team; participants = Team A vs. Team B (either may be a book entry or created on the spot). Same event taxonomy, same store, same sync.
- **Relaxed integrity, by design.** Real games enforce count/out/inning coherence (§11.2's prime invariant); observation explicitly does not. You chart the PAs you care about and ignore the rest: partial innings, skipped batters, arriving in the 3rd — all fine. The projection treats observed data as *PA-level samples*, not a reconstructable game, so the "count is never wrong" machinery is simply switched off along with its bailout affordances.
- **Entry flow is the scouting subset:** pitch location (their pitcher's, if useful) → swing/take → batted-ball landing + trajectory. Outcomes optional and coarse (safe/out is one tap, or skip). Defaults tuned so one observer can plausibly chart both the hitter's spray *and* the pitcher's locations — but with capture toggles (§12.4) per session as always.
- **Provenance in the book:** observed PAs merge into the opponent's hitter cards and heat maps with a source split — `vs. us` / `observed` — filterable (§17.2 gains a source dimension) and marked on the card's denominator ("38 PA: 24 vs us, 14 observed"). Results from observed PAs feed tendency chips and profiles but are excluded from *our* pitchers'/fielders' stats, obviously, since we weren't playing.
- **Privacy default:** all charted data — played-against or observed — is private to the team. These are minors; there is no public sharing, no cross-team pooling in v1, and any future data-network feature is opt-in and its own considered design, not a growth hack.

---

## 20. Wristband Cards: Primer & PDF Print Spec

### 20.1 How These Work in the Wild (primer)

Pitcher and catcher — often the whole infield — wear playbook wristbands with a printed card behind a clear window. The coach calls a coordinate ("539"); players read row 5, column 39; the cell shows the call. Commercial and DIY systems converge on: per-pitcher cards scoped to that pitcher's arsenal, each call repeated in several randomized cells for steal-proofing, pitch colors/abbreviations for speed, and a coach-side reverse sheet organized by pitch × zone. Diamond replaces the coach sheet and the "cross off used numbers" ritual with the call screen (§10.3) — the *player-side paper card is unchanged from what kids already know.*

### 20.2 Card Anatomy

- **Pitch grid:** digit rows 1–9, column labels 10+ (as many as fit). Cell contents: pitch abbreviation + **zone glyph** — a mini 3×3 grid icon with the target cell filled (a picture, not the words "low away") + pitch-type color fill.
- **Grayscale rule:** every card must be fully readable printed black-and-white — abbrev + glyph carry 100% of the information; color is enhancement. (Coaches print at hotels.)
- **Per-pitcher scoping:** cards contain only that pitcher's arsenal, which is what makes the capacity math work.

### 20.3 Window Presets & the Capacity Solver

Presets: **Youth 1.875″ × 2.875″** (the size typically recommended for softball) · **Adult 2.5″ × 3.875″** · **Wide-Youth 2.125″ × 4.5″** · **Custom W×H**. Given window + arsenal + call zones + offense plays, Diamond solves for the max codes-per-call k that keeps cells above the minimum legible size (≥ 9pt abbrev, ≥ 0.16″ glyph), and warns before generating an eye-chart. Reference: 4 pitches × 9 zones × k=2 = 72 pitch cells fits Youth comfortably; Adult carries k=3 or a 5-pitch arsenal.

### 20.4 The Print Artifacts

All vector PDF, generated on-device, Letter/A4:

1. **Player inserts, N-up with crop marks** — identical copies for pitcher + catcher, optional full-infield set (quantity picker). Duplicate row repeated so one sheet cuts into a full team's worth.
2. **Coach backup sheet** — large-print reverse index by pitch × zone (and by offense play), listing that call's coordinates. Exists for the dead-tablet apocalypse; otherwise the app is the coach sheet.
3. **Dugout master** — the full grid at poster-ish scale for taping to the fence, optional.

### 20.5 The Offensive Card

Batters and runners wear wristbands too — so **every generated card includes an offense section**, even though Diamond v1 implements no offensive calling in-app. Print-only, by design.

- **Play library:** team-defined `PlayDef { id, label, abbrev, color }` — bunt, slap, steal, delayed steal, hit & run, take, squeeze, fake bunt, green light... entirely the team's vocabulary.
- **Letter-row grid:** offense uses letter rows ("B14") so a yelled call is *structurally* unambiguous from a pitch call ("539") — no collision possible, and defenders can't even tell which system a call belongs to without the card.
- **One combined card, everyone identical (default):** pitch grid + offense grid on the same insert means one print run, any player wears any band, and possession of a band reveals nothing about role. A separate offense-only insert is available as a layout option for small windows.
- Offense plays get k-cell repetition and decoy support identically to pitches; the capacity solver budgets both sections together.
- **Explicit non-goal:** no in-app offense call UI, no offense events, no tracking. The coach calls offense off the card by memory or the backup sheet. A `SignalCalled` event type is *reserved* in the taxonomy namespace for a future version — if offensive-call tracking ever earns its way in, it lands without a schema migration.

---

## 21. Technology Decisions

Recorded with reasoning so future contributors (human or Claude) inherit the *why*, not just the what. This section seeds `CLAUDE.md`.

### 21.1 The Stack

| Layer | Choice | One-line why |
| --- | --- | --- |
| Tablet UI | **Flutter** (Dart) | Diamond is a custom-drawn, gesture-dense canvas app — Flutter's home turf |
| On-device store | **SQLite via Drift** | offline-first is the prime directive; all projections run locally |
| Backend | **Node.js + Express** | the server is a thin auth + event-ingest + websocket relay; Node excels at exactly that shape |
| Database | **PostgreSQL** | JSONB for event payloads; the mature target for local-first sync tooling |
| Shared contract | **JSON Schema → codegen** (Dart + TS types) | one source of truth for the event taxonomy on both sides |
| Sync engine | **Spike: PowerSync vs. hand-rolled** | see §21.4 |

**The target device is a tablet (v0.62).** Every surface is designed and verified at tablet size, and nothing is designed for a phone. The scoring surfaces need the room: §11.4's canvas spans ±4.0 plate-widths so the batter fits on it, which gives a zone about 225 px wide on a 1024-wide tablet and about 85 px on a phone in portrait, with call cells below a comfortable touch target before anything else is on screen. A phone is a post-M1 question, and the likelier fit is the review surfaces (§18) rather than live scoring, which would need its own layout rather than a squeezed one.

### 21.2 Why Flutter (and what was rejected)

Nearly nothing in Diamond is a platform widget: the call grid, zone canvas, field with draggable fielders, play chain strip, and heat maps are all custom-drawn (`CustomPaint`) with heavy gesture arbitration. Flutter renders straight to its own engine with a first-class gesture arena and one codebase across iPad/Android tablet/phone — and the classic "doesn't feel native" objection is void when there is no native-looking UI to imitate.

Rejected: **native SwiftUI + Compose** (the theoretical polish ceiling; doubles every UI ticket forever — fatal at this team size). **React Native + RN-Skia** (one real argument — end-to-end TypeScript with the backend — but its custom-canvas stack is younger and assembled from parts; the type-sharing win is captured by schema codegen instead). **Kotlin Multiplatform** (promising, too young on iOS to bet the product on).

### 21.3 Why Node (and what was rejected)

Architectural fact that dominates the choice: **all interesting compute is on-device.** Offline-first requires projections/stats/heat maps to run against the local store, so the backend reduces to auth, membership, append-only event ingest, and realtime fan-out — many cheap concurrent connections, little CPU. That's Node's best event. Team fluency and existing infra are the tiebreakers.

Rejected: **Elixir/Phoenix** (the connoisseur's realtime choice; learning curve buys nothing at this scale), **Go** (fine, unnecessary), **Rails** (deep team experience, but this service is *all* realtime — Rails' weakest limb).

### 21.4 The Sync Spike (open, timeboxed: 1 day)

The append-only, disjoint-stream event model (§12.1) makes sync a set union — the easy case. Question: adopt **PowerSync** (Flutter+Postgres local-first sync; buys resume/backpressure/schema-evolution edge cases; costs a dependency with a pricing model) or **hand-roll** (per-device sequence vectors; keeps control of the BLE transport on the roadmap; zero dependencies). Bias: hand-roll unless the spike wows, *because* the event model was designed to make this trivial and §12.6's exotic transports must be pluggable.

### 21.5 Non-negotiables (regardless of stack)

1. The event schema is defined once (JSON Schema) and generated into Dart and TypeScript — hand-written duplicates are a build failure.
2. No feature may require connectivity to record or view anything during a game (§12.6, §19.1).
3. Projections are pure functions; anything computing a stat outside the projection engine is a bug.
4. §14 acceptance plays run as fixtures in CI on both the Dart rules engine and any server-side validation.

---

## 22. Fielder Development View

The §18 machinery pointed inward at defense: per-player, per-position development cards built from data Diamond already captures — `FielderTouch` (with locations), `BallInPlay` landings, `DefensiveAlignmentSet` starts, and the misplay ledger (§13). The full §17 filter model applies (date ranges answer "is she improving since June?").

### 22.1 The Fielder Card

Per player × position (a kid who plays SS and CF gets two):

- **The chance map** — the "fielder heat map": a field-canvas rendering of every ball hit into her area of responsibility, colored by outcome — plays made (clean touches → outs/holds), misplays (amber, §13 vocabulary), and *unreached* balls that landed in her sector with no touch. Unreached is the quietly important category: it's range and positioning, invisible in any box score, and it's derivable because Diamond knows where every ball landed whether or not anyone touched it.
- **The Throw Map** — every throw the player made, rendered as origin→target arrows on the field canvas, colored by how it arrived: clean, short-hopped, high, wide (from `receivedQuality` on the receiving touch), or wild (`wild_throw`). Origin resolution: the thrower's touch `location` when captured, else the `BallInPlay`'s `endedAt ?? landing` for the first touch, else the position's standard spot. The payoff is origin-conditioned arm scouting — Mark's exact case: *routine throws are fine, but from the hole, 40% bounce* — which is invisible in every conventional stat and jumps straight off this chart. Aggregation by origin region + target base, date-range comparable like everything else on the card.
- **Range vectors** — when alignment capture was on (§16.4): start-position → touch-position arrows, giving literal measured range by direction. Left/right/in/back asymmetries jump off the chart ("she goes to her glove side beautifully and doesn't come in on anything").
- **Hands & arm rows** — misplay breakdown by type over time (booted vs. dropped vs. wild_throw trends), throw outcomes (wild-throw rate per throw), receiving (missed_catch rate at her base), tags applied/missed. Positions get relevant panels only: middle infielders see receiving/tags, outfielders see range emphasis, catchers keep their §17.3 panel.
- **Sector definition:** default responsibility sectors per position (profile-scaled), editable per team — a rec team's LF covers different ground than a travel team's. Sector edits recompute everything retroactively (projection, as always).

### 22.2 Development Use

Cards support side-by-side date-range comparison ("April vs. June"), and the `ScorerNote` rollup (incl. mental-error tags, §13.2) renders alongside the physical data. Explicit non-goal: no cross-player public leaderboards — this view exists for coaching conversations and practice planning, not shaming twelve-year-olds; sharing follows the §19.5 privacy defaults.

---

## 23. Design Language (the "lacks class" mandate)

The visual contract for every surface in the app — entry, stats, scouting, onboarding alike. Where
§18.7 previously held this and was nominally scoped to "stat and scouting surfaces," the build had
already outgrown that: DIA-005 and DIA-011 specify a design review pass for the pitch entry canvas,
which is a §11 surface. This section is where that authority actually lives.

**Precedence.** This section supersedes design guidance stated anywhere earlier in the spec. Where an
earlier section's *look-and-feel* instruction conflicts with §23, §23 wins and the earlier text is a
defect to be corrected, not a competing option.

The boundary matters, though, and it is narrow: §23 governs **design language** — color, hierarchy,
weight, motion, ink. It does **not** override **derived geometry** (§11.4's projection, canvas extents,
and registration), **data-model rules** (§1–§7), or **surface composition** stated in a surface's own
section (§11.4's plate anchor and control placement, §18.3's sparse-data thresholds). Those are
computed or structural, not stylistic, and a design pass does not get to relitigate them. If §23 ever
appears to contradict a derived value, that is a bug in §23.

### 23.1 Principles

Enforceable in review:

1. **Data-ink first.** No card chrome, gradients, or mascot clip-art competing with numbers. Generous
   whitespace; tabular numerals; a real typographic hierarchy (stat values large, labels small and quiet).
2. **One accent system.** Exactly one accent color is live at a time; heat maps get one
   perceptually-uniform colormap (not red-green rainbow). *Which* team's color fills the accent slot is
   contextual — §23.3.
3. **The accent goes to the datum, not the frame.** Structural elements — zone borders, card edges,
   grids — are scaffolding and stay quiet; the accent belongs to whatever carries the information, which
   on the pitch canvas is the tap marker. Structural lines on a light field are dark, not tinted: light
   blue on white vanishes in sunlight.
4. **Glanceable at arm's length in sunlight.** The dugout is the design environment: high contrast, big
   touch targets, no hover-dependent anything, dark mode for night games.
5. **Numbers carry their honesty.** Denominators and coverage always visible (§17.3); no stat rendered
   without its n.
6. **Motion is meaning.** Transitions only where they explain state change (deck advancing, count
   updating, color context switching) — never decorative.
7. **Never color alone.** Any state a coach must read — uncertainty, misplay, which team is in view —
   carries a non-color cue as well. Colorblind users are the stated reason; sunlight and cheap tablet
   panels are the practical one.
8. **A control that can't act is not on screen (v0.63).** Not grayed out: a disabled button in sunlight
   reads as a live one, and it asks the scorer to work out why it won't respond. It keeps its space, so
   nothing shifts when it comes back mid-play. Applies to the top-bar undo (§11.3, §15.5) and the field's
   bar (§15.5); other screens that still disable a control are to be checked against it.

### 23.2 Semantic Reservations

Three colors carry fixed meaning app-wide and are **not available to any other purpose**, including
accents:

| Name | Color | Means | Stated in |
| --- | --- | --- | --- |
| **Dusk** | violet `#5A47A0` / `#9B85E8` | uncertainty — the count is ambiguous | §12.5, §11.2 |
| **Rosin** | amber `#E8A81C` / `#F2B935` | misplay — physical, fault not yet adjudicated | §13, §15.3 |
| **Ejection** | magenta-red `#BB1E3C` / `#F4667B` | the app failed | — |

**They do not share a color (v0.47).** Uncertainty and misplay were both amber on the reasoning that
both mean *"this needs your judgment later."* They do not ask the coach for the same thing: one says
*I do not know what happened*, the other says *I know exactly what happened and someone muffed it.*

**Size governs the treatment**, and it is why amber survives in one place and not the other. Chroma is
what separates a reserved color from Clay, but a large area of high chroma is unreadable after two
innings — so the persistent 84px count HUD takes a **tinted field with a saturated label**, while the
40px misplay chip takes a **fully saturated fill**. Rosin's separation from Clay is *lightness plus
saturation*, not hue: Clay is dark and muted, Rosin is bright and pure, which is the most robust pair
of cues in direct sun. Dusk is violet because nothing on a ball field is — it cannot be misread as
grass, dirt or blood — and because it reads *unresolved* rather than *bad*, which an ambiguous count
is.

**Rosin is a fill, never text or line work**: amber type on Chalk is illegible outdoors, so the chip
carries Ink glyphs in both themes. **Ejection is the app failing and never a fielding error** — two
phrases that mean opposite things in this product, which is exactly why they cannot share a color; a
fielding error is Rosin's job.

**`callable` is not a reservation.** It shades which zones the call grid can call (§10.1), and the
three above are *events* — something happened, look here — where this is a standing description of
where the tool works, true of most zones most of the time. A hue of its own would put permanent alert
weight across half the grid. It is **Grass in three steps**: wash (Grass at 14% fill / 34% border in light; Grass-as-line at
22% / 70% in dark) = callable · solid = called · dashed = off (Grass at 55% in light, Grass-as-line
at 30% in dark). In both themes the steps rank called > callable > off: the dashes mark what cannot
be called and must never be louder than what can (v0.75). The border is not optional; a 14% fill
alone reads as a smudge rather than a cell. The general rule: **a reserved color is for an event, not
a state** — anything standing and common takes a step on an existing hue.

Per §23.1.7 none of these rely on color alone — §15.3 already establishes the pattern, rendering
non-clean throw arrivals with a subtle underline rather than a reserved color precisely because they
are information, not fault.

### 23.3 Color Contexts

Diamond is used to look at two things: your own team, and one specific opponent. Color is how the app
says which. This is a contract rather than a skin — it determines what may be hardcoded anywhere in
the UI, which is why it is spec and not a theme file.

**Three tiers, one accent slot.** §23.1.2 is preserved, not weakened: exactly one accent is live at
any moment. What is contextual is its *value*, not its count.

| Tier | Covers | Changes? |
| --- | --- | --- |
| **Brand baseline** | surfaces, backgrounds, nav chrome, app bar, logo lockup, splash, onboarding, typographic scale, and §23.2's reservations | never |
| **Own-team accent** | the accent slot, by default, everywhere after onboarding | set once by the coach |
| **Opponent accent** | the accent slot, while attention is scoped to one opponent | per opponent |

- **The baseline is never overridden, including under an opponent accent.** Chrome staying Diamond's
  own is what keeps the product identifiable at exactly the moment the user is deepest in another
  team's data. The accent moves; the app does not become the other team's app.
- **Own-team *secondary* color is captured but is not a second accent.** Its one sanctioned use is a
  secondary series in own-team charts. A second highlight color appearing in the UI is a §23.1.2
  violation, not a feature.
- **§23.2 outranks team color.** A team whose actual color sits in the reserved band is a real case,
  treated in Open Question #10 rather than waved away here.

**Context follows attention, not game state.** The opponent accent is a *drill-in* condition; whether a
game is live is irrelevant to it. A scouting report read on Tuesday themes exactly as the live game
against that team does on Saturday.

- **Swaps:** an opponent's hitter cards and full-screen detail (§18.1), their book and history, the
  due-batter deck while scoped to them (§18.2), and scoring a game against them.
- **Does not swap:** the schedule and any list or index showing more than one opponent, own-team stats,
  roster, development view (§22), settings, and onboarding.
- The rule underneath: **baseline accent means browsing; opponent accent means one team has your
  attention.** A schedule rendered in eight accents is decoration competing with data (§23.1.1), and it
  destroys the signal by making it constant.
- **Observation mode (§19.5) needs no special case:** you are the observer and neither participant is
  yours, so drilling into either team's book is an ordinary opponent context.

**Color is data; the scheme is derived.** A team record carries a color as a value; the rendered scheme
is computed from it at read time, exactly as every number in Diamond is computed from its events
(§1.3). A stored, baked palette is the same class of bug as a stored count — it can silently disagree
with its source.

- **Derivation guarantees legibility; the seed does not.** Seeds are arbitrary — coaches pick their real
  team color, and some of those are yellow, white, or near-black. Contrast in both light and dark
  (§23.1.4 — night games are real) is the derivation's responsibility, never an assumption about the seed.
- **An unset opponent color falls back to the baseline accent.** Never auto-assign; an invented color is
  indistinguishable from a chosen one and will be read as fact.
- **Context carries a persistent non-color label** naming the team in view (§23.1.7). Two opponents'
  colors can be near neighbours no derivation can separate.

### 23.4 Fidelity Is Per-Surface

Generalized from §11.4, where it was first stated for the pitch canvas and where it plainly applies
more broadly:

- **Entry surfaces** — pitch canvas, field canvas, call grid — are used at speed, in sunlight, on a
  clock, over a hundred times a game. Every decorated pixel competes with the markers and grids that
  carry the information.
- **Review surfaces** — stats, books, hitter cards, development views (§18, §22) — are used at leisure,
  indoors, with the data already in place. Full richness is right there, and it is where a coach forms
  their impression of the product.

Craft and busyness are separable: what reads as *serious* is precision — correct proportions, exact
registration, confident hierarchy — not photographic detail. Getting the geometry right is most of what
makes any treatment look intentional.

### 23.5 Type

Two faces, and one rule for choosing between them.

**Space Grotesk carries prose. JetBrains Mono carries codes.** A code is read as a token rather than
as language — looked up, compared, or read one character at a time: the count, a wristband code
(§10.2), a fielding position, a distance in feet, a jersey number, the inning tag. Everything else is
prose, **including prose that contains a number**: "2 outs" is a sentence and stays in the prose face;
the `2` standing alone in the count HUD is not.

The rule earns its keep on numbers that change in place. A count ticking 1–1 → 2–1 in a proportional
face reflows its own row, and the eye tracks the movement instead of the value. A monospaced face
holds the digits still — the same argument §23.1.1 makes for tabular numerals, extended to the whole
class of things that are not sentences. Small letter-spaced uppercase labels take the mono face for
the same reason: an eyebrow, a section tag, a chip glyph, COUNT UNSURE are read as tags, not words.

**Type is tier 1 (§23.3).** It does not move with the team accent and it does not move with
brightness: one scale, rendered by both themes. Light text on a dark ground reads optically bolder and
some systems drop a weight step to compensate; Diamond does not. If that changes it is a decision
recorded here, not a per-screen adjustment.

**The faces ship in the bundle, never fetched.** Offline-first is the prime directive (§12.6, §19.1,
§21.5): a font resolved over the network is a blank label in a dugout with no signal, and it fails on
exactly the day it matters. Weights are the static set the scale asks for — 400, 500 and 700 — and
that set is a constraint, not an inventory. A weight that is not bundled does not fail; it renders as
the nearest one that is, which is a wrong answer indistinguishable from a choice.

The scale itself is a token set rather than prose, and lives in `app/lib/src/ui/theme/brand_type.dart`
with the design panels it was read out of. Its shape: display and headline for the things read across
a dugout, then title and body sharing the same three sizes and separated by **weight and leading
rather than by size**, then labels for text inside components.

### 23.6 Review

Frontend work runs through the frontend-design review pass. **"Serviceable" is the failure bar, not the
target.** Where a decision is genuinely contested, settle it on a real tablet in daylight rather than in
prose — the pattern §11.4 sets for canvas fidelity and §9 #9 sets for perspective tilt.

### 23.7 Dialogs (v0.77)

**Every popup in the app is one kind of dialog** (design board 16E; Mark, 2026-11-24: *"16E menu
styling should be used app wide"*). The stock Material lists and chips it replaces didn't follow 14B,
and showed the current answer as a grey check.

- **Centered, sized to its content**, a Card surface inside a scrim (§15.1).
- **The title names what was tapped**: a fielder and her step, a runner and where she ended, a run,
  the ball. A line under it asks the question in words.
- **Every answer is a button at least 56 px tall**, in a grid. No list tiles, no chips.
- **What is recorded now is selected**, in solid Ink, or in Rosin when the answer is a misplay. Never a
  grey check.
- **Rarer answers sit below a small section label in the same dialog**, never behind a second tap.
- **A ruling Diamond derived and the scorer can change** shows Diamond's answer labeled *Diamond's
  call*. The scorer's own answer is solid accent, labeled *Your call*, and the dialog offers *Use
  Diamond's call* to take it back. It is the one datum the scorer put there, so it carries the accent
  (§23.1).
- **It closes with Done**, or with the one action it exists for, named for what it does (*Discard
  play*, *Commit play*). A removal (*Remove this step*) is a quiet text button, apart from the answers.

---
