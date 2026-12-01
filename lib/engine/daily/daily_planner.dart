import 'dart:math' as math;

import '../../builder/accumulator_builder.dart';
import '../../core/time.dart';
import '../../data/free/football_data_uk.dart';
import '../../domain/audit.dart';
import '../../domain/enums.dart';
import '../../domain/match_data.dart';
import '../../domain/selection.dart';
import '../kings_visa_engine.dart';
import '../markets/markets.dart';
import 'goal_model.dart';

/// Protocol "Mathematical Probability and Financial Validation" for one pick.
class ValueAssessment {
  const ValueAssessment({
    required this.odds,
    required this.modelProb,
    required this.marketProb,
    required this.estimate,
    required this.low,
    required this.high,
  });

  final double odds;

  /// From the two teams' recent venue-specific scoring records (Poisson).
  final double modelProb;

  /// Bookmaker probability with the margin removed.
  final double marketProb;

  /// 40% model + 60% bookmakers; [low]–[high] is the stated uncertainty range.
  final double estimate;
  final double low;
  final double high;

  double get implied => 1 / odds;
  double get ev => estimate * odds - 1;
  double get evLow => low * odds - 1;
  double get evHigh => high * odds - 1;

  String get summary => 'Implied ${_pct(implied)} · estimated ${_pct(estimate)} '
      '(range ${_pct(low)}–${_pct(high)}) · EV ${_signed(ev)} (range ${_signed(evLow)} to ${_signed(evHigh)})';
}

String _pct(double x) => '${(x * 100).toStringAsFixed(0)}%';
String _signed(double x) => '${x >= 0 ? '+' : ''}${(x * 100).toStringAsFixed(1)}%';

enum DailyStatus {
  /// VISA A, B and D passed and value is acceptable: awaiting your VISA C check.
  ready,

  /// A warning signal in VISA B or D (removed from accumulators per protocol).
  watch,

  /// A gate failed, evidence was missing, or value was insufficient.
  removed,
}

class DailyCandidate {
  const DailyCandidate({
    required this.fixture,
    required this.pick,
    required this.selection,
    required this.report,
    required this.value,
    required this.status,
    required this.reason,
  });

  final FreeFixture fixture;
  final DailyPick pick;
  final Selection selection;

  /// Pre-check audit (VISA C is still waiting for your check at this point).
  final AuditReport report;
  final ValueAssessment? value;
  final DailyStatus status;
  final String reason;

  String get marketLabel =>
      MarketRegistry.of(selection.market.type).describe(selection.market, selection.homeTeam, selection.awayTeam);
}

class DailyPlan {
  const DailyPlan({
    required this.dateKey,
    required this.candidates,
    required this.fixturesConsidered,
    required this.skippedEnglish,
  });
  final String dateKey;
  final List<DailyCandidate> candidates;
  final int fixturesConsidered;
  final int skippedEnglish;

  List<DailyCandidate> of(DailyStatus s) => candidates.where((c) => c.status == s).toList();
}

/// The four VISA C checks that need your own judgement (line-ups, injuries,
/// motivation and red-card exposure are not in the free data).
const userCheckFactors = [
  StructuralFactor.lineups,
  StructuralFactor.injuriesSuspensions,
  StructuralFactor.motivation,
  StructuralFactor.redCardExposure,
];

/// Builds KING'S VISA selections for one EAT day from free data and runs
/// every automatic check. It never approves anything by itself: VISA C stays
/// UNKNOWN until you complete the checklist.
class DailyPlanner {
  DailyPlanner({
    required this.engine,
    this.requirePositiveEv = true,
    this.minLegOdds = 1.15,
    this.maxLegOdds = 2.10,
    this.includeEnglish = false,
  });

  final KingsVisaEngine engine;

  /// Protocol: reject selections with insufficient betting value.
  final bool requirePositiveEv;

  /// Leg odds suitable for a ~2.00 slip (1 to 3 legs).
  final double minLegOdds;
  final double maxLegOdds;
  final bool includeEnglish;

