// All payloads and credentials in this suite are synthetic fixtures.
import 'dart:async';
import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

import 'package:openstrap_edge/integrations/whoop/whoop_api_client.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_auth.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_models.dart';
import 'package:openstrap_edge/integrations/whoop/whoop_sync.dart';

final window = WhoopQueryWindow(
  start: DateTime.utc(2026, 1, 1),
  end: DateTime.utc(2026, 1, 8),
);

Map<String, dynamic> cycle(
  int id, {
  int user = 7,
  String state = 'SCORED',
  String updated = '2026-01-02T10:00:00Z',
  double strain = 4.5,
  int? steps,
}) => {
  'id': id,
  'user_id': user,
  'created_at': '2026-01-02T09:00:00Z',
  'updated_at': updated,
  'start': '2026-01-01T23:00:00+05:30',
  'end': null,
  'timezone_offset': '+05:30',
  'score_state': state,
  'step_count': ?steps,
  'score': {
    'strain': strain,
    'kilojoule': 1200,
    'average_heart_rate': 70,
    'max_heart_rate': 100,
  },
};

WhoopRecord record(
  int id, {
  int user = 7,
  String updated = '2026-01-02T10:00:00Z',
  double strain = 4.5,
}) => WhoopRecord.fromJson(
  WhoopCollection.cycles,
  cycle(id, user: user, updated: updated, strain: strain),
);

http.Response pageResponse(List<Map<String, dynamic>> rows, {String? token}) =>
    http.Response(
      jsonEncode({'records': rows, 'next_token': token}),
      200,
      headers: {'content-type': 'application/json'},
    );

class Tokens implements WhoopTokenProvider {
  int accesses = 0, refreshes = 0;
  final scopes = <Set<String>>[];
  @override
  Future<String> accessToken(Set<String> requiredScopes) async {
    accesses++;
    scopes.add(requiredScopes);
    return 'synthetic-access';
  }

  @override
  Future<String> refreshAfterUnauthorized(
    String rejected,
    Set<String> requiredScopes,
  ) async {
    refreshes++;
    return 'synthetic-refreshed';
  }
}

class MemoryStore implements WhoopPageStore {
  final records = <String, Map<String, WhoopRecord>>{};
  final checkpoints = <String, WhoopCheckpoint>{};
  final owners = <String, int>{};
  final suppressed = <String>{};
  bool failNext = false;
  int commits = 0;
  @override
  Future<WhoopMergeCounts> commitPage({
    required WhoopSyncRequest request,
    required WhoopPage page,
    required WhoopCheckpoint? expected,
    required WhoopCheckpoint next,
  }) async {
    final current = checkpoints[request.checkpointKey];
    if (jsonEncode(current?.toJson()) != jsonEncode(expected?.toJson())) {
      throw StateError('Synthetic optimistic concurrency failure');
    }
    final plan = planWhoopPageMerge(
      existing: records[request.accountConnectionKey] ?? {},
      incoming: page.records,
      expectedUserId:
          owners[request.accountConnectionKey] ?? request.expectedUserId,
      suppressedKeys: suppressed,
    );
    if (failNext) {
      failNext = false;
      throw StateError('Synthetic DB rollback');
    }
    // Apply only after all validation; emulates the required atomic transaction.
    records
        .putIfAbsent(request.accountConnectionKey, () => {})
        .addAll(plan.upserts);
    if (plan.ownerUserId != null) {
      owners[request.accountConnectionKey] = plan.ownerUserId!;
    }
    checkpoints[request.checkpointKey] = next;
    commits++;
    return plan.counts;
  }
}

WhoopSyncRequest request({
  bool enabled = true,
  String account = 'connection-fixture',
  int? owner = 7,
  WhoopQueryWindow? range,
  WhoopSyncCancellation? cancellation,
}) => WhoopSyncRequest(
  accountConnectionKey: account,
  collection: WhoopCollection.cycles,
  window: range ?? window,
  enabled: enabled,
  expectedUserId: owner,
  cancellation: cancellation,
);

