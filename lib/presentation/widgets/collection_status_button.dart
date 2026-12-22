import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../data/services/daily_collection_policy.dart';
import '../../domain/models/game_item.dart';
import '../controllers/game_list_controller.dart';
import 'game_card.dart';

class CollectionStatusButton extends ConsumerWidget {
  const CollectionStatusButton({
    super.key,
    required this.onRetry,
    required this.onCatalogRetry,
  });
  final VoidCallback onRetry, onCatalogRetry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(gameListProvider);
    final failed =
        state.error != null ||
        state.storageError != null ||
        state.editionError != null;
    final issue =
        failed || state.catalogRefreshFailed || (state.editionPending ?? 0) > 0;
    final active = state.loading || state.loadingPriority;
    return IconButton(
      tooltip: '갱신 상태',
      icon: Badge(
        isLabelVisible: issue,
        backgroundColor: failed
            ? Theme.of(context).colorScheme.error
            : Colors.amber.shade800,
        child: active
            ? const SizedBox(
                width: 20,
                height: 20,
                child: CircularProgressIndicator(strokeWidth: 2),
              )
            : Icon(
                failed ? Icons.cloud_off_outlined : Icons.cloud_done_outlined,
              ),
      ),
      onPressed: () => unawaited(
        showDialog<void>(
          context: context,
          builder: (dialogContext) => Consumer(
            builder: (context, ref, _) {
              final state = ref.watch(gameListProvider);
              final store = ref.read(localStoreProvider);
              final progress = state.progress;
              final now = DateTime.now().toUtc();
              final boundary = DailyCollectionPolicy.boundary(now);
              final products = state.games
                  .where((g) => isStoreId(g.id))
                  .toList();
              final checked = products
                  .where(
                    (g) =>
                        g.priceCheckedAt != null &&
                        !g.priceCheckedAt!.isBefore(boundary) &&
                        !g.priceCheckedAt!.isAfter(now),
                  )
                  .length;
              final latest = products
                  .map((g) => g.priceCheckedAt)
                  .whereType<DateTime>()
                  .where((at) => !at.isAfter(now))
                  .fold<DateTime?>(
                    null,
                    (a, b) => a == null || b.isAfter(a) ? b : a,
                  );
              final error =
                  state.storageError ?? state.error ?? store.collectionError;
              return AlertDialog(
                title: const Text('갱신 상태'),
                content: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        state.loadingPriority
                            ? '화면·관심 게임 가격 먼저 확인 중'
                            : state.loading
                            ? '${progress?.label ?? '최신 정보 확인 중'}${(progress?.total ?? 0) > 0 ? ' · ${progress!.completed}/${progress.total}' : ''}'
                            : '저장된 목록을 사용할 수 있습니다.',
                      ),
                      const SizedBox(height: 16),
                      Text(
                        '이번 수집 기준 · 확인 $checked개 / 미확인 ${products.length - checked}개',
                      ),
                      if (latest != null) ...[
                        const SizedBox(height: 8),
                        Text('최근 개별 가격 확인 · ${koreanDate(latest)}'),
                      ],
                      const SizedBox(height: 12),
                      Text(
                        state.updatedAt == null
                            ? '전체 가격 조회 미완료 · 확인된 가격부터 표시합니다.'
                            : '마지막 전체 가격 조회 · ${koreanDate(state.updatedAt!)}',
                      ),
                      if (state.catalogCheckedAt != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          '목록 확인 시도 · ${koreanDate(state.catalogCheckedAt!)}',
                        ),
                      ],
                      if (state.catalogRefreshFailed) ...[
                        const SizedBox(height: 12),
                        const Text(
                          '일부 게임 목록 미확인 · 확인된 신규·변경 정보는 반영하고 기존 게임은 유지합니다.',
                        ),
                      ],
                      if (state.editionPending != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          state.editionPending == 0
                              ? '본편 포함 에디션 · 당일 관계 확인 완료'
                              : '본편 포함 에디션 · ${state.editionPending}개 본편의 관계 미확인 · 다음 수집에서 이어서 확인합니다.',
                        ),
                      ],
                      if (state.editionError != null) ...[
                        const SizedBox(height: 12),
                        Text(state.editionError!),
                      ],
                      if (state.editionRetryAt case final at?) ...[
                        const SizedBox(height: 12),
                        Text('에디션 자동 재시도 예정 · ${koreanDate(at)} (한국 시간)'),
                      ],
                      if (error != null) ...[
                        const SizedBox(height: 12),
                        Text(
                          state.priceFailureAt == null
                              ? '최근 오류 · $error'
                              : '가격 조회 오류 · ${koreanDate(state.priceFailureAt!)} · $error',
                        ),
                      ],
                      if (state.priceRetryAt case final retryAt?) ...[
                        const SizedBox(height: 12),
                        Text(
                          retryAt.isAfter(now)
                              ? '가격 자동 재시도 예정 · ${koreanDate(retryAt)} (한국 시간)'
                              : '가격 자동 재시도 대기 중 · 연결되는 대로 미확인 가격을 이어서 확인합니다.',
                        ),
                      ],
                      const SizedBox(height: 16),
                      Text(
                        '다음 정기 수집 기준 · ${koreanDate(DailyCollectionPolicy.nextRun(DateTime.now().toUtc()))} (한국 시간)',
                      ),
                      const SizedBox(height: 8),
                      const Text(
                        '절전·네트워크 상태에 따라 예약 수집이 늦어질 수 있습니다. 누락된 작업은 앱 실행 시 보완합니다. 확인한 가격은 중간 저장하며 미확인 가격만 이어서 조회합니다.',
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton(
                    onPressed:
                        state.loading ||
                            state.loadingPriority ||
                            (state.priceRetryAt?.isAfter(now) ?? false)
                        ? null
                        : () {
                            Navigator.pop(dialogContext);
                            onRetry();
                          },
                    child: const Text('가격 재시도'),
                  ),
                  TextButton(
                    onPressed:
                        state.loading ||
                            state.loadingPriority ||
                            (state.priceRetryAt?.isAfter(now) ?? false)
                        ? null
                        : () {
                            Navigator.pop(dialogContext);
                            onCatalogRetry();
                          },
                    child: const Text('목록 재확인'),
                  ),
                  TextButton(
                    onPressed: () => Navigator.pop(dialogContext),
                    child: const Text('닫기'),
                  ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
