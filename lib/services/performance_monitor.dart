import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

/// Pengamat navigasi untuk menangkap titik awal t_start saat push rute dipicu.
class PerfNavigatorObserver extends NavigatorObserver {
  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    super.didPush(route, previousRoute);
    PerformanceMonitor.markNavigationPush();
  }
}

/// Layanan telemetri kinerja terkalibrasi (mode --profile / --debug)
/// sesuai rancangan Subbab 4.3.5 dan definisi operasional Subbab 3.5.2.
class PerformanceMonitor {
  static Stopwatch? _pendingNavClock;
  static int _sessionCounter = 0;

  /// Dipanggil saat Navigator.push / pushNamed berlangsung untuk merekam t_start.
  static void markNavigationPush() {
    if (kReleaseMode) return;
    _pendingNavClock = Stopwatch()..start();
  }

  /// Memulai sesi pengukuran pada initState() komponen viewer.
  static PerformanceSession startViewerSession({
    required String format,
    required String label,
  }) {
    _sessionCounter += 1;
    final pending = _pendingNavClock;
    _pendingNavClock = null;

    final Stopwatch clock;
    if (pending != null && pending.elapsedMilliseconds < 500) {
      clock = pending;
    } else {
      clock = Stopwatch()..start();
    }

    final refreshHz = _detectRefreshRateHz();
    return PerformanceSession._(
      id: _sessionCounter,
      format: format,
      label: label,
      clock: clock,
      refreshHz: refreshHz,
    );
  }

  static double _detectRefreshRateHz() {
    try {
      final displays = WidgetsBinding.instance.platformDispatcher.displays;
      if (displays.isNotEmpty && displays.first.refreshRate > 0) {
        return displays.first.refreshRate;
      }
    } catch (_) {}
    return 60.0;
  }
}

/// Sesi pengukuran satu kunjungan layar viewer.
class PerformanceSession {
  final int id;
  final String format;
  final String label;
  final Stopwatch _clock;
  final double refreshHz;
  final double budgetMs;

  String source = 'unknown';
  int? _tInitialMs;
  int? _signalMs;
  int? _tTtmpMs;
  bool _disposed = false;

  // Jendela stabilitas frame (R_jank) 30 detik pasca-t_meaningful
  bool _jankWindowActive = false;
  Timer? _jankTimer;
  int _totalFrames = 0;
  int _overBudgetFrames = 0;
  double _maxBuildMs = 0.0;
  double _maxRasterMs = 0.0;

  PerformanceSession._({
    required this.id,
    required this.format,
    required this.label,
    required Stopwatch clock,
    required this.refreshHz,
  })  : _clock = clock,
        budgetMs = 1000.0 / refreshHz;

  void markSource(String value) {
    source = value;
  }

  /// Mencatat t_frame1 (Initial Render Time) pada post-frame pertama Scaffold viewer.
  void markInitialFrame() {
    if (_disposed || _tInitialMs != null || kReleaseMode) return;
    _tInitialMs = _clock.elapsedMilliseconds;
    debugPrint(
      '[PERF_INIT] session=$id format=$format title="${_sanitize(label)}" '
      't_initial_ms=$_tInitialMs',
    );
  }

  /// Mencatat kandidat sinyal kesiapan sebelum post-frame flush (untuk kalibrasi).
  void markSignalCandidate() {
    if (_disposed || _signalMs != null || kReleaseMode) return;
    _signalMs = _clock.elapsedMilliseconds;
  }

  /// Mencatat t_meaningful (TTMP operasional) dan memulai jendela R_jank 30 detik.
  void markMeaningfulPaint({String detail = ''}) {
    if (_disposed || _tTtmpMs != null || kReleaseMode) return;
    _tTtmpMs = _clock.elapsedMilliseconds;
    final sig = _signalMs ?? _tTtmpMs!;
    debugPrint(
      '[PERF_READY] session=$id format=$format title="${_sanitize(label)}" '
      'source=$source t_initial_ms=${_tInitialMs ?? -1} '
      'signal_ms=$sig t_ttmp_ms=$_tTtmpMs '
      'refresh_hz=${refreshHz.toStringAsFixed(1)} '
      '${detail.isNotEmpty ? 'detail="$detail"' : ''}',
    );
    _startJankWindow();
  }

  void _startJankWindow() {
    if (_disposed || _jankWindowActive) return;
    _jankWindowActive = true;
    _totalFrames = 0;
    _overBudgetFrames = 0;
    _maxBuildMs = 0.0;
    _maxRasterMs = 0.0;
    SchedulerBinding.instance.addTimingsCallback(_onFrameTimings);
    _jankTimer = Timer(const Duration(seconds: 30), () {
      _finishJankWindow(tag: 'PERF_JANK_30S');
    });
  }

  void _onFrameTimings(List<FrameTiming> timings) {
    if (_disposed || !_jankWindowActive) return;
    for (final timing in timings) {
      final buildMs = timing.buildDuration.inMicroseconds / 1000.0;
      final rasterMs = timing.rasterDuration.inMicroseconds / 1000.0;
      _totalFrames += 1;
      if (buildMs > _maxBuildMs) _maxBuildMs = buildMs;
      if (rasterMs > _maxRasterMs) _maxRasterMs = rasterMs;
      if (buildMs > budgetMs || rasterMs > budgetMs) {
        _overBudgetFrames += 1;
      }
    }
  }

  void _finishJankWindow({required String tag}) {
    if (!_jankWindowActive) return;
    _jankWindowActive = false;
    _jankTimer?.cancel();
    _jankTimer = null;
    try {
      SchedulerBinding.instance.removeTimingsCallback(_onFrameTimings);
    } catch (_) {}

    if (_totalFrames > 0 && !kReleaseMode) {
      final rJankPct = (_overBudgetFrames / _totalFrames) * 100.0;
      debugPrint(
        '[$tag] session=$id format=$format total_frames=$_totalFrames '
        'over_budget=$_overBudgetFrames r_jank_pct=${rJankPct.toStringAsFixed(2)} '
        'budget_ms=${budgetMs.toStringAsFixed(2)} '
        'max_build_ms=${_maxBuildMs.toStringAsFixed(2)} '
        'max_raster_ms=${_maxRasterMs.toStringAsFixed(2)}',
      );
    }
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _finishJankWindow(tag: 'PERF_JANK_EARLY');
    _clock.stop();
  }

  static String _sanitize(String s) =>
      s.replaceAll('"', "'").replaceAll('\n', ' ').trim();
}
