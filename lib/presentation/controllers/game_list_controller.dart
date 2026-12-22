import 'dart:async';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/datasources/korean_title_resolver.dart';
import '../../data/datasources/local_store.dart';
import '../../data/datasources/edition_catalog.dart';
import '../../data/services/daily_collection_policy.dart';
import '../../data/services/collection_failure.dart';
import '../../data/repositories/game_repository.dart';
import '../../domain/models/game_item.dart';
import '../../domain/models/popularity_index.dart';

final localStoreProvider = Provider<LocalStore>(
  (ref) => throw UnimplementedError(),
);
final gameRepositoryProvider = Provider<GameRepository>((ref) {
  final dio = Dio(
    BaseOptions(
      connectTimeout: const Duration(seconds: 10),
      receiveTimeout: const Duration(seconds: 15),
      headers: {
        'Accept': 'application/json',
        'Accept-Language': 'ko-KR,ko;q=0.9',
      },
    ),
  );
  ref.onDispose(() => dio.close(force: true));
  final store = ref.watch(localStoreProvider);
  return NintendoGameRepository(
    dio,
    KoreanTitleResolver(dio, store),
    editions: store is EditionCacheStore
        ? EditionCatalog(dio, store as EditionCacheStore)
        : null,
  );
});
final scheduleCollectionRetryProvider =
    Provider<Future<void> Function(DateTime, CollectionRetryKind)?>(
      (ref) => null,
    );
final gameListProvider =
    StateNotifierProvider<GameListController, GameListState>(
      (ref) => GameListController(
        ref.watch(gameRepositoryProvider),
        ref.watch(localStoreProvider),
        scheduleCollectionRetry: ref.watch(scheduleCollectionRetryProvider),
      ),
    );

enum GameSort {
  popular('한국 인기순'),
  discount('높은 할인율순'),
  price('최저 가격순'),
  newest('최신 출시순'),
  releaseSoon('발매 가까운순');

  const GameSort(this.label);
  final String label;
}

enum GameBrowse {
  sales('할인'),
  all('전체 게임'),
  upcoming('발매 예정');

  const GameBrowse(this.label);
  final String label;
}

/// Filter only known effective selling prices, never catalog/storage records.
bool matchesPricePolicy(GameItem game, DateTime now) {
  final price = game.priceAt(now);
  return price == null || price < 1000 || price >= 5000;
}

bool matchesBrowse(
  GameItem game,
  GameBrowse browse,
  String query,
  DateTime now, {
  bool applyPricePolicy = true,
}) {
  if (applyPricePolicy && !matchesPricePolicy(game, now)) return false;
  if (browse == GameBrowse.upcoming) return game.upcomingAt(now);
  if (browse == GameBrowse.all || query.trim().isNotEmpty) return true;
  final price = game.priceAt(now);
  return game.saleActiveAt(now) && price != null;
}

class GameListState {
  const GameListState({
    this.games = const [],
    this.favorites = const {},
    this.loading = true,
    this.cached = true,
    this.complete = false,
    this.catalogRefreshFailed = false,
    this.updatedAt,
    this.catalogCheckedAt,
    this.error,
    this.storageError,
    this.query = '',
    this.loadingPopularity = false,
    this.loadingPriority = false,
    this.popularityError,
    this.progress,
    this.savingFavorite = false,
    this.editionPending,
    this.editionError,
    this.priceRetryAt,
    this.priceFailureAt,
    this.editionRetryAt,
  });
  final List<GameItem> games;
  final Map<String, GameItem> favorites;
  final bool loading, cached, complete, loadingPopularity, savingFavorite;
  final bool loadingPriority;
  final bool catalogRefreshFailed;
  final DateTime? updatedAt;
  final DateTime? catalogCheckedAt;
  final String? error, storageError, popularityError;
  final int? editionPending;
  final String? editionError;
  final DateTime? priceRetryAt, priceFailureAt, editionRetryAt;
  final String query;
  final CatalogProgress? progress;
  String? get popularitySource {
    for (final game in games) {
      if (game.hasKoreanPopularity) return game.popularitySource;
    }
    for (final game in favorites.values) {
      if (game.hasKoreanPopularity) return game.popularitySource;
    }
    return null;
  }

  String? get popularityPeriod => PopularityIndex.periodLabel(popularitySource);

