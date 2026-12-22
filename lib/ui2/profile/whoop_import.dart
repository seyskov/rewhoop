import 'package:flutter/material.dart';

import '../../integrations/whoop/whoop_import_controller.dart';
import '../../integrations/whoop/whoop_mobile_import.dart';
import '../../integrations/whoop/whoop_models.dart';
import '../../l10n/app_localizations.dart';

class WhoopImportScreen extends StatefulWidget {
  const WhoopImportScreen({super.key});
  @override
  State<WhoopImportScreen> createState() => _WhoopImportScreenState();
}

class _WhoopImportScreenState extends State<WhoopImportScreen> {
  final _service = WhoopMobileImport.instance;
  final _origin = TextEditingController();
  final _pairingKey = TextEditingController();
  DateTime _start = DateTime(2010);
  bool _busy = false;
  bool _actionFailed = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    await _service.initialize();
    if (!mounted) return;
    _origin.text = _service.baseUrl;
    setState(() => _start = _service.historyStart.toLocal());
  }

  @override
  void dispose() {
    _origin.dispose();
    _pairingKey.dispose();
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _actionFailed = false;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _actionFailed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _kind(WhoopCollection kind, AppLocalizations l) => switch (kind) {
    WhoopCollection.cycles => l.whoopCycles,
    WhoopCollection.recoveries => l.whoopRecovery,
    WhoopCollection.sleeps => l.whoopSleep,
    WhoopCollection.workouts => l.whoopWorkouts,
  };

  String _phase(WhoopImportPhase phase, AppLocalizations l) => switch (phase) {
    WhoopImportPhase.disabled => l.whoopDisconnected,
    WhoopImportPhase.setupRequired => l.whoopSetupRequired,
    WhoopImportPhase.ready => l.whoopReady,
    WhoopImportPhase.syncing => l.whoopSyncing,
    WhoopImportPhase.error => l.whoopPaused,
  };

  Widget _record(WhoopRecord record, AppLocalizations l) {
    final date = record.start ?? record.updatedAt;
    final metrics = <String>[
      if (record.metric('strain') case final double v)
        '${l.whoopStrain}: ${v.toStringAsFixed(1)}',
      if (record.metric('recovery_score') case final double v)
        '${l.whoopRecovery}: ${v.toStringAsFixed(0)}%',
      if (record.metric('sleep_performance_percentage') case final double v)
        '${l.whoopSleep}: ${v.toStringAsFixed(0)}%',
      if (record.metric('resting_heart_rate') case final double v)
        '${l.whoopRhr}: ${v.toStringAsFixed(0)}',
    ];
    return ListTile(
      title: Text(
        '${_kind(record.collection, l)} · ${MaterialLocalizations.of(context).formatMediumDate(date.toLocal())}',
      ),
      subtitle: Text(metrics.isEmpty ? '—' : metrics.join(' · ')),
      trailing: const Text('WHOOP'),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    return Scaffold(
      appBar: AppBar(title: Text(l.whoopImportTitle)),
      body: ListenableBuilder(
        listenable: _service,
        builder: (context, _) {
          final status = _service.status;
          final blocked =
              _busy || _service.connecting || _service.disconnecting;
          return ListView(
            padding: const EdgeInsets.all(20),
            children: [
              Text(l.whoopImportExplanation),
              const SizedBox(height: 12),
              Text(
                l.whoopImportSourceNotice,
                style: Theme.of(context).textTheme.bodySmall,
              ),
              const SizedBox(height: 20),
              if (!_service.connected &&
                  !_service.pending &&
                  !_service.disconnectPending) ...[
                Text(l.whoopLocalSetupNotice),
                const SizedBox(height: 16),
                TextField(
                  controller: _origin,
                  enabled: !blocked,
                  autocorrect: false,
                  keyboardType: TextInputType.url,
                  decoration: InputDecoration(
                    labelText: l.whoopServerUrl,
                    hintText: 'https://…',
                  ),
                ),
                TextField(
                  controller: _pairingKey,
                  enabled: !blocked,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(labelText: l.whoopPairingKey),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.whoopHistoryStart),
                  subtitle: Text(
                    MaterialLocalizations.of(context).formatMediumDate(_start),
                  ),
                  trailing: const Icon(Icons.calendar_month),
                  onTap: blocked
                      ? null
                      : () async {
                          final date = await showDatePicker(
                            context: context,
                            firstDate: DateTime(2010),
                            lastDate: DateTime.now(),
                            initialDate: _start,
                          );
                          if (date != null && mounted) {
                            setState(() => _start = date);
                          }
                        },
                ),
                FilledButton(
                  onPressed: blocked
                      ? null
                      : () => _run(() async {
                          await _service.connect(
                            origin: _origin.text,
                            pairingKey: _pairingKey.text,
                            start: _start,
                          );
                          if (_service.pending || _service.connected) {
                            _pairingKey.clear();
                          }
                        }),
                  child: Text(l.whoopConnect),
                ),
              ],
              if (_service.pending) ...[
                Text(l.whoopBrowserPending),
                TextButton(
                  onPressed: blocked ? null : () => _run(_service.checkLogin),
                  child: Text(l.whoopCheckLogin),
                ),
              ],
              if (_service.connected) ...[
                Text(
                  _phase(status.phase, l),
                  style: Theme.of(context).textTheme.titleMedium,
                ),
                if (status.phase == WhoopImportPhase.syncing)
                  const LinearProgressIndicator(),
                for (final kind in WhoopCollection.values)
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: Text(_kind(kind, l)),
                    trailing: Text('${status.counts[kind] ?? 0}'),
                  ),
                if (status.lastSuccess case final DateTime last)
                  Text(
                    '${l.whoopLastSync}: ${MaterialLocalizations.of(context).formatMediumDate(last.toLocal())} '
                    '${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(last.toLocal()))}',
                  ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(l.whoopAutomatic),
                  subtitle: Text(l.whoopForegroundNotice),
                  value: _service.automatic,
                  onChanged: blocked
                      ? null
                      : (value) => _run(() => _service.setAutomatic(value)),
                ),
                FilledButton(
                  onPressed: blocked || status.phase == WhoopImportPhase.syncing
                      ? null
                      : () => _run(() => _service.sync()),
                  child: Text(l.whoopSyncNow),
                ),
                TextButton(
                  onPressed: blocked || status.phase == WhoopImportPhase.syncing
                      ? null
                      : () => _run(() => _service.sync(fullHistory: true)),
                  child: Text(l.whoopRefreshHistory),
                ),
              ],
              if (_actionFailed ||
                  _service.error != null ||
                  status.error != null) ...[
                const SizedBox(height: 12),
                Text(
                  l.whoopImportError,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
              if (_service.connected ||
                  _service.pending ||
                  _service.disconnectPending)
                TextButton(
                  onPressed: blocked ? null : () => _run(_service.disconnect),
                  child: Text(
                    _service.disconnectPending
                        ? l.whoopRetryDisconnect
                        : l.whoopDisconnect,
                  ),
                ),
              const Divider(height: 32),
              if (_service.connectionKey case final String key)
                FutureBuilder<List<WhoopRecord>>(
                  future: _service.store.summaries(key, limit: 50),
                  builder: (context, snapshot) {
                    if (snapshot.hasError) return Text(l.whoopImportError);
                    final records = snapshot.data ?? const <WhoopRecord>[];
                    return Column(
                      children: [
                        if (records.isEmpty) Text(l.whoopNoHistory),
                        for (final record in records) _record(record, l),
                      ],
                    );
                  },
                ),
            ],
          );
        },
      ),
    );
  }
}
