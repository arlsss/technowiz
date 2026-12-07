import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_auth/firebase_auth.dart';

import 'firebase_options.dart';
import 'splash_screen.dart';
import 'services/browser_navigation_service.dart';
import 'services/network_connection_service.dart';
import 'services/user_presence_service.dart';
import 'widgets/network_status_overlay.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  if (kIsWeb) {
    SemanticsBinding.instance.ensureSemantics();
  }

  debugPrint('======================================');
  debugPrint('TECHNOWIZ MAIN STARTING');
  debugPrint('======================================');

  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  debugPrint('FIREBASE INITIALIZED');

  // Initialize presence tracking for online/offline status
  UserPresenceService.instance.init();

  // Initialize global network connectivity monitor (Unstable / Stable Network)
  NetworkConnectionService.instance.init();

  // Initialize web Back/Forward BFCache guard -> LoginScreen while keeping
  // Refresh restoring the user's exact last page.
  BrowserNavigationService.instance.init(navigatorKey: MyApp.navigatorKey);

  // Configure web persistence before creating the app's auth listener.
  if (kIsWeb) {
    try {
      await FirebaseAuth.instance.setPersistence(Persistence.LOCAL);
      debugPrint('WEB AUTH PERSISTENCE SET TO LOCAL');
    } catch (e) {
      debugPrint('WEB AUTH PERSISTENCE WARNING: $e');
    }
  } else {
    debugPrint('MOBILE AUTH PERSISTENCE HANDLED BY FIREBASE');
  }

  // Do not wait here for authStateChanges().first. Waiting before runApp()
  // leaves the browser showing a blank page during auth restoration.
  runApp(const MyApp());
}

class _InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const _InstantPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    return child;
  }
}

class MyApp extends StatelessWidget {
  const MyApp({super.key});

  static final GlobalKey<NavigatorState> navigatorKey =
      GlobalKey<NavigatorState>();

  static final ThemeData _appTheme = ThemeData(
    useMaterial3: true,
    pageTransitionsTheme: PageTransitionsTheme(
      builders: {
        for (final platform in TargetPlatform.values)
          platform: const _InstantPageTransitionsBuilder(),
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      navigatorKey: navigatorKey,
      debugShowCheckedModeBanner: false,
      title: 'TechNoWiz',
      theme: _appTheme,
      builder: (context, child) {
        return NetworkStatusOverlay(
          child: child ?? const SizedBox.shrink(),
        );
      },
      home: const SplashScreen(),
    );
  }
}
