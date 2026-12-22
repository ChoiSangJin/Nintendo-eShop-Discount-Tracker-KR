import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_flutter/hive_flutter.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:switch_sale_tracker/data/datasources/korean_title_resolver.dart';
import 'package:switch_sale_tracker/data/datasources/local_store.dart';
import 'package:switch_sale_tracker/data/repositories/game_repository.dart';
import 'package:switch_sale_tracker/data/services/catalog_database.dart';
import 'package:switch_sale_tracker/data/services/daily_collection_policy.dart';
import 'package:switch_sale_tracker/domain/models/game_item.dart';
import 'package:switch_sale_tracker/presentation/controllers/game_list_controller.dart';
import 'support/fakes.dart';

List<String> ids(RequestOptions options) =>
    (options.queryParameters['ids'] as String).split(',');
Map<String, dynamic> prices(Iterable<String> ids) => {
  'prices': [
    for (final id in ids)
      {
        'title_id': id,
        'regular_price': {'raw_value': '50000'},
        'discount_price': {'raw_value': '20000'},
      },
  ],
};
NintendoGameRepository repository(Dio dio, LocalStore store) =>
    NintendoGameRepository(
      dio,
      KoreanTitleResolver(dio, store),
      priceRequestInterval: Duration.zero,
    );

class _RetryStore extends MemoryStore implements PriceRetryStore {
  PriceRetry? retry;

  @override
  Future<PriceRetry?> readPriceRetry() async => retry;

