import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switch_sale_tracker/data/repositories/game_repository.dart';
import 'package:switch_sale_tracker/data/services/collection_failure.dart';

void main() {
  DioException failure({int? status, DioExceptionType? type}) {
    final request = RequestOptions(path: 'https://example.invalid/private');
    return DioException(
      requestOptions: request,
      type: type ?? DioExceptionType.badResponse,
      response: status == null
          ? null
          : Response(
              requestOptions: request,
              statusCode: status,
              data: 'PRIVATE RESPONSE',
            ),
    );
  }

  test(
    'price omission is distinct from timeout, rate limits and server failure',
    () {
      final cases = <Object, String>{
        const MissingPriceException(): 'PRICE_MISSING',
        failure(type: DioExceptionType.receiveTimeout): 'TIMEOUT',
        failure(type: DioExceptionType.connectionError): 'NETWORK',
        failure(status: 429): 'HTTP 429',
        failure(status: 403): 'HTTP 403',
        failure(status: 503): 'HTTP 503',
        const FormatException('PRIVATE RESPONSE'): 'RESPONSE_FORMAT',
      };
      for (final entry in cases.entries) {
        final message = collectionFailureMessage(
          PriceRefreshException({
            '70010000000001',
            '70010000000002',
          }, entry.key),
        );
        expect(message, contains('가격 2개 미확인'));
        expect(message, contains('[${entry.value}]'));
        expect(message, isNot(contains('PRIVATE RESPONSE')));
        expect(message, isNot(contains('example.invalid')));
      }
    },
  );
  test('catalog failures preserve the underlying network reason', () {
    final message = collectionFailureMessage(
      CatalogMetadataException(failure(status: 503)),
      prices: false,
    );
    expect(message, contains('[HTTP 503]'));
    expect(message, isNot(contains('PRIVATE RESPONSE')));
  });
}
