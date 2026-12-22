import 'dart:convert';
import 'dart:async';
import 'dart:io';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:switch_sale_tracker/data/datasources/edition_catalog.dart';
import 'package:switch_sale_tracker/data/datasources/korean_title_resolver.dart';
import 'package:switch_sale_tracker/data/datasources/local_store.dart';
import 'package:switch_sale_tracker/data/repositories/game_repository.dart';
import 'package:switch_sale_tracker/data/services/catalog_database.dart';
import 'package:switch_sale_tracker/domain/models/game_item.dart';
import 'package:switch_sale_tracker/presentation/controllers/game_list_controller.dart';
import 'support/fakes.dart';

// Synthetic product IDs and responses: these are not live edition evidence.
const bundleId = '70070000000001';
final publicId = 'a' * 64;
String configPage() => jsonEncode({
  'url': EditionCatalog.endpoint,
  'additionalHeaders': {'X-Nintendo-Savanna-Client-Id': publicId},
}).replaceAll('"', r'\"');
Map<String, dynamic> bundle(String base) => {
  'nsUid': bundleId,
  'formalName': '테스트 프리미엄 에디션',
  'releaseDateOnEshop': '2025-10-23',
  'itemsV2': [
    {
      'item': <String, dynamic>{
        '__typename': 'ApplicationItem',
        'nsUid': base,
        'formalName': '본편',
      },
    },
    {
      'item': {
        '__typename': 'DlcItem',
        'nsUid': '70050000000001',
        'formalName': '추가 콘텐츠',
      },
    },
  ],
};
Map<String, dynamic> application(String id, {bool withBundle = false}) => {
  'nsUid': id,
  'includedBundleItems': [if (withBundle) bundle(id)],
};
List<String> queriedIds(RequestOptions o) => (o.data['variables'] as Map)
    .entries
    .where((e) => e.key.toString().startsWith('id'))
    .map((e) => e.value.toString())
    .toList();
Map<String, dynamic> graphResponse(
  List<String> ids, {
  bool withBundle = false,
}) => {
  'data': {
    'item': <String, dynamic>{
      for (var i = 0; i < ids.length; i++)
        'p$i': application(ids[i], withBundle: withBundle),
    },
  },
};

class MemoryEditionCache implements EditionCacheStore {
  Map<String, dynamic> value = {};
  @override
  Future<Map<String, dynamic>> readEditionCache() async =>
      jsonDecode(jsonEncode(value)) as Map<String, dynamic>;
  @override
  Future<void> saveEditionCache(Map<String, dynamic> cache) async {
    value = jsonDecode(jsonEncode(cache)) as Map<String, dynamic>;
  }
}