  bool get busy => loading || loadingPopularity || savingFavorite;
  bool get blocking =>
      (loading && !complete && games.isEmpty) ||
      loadingPopularity ||
      savingFavorite;
  GameListState copyWith({
    List<GameItem>? games,
    Map<String, GameItem>? favorites,
    bool? loading,
    bool? cached,
    bool? complete,
    bool? catalogRefreshFailed,
    DateTime? updatedAt,
    DateTime? catalogCheckedAt,
    String? error,
    bool clearError = false,
    String? storageError,
    bool clearStorageError = false,
    String? query,
    bool? loadingPopularity,
    bool? loadingPriority,
    String? popularityError,
    bool clearPopularityError = false,
    CatalogProgress? progress,
    bool? savingFavorite,
    int? editionPending,
    String? editionError,
    bool clearEditionError = false,
    DateTime? priceRetryAt,
    DateTime? priceFailureAt,
    bool clearPriceRetry = false,
    DateTime? editionRetryAt,
    bool clearEditionRetry = false,
  }) => GameListState(
    games: games ?? this.games,
    favorites: favorites ?? this.favorites,
    loading: loading ?? this.loading,
    cached: cached ?? this.cached,
    complete: complete ?? this.complete,
    catalogRefreshFailed: catalogRefreshFailed ?? this.catalogRefreshFailed,
    updatedAt: updatedAt ?? this.updatedAt,
    catalogCheckedAt: catalogCheckedAt ?? this.catalogCheckedAt,
    error: clearError ? null : error ?? this.error,
    storageError: clearStorageError ? null : storageError ?? this.storageError,
    query: query ?? this.query,
    loadingPopularity: loadingPopularity ?? this.loadingPopularity,
    loadingPriority: loadingPriority ?? this.loadingPriority,
    popularityError: clearPopularityError
        ? null
        : popularityError ?? this.popularityError,
    progress: progress ?? this.progress,
    savingFavorite: savingFavorite ?? this.savingFavorite,
    editionPending: editionPending ?? this.editionPending,
    editionError: clearEditionError ? null : editionError ?? this.editionError,
    priceRetryAt: clearPriceRetry ? null : priceRetryAt ?? this.priceRetryAt,
    priceFailureAt: clearPriceRetry
        ? null
        : priceFailureAt ?? this.priceFailureAt,
    editionRetryAt: clearEditionRetry
        ? null
        : editionRetryAt ?? this.editionRetryAt,
  );
}

class GameListController extends StateNotifier<GameListState> {
  GameListController(
    this.repository,
    this.store, {
    DateTime Function()? clock,
    this.scheduleCollectionRetry,
  }) : _clock = clock ?? DateTime.now,
       super(
         GameListState(
           games: store.readGames().map(_koreanRanksOnly).toList(),
           complete: store.catalogComplete,
           catalogRefreshFailed: store.catalogRefreshFailed,
           favorites: {
             for (final g in store.readFavorites()) g.id: _koreanRanksOnly(g),
           },
           updatedAt: store.cachedAt,
           catalogCheckedAt: store.catalogCheckedAt,
           error: store.collectionError,
         ),
       );
  final GameRepository repository;
  final LocalStore store;
  final DateTime Function() _clock;
  static GameItem _koreanRanksOnly(GameItem game) =>
      game.hasKoreanPopularity ? game : game.withPopularityRank(null);
  void _reloadSnapshot() {
    _catalogAt = store.catalogFetchedAt;
    _catalogProcessedAt = store.catalogProcessedAt;
    state = state.copyWith(
      games: _ranked(store.readGames().map(_koreanRanksOnly).toList()),
      complete: store.catalogComplete,
      catalogRefreshFailed: store.catalogRefreshFailed,
      catalogCheckedAt: store.catalogCheckedAt,
      updatedAt: store.cachedAt,
      cached: true,
      error: store.collectionError,
      clearError: store.collectionError == null,
    );
  }

  final Set<String> _favoriteWrites = {};
  PopularityIndex? _popularity;
  bool _refreshing = false;
  bool _priorityQueued = false;
  void _runQueuedPriority() {
    if (mounted &&
        _priorityQueued &&
        !_refreshing &&
        !state.loadingPopularity &&
        !state.savingFavorite) {
      _priorityQueued = false;
      unawaited(refreshPriority());
    }
  }

  DateTime? _catalogAt;
  DateTime? _catalogProcessedAt;
  final Set<String> _visibleIds = {};
  final Map<String, DateTime> _priorityAttempts = {};
  final List<DateTime> _catalogAttempts = [];
  static const priorityLifetime = Duration(minutes: 30);

  void setPriorityIds(Iterable<String> ids) {
    _visibleIds
      ..clear()
      ..addAll(ids);
  }

  Set<String> _pricePriorityIds() => {..._visibleIds, ...state.favorites.keys};

