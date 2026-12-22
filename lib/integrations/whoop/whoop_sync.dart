import 'dart:convert';
import 'whoop_api_client.dart';
import 'whoop_models.dart';

enum WhoopSyncFailure {
  checkpointMismatch,
  cursorLoop,
  recordConflict,
  accountMismatch,
  invalidCheckpoint,
}

class WhoopSyncException implements Exception {
  const WhoopSyncException(this.failure);
  final WhoopSyncFailure failure;
  @override
  String toString() => 'WHOOP import: ${failure.name}';
}

/// One-way lifetime gate. Create a new instance after a new explicit connection.
/// An HTTP request already in flight can finish; its page must not be committed.
class WhoopSyncCancellation {
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  void cancel() => _cancelled = true;
}

class WhoopSyncRequest {
  WhoopSyncRequest({
    required this.accountConnectionKey,
    required this.collection,
    required this.window,
    this.enabled = false,
    this.expectedUserId,
    this.cancellation,
  }) {
    if (accountConnectionKey.trim().isEmpty) {
      throw ArgumentError('An isolated WHOOP account namespace is required');
    }
  }

  /// Local opaque connection ID, not an access token, email or display name.
  final String accountConnectionKey;
  final WhoopCollection collection;

  /// Frozen while paging/resuming. A new window is a separate sweep.
  final WhoopQueryWindow window;
  final bool enabled;
  final int? expectedUserId;
  final WhoopSyncCancellation? cancellation;

  String get checkpointKey => jsonEncode([
    accountConnectionKey,
    collection.name,
    window.start.toIso8601String(),
    window.end.toIso8601String(),
  ]);
}

class WhoopCheckpoint {
  WhoopCheckpoint({
    required this.accountConnectionKey,
    required this.collection,
    required this.window,
    required this.pagesCommitted,
    required this.complete,
    this.nextToken,
    this.ownerUserId,
    Set<String> visitedTokens = const {},
  }) : visitedTokens = Set.unmodifiable(visitedTokens) {
    if (pagesCommitted < 0 ||
        (complete && pagesCommitted == 0) ||
        (complete && nextToken != null) ||
        nextToken == '' ||
        (!complete && pagesCommitted > 0 && nextToken == null) ||
        (nextToken != null && !this.visitedTokens.contains(nextToken)) ||
        this.visitedTokens.any((token) => token.isEmpty) ||
        this.visitedTokens.length !=
            (complete ? pagesCommitted - 1 : pagesCommitted)) {
      throw const WhoopSyncException(WhoopSyncFailure.invalidCheckpoint);
    }
  }
  final String accountConnectionKey;
  final WhoopCollection collection;
  final WhoopQueryWindow window;
  final int pagesCommitted;
  final bool complete;
  final String? nextToken;
  final int? ownerUserId;
  final Set<String> visitedTokens;

  bool matches(WhoopSyncRequest request) =>
      accountConnectionKey == request.accountConnectionKey &&
      collection == request.collection &&
      window.sameAs(request.window) &&
      (request.expectedUserId == null ||
          ownerUserId == null ||
          request.expectedUserId == ownerUserId);

  /// Private cursor state only. Do not include in ordinary exports/logs.
  Map<String, Object?> toJson() => {
    'version': 1,
    'account_connection_key': accountConnectionKey,
    'collection': collection.name,
    'start': window.start.toIso8601String(),
    'end': window.end.toIso8601String(),
    'pages_committed': pagesCommitted,
    'complete': complete,
    'next_token': nextToken,
    'owner_user_id': ownerUserId,
    'visited_tokens': visitedTokens.toList(),
  };

  factory WhoopCheckpoint.fromJson(Map<String, dynamic> json) {
    try {
      if (json['version'] != 1) throw const FormatException();
      final account = json['account_connection_key'] as String;
      if (account.trim().isEmpty) throw const FormatException();
      final startText = json['start'] as String;
      final endText = json['end'] as String;
      if (!startText.endsWith('Z') || !endText.endsWith('Z')) {
        throw const FormatException();
      }
      final visited = (json['visited_tokens'] as List).cast<String>();
      final start = DateTime.parse(startText);
      final end = DateTime.parse(endText);
      if (start.toIso8601String() != startText ||
          end.toIso8601String() != endText ||
          visited.length != visited.toSet().length) {
        throw const FormatException();
      }
      return WhoopCheckpoint(
        accountConnectionKey: account,
        collection: WhoopCollection.values.byName(json['collection'] as String),
        window: WhoopQueryWindow(start: start, end: end),
        pagesCommitted: json['pages_committed'] as int,
        complete: json['complete'] as bool,
        nextToken: json['next_token'] as String?,
        ownerUserId: json['owner_user_id'] as int?,
        visitedTokens: visited.toSet(),
      );
    } catch (_) {
      throw const WhoopSyncException(WhoopSyncFailure.invalidCheckpoint);
    }
  }

