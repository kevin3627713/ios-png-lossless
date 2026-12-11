import 'package:flutter/cupertino.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ios_png_lossless/main.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  Future<List<MethodCall>> launch(
    WidgetTester tester, {
    String authorization = 'authorized',
    bool supportsReplacement = true,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(900, 1500);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(photos, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'scan':
          return {
            'authorization': authorization,
            'items': [
              {
                'id': 'a',
                'name': 'Example.png',
                'replaceable': supportsReplacement,
              },
            ],
          };
        case 'run':
          return {
            'saved': 1,
            'failed': 0,
            'savedBytes': 512,
            if (call.arguments['mode'] == 'replace') 'token': 'verified-only',
            if (call.arguments['mode'] == 'replace') 'ready': ['Example.png'],
          };
        case 'deleteVerified':
          return {'deleted': 1, 'skipped': 0};
        default:
          return null;
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(photos, null));
    await tester.pumpWidget(const PngLosslessApp());
    await tester.pumpAndSettle();
    return calls;
  }

  testWidgets(
    'loads authorized PNGs and defaults to highest, no delete on Files',
    (tester) async {
      final calls = await launch(tester);
      expect(calls.single.method, 'scan');
      await tester.tap(find.byKey(const ValueKey('a')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('压缩已选 1 张'));
      await tester.pumpAndSettle();
      final run = calls.singleWhere((c) => c.method == 'run');
      expect(run.arguments, {
        'ids': ['a'],
        'mode': 'files',
        'preset': 'max',
        'network': false,
      });
      expect(calls.where((c) => c.method == 'deleteVerified'), isEmpty);
      expect(find.text('导出最近一批到「文件」'), findsOneWidget);
    },
  );

  testWidgets(
    'replacement needs a verified batch and affirmative personal-library confirmation',
    (tester) async {
      final calls = await launch(tester);
      await tester.tap(find.text('保留压缩版，删除原图'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('a')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('压缩并核验 1 张（暂不删除）'));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'deleteVerified'), isEmpty);

      await tester.tap(find.text('审阅并确认删除原图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('不删除'));
      await tester.pumpAndSettle();
      expect(calls.where((c) => c.method == 'deleteVerified'), isEmpty);

      await tester.tap(find.text('审阅并确认删除原图'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('已确认都是个人图库，继续'));
      await tester.pumpAndSettle();
      final deletion = calls.singleWhere((c) => c.method == 'deleteVerified');
      expect(deletion.arguments, {
        'token': 'verified-only',
        'personalLibraryConfirmed': true,
      });
    },
  );

  testWidgets('limited PhotoKit authorization cannot start replacement', (
    tester,
  ) async {
    final calls = await launch(tester, authorization: 'limited');
    await tester.tap(find.text('保留压缩版，删除原图'), warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.text('压缩已选 0 张'), findsOneWidget);
    expect(calls.where((c) => c.method != 'scan'), isEmpty);
  });
}
