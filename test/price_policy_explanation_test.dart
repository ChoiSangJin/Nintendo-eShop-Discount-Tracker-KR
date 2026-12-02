import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:switch_sale_tracker/main.dart';
import 'package:switch_sale_tracker/presentation/controllers/game_list_controller.dart';
import 'package:switch_sale_tracker/presentation/widgets/collection_status_button.dart';
import 'package:switch_sale_tracker/data/services/daily_collection_policy.dart';
import 'support/fakes.dart';

void main() {
  testWidgets(
    'status counts use the Korean daily boundary and reject future timestamps',
    (tester) async {
      final now = DateTime.now().toUtc();
      final boundary = DailyCollectionPolicy.boundary(now);
      final store = MemoryStore();
      await store.saveGames([
        exampleGame(priceCheckedAt: boundary),
        exampleGame(
          id: '70010000000002',
          priceCheckedAt: boundary.subtract(const Duration(seconds: 1)),
        ),
        exampleGame(
          id: '70010000000003',
          priceCheckedAt: now.add(const Duration(days: 1)),
        ),
      ], boundary.subtract(const Duration(days: 1)));
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            localStoreProvider.overrideWithValue(store),
            gameRepositoryProvider.overrideWithValue(FakeRepository()),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: CollectionStatusButton(
                onRetry: () {},
                onCatalogRetry: () {},
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byTooltip('갱신 상태'));
      // Initial collection is intentionally still loading; its spinner keeps
      // animating while the dialog's entrance animation finishes.
      await tester.pump(const Duration(milliseconds: 350));
      expect(find.text('이번 수집 기준 · 확인 1개 / 미확인 2개'), findsOneWidget);
      expect(find.textContaining('최근 개별 가격 확인'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  test(
    'hidden counts respect search, hardware and active discount filters',
    () {
      final now = DateTime.utc(2026, 12, 2);
      final games = [
        exampleGame(
          name: '에디션 A',
          regular: 6000,
          discount: 3000,
          hardware: 'Nintendo Switch 2',
        ),
        exampleGame(
          id: '70010000000002',
          name: '에디션 B',
          regular: 10000,
          discount: 5000,
          hardware: 'Nintendo Switch 2',
        ),
        exampleGame(
          id: '70010000000003',
          name: '다른 게임',
          regular: 6000,
          discount: 3000,
        ),
      ];
      final visible = filterAndSortGames(
        games,
        genre: '전체',
        query: '에디션',
        sort: GameSort.discount,
        now: now,
        platform: games.first.platform,
        discountBand: 50,
      );
      final beforePolicy = filterAndSortGames(
        games,
        genre: '전체',
        query: '에디션',
        sort: GameSort.discount,
        now: now,
        platform: games.first.platform,
        discountBand: 50,
        applyPricePolicy: false,
      );
      expect(visible.map((g) => g.name), ['에디션 B']);
      expect(beforePolicy.length - visible.length, 1);
      expect(matchesBrowse(games.first, GameBrowse.sales, '', now), isFalse);
      expect(
        matchesBrowse(
          games.first,
          GameBrowse.sales,
          '',
          now,
          applyPricePolicy: false,
        ),
        isTrue,
      );
    },
  );

  testWidgets('hidden favorite is explained and remains stored', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(430, 1200);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final now = DateTime.now().toUtc();
    final game = exampleGame(
      regular: 6000,
      discount: 3000,
      priceCheckedAt: now,
    );
    final store = MemoryStore();
    await store.saveGames([game], now);
    await store.saveFavorite(game);
    final repo = FakeRepository();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          localStoreProvider.overrideWithValue(store),
          gameRepositoryProvider.overrideWithValue(repo),
        ],
        child: const TrackerApp(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('관심 게임').last);
    await tester.pumpAndSettle();
    expect(find.textContaining('상품 1개 숨김'), findsOneWidget);
    expect(find.textContaining('관심 게임에는 계속 저장됩니다.'), findsOneWidget);
    expect(find.text('가격 제외 조건으로 게임이 숨겨졌어요'), findsOneWidget);
    expect(store.readFavorites().single.id, game.id);
    expect(repo.priceRefreshCalls, 0);
    expect(repo.catalogCalls, 0);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
  });
}
