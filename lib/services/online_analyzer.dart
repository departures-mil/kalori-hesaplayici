import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:http/http.dart' as http;
import 'package:image/image.dart' as img;

import '../data/models.dart';
import '../data/settings.dart';
import 'ai_error.dart';
import 'food_db.dart';
import 'nutrition_db.dart';
import 'plate_hint.dart';
import 'usage.dart';

/// Online photo analysis. Tries Gemini first, then OpenAI, then Claude,
/// depending on which API keys are available.
class OnlineAnalyzer {
  static const geminiModels = [
    'gemini-3.5-flash',
    'gemini-3.5-flash-lite',
    'gemini-flash-latest',
    'gemini-flash-lite-latest',
  ];

  static const _timeout = Duration(seconds: 45);

  static String _langName(String lang) => switch (lang) {
        'tr' => 'Turkish',
        'ar' => 'Arabic',
        _ => 'English',
      };

  /// Size reference sentence for the prompt.
  static String _refText(String ref) {
    final cm = Settings.instance.plateCm;
    return switch (ref) {
      'card' =>
        'A standard bank card (8.56 x 5.4 cm) is placed next to the food: use it as the scale.',
      'fork' =>
        'A standard dinner fork (about 19 cm long) is placed next to the food: use it as the scale.',
      'spoon' =>
        'A standard tablespoon (about 17 cm long) is placed next to the food: use it as the scale.',
      'plate' when cm > 0 =>
        'The plate in the photo is exactly $cm cm in diameter: use it as the scale.',
      _ => cm > 0
          ? 'If a dinner plate is visible, it is $cm cm in diameter.'
          : 'No reference object: judge the scale from the plate (a dinner plate is usually 26 cm), bowls, glasses (a Turkish tea glass holds 100 ml, a water glass 200 ml) and cutlery.',
    };
  }

  static String _prompt(String lang, PlateInput input, {required bool side}) {
    final l = _langName(lang);
    return '''
Inspect the entire primary photo from top left to bottom right before estimating amounts. Create one item for each distinct visible dish, including separately served sides. Treat repeated pieces of one dish as a single item and place its marker on a representative piece. Treat a mixed dish as one item unless the components are visually separable. Alternatives belong to the same item.
For each item, provide "photo_position": [x, y], the center of the visible food in the FIRST photo only. Use normalized coordinates from 0 to 1, with [0,0] at the top left. Omit the position if the food is not visibly located or was supplied only by the user's text.
${side ? 'Image 1 shows the meal from above or the front, image 2 shows the SAME meal from the side: use image 2 to judge height / depth, so the volume is right.' : 'Judge height from shadows, perspective and the rim of the plate or bowl.'}
${_refText(input.ref)}
For each distinct food or drink:
1. identify it (dish name, cooking method, visible oil, sauce, dressing, sugar);
2. estimate the area it covers relative to the reference, and its height;
3. convert volume to edible grams with a typical density (exclude bones, shells, peels, packaging);
4. give the most likely weight and a realistic low / high range. Widen it when the plate scale, depth, or serving size is unclear. Never imply weight was measured from the image.
List each visible side or sauce once. If its identity or amount cannot be estimated, keep its localized name and set missing_info to food or portion, respectively, and grams to 0. Do not invent unseen ingredients. Otherwise omit missing_info.
If the identity is uncertain, set "identity_uncertain" to true and give at most one plausible "alternative_name" in $l. Also provide alternative_usda, its distinct English food composition description. Leave both empty if there is no useful alternative. If there is no identifiable food, return no items instead of guessing.
Write "name" in $l. "name_en" is a short English food name, "usda" the closest USDA SR food description in English (e.g. "Rice, white, long-grain, regular, cooked").
Nutrition per 100 g is only a fallback for foods missing from our tables: use standard food composition values.
"cooking": raw, boiled, grilled, baked, stewed or fried. "oil": none, normal or high (visible oil / butter / dressing compared with a usual home recipe).
Mark only the single most consequential uncertainty on the plate with "clarification": "identity", "portion", "cooking" or "oil". Set it to "" for all other items. Use "cooking" for an ambiguous preparation method or "oil" for added fat. Treat confidence as confidence in the food identity only.
Respond ONLY with JSON in exactly this shape:
{"is_food": true, "items": [{"name": "...", "photo_position": [0.35, 0.6], "name_en": "...", "usda": "...", "grams": 180, "grams_min": 130, "grams_max": 240, "cooking": "boiled", "oil": "normal", "kcal_per_100g": 130, "protein_per_100g": 2.7, "carbs_per_100g": 28, "fat_per_100g": 0.3, "confidence": 0.8, "identity_uncertain": false, "alternative_name": "", "clarification": "portion"}], "note": ""}
If there is no food, respond {"is_food": false, "items": [], "note": "..."}.${_hintBlock(input.hint, l)}''';
  }