  Future<void> _applyPriceBatch(List<GameItem> games) async {
    if (!mounted) throw StateError('가격 갱신이 취소되었습니다.');
    final updates = {for (final game in games) game.id: game};
    state = state.copyWith(
      games: state.games.map((g) {
        final price = updates[g.id];
        if (price == null) return g;
        final data = price.toJson();
        return GameItem.fromJson({
          ...g.toJson(),
          for (final key in [
            'regularPrice',
            'discountPrice',
            'discountStart',
            'discountEnd',
            'priceCheckedAt',
          ])
            key: data[key],
        });
      }).toList(),
    );
    try {
      if (store is PriceCheckpointStore) {
        await (store as PriceCheckpointStore).savePriceBatch(games);
      } else {
        await _saveCache();
      }
      await _syncFavorites(games);
    } on Object {
      if (mounted) {
        state = state.copyWith(storageError: '확인된 가격을 기기에 저장하지 못했습니다.');
      }
      rethrow;
    }
  }

  Future<void> _applyStoreSales(List<GameItem> priced) async {
    if (!mounted) throw StateError('할인 목록 갱신이 취소되었습니다.');
    final now = _clock().toUtc();
    final merged = {for (final game in state.games) game.id: game};
    var metadataChanged = false;
    for (final game in priced) {
      final previous = merged[game.id];
      if (previous != null || game.saleActiveAt(now)) {
        merged[game.id] = game;
        metadataChanged |=
            previous == null || previous.hardware != game.hardware;
      }
    }
    if (metadataChanged) {
      state = state.copyWith(games: _ranked(merged.values.toList()));
      await _saveCache();
      await _syncFavorites(priced);
    } else {
      await _applyPriceBatch(
        priced.where((game) => merged.containsKey(game.id)).toList(),
      );
    }
  }

  final Future<void> Function(DateTime, CollectionRetryKind)?
  scheduleCollectionRetry;
  PriceRetry? _priceRetry;

  Future<void> _loadPriceRetry() async {
    final storage = store;
    if (storage is! PriceRetryStore) return;
    _priceRetry = await (storage as PriceRetryStore).readPriceRetry();
    if (mounted) {
      state = state.copyWith(
        priceRetryAt: _priceRetry?.at,
        priceFailureAt: _priceRetry?.failedAt,
        clearPriceRetry: _priceRetry == null,
      );
    }
  }

  Future<void> _setPriceRetry(PriceRetry? retry) async {
    _priceRetry = retry;
    if (mounted) {
      state = state.copyWith(
        priceRetryAt: retry?.at,
        priceFailureAt: retry?.failedAt,
        clearPriceRetry: retry == null,
      );
    }
    final storage = store;
    if (storage is PriceRetryStore) {
      await (storage as PriceRetryStore).writePriceRetry(retry);
    }
  }

  bool _waitingForPriceRetry(DateTime now) =>
      _priceRetry?.at.isAfter(now) ?? false;

  Future<void> _queuePriceRetry(Object error, DateTime since) async {
    final failedAt = _clock().toUtc();
    final at = collectionRetryAt(error, failedAt);
    try {
      if (at == null) {
        if (_priceRetry != null) await _setPriceRetry(null);
        return;
      }
      await _setPriceRetry((at: at, since: since, failedAt: failedAt));
      await _scheduleRetry(at, CollectionRetryKind.prices);
    } on Object {
      if (mounted) {
        state = state.copyWith(storageError: '가격 재시도 일정을 저장하지 못했습니다.');
      }
    }
  }

  Future<void> _scheduleRetry(DateTime at, CollectionRetryKind kind) async {
    try {
      await scheduleCollectionRetry?.call(at, kind);
    } on Object {
      // The foreground timer and daily worker can still resume.
    }
  }

  Future<void> _refreshPriorityUnlocked() async {
    final now = _clock().toUtc();
    if (_priceRetry != null) return;
    final ids = _pricePriorityIds();
    if (ids.isEmpty) return;
    final all = {...state.favorites, for (final g in state.games) g.id: g};
    final games = ids
        .map((id) => all[id])
        .whereType<GameItem>()
        .where(
          (g) =>
              isStoreId(g.id) &&
              (_priorityAttempts[g.id] == null ||
                  now.difference(_priorityAttempts[g.id]!) >=
                      priorityLifetime) &&
              (g.priceCheckedAt == null ||
                  g.priceCheckedAt!.isAfter(now) ||
                  now.difference(g.priceCheckedAt!) >= priorityLifetime),
        )
        .toList();
    if (games.isEmpty) return;
    for (final game in games) {
      _priorityAttempts[game.id] = now;
    }
    state = state.copyWith(loadingPriority: true);
    try {
      final priced = await repository.refreshPrices(
        games,
        onPrices: _applyPriceBatch,
        priceSince: now.subtract(priorityLifetime),
        priorityIds: _pricePriorityIds,
      );
      // Repository doubles or alternate providers may return a single result.
      await _applyPriceBatch(priced);
    } on Object catch (error) {
      if (mounted) {
        state = state.copyWith(error: collectionFailureMessage(error));
        await _queuePriceRetry(error, DailyCollectionPolicy.boundary(now));
        await _saveCache();
      }
    } finally {
      if (mounted) state = state.copyWith(loadingPriority: false);
    }
  }

