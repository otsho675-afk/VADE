import 'dart:convert';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:path/path.dart';
import 'database_platform.dart';
import 'backup_codec.dart';
import 'package:sqflite/sqflite.dart';
import '../models/payment.dart';

class LocalDatabase {
  Database? _db;
  Future<Database>? _opening;
  final DatabaseFactory? factory;
  final String? databasePath;
  LocalDatabase({this.factory, this.databasePath});

  Future<Database> get connection async {
    if (_db != null) return _db!;
    return _opening ??= _open();
  }

  Future<Database> _open() async {
    final selectedFactory = factory ?? platformDatabaseFactory();
    try {
    final path = databasePath ?? (kIsWeb ? 'vadesi.db' : join(await selectedFactory.getDatabasesPath(), 'vadesi.db'));
    _db = await selectedFactory.openDatabase(
      path,
      options: OpenDatabaseOptions(version: 2,
      onUpgrade: (db, oldVersion, newVersion) async {
        if (oldVersion < 2) {
          await db.execute("ALTER TABLE occurrences ADD COLUMN partial_payments TEXT NOT NULL DEFAULT '[]'");
        }
      },
      onCreate: (db, version) async {
        await db.execute('''
          CREATE TABLE plans (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL,
            party TEXT NOT NULL DEFAULT '',
            iban TEXT NOT NULL DEFAULT '',
            note TEXT NOT NULL DEFAULT '',
            kind TEXT NOT NULL,
            direction TEXT NOT NULL,
            category TEXT NOT NULL,
            amount_cents INTEGER NOT NULL,
            installment_count INTEGER NOT NULL,
            anchor_day INTEGER NOT NULL,
            start_date TEXT NOT NULL,
            created_at TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE occurrences (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            plan_id INTEGER NOT NULL,
            sequence INTEGER NOT NULL,
            due_date TEXT NOT NULL,
            amount_cents INTEGER NOT NULL,
            paid_at TEXT,
            partial_payments TEXT NOT NULL DEFAULT '[]',
            UNIQUE(plan_id, sequence),
            FOREIGN KEY (plan_id) REFERENCES plans(id) ON DELETE CASCADE
          )
        ''');
        await db.execute('CREATE INDEX occurrence_due_index ON occurrences(due_date, paid_at)');
        await db.execute('CREATE INDEX occurrence_plan_index ON occurrences(plan_id, sequence)');
      },
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON')),
    );
    return _db!;
    } catch (_) {
      _opening = null;
      rethrow;
    }
  }

  // The no-worker WASM SQLite engine buffers IndexedDB writes. Its
  // readDatabaseBytes API flushes the IndexedDB VFS; waiting for the flush
  // prevents an immediate page reload from dropping a newly saved payment.
  Future<void> _persistWeb() async {
    if (!kIsWeb) return;
    final selectedFactory = factory ?? platformDatabaseFactory();
    final path = databasePath ?? 'vadesi.db';
    await selectedFactory.readDatabaseBytes(path);
  }

  Future<List<DueItem>> allItems() async {
    final db = await connection;
    final plans = (await db.query('plans')).map(PaymentPlan.fromMap).toList();
    final planById = {for (final plan in plans) plan.id: plan};
    final records = await db.query('occurrences', orderBy: 'due_date ASC, id ASC');
    return [
      for (final m in records)
        if (planById[m['plan_id']] != null)
          DueItem.fromMap(m, planById[m['plan_id']]!),
    ];
  }

  Future<int> addPlan(PlanDraft draft) async {
    validateDraft(draft);
    final db = await connection;
    final id = await db.transaction((txn) async {
      final id = await txn.insert('plans', {
        'title': draft.title,
        'party': draft.party,
        'iban': draft.iban,
        'note': draft.note,
        'kind': draft.kind.name,
        'direction': draft.direction.name,
        'category': draft.category.name,
        'amount_cents': draft.amountCents,
        'installment_count': draft.count,
        'anchor_day': draft.startDate.day,
        'start_date': sqlDate(draft.startDate),
        'created_at': DateTime.now().toIso8601String(),
      });
      final n = draft.kind == PaymentKind.installment ? draft.count : 1;
      for (var i = 0; i < n; i++) {
        final dueDate = addMonthsAnchored(draft.startDate, i, draft.startDate.day);
        await txn.insert('occurrences', {
          'plan_id': id,
          'sequence': i + 1,
          'due_date': sqlDate(dueDate),
          'amount_cents': draft.amountCents,
          'paid_at': null,
        });
      }
      return id;
    });
    await _persistWeb();
    return id;
  }

  /// Updates only unpaid amounts; paid history remains immutable.
  /// Schedule/count remain unchanged for existing plans to protect ledger history.
  Future<void> updatePlan(PaymentPlan plan, PlanDraft draft) async {
    validateDraft(draft);
    final db = await connection;
    await db.transaction((txn) async {
      final openRows = await txn.query('occurrences',
        where: 'plan_id = ? AND paid_at IS NULL', whereArgs: [plan.id]);
      for (final row in openRows) {
        final item = DueItem.fromMap(row, plan);
        if (draft.amountCents <= item.partialPaidCents) {
          throw StateError('Yeni tutar, kaydedilen ara ödemelerden büyük olmalıdır.');
        }
      }
      await txn.update('plans', {
        'title': draft.title,
        'party': draft.party,
        'iban': draft.iban,
        'note': draft.note,
        'amount_cents': draft.amountCents,
        'category': draft.category.name,
      }, where: 'id = ?', whereArgs: [plan.id]);
      await txn.update('occurrences', {'amount_cents': draft.amountCents},
          where: 'plan_id = ? AND paid_at IS NULL', whereArgs: [plan.id]);
    });
    await _persistWeb();
  }

  Future<DueItem?> _current(Transaction txn, int id) async {
    final rows = await txn.query('occurrences', where: 'id = ?', whereArgs: [id]);
    if (rows.isEmpty) return null;
    final plans = await txn.query('plans', where: 'id = ?', whereArgs: [rows.single['plan_id']]);
    if (plans.isEmpty) return null;
    return DueItem.fromMap(rows.single, PaymentPlan.fromMap(plans.single));
  }

  Future<void> _complete(Transaction txn, DueItem item, DateTime date) async {
    await txn.update('occurrences', {'paid_at': date.toIso8601String()},
      where: 'id = ? AND paid_at IS NULL', whereArgs: [item.id]);
    if (item.plan.kind.isRecurring) {
      final nextDue = addMonthsAnchored(item.plan.startDate, item.sequence, item.plan.anchorDay);
      await txn.insert('occurrences', {
        'plan_id': item.planId,
        'sequence': item.sequence + 1,
        'due_date': sqlDate(nextDue),
        'amount_cents': item.plan.amountCents,
        'paid_at': null,
      }, conflictAlgorithm: ConflictAlgorithm.ignore);
    }
  }

  Future<void> pay(DueItem occurrence) async {
    final db = await connection;
    await db.transaction((txn) async {
      final item = await _current(txn, occurrence.id);
      if (item == null || item.isPaid) return;
      await _complete(txn, item, DateTime.now());
    });
    await _persistWeb();
  }

  String _encodePayments(List<PartialPayment> entries) =>
      jsonEncode(entries.map((p) => p.toMap()).toList());

  Future<void> addPartialPayment(DueItem occurrence, int cents, {String note = ''}) async {
    if (cents <= 0 || note.length > 500) throw const FormatException('Ara ödeme bilgilerini kontrol edin.');
    final db = await connection;
    await db.transaction((txn) async {
      final item = await _current(txn, occurrence.id);
      if (item == null || item.isPaid ||
          item.remainingCents != occurrence.remainingCents ||
          _encodePayments(item.partialPayments) != _encodePayments(occurrence.partialPayments)) {
        throw StateError('Ödeme değişti. Güncel kaydı yeniden açın.');
      }
      if (cents > item.remainingCents) throw const FormatException('Ara ödeme kalan tutarı aşamaz.');
      if (item.partialPayments.length >= 10000) throw StateError('Ara ödeme sınırına ulaşıldı.');
      final now = DateTime.now();
      await txn.update('occurrences', {'partial_payments': _encodePayments([
        ...item.partialPayments, PartialPayment(cents, now, note.trim()),
      ])}, where: 'id = ?', whereArgs: [item.id]);
      if (cents == item.remainingCents) await _complete(txn, item, now);
    });
    await _persistWeb();
  }

  Future<void> removePartialPayment(DueItem occurrence, int index) async {
    final db = await connection;
    await db.transaction((txn) async {
      final item = await _current(txn, occurrence.id);
      if (item == null || item.isPaid ||
          _encodePayments(item.partialPayments) != _encodePayments(occurrence.partialPayments)) {
        throw StateError('Ödeme değişti veya tamamlandı.');
      }
      if (index < 0 || index >= item.partialPayments.length) throw StateError('Ara ödeme bulunamadı.');
      final entries = [...item.partialPayments]..removeAt(index);
      await txn.update('occurrences', {'partial_payments': _encodePayments(entries)},
        where: 'id = ?', whereArgs: [item.id]);
    });
    await _persistWeb();
  }

  Future<void> undo(DueItem occurrence) async {
    final db = await connection;
    await db.transaction((txn) async {
      // Undo must be a no-op for a missing/already unpaid occurrence. Otherwise
      // a stale tap could delete later unpaid recurring periods.
      final current = await _current(txn, occurrence.id);
      if (current == null || !current.isPaid) return;
      final laterPaid = Sqflite.firstIntValue(await txn.rawQuery(
        'SELECT COUNT(*) FROM occurrences WHERE plan_id = ? AND sequence > ? AND (paid_at IS NOT NULL OR partial_payments != \'[]\')',
        [current.planId, current.sequence],
      )) ?? 0;
      if (laterPaid > 0) throw StateError('Daha sonraki ödemeler kaydedildi. Önce son ödemeyi geri alın.');
      final entries = [...current.partialPayments];
      if (current.partialPaidCents == current.originalAmountCents && entries.isNotEmpty) {
        entries.removeLast();
      }
      await txn.update('occurrences', {'paid_at': null, 'partial_payments': _encodePayments(entries)},
        where: 'id = ? AND paid_at IS NOT NULL', whereArgs: [current.id]);
      if (occurrence.plan.kind.isRecurring) {
        await txn.delete('occurrences',
          where: 'plan_id = ? AND sequence > ? AND paid_at IS NULL',
          whereArgs: [occurrence.planId, occurrence.sequence],
        );
      }
    });
    await _persistWeb();
  }

  Future<void> updateDueDate(DueItem occurrence, DateTime dueDate) async {
    final db = await connection;
    await db.update('occurrences', {'due_date': sqlDate(dueDate)},
      where: 'id = ? AND paid_at IS NULL', whereArgs: [occurrence.id]);
    await _persistWeb();
  }

  Future<void> deletePlan(int id) async {
    final db = await connection;
    await db.delete('plans', where: 'id = ?', whereArgs: [id]);
    await _persistWeb();
  }

  Future<String> exportBackup() async {
    final db = await connection;
    return db.transaction((txn) async => const JsonEncoder.withIndent('  ').convert({
      'app': 'vadesi', 'version': 2,
      'exported_at': DateTime.now().toUtc().toIso8601String(),
      'plans': await txn.query('plans', orderBy: 'id'),
      'occurrences': await txn.query('occurrences', orderBy: 'id'),
    }));
  }

  Future<void> restoreBackup(String source) async {
    final backup = BackupCodec.decode(source);
    final db = await connection;
    await db.transaction((txn) async {
      await txn.delete('occurrences');
      await txn.delete('plans');
      for (final row in backup.plans) {
        await txn.insert('plans', row);
      }
      for (final row in backup.occurrences) {
        await txn.insert('occurrences', row);
      }
    });
    await _persistWeb();
  }

  Future<void> close() async {
    if (_opening != null) {
      try { await _opening; } catch (_) { /* Failed open has no handle. */ }
    }
    await _db?.close();
    _db = null;
    _opening = null;
  }
}
