import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../../builder/accumulator_builder.dart';
import '../../core/theme.dart';
import '../../core/time.dart';
import '../../data/api/api_errors.dart';
import '../../data/free/football_data_uk.dart';
import '../../domain/enums.dart';
import '../../domain/selection.dart';
import '../../engine/daily/daily_planner.dart';
import '../../state/providers.dart';
import '../widgets/common.dart';
import 'visa_report_screen.dart';

/// DAILY 2-ODDS — scans free fixtures, runs KING'S VISA A, B and D
/// automatically, asks you for VISA C, and builds a ~2.00 slip from
/// APPROVED selections only. Returns NO QUALIFIED SELECTIONS rather than
/// lowering the standard.
class DailyScreen extends ConsumerStatefulWidget {
  const DailyScreen({super.key});
  @override
  ConsumerState<DailyScreen> createState() => _DailyScreenState();
}

class _DailyScreenState extends ConsumerState<DailyScreen> {
  bool _tomorrow = false;
  bool _requireEv = true;
  bool _busy = false;
  String _status = '';
  String? _error;
  FreeSnapshot? _snap;
  DailyPlan? _plan;
  bool _showWatch = false;
  bool _showRemoved = false;

  /// Candidate key → saved selection id (after your VISA C check).
  final Map<String, int> _saved = {};

  String get _dateKey => EatTime.dateKey(DateTime.now().toUtc().add(Duration(days: _tomorrow ? 1 : 0)));

  String _key(DailyCandidate c) => '${c.fixture.ref}|${c.pick.name}';

  Future<void> _scan() async {
    setState(() {
      _busy = true;
      _error = null;
      _status = 'Starting…';
    });
    try {
      final snap = _snap ??
          await FootballDataUk().load(onProgress: (m) {
            if (mounted) setState(() => _status = m);
          });
      _snap = snap;
      _replan();
    } on ApiException catch (e) {
      _error = e.message;
    } catch (e) {
      _error = 'Unexpected error while loading free data: $e';
    }
    if (mounted) setState(() => _busy = false);
  }

  void _replan() {
    final snap = _snap;
    if (snap == null) return;
    final settings = ref.read(settingsProvider).value ?? const AppSettings();
    final planner = DailyPlanner(
      engine: ref.read(engineProvider),
      requirePositiveEv: _requireEv,
      includeEnglish: settings.includeEnglishLeagues,
    );
    setState(() => _plan = planner.plan(snap, _dateKey));
  }