  DailyPlan plan(FreeSnapshot snap, String eatDateKey) {
    final out = <DailyCandidate>[];
    var considered = 0, english = 0;
    for (final f in snap.fixtures) {
      if (EatTime.dateKey(f.kickoff) != eatDateKey) continue;
      if (!includeEnglish && f.league.country == 'England') {
        english++;
        continue;
      }
      considered++;
      final hh = snap.history(f.league.code, f.homeTeam, f.kickoff);
      final ah = snap.history(f.league.code, f.awayTeam, f.kickoff);
      for (final pick in DailyPick.values) {
        out.add(_evaluate(f, pick, hh, ah, snap.fetchedAt));
      }
    }
    out.sort((a, b) {
      final s = a.status.index.compareTo(b.status.index);
      if (s != 0) return s;
      return (b.value?.ev ?? -9).compareTo(a.value?.ev ?? -9);
    });
    return DailyPlan(dateKey: eatDateKey, candidates: out, fixturesConsidered: considered, skippedEnglish: english);
  }

  DailyCandidate _evaluate(
      FreeFixture f, DailyPick pick, List<HistoricalMatch> hh, List<HistoricalMatch> ah, DateTime fetchedAt) {
    final o = f.odds;
    final odds = switch (pick) {
      DailyPick.home => o.home,
      DailyPick.draw => o.draw,
      DailyPick.away => o.away,
      DailyPick.over25 => o.over25,
      DailyPick.under25 => o.under25,
    };
    final fair = FairMarket.fromOdds(h: o.home, d: o.draw, a: o.away, o: o.over25, u: o.under25);
    final modelGoals = historyGoals(f.homeTeam, f.awayTeam, hh, ah);
    final marketGoals = impliedGoals(fair);
    final goals = _blendGoals(modelGoals, marketGoals);

    ValueAssessment? value;
    final marketP = fair.of(pick);
    if (odds != null && marketP != null && modelGoals != null) {
      final modelP = winProbability(pick, modelGoals.$1, modelGoals.$2);
      final est = 0.4 * modelP + 0.6 * marketP;
      value = ValueAssessment(
        odds: odds,
        modelProb: modelP,
        marketProb: marketP,
        estimate: est,
        low: (math.min(modelP, marketP) - 0.03).clamp(0.0, 1.0),
        high: (math.max(modelP, marketP) + 0.03).clamp(0.0, 1.0),
      );
    }

    final spec = pick.spec;
    final sufficient = hh.length >= 8 && ah.length >= 8;
    final scenarios = goals == null
        ? <StressScenario>[]
        : MarketRegistry.of(spec.type)
            .stressTemplates(spec, f.homeTeam, f.awayTeam)
            .map((t) => assessScenario(t.toScenario(), pick, goals.$1, goals.$2, hh, ah, f.homeTeam, f.awayTeam, sufficient))
            .toList();

    final sel = Selection(
      matchRef: f.ref,
      homeTeam: f.homeTeam,
      awayTeam: f.awayTeam,
      league: f.league.name,
      country: f.league.country,
      kickoff: f.kickoff,
      market: spec,
      odds: odds,
      oddsSource: '$fduSource market average',
      oddsUpdatedAt: odds == null ? null : fetchedAt,
      dataUpdatedAt: fetchedAt,
      origin: DataOrigin.verifiedApi,
      notes: 'Built by Daily 2-Odds from $fduSource (league matches only; no goal times, '
          'line-ups or injuries in this data).${value == null ? '' : '\n${value.summary}'}',
      homeHistory: hh,
      awayHistory: ah,
      checks: _prefilledChecks(f, hh, ah),
      scenarios: scenarios,
    );

    final report = engine.audit(sel);
    final (status, reason) = _classify(report, value, odds);
    return DailyCandidate(
      fixture: f,
      pick: pick,
      selection: sel,
      report: report,
      value: value,
      status: status,
      reason: reason,
    );
  }

