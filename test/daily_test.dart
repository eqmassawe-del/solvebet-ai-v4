import 'package:flutter_test/flutter_test.dart';
import 'package:mathbetai/builder/accumulator_builder.dart';
import 'package:mathbetai/core/time.dart';
import 'package:mathbetai/data/free/football_data_uk.dart';
import 'package:mathbetai/domain/enums.dart';
import 'package:mathbetai/domain/match_data.dart';
import 'package:mathbetai/domain/selection.dart';
import 'package:mathbetai/engine/daily/daily_planner.dart';
import 'package:mathbetai/engine/daily/goal_model.dart';
import 'package:mathbetai/engine/kings_visa_engine.dart';

// Test data below is labelled with the SYN prefix and only used in tests.
final now = DateTime.utc(2026, 11, 30, 6, 0);

HistoricalMatch _m(DateTime d, String h, String a, int hg, int ag, {int hr = 0, int ar = 0}) => HistoricalMatch(
      date: d,
      homeTeam: h,
      awayTeam: a,
      competition: 'SYN League',
      ftHome: hg,
      ftAway: ag,
      htHome: hg ~/ 2,
      htAway: ag ~/ 2,
      redCardsHome: hr,
      redCardsAway: ar,
      source: 'test',
      origin: DataOrigin.verifiedApi,
    );

/// A strong home side (wins at home 3-0 / 2-0) against a weak away side.
FreeSnapshot _snapshot({required FreeOdds odds}) {
  final results = <HistoricalMatch>[];
  for (var i = 0; i < 12; i++) {
    final d = now.subtract(Duration(days: 4 + i * 7));
    results.add(i.isEven
        ? _m(d, 'SYN Strong', 'SYN Opp$i', 3, 0)
        : _m(d, 'SYN Opp$i', 'SYN Strong', 0, 2));
    results.add(i.isEven
        ? _m(d, 'SYN Other$i', 'SYN Weak', 2, 0)
        : _m(d, 'SYN Weak', 'SYN Other$i', 0, 2));
  }
  results.sort((a, b) => a.date.compareTo(b.date));
  final fx = FreeFixture(
    league: freeLeagues.firstWhere((l) => l.code == 'SP1'),
    kickoff: now.add(const Duration(hours: 10)),
    homeTeam: 'SYN Strong',
    awayTeam: 'SYN Weak',
    odds: odds,
  );
  return FreeSnapshot(fixtures: [fx], results: {'SP1': results}, fetchedAt: now, problems: const []);
}

