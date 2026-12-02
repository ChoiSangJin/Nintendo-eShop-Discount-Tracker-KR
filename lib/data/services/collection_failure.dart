import 'package:dio/dio.dart';
import '../repositories/game_repository.dart';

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
