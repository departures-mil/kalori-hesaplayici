import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:google_mlkit_image_labeling/google_mlkit_image_labeling.dart';
import 'package:image/image.dart' as img;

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

  static List<Uint8List> _plateTiles(Uint8List bytes) {
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return [];
    final photo = img.bakeOrientation(decoded);
    final tileWidth = (photo.width * 0.6).round();
    final tileHeight = (photo.height * 0.6).round();
    if (tileWidth < 64 || tileHeight < 64) return [];
    return [
      for (final (column, row) in [(0, 0), (1, 0), (0, 1), (1, 1)])
        img.encodeJpg(
            img.copyResize(
              img.copyCrop(photo,
                  x: column * (photo.width - tileWidth),
                  y: row * (photo.height - tileHeight),
                  width: tileWidth,
                  height: tileHeight),
              width: 256,
            ),
            quality: 85),
    ];
  }

  static Future<List<FoodItem>> _localize(
      File file, ImageLabeler labeler, Set<String> seen, String lang) async {
    final tiles = await compute(_plateTiles, await file.readAsBytes());
    if (tiles.isEmpty) return [];
    final temp = await Directory.systemTemp.createTemp('kalori-plate-');
    try {
      final foodDb = FoodDb.instance;
      final best = <String, FoodItem>{};
      final positions = [
        const PhotoPosition(0.3, 0.3),
        const PhotoPosition(0.7, 0.3),
        const PhotoPosition(0.3, 0.7),
        const PhotoPosition(0.7, 0.7),
      ];
      for (final (index, tile) in tiles.indexed) {
        final image = File('${temp.path}/$index.jpg');
        await image.writeAsBytes(tile);
        final labels = await labeler.processImage(InputImage.fromFile(image));
        if (labels.isEmpty) continue;
        final label =
            labels.reduce((a, b) => a.confidence >= b.confidence ? a : b);
        final id = foodDb.aiyMap[label.label.trim().toLowerCase()];
        final food = id == null ? null : foodDb.byId(id);
        if (food == null || seen.contains(food.id) || label.confidence < 0.55)
          continue;
        if ((best[food.id]?.confidence ?? 0) >= label.confidence) continue;
        best[food.id] = FoodItem.fromFood(food, lang)
          ..confidence = label.confidence
          ..identityUncertain = true
          ..photoPosition = positions[index]
          ..typicalPortion = true;
      }
      return best.values.toList()
        ..sort((a, b) => b.confidence.compareTo(a.confidence));
    } finally {
      await temp.delete(recursive: true);
    }
  }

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
        try {
          final localized = await _localize(file, labeler, seen, lang);
          if (localized.isNotEmpty) {
            items.addAll(localized.take(3));
            model = 'food-model';
          }
        } catch (_) {
          // A crop failure still permits whole-photo recognition.
        }
        final labels = model == 'food-model'
            ? <ImageLabel>[]
            : await labeler.processImage(input);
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