class QueuedEditionRepository extends FakeRepository
    implements EditionGameRepository {
  final priorities = <Set<String>>[];
  final discovered = Completer<void>();
  @override
  Future<EditionCollection> collectEditions(
    List<GameItem> games, {
    Set<String> priorityIds = const {},
    bool priorityOnly = false,
    int maxBases = 100,
    void Function(int, int)? onProgress,
  }) async {
    if (priorityOnly) {
      priorities.add({...priorityIds});
      if (!discovered.isCompleted) discovered.complete();
    }
    return const EditionCollection([], 0);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();

  test(
    'search during a whole refresh queues edition discovery for the latest page once',
    () async {
      final now = DateTime.now().toUtc();
      final first = exampleGame();
      final second = exampleGame(id: '70010000000002');
      final store = MemoryStore();
      await store.saveGames([first, second], now);
      final repo = QueuedEditionRepository()
        ..pending = Completer<List<GameItem>>();
      final controller = GameListController(repo, store);
      addTearDown(controller.dispose);
      final collecting = controller.refresh();
      await Future<void>.delayed(Duration.zero);
      controller.setPriorityIds([first.id]);
      await controller.refreshPriority();
      controller.setPriorityIds([second.id]);
      await controller.refreshPriority();
      expect(repo.priorities, isEmpty);
      repo.pending!.complete([first, second]);
      await collecting;
      await repo.discovered.future.timeout(const Duration(seconds: 2));
      await Future<void>.delayed(Duration.zero);
      expect(repo.priorities, [
        {second.id},
      ]);
      expect(repo.catalogCalls, 1);
    },
  );

  test(
    'captured official KR response preserves numeric IDs and exact edition composition',
    () async {
      final snapshot =
          jsonDecode(
                await File(
                  'test/fixtures/kr_edition_relations.json',
                ).readAsString(),
              )
              as Map;
      final applications = snapshot['data']['item'] as Map;
      final games = <GameItem>[];
      for (final raw in applications.values.cast<Map>()) {
        expect(raw['nsUid'], isA<int>());
        final base = GameItem(
          id: raw['nsUid'].toString(),
          name: raw['formalName'] as String,
          originalName: raw['formalName'] as String,
        );
        games.addAll(EditionCatalog.parseApplication(raw, base));
      }
      expect(games.map((g) => g.id).toSet(), {
        '70070000028960',
        '70070000028959',
        '70070000030781',
      });
      final premium = games.singleWhere((g) => g.id == '70070000028960');
      expect(
        premium.components
            .singleWhere((c) => c.kind == GameProductKind.application)
            .id,
        '70010000100152',
      );
      expect(premium.components.length, 10);
    },
  );

  test(
    'public configuration is read from escaped official page, never a product constant',
    () {
      expect(EditionCatalog.clientIdFromPage(configPage()), publicId);
      expect(
        () => EditionCatalog.clientIdFromPage(
          configPage().replaceAll(
            EditionCatalog.endpoint,
            'https://example.invalid/graphql',
          ),
        ),
        throwsFormatException,
      );
      expect(() => EditionCatalog.queryFor(21), throwsArgumentError);
      expect(EditionCatalog.queryFor(20), isNot(contains('idToken')));
      expect(EditionCatalog.queryFor(20), contains('p19: applicationItem'));
    },
  );

  test(
    'only officially included base games prove an edition; DLC packs and recommendations do not',
    () {
      final base = exampleGame(hardware: 'Nintendo Switch 2');
      final raw = application(base.id, withBundle: true);
      (raw['includedBundleItems'] as List).add({
        ...bundle('70010000000999'),
        'nsUid': '70070000000002',
      });
      (raw['includedBundleItems'] as List).add({
        'nsUid': '70070000000003',
        'formalName': 'DLC 전용 세트',
        'itemsV2': [
          {
            'item': {
              '__typename': 'DlcItem',
              'nsUid': base.id,
              'formalName': '이름이 같은 추가 콘텐츠',
            },
          },
        ],
      });
      raw['relatedItems'] = [bundle(base.id)];
      final edition = EditionCatalog.parseApplication(raw, base).single;
      expect(edition.id, bundleId);
      expect(edition.includesBaseGame, isTrue);
      expect(edition.productLabel, '본편 포함 세트');
      expect(edition.components.last.kind, GameProductKind.dlc);
      expect(edition.regularPrice, isNull);
      expect(edition.discountPrice, isNull);
      expect(edition.priceCheckedAt, isNull);
      expect(edition.popularityRank, isNull);
      final restored = GameItem.fromJson(
        edition.withName('확인한 제목').withPrice({
          'regular_price': {'raw_value': '99800'},
          'discount_price': {'raw_value': '59880'},
        }, DateTime.utc(2026, 12, 3)).toJson(),
      );
      expect(restored.components.length, 2);
      expect(restored.productKind, GameProductKind.bundle);
      expect(
        restored.storeUrl,
        'https://ec.nintendo.com/KR/ko/bundles/$bundleId',
      );
      expect(restored.discountRateAt(DateTime.utc(2026, 12, 3)), 40);
      expect(
        () => EditionCatalog.parseApplication(application('wrong'), base),
        throwsFormatException,
      );
    },
  );

  test(
    'batches bases, caches empty and positive results, and refreshes at next Korean day',
    () async {
      var now = DateTime.parse('2026-12-02T16:30:00Z'); // KST 01:30
      final cache = MemoryEditionCache();
      final dio = Dio();
      addTearDown(dio.close);
      var pages = 0, requests = 0;
      final sizes = <int>[];
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            if (o.method == 'GET') {
              pages++;
              h.resolve(Response(requestOptions: o, data: configPage()));
              return;
            }
            requests++;
            final ids = queriedIds(o);
            sizes.add(ids.length);
            expect(o.uri.toString(), EditionCatalog.endpoint);
            expect(o.headers['X-Nintendo-Savanna-Client-Id'], publicId);
            expect(
              o.headers.keys.any((k) => k.toLowerCase() == 'authorization'),
              isFalse,
            );
            expect(o.data['variables']['country'], 'KR');
            expect(o.data['variables']['id0'], isA<int>());
            h.resolve(Response(requestOptions: o, data: graphResponse(ids)));
          },
        ),
      );
      final games = [
        for (var i = 0; i < 21; i++) exampleGame(id: '${70010000000000 + i}'),
      ];
      EditionCatalog source() => EditionCatalog(
        dio,
        cache,
        clock: () => now,
        requestInterval: Duration.zero,
      );
      expect((await source().collect(games, maxBases: 100)).pending, 0);
      expect(sizes, [20, 1]);
      expect(pages, 1);
      expect((await source().collect(games)).pending, 0);
      expect(requests, 2);
      expect(pages, 1);
      now = now.add(const Duration(days: 1));
      expect((await source().collect(games)).pending, 0);
      expect(requests, 4);
      expect(pages, 2);
    },
  );

  test(
    '429 stops discovery and a new instance resumes only unfinished bases after backoff',
    () async {
      var now = DateTime.utc(2026, 12, 3);
      final cache = MemoryEditionCache();
      final dio = Dio();
      addTearDown(dio.close);
      final batches = <List<String>>[];
      var fail = true;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            if (o.method == 'GET') {
              h.resolve(Response(requestOptions: o, data: configPage()));
              return;
            }
            final ids = queriedIds(o);
            batches.add(ids);
            if (fail && batches.length == 2) {
              h.reject(
                DioException(
                  requestOptions: o,
                  type: DioExceptionType.badResponse,
                  response: Response(
                    requestOptions: o,
                    statusCode: 429,
                    headers: Headers.fromMap({
                      'retry-after': [
                        HttpDate.format(now.add(const Duration(seconds: 90))),
                      ],
                    }),
                  ),
                ),
              );
              return;
            }
            h.resolve(Response(requestOptions: o, data: graphResponse(ids)));
          },
        ),
      );
      final games = [
        for (var i = 0; i < 25; i++) exampleGame(id: '${70010000000000 + i}'),
      ];
      EditionCatalog source() => EditionCatalog(
        dio,
        cache,
        clock: () => now,
        requestInterval: Duration.zero,
      );
      final first = await source().collect(games);
      expect(first.error, isA<DioException>());
      expect(first.pending, 5);
      expect(first.retryAt, now.add(const Duration(seconds: 90)));
      final waiting = await source().collect(games);
      expect((waiting.error as DioException).response?.statusCode, 429);
      expect(batches.length, 2);
      now = now.add(const Duration(seconds: 91));
      fail = false;
      expect((await source().collect(games)).pending, 0);
      expect(batches.length, 3);
      expect(batches.last.toSet(), batches[1].toSet());
      expect(batches.last.toSet().intersection(batches.first.toSet()), isEmpty);
    },
  );

  test(
    'explicit unavailable application does not prevent later products being collected',
    () async {
      final dio = Dio();
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            if (o.method == 'GET') {
              h.resolve(Response(requestOptions: o, data: configPage()));
              return;
            }
            final data = graphResponse(queriedIds(o));
            data['data']['item']['p0'] = null;
            h.resolve(Response(requestOptions: o, data: data));
          },
        ),
      );
      final result = await EditionCatalog(
        dio,
        MemoryEditionCache(),
      ).collect([exampleGame(), exampleGame(id: '70010000000002')]);
      expect(result.error, isNull);
      expect(result.pending, 0);
    },
  );

  test(
    'GraphQL errors never erase cached editions or mark a base fresh',
    () async {
      final now = DateTime.utc(2026, 12, 3);
      final old = now.subtract(const Duration(days: 1));
      final base = exampleGame();
      final edition = EditionCatalog.parseApplication(
        application(base.id, withBundle: true),
        base,
      ).single;
      final cache = MemoryEditionCache()
        ..value = {
          'entries': {
            base.id: {
              'checkedAt': old.toIso8601String(),
              'games': [edition.toJson()],
            },
          },
        };
      final dio = Dio();
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            h.resolve(
              Response(
                requestOptions: o,
                data: o.method == 'GET'
                    ? configPage()
                    : {
                        'errors': [
                          {'message': 'fixture schema error'},
                        ],
                        'data': null,
                      },
              ),
            );
          },
        ),
      );
      final result = await EditionCatalog(
        dio,
        cache,
        clock: () => now,
      ).collect([base]);
      expect(result.error, isA<FormatException>());
      expect(result.pending, 1);
      expect(result.games.single.id, bundleId);
      expect(
        cache.value['entries'][base.id]['checkedAt'],
        old.toIso8601String(),
      );
    },
  );

  for (final omitPrice in [false, true]) {
    test(
      'controller preserves separate edition pricing and completion timestamps (omitted=$omitPrice)',
      () async {
        final now = DateTime.utc(2026, 12, 3);
        final old = now.subtract(const Duration(days: 1));
        final store = MemoryStore();
        await store.saveGames(
          [exampleGame(regular: 69800, discount: null, priceCheckedAt: old)],
          old,
          catalogAt: now,
        );
        final cache = MemoryEditionCache();
        final dio = Dio();
        addTearDown(dio.close);
        final priceRequests = <List<String>>[];
        var omit = omitPrice;
        dio.interceptors.add(
          InterceptorsWrapper(
            onRequest: (o, h) {
              if (o.method == 'POST') {
                expect(priceRequests, isNotEmpty);
                h.resolve(
                  Response(
                    requestOptions: o,
                    data: graphResponse(queriedIds(o), withBundle: true),
                  ),
                );
              } else if (o.uri.path == '/v1/price') {
                final ids = (o.queryParameters['ids'] as String).split(',');
                priceRequests.add(ids);
                h.resolve(
                  Response(
                    requestOptions: o,
                    data: {
                      'prices': [
                        for (final id in ids)
                          if (!(omit && id == bundleId))
                            {
                              'title_id': id,
                              'regular_price': {
                                'raw_value': id == bundleId ? '99800' : '69800',
                              },
                              if (id == bundleId)
                                'discount_price': {'raw_value': '59880'},
                            },
                      ],
                    },
                  ),
                );
              } else {
                h.resolve(Response(requestOptions: o, data: configPage()));
              }
            },
          ),
        );
        final repo = NintendoGameRepository(
          dio,
          KoreanTitleResolver(dio, store),
          priceRequestInterval: Duration.zero,
          editions: EditionCatalog(dio, cache, clock: () => now),
        );
        final controller = GameListController(repo, store, clock: () => now);
        addTearDown(controller.dispose);
        await controller.refresh();
        expect(controller.state.games.length, 2);
        expect(controller.state.games.first.regularPrice, 69800);
        expect(controller.state.games.first.discountPrice, isNull);
        final edition = controller.state.games.singleWhere(
          (g) => g.id == bundleId,
        );
        expect(edition.productKind, GameProductKind.bundle);
        expect(edition.popularityRank, isNull);
        expect(controller.state.updatedAt, omitPrice ? old : now);
        if (omitPrice) {
          expect(edition.discountPrice, isNull);
          expect(store.games.any((g) => g.id == bundleId), isTrue);
          omit = false;
          await controller.refresh(force: false, prioritizeVisible: false);
          expect(priceRequests.last, [bundleId]);
        }
        final priced = controller.state.games.singleWhere(
          (g) => g.id == bundleId,
        );
        expect(priced.regularPrice, 99800);
        expect(priced.discountPrice, 59880);
        expect(controller.state.updatedAt, now);
      },
    );
  }

  test(
    'edition cache survives catalog compaction and rejects a replaced collection owner',
    () async {
      final dir = await Directory.systemTemp.createTemp('editions-cache-');
      final path = '${dir.path}/catalog.db';
      final first = await CatalogDatabase.open(
        path: path,
        factory: databaseFactoryFfi,
      );
      final second = await CatalogDatabase.open(
        path: path,
        factory: databaseFactoryFfi,
      );
      addTearDown(() async {
        await first.close();
        await second.close();
        await dir.delete(recursive: true);
      });
      final now = DateTime.now().toUtc();
      expect(first.saveEditionCache({'version': 1}), throwsStateError);
      expect(await first.acquire(now), isTrue);
      await first.saveEditionCache({
        'entries': {
          'base': {'checkedAt': now.toIso8601String(), 'games': []},
        },
      });
      await first.save({'games': [], 'metadata_only': true});
      expect((await second.readEditionCache())['entries'], contains('base'));
      expect(await second.acquire(now.add(const Duration(minutes: 4))), isTrue);
      await expectLater(
        first.saveEditionCache({'entries': {}}),
        throwsStateError,
      );
      expect((await second.readEditionCache())['entries'], contains('base'));
    },
  );
}
