import 'package:html/parser.dart' as html;
import 'genre_catalog.dart';

bool isStoreId(String id) => RegExp(r'^\d{14}$').hasMatch(id);

String? catalogSourceUrl(dynamic value) {
  if (value is! String) return null;
  final text = value.trim();
  if (!text.startsWith('https://') && !text.startsWith('/kr/')) return null;
  final parsed = Uri.tryParse(text);
  if (parsed == null) return null;
  final uri = Uri.parse('https://www.nintendo.com').resolveUri(parsed);
  return uri.scheme == 'https' &&
          RegExp(r'^[a-z0-9.-]+$').hasMatch(uri.host) &&
          uri.userInfo.isEmpty
      ? uri.toString()
      : null;
}

int? parsePrice(dynamic value) {
  if (value is num) return value.isFinite && value >= 0 ? value.round() : null;
  if (value is! String) return null;
  final normalized = value.replaceAll(',', '').replaceAll('원', '').trim();
  final amount = num.tryParse(normalized);
  return amount != null && amount.isFinite && amount >= 0
      ? amount.round()
      : null;
}

DateTime? parseDate(dynamic value) =>
    value is String ? DateTime.tryParse(value) : null;

enum GamePlatform { switch1, switch2, unknown }

enum GameProductKind { application, bundle, dlc, upgrade, unknown }

class GameComponent {
  const GameComponent(this.id, this.name, this.kind);
  final String id, name;
  final GameProductKind kind;
  Map<String, dynamic> toJson() => {'id': id, 'name': name, 'kind': kind.name};
  factory GameComponent.fromJson(Map<String, dynamic> json) => GameComponent(
    json['id'] as String,
    json['name'] as String,
    GameProductKind.values.where((k) => k.name == json['kind']).firstOrNull ??
        GameProductKind.unknown,
  );
}

class GameItem {
  const GameItem({
    required this.id,
    required this.name,
    required this.originalName,
    this.bannerUrl,
    this.genres = const [],
    this.releaseDate,
    this.regularPrice,
    this.discountPrice,
    this.discountStart,
    this.discountEnd,
    this.priceCheckedAt,
    this.hardware = 'Nintendo Switch',
    this.popularityRank,
    this.popularitySource,
    this.sourceUrl,
    this.publisher,
    this.supportedLanguages = const [],
    this.releaseUndecided = false,
    this.productKind = GameProductKind.application,
    this.components = const [],
  });

  final String id;
  final String name;
  final String originalName;
  final String? bannerUrl;
  final List<String> genres;
  final DateTime? releaseDate;
  final int? regularPrice;
  final int? discountPrice;
  final DateTime? discountStart;
  final DateTime? discountEnd;
  final DateTime? priceCheckedAt;
  final String hardware;
  final int? popularityRank;
  final String? popularitySource;
  bool get hasKoreanPopularity =>
      popularityRank != null &&
      popularityRank! > 0 &&
      RegExp(r'^kr:\d{4}:(1st|full)$').hasMatch(popularitySource ?? '');
  final String? sourceUrl;
  final String? publisher;
  final List<String> supportedLanguages;
  final bool releaseUndecided;
  final GameProductKind productKind;
  final List<GameComponent> components;
  bool get includesBaseGame =>
      components.any((c) => c.kind == GameProductKind.application);
  String get productLabel => switch (productKind) {
    GameProductKind.application => '본편',
    GameProductKind.bundle => includesBaseGame ? '본편 포함 세트' : '세트',
    GameProductKind.dlc => '추가 콘텐츠',
    GameProductKind.upgrade => '업그레이드',
    GameProductKind.unknown => '구성 미확인',
  };
  bool get supportsKorean => supportedLanguages.any(
    (language) => ['korean', 'ko', '한국어'].contains(language.toLowerCase()),
  );

  bool upcomingAt(DateTime now) {
    if (releaseUndecided) return true;
    final release = releaseDate;
    if (release == null) return false;
    // Catalog release dates describe Korean calendar days, not launch instants.
    final korea = now.toUtc().add(const Duration(hours: 9));
    return DateTime.utc(
      release.year,
      release.month,
      release.day,
    ).isAfter(DateTime.utc(korea.year, korea.month, korea.day));
  }

