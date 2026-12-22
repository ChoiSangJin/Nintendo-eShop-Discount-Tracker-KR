import 'dart:async';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:workmanager/workmanager.dart';
import '../datasources/local_store.dart';
import '../../presentation/controllers/game_list_controller.dart';
import 'daily_collection_policy.dart';

const _task = 'kr.daily.catalog.v1';
const _priceRetryTask = 'kr.retry.prices.v1';
const _editionRetryTask = 'kr.retry.editions.v1';

@pragma('vm:entry-point')
void dailyCollectionDispatcher() {
  Workmanager().executeTask((task, _) async {
    if (task != _task && task != _priceRetryTask && task != _editionRetryTask) {
      return true;
    }
    WidgetsFlutterBinding.ensureInitialized();
    HiveLocalStore? store;
    ProviderContainer? container;
    try {
      // Enqueue tomorrow before collecting; interruption cannot break the chain.
      if (task == _task) await DailyCollectionScheduler.scheduleNext();
      store = await HiveLocalStore.open(background: true);
      final startingRetry = await store.readPriceRetry();
      if (task == _priceRetryTask && startingRetry == null) {
        return true;
      }
      container = ProviderContainer(
        overrides: [
          localStoreProvider.overrideWithValue(store),
          scheduleCollectionRetryProvider.overrideWithValue(
            DailyCollectionScheduler.scheduleRetry,
          ),
        ],
      );
      final controller = container.read(gameListProvider.notifier);
      await controller
          .refresh(
            force: false,
            prioritizeVisible: false,
            editionsOnly: task == _editionRetryTask,
          )
          .timeout(const Duration(minutes: 8));
      final state = container.read(gameListProvider);
      if (task == _editionRetryTask) {
        if (state.editionRetryAt case final at?) {
          await DailyCollectionScheduler.scheduleRetry(
            at,
            CollectionRetryKind.editions,
          );
        }
        return state.editionError == null && state.editionPending == 0 ||
            state.editionRetryAt?.isAfter(DateTime.now()) == true;
      }
      final retry = await store.readPriceRetry();
      if (retry != null) {
        await DailyCollectionScheduler.scheduleRetry(
          retry.at,
          CollectionRetryKind.prices,
        );
        if (task == _priceRetryTask) return startingRetry?.at != retry.at;
        return false;
      }
      if (task == _priceRetryTask) return true;
      // Retry incomplete metadata, price failures, or a busy foreground engine.
      final quotaReached =
          await store.catalogAttemptsSince(
            DailyCollectionPolicy.boundary(DateTime.now().toUtc()),
          ) >=
          2;
      return state.complete &&
          (state.editionPending == null || state.editionPending == 0) &&
          state.editionError == null &&
          state.storageError == null &&
          !DailyCollectionPolicy.isDue(
            DateTime.now().toUtc(),
            quotaReached ? DateTime.now().toUtc() : store.catalogProcessedAt,
            store.cachedAt,
          );
    } on Object {
      return false;
    } finally {
      // Disposing closes Dio and stops a timed-out scan before its DB is closed.
      container?.dispose();
      await store?.close();
    }
  });
}

class DailyCollectionScheduler {
  static Future<void> initialize() async {
    if (!Platform.isAndroid) return;
    await Workmanager().initialize(dailyCollectionDispatcher);
    await scheduleNext();
  }

  static Future<void> scheduleRetry(
    DateTime at,
    CollectionRetryKind kind,
  ) async {
    if (!Platform.isAndroid) return;
    final delay = at.difference(DateTime.now());
    final task = kind == CollectionRetryKind.prices
        ? _priceRetryTask
        : _editionRetryTask;
    await Workmanager().registerOneOffTask(
      '$task.${at.millisecondsSinceEpoch}',
      task,
      initialDelay: delay.isNegative ? Duration.zero : delay,
      existingWorkPolicy: ExistingWorkPolicy.keep,
      constraints: Constraints(networkType: NetworkType.connected),
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: const Duration(minutes: 2),
    );
  }

  static Future<void> scheduleNext({DateTime? at}) async {
    final now = (at ?? DateTime.now()).toUtc();
    final next = DailyCollectionPolicy.nextRun(now);
    await Workmanager().registerOneOffTask(
      '$_task.${next.millisecondsSinceEpoch}',
      _task,
      initialDelay: next.difference(now),
      existingWorkPolicy: ExistingWorkPolicy.keep,
      constraints: Constraints(networkType: NetworkType.connected),
      backoffPolicy: BackoffPolicy.exponential,
      backoffPolicyDelay: DailyCollectionPolicy.retryDelay,
    );
  }
}