void main() {
  group('official record mapping', () {
    test(
      'preserves cycle instant/offset and nullable independent step count',
      () {
        final r = WhoopRecord.fromJson(WhoopCollection.cycles, cycle(11));
        expect(r.start, DateTime.utc(2026, 1, 1, 17, 30));
        expect(r.timezoneOffset, '+05:30');
        expect(r.end, isNull);
        expect(r.metric('step_count'), isNull);
        expect(r.metric('strain'), 4.5);
        expect(r.toStorageJson()['source'], 'whoop_api_v2');
      },
    );
    test(
      'PENDING and unknown score state never publish stale score numbers',
      () {
        for (final state in ['PENDING_SCORE', 'UNSCORABLE', 'FUTURE_STATE']) {
          final r = WhoopRecord.fromJson(
            WhoopCollection.cycles,
            cycle(11, state: state, steps: 123),
          );
          expect(r.metric('strain'), isNull);
          expect(r.metric('step_count'), 123);
          expect(r.rawScoreState, state);
        }
      },
    );
    test('recovery is identified by cycle and keeps associated sleep UUID', () {
      final r = WhoopRecord.fromJson(WhoopCollection.recoveries, {
        'cycle_id': 11,
        'sleep_id': '11111111-1111-4111-8111-111111111111',
        'user_id': 7,
        'created_at': '2026-01-02T09:00:00Z',
        'updated_at': '2026-01-02T10:00:00Z',
        'score_state': 'SCORED',
        'score': {
          'recovery_score': 50,
          'user_calibrating': false,
          'resting_heart_rate': 60,
          'hrv_rmssd_milli': 30,
        },
      });
      expect(r.storageKey, 'recoveries/11');
      expect(r.sleepId, isNotNull);
      expect(r.metric('spo2_percentage'), isNull);
      expect(r.userCalibrating, false);
    });
    test(
      'sleep stage totals remain totals and optional need/percent stay absent',
      () {
        final r = WhoopRecord.fromJson(WhoopCollection.sleeps, {
          ...cycle(11),
          'id': '11111111-1111-4111-8111-111111111111',
          'cycle_id': 11,
          'nap': false,
          'end': '2026-01-02T05:00:00Z',
          'score': {
            'stage_summary': {'total_rem_sleep_time_milli': 300000},
          },
        });
        expect(r.metric('stage_summary.total_rem_sleep_time_milli'), 300000);
        expect(r.metric('sleep_performance_percentage'), isNull);
        expect(r.metric('sleep_needed.baseline_milli'), isNull);
        expect(r.metrics.containsKey('stage_intervals'), false);
      },
    );
    test(
      'v2 workout uses UUID and sport_name, not an invented sport mapping',
      () {
        final r = WhoopRecord.fromJson(WhoopCollection.workouts, {
          ...cycle(11),
          'id': '11111111-1111-4111-8111-111111111111',
          'end': '2026-01-02T05:00:00Z',
          'sport_name': 'Synthetic activity',
          'sport_id': -1,
        });
        expect(r.sportName, 'Synthetic activity');
        expect(r.sportId, -1);
        expect(
          () => WhoopRecord.fromJson(WhoopCollection.workouts, {
            ...cycle(11),
            'sport_name': 'Synthetic activity',
          }),
          throwsA(isA<WhoopFormatException>()),
        );
      },
    );
    test(
      'naive/invalid dates and non-finite scores fail without input echo',
      () {
        for (final value in [
          '2026-01-02T09:00:00',
          '2026-02-30T09:00:00Z',
          '2026-01-02T09:00:00+99:00',
        ]) {
          expect(
            () => WhoopRecord.fromJson(WhoopCollection.cycles, {
              ...cycle(11),
              'created_at': value,
            }),
            throwsA(isA<WhoopFormatException>()),
          );
        }
        expect(
          () => record(11, strain: double.nan),
          throwsA(isA<WhoopFormatException>()),
        );
      },
    );
    test('malformed page cannot silently advance beyond a bad record', () {
      expect(
        () => WhoopPage.fromJson(WhoopCollection.cycles, {
          'records': [
            cycle(1),
            {'id': 2},
          ],
          'next_token': 'fixture-cursor',
        }),
        throwsA(isA<WhoopFormatException>()),
      );
      expect(
        () => WhoopPage.fromJson(WhoopCollection.cycles, {
          'records': <Map<String, dynamic>>[],
          'next_token': 123,
        }),
        throwsA(isA<WhoopFormatException>()),
      );
    });
  });

  group('read-only HTTP and credentials', () {
    test(
      'official health GET refuses redirects before forwarding credentials',
      () async {
        var calls = 0;
        final api = WhoopApiClient(
          tokens: Tokens(),
          transport: MockClient((request) async {
            calls++;
            expect(request.followRedirects, false);
            return http.Response(
              '',
              302,
              headers: {'location': 'https://synthetic.invalid/private'},
            );
          }),
        );
        await expectLater(
          api.fetchPage(WhoopCollection.cycles, window),
          throwsA(
            isA<WhoopApiException>().having(
              (e) => e.failure,
              'failure',
              WhoopApiFailure.otherStatus,
            ),
          ),
        );
        expect(calls, 1);
      },
    );
    test(
      'GET only, official origin, exact scopes and opaque nextToken encoding',
      () async {
        final tokens = Tokens();
        final api = WhoopApiClient(
          tokens: tokens,
          transport: MockClient((r) async {
            expect(r.method, 'GET');
            expect(r.url.host, 'api.prod.whoop.com');
            expect(r.url.path, '/developer/v2/cycle');
            expect(r.url.queryParameters['nextToken'], 'opaque+/= fixture');
            expect(
              r.url.queryParameters['start'],
              window.start.toIso8601String(),
            );
            expect(r.url.queryParameters['end'], window.end.toIso8601String());
            expect(r.url.queryParameters['limit'], '25');
            expect(r.headers['Authorization'], 'Bearer synthetic-access');
            return pageResponse(<Map<String, dynamic>>[]);
          }),
        );
        await api.fetchPage(
          WhoopCollection.cycles,
          window,
          nextToken: 'opaque+/= fixture',
        );
        expect(tokens.scopes.single, {'read:cycles'});
        expect(
          WhoopCollection.authorizationScopes,
          isNot(contains('read:profile')),
        );
      },
    );
    test('page size bounds reject before making a request', () async {
      final tokens = Tokens();
      final api = WhoopApiClient(
        tokens: tokens,
        transport: MockClient((_) async => fail('No request expected')),
      );
      await expectLater(
        api.fetchPage(WhoopCollection.cycles, window, limit: 26),
        throwsRangeError,
      );
      expect(tokens.accesses, 0);
    });
    test(
      '401 refreshes once; repeated 401 returns a typed redacted error',
      () async {
        final tokens = Tokens();
        var calls = 0;
        final api = WhoopApiClient(
          tokens: tokens,
          transport: MockClient((_) async {
            calls++;
            return http.Response('SYNTHETIC_PRIVATE_RESPONSE', 401);
          }),
        );
        await expectLater(
          api.fetchPage(WhoopCollection.cycles, window),
          throwsA(
            isA<WhoopApiException>()
                .having(
                  (e) => e.failure,
                  'failure',
                  WhoopApiFailure.unauthorized,
                )
                .having(
                  (e) => e.toString(),
                  'redacted',
                  isNot(contains('SYNTHETIC_PRIVATE_RESPONSE')),
                ),
          ),
        );
        expect(calls, 2);
        expect(tokens.refreshes, 1);
      },
    );
    test(
      'rate limit is returned without retry loop or response body logging',
      () async {
        var calls = 0;
        final api = WhoopApiClient(
          tokens: Tokens(),
          transport: MockClient((_) async {
            calls++;
            return http.Response(
              'SYNTHETIC_PRIVATE_RESPONSE',
              429,
              headers: {'retry-after': '42'},
            );
          }),
        );
        await expectLater(
          api.fetchPage(WhoopCollection.cycles, window),
          throwsA(
            isA<WhoopApiException>().having(
              (e) => e.retryAfter,
              'retry',
              const Duration(seconds: 42),
            ),
          ),
        );
        expect(calls, 1);
      },
    );
    test(
      'malformed JSON and network errors do not echo sensitive body/URL',
      () async {
        for (final response in [
          http.Response('SYNTHETIC_PRIVATE_RESPONSE', 200),
          http.Response('{}', 200, headers: {'content-type': 'text/html'}),
        ]) {
          final api = WhoopApiClient(
            tokens: Tokens(),
            transport: MockClient((_) async => response),
          );
          await expectLater(
            api.fetchPage(WhoopCollection.cycles, window),
            throwsA(
              isA<WhoopApiException>().having(
                (e) => e.toString(),
                'redacted',
                isNot(contains('SYNTHETIC_PRIVATE_RESPONSE')),
              ),
            ),
          );
        }
        final api = WhoopApiClient(
          tokens: Tokens(),
          transport: MockClient((_) async {
            throw http.ClientException('synthetic-token-in-network-error');
          }),
        );
        await expectLater(
          api.fetchPage(WhoopCollection.cycles, window),
          throwsA(
            isA<WhoopApiException>().having(
              (e) => e.toString(),
              'redacted',
              isNot(contains('synthetic-token')),
            ),
          ),
        );
      },
    );
    test(
      'expiry refresh is serialized and saved before both callers return',
      () async {
        final now = DateTime.utc(2026, 1, 1);
        var refreshes = 0, saves = 0;
        var stored = WhoopCredentials(
          accessToken: 'synthetic-old',
          refreshToken: 'r-old',
          expiresAt: now,
          scopes: {'read:cycles', 'offline'},
        );
        final provider = SerializedWhoopTokenProvider(
          load: () async => stored,
          now: () => now,
          save: (v) async {
            stored = v;
            saves++;
          },
          refresh: (refresh) async {
            expect(refresh, 'r-old');
            refreshes++;
            await Future<void>.delayed(const Duration(milliseconds: 2));
            return WhoopCredentials(
              accessToken: 'synthetic-new',
              refreshToken: 'r-new',
              expiresAt: now.add(const Duration(hours: 1)),
              scopes: stored.scopes,
            );
          },
        );
        expect(
          await Future.wait([
            provider.accessToken({'read:cycles'}),
            provider.accessToken({'read:cycles'}),
          ]),
          ['synthetic-new', 'synthetic-new'],
        );
        expect(refreshes, 1);
        expect(saves, 1);
        expect(
          await provider.refreshAfterUnauthorized('synthetic-old', {
            'read:cycles',
          }),
          'synthetic-new',
        );
        expect(refreshes, 1);
        expect(stored.toString(), isNot(contains('synthetic-new')));
      },
    );
    test(
      'missing scopes fail before refresh; persistence failure fails closed',
      () async {
        final now = DateTime.utc(2026, 1, 1);
        var refreshes = 0;
        final provider = SerializedWhoopTokenProvider(
          now: () => now,
          load: () async => WhoopCredentials(
            accessToken: 'old',
            refreshToken: 'r',
            expiresAt: now,
            scopes: {'read:cycles'},
          ),
          save: (_) async => throw StateError('Synthetic secure-store failure'),
          refresh: (_) async {
            refreshes++;
            return WhoopCredentials(
              accessToken: 'new',
              refreshToken: 'r-new',
              expiresAt: now.add(const Duration(hours: 1)),
              scopes: {'read:cycles'},
            );
          },
        );
        await expectLater(
          provider.accessToken({'read:sleep'}),
          throwsA(
            isA<WhoopAuthException>().having(
              (e) => e.failure,
              'failure',
              WhoopAuthFailure.scopeMissing,
            ),
          ),
        );
        expect(refreshes, 0);
        for (var i = 0; i < 2; i++) {
          await expectLater(
            provider.accessToken({'read:cycles'}),
            throwsA(
              isA<WhoopAuthException>().having(
                (e) => e.failure,
                'failure',
                WhoopAuthFailure.persistenceFailed,
              ),
            ),
          );
        }
        expect(refreshes, 1);
      },
    );
  });

  test(
    'corrupt cursor state is rejected instead of replaying the first page',
    () {
      expect(
        () => WhoopCheckpoint(
          accountConnectionKey: 'fixture',
          collection: WhoopCollection.cycles,
          window: window,
          pagesCommitted: 1,
          complete: false,
        ),
        throwsA(isA<WhoopSyncException>()),
      );
      final good = WhoopCheckpoint(
        accountConnectionKey: 'fixture',
        collection: WhoopCollection.cycles,
        window: window,
        pagesCommitted: 1,
        complete: false,
        nextToken: 'cursor',
        visitedTokens: {'cursor'},
      ).toJson();
      expect(
        () => WhoopCheckpoint.fromJson({
          ...good,
          'start': '2026-02-30T00:00:00.000Z',
        }),
        throwsA(isA<WhoopSyncException>()),
      );
      expect(
        () => WhoopCheckpoint.fromJson({
          ...good,
          'visited_tokens': ['cursor', 'cursor'],
        }),
        throwsA(isA<WhoopSyncException>()),
      );
    },
  );

  test(
    'refresh response missing its rotated refresh token is not saved',
    () async {
      final now = DateTime.utc(2026, 1, 1);
      var saves = 0;
      final provider = SerializedWhoopTokenProvider(
        now: () => now,
        load: () async => WhoopCredentials(
          accessToken: 'old',
          refreshToken: 'r-old',
          expiresAt: now,
          scopes: {'read:cycles'},
        ),
        save: (_) async {
          saves++;
        },
        refresh: (_) async => WhoopCredentials(
          accessToken: 'new',
          expiresAt: now.add(const Duration(hours: 1)),
          scopes: {'read:cycles'},
        ),
      );
      await expectLater(
        provider.accessToken({'read:cycles'}),
        throwsA(
          isA<WhoopAuthException>().having(
            (e) => e.failure,
            'failure',
            WhoopAuthFailure.refreshFailed,
          ),
        ),
      );
      expect(saves, 0);
    },
  );

  group('merge and resumable sync', () {
    test(
      'disconnect discards in-flight page and prevents later requests',
      () async {
        final cancellation = WhoopSyncCancellation();
        final response = Completer<http.Response>();
        final store = MemoryStore();
        var calls = 0;
        final runner = WhoopSyncRunner(
          store: store,
          api: WhoopApiClient(
            tokens: Tokens(),
            transport: MockClient((_) {
              calls++;
              return response.future;
            }),
          ),
        );
        final req = request(cancellation: cancellation);
        final first = runner.sync(req);
        await Future<void>.delayed(Duration.zero);
        cancellation.cancel();
        response.complete(pageResponse([cycle(1)]));
        expect((await first).outcome, WhoopSyncOutcome.cancelled);
        expect(store.commits, 0);
        expect((await runner.sync(req)).outcome, WhoopSyncOutcome.cancelled);
        expect(calls, 1);
      },
    );
    test(
      'duplicate, corrected and older records have distinct merge outcomes',
      () {
        final first = record(1),
            corrected = record(1, updated: '2026-01-03T10:00:00Z', strain: 6);
        final one = planWhoopPageMerge(existing: {}, incoming: [first, first]);
        expect(one.counts.inserted, 1);
        expect(one.counts.duplicatesInPage, 1);
        final two = planWhoopPageMerge(
          existing: one.upserts,
          incoming: [corrected],
        );
        expect(two.counts.updated, 1);
        final three = planWhoopPageMerge(
          existing: two.upserts,
          incoming: [first],
        );
        expect(three.counts.stale, 1);
        expect(three.upserts, isEmpty);
        final four = planWhoopPageMerge(
          existing: two.upserts,
          incoming: [corrected],
        );
        expect(four.counts.unchanged, 1);
      },
    );
    test(
      'same-version disagreement and account mixing are not silently overwritten',
      () {
        final first = record(1);
        expect(
          () => planWhoopPageMerge(
            existing: {first.storageKey: first},
            incoming: [record(1, strain: 7)],
          ),
          throwsA(isA<WhoopSyncException>()),
        );
        expect(
          () => planWhoopPageMerge(
            existing: {},
            incoming: [record(1), record(2, user: 8)],
          ),
          throwsA(isA<WhoopSyncException>()),
        );
      },
    );
    test('user-suppressed external IDs are not resurrected by later sync', () {
      final r = record(1);
      final plan = planWhoopPageMerge(
        existing: {},
        incoming: [r],
        suppressedKeys: {r.storageKey},
      );
      expect(plan.upserts, isEmpty);
      expect(plan.counts.suppressed, 1);
    });
    test('page budget resumes with frozen dates and opaque cursor', () async {
      final store = MemoryStore();
      final requests = <http.Request>[];
      final api = WhoopApiClient(
        tokens: Tokens(),
        transport: MockClient((r) async {
          requests.add(r);
          return r.url.queryParameters['nextToken'] == null
              ? pageResponse([cycle(1)], token: 'second-page')
              : pageResponse([cycle(2)]);
        }),
      );
      final runner = WhoopSyncRunner(api: api, store: store), req = request();
      final first = await runner.sync(req, pageBudget: 1);
      expect(first.outcome, WhoopSyncOutcome.pageBudgetReached);
      expect(store.checkpoints[req.checkpointKey]?.pagesCommitted, 1);
      final saved = WhoopCheckpoint.fromJson(first.checkpoint!.toJson());
      final second = await runner.sync(req, resume: saved);
      expect(second.outcome, WhoopSyncOutcome.complete);
      expect(store.records[req.accountConnectionKey]?.length, 2);
      expect(requests.length, 2);
      expect(requests.last.url.queryParameters['nextToken'], 'second-page');
      expect(
        requests.last.url.queryParameters['end'],
        window.end.toIso8601String(),
      );
    });
    test(
      'failed page transaction does not advance checkpoint or partially persist',
      () async {
        final store = MemoryStore()..failNext = true;
        final runner = WhoopSyncRunner(
          store: store,
          api: WhoopApiClient(
            tokens: Tokens(),
            transport: MockClient((_) async => pageResponse([cycle(1)])),
          ),
        );
        await expectLater(runner.sync(request()), throwsStateError);
        expect(store.records, isEmpty);
        expect(store.checkpoints, isEmpty);
        expect(
          (await runner.sync(request())).outcome,
          WhoopSyncOutcome.complete,
        );
      },
    );
    test('cursor loops stop before the offending page is committed', () async {
      final store = MemoryStore();
      var calls = 0;
      final runner = WhoopSyncRunner(
        store: store,
        api: WhoopApiClient(
          tokens: Tokens(),
          transport: MockClient(
            (_) async => pageResponse([cycle(++calls)], token: 'loop'),
          ),
        ),
      );
      await expectLater(
        runner.sync(request()),
        throwsA(
          isA<WhoopSyncException>().having(
            (e) => e.failure,
            'failure',
            WhoopSyncFailure.cursorLoop,
          ),
        ),
      );
      expect(calls, 2);
      expect(store.commits, 1);
      expect(store.records.values.single.length, 1);
    });
    test('disabled and completed requests do not touch network', () async {
      final tokens = Tokens();
      final store = MemoryStore();
      final runner = WhoopSyncRunner(
        store: store,
        api: WhoopApiClient(
          tokens: tokens,
          transport: MockClient((_) async => fail('No request expected')),
        ),
      );
      expect(
        (await runner.sync(request(enabled: false))).outcome,
        WhoopSyncOutcome.disabled,
      );
      final cp = WhoopCheckpoint(
        accountConnectionKey: 'connection-fixture',
        collection: WhoopCollection.cycles,
        window: window,
        pagesCommitted: 1,
        complete: true,
        ownerUserId: 7,
      );
      expect(
        (await runner.sync(request(), resume: cp)).outcome,
        WhoopSyncOutcome.complete,
      );
      expect(tokens.accesses, 0);
    });
    test('resume from another account or time window is rejected', () async {
      final cp = WhoopCheckpoint(
        accountConnectionKey: 'connection-fixture',
        collection: WhoopCollection.cycles,
        window: window,
        pagesCommitted: 1,
        complete: false,
        nextToken: 'cursor',
        visitedTokens: {'cursor'},
      );
      final runner = WhoopSyncRunner(
        store: MemoryStore(),
        api: WhoopApiClient(
          tokens: Tokens(),
          transport: MockClient((_) async => fail('No request expected')),
        ),
      );
      await expectLater(
        runner.sync(request(account: 'other'), resume: cp),
        throwsA(isA<WhoopSyncException>()),
      );
      await expectLater(
        runner.sync(
          request(
            range: WhoopQueryWindow(
              start: window.start,
              end: DateTime.utc(2026, 1, 9),
            ),
          ),
          resume: cp,
        ),
        throwsA(isA<WhoopSyncException>()),
      );
    });
    test(
      'concurrent pass returns busy, while account mismatch fails before commit',
      () async {
        final gate = Completer<http.Response>();
        final store = MemoryStore();
        final runner = WhoopSyncRunner(
          store: store,
          api: WhoopApiClient(
            tokens: Tokens(),
            transport: MockClient((_) => gate.future),
          ),
        );
        final first = runner.sync(request());
        await Future<void>.delayed(Duration.zero);
        expect((await runner.sync(request())).outcome, WhoopSyncOutcome.busy);
        gate.complete(pageResponse([cycle(1, user: 8)]));
        await expectLater(
          first,
          throwsA(
            isA<WhoopSyncException>().having(
              (e) => e.failure,
              'failure',
              WhoopSyncFailure.accountMismatch,
            ),
          ),
        );
        expect(store.commits, 0);
      },
    );
  });
}
