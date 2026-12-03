import 'dart:async';
import 'dart:convert';
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';

/// SQLite shares atomic catalog snapshots and a renewable collection lease
/// between the foreground Flutter engine and WorkManager's separate engine.
class CatalogDatabase {
  CatalogDatabase(this.db);
  final Database db;
  Map<String, dynamic>? snapshot;
  String? _owner;
  Timer? _heartbeat;

  static Future<CatalogDatabase> open({
    String? path,
    DatabaseFactory? factory,
  }) async {
    final dbPath =
        path ??
        '${(await getApplicationSupportDirectory()).path}/catalog_shared_v1.db';
    final db = await _retryBusy(
      () => (factory ?? databaseFactory).openDatabase(
        dbPath,
        options: OpenDatabaseOptions(
          singleInstance: false,
          version: 1,
          onConfigure: (db) async {
            await db.execute('PRAGMA busy_timeout = 0');
          },
          onCreate: (db, _) async {
            await db.execute(
              'CREATE TABLE state (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
            );
          },
        ),
      ),
    );
    final result = CatalogDatabase(db);
    await result.reload();
    return result;
  }

  // Never block sqflite's shared native queue while another connection needs
  // that same queue to commit its transaction (also applies to older Android).
  static Future<T> _retryBusy<T>(Future<T> Function() operation) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await operation();
      } on DatabaseException catch (error) {
        if (attempt >= 49 || !error.toString().contains('database is locked')) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
    }
  }

  Future<void> reload() => _retryBusy(() async {
    final rows = await db.query(
      'state',
      where: 'key = ?',
      whereArgs: ['catalog'],
    );
    snapshot = rows.isEmpty
        ? null
        : Map<String, dynamic>.from(
            jsonDecode(rows.single['value'] as String) as Map,
          );
    if (snapshot != null) {
      final patches = await db.query(
        'state',
        where: 'key LIKE ?',
        whereArgs: ['price:%'],
      );
      _applyPrices(
        patches
            .map(
              (row) => Map<String, dynamic>.from(
                jsonDecode(row['value'] as String) as Map,
              ),
            )
            .toList(),
      );
    }
  });

  Future<void> save(Map<String, dynamic> value) async {
    await _retryBusy(
      () => db.transaction((tx) async {
        if (_owner != null) {
          final lease = await tx.query(
            'state',
            where: 'key = ?',
            whereArgs: ['lease'],
          );
          if (lease.isEmpty ||
              (jsonDecode(lease.single['value'] as String) as Map)['owner'] !=
                  _owner) {
            throw StateError('Collection lease was replaced');
          }
        }
        await tx.insert('state', {
          'key': 'catalog',
          'value': jsonEncode(value),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        await tx.delete('state', where: 'key LIKE ?', whereArgs: ['price:%']);
      }),
    );
    snapshot = value;
  }

  Future<Map<String, dynamic>> readEditionCache() => _retryBusy(() async {
    final rows = await db.query(
      'state',
      where: 'key = ?',
      whereArgs: ['edition_catalog_v1'],
    );
    if (rows.isEmpty) return {};
    return Map<String, dynamic>.from(
      jsonDecode(rows.single['value'] as String) as Map,
    );
  });

  Future<void> saveEditionCache(Map<String, dynamic> value) => _retryBusy(
    () => db.transaction((tx) async {
      final rows = await tx.query(
        'state',
        where: 'key = ?',
        whereArgs: ['lease'],
      );
      if (_owner == null ||
          rows.isEmpty ||
          (jsonDecode(rows.single['value'] as String) as Map)['owner'] !=
              _owner) {
        throw StateError('Collection lease was replaced');
      }
      await tx.insert('state', {
        'key': 'edition_catalog_v1',
        'value': jsonEncode(value),
      }, conflictAlgorithm: ConflictAlgorithm.replace);
    }),
  );

  static const _priceKeys = [
    'regularPrice',
    'discountPrice',
    'discountStart',
    'discountEnd',
    'priceCheckedAt',
  ];

  void _applyPrices(List<Map<String, dynamic>> patches) {
    if (patches.isEmpty || snapshot == null || snapshot!['games'] is! List) {
      return;
    }
    final updates = {for (final patch in patches) patch['id']: patch};
    snapshot = {
      ...snapshot!,
      'games': [
        for (final raw in snapshot!['games'] as List)
          if (raw is Map)
            if (updates[raw['id']] case final patch?)
              {...raw, for (final key in _priceKeys) key: patch[key]}
            else
              raw,
      ],
      'prices_partial': true,
    };
  }

  Future<void> savePriceBatch(List<Map<String, dynamic>> games) async {
    await _retryBusy(
      () => db.transaction((tx) async {
        final lease = await tx.query(
          'state',
          where: 'key = ?',
          whereArgs: ['lease'],
        );
        if (_owner == null ||
            lease.isEmpty ||
            (jsonDecode(lease.single['value'] as String) as Map)['owner'] !=
                _owner) {
          throw StateError('Collection lease was replaced');
        }
        final batch = tx.batch();
        for (final game in games) {
          batch.insert('state', {
            'key': 'price:${game['id']}',
            'value': jsonEncode({
              'id': game['id'],
              for (final key in _priceKeys) key: game[key],
            }),
          }, conflictAlgorithm: ConflictAlgorithm.replace);
        }
        await batch.commit(noResult: true);
      }),
    );
    _applyPrices(games);
  }

  Future<int> catalogAttemptsSince(DateTime boundary) async {
    final rows = await db.query(
      'state',
      where: 'key = ?',
      whereArgs: ['catalog_attempts'],
    );
    if (rows.isEmpty) return 0;
    return (jsonDecode(rows.single['value'] as String) as List)
        .map((v) => DateTime.parse(v as String))
        .where((at) => !at.isBefore(boundary))
        .length;
  }

  Future<void> recordCatalogAttempt(DateTime at) async {
    final rows = await db.query(
      'state',
      where: 'key = ?',
      whereArgs: ['catalog_attempts'],
    );
    final previous = rows.isEmpty
        ? <dynamic>[]
        : jsonDecode(rows.single['value'] as String) as List;
    final recent = previous
        .where(
          (v) => DateTime.parse(
            v as String,
          ).isAfter(at.subtract(const Duration(days: 2))),
        )
        .toList();
    await db.insert('state', {
      'key': 'catalog_attempts',
      'value': jsonEncode([...recent, at.toIso8601String()]),
    }, conflictAlgorithm: ConflictAlgorithm.replace);
  }

  Future<bool> acquire(DateTime now) async {
    final owner = '${now.microsecondsSinceEpoch}-${identityHashCode(this)}';
    final acquired = await _retryBusy(
      () => db.transaction((tx) async {
        final rows = await tx.query(
          'state',
          where: 'key = ?',
          whereArgs: ['lease'],
        );
        if (rows.isNotEmpty) {
          final lease = jsonDecode(rows.single['value'] as String) as Map;
          if (DateTime.parse(lease['expires'] as String).isAfter(now)) {
            return false;
          }
        }
        await tx.insert('state', {
          'key': 'lease',
          'value': jsonEncode({
            'owner': owner,
            'expires': now.add(const Duration(minutes: 3)).toIso8601String(),
          }),
        }, conflictAlgorithm: ConflictAlgorithm.replace);
        return true;
      }),
    );
    if (!acquired) return false;
    _owner = owner;
    _heartbeat = Timer.periodic(const Duration(seconds: 30), (_) async {
      try {
        await _renew();
      } on Object {
        // A temporarily busy DB is retried by the next heartbeat.
      }
    });
    try {
      await reload();
      return true;
    } on Object {
      await release();
      rethrow;
    }
  }

  Future<void> _renew() async {
    final owner = _owner;
    if (owner == null) return;
    await _retryBusy(
      () => db.transaction((tx) async {
        final rows = await tx.query(
          'state',
          where: 'key = ?',
          whereArgs: ['lease'],
        );
        if (rows.isEmpty ||
            (jsonDecode(rows.single['value'] as String) as Map)['owner'] !=
                owner) {
          return;
        }
        await tx.update(
          'state',
          {
            'value': jsonEncode({
              'owner': owner,
              'expires': DateTime.now()
                  .toUtc()
                  .add(const Duration(minutes: 3))
                  .toIso8601String(),
            }),
          },
          where: 'key = ?',
          whereArgs: ['lease'],
        );
      }),
    );
  }

  Future<DateTime?> get lastAttempt async {
    final rows = await db.query(
      'state',
      where: 'key = ?',
      whereArgs: ['attempt'],
    );
    return rows.isEmpty
        ? null
        : DateTime.tryParse(rows.single['value'] as String);
  }

  Future<void> recordAttempt(DateTime now) => db.insert('state', {
    'key': 'attempt',
    'value': now.toIso8601String(),
  }, conflictAlgorithm: ConflictAlgorithm.replace);

  Future<void> release() async {
    _heartbeat?.cancel();
    final owner = _owner;
    _owner = null;
    if (owner != null) {
      await _retryBusy(
        () => db.transaction((tx) async {
          final rows = await tx.query(
            'state',
            where: 'key = ?',
            whereArgs: ['lease'],
          );
          if (rows.isNotEmpty &&
              (jsonDecode(rows.single['value'] as String) as Map)['owner'] ==
                  owner) {
            await tx.delete('state', where: 'key = ?', whereArgs: ['lease']);
          }
        }),
      );
    }
  }

  Future<void> close() async {
    await release();
    await db.close();
  }
}