  Future<void> refreshPriority() async {
    if (_refreshing || state.loadingPopularity || state.savingFavorite) {
      _priorityQueued = true;
      return;
    }
    _refreshing = true;
    final coordinated = store is CoordinatedStore
        ? store as CoordinatedStore
        : null;
    var acquired = false;
    try {
      if (coordinated != null) {
        acquired = await coordinated.beginCollection();
        if (!mounted || !acquired) return;
        _reloadSnapshot();
      }
      await _loadPriceRetry();
      await _refreshPriorityUnlocked();
      await _refreshEditionsUnlocked(
        priorityOnly: true,
        maxBases: 20,
        refreshEditionPrices: _priceRetry == null,
      );
    } on Object {
      if (mounted) {
        state = state.copyWith(error: '화면 가격을 확인하지 못했습니다. 저장된 가격을 표시합니다.');
      }
    } finally {
      try {
        if (acquired) await coordinated?.endCollection();
      } finally {
        _refreshing = false;
        _runQueuedPriority();
      }
    }
  }

  void setQuery(String value) => state = state.copyWith(query: value.trim());

  Future<void> _refreshEditionsUnlocked({
    bool priorityOnly = false,
    int maxBases = 100,
    bool refreshEditionPrices = true,
    bool propagatePriceFailure = false,
    DateTime? priceSince,
  }) async {
    final source = repository;
    if (source is! EditionGameRepository ||
        state.games.isEmpty ||
        (state.editionRetryAt?.isAfter(_clock().toUtc()) ?? false)) {
      return;
    }
    try {
      final all = {...state.favorites, for (final g in state.games) g.id: g};
      final visible = _pricePriorityIds();
      final related = {
        ...visible,
        for (final g in all.values)
          if (visible.contains(g.id))
            for (final c in g.components)
              if (c.kind == GameProductKind.application) c.id,
      };
      final result = await (source as EditionGameRepository).collectEditions(
        all.values.toList(),
        priorityIds: related,
        priorityOnly: priorityOnly,
        maxBases: maxBases,
        onProgress: (done, total) {
          if (mounted && !priorityOnly) {
            state = state.copyWith(
              progress: CatalogProgress('본편 포함 에디션 확인 중', done, total),
            );
          }
        },
      );
      if (!mounted) return;
      final previous = {for (final g in state.games) g.id: g};
      final merged = {...previous};
      for (final edition in result.games) {
        final old = previous[edition.id];
        merged[edition.id] = old == null
            ? edition
            : GameItem.fromJson({
                ...edition.toJson(),
                for (final key in [
                  'regularPrice',
                  'discountPrice',
                  'discountStart',
                  'discountEnd',
                  'priceCheckedAt',
                ])
                  key: old.toJson()[key],
              });
      }
      state = state.copyWith(
        games: _ranked(merged.values.toList()),
        editionPending: result.pending,
        editionRetryAt: result.retryAt,
        clearEditionRetry: result.retryAt == null,
        editionError: result.error == null
            ? null
            : '에디션 목록 · ${collectionFailureMessage(result.error!, prices: false)}',
        clearEditionError: result.error == null,
      );
      if (result.retryAt case final at?) {
        if (at.isAfter(_clock().toUtc())) {
          await _scheduleRetry(at, CollectionRetryKind.editions);
        }
      }
      // Catalog metadata is durable before the new edition's price is queried.
      // No price or popularity rank is ever copied from its base game.
      if (result.games.isNotEmpty) await _saveCache();
      final priorities = _pricePriorityIds();
      final targets = result.games
          .where(
            (g) =>
                !priorityOnly ||
                priorities.contains(g.id) ||
                g.components.any((c) => priorities.contains(c.id)),
          )
          .map((g) => merged[g.id]!)
          .toList();
      if (refreshEditionPrices && targets.isNotEmpty) {
        final priced = await repository.refreshPrices(
          targets,
          priceSince:
              priceSince ?? DailyCollectionPolicy.boundary(_clock().toUtc()),
          onPrices: _applyPriceBatch,
          priorityIds: _pricePriorityIds,
        );
        await _applyPriceBatch(priced);
      }
      await _saveCache();
    } on PriceRefreshException catch (error) {
      if (propagatePriceFailure) rethrow;
      if (mounted) {
        state = state.copyWith(error: collectionFailureMessage(error));
        await _queuePriceRetry(
          error,
          DailyCollectionPolicy.boundary(_clock().toUtc()),
        );
        await _saveCache();
      }
    } on Object catch (error) {
      if (mounted) {
        state = state.copyWith(
          editionError:
              '에디션 수집 · ${collectionFailureMessage(error, prices: false)}',
        );
        await _saveCache();
      }
    }
  }