  @override
  String toString() => 'WhoopCheckpoint(redacted, pages=$pagesCommitted)';
}

class WhoopMergeCounts {
  const WhoopMergeCounts({
    this.inserted = 0,
    this.updated = 0,
    this.unchanged = 0,
    this.stale = 0,
    this.suppressed = 0,
    this.duplicatesInPage = 0,
  });
  final int inserted, updated, unchanged, stale, suppressed, duplicatesInPage;
  WhoopMergeCounts operator +(WhoopMergeCounts other) => WhoopMergeCounts(
    inserted: inserted + other.inserted,
    updated: updated + other.updated,
    unchanged: unchanged + other.unchanged,
    stale: stale + other.stale,
    suppressed: suppressed + other.suppressed,
    duplicatesInPage: duplicatesInPage + other.duplicatesInPage,
  );
}

class WhoopMergePlan {
  WhoopMergePlan(this.upserts, this.counts, this.ownerUserId);
  final Map<String, WhoopRecord> upserts;
  final WhoopMergeCounts counts;
  final int? ownerUserId;
}

/// Pure per-page merge policy. The caller reads only matching external keys
/// from its WHOOP-only store; BLE-derived days are not an input to this API.
WhoopMergePlan planWhoopPageMerge({
  required Map<String, WhoopRecord> existing,
  required List<WhoopRecord> incoming,
  Set<String> suppressedKeys = const {},
  int? expectedUserId,
}) {
  final unique = <String, WhoopRecord>{};
  var owner = expectedUserId;
  for (final record in incoming) {
    owner ??= record.userId;
    if (owner != record.userId) {
      throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
    }
    final previous = unique[record.storageKey];
    if (previous != null) {
      if (record.updatedAt.isAtSameMomentAs(previous.updatedAt) &&
          !_sameRecord(record, previous)) {
        throw const WhoopSyncException(WhoopSyncFailure.recordConflict);
      }
      if (!record.updatedAt.isAfter(previous.updatedAt)) continue;
    }
    unique[record.storageKey] = record;
  }
  final upserts = <String, WhoopRecord>{};
  var inserted = 0, updated = 0, unchanged = 0, stale = 0, suppressed = 0;
  for (final entry in unique.entries) {
    final record = entry.value;
    final previous = existing[entry.key];
    if (previous != null && previous.storageKey != entry.key) {
      throw const WhoopSyncException(WhoopSyncFailure.recordConflict);
    }
    if (previous != null && previous.userId != owner) {
      throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
    }
    if (suppressedKeys.contains(entry.key)) {
      suppressed++;
      continue;
    }
    if (previous == null) {
      inserted++;
      upserts[entry.key] = record;
      continue;
    }
    final order = record.updatedAt.compareTo(previous.updatedAt);
    if (order < 0) {
      stale++;
      continue;
    }
    if (order == 0) {
      if (!_sameRecord(record, previous)) {
        throw const WhoopSyncException(WhoopSyncFailure.recordConflict);
      }
      unchanged++;
      continue;
    }
    updated++;
    upserts[entry.key] = record;
  }
  return WhoopMergePlan(
    Map.unmodifiable(upserts),
    WhoopMergeCounts(
      inserted: inserted,
      updated: updated,
      unchanged: unchanged,
      stale: stale,
      suppressed: suppressed,
      duplicatesInPage: incoming.length - unique.length,
    ),
    owner,
  );
}

bool _sameRecord(WhoopRecord a, WhoopRecord b) =>
    jsonEncode(a.toStorageJson()) == jsonEncode(b.toStorageJson());