  Future<void> _check(DailyCandidate c) async {
    final checks = await showModalBottomSheet<List<StructuralCheck>>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppColors.graphite,
      builder: (_) => _VisaCSheet(candidate: c),
    );
    if (checks == null) return;
    final ctl = ref.read(selectionsProvider.notifier);
    final existing = _saved[_key(c)];
    final sel = c.selection.copyWith(id: existing, checks: checks);
    final id = await ctl.save(sel);
    final report = await ctl.audit(id);
    if (!mounted) return;
    setState(() => _saved[_key(c)] = id);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text('${c.selection.matchLabel}: ${report.verdict.label}'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final plan = _plan;
    final saved = ref.watch(selectionsProvider).value ?? const <AuditedSelection>[];
    final byId = {for (final a in saved) a.selection.id: a};
    final settings = ref.watch(settingsProvider).value ?? const AppSettings();

    // Today's APPROVED pool (from your checked daily selections).
    final pool = saved
        .where((a) =>
            a.selection.matchRef.startsWith('fduk|') &&
            a.selection.kickoff != null &&
            EatTime.dateKey(a.selection.kickoff!) == _dateKey &&
            a.selection.kickoff!.isAfter(DateTime.now().toUtc()) &&
            (settings.includeEnglishLeagues || !isEnglishLeague(a.selection)))
        .map((a) => BuilderCandidate(a.selection, a.audit))
        .toList();
    final (slip, slipMsg) = buildTwoOddsSlip(pool);

    return ListView(padding: const EdgeInsets.all(12), children: [
      SectionCard(
        title: "KING'S VISA daily 2-odds",
        icon: Icons.verified_outlined,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text(
            'Free data: football-data.co.uk (12 European leagues, league matches only). '
            'VISA A, B and D run automatically. VISA C needs your check of line-ups, injuries, '
            'motivation and red-card exposure — that data is not free, and UNKNOWN is never a pass.',
            style: TextStyle(color: AppColors.muted, fontSize: 12),
          ),
          const SizedBox(height: 8),
          Wrap(spacing: 6, children: [
            ChoiceChip(
              label: const Text('Today'),
              selected: !_tomorrow,
              onSelected: (_) {
                setState(() => _tomorrow = false);
                _replan();
              },
            ),
            ChoiceChip(
              label: const Text('Tomorrow'),
              selected: _tomorrow,
              onSelected: (_) {
                setState(() => _tomorrow = true);
                _replan();
              },
            ),
          ]),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            value: _requireEv,
            title: const Text('Require positive expected value', style: TextStyle(fontSize: 13)),
            subtitle: const Text('Protocol rule. Turning it off lowers the standard.', style: TextStyle(fontSize: 11)),
            onChanged: (v) {
              setState(() => _requireEv = v);
              _replan();
            },
          ),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: _busy ? null : _scan,
              icon: const Icon(Icons.radar),
              label: Text(_snap == null ? 'SCAN FIXTURES (FREE DATA)' : 'RE-RUN VISA ON LOADED DATA'),
            ),
          ),
          if (_snap != null)
            TextButton(
              onPressed: _busy
                  ? null
                  : () {
                      _snap = null;
                      _scan();
                    },
              child: Text('Download fresh data (loaded ${EatTime.ago(_snap!.fetchedAt)})'),
            ),
          if (_busy) ...[const LinearProgressIndicator(), Text(_status, style: const TextStyle(fontSize: 12))],
          if (_error != null) ErrorBanner(_error!),
          for (final p in _snap?.problems ?? const <String>[])
            ErrorBanner(p, color: AppColors.watch, icon: Icons.warning_amber),
        ]),
      ),
      _slipCard(slip, slipMsg),
      if (plan != null) ..._planSections(plan, byId),
      const Padding(
        padding: EdgeInsets.all(8),
        child: Text(
          'No guarantees. APPROVED means no failure pathway was found in the recorded evidence, '
          'not that the bet will win. Estimated probabilities are model estimates with a range. 18+ only.',
          style: TextStyle(color: AppColors.muted, fontSize: 11),
        ),
      ),
    ]);
  }

  Widget _slipCard(AccaCombo? slip, String msg) => SectionCard(
        title: 'Slip for ${_tomorrow ? 'tomorrow' : 'today'} ($_dateKey)',
        icon: Icons.receipt_long,
        child: slip == null
            ? Text(msg, style: const TextStyle(fontWeight: FontWeight.w700))
            : Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Total odds ${slip.combinedOdds.toStringAsFixed(2)}',
                    style: const TextStyle(color: AppColors.gold, fontSize: 20, fontWeight: FontWeight.w800)),
                Text(msg, style: const TextStyle(color: AppColors.muted, fontSize: 12)),
                const SizedBox(height: 6),
                for (final l in slip.legs)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(l.label),
                    subtitle: Text('${l.selection.league} · ${EatTime.format(l.selection.kickoff)}'),
                    trailing: Text((l.selection.odds ?? 0).toStringAsFixed(2),
                        style: const TextStyle(fontWeight: FontWeight.w800)),
                    onTap: () => Navigator.push(
                        context, MaterialPageRoute(builder: (_) => VisaReportScreen(selectionId: l.selection.id!))),
                  ),
                for (final w in slip.warnings) ErrorBanner(w, color: AppColors.watch, icon: Icons.link),
                Text('Bookmaker-implied chance of the whole slip: ${(slip.bookmakerImplied * 100).toStringAsFixed(0)}% '
                    '(includes margin; legs are assumed independent only because they are different matches).',
                    style: const TextStyle(color: AppColors.muted, fontSize: 11)),
              ]),
      );

  List<Widget> _planSections(DailyPlan plan, Map<int?, AuditedSelection> byId) {
    final ready = plan.of(DailyStatus.ready);
    final watch = plan.of(DailyStatus.watch);
    final removed = plan.of(DailyStatus.removed);
    return [
      SectionCard(
        title: 'Scan summary',
        icon: Icons.analytics_outlined,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          KV('Fixtures', '${plan.fixturesConsidered}${plan.skippedEnglish > 0 ? ' (+${plan.skippedEnglish} English skipped — enable in Settings)' : ''}'),
          KV('Selections audited', '${plan.candidates.length}'),
          KV('Awaiting your VISA C', '${ready.length}', valueColor: AppColors.pass),
          KV('WATCH (removed from slips)', '${watch.length}', valueColor: AppColors.watch),
          KV('REMOVED', '${removed.length}', valueColor: AppColors.fail),
          if (ready.isEmpty)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text('NO QUALIFIED SELECTIONS passed the automatic gates for this day.',
                  style: TextStyle(fontWeight: FontWeight.w800)),
            ),
        ]),
      ),
      if (ready.isNotEmpty)
        SectionCard(
          title: 'Passed A, B, D — do your VISA C check',
          icon: Icons.fact_check_outlined,
          child: Column(children: [for (final c in ready) _candidateTile(c, byId)]),
        ),
      if (ready.isNotEmpty || watch.isNotEmpty) _matrix([...ready, ...watch], byId),
      SectionCard(
        title: 'WATCH (${watch.length})',
        icon: Icons.visibility_outlined,
        trailing: TextButton(
            onPressed: () => setState(() => _showWatch = !_showWatch), child: Text(_showWatch ? 'Hide' : 'Show')),
        child: !_showWatch
            ? const Text('Warning signals in VISA B or D. Removed from accumulators.',
                style: TextStyle(color: AppColors.muted, fontSize: 12))
            : Column(children: [for (final c in watch) _reasonTile(c)]),
      ),
      SectionCard(
        title: 'REMOVED (${removed.length})',
        icon: Icons.block,
        trailing: TextButton(
            onPressed: () => setState(() => _showRemoved = !_showRemoved), child: Text(_showRemoved ? 'Hide' : 'Show')),
        child: !_showRemoved
            ? Text(_topReasons(removed), style: const TextStyle(color: AppColors.muted, fontSize: 12))
            : Column(children: [for (final c in removed.take(150)) _reasonTile(c)]),
      ),
    ];
  }

  String _topReasons(List<DailyCandidate> removed) {
    final counts = <String, int>{};
    for (final c in removed) {
      final k = c.reason.split(':').first;
      counts[k] = (counts[k] ?? 0) + 1;
    }
    final list = counts.entries.toList()..sort((a, b) => b.value.compareTo(a.value));
    return list.take(6).map((e) => '${e.key}: ${e.value}').join(' · ');
  }

  Widget _candidateTile(DailyCandidate c, Map<int?, AuditedSelection> byId) {
    final id = _saved[_key(c)];
    final audited = id == null ? null : byId[id];
    final r = audited?.audit ?? c.report;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(
              child: Text(c.selection.matchLabel, style: const TextStyle(fontWeight: FontWeight.w700)),
            ),
            Text((c.selection.odds ?? 0).toStringAsFixed(2),
                style: const TextStyle(color: AppColors.gold, fontWeight: FontWeight.w800, fontSize: 16)),
          ]),
          Text('${c.fixture.league.country} ${c.fixture.league.name} · ${EatTime.format(c.fixture.kickoff)}',
              style: const TextStyle(color: AppColors.muted, fontSize: 11)),
          const SizedBox(height: 4),
          Text(c.marketLabel, style: const TextStyle(fontSize: 13)),
          const SizedBox(height: 6),
          Wrap(spacing: 4, runSpacing: 4, children: [
            OutcomeChip('A', r.visaA.outcome),
            OutcomeChip('B', r.visaB.outcome),
            OutcomeChip('C', r.visaC.outcome),
            OutcomeChip('D', r.visaD.outcome),
            if (audited != null) VerdictChip(audited.verdict, dense: true),
          ]),
          if (c.value != null) ...[
            const SizedBox(height: 4),
            Text(c.value!.summary, style: const TextStyle(color: AppColors.muted, fontSize: 11)),
          ],
          Text('Most credible failure: ${r.primaryRisk}', style: const TextStyle(fontSize: 11)),
          Row(children: [
            TextButton.icon(
              onPressed: () => _check(c),
              icon: const Icon(Icons.checklist),
              label: Text(id == null ? 'VISA C CHECK' : 'EDIT VISA C'),
            ),
            if (id != null)
              TextButton(
                onPressed: () =>
                    Navigator.push(context, MaterialPageRoute(builder: (_) => VisaReportScreen(selectionId: id))),
                child: const Text('FULL REPORT'),
              ),
          ]),
        ]),
      ),
    );
  }

  Widget _reasonTile(DailyCandidate c) => ListTile(
        dense: true,
        contentPadding: EdgeInsets.zero,
        title: Text('${c.selection.matchLabel} — ${c.marketLabel}', style: const TextStyle(fontSize: 12)),
        subtitle: Text(c.reason, style: const TextStyle(fontSize: 11, color: AppColors.muted)),
        trailing: Text(c.selection.odds?.toStringAsFixed(2) ?? '—'),
      );

  Widget _matrix(List<DailyCandidate> list, Map<int?, AuditedSelection> byId) {
    String o(VisaOutcome x) => x.label;
    return SectionCard(
      title: "KING'S VISA completion matrix",
      icon: Icons.grid_on,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: DataTable(
          columnSpacing: 12,
          headingRowHeight: 32,
          dataRowMinHeight: 28,
          dataRowMaxHeight: 40,
          columns: const [
            DataColumn(label: Text('Fixture')),
            DataColumn(label: Text('Market')),
            DataColumn(label: Text('Odds')),
            DataColumn(label: Text('A')),
            DataColumn(label: Text('B')),
            DataColumn(label: Text('C')),
            DataColumn(label: Text('D')),
            DataColumn(label: Text('Prob.')),
            DataColumn(label: Text('EV')),
            DataColumn(label: Text('Verdict')),
          ],
          rows: [
            for (final c in list)
              () {
                final id = _saved[_key(c)];
                final a = id == null ? null : byId[id];
                final r = a?.audit ?? c.report;
                final v = c.value;
                final verdict = c.status == DailyStatus.watch
                    ? 'WATCH'
                    : (a?.verdict?.label ?? 'AWAITING C');
                return DataRow(cells: [
                  DataCell(Text(c.selection.matchLabel, style: const TextStyle(fontSize: 11))),
                  DataCell(Text(c.marketLabel, style: const TextStyle(fontSize: 11))),
                  DataCell(Text(c.selection.odds?.toStringAsFixed(2) ?? '—')),
                  DataCell(Text(o(r.visaA.outcome))),
                  DataCell(Text(o(r.visaB.outcome))),
                  DataCell(Text(o(r.visaC.outcome))),
                  DataCell(Text(o(r.visaD.outcome))),
                  DataCell(Text(v == null ? '—' : '${(v.estimate * 100).toStringAsFixed(0)}%')),
                  DataCell(Text(v == null ? '—' : '${v.ev >= 0 ? '+' : ''}${(v.ev * 100).toStringAsFixed(1)}%')),
                  DataCell(Text(verdict, style: const TextStyle(fontWeight: FontWeight.w700))),
                ]);
              }(),
          ],
        ),
      ),
    );
  }
}

