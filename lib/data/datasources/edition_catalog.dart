import 'dart:math';
import 'package:dio/dio.dart';
import '../../domain/models/game_item.dart';
import '../services/daily_collection_policy.dart';
import '../services/collection_failure.dart';
import 'local_store.dart';

class EditionCollection {
  const EditionCollection(this.games, this.pending, {this.error, this.retryAt});
  final List<GameItem> games;
  final int pending;
  final Object? error;
  final DateTime? retryAt;
}

/// Read-only product relations. Recommendations and name matching are never
/// evidence that a bundle contains a particular base game.
class EditionCatalog {
  EditionCatalog(
    this.dio,
    this.store, {
    DateTime Function()? clock,
    this.requestInterval = const Duration(milliseconds: 500),
  }) : clock = clock ?? DateTime.now;
  final Dio dio;
  final EditionCacheStore store;
  final DateTime Function() clock;
  final Duration requestInterval;
  static const endpoint = 'https://wb.lp1.savanna.srv.nintendo.net/graphql';
  static const batchSize = 20;

  static Object? _cachedFailure(Map<String, dynamic> cache) {
    if (cache['failureAt'] == null) return null;
    final type = DioExceptionType.values
        .where((t) => t.name == cache['failureType'])
        .firstOrNull;
    if (type == null) return const FormatException('에디션 조회 재시도 대기 중');
    final request = RequestOptions(path: endpoint);
    final status = cache['failureStatus'] as int?;
    return DioException(
      requestOptions: request,
      type: type,
      response: status == null
          ? null
          : Response(requestOptions: request, statusCode: status),
    );
  }

  static String clientIdFromPage(String body) {
    // Next.js embeds the public web client configuration in escaped RSC JSON.
    final text = body.replaceAll(r'\"', '"');
    if (!text.contains('"url":"$endpoint"')) {
      throw const FormatException('공식 에디션 조회 서버 설정을 확인하지 못했습니다.');
    }
    final match = RegExp(
      r'"X-Nintendo-Savanna-Client-Id"\s*:\s*"([a-f0-9]{64})"',
    ).firstMatch(text);
    if (match == null) {
      throw const FormatException('공식 에디션 조회 클라이언트 설정이 변경됐습니다.');
    }
    return match[1]!;
  }

  static String queryFor(int count) {
    if (count < 1 || count > batchSize) throw ArgumentError.value(count);
    final variables = List.generate(count, (i) => '\$id$i: NsUid!').join(', ');
    final fields = List.generate(
      count,
      (i) =>
          '''
      p$i: applicationItem(nsUid: \$id$i) {
        nsUid
        includedBundleItems(publicStatuses: [PUBLIC], salesStatuses: [ONSALE, PRE_ORDER]) {
          nsUid formalName heroBannerUrl releaseDateOnEshop
          itemsV2(publicStatuses: [PUBLIC]) {
            item {
              __typename
              ... on ApplicationItem { nsUid formalName }
              ... on DlcItem { nsUid formalName }
            }
          }
        }
      }
    ''',
    ).join('\n');
    return '''query EditionDiscovery(\$country: CountryCode!, \$language: LanguageCode!, \$shopId: Int!, $variables)
      @inContext(country: \$country, language: \$language, shopId: \$shopId) {
        item { $fields }
      }''';
  }