  List<GameItem> _ranked(List<GameItem> games) => _popularity == null
      ? games
      : games
            .map(
              (g) => g.withPopularityRank(
                _popularity!.rankFor(g),
                source: _popularity!.source,
              ),
            )
            .toList();

  Future<void> loadPopularity() async {
    if (_refreshing || state.busy) return;
    _refreshing = true;
    final coordinated = store is CoordinatedStore
        ? store as CoordinatedStore
        : null;
    var acquired = false;
    state = state.copyWith(loadingPopularity: true, clearPopularityError: true);
    try {
      if (coordinated != null) {
        acquired = await coordinated.beginCollection();
        if (!mounted || !acquired) return;
        _reloadSnapshot();
      }
      _popularity = await repository.fetchPopularity();
      if (!mounted) return;
      state = state.copyWith(
        games: _ranked(state.games),
        favorites: {
          for (final g in _ranked(state.favorites.values.toList())) g.id: g,
        },
      );
      await _syncFavorites(state.favorites.values.toList());
      await _saveCache();
    } on Object {
      if (mounted) {
        state = state.copyWith(
          popularityError: '한국 공식 다운로드 순위를 불러오지 못했습니다. 저장된 한국 순위가 있으면 표시합니다.',
        );
      }
    } finally {
      try {
        if (acquired) await coordinated?.endCollection();
      } finally {
        _refreshing = false;
        if (mounted) state = state.copyWith(loadingPopularity: false);
        _runQueuedPriority();
      }
    }
  }

