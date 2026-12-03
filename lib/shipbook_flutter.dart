library shipbook_flutter;

import 'log_manager.dart';
import 'networking/connection_client.dart';

import 'models/screen_event.dart';
import 'models/message.dart';
import 'models/appenders/base_appender.dart';
import 'models/common_types.dart';
import 'storage.dart';
import 'vital_manager.dart';

import 'networking/session_manager.dart';

import 'inner_log.dart';
import 'log.dart';

class Shipbook {
  static Future<String?>? _sessionUrl;

  static Future<String?> start(String appId, String appKey) {
    final sessionManager = SessionManager();
    final sessionUrl = _sessionUrl;
    if (sessionUrl != null && appId == sessionManager.appId && appKey == sessionManager.appKey) return sessionUrl;

    sessionManager.appId = appId;
    sessionManager.appKey = appKey;
    return _sessionUrl = Storage().initialized.then((_) => sessionManager.login(appId, appKey));
  }

  static void enableInnerLog(bool enable) {
    InnerLog().enabled = enable;
  }

  static void setConnectionUrl(String url) {
    ConnectionClient.BASE_URL = url;
  }

  static void registerUser(String userId, {String? userName, String? fullName, String? email, String? phoneNumber, Json? additionalInfo}) {
    SessionManager().registerUser(userId, userName: userName, fullName: fullName, email: email, phoneNumber: phoneNumber, additionalInfo: additionalInfo);
  }

  static void logout() {
    SessionManager().logout();
  }

  static Log getLogger(String tag) {
    return Log(tag);
  }

  static void flush() {
    LogManager().flush();
  }

  static void screen(String name) {
    VitalManager().pushFrames();
    final event = ScreenEvent(name);
    LogManager().push(event);
  }

  static String? getUUID() {
    return SessionManager().getUUID();
  }

  /// Headers to attach to requests toward your own backend so its Shipbook sessions
  /// link back to this app session (empty until login completes).
  static Map<String, String> getSessionHeaders() {
    return SessionManager().getSessionHeaders();
  }

  static void setStackOffset(int offset) {
    Message.stackOffset = offset;
  }

  static void registerAppender(String type, AppenderCreator creator) {
    BaseAppender.register(type, creator);
  }
}