  /// Extra instructions when the user typed what is on the plate.
  static String _hintBlock(String? hint, String langName) {
    final h = hint?.trim() ?? '';
    if (h.isEmpty) return '';
    return '''

IMPORTANT: the user told you what is on the plate (it may be written in Turkish, English or Arabic):
<user_list>
$h
</user_list>
Treat this list as ground truth: include every food the user listed, using the user's names (translated to $langName if needed).
If the user gave an amount (grams, pieces, spoons, slices, cups, glasses), use it to compute the grams and keep the range narrow; otherwise estimate the portion from the photo.
Use the photo for portion sizes, cooking style and any extra visible items the user did not mention.
Use confidence 0.9 or higher for the identity of foods the user listed. Their weight, ingredients and preparation can still be uncertain.''';
  }

  /// What the user gave for an image (used on re-analysis).
  static final Map<String, PlateInput> inputs = {};

  /// Downscale + JPEG encode to keep uploads small.
  static Future<List<int>> prepareImage(File file) async {
    final bytes = await file.readAsBytes();
    final decoded = img.decodeImage(bytes);
    if (decoded == null) return bytes;
    final oriented = img.bakeOrientation(decoded);
    final resized = oriented.width > 1024 || oriented.height > 1024
        ? img.copyResize(oriented,
            width: oriented.width >= oriented.height ? 1024 : null,
            height: oriented.height > oriented.width ? 1024 : null)
        : oriented;
    return img.encodeJpg(resized, quality: 85);
  }

  static const _cooks = {'raw', 'boiled', 'grilled', 'baked', 'stewed', 'fried'};

  static AnalysisResult _parse(String text, String model, String lang,
      {bool photo = false}) {
    var t = text.trim();
    final start = t.indexOf('{');
    final end = t.lastIndexOf('}');
    if (start >= 0 && end > start) t = t.substring(start, end + 1);
    final j = jsonDecode(t) as Map<String, dynamic>;
    final isFood = j['is_food'] != false;
    final items = <FoodItem>[];
    final rows = j['items'];
    for (final m in rows is List ? rows.whereType<Map<String, dynamic>>() : const <Map<String, dynamic>>[]) {
      double? number(String key) {
        final value = m[key];
        return value is num && value.isFinite ? value.toDouble() : null;
      }

      double n(String key, [double fallback = 0]) => number(key) ?? fallback;
      String? str(String k) {
        final value = m[k];
        return value is String && value.trim().isNotEmpty ? value.trim() : null;
      }

      final name = str('name');
      if (photo && name == null) continue;
      final estimate = n('grams', photo ? 0 : 100);
      final grams = estimate > 0 ? estimate.roundToDouble() : 0.0;
      if (!photo && grams <= 0) continue;
      var gMin = number('grams_min');
      var gMax = number('grams_max');
      if (gMin != null && (gMin <= 0 || gMin > grams)) gMin = null;
      if (gMax != null && gMax < grams) gMax = null;
      final cook = _cooks.contains(str('cooking')) ? str('cooking') : null;
      final oil = str('oil');
      final clarification = photo ? str('clarification') : null;
      final alternative = photo ? str('alternative_name') : null;
      final confidence = n('confidence', 0.7).clamp(0, 1).toDouble();
      final it = FoodItem(
        name: name ?? '?',
        grams: grams,
        kcalPer100: n('kcal_per_100g'),
        proteinPer100: n('protein_per_100g'),
        carbsPer100: n('carbs_per_100g'),
        fatPer100: n('fat_per_100g'),
        confidence: confidence,
        nameEn: str('usda') ?? str('name_en'),
        gramsMin: gMin,
        gramsMax: gMax,
        question: str('question'),
        clarification: const {'identity', 'portion', 'cooking', 'oil'}
                .contains(clarification)
            ? clarification
            : null,
        photoPosition: photo ? PhotoPosition.fromJson(m['photo_position']) : null,
        alternativeUsda: alternative == null ? null : str('alternative_usda'),
        alternativeName: alternative == name ? null : alternative,
        identityUncertain: photo &&
            (m['identity_uncertain'] == true || confidence < 0.6 ||
                (alternative != null && alternative != name)),
        typicalPortion: photo && grams <= 0,
      );
      // 1) calories from the tables, 2) AI only as a fallback
      final enShort = str('name_en');
      NutritionDb.instance.resolve(it,
          names: [it.name, enShort], usdaNames: [str('usda'), enShort]);
      if (photo) {
        final missing = str('missing_info');
        if (missing == 'food' || (number('kcal_per_100g') == null && it.dataSource == 'ai')) {
          it.missingPhotoInfo = 'food';
        } else if (missing == 'portion' || grams <= 0) {
          it.missingPhotoInfo = 'portion';
        }
        if (it.missingPhotoInfo != null) {
          it
            ..grams = 0
            ..gramsMin = 0
            ..gramsMax = 0;
        }
      }
      if (photo) {
        it.predGrams = it.grams;
        if (it.gramsMin == null || it.gramsMax == null ||
            it.gramsMin == it.gramsMax) {
          it
            ..gramsMin = it.grams * 0.65
            ..gramsMax = it.grams * 1.35;
        }
      }
      if (it.dataSource == 'db') {
        // table values have their own cooking style; the photo's style
        // and visible oil adjust them
        final f = it.foodId == null ? null : FoodDb.instance.byId(it.foodId!);
        it.cookBase = f == null ? cook : FoodItem.guessCook('${f.en} ${f.tr}');
        it.cook = cook ?? it.cookBase;
        if (oil == 'high' || oil == 'none') it.oil = oil!;
      } else {
        // USDA descriptions / AI values already describe this cooking
        it.cookBase = cook ?? FoodItem.guessCook(it.nameEn ?? it.name);
        it.cook = it.cookBase;
      }
      items.add(it);
    }
    return AnalysisResult(
      items: isFood ? items : [],
      source: AnalysisSource.ai,
      note: j['note'] as String?,
      modelUsed: model,
    );
  }