  (DailyStatus, String) _classify(AuditReport r, ValueAssessment? v, double? odds) {
    String firstFinding(VisaStageResult s, FindingLevel lvl) {
      for (final f in s.findings) {
        if (f.level == lvl) return f.text;
      }
      return s.outcome.label;
    }

    for (final s in [r.visaA, r.visaB, r.visaD]) {
      if (s.outcome == VisaOutcome.fail) {
        return (DailyStatus.removed, 'VISA ${s.stage} FAIL: ${firstFinding(s, FindingLevel.fail)}');
      }
    }
    for (final s in [r.visaA, r.visaB, r.visaD]) {
      if (s.outcome == VisaOutcome.unknown) {
        return (DailyStatus.removed, 'VISA ${s.stage} UNKNOWN: ${firstFinding(s, FindingLevel.unknown)}');
      }
    }
    if (r.visaC.outcome == VisaOutcome.fail) {
      return (DailyStatus.removed, 'VISA C FAIL: ${firstFinding(r.visaC, FindingLevel.fail)}');
    }
    if (v == null) return (DailyStatus.removed, 'No defensible probability estimate (odds or history missing).');
    if (requirePositiveEv && v.ev < 0) {
      return (DailyStatus.removed, 'Insufficient value: ${v.summary}');
    }
    for (final s in [r.visaB, r.visaD]) {
      if (s.outcome == VisaOutcome.watch) {
        return (DailyStatus.watch, 'VISA ${s.stage} WATCH: ${firstFinding(s, FindingLevel.watch)}');
      }
    }
    final o = odds ?? 0;
    if (o < minLegOdds || o > maxLegOdds) {
      return (
        DailyStatus.removed,
        'Odds ${o.toStringAsFixed(2)} outside the 2-odds leg range '
            '${minLegOdds.toStringAsFixed(2)}–${maxLegOdds.toStringAsFixed(2)}.'
      );
    }
    return (DailyStatus.ready, 'VISA A, B, D PASS · ${v.summary}. Awaiting your VISA C check.');
  }

  List<StructuralCheck> _prefilledChecks(FreeFixture f, List<HistoricalMatch> hh, List<HistoricalMatch> ah) {
    final checks = StructuralCheck.defaults();
    int? restDays(List<HistoricalMatch> h) => h.isEmpty ? null : f.kickoff.difference(h.first.date).inDays;
    final rh = restDays(hh), ra = restDays(ah);
    final congested = (rh != null && rh < 3) || (ra != null && ra < 3);
    String reds(String team, List<HistoricalMatch> h) {
      final withData = h.where((m) => m.hasRedCardData).toList();
      var own = 0, opp = 0;
      for (final m in withData) {
        final side = m.sideOf(team);
        if (side == null) continue;
        own += side == Side.home ? m.redCardsHome! : m.redCardsAway!;
        opp += side == Side.home ? m.redCardsAway! : m.redCardsHome!;
      }
      return '$team: $own red card(s) received and $opp by opponents in last ${withData.length} league matches';
    }

    return [
      for (final c in checks)
        switch (c.factor) {
          StructuralFactor.fixtureCongestion => c.copyWith(
              status: congested ? CheckStatus.concern : CheckStatus.clear,
              evidence: 'Days since last league match: ${f.homeTeam} ${rh ?? '?'}, ${f.awayTeam} ${ra ?? '?'} '
                  '(cup and European games are not in the free data).',
              origin: DataOrigin.engineDerived,
            ),
          StructuralFactor.redCardExposure => c.copyWith(
              evidence: '${reds(f.homeTeam, hh)}. ${reds(f.awayTeam, ah)}.',
              uncertainty: 'Red cards cannot be predicted reliably; this only shows recent frequency. '
                  'Referee and derby context are not in the data.',
              origin: DataOrigin.engineDerived,
            ),
          _ => c,
        },
    ];
  }
}

