import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../../state/app_state.dart';
import '../activity/share.dart' show shareOrigin;

class SyncDiagnosticsScreen extends StatefulWidget {
  const SyncDiagnosticsScreen({super.key});

  @override
  State<SyncDiagnosticsScreen> createState() => _SyncDiagnosticsScreenState();
}

class _SyncDiagnosticsScreenState extends State<SyncDiagnosticsScreen> {
  AppState? _observedApp;
  bool _busy = false;
  bool _failed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final app = context.read<AppState>();
    if (app == _observedApp) return;
    _observedApp?.syncDiagnosticsRevision.removeListener(_updated);
    _observedApp = app;
    app.syncDiagnosticsRevision.addListener(_updated);
  }

  void _updated() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _observedApp?.syncDiagnosticsRevision.removeListener(_updated);
    super.dispose();
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _failed = false;
    });
    try {
      await action();
    } catch (_) {
      if (mounted) setState(() => _failed = true);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final ru = Localizations.localeOf(context).languageCode == 'ru';
    final app = context.read<AppState>();
    final session = app.syncDiagnostics;
    final recorder = session.recorder;
    final snapshot = recorder.lastSnapshot;
    final coverage = snapshot?['coverage'] as Map?;
    String text(String russian, String english) => ru ? russian : english;
    String value(String key) => coverage?[key]?.toString() ?? '—';
    final until = session.untilMs;
    final retryStop = session.lastError == 'stop_settings_unavailable';
    final connection = switch (snapshot?['connection']) {
      'connected' => text('Есть связь', 'Connected'),
      'connecting' || 'reconnecting' => text('Подключение', 'Connecting'),
      'disconnected' => text('Нет связи', 'Disconnected'),
      _ => '—',
    };
    return Scaffold(
      appBar: AppBar(
        title: Text(text('Проверка синхронизации', 'Sync diagnostics')),
      ),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Text(
            text(
              'Локальный отчёт показывает состояние связи, количество сохранённых '
                  'записей, пропуски и задержку. Он помогает проверить работу с '
                  'выключенным экраном.',
              'A local report records connection state, stored record counts, gaps '
                  'and delay to help check operation with the screen off.',
            ),
          ),
          const SizedBox(height: 12),
          Text(
            text(
              'Сбор включается на 24 часа и автоматически завершается. Отчёт '
                  'хранится на телефоне; поделиться им можно отдельной кнопкой. '
                  'Пульс, PPG, серийные номера и ключи в этот отчёт не входят.',
              'Collection lasts up to 24 hours, then stops automatically. The '
                  'report stays on this phone; sharing is a separate action. It '
                  'excludes heart rate, PPG, serial numbers and keys.',
            ),
          ),
          const SizedBox(height: 20),
          Text(
            session.enabled
                ? text('Сбор включён', 'Collection on')
                : text('Сбор выключен', 'Collection off'),
            style: Theme.of(context).textTheme.titleMedium,
          ),
          if (session.enabled && until != null)
            Text(
              '${text('До', 'Until')} ${MaterialLocalizations.of(context).formatMediumDate(DateTime.fromMillisecondsSinceEpoch(until))} ${MaterialLocalizations.of(context).formatTimeOfDay(TimeOfDay.fromDateTime(DateTime.fromMillisecondsSinceEpoch(until)), alwaysUse24HourFormat: true)}',
            ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: _busy
                ? null
                : () => _run(
                    session.enabled || retryStop ? session.stop : session.start,
                  ),
            child: Text(
              retryStop
                  ? text('Повторить отключение', 'Retry disabling collection')
                  : session.enabled
                  ? text('Остановить сбор', 'Stop collection')
                  : text('Начать проверку на 24 часа', 'Start a 24-hour check'),
            ),
          ),
          OutlinedButton(
            onPressed: _busy || !session.enabled
                ? null
                : () => _run(session.sampleNow),
            child: Text(text('Обновить снимок', 'Refresh snapshot')),
          ),
          OutlinedButton(
            onPressed: _busy
                ? null
                : () => _run(() async {
                    final origin = shareOrigin(context);
                    if (session.enabled) await session.sampleNow();
                    final file = await app.syncDiagnosticsOutputFile();
                    if (!await file.exists()) {
                      throw StateError('report_unavailable');
                    }
                    if (!mounted) return;
                    await Share.shareXFiles(
                      [XFile(file.path, mimeType: 'application/json')],
                      subject: 'ReWhoop sync diagnostics',
                      sharePositionOrigin: origin,
                    );
                  }),
            child: Text(
              text('Поделиться техническим отчётом', 'Share technical report'),
            ),
          ),
          if (_busy) const LinearProgressIndicator(),
          if (_failed || session.lastError != null)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text(
                retryStop
                    ? text(
                        'Сбор в этой сессии остановлен, но отключение не удалось '
                            'сохранить. Повтори отключение перед перезапуском приложения.',
                        'Collection has stopped in this session, but disabling it '
                            'could not be saved. Retry before restarting the app.',
                      )
                    : text(
                        'Не удалось завершить действие. Проверь доступ к хранилищу '
                            'и повтори. Сохранённые снимки остаются в отчёте.',
                        'The action could not finish. Check storage and retry. '
                            'Previously saved snapshots remain in the report.',
                      ),
              ),
            ),
          const Divider(height: 32),
          Text('${text('Снимков', 'Snapshots')}: ${recorder.snapshotCount}'),
          Text('${text('Связь', 'Connection')}: $connection'),
          Text(
            '${text('Окно, секунд', 'Window, seconds')}: ${value('window_seconds')}',
          ),
          Text('${text('Записей', 'Records')}: ${value('decoded_rows')}'),
          Text(
            '${text('Секунд с записями', 'Seconds with records')}: ${value('distinct_seconds')}',
          ),
          Text(
            '${text('Внутренних пропусков', 'Internal gaps')}: ${value('internal_gap_count')}',
          ),
          Text(
            '${text('Наибольший пропуск, с', 'Largest gap, s')}: ${value('max_internal_gap_seconds')}',
          ),
          Text(
            '${text('Возраст последней записи, с', 'Latest record age, s')}: ${value('latest_age_seconds')}',
          ),
          const SizedBox(height: 12),
          Text(
            text(
              'Показаны записи за последние 15 минут. Пропуски считаются только '
                  'между сохранёнными секундами. Отсутствие записей и состояние '
                  'соединения — разные вещи; фоновая выгрузка может поступать позже.',
              'Counts cover the last 15 minutes. Gaps are counted only between '
                  'stored seconds. Record availability and connection state are '
                  'different; background history can arrive later.',
            ),
          ),
        ],
      ),
    );
  }
}
