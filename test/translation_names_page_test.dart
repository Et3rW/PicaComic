import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pica_comic/foundation/page_translation/translation_store.dart';
import 'package:pica_comic/foundation/page_translation/translator.dart';
import 'package:pica_comic/pages/settings/translation_names_page.dart';
import 'package:pica_comic/tools/translations.dart';

void main() {
  late Directory root;
  late TranslationStore store;
  final zh = TargetLanguage.of('zh');

  setUpAll(() => AppTranslation.translations = {});

  setUp(() {
    root = Directory.systemTemp.createTempSync('pica_names_page_test');
    store = TranslationStore('${root.path}/store.db');
  });

  tearDown(() {
    store.close();
    root.deleteSync(recursive: true);
  });

  Widget buildPage() => MaterialApp(
        home: TranslationNamesPage(
          comicKey: 'picacg@100',
          title: 'Test Comic',
          store: store,
          target: zh,
        ),
      );

  testWidgets('empty state shows explanation and top hint', (tester) async {
    await tester.pumpWidget(buildPage());
    expect(find.text('人名对照表'), findsOneWidget);
    expect(find.text('改过之后, 重新翻译才会用上'), findsOneWidget);
    expect(
      find.text('翻译时会自动收集人名, 同一个名字之后都用同一个译名'),
      findsOneWidget,
    );
  });

  testWidgets('lists names, shows edited mark, adds, edits, renames and deletes',
      (tester) async {
    store.learnNames('picacg@100', 'zh', {'Taro': '太郎'});
    store.setName('picacg@100', 'zh', 'Hanako', '花子');

    await tester.pumpWidget(buildPage());
    expect(find.text('Taro → 太郎'), findsOneWidget);
    expect(find.text('Hanako → 花子'), findsOneWidget);
    // Only the user-edited entry shows the edited badge.
    expect(find.text('已修改'), findsOneWidget);

    // Add a new entry via the top-right add button.
    await tester.tap(find.byTooltip('添加'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'Kenji');
    await tester.enterText(find.byType(TextField).at(1), '健二');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('Kenji → 健二'), findsOneWidget);
    expect(find.text('已修改'), findsNWidgets(2));

    // Tap auto-learned entry to rename source and change translation.
    await tester.tap(find.text('Taro → 太郎'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).at(0), 'Taro-kun');
    await tester.enterText(find.byType(TextField).at(1), '太郎君');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(find.text('Taro → 太郎'), findsNothing);
    expect(find.text('Taro-kun → 太郎君'), findsOneWidget);
    // Old source was tombstoned so auto-learn cannot re-add it.
    expect(store.learnNames('picacg@100', 'zh', {'Taro': '大郎'}), 0);

    // Delete an entry via trailing delete button.
    await tester.tap(find.byTooltip('删除').first);
    await tester.pumpAndSettle();
    expect(store.namesOf('picacg@100', 'zh'), hasLength(2));
  });
}
