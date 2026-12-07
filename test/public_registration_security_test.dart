import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:technowiz/screens/register_screen.dart';

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  testWidgets('Public Sign Up screen hides Admin & Quizmaster roles and supports Solo/Team Contestant only', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1000, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    await tester.pumpWidget(
      const MaterialApp(home: RegisterScreen()),
    );
    await tester.pump(const Duration(milliseconds: 200));

    // Privileged roles must NOT appear on public Sign Up UI
    expect(find.text('Admin'), findsNothing);
    expect(find.text('Quizmaster'), findsNothing);
    expect(find.text('SELECT ROLE'), findsNothing);

    // Contestant registration fields remain intact
    expect(find.text('Create Account'), findsOneWidget);
    expect(find.text('Solo Contestant'), findsOneWidget);
    expect(find.text('Team Contestant'), findsOneWidget);
    expect(find.text('Sign Up'), findsOneWidget);

    // Toggling Team Contestant reveals Team Name & Member inputs
    await tester.tap(find.text('Team Contestant'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.text('Team Name'), findsOneWidget);
    expect(find.text('Member 1 Full Name'), findsOneWidget);
    expect(find.text('Member 2 Full Name'), findsOneWidget);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('firestore.rules enforces contestant-only self-registration and prevents role escalation', () {
    final rulesFile = File('firestore.rules');
    expect(rulesFile.existsSync(), isTrue);
    final rules = rulesFile.readAsStringSync();

    // Public user creation restricted strictly to role == 'contestant'
    expect(rules, contains("request.resource.data.role == 'contestant'"));

    // Non-admin updates blocked from modifying the role field
    expect(
      rules,
      contains("!request.resource.data.diff(resource.data).affectedKeys().hasAny(['role'])"),
    );

    // Existing admin/quizmaster login helpers & live quiz collections preserved
    expect(rules, contains('function isAdmin()'));
    expect(rules, contains('function isQuizMaster()'));
    expect(rules, contains('match /quiz_sessions/{quizCode}'));
    expect(rules, contains('match /questions/{questionId}'));
    expect(rules, contains('match /join_requests/{uid}'));
    expect(rules, contains('match /participants/{uid}'));
    expect(rules, contains('match /scores/{uid}'));
  });
}
