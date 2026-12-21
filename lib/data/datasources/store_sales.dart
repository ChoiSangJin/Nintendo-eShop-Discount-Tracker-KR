import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html;
import '../../domain/models/game_item.dart';

class StoreSales {
  StoreSales(this.dio);

  final Dio dio;
  static const pageSize = 24;
  static const _url = 'https://store.nintendo.co.kr/digital/sale';

  Future<({List<GameItem> games, int total})> page(
    int number, {
    GamePlatform? platform,
  }) async {
    final filter = switch (platform) {
      GamePlatform.switch1 => '4678',
      GamePlatform.switch2 => '4679',
      _ => null,
    };
    final hardware = switch (platform) {
      GamePlatform.switch1 => 'Nintendo Switch',
      GamePlatform.switch2 => 'Nintendo Switch 2',
      _ => null,
    };
    final response = await dio.get<String>(
      _url,
      queryParameters: {'p': number, 'label_platform': ?filter},
      options: Options(responseType: ResponseType.plain),
    );
    final document = html.parse(response.data);
    if (filter != null &&
        document.querySelector(
              '.filter-current [data-container="label_platform"][data-value="$filter"]',
            ) ==
            null) {
      throw const FormatException('스토어 할인 목록의 기종 필터를 확인하지 못했습니다.');
    }
    final counts = document
        .querySelectorAll('.toolbar-number')
        .take(3)
        .map((element) => int.tryParse(element.text.trim().replaceAll(',', '')))
        .toList();
    final cards = document.querySelectorAll('.product-item-info');
    final start = (number - 1) * pageSize + 1;
    if (counts.length != 3 ||
        counts.any((count) => count == null) ||
        counts[0] != start ||
        counts[1] != start + cards.length - 1 ||
        cards.isEmpty ||
        cards.length > pageSize ||
        counts[1]! > counts[2]! ||
        (cards.length < pageSize && counts[1] != counts[2])) {
      throw const FormatException('한국 스토어 할인 목록을 확인하지 못했습니다.');
    }
    return (
      games: cards.map((card) {
        final link = card.querySelector('a.product-item-link');
        final url = Uri.tryParse(link?.attributes['href'] ?? '');
        final title = link?.text.trim() ?? '';
        final id =
            url != null &&
                url.scheme == 'https' &&
                url.host == 'store.nintendo.co.kr' &&
                url.pathSegments.length == 1
            ? url.pathSegments.single
            : '';
        if (!isStoreId(id) || title.isEmpty) {
          throw const FormatException('한국 스토어 할인 상품을 확인하지 못했습니다.');
        }
        final released = card
            .querySelector('.category-product-item-released')
            ?.text;
        final date = RegExp(
          r'\b(\d{2})\.(\d{1,2})\.(\d{1,2})\b',
        ).firstMatch(released ?? '');
        return GameItem.fromKoreanCatalog({
          'nsuid': id,
          'title': title,
          'hardwareCategory':
              hardware ??
              card.querySelector('.label_platform')?.text.trim() ??
              '',
          'imageHero': {
            'url': card
                .querySelector('.product-image-photo')
                ?.attributes['src'],
          },
          if (date != null)
            'releaseDate':
                '20${date[1]}-${date[2]!.padLeft(2, '0')}-${date[3]!.padLeft(2, '0')}',
        });
      }).toList(),
      total: counts[2]!,
    );
  }
}