  static Future<AnalysisResult?> analyze(File file, String lang,
      {PlateInput? input}) async {
    if (input != null) {
      inputs[file.path] = input;
    } else {
      input = inputs[file.path] ?? const PlateInput(); // re-analysis
    }
    await NutritionDb.instance.load();
    final s = Settings.instance;
    final b64 = <String>[base64Encode(await prepareImage(file))];
    final side = input.side;
    if (side != null && await side.exists()) {
      b64.add(base64Encode(await prepareImage(side)));
    }
    final prompt = _prompt(lang, input, side: b64.length > 1);
    final hasScaleReference = input.ref != 'none';
    final weights = PlateHint.parse(input.hint).where((item) => item.exactWeight);
    AnalysisResult applyPlateContext(AnalysisResult result) {
      if (!hasScaleReference) {
        for (final item in result.items) {
          final low = item.grams * 0.8;
          final high = item.grams * 1.2;
          item
            ..gramsMin = math.min(item.gramsMin ?? low, low)
            ..gramsMax = math.max(item.gramsMax ?? high, high);
        }
      }
      for (final weight in weights) {
        final matching = result.items.where((item) =>
            item.name.toLowerCase() == weight.name.toLowerCase());
        if (matching.length != 1) continue;
        final item = matching.single;
        if (item.missingPhotoInfo == 'food') continue;
        item
          ..missingPhotoInfo = null
          ..grams = weight.grams!
          ..predGrams = null
          ..confirmed = true;
      }
      return result;
    }
    AiError? best;
    void keep(Object e, String provider) {
      final err = toAiError(e, provider);
      if (best == null || err.priority > best!.priority) best = err;
    }

    // Only the user's own key (nothing is bundled with the app).
    for (final key in s.geminiKeys) {
      for (final model in geminiModels) {
        try {
          final r = await _gemini(key, model, prompt, b64, lang);
          if (r != null) return applyPlateContext(r);
        } catch (e) {
          final err = toAiError(e, 'Gemini');
          keep(err, 'Gemini');
          // no point trying other models with this key
          if (err.kind == AiErrorKind.invalidKey ||
              err.kind == AiErrorKind.denied ||
              err.kind == AiErrorKind.region) {
            break;
          }
        }
      }
    }
    if (s.openAiKey.isNotEmpty) {
      try {
        final r = await _openAi(s.openAiKey, prompt, b64, lang);
        if (r != null) return applyPlateContext(r);
      } catch (e) {
        keep(e, 'OpenAI');
      }
    }
    if (s.claudeKey.isNotEmpty) {
      try {
        final r = await _claude(s.claudeKey, prompt, b64, lang);
        if (r != null) return applyPlateContext(r);
      } catch (e) {
        keep(e, 'Claude');
      }
    }
    if (s.geminiKey.isEmpty && s.openAiKey.isEmpty && s.claudeKey.isEmpty) {
      throw AiError(AiErrorKind.noKey, '-', 'no API key');
    }
    throw best ?? AiError(AiErrorKind.other, '-', 'empty response');
  }