  static List<GameItem> parseApplication(Map data, GameItem base) {
    if (data['nsUid']?.toString() != base.id ||
        data['includedBundleItems'] is! List) {
      throw const FormatException('에디션의 본편 상품 응답이 일치하지 않습니다.');
    }
    final result = <String, GameItem>{};
    for (final raw in data['includedBundleItems'] as List) {
      if (raw is! Map || raw['itemsV2'] is! List) {
        throw const FormatException('에디션의 포함 상품 응답이 없습니다.');
      }
      final id = raw['nsUid']?.toString() ?? '';
      final name = raw['formalName'];
      if (!isStoreId(id) ||
          id == base.id ||
          name is! String ||
          name.trim().isEmpty) {
        throw const FormatException('에디션의 상품 정보를 확인하지 못했습니다.');
      }
      final components = <String, GameComponent>{};
      for (final wrapper in raw['itemsV2'] as List) {
        final item = wrapper is Map ? wrapper['item'] : null;
        if (item is! Map ||
            !isStoreId(item['nsUid']?.toString() ?? '') ||
            item['formalName'] is! String) {
          throw const FormatException('에디션의 구성 정보를 확인하지 못했습니다.');
        }
        final kind = switch (item['__typename']) {
          'ApplicationItem' => GameProductKind.application,
          'DlcItem' => GameProductKind.dlc,
          'BundleItem' => GameProductKind.bundle,
          _ => GameProductKind.unknown,
        };
        final component = GameComponent(
          item['nsUid'].toString(),
          item['formalName'] as String,
          kind,
        );
        components[component.id] = component;
      }
      // A DLC-only pack, unrelated recommendation, or incomplete composition
      // must never enter the game list as a base-inclusive edition.
      if (components[base.id]?.kind != GameProductKind.application) continue;
      final image = raw['heroBannerUrl'];
      result[id] = GameItem(
        id: id,
        name: name.trim(),
        originalName: name.trim(),
        bannerUrl: image is String && Uri.tryParse(image)?.scheme == 'https'
            ? image
            : base.bannerUrl,
        genres: base.genres,
        hardware: base.hardware,
        releaseDate: parseDate(raw['releaseDateOnEshop']),
        // Languages and exact hardware compatibility of extras cannot be
        // inferred from the base. The official bundle page is authoritative.
        productKind: GameProductKind.bundle,
        components: components.values.toList(),
        sourceUrl: 'https://ec.nintendo.com/KR/ko/bundles/$id',
      );
    }
    return result.values.toList();
  }

