import 'dart:async';

import 'package:fish_farm_app/models/sensor_data.dart';
import 'package:fish_farm_app/services/app_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('the live snapshot retains measured ammonia for mortality analysis',
      () async {
    final now = DateTime(2026, 11, 19, 9);
    final readings = StreamController<SensorData?>(sync: true);
    addTearDown(readings.close);
    final store = AppStore(clock: () => now);
    addTearDown(store.dispose);
    await store.init();
    store.connectLive(readings: readings.stream);
    readings.add(SensorData(
        ph: 7,
        temperature: 28,
        dissolvedOxygen: 6,
        ammoniaNh3: .12,
        timestamp: now.millisecondsSinceEpoch));
    expect(store.currentReading.ammoniaNh3, .12);
  });

  test('live recovery restarts after a relapse and resolves at ten minutes',
      () async {
    var now = DateTime(2026, 11, 16, 9);
    final readings = StreamController<SensorData?>(sync: true);
    addTearDown(readings.close);
    final store = AppStore(clock: () => now);
    addTearDown(store.dispose);
    await store.init();
    store.connectLive(readings: readings.stream);

    void sample(double ph, {int seconds = 1}) {
      now = now.add(Duration(seconds: seconds));
      readings.add(SensorData(
        ph: ph,
        temperature: 29,
        dissolvedOxygen: 6,
        timestamp: now.millisecondsSinceEpoch,
      ));
    }

    void remainSafeForNineMinutesAnd59Seconds() {
      for (var i = 0; i < 9; i++) {
        sample(7.99, seconds: 60);
      }
      sample(7.99, seconds: 59);
    }

    sample(9.2);
    final incident = store.openIncidents.single;
    expect(store.currentReading.ph, 9.2);
    expect(incident.isVerifying, isFalse);

    sample(7.99);
    expect(incident.isVerifying, isTrue);
    expect(store.allSafe, isFalse);

    remainSafeForNineMinutesAnd59Seconds();
    expect(incident.isOpen, isTrue);
    sample(9.2);
    expect(incident.safeSince, isNull);

    sample(7.99);
    remainSafeForNineMinutesAnd59Seconds();
    expect(incident.isOpen, isTrue);
    sample(7.99);
    expect(incident.st, 'resolved');
    expect(incident.closedAt! - incident.safeSince!, 600000);
    expect(store.allSafe, isTrue);
  });

  test('a live incident stays unsafe when its response window ends', () async {
    var now = DateTime(2026, 11, 16, 9);
    final readings = StreamController<SensorData?>(sync: true);
    addTearDown(readings.close);
    final store = AppStore(clock: () => now);
    addTearDown(store.dispose);
    await store.init();
    store.connectLive(readings: readings.stream);

    void sample() => readings.add(SensorData(
          ph: 7.9,
          temperature: 29,
          dissolvedOxygen: 1.2,
          timestamp: now.millisecondsSinceEpoch,
        ));

    sample();
    final incident = store.openIncidents.single;
    now = now.add(const Duration(hours: 3));
    sample();
    expect(incident.st, 'unresolved');
    expect(store.openIncidents, isEmpty);
    expect(store.allSafe, isFalse);
    now = now.add(const Duration(seconds: 2));
    sample();
    expect(store.openIncidents, isEmpty);
  });

  test('live verification restarts after a missing-reading gap', () async {
    var now = DateTime(2026, 11, 16, 9);
    final readings = StreamController<SensorData?>(sync: true);
    addTearDown(readings.close);
    final store = AppStore(clock: () => now);
    addTearDown(store.dispose);
    await store.init();
    store.connectLive(readings: readings.stream);

    void sample(double ph, {int seconds = 0}) {
      now = now.add(Duration(seconds: seconds));
      readings.add(SensorData(
        ph: ph,
        temperature: 29,
        dissolvedOxygen: 6,
        timestamp: now.millisecondsSinceEpoch,
      ));
    }

    sample(9.2);
    final incident = store.openIncidents.single;
    sample(7.9, seconds: 1);
    final beforeGap = incident.safeSince;
    sample(7.9, seconds: 120);
    expect(incident.safeSince, isNot(beforeGap));

    for (var i = 0; i < 19; i++) {
      sample(7.9, seconds: 30);
    }
    sample(7.9, seconds: 29);
    expect(incident.isVerifying, isTrue);
    expect(store.allSafe, isFalse);
    sample(7.9, seconds: 1);
    expect(incident.st, 'resolved');
    expect(store.allSafe, isTrue);
  });
}
