import 'dart:async';
import 'dart:convert';
import 'dart:math' show max;

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/incident.dart';
import '../models/sensor_data.dart';
import '../models/mortality_record.dart';
import '../models/management_logs.dart';
import '../models/water_quality.dart';
import 'firebase_service.dart';
import 'i18n.dart';
import 'offline_cache_service.dart';
import 'sync_service.dart';

/// A saved fish death used by Management and Reports.
class MortLog {
  final int n;
  final String cause;
  final int t;

  /// Snapshot of the readings when logged, e.g. "DO 2.57 mg/L · pH 7.99 · 29.8 °C".
  final String snap;

  const MortLog(
      {required this.n, required this.cause, required this.t, this.snap = ''});
}

/// Holds the latest hardware readings, incident history, and farm records.
class AppStore extends ChangeNotifier {
  AppStore({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  static const verificationPeriod = ManagementLogs.verificationPeriod;
  final DateTime Function() _clock;
  int get nowMs => _clock().millisecondsSinceEpoch;

  static const _prefsKey = 'aqua_store_live_v1';
  static const _languageKey = 'aqua_language';

  // ─── Live readings ──────────────────────────────────────────────
  double ph = 7.99;
  double temp = 29.8;
  double doxy = 6.4;
  double? _ammoniaNh3;
  SensorData get currentReading => SensorData(
        ph: ph,
        temperature: temp,
        dissolvedOxygen: doxy,
        ammoniaNh3: _ammoniaNh3,
        timestamp: _lastTimestamp,
      );

  // ─── Owner / incident data ──────────────────────────────────────
  final List<Incident> incidents = [];
  final List<HarvestRecord> harvest = [];
  final List<MortLog> mortality = [];
  Stocking stock = const Stocking(n: 0, area: 0, date: '');

  ManagementLogs _management = ManagementLogs();
  StreamSubscription<ManagementLogs>? _managementSubscription;
  StreamSubscription<List<MortalityRecord>>? _mortalitySubscription;
  StreamSubscription<Stocking?>? _stockingSubscription;
  Future<void> _managementWrites = Future.value();
  bool _disposed = false;
  bool managementSyncFailed = false;
  Timer? _readingExpiry;
  StreamSubscription<SensorData?>? _liveReadings;
  SyncService? _telemetry;
  int _lastTimestamp = 0;
  bool _readingFresh = false;
  bool get hasCurrentReading => _readingFresh;

  // ─── Lifecycle ──────────────────────────────────────────────────
  Future<void> init() async {
    await _load();
    final prefs = await SharedPreferences.getInstance();
    final selectedLanguage = prefs.getString(_languageKey);
    if (selectedLanguage == 'en' || selectedLanguage == 'tl') {
      appLang = selectedLanguage!;
    }
    _management = ManagementLogs(
        incidents: incidents, lastReadingAt: _management.lastReadingAt);
    final cached = await OfflineCacheService.mortality('pond1');
    if (cached.isNotEmpty) replaceMortalityRecords('pond1', cached);
  }

  /// Starts after the live app has opened its Firebase session.
  void connectLive({Stream<SensorData?>? readings}) {
    if (_liveReadings != null || _telemetry != null) return;
    if (readings == null) {
      final firebase = FirebaseService();
      _stockingSubscription = firebase.stockingStream('pond1').listen((value) {
        if (value == null) return;
        stock = value;
        _save();
        notifyListeners();
      }, onError: (Object _) {});
      _managementSubscription =
          firebase.managementLogsStream('pond1').listen((state) {
        if (state.lastReadingAt < _management.lastReadingAt) return;
        // Keep pre-upgrade phone logs until the first transaction imports them.
        if (state.lastReadingAt == 0 &&
            state.incidents.isEmpty &&
            incidents.isNotEmpty) return;
        _replaceIncidents(state);
        managementSyncFailed = false;
        _save();
        notifyListeners();
      }, onError: (Object _) {
        managementSyncFailed = true;
        notifyListeners();
      });
      _mortalitySubscription = firebase.mortalityStream('pond1').listen(
            (records) => replaceMortalityRecords('pond1', records),
            onError: (Object _) {},
          );
      _telemetry = SyncService.instance;
      _telemetry!.receivedReading.addListener(_receiveTelemetry);
      _receiveTelemetry();
    } else {
      _liveReadings = readings.listen(_onLiveReading, onError: (Object _) {});
    }
  }

  void _receiveTelemetry() => _onLiveReading(_telemetry?.receivedReading.value);

  void _onLiveReading(SensorData? reading) {
    if (reading == null) return;
    final now = _telemetry?.serverNow ?? _clock();
    final maxAge = SyncService.deviceStaleAfter;
    final age = now.difference(reading.dateTime);
    if (reading.timestamp <= _lastTimestamp ||
        age > maxAge ||
        age < const Duration(minutes: -5)) {
      return;
    }

    if (_lastTimestamp > 0 &&
        reading.timestamp - _lastTimestamp >
            ManagementLogs.maxVerificationGap.inMilliseconds) {
      _resetVerification();
    }
    _lastTimestamp = reading.timestamp;
    _readingFresh = true;
    _readingExpiry?.cancel();
    _readingExpiry =
        Timer(age.isNegative ? maxAge : maxAge - age, _expireReading);
    ph = reading.ph;
    temp = reading.temperature;
    doxy = reading.dissolvedOxygen;
    _ammoniaNh3 = reading.ammoniaNh3;
    _replaceIncidents(_management.receive(reading));
    _save();
    notifyListeners();
    if (_managementSubscription != null) {
      final initial = [for (final i in incidents) Incident.fromMap(i.toMap())];
      _managementWrites = _managementWrites.then((_) async {
        if (_disposed) return;
        try {
          await FirebaseService().recordManagementReading('pond1', reading,
              initialIncidents: initial);
          if (_disposed) return;
          managementSyncFailed = false;
        } catch (_) {
          if (_disposed) return;
          managementSyncFailed = true;
        }
        notifyListeners();
      });
    }
  }

  void _expireReading() {
    if (!_readingFresh) return;
    _readingFresh = false;
    _resetVerification();
    notifyListeners();
  }

  void stopReadings() {
    _telemetry?.receivedReading.removeListener(_receiveTelemetry);
    _telemetry = null;
    _readingExpiry?.cancel();
    unawaited(_managementSubscription?.cancel());
    unawaited(_mortalitySubscription?.cancel());
    unawaited(_stockingSubscription?.cancel());
    _managementSubscription = null;
    _mortalitySubscription = null;
    _stockingSubscription = null;
    final subscription = _liveReadings;
    _liveReadings = null;
    unawaited(subscription?.cancel().catchError((Object _) {}));
  }

  @override
  void dispose() {
    _disposed = true;
    _telemetry?.receivedReading.removeListener(_receiveTelemetry);
    _managementSubscription?.cancel();
    _mortalitySubscription?.cancel();
    _stockingSubscription?.cancel();
    _readingExpiry?.cancel();
    _liveReadings?.cancel();
    super.dispose();
  }

  // ─── Language ───────────────────────────────────────────────────
  String get lang => appLang;
  set lang(String v) {
    final selected = v == 'en' ? 'en' : 'tl';
    appLang = selected;
    unawaited(SharedPreferences.getInstance()
        .then((prefs) => prefs.setString(_languageKey, selected))
        .catchError((Object _) => false));
    _save();
    notifyListeners();
  }

  /// Convenience passthrough so widgets can write `store.tr('A','B')`.
  String tr(String en, String tl) => L(en, tl);

  // ─── Readings helpers ───────────────────────────────────────────
  double reading(String p) => switch (p) { 'ph' => ph, 't' => temp, _ => doxy };

  WaterParam _wp(String p) => switch (p) {
        'ph' => WaterParam.ph,
        't' => WaterParam.temperature,
        _ => WaterParam.dissolvedOxygen,
      };

  /// 'ok' | 'warn' | 'crit' for a parameter's current reading.
  String level(String p) {
    final lv = ParamReading.classify(_wp(p), reading(p)).level;
    return switch (lv) { 'safe' => 'ok', 'warning' => 'warn', _ => 'crit' };
  }

  bool get allSafe =>
      hasCurrentReading &&
      openIncidents.isEmpty &&
      level('ph') == 'ok' &&
      level('t') == 'ok' &&
      level('o') == 'ok';

  List<Incident> get openIncidents => incidents.where((i) => i.isOpen).toList();

  int? get _stockedAt => DateTime.tryParse(stock.date)?.millisecondsSinceEpoch;

  int get cycleDeaths {
    final start = _stockedAt;
    return mortality
        .where((log) => log.n > 0 && (start == null || log.t >= start))
        .fold(0, (total, log) => total + log.n);
  }

  Iterable<HarvestRecord> get cycleHarvest {
    final start = _stockedAt;
    return harvest.where((record) => start == null || record.t >= start);
  }

  int get aliveCount => max(
      0,
      stock.n -
          cycleDeaths -
          cycleHarvest.fold<int>(0, (total, h) => total + h.n));

  void _replaceIncidents(ManagementLogs state) {
    final existing = {for (final i in incidents) i.id: i};
    final updated = <Incident>[];
    for (final record in state.incidents) {
      final previous = existing[record.id];
      if (previous == null) {
        updated.add(record);
      } else {
        previous.updateFrom(record);
        updated.add(previous);
      }
    }
    incidents
      ..clear()
      ..addAll(updated);
    _management =
        ManagementLogs(incidents: updated, lastReadingAt: state.lastReadingAt);
  }

  void _resetVerification() {
    var changed = false;
    for (final i in incidents.where((i) => i.isVerifying)) {
      i.safeSince = null;
      changed = true;
    }
    if (changed) _save();
  }

  /// Management and reports consume the same saved mortality records.
  void replaceMortalityRecords(String pondId, List<MortalityRecord> records) {
    if (pondId != 'pond1') return;
    mortality
      ..clear()
      ..addAll(
          records.where((record) => record.count > 0).map((record) => MortLog(
                n: record.count,
                cause: record.analysis?.findings
                        .map((f) => f.factor.english)
                        .join(' · ') ??
                    record.possibleCause,
                t: (record.eventAt ?? record.when).millisecondsSinceEpoch,
              )));
    _save();
    notifyListeners();
  }

  // ─── Owner actions ──────────────────────────────────────────────
  Future<void> saveStocking(Stocking value, {FirebaseService? firebase}) async {
    if (!value.isValid) throw ArgumentError('Invalid stocking information.');
    await (firebase ?? FirebaseService()).saveStocking('pond1', value);
    if (_disposed) return;
    if (_stockingSubscription == null) stock = value;
    await _save();
    if (!_disposed) notifyListeners();
  }

  void addHarvest(HarvestRecord h) {
    harvest.insert(0, h);
    _save();
    notifyListeners();
  }

  void removeHarvest(int id) {
    harvest.removeWhere((h) => h.id == id);
    _save();
    notifyListeners();
  }

  // ─── Persistence ────────────────────────────────────────────────
  Future<void> _save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final data = {
        'lang': appLang,
        'inc': incidents.map((i) => i.toMap()).toList(),
        'management_last_reading_at': _management.lastReadingAt,
        'harv': harvest.map((h) => h.toMap()).toList(),
        'stock': stock.toMap(),
      };
      await prefs.setString(_prefsKey, jsonEncode(data));
    } catch (_) {/* best-effort */}
  }

  Future<void> _load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_prefsKey);
      if (raw == null) return;
      final m = jsonDecode(raw) as Map<String, dynamic>;
      _loadFarmDetails(m);
      incidents
        ..clear()
        ..addAll(
            ((m['inc'] as List?) ?? []).map((e) => Incident.fromMap(e as Map)));
      for (final incident in openIncidents) {
        incident.safeSince = null;
      }
      _management = ManagementLogs(
          incidents: incidents,
          lastReadingAt:
              (m['management_last_reading_at'] as num?)?.toInt() ?? 0);
    } catch (_) {/* best-effort */}
  }

  void _loadFarmDetails(Map<String, dynamic> data) {
    appLang = (data['lang'] as String?) == 'en' ? 'en' : 'tl';
    harvest
      ..clear()
      ..addAll(((data['harv'] as List?) ?? [])
          .map((entry) => HarvestRecord.fromMap(entry as Map)));
    if (data['stock'] case final Map saved) {
      final value = Stocking.tryFromMap(saved);
      if (value != null) stock = value;
    }
  }
}
