import 'dart:io';
import 'package:dio/dio.dart';
import '../repositories/game_repository.dart';

/// Earliest retry for a transient failure, honoring a server Retry-After.
DateTime? collectionRetryAt(Object error, DateTime now) {
  final cause = error is PriceRefreshException ? error.cause : error;
  if (cause is! DioException) return null;
  final status = cause.response?.statusCode;
  if (status == 429 || status == 503) {
    final header = cause.response?.headers.value('retry-after')?.trim();
    if (header != null) {
      final seconds = int.tryParse(header);
      if (seconds != null && seconds >= 0) {
        return now.add(Duration(seconds: seconds == 0 ? 1 : seconds));
      }
      try {
        final at = HttpDate.parse(header);
        if (at.isAfter(now)) return at;
      } on HttpException {
        // A malformed header falls back to the standard delay.
      }
    }
  }
  if (status == 403 || status == 429) {
    return now.add(const Duration(minutes: 30));
  }
  return switch (cause.type) {
    DioExceptionType.connectionError ||
    DioExceptionType.connectionTimeout ||
    DioExceptionType.sendTimeout ||
    DioExceptionType.receiveTimeout => now.add(const Duration(minutes: 2)),
    _ when status != null && status >= 500 => now.add(
      const Duration(minutes: 5),
    ),
    _ => null,
  };
}

/// Keep diagnostics useful without exposing response bodies or account data.
String collectionFailureMessage(Object error, {bool prices = true}) {
  final cause = switch (error) {
    PriceRefreshException() => error.cause,
    CatalogMetadataException() => error.cause,
    _ => error,
  };
  final prefix = error is PriceRefreshException
      ? '가격 ${error.failedIds.length}개 미확인 · '
      : '';
  final String reason;
  if (cause is DioException) {
    final status = cause.response?.statusCode;
    reason = switch (cause.type) {
      DioExceptionType.connectionTimeout ||
      DioExceptionType.sendTimeout ||
      DioExceptionType.receiveTimeout => '응답 대기 시간이 초과됐습니다. [TIMEOUT]',
      DioExceptionType.connectionError => '인터넷 연결을 확인해 주세요. [NETWORK]',
      _ when status == 429 => 'eShop 요청 한도에 도달했습니다. [HTTP 429]',
      _ when status == 403 => 'eShop이 요청을 거절했습니다. [HTTP 403]',
      _ when status != null && status >= 500 =>
        'eShop 서버에서 오류가 발생했습니다. [HTTP $status]',
      _ when status != null => 'eShop 응답을 확인하지 못했습니다. [HTTP $status]',
      _ => 'eShop에 연결하지 못했습니다. [CONNECTION]',
    };
  } else if (cause is MissingPriceException) {
    reason = '요청한 상품의 가격이 응답에 없습니다. [PRICE_MISSING]';
  } else if (cause is FormatException) {
    reason = 'eShop 응답 형식이 바뀌었거나 일부 정보가 없습니다. [RESPONSE_FORMAT]';
  } else {
    reason = prices
        ? '가격 조회를 완료하지 못했습니다. [PRICE_REFRESH]'
        : '게임 목록을 확인하지 못했습니다. [CATALOG_REFRESH]';
  }
  return '$prefix$reason 확인된 정보는 유지하며 미확인 항목은 다음 수집에서 다시 확인합니다.';
}