  /// 1.1.1: "1 kase mercimek çorbası, 2 dilim ekmek" gibi bir cümleden öğün.
  /// Yalnızca kullanıcının kendi anahtarı; kalori yine yerel tablo / USDA'dan.
  static Future<AnalysisResult?> parseText(String text, String lang) async {
    await NutritionDb.instance.load();
    final s = Settings.instance;
    final l = _langName(lang);
    final prompt = '''
You are a professional dietitian. The user wrote (or dictated) what they ate, in Turkish, English or Arabic:
<meal>
$text
</meal>
List every food or drink. Convert every amount to edible grams with typical household measures
(Turkish tea glass 100 ml, water glass 200 ml, soup bowl 300 g, ladle 150-200 g, slice of bread 30 g,
tablespoon 15 g, teaspoon 5 g, one egg 50 g). If no amount is given, use one usual portion.
Write "name" in $l. "name_en" is a short English food name, "usda" the closest USDA SR description.
"cooking": raw, boiled, grilled, baked, stewed or fried. "oil": none, normal or high.
Nutrition per 100 g is only a fallback: use standard food composition values.
Respond ONLY with JSON in exactly this shape:
{"is_food": true, "items": [{"name": "...", "name_en": "...", "usda": "...", "grams": 300, "grams_min": 300, "grams_max": 300, "cooking": "stewed", "oil": "normal", "kcal_per_100g": 60, "protein_per_100g": 3.5, "carbs_per_100g": 9, "fat_per_100g": 1.2, "confidence": 0.9, "question": ""}], "note": ""}''';
    for (final key in s.geminiKeys) {
      for (final model in geminiModels) {
        try {
          final t = await _geminiRaw(key, model, prompt, null);
          if (t != null) return _parse(t, model, lang);
        } catch (e) {
          final err = toAiError(e, 'Gemini');
          if (err.kind == AiErrorKind.invalidKey ||
              err.kind == AiErrorKind.denied ||
              err.kind == AiErrorKind.region ||
              err.kind == AiErrorKind.network) {
            break;
          }
        }
      }
    }
    if (s.openAiKey.isNotEmpty) {
      try {
        final t = await _openAiRaw(s.openAiKey, prompt, null);
        if (t != null) return _parse(t, 'gpt-4o-mini', lang);
      } catch (_) {}
    }
    if (s.claudeKey.isNotEmpty) {
      try {
        final t = await _claudeRaw(s.claudeKey, prompt, null);
        if (t != null) return _parse(t, 'claude', lang);
      } catch (_) {}
    }
    return null;
  }

  static AiError toAiError(Object e, String provider) {
    if (e is AiError) return e;
    if (e is TimeoutException) {
      return AiError(AiErrorKind.timeout, provider, e.toString());
    }
    if (e is SocketException || e is http.ClientException) {
      return AiError(AiErrorKind.network, provider, e.toString());
    }
    return AiError(AiErrorKind.other, provider, e.toString());
  }

  /// Sends a tiny text-only request to every provider that has a key.
  /// Returns provider -> null (works) or the error.
  static Future<Map<String, AiError?>> testAll() async {
    final s = Settings.instance;
    const p = 'Reply with JSON: {"ok": true}';
    final out = <String, AiError?>{};
    Future<void> run(String name, Future<Object?> Function() f) async {
      try {
        await f();
        out[name] = null;
      } catch (e) {
        out[name] = toAiError(e, name);
      }
    }

    if (s.geminiKeys.isEmpty) {
      out['Gemini'] = AiError(AiErrorKind.noKey, 'Gemini', '');
    } else {
      await run('Gemini',
          () => _geminiRaw(s.geminiKey, geminiModels.first, p, null));
    }
    if (s.openAiKey.isEmpty) {
      out['OpenAI'] = AiError(AiErrorKind.noKey, 'OpenAI', '');
    } else {
      await run('OpenAI', () => _openAiRaw(s.openAiKey, p, null));
    }
    if (s.claudeKey.isEmpty) {
      out['Claude'] = AiError(AiErrorKind.noKey, 'Claude', '');
    } else {
      await run('Claude', () => _claudeRaw(s.claudeKey, p, null));
    }
    return out;
  }

  static Future<AnalysisResult?> _gemini(String key, String model,
      String prompt, List<String> b64, String lang) async {
    final text = await _geminiRaw(key, model, prompt, b64);
    if (text == null) return null;
    return _parse(text, model, lang, photo: true);
  }