  Future<void> refresh({
    bool force = true,
    bool fullCatalog = false,
    bool prioritizeVisible = true,
    bool resumePrices = false,
    bool editionsOnly = false,
  }) async {
    if (_refreshing || state.loadingPopularity || state.savingFavorite) return;
    _refreshing = true;
    final coordinated = store is CoordinatedStore
        ? store as CoordinatedStore
        : null;
    var acquired = false;
    var pricePhase = false;
    var checkedEditions = false;
    DateTime? retrySince;
    try {
      if (coordinated != null) {
        acquired = await coordinated.beginCollection();
        if (!mounted) return;
        if (!acquired) {
          state = state.copyWith(loading: false);
          return;
        }
        _reloadSnapshot();
      }
      final now = _clock().toUtc();
      if (store is PriceRetryStore) await _loadPriceRetry();
      if (!mounted) return;
      if (editionsOnly || _waitingForPriceRetry(now)) {
        await _refreshEditionsUnlocked(
          maxBases: prioritizeVisible ? 100 : 6000,
          refreshEditionPrices: _priceRetry == null,
        );
        return;
      }
      if (!force && prioritizeVisible && state.games.isNotEmpty) {
        await _refreshPriorityUnlocked();
      }
      if (!mounted || _waitingForPriceRetry(now)) return;
      final retry = _priceRetry;
      final boundary = DailyCollectionPolicy.boundary(now);
      final processedAt =
          _catalogProcessedAt ??
          store.catalogProcessedAt ??
          store.catalogFetchedAt;
      final due =
          retry != null ||
          !state.complete ||
          DailyCollectionPolicy.isDue(now, processedAt, state.updatedAt);
      if (!force && !fullCatalog) {
        if (!due) {
          await _syncFavorites(state.games);
          await _refreshEditionsUnlocked(
            maxBases: prioritizeVisible ? 100 : 6000,
          );
          return;
        }
        final attemptedAt = await coordinated?.lastAutomaticAttempt;
        if (retry == null &&
            attemptedAt != null &&
            !attemptedAt.isAfter(now) &&
            now.difference(attemptedAt) < DailyCollectionPolicy.retryDelay) {
          return;
        }
        await coordinated?.recordAutomaticAttempt(now);
      }
      state = state.copyWith(
        loading: true,
        clearError: true,
        progress: const CatalogProgress('전체 게임 목록 확인 중', 0, 0),
      );
      final catalogAt = _catalogAt ?? store.catalogFetchedAt;
      final checkedAt = state.catalogCheckedAt;
      final catalogDue = DailyCollectionPolicy.isDue(
        now,
        processedAt,
        processedAt,
      );
      final attempts = coordinated == null
          ? _catalogAttempts
                .where(
                  (at) => !at.isBefore(DailyCollectionPolicy.boundary(now)),
                )
                .length
          : await coordinated.catalogAttemptsSince(
              DailyCollectionPolicy.boundary(now),
            );
      if (!force && catalogDue && attempts >= 2 && state.games.isEmpty) {
        state = state.copyWith(
          error: '오늘 목록 자동 재시도 한도에 도달했습니다. 수동 새로고침으로 다시 확인할 수 있습니다.',
        );
        return;
      }
      final reuseMetadata =
          !fullCatalog &&
          state.complete &&
          state.games.isNotEmpty &&
          (retry != null || force || !catalogDue || attempts >= 2);
      if (!reuseMetadata) {
        _catalogAttempts.add(now);
        await coordinated?.recordCatalogAttempt(now);
      }
      final sales =
          retry == null &&
              !resumePrices &&
              repository is StoreSaleGameRepository
          ? repository as StoreSaleGameRepository
          : null;
      final priceSince = retry != null
          ? (retry.since.isAfter(boundary) ? retry.since : boundary)
          : (force || fullCatalog) && !resumePrices
          ? (sales != null ? now : null)
          : boundary;
      retrySince = priceSince ?? now;
      pricePhase = reuseMetadata;
      void progress(CatalogProgress progress) {
        if (mounted) state = state.copyWith(progress: progress);
      }

      String? salesError;
      if (sales != null) {
        progress(const CatalogProgress('스토어 할인 확인 중', 0, 0));
        try {
          await sales.collectStoreSales(
            cached: state.games,
            onPrices: _applyStoreSales,
            onProgress: progress,
          );
        } on Object catch (error) {
          final cause = error is PriceRefreshException ? error.cause : error;
          if (error is PriceRefreshException &&
              collectionRetryAt(cause, now) != null) {
            pricePhase = true;
            rethrow;
          }
          salesError = '스토어 할인 목록 일부를 확인하지 못했습니다.';
        }
        if (!mounted) return;
      }

      List<GameItem> games;
      try {
        games = await repository.fetchCatalog(
          metadata: reuseMetadata ? state.games : null,
          onProgress: progress,
          onPrices: _applyPriceBatch,
          priceSince: priceSince,
          priorityIds: _pricePriorityIds,
          onMetadata: (update) async {
            if (!mounted) throw StateError('목록 갱신이 취소되었습니다.');
            final old = {for (final game in state.games) game.id: game};
            final merged = {...old};
            for (final game in update.games) {
              final previous = old[game.id];
              merged[game.id] = previous == null
                  ? game
                  : GameItem.fromJson({
                      ...game.toJson(),
                      for (final key in [
                        'regularPrice',
                        'discountPrice',
                        'discountStart',
                        'discountEnd',
                        'priceCheckedAt',
                      ])
                        key: previous.toJson()[key],
                      'popularityRank': previous.platform == game.platform
                          ? previous.popularityRank
                          : null,
                      'popularitySource': previous.platform == game.platform
                          ? previous.popularitySource
                          : null,
                    });
            }
            final at = _clock().toUtc();
            _catalogAt = update.complete ? at : catalogAt;
            // Valid partial metadata is useful daily work. Keep completeness
            // separate so a changing upstream count cannot trigger full loops.
            _catalogProcessedAt = at;
            state = state.copyWith(
              games: _ranked(merged.values.toList()),
              complete: true,
              catalogCheckedAt: at,
              catalogRefreshFailed: !update.complete,
              cached: true,
            );
            await _saveCache();
            pricePhase = true;
            return state.games;
          },
        );
      } on CatalogMetadataException {
        if (!mounted ||
            !state.complete ||
            state.games.isEmpty ||
            checkedAt == null ||
            now.isBefore(checkedAt)) {
          rethrow;
        }
        // Keep the previously verified full catalog and its original date.
        // Never publish the incomplete collection as the new catalog.
        state = state.copyWith(
          catalogRefreshFailed: true,
          catalogCheckedAt: now,
        );
        pricePhase = true;
        games = await repository.refreshPrices(
          state.games,
          onProgress: progress,
          onPrices: _applyPriceBatch,
          priceSince: priceSince,
          priorityIds: _pricePriorityIds,
        );
      }
      if (!mounted) return;
      if (games.isEmpty) throw const FormatException('전체 목록이 비어 있습니다.');
      _catalogAt ??= catalogAt;
      final previousRanks = {for (final g in state.games) g.id: g};
      final ranked = _popularity == null
          ? games
                .map(
                  (g) => g.withPopularityRank(
                    previousRanks[g.id]?.popularityRank,
                    source: previousRanks[g.id]?.popularitySource,
                  ),
                )
                .toList()
          : _ranked(games);
      state = state.copyWith(
        games: ranked,
        complete: true,
        cached: false,
        error: salesError,
        clearError: salesError == null,
      );
      await _saveCache();
      await _syncFavorites(ranked);
      if (!mounted) return;
      checkedEditions = true;
      await _refreshEditionsUnlocked(
        maxBases: prioritizeVisible ? 100 : 6000,
        propagatePriceFailure: true,
        priceSince: retrySince,
      );
      if (!mounted) return;
      final ids = state.games.map((g) => g.id).toSet();
      final absent = state.favorites.values
          .where((g) => !ids.contains(g.id))
          .toList();
      if (absent.isNotEmpty) {
        await _syncFavorites(
          await repository.refreshPrices(
            absent,
            priceSince: priceSince,
            priorityIds: _pricePriorityIds,
          ),
        );
      }
      if (!mounted) return;
      if (retry != null) await _setPriceRetry(null);
      state = state.copyWith(updatedAt: _clock().toUtc());
      await _saveCache();
    } on Object catch (error) {
      if (mounted) {
        state = state.copyWith(
          cached: true,
          error:
              error is CatalogMetadataException && error.cause is! DioException
              ? error.message
              : collectionFailureMessage(error, prices: pricePhase),
        );
      }
      if (mounted) {
        if (pricePhase && retrySince != null) {
          await _queuePriceRetry(error, retrySince);
        }
        await _saveCache();
        if (pricePhase && !checkedEditions) {
          await _refreshEditionsUnlocked(
            maxBases: prioritizeVisible ? 100 : 6000,
            refreshEditionPrices: false,
          );
        }
      }
    } finally {
      try {
        if (acquired) await coordinated?.endCollection();
      } finally {
        _refreshing = false;
        if (mounted) state = state.copyWith(loading: false);
        _runQueuedPriority();
      }
    }
  }