void main() {
  group('free data parsing', () {
    test('UK local time converts to UTC (GMT in winter, BST in summer)', () {
      expect(ukLocalToUtc(2026, 11, 30, 15, 0), DateTime.utc(2026, 11, 30, 15, 0));
      expect(ukLocalToUtc(2026, 8, 15, 15, 0), DateTime.utc(2026, 8, 15, 14, 0));
    });

    test('fixtures.csv parses odds and skips rows without a kickoff time', () {
      const csv = '﻿Div,Date,Time,HomeTeam,AwayTeam,AvgH,AvgD,AvgA,Avg>2.5,Avg<2.5\r\n'
          'SP1,30/11/2026,20:00,SYN A,SYN B,1.50,4.20,6.50,1.80,2.05\r\n'
          'SP1,30/11/2026,,SYN C,SYN D,2.00,3.40,3.60,1.90,1.95\r\n'
          'XX9,30/11/2026,20:00,SYN E,SYN F,2.00,3.40,3.60,1.90,1.95\r\n';
      final f = parseFixtures(csv);
      expect(f, hasLength(1));
      expect(f.first.odds.home, 1.50);
      expect(f.first.odds.under25, 2.05);
      expect(f.first.kickoff, DateTime.utc(2026, 11, 30, 20, 0));
    });

    test('results keep missing fields null (goal order is never assumed)', () {
      const csv = 'Div,Date,Time,HomeTeam,AwayTeam,FTHG,FTAG,HTHG,HTAG,HC,AC,HR,AR\n'
          'SP1,01/11/2026,15:00,SYN A,SYN B,3,1,1,0,,,0,1\n'
          'SP1,08/11/2026,15:00,SYN B,SYN A,,,,,,,,\n';
      final r = parseResults(csv, freeLeagues.first, 'test');
      expect(r, hasLength(1));
      expect(r.first.goalSequence, isNull);
      expect(r.first.cornersHome, isNull);
      expect(r.first.redCardsAway, 1);
      expect(r.first.origin, DataOrigin.verifiedApi);
    });

    test('season code', () {
      expect(seasonCode(2026), '2627');
      expect(seasonStartYear(DateTime.utc(2026, 11, 30)), 2026);
      expect(seasonStartYear(DateTime.utc(2027, 3, 1)), 2026);
    });
  });

  group('goal model', () {
    test('probabilities of complementary picks add up to 1', () {
      final h = winProbability(DailyPick.home, 1.6, 1.1);
      final d = winProbability(DailyPick.draw, 1.6, 1.1);
      final a = winProbability(DailyPick.away, 1.6, 1.1);
      expect(h + d + a, closeTo(1, 1e-9));
      expect(winProbability(DailyPick.over25, 1.6, 1.1) + winProbability(DailyPick.under25, 1.6, 1.1),
          closeTo(1, 1e-9));
    });

    test('bookmaker-implied goals recover the true goal rates', () {
      const lh = 1.7, la = 1.0;
      final fair = FairMarket(
        home: winProbability(DailyPick.home, lh, la),
        draw: winProbability(DailyPick.draw, lh, la),
        away: winProbability(DailyPick.away, lh, la),
        over25: winProbability(DailyPick.over25, lh, la),
        under25: winProbability(DailyPick.under25, lh, la),
      );
      final g = impliedGoals(fair)!;
      expect(g.$1, closeTo(lh, 0.02));
      expect(g.$2, closeTo(la, 0.02));
    });

    test('an early goal against the favourite lowers its chance', () {
      final base = winProbability(DailyPick.home, 1.8, 0.8);
      final after = winProbability(DailyPick.home, 1.8 * 78 / 90, 0.8 * 78 / 90, a: 1);
      expect(after, lessThan(base));
    });
  });

  group('daily planner', () {
    final engine = KingsVisaEngine(clock: () => now);

    test('nothing is APPROVED before your VISA C check', () {
      final snap = _snapshot(odds: const FreeOdds(home: 1.45, draw: 4.5, away: 7.5, over25: 1.75, under25: 2.10));
      final plan = DailyPlanner(engine: engine, requirePositiveEv: false).plan(snap, EatTime.dateKey(now.add(const Duration(hours: 10))));
      expect(plan.candidates, hasLength(DailyPick.values.length));
      for (final c in plan.candidates) {
        expect(c.report.verdict, isNot(FinalVerdict.approved));
        expect(c.report.visaC.outcome, VisaOutcome.unknown, reason: 'line-ups/injuries/motivation need your check');
      }
    });

    test('automatic VISA D assesses every scenario including the red card', () {
      final snap = _snapshot(odds: const FreeOdds(home: 1.45, draw: 4.5, away: 7.5, over25: 1.75, under25: 2.10));
      final plan = DailyPlanner(engine: engine, requirePositiveEv: false).plan(snap, EatTime.dateKey(now.add(const Duration(hours: 10))));
      final home = plan.candidates.firstWhere((c) => c.pick == DailyPick.home);
      expect(home.selection.scenarios.any((s) => s.kind == ScenarioKind.earlyRedCard), isTrue);
      expect(home.selection.scenarios.every((s) => s.assessed && s.evidence.isNotEmpty), isTrue);
      expect(home.report.visaA.outcome, VisaOutcome.pass);
    });

    test('with the positive-EV rule, every ready pick has EV >= 0', () {
      final snap = _snapshot(odds: const FreeOdds(home: 1.45, draw: 4.5, away: 7.5, over25: 1.75, under25: 2.10));
      final plan = DailyPlanner(engine: engine).plan(snap, EatTime.dateKey(now.add(const Duration(hours: 10))));
      for (final c in plan.of(DailyStatus.ready)) {
        expect(c.value!.ev, greaterThanOrEqualTo(0));
      }
    });

    test('after a clear VISA C check, the slip uses APPROVED legs only', () {
      final snap = _snapshot(odds: const FreeOdds(home: 1.45, draw: 4.5, away: 7.5, over25: 1.75, under25: 2.10));
      final plan = DailyPlanner(engine: engine, requirePositiveEv: false).plan(snap, EatTime.dateKey(now.add(const Duration(hours: 10))));
      final pool = <BuilderCandidate>[];
      var id = 1;
      for (final c in plan.candidates) {
        final checks = [
          for (final ch in c.selection.checks)
            userCheckFactors.contains(ch.factor)
                ? ch.copyWith(status: CheckStatus.clear, evidence: 'SYN test check', origin: DataOrigin.userEntered)
                : ch,
        ];
        final sel = c.selection.copyWith(id: id++, checks: checks);
        pool.add(BuilderCandidate(sel, engine.audit(sel)));
      }
      final (slip, msg) = buildTwoOddsSlip(pool);
      if (slip != null) {
        for (final leg in slip.legs) {
          expect(leg.report!.verdict, FinalVerdict.approved);
        }
        expect(slip.legs.map((l) => l.matchKey).toSet().length, slip.legs.length);
      } else {
        expect(msg, contains('NO QUALIFIED SELECTIONS'));
      }
    });
  });
}
