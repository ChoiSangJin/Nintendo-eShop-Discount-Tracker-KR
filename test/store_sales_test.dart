import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switch_sale_tracker/data/datasources/korean_title_resolver.dart';
import 'package:switch_sale_tracker/data/repositories/game_repository.dart';
import 'package:switch_sale_tracker/domain/models/game_item.dart';

import 'support/fakes.dart';

void main() {
  test(
    'store-only Switch 2 sale is published with its verified price',
    () async {
      const id = '70010000095549';
      final dio = Dio();
      addTearDown(dio.close);
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            final Object data;
            switch (options.uri.path) {
              case '/digital/sale':
                final filter = options.queryParameters['label_platform'];
                final ids = [
                  if (filter != '4678') id,
                  if (filter != '4679') '70010000000001',
                ];
                data =
                    '''
                  <div class="filter-current">
                    <div data-container="label_platform" data-value="$filter"></div>
                  </div>
                  <span class="toolbar-number">1</span>
                  <span class="toolbar-number">${ids.length}</span>
                  <span class="toolbar-number">${ids.length}</span>
                  ${ids.map((product) => '''
                    <div class="product-item-info">
                      <div class="category-product-item-released">발매 25.6.5</div>
                      <a class="product-item-link" href="https://store.nintendo.co.kr/$product">
                        ${product == id ? '사이버펑크 2077: 얼티밋 에디션' : 'Switch 게임'}
                      </a>
                    </div>
                  ''').join()}
                ''';
              case '/v1/price':
                final requested = options.queryParameters['ids'] as String;
                expect(options.queryParameters['country'], 'KR');
                data = {
                  'prices': [
                    {
                      'title_id': int.parse(requested),
                      'regular_price': {'raw_value': '89900'},
                      'discount_price': {'raw_value': '35900'},
                    },
                  ],
                };
              default:
                fail('Unexpected request ${options.uri}');
            }
            handler.resolve(Response(requestOptions: options, data: data));
          },
        ),
      );
      final repository = NintendoGameRepository(
        dio,
        KoreanTitleResolver(dio, MemoryStore()),
      );
      final priced = <GameItem>[];
      await repository.collectStoreSales(
        cached: const [],
        onPrices: (games) async => priced.addAll(games),
      );
      final game = priced.first;
      expect(priced.map((game) => game.platform), [
        GamePlatform.switch2,
        GamePlatform.switch1,
      ]);
      expect(game.id, id);
      expect(game.name, '사이버펑크 2077: 얼티밋 에디션');
      expect(game.platform, GamePlatform.switch2);
      expect(game.priceAt(DateTime.now()), 35900);
      expect(game.releaseDate?.year, 2025);
    },
  );
}
