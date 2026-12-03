import 'common_types.dart';

import 'app_event.dart';
import 'exception.dart';
import 'message.dart';
import 'screen_event.dart';
import 'vital_event.dart';

enum LogType {
  message, 
  exception,
  appEvent,
  screenEvent,
  vitalEvent
}

class BaseLog {
  static int count = 0;
  late DateTime time;
  late int orderId;
  late LogType type;

  BaseLog(this.type, [Json? json]) {
    if (json != null) {
      time = DateTime.parse(json['time']);
      orderId = json['orderId'];
    } else {
      time = DateTime.now();
      orderId = ++BaseLog.count;
    }
  }

  Json toJson() {
    return {
      'time': time.toUtc().toIso8601String(),
      'orderId': orderId,
      'type': type.name,
    };
  }

  factory BaseLog.fromJson(Json json) {
    switch (json['type']) {
      case 'message':
        return Message.fromJson(json);
      case 'exception':
        return SBException.fromJson(json);
      case 'screenEvent':
        return ScreenEvent.fromJson(json);
      case 'appEvent':
        return AppEvent.fromJson(json);
      case 'vitalEvent':
        return VitalEvent.fromJson(json);
      default:
        throw Exception('Unknown log type');
    }
  }
}