import 'dart:async';

import 'package:fish_farm_app/app_theme.dart';
import 'package:fish_farm_app/models/mortality_record.dart';
import 'package:fish_farm_app/models/mortality_analysis.dart';
import 'package:fish_farm_app/screens/mortality_screen.dart';
import 'package:fish_farm_app/services/app_store.dart';
import 'package:fish_farm_app/services/firebase_service.dart';
import 'package:fish_farm_app/services/i18n.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MortalityService extends FirebaseService {
  _MortalityService({List<MortalityRecord> saved = const []})
      : records = {for (final record in saved) record.id: record};

  final Map<String, MortalityRecord> records;
  final _changes =
      StreamController<List<MortalityRecord>>.broadcast(sync: true);
  List<MortalityReading> Function(DateTime) readings = (_) => const [];

  Future<void> close() => _changes.close();

  @override
  Stream<List<MortalityRecord>> mortalityStream(String pondId) =>
      Stream.multi((stream) {
        stream.addSync(records.values.toList());
        final subscription = _changes.stream.listen(stream.addSync);
        stream.onCancel = subscription.cancel;
      });

  @override
  Future<List<MortalityReading>> getMortalityReadings(String pondId,
          {required DateTime eventAt}) async =>
      readings(eventAt);

  @override
  String newMortalityId(String pondId) => 'new-record';

  @override
  Future<void> addMortalityRecord(MortalityRecord record) async {
    records[record.id] = record;
    _changes.add(records.values.toList());
  }

  @override
  Future<void> updateMortalityCount({
    required String pondId,
    required String recordId,
    required int count,
    String? notes,
  }) async {
    final saved = records[recordId]!;
    await addMortalityRecord(MortalityRecord.fromMap(recordId, {
      ...saved.toMap(),
      'count': count,
      if (notes != null) 'notes': notes,
    }));
  }

  @override
  Future<void> deleteMortalityRecord({
    required String pondId,
    required String recordId,
  }) async {
    records.remove(recordId);
    _changes.add(records.values.toList());
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({'aqua_language': 'en'});
    await initializeDateFormatting();
  });

  testWidgets(
      'a saved missing-reading snapshot stays frozen when newer readings arrive',
      (tester) async {
    final reportedAt = DateTime.now();
    final analysis =
        MortalityAnalysis.evaluate([], eventAt: reportedAt, species: 'Tilapia');
    final record = MortalityRecord(
        id: 'missing-evidence',
        date: reportedAt.toIso8601String(),
        pondId: 'pond1',
        species: 'Tilapia',
        count: 2,
        possibleCause: '',
        timestamp: reportedAt.millisecondsSinceEpoch,
        analysis: analysis);
    final service = _MortalityService(saved: [record]);
    service.readings = (eventAt) => [
          MortalityReading(
            timestamp: eventAt.millisecondsSinceEpoch,
            ph: 10.5,
            temperature: 29,
            dissolvedOxygen: 6,
          ),
        ];
    addTearDown(service.close);
    final store = AppStore();
    addTearDown(store.dispose);
    addTearDown(() => appLang = 'tl');
    await store.init();
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: store,
        child: MaterialApp(
            theme: AppTheme.lightTheme,
            home: MortalityScreen(firebase: service))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('2 fish · Pond 1'));
    await tester.pumpAndSettle();
    expect(find.text('Insufficient Data to Determine Suspected Cause'),
        findsWidgets);
    expect(
        find.text(
            'No usable reading was found within 30 minutes of the recorded event.'),
        findsOneWidget);
    expect(find.textContaining('10.50'), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
      'mortality form saves remarks, preserves evidence on edit, and confirms deletion',
      (tester) async {
    tester.view.physicalSize = const Size(430, 1100);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final service = _MortalityService();
    service.readings = (eventAt) => [
          MortalityReading(
            timestamp: eventAt.millisecondsSinceEpoch,
            ph: 7.9,
            temperature: 29,
            dissolvedOxygen: 1.2,
          ),
        ];
    addTearDown(service.close);
    final store = AppStore();
    addTearDown(store.dispose);
    addTearDown(() => appLang = 'tl');
    await store.init();
    final subscription = service
        .mortalityStream('pond1')
        .listen((records) => store.replaceMortalityRecords('pond1', records));
    addTearDown(subscription.cancel);
    await tester.pumpWidget(ChangeNotifierProvider.value(
        value: store,
        child: MaterialApp(
            theme: AppTheme.lightTheme,
            home: MortalityScreen(firebase: service))));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Log'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '3');
    await tester.enterText(
        find.byType(TextField).at(1), 'Fish gasping at surface');
    await tester.tap(find.text('Save Record'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('mortality-details')), findsOneWidget);
    expect(find.text('3 fish died'), findsOneWidget);
    expect(find.text('HOW WAS THIS CAUSE FOUND?'), findsOneWidget);
    expect(find.byIcon(Icons.check_rounded), findsWidgets);
    expect(find.text('Fish gasping at surface'), findsWidgets);
    final original = service.records.values.single;
    final saved = original.toMap();
    expect(original.count, 3);
    expect(original.analysis!.reading!.dissolvedOxygen, 1.2);
    expect(store.mortality.single.n, 3);
    store.lang = 'tl';
    await tester.pumpAndSettle();
    expect(find.text('PAANO NATUKOY ANG SANHI?'), findsOneWidget);
    expect(find.text('Fish gasping at surface'), findsWidgets);
    store.lang = 'en';
    await tester.pumpAndSettle();
    Navigator.of(
            tester.element(find.byKey(const ValueKey('mortality-details'))))
        .pop();
    await tester.pumpAndSettle();
    service.readings = (_) => const [];
    await tester.tap(find.byTooltip('Edit record'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), '5');
    await tester.enterText(find.byType(TextField).at(1), 'Aerator checked');
    await tester.tap(find.text('Update'));
    await tester.pumpAndSettle();
    final edited = service.records.values.single.toMap();
    expect(edited['count'], 5);
    expect(edited['notes'], 'Aerator checked');
    expect(edited['date'], saved['date']);
    expect(edited['timestamp'], saved['timestamp']);
    expect(edited['water_analysis'], saved['water_analysis']);
    expect(store.mortality.single.n, 5);
    await tester.tap(find.byTooltip('Delete record'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(store.mortality.single.n, 5);
    await tester.tap(find.byTooltip('Delete record'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(service.records, isEmpty);
    expect(store.mortality, isEmpty);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
