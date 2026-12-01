import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import '../../domain/enums.dart';
import '../../domain/match_data.dart';
import '../api/api_errors.dart';

/// Free public data from football-data.co.uk (no API key, no cost).
///
/// * Results files: full-time and half-time scores, corners, red cards and
///   bookmaker odds for 12 European leagues.
/// * `fixtures.csv`: upcoming matches with current bookmaker odds.
///
/// Limits (shown in the app): league matches only (no cup games), no goal
/// times, no line-ups and no injuries. Anything not in the files stays null
/// and is treated as UNKNOWN by the engine.
class FreeLeague {
  const FreeLeague(this.code, this.name, this.country);
  final String code;
  final String name;
  final String country;
}

const freeLeagues = <FreeLeague>[
  FreeLeague('E0', 'Premier League', 'England'),
  FreeLeague('E1', 'Championship', 'England'),
  FreeLeague('SP1', 'La Liga', 'Spain'),
  FreeLeague('I1', 'Serie A', 'Italy'),
  FreeLeague('D1', 'Bundesliga', 'Germany'),
  FreeLeague('F1', 'Ligue 1', 'France'),
  FreeLeague('N1', 'Eredivisie', 'Netherlands'),
  FreeLeague('P1', 'Primeira Liga', 'Portugal'),
  FreeLeague('B1', 'Pro League', 'Belgium'),
  FreeLeague('T1', 'Super Lig', 'Turkey'),
  FreeLeague('SC0', 'Premiership', 'Scotland'),
  FreeLeague('G1', 'Super League', 'Greece'),
];

FreeLeague? leagueByCode(String code) {
  for (final l in freeLeagues) {
    if (l.code == code) return l;
  }
  return null;
}

/// Bookmaker average odds for one upcoming fixture (null = not published).
class FreeOdds {
  const FreeOdds({this.home, this.draw, this.away, this.over25, this.under25});
  final double? home;
  final double? draw;
  final double? away;
  final double? over25;
  final double? under25;
}

class FreeFixture {
  const FreeFixture({
    required this.league,
    required this.kickoff,
    required this.homeTeam,
    required this.awayTeam,
    required this.odds,
  });
  final FreeLeague league;

  /// Kickoff instant in UTC (converted from UK local time in the file).
  final DateTime kickoff;
  final String homeTeam;
  final String awayTeam;
  final FreeOdds odds;

  String get ref => 'fduk|${league.code}|${kickoff.toIso8601String()}|$homeTeam|$awayTeam';
}

class FreeSnapshot {
  const FreeSnapshot({
    required this.fixtures,
    required this.results,
    required this.fetchedAt,
    required this.problems,
  });
  final List<FreeFixture> fixtures;

  /// Completed matches per league code, oldest first.
  final Map<String, List<HistoricalMatch>> results;
  final DateTime fetchedAt;

  /// Files that could not be loaded (shown to the user, never hidden).
  final List<String> problems;

  /// The team's most recent completed matches before [before], newest first.
  List<HistoricalMatch> history(String leagueCode, String team, DateTime before, {int last = 10}) {
    final list = results[leagueCode] ?? const <HistoricalMatch>[];
    final out = list.where((m) => m.sideOf(team) != null && m.date.isBefore(before)).toList()
      ..sort((a, b) => b.date.compareTo(a.date));
    return out.take(last).toList();
  }
}

const fduSource = 'football-data.co.uk';

/// Season code like "2627" for 2026/27; seasons start in July.
String seasonCode(int startYear) {
  String two(int y) => (y % 100).toString().padLeft(2, '0');
  return '${two(startYear)}${two(startYear + 1)}';
}

int seasonStartYear(DateTime utc) => utc.month >= 7 ? utc.year : utc.year - 1;

