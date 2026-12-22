import 'dart:math';
import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html;
import '../../domain/models/game_item.dart';
import '../../domain/models/popularity_index.dart';
import '../datasources/korean_title_resolver.dart';
import '../datasources/catalog_products.dart';
import '../datasources/edition_catalog.dart';
import '../datasources/store_sales.dart';

class CatalogProgress {
  const CatalogProgress(this.label, this.completed, this.total);
  final String label;
  final int completed;
  final int total;
}

typedef ProgressCallback = void Function(CatalogProgress progress);
typedef PriceBatchCallback = Future<void> Function(List<GameItem> games);
typedef PricePriorityCallback = Set<String> Function();

class MissingPriceException implements Exception {
  const MissingPriceException();
}

class PriceRefreshException implements Exception {
  const PriceRefreshException(this.failedIds, this.cause);
  final Set<String> failedIds;
  final Object cause;
  @override
  String toString() => '일부 가격 ${failedIds.length}개 확인 실패';
}

/// Identifies a failed metadata collection without disguising price failures.
class CatalogMetadataException extends FormatException {
  CatalogMetadataException(this.cause, {this.games = const []})
    : super(cause is FormatException ? cause.message : '새 게임 목록을 갱신하지 못했습니다.');
  final Exception cause;
  final List<GameItem> games;
}

class CatalogUpdate {
  const CatalogUpdate(this.games, {this.complete = true});
  final List<GameItem> games;
  final bool complete;
}

typedef MetadataCallback =
    Future<List<GameItem>> Function(CatalogUpdate update);

abstract class GameRepository {
  Future<List<GameItem>> fetchCatalog({
    List<GameItem>? metadata,
    ProgressCallback? onProgress,
    MetadataCallback? onMetadata,
    PriceBatchCallback? onPrices,
    DateTime? priceSince,
    PricePriorityCallback? priorityIds,
  });
  Future<PopularityIndex> fetchPopularity();
  Future<List<GameItem>> refreshPrices(
    List<GameItem> games, {
    ProgressCallback? onProgress,
    PriceBatchCallback? onPrices,
    DateTime? priceSince,
    PricePriorityCallback? priorityIds,
  });
}

abstract interface class EditionGameRepository {
  Future<EditionCollection> collectEditions(
    List<GameItem> games, {
    Set<String> priorityIds = const {},
    bool priorityOnly = false,
    int maxBases = 100,
    void Function(int, int)? onProgress,
  });
}

abstract interface class StoreSaleGameRepository {
  Future<void> collectStoreSales({
    required List<GameItem> cached,
    required PriceBatchCallback onPrices,
    ProgressCallback? onProgress,
  });
}

