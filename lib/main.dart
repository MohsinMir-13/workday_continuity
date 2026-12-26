import 'package:flutter/material.dart';

import 'app.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // All secure startup (vault, database, identity) happens in AppController so
  // failures show a stop screen. There is deliberately no plaintext fallback.
  runApp(const WorkdayContinuityApp());
}
