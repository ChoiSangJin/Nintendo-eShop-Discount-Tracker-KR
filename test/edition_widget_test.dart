import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switch_sale_tracker/domain/models/game_item.dart';
import 'package:switch_sale_tracker/presentation/widgets/game_card.dart';

void main() {
  testWidgets(
    'edition card and details show bundle composition and its own sale',
    (tester) async {
      const edition = GameItem(
        id: '70070000000001',
        name: '테스트 프리미엄 에디션',
        originalName: '테스트 프리미엄 에디션',
        regularPrice: 99800,
        discountPrice: 59880,
        hardware: 'Nintendo Switch 2',
        productKind: GameProductKind.bundle,
        components: [
          GameComponent(
            '70010000000001',
            '테스트 본편',
            GameProductKind.application,
          ),
          GameComponent('70050000000001', '테스트 아트북', GameProductKind.dlc),
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: GameCard(
                game: edition,
                favorite: false,
                onFavorite: () {},
                now: DateTime.utc(2026, 12, 3),
              ),
            ),
          ),
        ),
      );
      expect(find.text('본편 포함 세트'), findsOneWidget);
      expect(find.text('₩59,880'), findsOneWidget);
      expect(find.text('-40%'), findsOneWidget);
      await tester.tap(find.text('테스트 프리미엄 에디션'));
      await tester.pumpAndSettle();
      expect(find.text('포함 상품'), findsOneWidget);
      expect(find.text('본편 · 테스트 본편'), findsOneWidget);
      expect(find.text('추가 콘텐츠 · 테스트 아트북'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