abstract interface class WhoopPageStore {
  /// MUST be one durable transaction:
  ///  - validate account binding and compare-and-swap expected checkpoint;
  ///  - reject if disconnected/cancelled, inside that same transaction;
  ///  - apply planWhoopPageMerge against WHOOP-only rows/tombstones;
  ///  - persist [next] only after all records are committed.
  /// Rollback on any failure. No ACK/trim/local analytics tables are involved.
  Future<WhoopMergeCounts> commitPage({
    required WhoopSyncRequest request,
    required WhoopPage page,
    required WhoopCheckpoint? expected,
    required WhoopCheckpoint next,
  });
}

enum WhoopSyncOutcome { disabled, cancelled, busy, complete, pageBudgetReached }

class WhoopSyncResult {
  const WhoopSyncResult(this.outcome, this.pages, this.counts, this.checkpoint);
  final WhoopSyncOutcome outcome;
  final int pages;
  final WhoopMergeCounts counts;
  final WhoopCheckpoint? checkpoint;
}

class WhoopSyncRunner {
  WhoopSyncRunner({required WhoopApiClient api, required WhoopPageStore store})
    : _api = api,
      _store = store;
  final WhoopApiClient _api;
  final WhoopPageStore _store;
  final Set<String> _running = {};

  Future<WhoopSyncResult> sync(
    WhoopSyncRequest request, {
    WhoopCheckpoint? resume,
    int pageBudget = 20,
  }) async {
    if (pageBudget < 1 || pageBudget > 200) {
      throw RangeError.range(pageBudget, 1, 200, 'pageBudget');
    }
    if (!request.enabled) {
      return WhoopSyncResult(
        WhoopSyncOutcome.disabled,
        0,
        const WhoopMergeCounts(),
        resume,
      );
    }
    if (request.cancellation?.isCancelled == true) {
      return WhoopSyncResult(
        WhoopSyncOutcome.cancelled,
        0,
        const WhoopMergeCounts(),
        resume,
      );
    }
    if (resume != null && !resume.matches(request)) {
      throw const WhoopSyncException(WhoopSyncFailure.checkpointMismatch);
    }
    if (resume?.complete == true) {
      return WhoopSyncResult(
        WhoopSyncOutcome.complete,
        0,
        const WhoopMergeCounts(),
        resume,
      );
    }
    final gate = '${request.accountConnectionKey}/${request.collection.name}';
    if (!_running.add(gate)) {
      return WhoopSyncResult(
        WhoopSyncOutcome.busy,
        0,
        const WhoopMergeCounts(),
        resume,
      );
    }
    try {
      var current = resume;
      var pages = 0;
      var counts = const WhoopMergeCounts();
      while (pages < pageBudget) {
        if (request.cancellation?.isCancelled == true) {
          return WhoopSyncResult(
            WhoopSyncOutcome.cancelled,
            pages,
            counts,
            current,
          );
        }
        final page = await _api.fetchPage(
          request.collection,
          request.window,
          nextToken: current?.nextToken,
        );
        if (request.cancellation?.isCancelled == true) {
          return WhoopSyncResult(
            WhoopSyncOutcome.cancelled,
            pages,
            counts,
            current,
          );
        }
        var owner = current?.ownerUserId ?? request.expectedUserId;
        for (final record in page.records) {
          owner ??= record.userId;
          if (record.userId != owner) {
            throw const WhoopSyncException(WhoopSyncFailure.accountMismatch);
          }
        }
        final visited = {...?current?.visitedTokens};
        final token = page.nextToken;
        if (token != null && !visited.add(token)) {
          throw const WhoopSyncException(WhoopSyncFailure.cursorLoop);
        }
        final next = WhoopCheckpoint(
          accountConnectionKey: request.accountConnectionKey,
          collection: request.collection,
          window: request.window,
          pagesCommitted: (current?.pagesCommitted ?? 0) + 1,
          complete: token == null,
          nextToken: token,
          ownerUserId: owner,
          visitedTokens: visited,
        );
        final committed = await _store.commitPage(
          request: request,
          page: page,
          expected: current,
          next: next,
        );
        current = next;
        pages++;
        counts = counts + committed;
        if (next.complete) {
          return WhoopSyncResult(
            WhoopSyncOutcome.complete,
            pages,
            counts,
            next,
          );
        }
      }
      return WhoopSyncResult(
        WhoopSyncOutcome.pageBudgetReached,
        pages,
        counts,
        current,
      );
    } finally {
      _running.remove(gate);
    }
  }
}