/// Expected goals from the teams' recent records: home team's home games and
/// away team's away games (all games if fewer than 4 venue games).
(double, double)? historyGoals(String home, String away, List<HistoricalMatch> hh, List<HistoricalMatch> ah) {
  (double, double)? rates(String team, List<HistoricalMatch> h, Side venue) {
    var list = h.where((m) => m.sideOf(team) == venue && m.hasFullTime).toList();
    if (list.length < 4) list = h.where((m) => m.hasFullTime).toList();
    if (list.length < 4) return null;
    var gf = 0, ga = 0;
    for (final m in list) {
      final s = m.sideOf(team)!;
      gf += m.goalsFor(s)!;
      ga += m.goalsFor(s.other)!;
    }
    return (gf / list.length, ga / list.length);
  }

  final h = rates(home, hh, Side.home), a = rates(away, ah, Side.away);
  if (h == null || a == null) return null;
  double c(double x) => x.clamp(0.2, 4.0);
  return (c((h.$1 + a.$2) / 2), c((a.$1 + h.$2) / 2));
}

(double, double)? _blendGoals((double, double)? model, (double, double)? market) {
  if (model == null) return market;
  if (market == null) return model;
  return ((model.$1 + market.$1) / 2, (model.$2 + market.$2) / 2);
}

