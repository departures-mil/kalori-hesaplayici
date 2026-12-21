import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kalori_hesaplayici/core/look.dart';
import 'package:kalori_hesaplayici/data/models.dart';
import 'package:kalori_hesaplayici/data/settings.dart';
import 'package:kalori_hesaplayici/l10n/strings.dart';
import 'package:kalori_hesaplayici/screens/result_screen.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({'lang': 'tr'});
    await Settings.instance.init();
    await FcLook.instance.init();
  });

  test('porsiyon aralığı yeni tahminle orantılı kalır', () {
    final item = FoodItem(
      name: 'Pilav',
      grams: 100,
      kcalPer100: 130,
      predGrams: 100,
      gramsMin: 70,
      gramsMax: 130,
      alternativeName: 'Bulgur',
      identityUncertain: true,
    )..grams = 200;
    final restored = FoodItem.fromJson(item.toJson());
    expect(restored.minGrams, 140);
    expect(restored.maxGrams, 260);
    expect(restored.alternativeName, 'Bulgur');
    expect(restored.identityUncertain, isTrue);
    restored.confirmed = true;
    expect(restored.minGrams, 200);
    expect(restored.maxGrams, 200);
  });

  testWidgets('tek fotoğraf sorusu ve girilen gramla anında toplam',
      (tester) async {
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('tr'),
      supportedLocales: S.supported,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: ResultScreen(
        result: AnalysisResult(
          source: AnalysisSource.ai,
          imagePath: 'test-photo.jpg',
          items: [
            FoodItem(
              name: 'Pilav',
              grams: 100,
              kcalPer100: 130,
              gramsMin: 60,
              gramsMax: 155,
              clarification: 'portion',
            ),
            FoodItem(
              name: 'Salata',
              grams: 100,
              kcalPer100: 20,
              gramsMin: 80,
              gramsMax: 120,
              clarification: 'oil',
            ),
          ],
        ),
      ),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Pilav porsiyonu ne kadardı?'), findsOneWidget);
    expect(find.text('Salata için ne kadar yağ kullanıldı?'), findsNothing);
    expect(find.text('150'), findsOneWidget);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Gram gir'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '٢٠٠');
    await tester.tap(find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(FilledButton),
    ));
    await tester.pumpAndSettle();
    expect(find.text('280'), findsOneWidget);
    expect(find.text('Tahminle devam et'), findsNothing);
  });
}