/// Your VISA C check for the four factors the free data cannot verify.
class _VisaCSheet extends StatefulWidget {
  const _VisaCSheet({required this.candidate});
  final DailyCandidate candidate;
  @override
  State<_VisaCSheet> createState() => _VisaCSheetState();
}

class _VisaCSheetState extends State<_VisaCSheet> {
  late final Map<StructuralFactor, CheckStatus> _status;
  late final Map<StructuralFactor, TextEditingController> _notes;
  String? _problem;

  @override
  void initState() {
    super.initState();
    final sel = widget.candidate.selection;
    _status = {for (final f in userCheckFactors) f: sel.check(f).status};
    _notes = {for (final f in userCheckFactors) f: TextEditingController(text: sel.check(f).evidence)};
  }

  @override
  void dispose() {
    for (final c in _notes.values) {
      c.dispose();
    }
    super.dispose();
  }

  String _hint(StructuralFactor f) => switch (f) {
        StructuralFactor.lineups => 'e.g. Expected XI confirmed on club account; no surprise rotation.',
        StructuralFactor.injuriesSuspensions => 'e.g. No key absences; top scorer fit.',
        StructuralFactor.motivation => 'e.g. League match, both teams need points.',
        _ => 'Your assessment of red-card risk for this market.',
      };