  String? get storeUrl => !isStoreId(id)
      ? null
      : switch (productKind) {
          GameProductKind.bundle => 'https://ec.nintendo.com/KR/ko/bundles/$id',
          GameProductKind.dlc ||
          GameProductKind.upgrade => 'https://ec.nintendo.com/KR/ko/aocs/$id',
          _ => 'https://store.nintendo.co.kr/$id',
        };
  String? get detailsUrl => storeUrl ?? catalogSourceUrl(sourceUrl);

  GamePlatform get platform => switch (hardware.trim().toLowerCase()) {
    'nintendo switch' => GamePlatform.switch1,
    'nintendo switch 2' || 'nintendo switch 2 edition' => GamePlatform.switch2,
    _ => GamePlatform.unknown,
  };

  String get platformLabel => switch (platform) {
    GamePlatform.switch1 => 'Switch 1',
    GamePlatform.switch2 =>
      hardware.trim().toLowerCase().endsWith('edition')
          ? 'Switch 2 Edition'
          : 'Switch 2',
    GamePlatform.unknown => hardware.trim().isEmpty ? '기종 미확인' : hardware,
  };

  static int calculateDiscountRate(int? regular, int? discount) {
    if (regular == null ||
        discount == null ||
        regular <= 0 ||
        discount >= regular) {
      return 0;
    }
    return (((regular - discount) / regular) * 100).round();
  }

  bool saleActiveAt(DateTime now) =>
      discountPrice != null &&
      regularPrice != null &&
      discountPrice! < regularPrice! &&
      (discountStart == null || !now.isBefore(discountStart!)) &&
      (discountEnd == null || now.isBefore(discountEnd!));

  int? priceAt(DateTime now) =>
      saleActiveAt(now) ? discountPrice : regularPrice;
  int discountRateAt(DateTime now) => saleActiveAt(now)
      ? calculateDiscountRate(regularPrice, discountPrice)
      : 0;

  GameItem withName(String title) => GameItem(
    id: id,
    name: title,
    originalName: originalName,
    bannerUrl: bannerUrl,
    genres: genres,
    releaseDate: releaseDate,
    regularPrice: regularPrice,
    discountPrice: discountPrice,
    discountStart: discountStart,
    discountEnd: discountEnd,
    priceCheckedAt: priceCheckedAt,
    hardware: hardware,
    popularityRank: popularityRank,
    popularitySource: popularitySource,
    sourceUrl: sourceUrl,
    publisher: publisher,
    supportedLanguages: supportedLanguages,
    releaseUndecided: releaseUndecided,
    productKind: productKind,
    components: components,
  );

  GameItem withPopularityRank(int? rank, {String? source}) =>
      GameItem.fromJson({
        ...toJson(),
        'popularityRank': rank,
        'popularitySource': rank == null ? null : source,
      });

  GameItem withPrice(Map<String, dynamic>? json, DateTime checkedAt) {
    final regular = json?['regular_price'];
    final discount = json?['discount_price'];
    return GameItem(
      id: id,
      name: name,
      originalName: originalName,
      bannerUrl: bannerUrl,
      genres: genres,
      releaseDate: releaseDate,
      regularPrice: regular is Map
          ? parsePrice(regular['raw_value'] ?? regular['amount'])
          : null,
      discountPrice: discount is Map
          ? parsePrice(discount['raw_value'] ?? discount['amount'])
          : null,
      discountStart: discount is Map
          ? parseDate(discount['start_datetime'])
          : null,
      discountEnd: discount is Map ? parseDate(discount['end_datetime']) : null,
      priceCheckedAt: json == null ? null : checkedAt,
      hardware: hardware,
      popularityRank: popularityRank,
      popularitySource: popularitySource,
      sourceUrl: sourceUrl,
      publisher: publisher,
      supportedLanguages: supportedLanguages,
      releaseUndecided: releaseUndecided,
      productKind: productKind,
      components: components,
    );
  }