  Future<void> _saveCache() async {
    if (!state.complete) return;
    try {
      await store.saveGames(
        state.games,
        state.updatedAt,
        catalogAt: _catalogAt ?? store.catalogFetchedAt,
        catalogCheckedAt: state.catalogCheckedAt,
        catalogRefreshFailed: state.catalogRefreshFailed,
        catalogProcessedAt: _catalogProcessedAt ?? store.catalogProcessedAt,
        collectionError: state.error,
        pricesPartial:
            state.updatedAt == null &&
            state.games.any((g) => g.priceCheckedAt != null),
      );
    } on Object {
      if (mounted) {
        state = state.copyWith(storageError: '조회 결과를 기기에 저장하지 못했습니다.');
      }
    }
  }

  Future<void> _syncFavorites(List<GameItem> games) async {
    for (final game in games) {
      if (!mounted ||
          !state.favorites.containsKey(game.id) ||
          _favoriteWrites.contains(game.id)) {
        continue;
      }
      // Preserve a previously verified Korean title when a price refresh uses
      // original metadata or completes before title enrichment.
      final old = state.favorites[game.id]!;
      final updated = hasHangul(old.name) && !hasHangul(game.name)
          ? game.withName(old.name)
          : game;
      try {
        _favoriteWrites.add(game.id);
        await store.saveFavorite(updated);
        if (mounted && state.favorites.containsKey(game.id)) {
          state = state.copyWith(
            favorites: {...state.favorites, game.id: updated},
          );
        }
      } on Object {
        if (mounted) {
          state = state.copyWith(storageError: '관심 게임 정보를 저장하지 못했습니다.');
        }
      } finally {
        _favoriteWrites.remove(game.id);
      }
    }
  }

  Future<void> toggleFavorite(GameItem game) async {
    if (state.blocking || _favoriteWrites.contains(game.id)) return;
    state = state.copyWith(savingFavorite: true);
    _favoriteWrites.add(game.id);
    final remove = state.favorites.containsKey(game.id);
    try {
      if (remove) {
        await store.removeFavorite(game.id);
      } else {
        await store.saveFavorite(game);
      }
      if (!mounted) return;
      final next = {...state.favorites};
      if (remove) {
        next.remove(game.id);
      } else {
        next[game.id] = game;
      }
      state = state.copyWith(favorites: next, clearStorageError: true);
    } on Object {
      if (mounted) {
        state = state.copyWith(storageError: '찜을 저장하지 못했습니다. 다시 시도해 주세요.');
      }
    } finally {
      _favoriteWrites.remove(game.id);
      if (mounted) state = state.copyWith(savingFavorite: false);
      _runQueuedPriority();
    }
  }
}