  void _save() {
    for (final f in userCheckFactors) {
      if (_status[f] == CheckStatus.notAssessed || _notes[f]!.text.trim().isEmpty) {
        setState(() => _problem = '${f.title}: choose a status and write your evidence. UNKNOWN is never a pass.');
        return;
      }
    }
    final sel = widget.candidate.selection;
    final checks = [
      for (final c in sel.checks)
        userCheckFactors.contains(c.factor)
            ? c.copyWith(status: _status[c.factor], evidence: _notes[c.factor]!.text.trim(), origin: DataOrigin.userEntered)
            : c,
    ];
    Navigator.pop(context, checks);
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.candidate;
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.of(context).viewInsets.bottom),
      child: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('VISA C — your structural check',
                style: TextStyle(color: AppColors.gold, fontWeight: FontWeight.w800, fontSize: 16)),
            Text('${c.selection.matchLabel} · ${c.marketLabel} @ ${c.selection.odds?.toStringAsFixed(2)}',
                style: const TextStyle(fontSize: 12)),
            const Text('Check line-ups and team news (club channels, reliable reporters) before kickoff.',
                style: TextStyle(color: AppColors.muted, fontSize: 11)),
            for (final f in userCheckFactors) ...[
              const SizedBox(height: 12),
              Text(f.title, style: const TextStyle(fontWeight: FontWeight.w700)),
              Wrap(spacing: 6, children: [
                for (final st in [CheckStatus.clear, CheckStatus.concern, CheckStatus.critical])
                  ChoiceChip(
                    label: Text(st.label),
                    selected: _status[f] == st,
                    onSelected: (_) => setState(() => _status[f] = st),
                  ),
              ]),
              const SizedBox(height: 4),
              TextField(
                controller: _notes[f],
                maxLines: 3,
                minLines: 1,
                decoration: InputDecoration(hintText: _hint(f)),
              ),
            ],
            const SizedBox(height: 8),
            const Text('CONCERN → WATCH (removed from slips). CRITICAL → REJECTED.',
                style: TextStyle(color: AppColors.muted, fontSize: 11)),
            if (_problem != null) ErrorBanner(_problem!),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: FilledButton(onPressed: _save, child: const Text('SAVE & RUN KING\'S VISA')),
            ),
          ]),
        ),
      ),
    );
  }
}
