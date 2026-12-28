import 'dart:io';
import 'dart:async';

import 'package:image/image.dart' as img;
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:kalori_hesaplayici/core/look.dart';
import 'package:kalori_hesaplayici/data/models.dart';
import 'package:kalori_hesaplayici/data/settings.dart';
import 'package:kalori_hesaplayici/l10n/strings.dart';
import 'package:kalori_hesaplayici/screens/result_screen.dart';
import 'package:kalori_hesaplayici/services/food_db.dart';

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

  testWidgets('one plate can mark and edit two different foods',
      (tester) async {
    final directory = Directory.systemTemp.createTempSync('kalori-photo-test-');
    addTearDown(() => directory.deleteSync(recursive: true));
    final photo = File('${directory.path}/plate.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 180, height: 100)));
    final rice = FoodItem(
      name: 'Pilav',
      grams: 100,
      kcalPer100: 130,
      gramsMin: 70,
      gramsMax: 140,
      photoPosition: const PhotoPosition(0.25, 0.3),
    );
    final greens = FoodItem(
      name: 'Salata',
      grams: 30,
      kcalPer100: 30,
      photoPosition: const PhotoPosition(0.75, 0.65),
    );
    final restored = FoodItem.fromJson(rice.toJson());
    expect(restored.photoPosition?.x, 0.25);
    expect(PhotoPosition.fromJson([1.2, 0.4]), isNull);
    await tester.runAsync(() async {
      final stream = FileImage(photo).resolve(ImageConfiguration.empty);
      final loaded = Completer<void>();
      final listener = ImageStreamListener((image, _) {
        image.dispose();
        loaded.complete();
      }, onError: (error, stack) => loaded.completeError(error, stack));
      stream.addListener(listener);
      try {
        await loaded.future;
      } finally {
        stream.removeListener(listener);
      }
    });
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
        imagePath: photo.path,
        items: [rice, greens],
      )),
    ));
    await tester.pumpAndSettle();
    expect(tester.getCenter(find.byTooltip('Pilav')).dx,
        lessThan(tester.getCenter(find.byTooltip('Salata')).dx));
    await tester.tap(find.byTooltip('Salata'));
    await tester.pumpAndSettle();
    await tester.tap(find.descendant(
      of: find.byType(BottomSheet),
      matching: find.text('Gram gir'),
    ));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextFormField), '60');
    await tester.tap(find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(FilledButton),
    ));
    await tester.pumpAndSettle();
    expect(find.text('148'), findsOneWidget);
  });

  testWidgets(
      'alternatif seçimi besin değerini değiştirir ve eksik sos ayrı kalır',
      (tester) async {
    final db = FoodDb.instance;
    final original = db.foods;
    addTearDown(() => db.foods = original);
    db.foods = [
      const Food(
          id: 'bulgur',
          en: 'Bulgur',
          tr: 'Bulgur',
          ar: 'برغل',
          kcal: 83,
          protein: 3,
          carbs: 19,
          fat: 0.2,
          portion: 100,
          cat: 'grain')
    ];
    await tester.pumpWidget(MaterialApp(
      locale: const Locale('tr'),
      supportedLocales: S.supported,
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate
      ],
      home: ResultScreen(
          result: AnalysisResult(
              source: AnalysisSource.ai,
              imagePath: 'plate.jpg',
              items: [
            FoodItem(
                name: 'Pirinç',
                grams: 200,
                kcalPer100: 130,
                gramsMin: 150,
                gramsMax: 250,
                clarification: 'identity',
                alternativeName: 'Bulgur',
                identityUncertain: true),
            FoodItem(
                name: 'Sos',
                grams: 0,
                kcalPer100: 90,
                missingPhotoInfo: 'portion'),
          ])),
    ));
    await tester.pumpAndSettle();
    expect(find.text('Kısmi tahmini toplam'), findsOneWidget);
    expect(find.text('Hesaba dahil: Pirinç'), findsOneWidget);
    expect(find.text('260'), findsOneWidget);
    final option = find.widgetWithText(OutlinedButton, 'Bulgur').first;
    await tester.ensureVisible(option);
    await tester.tap(option);
    await tester.pumpAndSettle();
    await tester.drag(find.byType(ListView).first, const Offset(0, 850));
    await tester.pumpAndSettle();
    expect(find.text('Hesaba dahil: Bulgur'), findsOneWidget);
    expect(find.text('166'), findsOneWidget);
    expect(find.text('Emin değilim, tahmini koru'), findsNothing);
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
    expect(find.text('Emin değilim, tahmini koru'), findsNothing);
  });
}