/// Automated VISA D: re-prices the pick under the scenario with the goal
/// model and rates severity by plausibility × damage. Engine-derived evidence;
/// assumptions are stated in the evidence text.
StressScenario assessScenario(StressScenario sc, DailyPick pick, double lh, double la, List<HistoricalMatch> hh,
    List<HistoricalMatch> ah, String home, String away, bool sufficient) {
  final base = winProbability(pick, lh, la);

  double redRate(String team, List<HistoricalMatch> h) {
    final d = h.where((m) => m.hasRedCardData).toList();
    if (d.isEmpty) return 0.06;
    var n = 0;
    for (final m in d) {
      final s = m.sideOf(team);
      if (s != null && (s == Side.home ? m.redCardsHome! : m.redCardsAway!) > 0) n++;
    }
    return math.max(0.03, n / d.length);
  }

  double concede3(String team, List<HistoricalMatch> h) {
    final d = h.where((m) => m.hasFullTime).toList();
    if (d.isEmpty) return 0.05;
    var n = 0;
    for (final m in d) {
      final s = m.sideOf(team);
      if (s != null && m.goalsFor(s.other)! >= 3) n++;
    }
    return math.max(0.03, n / d.length);
  }

  // Each side considered: (protected side is home?)
  final sides = switch (pick) {
    DailyPick.home => [true],
    DailyPick.away => [false],
    _ => [true, false],
  };

  var worstP = base, worstPlaus = 0.0, worstText = '';
  void consider(double p, double plaus, String text) {
    final damage = (base - p) * plaus;
    final cur = (base - worstP) * worstPlaus;
    if (worstText.isEmpty || damage > cur) {
      worstP = p;
      worstPlaus = plaus;
      worstText = text;
    }
  }

  for (final homeSide in sides) {
    final team = homeSide ? home : away, opp = homeSide ? away : home;
    final hist = homeSide ? hh : ah;
    final lx = homeSide ? lh : la, lo = homeSide ? la : lh;
    (double, double) asHA(double x, double y) => homeSide ? (x, y) : (y, x);

    switch (sc.kind) {
      case ScenarioKind.earlyRedCard:
        final r = asHA(lx * 25 / 90 + lx * 65 / 90 * 0.65, lo * 25 / 90 + lo * 65 / 90 * 1.25);
        final plaus = redRate(team, hist) * 0.35;
        consider(winProbability(pick, r.$1, r.$2), plaus,
            '$team down to 10 men at 25\'; plausibility ≈ ${_pct(plaus)} from $team\'s recent red-card rate × share before 30\'');
      case ScenarioKind.earlyGoal:
        // Opponent of the protected side scores first at 12'.
        final tot = lh + la;
        final plaus = (1 - math.exp(-tot * 12 / 90)) * (lo / tot);
        final rem = asHA(lx * 78 / 90, lo * 78 / 90);
        final score = homeSide ? (0, 1) : (1, 0);
        consider(winProbability(pick, rem.$1, rem.$2, h: score.$1, a: score.$2), plaus,
            '$opp scores first inside 12\'; plausibility ≈ ${_pct(plaus)} from expected goals');
      case ScenarioKind.keyPlayerInjury:
        final r = asHA(lx * 35 / 90 + lx * 55 / 90 * 0.8, lo);
        consider(winProbability(pick, r.$1, r.$2), 0.12,
            '$team loses a key attacker at 35\' (−20% attack); plausibility assumed 12% — confirm in your VISA C injury check');
      case ScenarioKind.unexpectedRotation:
        final r = asHA(lx * 0.85, lo * 1.1);
        consider(winProbability(pick, r.$1, r.$2), 0.15,
            '$team rotates (−15% attack, +10% conceded); plausibility assumed 15% — confirm in your VISA C line-up check');
      case ScenarioKind.strongerOpponent:
        final r = asHA(lx * 0.9, lo * 1.3);
        consider(winProbability(pick, r.$1, r.$2), 0.15,
            '$opp plays 30% above its recent level; plausibility assumed 15%');
      case ScenarioKind.defensiveCollapse:
        final r = asHA(lx, lo * 1.8);
        final plaus = concede3(team, hist);
        consider(winProbability(pick, r.$1, r.$2), plaus,
            '$team\'s defence collapses (opponent scoring ×1.8); plausibility ≈ ${_pct(plaus)} = share of recent games $team conceded 3+');
      case ScenarioKind.lateSurge:
        final r = (lh * 75 / 90 + lh * 15 / 90 * 1.8, la * 75 / 90 + la * 15 / 90 * 1.8);
        consider(winProbability(pick, r.$1, r.$2), 0.25, 'Both sides chase in the last 15\' (scoring ×1.8); plausibility assumed 25%');
      case ScenarioKind.lowProbabilityState:
        consider(winProbability(pick, lh + 0.15, la + 0.15), 0.2,
            'Penalties / own goals add unplanned goals (+0.15 each side); plausibility assumed 20%');
      case ScenarioKind.other:
        final r = asHA(lx * 0.9, lo * 1.3);
        consider(winProbability(pick, r.$1, r.$2), 0.15, 'Generic adverse swing against $team; plausibility assumed 15%');
    }
  }

  final drop = math.max(0.0, base - worstP);
  final damage = drop * worstPlaus;
  final severity = (worstP < 0.20 && worstPlaus >= 0.15) || damage >= 0.08
      ? Severity.critical
      : damage >= 0.05
          ? Severity.high
          : damage >= 0.025
              ? Severity.medium
              : Severity.low;
  final evidence = 'Goal-model stress test: $worstText. Chance falls from ${_pct(base)} to ${_pct(worstP)} '
      '(expected damage ${(damage * 100).toStringAsFixed(1)} points).${sufficient ? '' : ' Fewer than 8 recent matches for a team: evidence insufficient.'}';
  return sc.copyWith(evidence: evidence, severity: severity, evidenceSufficient: sufficient);
}

/// Builds the daily ~2.00 slip from APPROVED selections only.
(AccaCombo?, String) buildTwoOddsSlip(List<BuilderCandidate> approvedPool) {
  final r = AccumulatorBuilder().build(
    approvedPool,
    const BuilderRequest(targetOdds: 2.0, maxLegs: 3, minLegScore: 60, maxPerLeague: 2),
  );
  final best = r.best;
  if (best == null) return (null, 'NO QUALIFIED SELECTIONS. ${r.message}');
  final inRange = r.shortlist.where((c) => c.combinedOdds >= 2.0 && c.combinedOdds <= 2.6).toList()
    ..sort((a, b) => b.quality.compareTo(a.quality));
  if (inRange.isNotEmpty) {
    final c = inRange.first;
    return (c, '${c.legs.length}-leg slip at ${c.combinedOdds.toStringAsFixed(2)} from APPROVED selections only.');
  }
  if (r.targetReached) {
    return (best, 'Closest slip reaches ${best.combinedOdds.toStringAsFixed(2)} (no combination between 2.00 and 2.60).');
  }
  return (null, 'NO QUALIFIED SELECTIONS for a 2.00 slip. ${r.message}');
}
