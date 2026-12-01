import 'dart:math' as math;

import '../../domain/market.dart';

/// Poisson goal model used by the Daily 2-Odds scanner for the protocol's
/// "Mathematical Probability and Financial Validation" and the automated
/// VISA D stress test. Everything here is ENGINE-DERIVED and is labelled as
/// an estimate with a range, never as a certainty.

List<double> poissonPmf(double lambda, int max) {
  final out = List<double>.filled(max + 1, 0);
  out[0] = math.exp(-lambda);
  for (var k = 1; k <= max; k++) {
    out[k] = out[k - 1] * lambda / k;
  }
  return out;
}

/// Picks the Daily scanner can audit (all have real bookmaker odds).
enum DailyPick {
  home('home'),
  draw('draw'),
  away('away'),
  over25('over'),
  under25('under');

  const DailyPick(this.code);
  final String code;

  MarketSpec get spec => switch (this) {
        DailyPick.home || DailyPick.draw || DailyPick.away => MarketSpec(type: MarketType.matchResult, pick: code),
        DailyPick.over25 || DailyPick.under25 => MarketSpec(type: MarketType.overUnderGoals, pick: code, line: 2.5),
      };

  /// Does a final score settle this pick as a win?
  bool wins(int h, int a) => switch (this) {
        DailyPick.home => h > a,
        DailyPick.draw => h == a,
        DailyPick.away => h < a,
        DailyPick.over25 => h + a > 2,
        DailyPick.under25 => h + a < 3,
      };
}

/// Probability that [pick] wins from the current score ([h], [a]) when the
/// remaining goals are Poisson with means [remHome] and [remAway].
double winProbability(DailyPick pick, double remHome, double remAway, {int h = 0, int a = 0, int max = 10}) {
  final ph = poissonPmf(remHome, max), pa = poissonPmf(remAway, max);
  var p = 0.0, tot = 0.0;
  for (var x = 0; x <= max; x++) {
    for (var y = 0; y <= max; y++) {
      final q = ph[x] * pa[y];
      tot += q;
      if (pick.wins(h + x, a + y)) p += q;
    }
  }
  return tot == 0 ? 0 : p / tot;
}

/// Bookmaker probabilities with the margin removed (null if odds missing).
class FairMarket {
  const FairMarket({this.home, this.draw, this.away, this.over25, this.under25});
  final double? home, draw, away, over25, under25;

  double? of(DailyPick p) => switch (p) {
        DailyPick.home => home,
        DailyPick.draw => draw,
        DailyPick.away => away,
        DailyPick.over25 => over25,
        DailyPick.under25 => under25,
      };

  static FairMarket fromOdds({double? h, double? d, double? a, double? o, double? u}) {
    double? fh, fd, fa, fo, fu;
    if (h != null && d != null && a != null) {
      final s = 1 / h + 1 / d + 1 / a;
      fh = 1 / h / s;
      fd = 1 / d / s;
      fa = 1 / a / s;
    }
    if (o != null && u != null) {
      final s = 1 / o + 1 / u;
      fo = 1 / o / s;
      fu = 1 / u / s;
    }
    return FairMarket(home: fh, draw: fd, away: fa, over25: fo, under25: fu);
  }
}

/// Expected goals the bookmakers are pricing in, solved from the fair 1X2
/// and over/under 2.5 probabilities. Returns null without 1X2 odds.
(double, double)? impliedGoals(FairMarket f, {double fallbackTotal = 2.6}) {
  final ph = f.home, pa = f.away;
  if (ph == null || pa == null) return null;
  final target = ph - pa;

  double diffAt(double lh, double la) =>
      winProbability(DailyPick.home, lh, la, max: 8) - winProbability(DailyPick.away, lh, la, max: 8);

  double solveS(double total) {
    var lo = -total * 0.98, hi = total * 0.98;
    for (var i = 0; i < 24; i++) {
      final mid = (lo + hi) / 2;
      if (diffAt((total + mid) / 2, (total - mid) / 2) < target) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    return (lo + hi) / 2;
  }

  var total = fallbackTotal;
  final over = f.over25;
  if (over != null) {
    var lo = 0.6, hi = 6.5;
    for (var i = 0; i < 22; i++) {
      final mid = (lo + hi) / 2;
      final s = solveS(mid);
      if (winProbability(DailyPick.over25, (mid + s) / 2, (mid - s) / 2, max: 8) < over) {
        lo = mid;
      } else {
        hi = mid;
      }
    }
    total = (lo + hi) / 2;
  }
  final s = solveS(total);
  return (math.max(0.05, (total + s) / 2), math.max(0.05, (total - s) / 2));
}
