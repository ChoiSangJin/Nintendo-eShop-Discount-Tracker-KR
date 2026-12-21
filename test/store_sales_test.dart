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
                data =
                    '''
              <span class="toolbar-number">1</span>
              <span class="toolbar-number">1</span>
              <span class="toolbar-number">1</span>
              <div class="product-item-info">
                <div class="category-product-item-released">발매 25.6.5</div>
                <a class="product-item-link" href="https://store.nintendo.co.kr/$id">
                  사이버펑크 2077: 얼티밋 에디션
                </a>
              </div>
            ''';
              case '/v1/price':
                expect(options.queryParameters['ids'], id);
                expect(options.queryParameters['country'], 'KR');
                data = {
                  'prices': [
                    {
                      'title_id': int.parse(id),
                      'regular_price': {'raw_value': '89900'},
                      'discount_price': {'raw_value': '35900'},
                    },
                  ],
                };
              case '/$id':
                data = '''
              <div class="label_platform_attr">
                <div class="product-attribute-val">Nintendo Switch 2</div>
              </div>
            ''';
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
      final game = priced.single;
      expect(game.id, id);
      expect(game.name, '사이버펑크 2077: 얼티밋 에디션');
      expect(game.platform, GamePlatform.switch2);
      expect(game.priceAt(DateTime.now()), 35900);
      expect(game.releaseDate?.year, 2025);
    },
  );
}