class NintendoGameRepository
    implements GameRepository, EditionGameRepository, StoreSaleGameRepository {
  NintendoGameRepository(
    this.dio,
    this.titles, {
    this.priceRequestInterval = const Duration(milliseconds: 250),
    this.editions,
  });
  final Dio dio;
  final KoreanTitleResolver titles;
  final Duration priceRequestInterval;
  final EditionCatalog? editions;
  @override
  Future<EditionCollection> collectEditions(
    List<GameItem> games, {
    Set<String> priorityIds = const {},
    bool priorityOnly = false,
    int maxBases = 100,
    void Function(int, int)? onProgress,
  }) async => editions == null
      ? const EditionCollection([], 0)
      : editions!.collect(
          games,
          priorityIds: priorityIds,
          priorityOnly: priorityOnly,
          maxBases: maxBases,
          onProgress: onProgress,
        );
  DateTime _nextPriceRequest = DateTime.fromMillisecondsSinceEpoch(0);

  Future<void> _waitForPriceSlot() async {
    final now = DateTime.now();
    final slot = _nextPriceRequest.isAfter(now) ? _nextPriceRequest : now;
    _nextPriceRequest = slot.add(priceRequestInterval);
    if (slot.isAfter(now)) await Future<void>.delayed(slot.difference(now));
  }

  static const pageSize = 30;
  static const catalogPageSize = 24;
  @override
  Future<List<GameItem>> fetchCatalog({
    List<GameItem>? metadata,
    ProgressCallback? onProgress,
    MetadataCallback? onMetadata,
    PriceBatchCallback? onPrices,
    DateTime? priceSince,
    PricePriorityCallback? priorityIds,
  }) async {
    if (metadata != null && metadata.isNotEmpty) {
      return refreshPrices(
        metadata,
        onProgress: onProgress,
        onPrices: onPrices,
        priceSince: priceSince,
        priorityIds: priorityIds,
      );
    }
    CatalogUpdate update;
    try {
      update = CatalogUpdate(await fetchMetadata(onProgress: onProgress));
    } on CatalogMetadataException catch (error) {
      if (onMetadata == null || error.games.isEmpty) rethrow;
      update = CatalogUpdate(error.games, complete: false);
    } on Exception catch (error, stack) {
      Error.throwWithStackTrace(CatalogMetadataException(error), stack);
    }
    final games = onMetadata == null ? update.games : await onMetadata(update);
    return refreshPrices(
      games,
      onProgress: onProgress,
      onPrices: onPrices,
      priceSince: priceSince,
      priorityIds: priorityIds,
    );
  }

  @override
  Future<void> collectStoreSales({
    required List<GameItem> cached,
    required PriceBatchCallback onPrices,
    ProgressCallback? onProgress,
  }) async {
    final store = StoreSales(dio);
    final known = {for (final game in cached) game.id: game};
    final seen = <String>{};
    final platforms = [GamePlatform.switch2, GamePlatform.switch1, null];
    final firstPages = await Future.wait(
      platforms.map((platform) => store.page(1, platform: platform)),
    );
    int pageCount(int total) => (total / StoreSales.pageSize).ceil();
    final missingPrices = <String>{};
    var completed = 0;
    var countChanged = false;
    final classified = firstPages[0].total + firstPages[1].total;
    final catalogCount = classified == firstPages[2].total ? 2 : 3;
    var totalPages = firstPages
        .take(catalogCount)
        .fold(0, (total, page) => total + pageCount(page.total));
    for (var catalog = 0; catalog < catalogCount; catalog++) {
      final first = firstPages[catalog];
      final platform = platforms[catalog];
      var pages = pageCount(first.total);
      for (var start = 1; start <= pages; start += 4) {
        final batch = await Future.wait([
          for (var number = start; number < min(start + 4, pages + 1); number++)
            if (number == 1)
              Future.value(first)
            else
              store.page(number, platform: platform),
        ]);
        final games = <GameItem>[];
        for (final page in batch) {
          countChanged |= page.total != first.total;
          final expanded = max(pages, pageCount(page.total));
          totalPages += expanded - pages;
          pages = expanded;
          for (final game in page.games) {
            if (!seen.add(game.id)) continue;
            final old = known[game.id];
            if (old == null) {
              games.add(game);
            } else if (game.platform != GamePlatform.unknown &&
                old.platform != game.platform) {
              games.add(
                GameItem.fromJson({...old.toJson(), 'hardware': game.hardware}),
              );
            } else {
              games.add(old);
            }
          }
        }
        try {
          await refreshPrices(games, onPrices: onPrices);
        } on PriceRefreshException catch (error) {
          if (error.cause is! MissingPriceException) rethrow;
          missingPrices.addAll(error.failedIds);
        }
        completed += batch.length;
        onProgress?.call(CatalogProgress('스토어 할인 확인 중', completed, totalPages));
      }
    }
    if (missingPrices.isNotEmpty) {
      throw PriceRefreshException(missingPrices, const MissingPriceException());
    }
    if (countChanged) {
      throw const FormatException('확인 중 스토어 할인 목록이 변경되었습니다.');
    }
  }

  Future<List<GameItem>> fetchMetadata({ProgressCallback? onProgress}) async {
    Future<Map<String, dynamic>> page(num number, {bool oldest = false}) async {
      final response = await dio.get<Map<String, dynamic>>(
        'https://www.nintendo.com/kr/api/software',
        queryParameters: {
          'sftab': 'all',
          'spage': number,
          if (oldest) 'sfsort': 'adate',
        },
      );
      final data = response.data;
      if (data == null ||
          data['items'] is! List ||
          data['total'] is! int ||
          (data['total'] as int) <= 0) {
        throw const FormatException('한국 전체 카탈로그를 확인할 수 없습니다.');
      }
      return data;
    }

    final first = await page(1);
    final total = first['total'] as int;
    final pages = (total / catalogPageSize).ceil();
    final records = <String, Map<String, dynamic>>{};
    final boundaryPages = <num>{};
    var complete = true;
    void accept(Map<String, dynamic> data, num number) {
      final items = data['items'] as List;
      final offset = ((number - 1) * catalogPageSize).round();
      if (data['total'] != total ||
          items.length != min(catalogPageSize, total - offset)) {
        complete = false;
      }
      for (final item in items) {
        if (item is! Map ||
            item['sys'] is! Map ||
            item['sys']['id'] is! String ||
            item['title'] is! String ||
            (item['title'] as String).trim().isEmpty) {
          complete = false;
          continue;
        }
        if (records.containsKey(item['sys']['id'])) boundaryPages.add(number);
        records.putIfAbsent(
          item['sys']['id'] as String,
          () => Map<String, dynamic>.from(item),
        );
      }
      onProgress?.call(CatalogProgress('게임 목록 확인 중', records.length, total));
    }

    accept(first, 1);
    Future<void> scan(
      List<num> numbers, {
      bool oldest = false,
      bool finishEarly = true,
    }) async {
      var next = 0;
      var failed = false;
      Future<void> worker() async {
        try {
          while (next < numbers.length &&
              !failed &&
              !(finishEarly && records.length >= total)) {
            final number = numbers[next++];
            accept(await page(number, oldest: oldest), number);
          }
        } on Exception {
          failed = true;
          complete = false;
        }
      }

      await Future.wait(List.generate(min(4, numbers.length), (_) => worker()));
    }

    await scan(List.generate(pages - 1, (i) => i + 2), finishEarly: false);
    if (records.length < total && boundaryPages.length <= 4) {
      final repairs = {
        for (final number in boundaryPages)
          for (final shift in [-0.5, 0.5])
            if (number + shift >= 1 &&
                (number + shift - 1) * catalogPageSize < total)
              number + shift,
      }.toList()..sort();
      await scan(repairs);
    }
    // One reverse pass can recover unstable date boundaries. Do not repeatedly
    // scan the whole catalog to chase a count that may never match.
    if (records.length < total) {
      await scan(List.generate(pages, (i) => i + 1), oldest: true);
    }
    complete = complete && records.length == total;
    if (complete) {
      try {
        final check = await page(1);
        complete =
            check['total'] == total &&
            jsonEncode(check['items']) == jsonEncode(first['items']);
      } on Exception {
        complete = false;
      }
    }
    final games = <String, GameItem>{};
    for (final record in records.values) {
      try {
        for (final product in expandCatalogRecord(record)) {
          final game = GameItem.fromKoreanCatalog(product);
          games.putIfAbsent(
            game.id,
            () => game.withName(titles.cachedName(game.id, game.name)),
          );
        }
      } on Object {
        complete = false;
      }
    }
    if (games.isEmpty) throw const FormatException('유효한 게임 목록이 없습니다.');
    if (!complete) {
      throw CatalogMetadataException(
        FormatException('일부 게임 목록을 확인하지 못했습니다 (${records.length}/$total).'),
        games: games.values.toList(),
      );
    }
    return games.values.toList();
  }

  static final _rankingFile = RegExp(
    r'^/kr/switch/ranking/ranking_(\d{4})_(1st|full)(_switch2)?\.html$',
  );

  static Uri rankingUrl(String href, Uri base) {
    final uri = base.resolve(href);
    if (uri.scheme != 'https' ||
        uri.host != 'www.nintendo.com' ||
        uri.userInfo.isNotEmpty ||
        uri.port != 443 ||
        uri.hasQuery ||
        uri.hasFragment ||
        !_rankingFile.hasMatch(uri.path)) {
      throw const FormatException('한국 공식 순위 경로를 확인할 수 없습니다.');
    }
    return uri;
  }

  @override
  Future<PopularityIndex> fetchPopularity() async {
    Future<String> read(Uri uri) async =>
        (await dio.get<String>(
          uri.toString(),
          options: Options(responseType: ResponseType.plain),
        )).data ??
        '';
    final entry = Uri.parse('https://www.nintendo.com/kr/switch/ranking/');
    final landing = await read(entry);
    final redirect = RegExp(
      r'''window\.location\.href\s*=\s*['"]([^'"]+)['"]''',
    ).firstMatch(landing);
    if (redirect == null) {
      throw const FormatException('한국 공식 최신 순위 경로가 바뀌었습니다.');
    }
    final firstUrl = rankingUrl(redirect[1]!, entry);
    if (firstUrl.path.endsWith('_switch2.html')) {
      throw const FormatException('한국 공식 기종별 순위 경로를 확인할 수 없습니다.');
    }
    final firstBody = await read(firstUrl);
    final first = parsePopularity(firstBody, sourceUrl: firstUrl);
    final secondPath = firstUrl.path.replaceFirst('.html', '_switch2.html');
    final secondLinks = html
        .parse(firstBody)
        .querySelectorAll('#featureListRanking__tabSwitcherArea a[href]');
    final secondUrl = secondLinks
        .map((a) => firstUrl.resolve(a.attributes['href']!))
        .where((uri) => uri.host == firstUrl.host && uri.path == secondPath)
        .firstOrNull;
    if (secondUrl == null) {
      throw const FormatException('한국 공식 Switch 2 순위 링크를 확인할 수 없습니다.');
    }
    final second = parsePopularity(
      await read(rankingUrl(secondUrl.toString(), firstUrl)),
      sourceUrl: secondUrl,
    );
    if (first.source != second.source ||
        first.byId.keys.any(second.byId.containsKey)) {
      throw const FormatException('한국 공식 기종별 순위의 집계 기간 또는 상품 ID가 일치하지 않습니다.');
    }
    return PopularityIndex(
      {...first.byId, ...second.byId},
      source: first.source,
      entries: [...first.entries, ...second.entries],
    );
  }

  static PopularityIndex parsePopularity(
    String body, {
    required Uri sourceUrl,
  }) {
    final uri = rankingUrl(sourceUrl.toString(), sourceUrl);
    final period = _rankingFile.firstMatch(uri.path)!;
    final source = 'kr:${period[1]}:${period[2]}';
    final switch2 = period[3] != null;
    final platform = switch2 ? GamePlatform.switch2 : GamePlatform.switch1;
    final document = html.parse(body);
    final heading =
        document
            .querySelector('#featureListRanking__headlineTextArea')
            ?.text
            .replaceAll(RegExp(r'\s+'), ' ') ??
        '';
    if (!heading.contains('Nintendo Switch') ||
        heading.contains('Nintendo Switch 2 ') != switch2 ||
        !heading.contains('${PopularityIndex.periodLabel(source)} 다운로드 랭킹') ||
        !heading.contains('유료')) {
      throw const FormatException('한국 공식 순위의 집계 기간과 대상을 확인할 수 없습니다.');
    }
    final entries = <PopularityEntry>[];
    for (final card in document.querySelectorAll(
      '#featureListRanking [data-rank]',
    )) {
      final rank = int.tryParse(card.attributes['data-rank'] ?? '');
      final title = card.querySelector('.tit')?.text.trim() ?? '';
      final link = Uri.tryParse(
        card.querySelector('a[href]')?.attributes['href'] ?? '',
      );
      if (rank == null ||
          rank <= 0 ||
          title.isEmpty ||
          link == null ||
          link.scheme != 'https' ||
          link.host != 'store.nintendo.co.kr' ||
          link.userInfo.isNotEmpty ||
          link.pathSegments.length != 1 ||
          !isStoreId(link.pathSegments.single)) {
        throw const FormatException('한국 공식 순위 항목을 확인할 수 없습니다.');
      }
      entries.add(
        PopularityEntry(link.pathSegments.single, title, platform, rank),
      );
    }
    entries.sort((a, b) => a.rank.compareTo(b.rank));
    if (entries.isEmpty ||
        entries.map((e) => e.id).toSet().length != entries.length) {
      throw const FormatException('한국 공식 순위가 비어 있거나 중복되었습니다.');
    }
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].rank != i + 1) {
        throw const FormatException('한국 공식 순위에 누락 또는 중복이 있습니다.');
      }
    }
    return PopularityIndex(
      {for (final e in entries) e.id: e.rank},
      source: source,
      entries: entries,
    );
  }

  @override
  Future<List<GameItem>> refreshPrices(
    List<GameItem> games, {
    ProgressCallback? onProgress,
    PriceBatchCallback? onPrices,
    DateTime? priceSince,
    PricePriorityCallback? priorityIds,
  }) async {
    final now = DateTime.now().toUtc();
    final byId = {
      for (final game in games)
        if (isStoreId(game.id)) game.id: game,
    };
    final pending = byId.keys.where((id) {
      final checked = byId[id]!.priceCheckedAt;
      return priceSince == null ||
          checked == null ||
          checked.isBefore(priceSince) ||
          checked.isAfter(now);
    }).toSet();
    final total = pending.length;
    final updates = <String, GameItem>{};
    final failures = <String>{};
    Object? firstError;
    var completed = 0;
    var limited = false;
    var consecutiveFailures = 0;
    Future<void> writes = Future<void>.value();
    onProgress?.call(CatalogProgress('가격 확인 중', 0, total));

    Future<Map<String, dynamic>> read(List<String> ids) async {
      for (var attempt = 0; ; attempt++) {
        try {
          await _waitForPriceSlot();
          if (limited) throw StateError('가격 API 요청 제한으로 대기 요청을 중단했습니다.');
          final response = await dio.get<Map<String, dynamic>>(
            'https://api.ec.nintendo.com/v1/price',
            queryParameters: {
              'country': 'KR',
              'lang': 'ko',
              'ids': ids.join(','),
            },
          );
          if (response.data?['prices'] is! List) {
            throw const FormatException('가격 응답 형식을 확인할 수 없습니다.');
          }
          return response.data!;
        } on DioException catch (error) {
          // Respect blocking/rate limits by stopping new requests. WorkManager
          // backs off; already persisted batches remain reusable.
          if ([403, 429].contains(error.response?.statusCode) ||
              (error.response?.statusCode == 503 &&
                  error.response?.headers.value('retry-after') != null)) {
            rethrow;
          }
          if (attempt >= 1) rethrow;
          await Future<void>.delayed(const Duration(milliseconds: 500));
        }
      }
    }

    Future<void> worker() async {
      while (pending.isNotEmpty && !limited) {
        final preferred = priorityIds?.call() ?? const <String>{};
        final ids = [
          ...pending.where(preferred.contains),
          ...pending.where((id) => !preferred.contains(id)),
        ].take(pageSize).toList();
        pending.removeAll(ids);
        Map<String, dynamic> data;
        try {
          data = await read(ids);
        } on Object catch (error) {
          firstError ??= error;
          failures.addAll(ids);
          consecutiveFailures++;
          if (consecutiveFailures >= 4) limited = true;
          if (error is DioException &&
              ([403, 429].contains(error.response?.statusCode) ||
                  (error.response?.statusCode == 503 &&
                      error.response?.headers.value('retry-after') != null))) {
            firstError = error;
            limited = true;
          }
          continue;
        }
        final received = <String, Map<String, dynamic>>{};
        for (final entry in data['prices'] as List) {
          if (entry is Map && ids.contains(entry['title_id']?.toString())) {
            received[entry['title_id'].toString()] = Map<String, dynamic>.from(
              entry,
            );
          }
        }
        if (received.isEmpty) {
          consecutiveFailures++;
          if (consecutiveFailures >= 4) limited = true;
        } else {
          consecutiveFailures = 0;
        }
        final checked = DateTime.now().toUtc();
        final batch = <GameItem>[];
        for (final id in ids) {
          if (!received.containsKey(id)) {
            failures.add(id);
            firstError ??= const MissingPriceException();
            continue;
          }
          final updated = byId[id]!.withPrice(received[id], checked);
          updates[id] = updated;
          batch.add(updated);
        }
        // Serialize checkpoints so concurrent responses never overwrite one
        // another. UI and storage observe each successful batch before finish.
        if (onPrices != null && batch.isNotEmpty) {
          writes = writes.then((_) => onPrices(batch));
          await writes;
        }
        completed += batch.length;
        onProgress?.call(CatalogProgress('가격 확인 중', completed, total));
      }
    }

    await Future.wait(
      List.generate(min(4, (total / pageSize).ceil()), (_) => worker()),
    );
    await writes;
    failures.addAll(pending);
    if (failures.isNotEmpty) {
      throw PriceRefreshException(failures, firstError ?? StateError('조회 중단'));
    }
    return games.map((game) => updates[game.id] ?? game).toList();
  }
}
