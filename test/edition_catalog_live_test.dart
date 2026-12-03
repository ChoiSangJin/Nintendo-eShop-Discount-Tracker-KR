import 'dart:io';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switch_sale_tracker/data/datasources/edition_catalog.dart';
import 'package:switch_sale_tracker/data/datasources/local_store.dart';
import 'package:switch_sale_tracker/domain/models/game_item.dart';

class _Cache implements EditionCacheStore {
  Map<String, dynamic> value = {};
  @override
  Future<Map<String, dynamic>> readEditionCache() async => value;
  @override
  Future<void> saveEditionCache(Map<String, dynamic> next) async =>
      value = next;
}

void main() {
  test(
    'live hundred applications use five accepted twenty-item KR batches',
    () async {
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      addTearDown(dio.close);
      final snapshot =
          jsonDecode(await File('assets/data/catalog.json').readAsString())
              as Map;
      final games = (snapshot['games'] as List)
          .cast<Map>()
          .map((g) => GameItem.fromJson(Map<String, dynamic>.from(g)))
          .where(
            (g) =>
                isStoreId(g.id) && g.productKind == GameProductKind.application,
          )
          .take(100)
          .toList();
      expect(games.length, 100);
      var posts = 0;
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (o, h) {
            if (o.method == 'POST') {
              posts++;
              final variables = o.data['variables'] as Map;
              expect(
                variables.entries
                    .where((e) => e.key.toString().startsWith('id'))
                    .length,
                20,
              );
              expect(variables['id0'], isA<int>());
            }
            h.next(o);
          },
        ),
      );
      final elapsed = Stopwatch()..start();
      final result = await EditionCatalog(dio, _Cache()).collect(games);
      expect(result.error, isNull);
      expect(result.pending, 0);
      expect(posts, 5);
      // ignore: avoid_print
      print(
        '100 real KR applications, 5 GraphQL batches, ${result.games.length} bundles, ${elapsed.elapsedMilliseconds}ms including config',
      );
    },
    skip: Platform.environment['RUN_EDITION_LIVE'] != '1',
  );

  test(
    'live official web configuration names the Nintendo edition endpoint',
    () async {
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      addTearDown(dio.close);
      final response = await dio.get<String>(
        'https://ec.nintendo.com/KR/ko/titles/70010000100152',
        options: Options(responseType: ResponseType.plain),
      );
      expect(
        EditionCatalog.clientIdFromPage(response.data ?? ''),
        matches(r'^[a-f0-9]{64}$'),
      );
    },
    skip: Platform.environment['RUN_EDITION_CONFIG_LIVE'] != '1',
  );

  test(
    'live KR Persona premium and Nintendo multi-game bundle relations and prices',
    () async {
      final dio = Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 10),
          receiveTimeout: const Duration(seconds: 20),
        ),
      );
      addTearDown(() => dio.close(force: true));
      const personaId = '70010000100152';
      const marioId = '70010000104189';
      final result = await EditionCatalog(dio, _Cache()).collect(const [
        GameItem(
          id: personaId,
          name: '페르소나3 리로드',
          originalName: 'Persona 3 Reload',
          hardware: 'Nintendo Switch 2',
        ),
        GameItem(
          id: marioId,
          name: '슈퍼 마리오 갤럭시',
          originalName: 'Super Mario Galaxy',
        ),
      ]);
      expect(
        result.error,
        isNull,
        reason: 'Live response required before merging/releasing',
      );
      expect(result.pending, 0);
      final persona = result.games
          .where(
            (g) => g.components.any(
              (c) => c.id == personaId && c.kind == GameProductKind.application,
            ),
          )
          .toList();
      expect(persona, isNotEmpty);
      expect(
        persona.any(
          (g) => RegExp('프리미엄|premium', caseSensitive: false).hasMatch(g.name),
        ),
        isTrue,
      );
      expect(
        result.games.any(
          (g) =>
              g.id == '70070000030781' &&
              g.components.any((c) => c.id == marioId),
        ),
        isTrue,
      );
      final ids = result.games.map((g) => g.id).toSet();
      expect(ids.length, lessThanOrEqualTo(30));
      final response = await dio.get<Map<String, dynamic>>(
        'https://api.ec.nintendo.com/v1/price',
        queryParameters: {'country': 'KR', 'lang': 'ko', 'ids': ids.join(',')},
      );
      final prices = response.data!['prices'] as List;
      expect(
        prices.map((p) => p['title_id'].toString()).toSet(),
        containsAll(ids),
      );
      for (final game in result.games) {
        final raw = Map<String, dynamic>.from(
          prices.singleWhere((p) => p['title_id'].toString() == game.id) as Map,
        );
        expect(raw['regular_price']['currency'], 'KRW');
        final priced = game.withPrice(raw, DateTime.now().toUtc());
        expect(priced.regularPrice, greaterThan(0));
        expect(priced.includesBaseGame, isTrue);
        // QA output uses live official product IDs, never synthetic fixture IDs.
        // ignore: avoid_print
        print(
          '${game.id} | ${game.name} | ${priced.regularPrice} / ${priced.discountPrice} | ${game.storeUrl}',
        );
      }
    },
    skip: Platform.environment['RUN_EDITION_LIVE'] != '1',
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