  factory GameItem.fromMetadata(Map<String, dynamic> json) {
    final rawGenres = json['genres'];
    final title = (json['formal_name'] ?? json['name'] ?? '제목 정보 없음')
        .toString();
    final image = json['hero_banner_url'] ?? json['thumbnail_url'];
    return GameItem(
      id: json['id'].toString(),
      name: title,
      originalName: title,
      bannerUrl: image is String && Uri.tryParse(image)?.scheme == 'https'
          ? image
          : null,
      genres: rawGenres is List
          ? rawGenres
                .map(
                  (e) => e is Map ? (e['name'] ?? '').toString() : e.toString(),
                )
                .where((e) => e.isNotEmpty)
                .toList()
          : const [],
      releaseDate: parseDate(json['release_date_on_eshop']),
      hardware: json['hardware']?.toString() ?? 'Nintendo Switch',
      sourceUrl: catalogSourceUrl(json['sourceUrl']),
      publisher: json['publisher'] as String?,
      supportedLanguages:
          (json['supportedLanguages'] as List?)?.whereType<String>().toList() ??
          const [],
      releaseUndecided: json['releaseUndecided'] == true,
      productKind: json['id'].toString().startsWith('700700')
          ? GameProductKind.bundle
          : GameProductKind.application,
    );
  }

  factory GameItem.fromKoreanCatalog(Map<String, dynamic> json) {
    final title =
        html
            .parseFragment(json['title']?.toString() ?? '제목 정보 없음')
            .text
            ?.trim() ??
        '';
    final image = json['imageHero'];
    final metadata = GameItem.fromMetadata({
      'id': json['nsuid'],
      'hardware': json['hardwareCategory'],
      'formal_name': title,
      'hero_banner_url': image is Map ? image['url'] : null,
      'genres': json['genres'] ?? json['genre'] ?? knownGenres(title),
      'release_date_on_eshop':
          json['releaseDateDownload'] ?? json['releaseDate'],
      'sourceUrl': json['pageLinkCustom'],
      'publisher': json['publisher'],
      'supportedLanguages': json['supportedLanguages'],
      'releaseUndecided':
          json['releaseDateUndecided'] == true ||
          (json['releaseDateUndecided'] is String &&
              (json['releaseDateUndecided'] as String).trim().isNotEmpty &&
              json['releaseDateUndecided'] != 'false'),
    });
    return metadata;
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'originalName': originalName,
    'bannerUrl': bannerUrl,
    'genres': genres,
    'releaseDate': releaseDate?.toIso8601String(),
    'regularPrice': regularPrice,
    'discountPrice': discountPrice,
    'discountStart': discountStart?.toIso8601String(),
    'discountEnd': discountEnd?.toIso8601String(),
    'priceCheckedAt': priceCheckedAt?.toIso8601String(),
    'hardware': hardware,
    'popularityRank': popularityRank,
    'popularitySource': popularitySource,
    'sourceUrl': sourceUrl,
    'publisher': publisher,
    'supportedLanguages': supportedLanguages,
    'releaseUndecided': releaseUndecided,
    'productKind': productKind.name,
    'components': components.map((c) => c.toJson()).toList(),
  };

  factory GameItem.fromJson(Map<String, dynamic> json) => GameItem(
    id: json['id'] as String,
    name: json['name'] as String,
    originalName: (json['originalName'] ?? json['name']) as String,
    bannerUrl: json['bannerUrl'] as String?,
    genres: List<String>.from(json['genres'] as List? ?? []),
    releaseDate: parseDate(json['releaseDate']),
    regularPrice: parsePrice(json['regularPrice']),
    discountPrice: parsePrice(json['discountPrice']),
    discountStart: parseDate(json['discountStart']),
    discountEnd: parseDate(json['discountEnd']),
    priceCheckedAt: parseDate(json['priceCheckedAt']),
    hardware: json['hardware']?.toString() ?? 'Nintendo Switch',
    popularityRank: (json['popularityRank'] as num?)?.toInt(),
    popularitySource: json['popularitySource'] as String?,
    sourceUrl: catalogSourceUrl(json['sourceUrl']),
    publisher: json['publisher'] as String?,
    supportedLanguages: List<String>.from(
      json['supportedLanguages'] as List? ?? [],
    ),
    releaseUndecided: json['releaseUndecided'] == true,
    productKind:
        GameProductKind.values
            .where((k) => k.name == json['productKind'])
            .firstOrNull ??
        ((json['id'] as String).startsWith('700700')
            ? GameProductKind.bundle
            : GameProductKind.application),
    components: (json['components'] as List? ?? [])
        .whereType<Map>()
        .map((c) => GameComponent.fromJson(Map<String, dynamic>.from(c)))
        .toList(),
  );
}