  Future<EditionCollection> collect(
    List<GameItem> catalog, {
    Set<String> priorityIds = const {},
    bool priorityOnly = false,
    int maxBases = 100,
    Future<void> Function(List<GameItem>)? onCheckpoint,
    void Function(int, int)? onProgress,
  }) async {
    final now = clock().toUtc();
    final boundary = DailyCollectionPolicy.boundary(now);
    final cache = await store.readEditionCache();
    final entries = cache['entries'] is Map
        ? Map<String, dynamic>.from(cache['entries'] as Map)
        : <String, dynamic>{};
    final bases = {
      for (final g in catalog)
        if (isStoreId(g.id) && g.productKind == GameProductKind.application)
          g.id: g,
    };
    bool due(String id) {
      final raw = entries[id];
      final at = raw is Map ? parseDate(raw['checkedAt']) : null;
      return at == null || at.isBefore(boundary) || at.isAfter(now);
    }

    List<GameItem> saved() {
      final games = <String, GameItem>{};
      for (final entry in entries.values.whereType<Map>()) {
        for (final raw in (entry['games'] as List? ?? []).whereType<Map>()) {
          try {
            final g = GameItem.fromJson(Map<String, dynamic>.from(raw));
            if (isStoreId(g.id) &&
                g.productKind == GameProductKind.bundle &&
                g.includesBaseGame) {
              final previous = games[g.id];
              games[g.id] = previous == null
                  ? g
                  : GameItem.fromJson({
                      ...g.toJson(),
                      'genres': {...previous.genres, ...g.genres}.toList(),
                      'hardware': previous.hardware == g.hardware
                          ? g.hardware
                          : '구성 기종 확인',
                    });
            }
          } on Object {
            /* Keep remaining verified cached relations usable. */
          }
        }
      }
      return games.values.toList();
    }

    int remaining() => bases.keys.where(due).length;
    final candidates =
        bases.values
            .where(
              (g) => due(g.id) && (!priorityOnly || priorityIds.contains(g.id)),
            )
            .toList()
          ..sort((a, b) {
            final priority = (priorityIds.contains(b.id) ? 1 : 0).compareTo(
              priorityIds.contains(a.id) ? 1 : 0,
            );
            if (priority != 0) return priority;
            final date = (b.releaseDate ?? DateTime(1970)).compareTo(
              a.releaseDate ?? DateTime(1970),
            );
            return date != 0 ? date : a.id.compareTo(b.id);
          });
    final attemptedAt = parseDate(
      cache[priorityOnly ? 'failureAt' : 'attemptedAt'],
    );
    final failedAt = parseDate(cache['failureAt']);
    final retryAt =
        parseDate(cache['retryAt']) ??
        failedAt?.add(DailyCollectionPolicy.retryDelay);
    final nextAttempt = failedAt != null && retryAt != null
        ? retryAt
        : attemptedAt?.add(DailyCollectionPolicy.retryDelay);
    if (candidates.isEmpty || (nextAttempt?.isAfter(now) ?? false)) {
      final pending = remaining();
      return EditionCollection(
        saved(),
        pending,
        error: pending == 0 ? null : _cachedFailure(cache),
        retryAt: pending == 0 ? null : retryAt,
      );
    }
    final selected = candidates.take(max(0, min(maxBases, 6000))).toList();
    if (selected.isEmpty) return EditionCollection(saved(), remaining());
    if (!priorityOnly) cache['attemptedAt'] = now.toIso8601String();
    cache['entries'] = entries;
    await store.saveEditionCache(cache);
    var checked = 0;
    onProgress?.call(0, selected.length);
    try {
      var clientId =
          cache['clientId'] is String &&
              RegExp(r'^[a-f0-9]{64}$').hasMatch(cache['clientId'] as String)
          ? cache['clientId'] as String
          : null;
      final configAt = parseDate(cache['configAt']);
      if (clientId == null ||
          configAt == null ||
          configAt.isAfter(now) ||
          now.difference(configAt) >= const Duration(days: 1)) {
        final response = await dio.get<String>(
          'https://ec.nintendo.com/KR/ko/titles/${selected.first.id}',
          options: Options(responseType: ResponseType.plain),
        );
        clientId = clientIdFromPage(response.data ?? '');
        cache['clientId'] = clientId;
        cache['configAt'] = now.toIso8601String();
      }
      for (var start = 0; start < selected.length; start += batchSize) {
        if (start > 0) await Future<void>.delayed(requestInterval);
        final batch = selected.skip(start).take(batchSize).toList();
        final response = await dio.post<Map<String, dynamic>>(
          endpoint,
          data: {
            'query': queryFor(batch.length),
            // shopId 3 is the public web client's shop (official module 501347).
            'variables': {
              'country': 'KR',
              'language': 'ko',
              'shopId': 3,
              for (var i = 0; i < batch.length; i++)
                'id$i': int.parse(batch[i].id),
            },
          },
          options: Options(headers: {'X-Nintendo-Savanna-Client-Id': clientId}),
        );
        final data = response.data;
        if (data == null ||
            (data['errors'] is List
                ? (data['errors'] as List).isNotEmpty
                : data['errors'] != null) ||
            data['data'] is! Map ||
            data['data']['item'] is! Map) {
          throw const FormatException('공식 에디션 조회 응답을 확인하지 못했습니다.');
        }
        final items = data['data']['item'] as Map;
        for (var i = 0; i < batch.length; i++) {
          final base = batch[i];
          if (!items.containsKey('p$i')) {
            throw const FormatException('요청한 본편의 에디션 응답이 누락됐습니다.');
          }
          final raw = items['p$i'];
          if (raw == null) {
            // Explicit null means the official shop cannot currently expose
            // this application. Preserve older relations; do not invent any.
            final old = entries[base.id];
            entries[base.id] = {
              'checkedAt': now.toIso8601String(),
              'games': old is Map ? old['games'] ?? [] : [],
              'unavailable': true,
            };
            checked++;
            continue;
          }
          if (raw is! Map) {
            throw const FormatException('요청한 본편의 에디션 응답이 누락됐습니다.');
          }
          final games = parseApplication(raw, base);
          entries[base.id] = {
            'checkedAt': now.toIso8601String(),
            'games': games.map((g) => g.toJson()).toList(),
          };
          checked++;
        }
        // Save positive AND empty results before the next request. A restart
        // resumes missing bases; page navigation reuses today's relations.
        cache.remove('failureAt');
        cache.remove('failureType');
        cache.remove('failureStatus');
        cache.remove('retryAt');
        await store.saveEditionCache(cache);
        await onCheckpoint?.call(saved());
        onProgress?.call(checked, selected.length);
      }
      return EditionCollection(saved(), remaining());
    } on Object catch (error) {
      final failed = clock().toUtc();
      final retryAt =
          collectionRetryAt(error, failed) ??
          failed.add(DailyCollectionPolicy.retryDelay);
      cache['failureAt'] = failed.toIso8601String();
      cache['retryAt'] = retryAt.toIso8601String();
      cache.remove('failureType');
      cache.remove('failureStatus');
      if (error is DioException) {
        cache['failureType'] = error.type.name;
        cache['failureStatus'] = error.response?.statusCode;
      }
      if (error is DioException &&
          [401, 403].contains(error.response?.statusCode)) {
        cache.remove('clientId');
        cache.remove('configAt');
      }
      await store.saveEditionCache(cache);
      return EditionCollection(
        saved(),
        remaining(),
        error: error,
        retryAt: retryAt,
      );
    }
  }
}
