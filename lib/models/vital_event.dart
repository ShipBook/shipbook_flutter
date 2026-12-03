import 'base_event.dart';
import 'base_log.dart';
import 'common_types.dart';

class VitalEvent extends BaseEvent {
  final String name;
  final num value;
  final int? slow;
  final int? frozen;

  VitalEvent(this.name, this.value, [this.slow, this.frozen, Json? json]) : super(LogType.vitalEvent, json);

  factory VitalEvent.fromJson(Json json) {
    return VitalEvent(json['name'], json['value'], json['slow'], json['frozen'], json);
  }

  @override
  Map<String, dynamic> toJson() {
    final json = super.toJson();
    json['name'] = name;
    json['value'] = value;
    if (slow != null) json['slow'] = slow;
    if (frozen != null) json['frozen'] = frozen;
    return json;
  }
}