List<GameItem> filterAndSortGames(
  Iterable<GameItem> source, {
  required String genre,
  required String query,
  required GameSort sort,
  required DateTime now,
  int? discountBand,
  GamePlatform? platform,
  bool applyPricePolicy = true,
}) {
  assert(
    discountBand == null ||
        (discountBand >= 0 && discountBand <= 100 && discountBand % 10 == 0),
  );
  const aliases = {
    '액션': ['액션', 'action'],
    'RPG': ['rpg', '롤플레잉', 'role-playing'],
    '어드벤처': ['어드벤처', '어드벤쳐', 'adventure'],
    '퍼즐': ['퍼즐', 'puzzle'],
    '시뮬레이션': ['시뮬레이션', 'simulation'],
    '스포츠': ['스포츠', 'sports'],
  };
  final needle = normalizeSearch(query);
  final filtered = source.where((game) {
    if (applyPricePolicy && !matchesPricePolicy(game, now)) return false;
    if (sort == GameSort.popular &&
        (!game.hasKoreanPopularity || !game.saleActiveAt(now))) {
      return false;
    }
    final matchesName =
        needle.isEmpty ||
        normalizeSearch(game.name).contains(needle) ||
        normalizeSearch(game.originalName).contains(needle);
    final keys = aliases[genre] ?? [genre.toLowerCase()];
    final matchesGenre =
        genre == '전체' ||
        (genre == '미분류' && game.genres.isEmpty) ||
        game.genres.any(
          (g) => keys.any((key) => g.toLowerCase().contains(key)),
        );
    final matchesPlatform = platform == null || game.platform == platform;
    final matchesDiscount =
        discountBand == null ||
        (game.saleActiveAt(now) &&
            game.discountRateAt(now) ~/ 10 * 10 == discountBand);
    return matchesName && matchesGenre && matchesPlatform && matchesDiscount;
  }).toList();
  filtered.sort((a, b) {
    if (sort == GameSort.popular && a.platform != b.platform) {
      return a.platform.index.compareTo(b.platform.index);
    }
    final result = switch (sort) {
      GameSort.popular => (a.popularityRank ?? 1 << 30).compareTo(
        b.popularityRank ?? 1 << 30,
      ),
      GameSort.discount => compareDiscount(a, b, now),
      GameSort.price => (a.priceAt(now) ?? 1 << 60).compareTo(
        b.priceAt(now) ?? 1 << 60,
      ),
      GameSort.newest => (b.releaseDate ?? DateTime(1970)).compareTo(
        a.releaseDate ?? DateTime(1970),
      ),
      GameSort.releaseSoon => (a.releaseDate ?? DateTime(9999)).compareTo(
        b.releaseDate ?? DateTime(9999),
      ),
    };
    if (result != 0) return result;
    if (sort == GameSort.popular) {
      final discount = compareDiscount(a, b, now);
      if (discount != 0) return discount;
    }
    final name = a.name.compareTo(b.name);
    return name != 0 ? name : a.id.compareTo(b.id);
  });
  return filtered;
}

int compareDiscount(GameItem a, GameItem b, DateTime now) {
  final ar = a.regularPrice ?? 0, br = b.regularPrice ?? 0;
  final ad = a.saleActiveAt(now) && ar > 0 ? ar - a.discountPrice! : 0;
  final bd = b.saleActiveAt(now) && br > 0 ? br - b.discountPrice! : 0;
  return (bd * (ar > 0 ? ar : 1)).compareTo(ad * (br > 0 ? br : 1));
}

String normalizeSearch(String value) {
  var text = value.toLowerCase().replaceAll('é', 'e');
  const aliases = {
    '포켓몬스터': '포켓몬',
    'persona': '페르소나',
    'pokemon': '포켓몬',
    'pokémon': '포켓몬',
    'scarlet': '스칼렛',
    'violet': '바이올렛',
    'mario': '마리오',
    'zelda': '젤다',
    'animal crossing': '동물의숲',
  };
  for (final entry in aliases.entries) {
    text = text.replaceAll(entry.key, entry.value);
  }
  return text.replaceAll(RegExp(r'[^a-z0-9가-힣]'), '');
}