/// UK clocks: BST (UTC+1) from 01:00 UTC on the last Sunday of March to
/// 01:00 UTC on the last Sunday of October; GMT otherwise.
DateTime ukLocalToUtc(int y, int m, int d, int hh, int mm) {
  DateTime lastSunday(int year, int month) {
    var day = DateTime.utc(year, month + 1, 0); // last day of month
    while (day.weekday != DateTime.sunday) {
      day = day.subtract(const Duration(days: 1));
    }
    return DateTime.utc(year, month, day.day, 1);
  }

  final asGmt = DateTime.utc(y, m, d, hh, mm);
  final bstStart = lastSunday(y, 3), bstEnd = lastSunday(y, 10);
  final inBst = !asGmt.isBefore(bstStart.add(const Duration(hours: 1))) && asGmt.isBefore(bstEnd.add(const Duration(hours: 1)));
  return inBst ? asGmt.subtract(const Duration(hours: 1)) : asGmt;
}

/// Splits a football-data.co.uk CSV (no quoted commas) into header->value rows.
List<Map<String, String>> parseCsvRows(String text) {
  final lines = text
      .replaceFirst('﻿', '')
      .split(RegExp(r'\r?\n'))
      .where((l) => l.replaceAll(',', '').trim().isNotEmpty)
      .toList();
  if (lines.isEmpty) return const [];
  final header = lines.first.split(',').map((h) => h.trim()).toList();
  final rows = <Map<String, String>>[];
  for (final line in lines.skip(1)) {
    final cells = line.split(',');
    final row = <String, String>{};
    for (var i = 0; i < header.length; i++) {
      if (header[i].isEmpty) continue;
      row[header[i]] = i < cells.length ? cells[i].trim() : '';
    }
    rows.add(row);
  }
  return rows;
}

DateTime? _date(String? s) {
  final m = RegExp(r'^(\d{1,2})/(\d{1,2})/(\d{2,4})$').firstMatch(s ?? '');
  if (m == null) return null;
  var y = int.parse(m.group(3)!);
  if (y < 100) y += 2000;
  return DateTime.utc(y, int.parse(m.group(2)!), int.parse(m.group(1)!));
}

int? _int(String? s) => int.tryParse((s ?? '').trim());

double? _odds(Map<String, String> r, List<String> cols) {
  for (final c in cols) {
    final v = double.tryParse((r[c] ?? '').trim());
    if (v != null && v > 1.0) return v;
  }
  return null;
}

/// Parses a results file into completed matches (rows without a score are skipped).
List<HistoricalMatch> parseResults(String text, FreeLeague league, String sourceUrl) {
  final out = <HistoricalMatch>[];
  for (final r in parseCsvRows(text)) {
    final day = _date(r['Date']);
    final home = r['HomeTeam'] ?? '', away = r['AwayTeam'] ?? '';
    final fh = _int(r['FTHG']), fa = _int(r['FTAG']);
    if (day == null || home.isEmpty || away.isEmpty || fh == null || fa == null) continue;
    final t = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(r['Time'] ?? '');
    final ko = t == null
        ? ukLocalToUtc(day.year, day.month, day.day, 15, 0)
        : ukLocalToUtc(day.year, day.month, day.day, int.parse(t.group(1)!), int.parse(t.group(2)!));
    out.add(HistoricalMatch(
      date: ko,
      homeTeam: home,
      awayTeam: away,
      competition: '${league.country} ${league.name}',
      ftHome: fh,
      ftAway: fa,
      htHome: _int(r['HTHG']),
      htAway: _int(r['HTAG']),
      // Goal order is not in these files: it stays unknown (null), never assumed.
      goalSequence: null,
      cornersHome: _int(r['HC']),
      cornersAway: _int(r['AC']),
      redCardsHome: _int(r['HR']),
      redCardsAway: _int(r['AR']),
      source: sourceUrl,
      origin: DataOrigin.verifiedApi,
    ));
  }
  out.sort((a, b) => a.date.compareTo(b.date));
  return out;
}

