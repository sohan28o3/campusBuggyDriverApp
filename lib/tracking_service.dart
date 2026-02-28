import 'dart:async';
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:flutter_background_service_android/flutter_background_service_android.dart';

import 'package:geolocator/geolocator.dart';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_database/firebase_database.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'firebase_options.dart';

// Works in debug + release
void logx(String msg) => debugPrint("[BG] $msg");

Future<void> initializeService() async {
  final service = FlutterBackgroundService();

  await service.configure(
    androidConfiguration: AndroidConfiguration(
      onStart: onStart,
      isForegroundMode: true,
      autoStart: false,
      foregroundServiceNotificationId: 999,
      initialNotificationTitle: "Buggy Tracking",
      initialNotificationContent: "Waiting…",
    ),
    iosConfiguration: IosConfiguration(
      onForeground: onStart,
    ),
  );
}

@pragma('vm:entry-point')
void onStart(ServiceInstance service) async {
  WidgetsFlutterBinding.ensureInitialized();
  DartPluginRegistrant.ensureInitialized();

  logx("onStart() entered. isAndroid=${service is AndroidServiceInstance}");

  // Firebase init + auth in background isolate
  try {
    if (Firebase.apps.isEmpty) {
      await Firebase.initializeApp(
        options: DefaultFirebaseOptions.currentPlatform,
      );
      logx("Firebase.initializeApp OK");
    }

    final cred = await FirebaseAuth.instance.signInAnonymously();
    logx("Auth OK uid=${cred.user?.uid}");

    final opts = Firebase.app().options;
    logx("Firebase projectId=${opts.projectId} dbURL=${opts.databaseURL}");
  } catch (e) {
    logx("Firebase/Auth init FAILED: $e");
    return;
  }

  final DatabaseReference dbRoot = FirebaseDatabase.instance.ref();

  StreamSubscription<Position>? sub;
  Timer? heartbeatTimer;

  String? activeBuggyId;

  Future<String> allocateBuggyNumberedId() async {
    final counterRef = dbRoot.child("meta/buggyCounter");
    final result = await counterRef.runTransaction((current) {
      final currentVal = (current as int?) ?? 0;
      return Transaction.success(currentVal + 1);
    });

    final nextVal = result.snapshot.value;
    if (nextVal is! int) return "buggy1";
    return "buggy$nextVal";
  }

  Future<void> safeDbUpdate(String path, Map<String, Object?> data) async {
    try {
      await dbRoot.child(path).update(data);
      logx("DB UPDATE OK path=$path keys=${data.keys.join(",")}");
    } catch (e) {
      logx("DB UPDATE FAILED path=$path error=$e");
      rethrow;
    }
  }

  Future<void> stopAndClear({
    required String buggyId,
    required String reason,
  }) async {
    logx("STOP/CLEAR buggyId=$buggyId reason=$reason");

    heartbeatTimer?.cancel();
    heartbeatTimer = null;

    try {
      await sub?.cancel();
    } catch (_) {}
    sub = null;

    // remove the buggy node completely
    try {
      await dbRoot.child("buggies/$buggyId").remove();
      logx("Removed node buggies/$buggyId");
    } catch (e) {
      logx("Remove FAILED: $e");
    }

    if (service is AndroidServiceInstance) {
      service.setForegroundNotificationInfo(
        title: "Buggy Tracking",
        content: "Stopped: $reason",
      );
    }

    activeBuggyId = null;
    service.stopSelf();
  }

  Future<bool> ensurePermissionOkOrStop(String buggyId) async {
    final enabled = await Geolocator.isLocationServiceEnabled();
    logx("LocationServiceEnabled=$enabled");
    if (!enabled) {
      await stopAndClear(buggyId: buggyId, reason: "Location services OFF");
      return false;
    }

    final perm = await Geolocator.checkPermission();
    logx("Permission=$perm");

    // Background isolate cannot reliably request permissions.
    // Permission MUST already be granted in UI.
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      await stopAndClear(
        buggyId: buggyId,
        reason: "Permission not granted (open app + allow location)",
      );
      return false;
    }

    return true;
  }

  service.on("startTracking").listen((event) async {
    logx("startTracking event=$event");

    final passedBuggyId = (event?["buggyId"] as String?)?.trim();
    final String buggyId =
    (passedBuggyId != null && passedBuggyId.isNotEmpty)
        ? passedBuggyId
        : await allocateBuggyNumberedId();

    final campusCenterLat = (event?["campusCenterLat"] as num?)?.toDouble();
    final campusCenterLng = (event?["campusCenterLng"] as num?)?.toDouble();
    final campusRadiusMeters = (event?["campusRadiusMeters"] as num?)?.toDouble();

    if (campusCenterLat == null ||
        campusCenterLng == null ||
        campusRadiusMeters == null) {
      await stopAndClear(
        buggyId: buggyId,
        reason: "Campus boundary not configured",
      );
      return;
    }

    // Tell UI which buggyId we are using (IMPORTANT)
    service.invoke("buggyAllocated", {"buggyId": buggyId});
    logx("Allocated buggyId=$buggyId (sent to UI)");

    final ok = await ensurePermissionOkOrStop(buggyId);
    if (!ok) return;

    activeBuggyId = buggyId;

    if (service is AndroidServiceInstance) {
      service.setForegroundNotificationInfo(
        title: "Buggy Tracking",
        content: "Tracking… ($buggyId)",
      );
    }

    // Cancel any previous stream
    try {
      await sub?.cancel();
    } catch (_) {}
    sub = null;

    // onDisconnect cleanup
    try {
      final buggyRef = dbRoot.child("buggies/$buggyId");
      await buggyRef.onDisconnect().remove();
      logx("onDisconnect remove set for buggies/$buggyId");
    } catch (e) {
      logx("onDisconnect setup failed: $e");
    }

    // initial write-test (proves rules/auth/database are correct)
    try {
      await safeDbUpdate("buggies/$buggyId", {
        "buggyId": buggyId,
        "status": "active",
        "stopReason": null,
        "seq": ServerValue.increment(1),
        "updatedAt": ServerValue.timestamp,
      });
      logx("Initial write-test OK");
    } catch (e) {
      await stopAndClear(buggyId: buggyId, reason: "DB write blocked: $e");
      return;
    }

    // heartbeat (helps you confirm service is alive)
    heartbeatTimer?.cancel();
    int hb = 0;
    heartbeatTimer = Timer.periodic(const Duration(seconds: 10), (_) async {
      hb++;
      if (activeBuggyId == null) return;
      try {
        await dbRoot.child("buggies/$activeBuggyId").update({
          "heartbeat": ServerValue.timestamp,
          "heartbeatCount": hb,
        });
      } catch (e) {
        logx("heartbeat write failed: $e");
      }
    });

    // Warm-up: get current position once
    try {
      logx("WARMUP getCurrentPosition...");
      final p = await Geolocator.getCurrentPosition(
        locationSettings: const LocationSettings(accuracy: LocationAccuracy.high),
      );
      logx("WARMUP OK lat=${p.latitude} lng=${p.longitude}");
    } catch (e) {
      await stopAndClear(buggyId: buggyId, reason: "Warmup GPS failed: $e");
      return;
    }

    // Start stream
    logx("Starting getPositionStream...");
    sub = Geolocator.getPositionStream(
      locationSettings: AndroidSettings(
        accuracy: LocationAccuracy.bestForNavigation,
        distanceFilter: 0,
        intervalDuration: const Duration(seconds: 3),
        foregroundNotificationConfig: const ForegroundNotificationConfig(
          notificationTitle: "Buggy Tracking",
          notificationText: "Tracking location in background…",
          enableWakeLock: true,
        ),
      ),
    ).listen((pos) async {
      logx("TICK lat=${pos.latitude} lng=${pos.longitude}");

      final dist = Geolocator.distanceBetween(
        campusCenterLat,
        campusCenterLng,
        pos.latitude,
        pos.longitude,
      );

      if (dist > campusRadiusMeters) {
        await stopAndClear(buggyId: buggyId, reason: "Out of campus boundary");
        return;
      }

      final speed = (pos.speed.isFinite) ? pos.speed : 0.0;
      final heading = (pos.heading.isFinite) ? pos.heading : 0.0;

      try {
        await safeDbUpdate("buggies/$buggyId", {
          "lat": pos.latitude,
          "lng": pos.longitude,
          "speed": speed,
          "heading": heading,
          "status": "active",
          "stopReason": null,
          "seq": ServerValue.increment(1),
          "updatedAt": ServerValue.timestamp,
        });
      } catch (e) {
        logx("STREAM DB UPDATE FAILED: $e");
      }

      if (service is AndroidServiceInstance) {
        service.setForegroundNotificationInfo(
          title: "Buggy Tracking",
          content: "Live • ${pos.latitude.toStringAsFixed(4)}, ${pos.longitude.toStringAsFixed(4)}",
        );
      }
    }, onError: (e) async {
      logx("GPS STREAM ERROR: $e");
      await stopAndClear(buggyId: buggyId, reason: "GPS stream error: $e");
    });

    logx("Stream started for $buggyId");
  });

  service.on("stopTracking").listen((event) async {
    final buggyId = (event?["buggyId"] as String?)?.trim() ?? activeBuggyId ?? "buggy1";
    logx("stopTracking event=$event resolvedBuggyId=$buggyId");
    await stopAndClear(buggyId: buggyId, reason: "Stopped by driver");
  });
}