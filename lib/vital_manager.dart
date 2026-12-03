import 'dart:ui';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import 'inner_log.dart';
import 'log_manager.dart';
import 'models/vital_event.dart';

class VitalManager with WidgetsBindingObserver {
  static final VitalManager _instance = VitalManager._internal();
  factory VitalManager() => _instance;
  VitalManager._internal();

  static const _frozenMicros = 700 * 1000;
  static const _defaultRefreshRate = 60.0;

  bool _counting = false;
  double _slowMicros = 1000000 / _defaultRefreshRate;
  int _frames = 0;
  int _slow = 0;
  int _frozen = 0;

  // Flutter measures frames only while a timings callback is registered, so a device that is not chosen pays nothing.
  void countFrames(bool chosen) {
    if (chosen == _counting) return;
    _counting = chosen;
    try {
      if (!chosen) {
        SchedulerBinding.instance.removeTimingsCallback(_count);
        WidgetsBinding.instance.removeObserver(this);
        _frames = _slow = _frozen = 0;
        return;
      }

      _readFrameTime();
      WidgetsBinding.instance.addObserver(this);
      SchedulerBinding.instance.addTimingsCallback(_count);
    } catch (e) {
      // In debug builds the scheduler asserts that the app did not set PlatformDispatcher.onReportTimings itself.
      InnerLog().e('frames are not counted: $e');
    }
  }

  void pushFrames() {
    if (_frames == 0) return;
    final event = VitalEvent('frames', _frames, _slow, _frozen);
    _frames = _slow = _frozen = 0;
    LogManager().push(event);
  }

  void _count(List<FrameTiming> timings) {
    for (final timing in timings) {
      final micros = timing.timestampInMicroseconds(FramePhase.rasterFinish) - timing.timestampInMicroseconds(FramePhase.vsyncStart);
      if (micros > _slowMicros) _slow++;
      if (micros > _frozenMicros) _frozen++;
    }
    _frames += timings.length;
  }

  void _readFrameTime() {
    var refreshRate = 0.0;
    try {
      refreshRate = WidgetsBinding.instance.platformDispatcher.views.firstOrNull?.display.refreshRate ?? 0;
    } catch (_) {
      // FlutterView.display throws until the engine has sent the display the view is on.
    }
    // The engine reports 0 for a refresh rate it does not know.
    _slowMicros = 1000000 / (refreshRate > 0 ? refreshRate : _defaultRefreshRate);
  }

  // A change of the display, such as its refresh rate, arrives as a change of metrics.
  @override
  void didChangeMetrics() => _readFrameTime();

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // An inactive app is still on screen and drawing; hidden, paused and detached are the app out of sight.
    if (state == AppLifecycleState.resumed || state == AppLifecycleState.inactive) return;
    pushFrames();
  }
}
