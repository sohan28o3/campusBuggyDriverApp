import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:geolocator/geolocator.dart';
import 'package:flutter_background_service/flutter_background_service.dart';
import 'package:firebase_database/firebase_database.dart';

class DriverTracking extends StatefulWidget {
  const DriverTracking({super.key});

  @override
  State<DriverTracking> createState() => _DriverTrackingState();
}

class _DriverTrackingState extends State<DriverTracking> {
  final FlutterBackgroundService _service = FlutterBackgroundService();

  String? buggyId; // allocated dynamically (Option B)
  DatabaseReference? buggyRef;

  StreamSubscription<DatabaseEvent>? _buggySub;
  StreamSubscription? _allocatedSub;
  StreamSubscription<Position>? _webPosSub;

  bool isTracking = false;
  String statusText = "Idle";

  // Campus geofence values
  static const double campusCenterLat = 15.391538;
  static const double campusCenterLng = 73.878695;
  static const double campusRadiusMeters = 600;

  @override
  void initState() {
    super.initState();

    // Receive allocated buggyId from service
    _allocatedSub = _service.on("buggyAllocated").listen((event) {
      final id = (event?["buggyId"] ?? "").toString().trim();
      if (id.isEmpty) return;

      setState(() {
        buggyId = id;
        buggyRef = FirebaseDatabase.instance.ref("buggies/$id");
        statusText = "Allocated: $id";
      });

      _attachBuggyListener();
    });
  }

  void _attachBuggyListener() {
    _buggySub?.cancel();
    final ref = buggyRef;
    if (ref == null) return;

    _buggySub = ref.onValue.listen((event) {
      final raw = event.snapshot.value;
      if (raw == null) {
        if (!mounted) return;
        setState(() {
          isTracking = false;
          statusText = "Idle (no active buggy)";
        });
        return;
      }

      final data = raw is Map ? raw : null;
      final status = data?["status"]?.toString();
      final latNum = data?["lat"] as num?;
      final lngNum = data?["lng"] as num?;
      final seq = data?["seq"];
      final updatedAt = data?["updatedAt"];

      final active = status == "active";

      if (!mounted) return;
      setState(() {
        isTracking = active;
        if (active && latNum != null && lngNum != null) {
          statusText =
          "Tracking $buggyId\nLatLng: ${latNum.toDouble().toStringAsFixed(5)}, ${lngNum.toDouble().toStringAsFixed(5)}\nseq=$seq updatedAt=$updatedAt";
        } else if (active) {
          statusText = "Tracking $buggyId… waiting for GPS fix…";
        } else {
          statusText = "Idle";
        }
      });
    });
  }

  Future<bool> _ensureUiPermission() async {
    final enabled = await Geolocator.isLocationServiceEnabled();
    if (!enabled) {
      setState(() => statusText = "Location services OFF");
      return false;
    }

    var perm = await Geolocator.checkPermission();
    if (perm == LocationPermission.denied) {
      perm = await Geolocator.requestPermission();
    }
    if (perm == LocationPermission.denied ||
        perm == LocationPermission.deniedForever) {
      setState(() => statusText = "Location permission denied");
      return false;
    }

    return true;
  }

  Future<void> startTracking() async {
    final ok = await _ensureUiPermission();
    if (!ok) return;

    // WEB: do a simple foreground stream test (optional)
    if (kIsWeb) {
      final id = buggyId ?? "buggy_web";
      buggyId = id;
      buggyRef = FirebaseDatabase.instance.ref("buggies/$id");
      _attachBuggyListener();

      await _webPosSub?.cancel();
      _webPosSub = Geolocator.getPositionStream(
        locationSettings: const LocationSettings(
          accuracy: LocationAccuracy.high,
          distanceFilter: 0,
        ),
      ).listen((pos) async {
        await buggyRef!.update({
          "buggyId": id,
          "lat": pos.latitude,
          "lng": pos.longitude,
          "status": "active",
          "seq": ServerValue.increment(1),
          "updatedAt": ServerValue.timestamp,
        });
      });

      setState(() {
        isTracking = true;
        statusText = "Web tracking started ($id)";
      });
      return;
    }

    // MOBILE: start service then request tracking.
    final running = await _service.isRunning();
    if (!running) {
      await _service.startService();
      await Future.delayed(const Duration(milliseconds: 500));
    }

    // IMPORTANT: do NOT pass buggyId => service will allocate Option B
    _service.invoke("startTracking", {
      "campusCenterLat": campusCenterLat,
      "campusCenterLng": campusCenterLng,
      "campusRadiusMeters": campusRadiusMeters,
    });

    setState(() {
      isTracking = true;
      statusText = "Tracking requested… waiting for buggyId allocation…";
    });
  }

  Future<void> stopTracking() async {
    await _webPosSub?.cancel();
    _webPosSub = null;

    final id = buggyId;
    if (!kIsWeb) {
      _service.invoke("stopTracking", {"buggyId": id});
    }

    // UI cleanup
    _buggySub?.cancel();
    _buggySub = null;

    setState(() {
      isTracking = false;
      statusText = "Stopped";
      buggyId = null;
      buggyRef = null;
    });
  }

  @override
  void dispose() {
    _allocatedSub?.cancel();
    _buggySub?.cancel();
    _webPosSub?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text("Driver GPS Tracking")),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(statusText, textAlign: TextAlign.center),
              const SizedBox(height: 20),
              ElevatedButton(
                onPressed: isTracking ? null : startTracking,
                child: const Text("Start Tracking"),
              ),
              const SizedBox(height: 12),
              ElevatedButton(
                onPressed: isTracking ? stopTracking : null,
                child: const Text("Stop Tracking"),
              ),
            ],
          ),
        ),
      ),
    );
  }
}