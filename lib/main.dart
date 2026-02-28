import 'package:flutter/material.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'firebase_options.dart';
import 'driver_tracking.dart';
import 'tracking_service.dart';

Future<void> _init() async {
  await Firebase.initializeApp(
    options: DefaultFirebaseOptions.currentPlatform,
  );

  // Use anon auth on ALL platforms (web + mobile) so rules can be auth-based
  await FirebaseAuth.instance.signInAnonymously();

  // Configure service (mobile only: service itself checks if Android)
  await initializeService();
}

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const MyApp());
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      home: FutureBuilder(
        future: _init(),
        builder: (context, snap) {
          if (snap.hasError) {
            return Scaffold(
              body: Center(
                child: Text(
                  "Init error:\n${snap.error}",
                  textAlign: TextAlign.center,
                ),
              ),
            );
          }
          if (snap.connectionState != ConnectionState.done) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator()),
            );
          }
          return const DriverTracking();
        },
      ),
    );
  }
}