/// Parses fixtures.csv into upcoming fixtures for the supported leagues.
List<FreeFixture> parseFixtures(String text) {
  final out = <FreeFixture>[];
  for (final r in parseCsvRows(text)) {
    final league = leagueByCode(r['Div'] ?? '');
    final day = _date(r['Date']);
    final home = r['HomeTeam'] ?? '', away = r['AwayTeam'] ?? '';
    final t = RegExp(r'^(\d{1,2}):(\d{2})$').firstMatch(r['Time'] ?? '');
    // A fixture without a published kickoff time is skipped rather than guessed.
    if (league == null || day == null || home.isEmpty || away.isEmpty || t == null) continue;
    out.add(FreeFixture(
      league: league,
      kickoff: ukLocalToUtc(day.year, day.month, day.day, int.parse(t.group(1)!), int.parse(t.group(2)!)),
      homeTeam: home,
      awayTeam: away,
      odds: FreeOdds(
        home: _odds(r, ['AvgH', 'B365H', 'PSH']),
        draw: _odds(r, ['AvgD', 'B365D', 'PSD']),
        away: _odds(r, ['AvgA', 'B365A', 'PSA']),
        over25: _odds(r, ['Avg>2.5', 'B365>2.5', 'P>2.5']),
        under25: _odds(r, ['Avg<2.5', 'B365<2.5', 'P<2.5']),
      ),
    ));
  }
  out.sort((a, b) => a.kickoff.compareTo(b.kickoff));
  return out;
}

/// Downloads fixtures plus this season's and last season's results.
class FootballDataUk {
  FootballDataUk({http.Client? client, DateTime Function()? clock, this.timeout = const Duration(seconds: 25)})
      : _client = client ?? http.Client(),
        _clock = clock ?? (() => DateTime.now().toUtc());

  static const base = 'https://www.football-data.co.uk';
  final http.Client _client;
  final DateTime Function() _clock;
  final Duration timeout;

  Future<String> _get(String url) async {
    http.Response res;
    try {
      res = await _client.get(Uri.parse(url), headers: {'User-Agent': 'MathBetAI/1.0'}).timeout(timeout);
    } on TimeoutException {
      throw const ApiNetworkException('football-data.co.uk timed out.');
    } on SocketException catch (e) {
      throw ApiNetworkException('Network unavailable: ${e.message}');
    } on http.ClientException catch (e) {
      throw ApiNetworkException('Network error: ${e.message}');
    }
    if (res.statusCode >= 400) {
      throw ApiHttpException(res.statusCode, 'football-data.co.uk returned HTTP ${res.statusCode} for $url');
    }
    final body = res.body;
    if (body.trimLeft().startsWith('<')) {
      throw ApiDataException('Expected a CSV file but received a web page from $url');
    }
    return body;
  }

  Future<FreeSnapshot> load({void Function(String message)? onProgress}) async {
    final now = _clock();
    final start = seasonStartYear(now);
    final seasons = [seasonCode(start), seasonCode(start - 1)];
    final problems = <String>[];

    onProgress?.call('Downloading upcoming fixtures and odds…');
    // Fixtures are essential: without them there is nothing to audit.
    final fixtures = parseFixtures(await _get('$base/fixtures.csv'));

    final results = <String, List<HistoricalMatch>>{};
    var done = 0;
    for (final lg in freeLeagues) {
      final all = <HistoricalMatch>[];
      for (final s in seasons) {
        final url = '$base/mmz4281/$s/${lg.code}.csv';
        try {
          all.addAll(parseResults(await _get(url), lg, url));
        } on ApiException catch (e) {
          problems.add('${lg.country} ${lg.name} $s: ${e.message}');
        }
      }
      all.sort((a, b) => a.date.compareTo(b.date));
      results[lg.code] = all;
      done++;
      onProgress?.call('Downloaded results for $done of ${freeLeagues.length} leagues…');
    }
    return FreeSnapshot(fixtures: fixtures, results: results, fetchedAt: _clock(), problems: problems);
  }
}
