import 'dart:io';

import 'package:google_mlkit_image_labeling/google_mlkit_image_labeling.dart';

import '../data/models.dart';
import 'food_db.dart';
import 'food_model.dart';
import 'plate_hint.dart';

/// On-device analysis:
///  1) foods the user typed,
///  2) the food-specific AIY model (2,023 dishes) when downloaded,
///  3) ML Kit's general labeler as a last resort,
/// all mapped to the local nutrition table.
class OfflineAnalyzer {
  static const _generic = [
    'food',
    'dish',
    'cuisine',
    'lunch',
    'dinner',
    'breakfast',
    'brunch',
    'snack',
    'sweet',
    'dessert',
    'fruit',
    'vegetable',
    'drink',
    'meat',
    'baked goods',
    'confectionery',
    'junk food',
    'fast food'
  ];

  static Future<AnalysisResult> analyze(File file, String lang,
      {String? hint}) async {
    final db = FoodDb.instance;
    final items = <FoodItem>[];
    final seen = <String>{};

    // 1) Foods the user typed: trusted, first.
    for (final h in PlateHint.parse(hint)) {
      final f = db.bestMatch(h.name);
      if (f == null || seen.contains(f.id)) continue;
      seen.add(f.id);
      final grams = h.grams ??
          (h.count != null ? h.count! * FoodDb.unitGrams(f, 'piece') : null);
      items.add(FoodItem.fromFood(f, lang, grams: grams)
        ..confidence = 0.95
        ..confirmed = h.exactWeight
        ..typicalPortion = !h.exactWeight
        ..cookBase = FoodItem.guessCook('${f.en} ${f.tr}'));
    }
    final hinted = items.length;
    final input = InputImage.fromFile(file);
    var model = 'mlkit';

    // 2) Food model.
    final mp = await FoodModel.instance.path();
    if (mp != null) {
      final labeler = ImageLabeler(
          options: LocalLabelerOptions(
              modelPath: mp, confidenceThreshold: 0.2, maxCount: 5));
      try {
        final labels = await labeler.processImage(input);
        labels.sort((a, b) => b.confidence.compareTo(a.confidence));
        for (final l in labels) {
          final name = l.label.trim();
          if (name.startsWith('__')) continue;
          final id = db.aiyMap[name.toLowerCase()];
          final f = id != null ? db.byId(id) : db.fromLabel(name);
          if (f == null || seen.contains(f.id)) continue;
          // with a user list, only add very confident extras
          if (hinted > 0 && l.confidence < 0.6) continue;
          seen.add(f.id);
          items.add(FoodItem.fromFood(f, lang)
            ..confidence = (l.confidence * 1.1).clamp(0.2, 0.9)
            ..identityUncertain = l.confidence < 0.65
            ..typicalPortion = true
            ..cookBase = FoodItem.guessCook('${f.en} ${f.tr}'));
          // Whole-image labels can be alternatives for the same food.
          model = 'food-model';
          break;
        }
      } catch (_) {
        // broken model file: fall back to the general labeler
      } finally {
        labeler.close();
      }
    }

    // 3) General labeler if the dedicated model did not identify a food.
    if (model == 'mlkit') {
      final labeler =
          ImageLabeler(options: ImageLabelerOptions(confidenceThreshold: 0.35));
      try {
        final labels = await labeler.processImage(input);
        labels.sort((a, b) => b.confidence.compareTo(a.confidence));
        for (final l in labels) {
          final txt = l.label.toLowerCase();
          if (_generic.contains(txt)) continue;
          final f = db.fromLabel(l.label);
          if (f == null || seen.contains(f.id)) continue;
          if (hinted > 0 && l.confidence < 0.7) continue;
          seen.add(f.id);
          items.add(FoodItem.fromFood(f, lang)
            ..confidence = l.confidence * 0.8
            ..identityUncertain = l.confidence < 0.8
            ..typicalPortion = true
            ..cookBase = FoodItem.guessCook('${f.en} ${f.tr}'));
          break;
        }
      } finally {
        labeler.close();
      }
    }
    for (final item in items.where((item) => item.identityUncertain)) {
      item
        ..missingPhotoInfo = 'identity'
        ..clarification = 'identity'
        ..predGrams = item.grams
        ..grams = 0;
    }
    return AnalysisResult(
      items: items,
      source: AnalysisSource.offline,
      modelUsed: model,
    );
  }
}