  static Future<String?> _geminiRaw(
      String key, String model, String prompt, List<String>? b64) async {
    final uri = Uri.parse(
        'https://generativelanguage.googleapis.com/v1beta/models/$model:generateContent?key=$key');
    final body = {
      'contents': [
        {
          'parts': [
            {'text': prompt},
            for (final im in b64 ?? const <String>[])
              {
                'inline_data': {'mime_type': 'image/jpeg', 'data': im}
              }
          ]
        }
      ],
      'generationConfig': {
        'temperature': 0, // same photo -> same answer
        'response_mime_type': 'application/json',
        // Gemini 3.x "thinks" for ~30 s by default; low is ~3x faster.
        if (model.startsWith('gemini-3'))
          'thinkingConfig': {'thinkingLevel': 'low'},
      }
    };
    final res = await http
        .post(uri,
            headers: {'Content-Type': 'application/json'},
            body: jsonEncode(body))
        .timeout(_timeout);
    await Usage.record(res.statusCode, res.body, provider: 'gemini'); // Ayarlar > Kullanım Limitleri
    if (res.statusCode != 200) {
      throw AiError.fromHttp('Gemini', res.statusCode, res.body);
    }
    final j = jsonDecode(res.body) as Map<String, dynamic>;
    // Newer models may return "thought" parts first: join only answer text.
    final parts = ((((j['candidates'] as List?)?.firstOrNull as Map?)?['content']
            as Map?)?['parts'] as List?) ??
        const [];
    final text = parts
        .whereType<Map>()
        .where((p) => p['thought'] != true && p['text'] is String)
        .map((p) => p['text'] as String)
        .join();
    return text.isEmpty ? null : text;
  }

  static Future<AnalysisResult?> _openAi(
      String key, String prompt, List<String> b64, String lang) async {
    final text = await _openAiRaw(key, prompt, b64);
    if (text == null) return null;
    return _parse(text, 'gpt-4o-mini', lang, photo: true);
  }

  static Future<String?> _openAiRaw(
      String key, String prompt, List<String>? b64) async {
    final uri = Uri.parse('https://api.openai.com/v1/chat/completions');
    final body = {
      'model': 'gpt-4o-mini',
      'temperature': 0,
      'response_format': {'type': 'json_object'},
      'messages': [
        {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': prompt},
            for (final im in b64 ?? const <String>[])
              {
                'type': 'image_url',
                'image_url': {'url': 'data:image/jpeg;base64,$im'}
              }
          ]
        }
      ]
    };
    final res = await http
        .post(uri,
            headers: {
              'Content-Type': 'application/json',
              'Authorization': 'Bearer $key'
            },
            body: jsonEncode(body))
        .timeout(_timeout);
    await Usage.record(res.statusCode, res.body, provider: 'openai'); // Ayarlar > Kullanım Limitleri
    if (res.statusCode != 200) {
      throw AiError.fromHttp('OpenAI', res.statusCode, res.body);
    }
    final j = jsonDecode(res.body) as Map<String, dynamic>;
    return j['choices'][0]['message']['content'] as String?;
  }

  static Future<AnalysisResult?> _claude(
      String key, String prompt, List<String> b64, String lang) async {
    final text = await _claudeRaw(key, prompt, b64);
    if (text == null) return null;
    return _parse(text, 'claude', lang, photo: true);
  }

  static Future<String?> _claudeRaw(
      String key, String prompt, List<String>? b64) async {
    final uri = Uri.parse('https://api.anthropic.com/v1/messages');
    final body = {
      'model': 'claude-sonnet-4-5',
      'max_tokens': 2048,
      'temperature': 0,
      'messages': [
        {
          'role': 'user',
          'content': [
            for (final im in b64 ?? const <String>[])
              {
                'type': 'image',
                'source': {
                  'type': 'base64',
                  'media_type': 'image/jpeg',
                  'data': im
                }
              },
            {'type': 'text', 'text': prompt}
          ]
        }
      ]
    };
    final res = await http
        .post(uri,
            headers: {
              'Content-Type': 'application/json',
              'x-api-key': key,
              'anthropic-version': '2023-06-01'
            },
            body: jsonEncode(body))
        .timeout(_timeout);
    await Usage.record(res.statusCode, res.body, provider: 'claude'); // Ayarlar > Kullanım Limitleri
    if (res.statusCode != 200) {
      throw AiError.fromHttp('Claude', res.statusCode, res.body);
    }
    final j = jsonDecode(res.body) as Map<String, dynamic>;
    return (j['content'] as List).first['text'] as String?;
  }
}
