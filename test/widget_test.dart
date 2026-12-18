import 'package:flutter_test/flutter_test.dart';

import 'package:ai_care/main.dart';

void main() {
  testWidgets('shows setup help when Supabase is not configured',
      (WidgetTester tester) async {
    await tester.pumpWidget(const MissingConfigApp());
    expect(find.textContaining('Supabase is not configured'), findsOneWidget);
  });
}