  @override
  Future<void> writePriceRetry(PriceRetry? value) async => retry = value;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'a new controller waits for Retry-After and resumes only unchecked prices',
    () async {
      final store = _RetryStore();
      var now = DateTime.now().toUtc();
      final old = now.subtract(const Duration(days: 1));
      final games = List.generate(
        31,
        (i) => exampleGame(id: '${70010000000000 + i}', priceCheckedAt: old),
      );
      await store.saveGames(games, old, catalogAt: now);
      final scheduled = <(DateTime, CollectionRetryKind)>[];
      final calls = <List<String>>[];
      final dio = Dio();
      addTearDown(dio.close);
      var fail = true;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (request, handler) {
            if (request.uri.path == '/digital/sale') {
              handler.resolve(Response(requestOptions: request, data: ''));
              return;
            }
            final batch = ids(request);
            calls.add(batch);
            if (fail && batch.contains(games.last.id)) {
              handler.reject(
                DioException(
                  requestOptions: request,
                  type: DioExceptionType.badResponse,
                  response: Response(
                    requestOptions: request,
                    statusCode: 429,
                    headers: Headers.fromMap({
                      'retry-after': ['60'],
                    }),
                  ),
                ),
              );
            } else {
              handler.resolve(
                Response(requestOptions: request, data: prices(batch)),
              );
            }
          },
        ),
      );
      GameListController controller() => GameListController(
        repository(dio, store),
        store,
        clock: () => now,
        scheduleCollectionRetry: (at, kind) async => scheduled.add((at, kind)),
      );
      final first = controller();
      await first.refresh();
      expect(first.state.error, contains('HTTP 429'));
      expect(scheduled, [
        (now.add(const Duration(minutes: 1)), CollectionRetryKind.prices),
      ]);
      expect(
        store.games.where((game) => game.priceCheckedAt != old),
        hasLength(30),
      );
      first.dispose();

      final resumed = controller();
      addTearDown(resumed.dispose);
      fail = false;
      calls.clear();
      await resumed.refresh(force: false);
      expect(calls, isEmpty);
      now = now.add(const Duration(seconds: 61));
      await resumed.refresh(force: false, prioritizeVisible: false);
      expect(calls, [
        [games.last.id],
      ]);
      expect(resumed.state.priceRetryAt, isNull);
      expect(store.retry, isNull);
      expect(resumed.state.error, isNull);
      expect(resumed.state.updatedAt, now);
    },
  );

  test('reopens a multi-megabyte catalog saved in one SQLite value', () async {
    final dir = await Directory.systemTemp.createTemp('catalog-large-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/catalog.db';
    final text = List.filled(300000, '할인🎮').join();
    final writer = await CatalogDatabase.open(
      path: path,
      factory: databaseFactoryFfi,
    );
    await writer.save({'games': [], 'payload': text});
    await writer.close();

    final reader = await CatalogDatabase.open(
      path: path,
      factory: databaseFactoryFfi,
    );
    addTearDown(reader.close);
    expect(reader.snapshot!['payload'], text);
  });

  test(
    'opening the foreground database recovers while a background transaction is committing',
    () async {
      final dir = await Directory.systemTemp.createTemp('catalog-opening-');
      final path = '${dir.path}/catalog.db';
      final writer = await CatalogDatabase.open(
        path: path,
        factory: databaseFactoryFfi,
      );
      await writer.save({'games': [], 'generation': 1});
      final locked = Completer<void>();
      final release = Completer<void>();
      final pending = writer.db.transaction((tx) async {
        await tx.update(
          'state',
          {
            'value': jsonEncode({'games': [], 'generation': 2}),
          },
          where: 'key = ?',
          whereArgs: ['catalog'],
        );
        locked.complete();
        await release.future;
      });
      await locked.future;
      final opening = CatalogDatabase.open(
        path: path,
        factory: databaseFactoryFfi,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      release.complete();
      await pending;
      final reader = await opening.timeout(const Duration(seconds: 3));
      expect(reader.snapshot!['generation'], anyOf(1, 2));
      await reader.reload();
      expect(reader.snapshot!['generation'], 2);
      await reader.close();
      await writer.close();
      await dir.delete(recursive: true);
    },
  );

  test(
    'fresh catalog metadata wins over an older favorite during priority refresh',
    () async {
      final store = MemoryStore();
      final now = DateTime.now().toUtc();
      await store.saveGames([
        exampleGame(name: '최신 공식 제목', genres: ['퍼즐']),
      ], now);
      await store.saveFavorite(
        exampleGame(
          name: '이전 관심 제목',
          genres: ['액션'],
          priceCheckedAt: now.subtract(const Duration(hours: 2)),
        ),
      );
      final repo = FakeRepository();
      final controller = GameListController(repo, store);
      controller.setPriorityIds([store.games.first.id]);
      await controller.refreshPriority();
      expect(repo.priceRefreshCalls, 0);
      expect(controller.state.games.single.name, '최신 공식 제목');
      expect(controller.state.games.single.genres, ['퍼즐']);
      controller.dispose();
    },
  );

  test(
    'network-wide failure stops queued requests instead of retrying the whole catalog',
    () async {
      final dio = Dio();
      var calls = 0;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            calls++;
            h.reject(
              DioException(
                requestOptions: o,
                response: Response(requestOptions: o, statusCode: 503),
              ),
            );
          },
        ),
      );
      final games = List.generate(
        300,
        (i) => exampleGame(id: '${70010000000000 + i}'),
      );
      await expectLater(
        repository(dio, MemoryStore()).refreshPrices(games),
        throwsA(
          isA<PriceRefreshException>().having(
            (e) => e.failedIds.length,
            'unfinished catalog IDs',
            300,
          ),
        ),
      );
      expect(calls, lessThanOrEqualTo(12));
      dio.close();
    },
  );

  test(
    'successful price batches checkpoint immediately and only failed IDs are retried after restart',
    () async {
      final store = MemoryStore();
      final old = DateTime.now().toUtc().subtract(const Duration(days: 2));
      final games = List.generate(
        61,
        (i) => exampleGame(id: '${70010000000000 + i}', priceCheckedAt: old),
      );
      await store.saveGames(games, old);
      final dio = Dio();
      var fail = true;
      final calls = <List<String>>[];
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            final batch = ids(o);
            calls.add(batch);
            if (fail && batch.contains(games[30].id)) {
              h.reject(
                DioException(
                  requestOptions: o,
                  type: DioExceptionType.connectionTimeout,
                ),
              );
            } else {
              h.resolve(Response(requestOptions: o, data: prices(batch)));
            }
          },
        ),
      );
      var saving = false;
      var checkpoints = 0;
      Future<void> save(List<GameItem> updated) async {
        expect(saving, isFalse);
        saving = true;
        await Future<void>.delayed(const Duration(milliseconds: 2));
        final byId = {for (final g in updated) g.id: g};
        await store.saveGames(
          store.games.map((g) => byId[g.id] ?? g).toList(),
          old,
        );
        checkpoints++;
        saving = false;
      }

      await expectLater(
        repository(dio, store).refreshPrices(games, onPrices: save),
        throwsA(
          isA<PriceRefreshException>().having(
            (e) => e.failedIds.length,
            'remaining IDs',
            30,
          ),
        ),
      );
      expect(checkpoints, 2);
      expect(
        calls.length,
        4,
      ); // Two successful requests plus a failed request and one retry.
      expect(
        store.games.where((g) => g.priceCheckedAt!.isAfter(old)),
        hasLength(31),
      );
      expect(store.cachedAt, old); // A partial pass never claims full success.
      fail = false;
      calls.clear();
      final resumed = GameListController(repository(dio, store), store);
      await resumed.refresh(resumePrices: true);
      expect(resumed.state.error, isNull);
      expect(resumed.state.updatedAt!.isAfter(old), isTrue);
      resumed.dispose();
      expect(calls.single.length, 30);
      expect(
        calls.single.toSet(),
        games.sublist(30, 60).map((g) => g.id).toSet(),
      );
      expect(store.games.every((g) => g.discountPrice == 20000), isTrue);
      dio.close();
    },
  );

  test(
    'missing price entries preserve previous prices and remain due',
    () async {
      final store = MemoryStore();
      final old = DateTime.now().toUtc().subtract(const Duration(days: 2));
      final games = [
        exampleGame(priceCheckedAt: old),
        exampleGame(id: '70010000000002', priceCheckedAt: old),
      ];
      var saved = games;
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (o, h) {
              h.resolve(
                Response(requestOptions: o, data: prices([games.first.id])),
              );
            },
          ),
        );
      await expectLater(
        repository(dio, store).refreshPrices(
          games,
          onPrices: (batch) async {
            final updates = {for (final g in batch) g.id: g};
            saved = saved.map((g) => updates[g.id] ?? g).toList();
          },
        ),
        throwsA(isA<PriceRefreshException>()),
      );
      expect(saved.first.discountPrice, 20000);
      expect(saved.last.discountPrice, 25000);
      expect(saved.last.priceCheckedAt, old);
      dio.close();
    },
  );

  test(
    'changing visible IDs reprioritizes the next free request slot',
    () async {
      final dio = Dio();
      final store = MemoryStore();
      final games = List.generate(
        180,
        (i) => exampleGame(id: '${70010000000000 + i}'),
      );
      final requests = <RequestOptions>[];
      final held = <RequestInterceptorHandler>[];
      final ready = Completer<void>();
      var released = false;
      var priority = <String>{};
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            requests.add(o);
            if (!released) {
              held.add(h);
              if (held.length == 4) ready.complete();
            } else {
              h.resolve(Response(requestOptions: o, data: prices(ids(o))));
            }
          },
        ),
      );
      final result = repository(
        dio,
        store,
      ).refreshPrices(games, priorityIds: () => priority);
      await ready.future;
      priority = {games.last.id};
      released = true;
      held[0].resolve(
        Response(requestOptions: requests[0], data: prices(ids(requests[0]))),
      );
      for (var i = 1; i < held.length; i++) {
        held[i].resolve(
          Response(requestOptions: requests[i], data: prices(ids(requests[i]))),
        );
      }
      expect(await result, hasLength(180));
      expect(ids(requests[4]).first, games.last.id);
      dio.close();
    },
  );

  test(
    'cold-start metadata cache survives price deltas and compacts atomically',
    () async {
      final dir = await Directory.systemTemp.createTemp('price-delta-');
      Hive.init(dir.path);
      final path = '${dir.path}/catalog.db';
      Future<HiveLocalStore> open() async => HiveLocalStore(
        await Hive.openBox('cache'),
        await Hive.openBox('favorites'),
        await Hive.openBox('titles'),
        database: await CatalogDatabase.open(
          path: path,
          factory: databaseFactoryFfi,
        ),
      );
      var store = await open();
      final now = DateTime.now().toUtc();
      final meta = [
        exampleGame(regular: null, discount: null),
        exampleGame(id: '70010000000002', regular: null, discount: null),
      ];
      await store.saveGames(
        meta,
        null,
        catalogAt: now,
        catalogCheckedAt: now,
        catalogProcessedAt: now,
      );
      await store.beginCollection();
      final updated = meta.first.withPrice(
        (prices([meta.first.id])['prices'] as List).first
            as Map<String, dynamic>,
        now,
      );
      await store.savePriceBatch([updated]);
      final raw =
          jsonDecode(
                (await store.database!.db.query(
                      'state',
                      where: 'key = ?',
                      whereArgs: ['catalog'],
                    )).single['value']
                    as String,
              )
              as Map;
      expect(
        (raw['games'] as List).first['discountPrice'],
        isNull,
      ); // Base snapshot was not rewritten.
      await store.close();
      store = await open();
      try {
        expect(store.catalogComplete, isTrue);
        expect(store.cachedAt, isNull);
        expect(store.readGames().first.discountPrice, 20000);
        expect(store.readGames().last.discountPrice, isNull);
        await store.seedCatalog();
        expect(
          store.readGames(),
          hasLength(2),
        ); // Never replace resumed work with the bundled seed.
        await store.beginCollection();
        await store.saveGames(
          store.readGames(),
          now,
          catalogAt: now,
          catalogProcessedAt: now,
        );
        expect(
          await store.database!.db.query(
            'state',
            where: 'key LIKE ?',
            whereArgs: ['price:%'],
          ),
          isEmpty,
        );
      } finally {
        await store.close();
        await dir.delete(recursive: true);
      }
    },
  );

  test(
    'priority page and favorites are priced before metadata, then skipped in the whole pass',
    () async {
      final now = DateTime.now().toUtc();
      final old = now.subtract(const Duration(days: 2));
      final store = MemoryStore();
      final page = exampleGame(priceCheckedAt: old);
      final other = exampleGame(id: '70010000000002', priceCheckedAt: old);
      final favorite = exampleGame(id: '70010000000003', priceCheckedAt: old);
      await store.saveGames([page, other], old);
      await store.saveFavorite(favorite);
      final requested = <List<String>>[];
      RequestInterceptorHandler? metadata;
      RequestOptions? metadataOptions;
      final reachedMetadata = Completer<void>();
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (o, h) {
              if (o.uri.path == '/kr/api/software') {
                metadata = h;
                metadataOptions = o;
                reachedMetadata.complete();
              } else {
                requested.add(ids(o));
                h.resolve(Response(requestOptions: o, data: prices(ids(o))));
              }
            },
          ),
        );
      final controller = GameListController(repository(dio, store), store);
      controller.setPriorityIds([page.id]);
      final result = controller.refresh(force: false);
      await reachedMetadata.future;
      expect(requested.single.toSet(), {page.id, favorite.id});
      expect(controller.state.games.first.discountPrice, 20000);
      expect(store.readFavorites().single.discountPrice, 20000);
      metadata!.reject(DioException(requestOptions: metadataOptions!));
      await result;
      expect(requested.length, 2);
      expect(requested.last, [other.id]);
      controller.dispose();
      dio.close();
    },
  );

  test(
    'catalog automatic retry quota survives restarts and resets at the next Korean day',
    () async {
      final dir = await Directory.systemTemp.createTemp('catalog-quota-');
      Hive.init(dir.path);
      Future<HiveLocalStore> open() async => HiveLocalStore(
        await Hive.openBox('quota-cache'),
        await Hive.openBox('quota-favorites'),
        await Hive.openBox('quota-titles'),
        database: await CatalogDatabase.open(
          path: '${dir.path}/catalog.db',
          factory: databaseFactoryFfi,
        ),
      );
      var store = await open();
      var now = DateTime.utc(2026, 12, 1, 5);
      await store.saveGames([
        exampleGame(),
      ], now.subtract(const Duration(days: 2)));
      final repo = FakeRepository()
        ..catalogFailure = CatalogMetadataException(
          const FormatException('목록 연결 실패'),
        );
      for (var i = 0; i < 3; i++) {
        final controller = GameListController(repo, store, clock: () => now);
        await controller.refresh(force: false, prioritizeVisible: false);
        controller.dispose();
        await store.close();
        store = await open();
        now = now.add(const Duration(minutes: 31));
      }
      expect(repo.metadataReuse, [false, false, true]);
      expect(
        await store.catalogAttemptsSince(DailyCollectionPolicy.boundary(now)),
        2,
      );
      now = now.add(const Duration(days: 1));
      final controller = GameListController(repo, store, clock: () => now);
      await controller.refresh(force: false, prioritizeVisible: false);
      expect(repo.metadataReuse.last, isFalse);
      controller.dispose();
      await store.close();
      await dir.delete(recursive: true);
    },
  );

  test(
    'valid partial catalog counts as daily processing without claiming complete metadata',
    () async {
      final now = DateTime.now().toUtc();
      final old = now.subtract(const Duration(days: 2));
      final store = MemoryStore();
      await store.saveGames([exampleGame(priceCheckedAt: old)], old);
      var catalogCalls = 0;
      final dio = Dio()
        ..interceptors.add(
          InterceptorsWrapper(
            onRequest: (o, h) {
              if (o.uri.path == '/kr/api/software') {
                catalogCalls++;
                h.resolve(
                  Response(
                    requestOptions: o,
                    data: {
                      'total': 2,
                      'items': [
                        {
                          'sys': {'id': 'one'},
                          'nsuid': '70010000000001',
                          'title': '확인한 게임',
                        },
                      ],
                    },
                  ),
                );
              } else {
                h.resolve(Response(requestOptions: o, data: prices(ids(o))));
              }
            },
          ),
        );
      final first = GameListController(repository(dio, store), store);
      await first.refresh(force: false, prioritizeVisible: false);
      expect(store.catalogRefreshFailed, isTrue);
      expect(store.catalogFetchedAt, old);
      expect(store.catalogProcessedAt, isNotNull);
      expect(store.cachedAt!.isAfter(old), isTrue);
      final count = catalogCalls;
      first.dispose();
      final restored = GameListController(repository(dio, store), store);
      await restored.refresh(force: false, prioritizeVisible: false);
      expect(
        catalogCalls,
        count,
      ); // No reverse/whole scan loop every 30 minutes.
      restored.dispose();
      dio.close();
    },
  );
}
