import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:memo_squares/main.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('opens the For AI request form from the iOS home menu', (
    WidgetTester tester,
  ) async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    await tester.pumpWidget(const MemoSquaresRoot());
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 800));

    expect(find.text('For AI'), findsOneWidget);
    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    expect(find.text('For AI 요청 노트'), findsOneWidget);
    await tester.tap(find.text('For AI 요청 노트'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('NEW REQUEST'), findsOneWidget);
    expect(find.text('Blue Cloud'), findsOneWidget);
    await binding.convertFlutterSurfaceToImage();
    await binding.takeScreenshot('for-ai-request-route');
  });
}
